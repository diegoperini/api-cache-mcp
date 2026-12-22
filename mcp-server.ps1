<#
  api-cache MCP server + local debug window, for Windows PowerShell 5.1.

  - MCP over stdio (newline-delimited JSON-RPC 2.0). The tools are a shared
    cache of what agents learn about APIs (cache_guide, cache_query,
    cache_insert, cache_upsert, cache_delete, cache_load, cache_import), a
    fallback vault (vault_store, vault_read), debug_open_webview, and
    ask_claude, which sends one stateless prompt to Claude.
  - Every cache request is handled by a fresh Claude call that reads the
    whole cache document for that (agent, api), answers or edits it, and is
    then forgotten.
  - A debug page on http://localhost:<port>/ shows every Claude call (from an
    MCP client or from the page itself) and can send prompts through the same
    MCP code path. It opens in an Edge app window, else the default browser.
    The page itself is lib\webview.html. Its port is only held while the
    window is open: it is taken when the window opens and released when the
    window closes.
  - History is kept in history.jsonl next to this script.
  - One primary per install folder: the first copy started holds
    primary.lock and serves every MCP client; copies started later by other
    clients forward their traffic to it over a named pipe, open no window,
    and take over if the primary goes away.
  - Several harnesses (Claude Desktop, Claude Code, Codex...) can use it at
    once. Each connection is its own MCP session; calls that ask Claude run
    in worker threads, so a slow call never blocks another session, and a
    call still running after 45 s answers with a job id for cache_job_status.

  - Updates load without restarting the harness: when a newer build is in the
    install folder and nothing is running, the server hands over to it.
    mcp-launcher.ps1 keeps the harness connected meanwhile.

  Launch through mcp-server.bat, which runs mcp-launcher.ps1. RULE: stdout is reserved for protocol
  messages. Server messages go to the debug page's live log (Write-Log);
  only a fatal crash is written to stderr.

  Automatic prompt caching is always on (top-level cache_control). It only
  kicks in when a prompt is at least the model's minimum (512 tokens for
  Haiku 5.5) and the same prefix is sent again within the cache TTL.

  System context (optional, next to this script), sent as the system prompt
  on every call with its own cache breakpoint, so it is cached once and
  reused by every prompt:
    system-prompt.md   your default instructions/context, sent first
    context\           every text file inside (recursive, sorted by path) is
                       appended as <file path="...">...</file>; binary files
                       are skipped. Changes are picked up automatically.

  .env (next to this script):
    ANTHROPIC_API_KEY=sk-ant-...
    CLAUDE_MODEL=claude-haiku-5-5     optional, default claude-haiku-5-5
    CLAUDE_MAX_TOKENS=4096            optional
    CLAUDE_CACHE_TTL=5m               optional, 5m (default) or 1h
    MCP_UI_PORT=8765                  optional, tries the next 9 ports if busy
    MCP_UI_OPEN=true                  optional, false = don't open a window
#>

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
$script:ScriptPath     = $PSCommandPath
$script:HasLauncher    = $env:API_CACHE_LAUNCHER -eq '1'   # mcp-launcher.ps1 started this and can restart it
$script:PagePath       = [System.IO.Path]::Combine($PSScriptRoot, 'lib', 'webview.html')

# Changes whenever one of the server's files changes.
function Get-BuildStamp {
    $parts = foreach ($path in @($script:ScriptPath, $script:PagePath)) {
        $file = New-Object System.IO.FileInfo $path
        if ($file.Exists) {
            "$($file.LastWriteTimeUtc.Ticks):$($file.Length)"
        } else {
            'missing'
        }
    }

    return ($parts -join '|')
}

$script:BuildStamp = Get-BuildStamp   # the build this server runs
$script:BuildTime  = [System.IO.File]::GetLastWriteTimeUtc($script:ScriptPath)
$script:StartTime  = [DateTime]::UtcNow

# The only thing that ever reaches the terminal: an unhandled, fatal error.
trap {
    [Console]::Error.WriteLine("[api-cache-mcp] fatal: $($_.Exception.Message)")
    break
}

# PS 5.1 quirk: the ETS "Count" property on System.Array makes ConvertTo-Json
# emit arrays as {"value":[...],"Count":n}. Removing it fixes array output.
Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue

# Raw stdin/stdout as UTF-8 without BOM, bypassing console code pages.
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
$script:In   = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $script:Utf8)
$script:Out  = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $script:Utf8)

$script:Out.NewLine   = "`n"
$script:Out.AutoFlush = $true

# Server log, shown live on the debug page instead of the terminal.
$script:Logs      = New-Object System.Collections.ArrayList
$script:NextLogId = 1
$script:MaxLogs   = 500

function Write-Log([string]$Message, [string]$Level = 'info') {
    [void]$script:Logs.Add([pscustomobject][ordered]@{
        id    = $script:NextLogId
        time  = (Get-Date).ToString('o')
        level = $Level
        text  = $Message
    })
    $script:NextLogId++

    while ($script:Logs.Count -gt $script:MaxLogs) {
        $script:Logs.RemoveAt(0)
    }
}

function ConvertTo-JsonLine($Object) {
    # -InputObject (not the pipeline) so PS 5.1 never unwraps single-item arrays.
    return (ConvertTo-Json -InputObject $Object -Depth 20 -Compress)
}

# ---------------------------------------------------------------------------
# Settings (.env is re-read on every call, so edits apply without a restart)
# ---------------------------------------------------------------------------
$script:EnvPath          = Join-Path $PSScriptRoot '.env'
$script:HistoryPath      = Join-Path $PSScriptRoot 'history.jsonl'
$script:SystemPromptPath = Join-Path $PSScriptRoot 'system-prompt.md'
$script:ContextDir       = Join-Path $PSScriptRoot 'context'
$script:MaxContextChars  = 600000   # about 150K tokens; keeps room in the context window

# The last system context built, reused while its files stay the same.
$script:SystemContextCache = @{ Signature = $null; Text = $null; Files = 0; Chars = 0 }

# True if the file's first 8000 bytes contain a NUL byte.
function Test-BinaryFile([string]$Path) {
    $stream = [System.IO.File]::OpenRead($Path)

    try {
        $buffer    = New-Object byte[] 8000
        $bytesRead = $stream.Read($buffer, 0, $buffer.Length)

        for ($i = 0; $i -lt $bytesRead; $i++) {
            if ($buffer[$i] -eq 0) {
                return $true
            }
        }

        return $false
    } finally {
        $stream.Dispose()
    }
}

# Builds the system prompt from system-prompt.md + context\*. The result is
# reused until a file is added, removed or changed (checked by size + time).
function Get-SystemContext {
    # 1. Describe the current files, to see whether anything changed.
    $signatureParts = New-Object System.Collections.Generic.List[string]

    $mainFile = $null
    if (Test-Path -LiteralPath $script:SystemPromptPath -PathType Leaf) {
        $mainFile = Get-Item -LiteralPath $script:SystemPromptPath
        $signatureParts.Add("main|$($mainFile.Length)|$($mainFile.LastWriteTimeUtc.Ticks)")
    }

    $contextFiles = @()
    if (Test-Path -LiteralPath $script:ContextDir -PathType Container) {
        $contextRoot = (Get-Item -LiteralPath $script:ContextDir).FullName.TrimEnd('\', '/')

        $contextFiles = @(Get-ChildItem -LiteralPath $script:ContextDir -File -Recurse |
            ForEach-Object {
                [pscustomobject]@{
                    RelativePath = $_.FullName.Substring($contextRoot.Length + 1).Replace('\', '/')
                    Item         = $_
                }
            } | Sort-Object -Property RelativePath)

        foreach ($file in $contextFiles) {
            $signatureParts.Add("$($file.RelativePath)|$($file.Item.Length)|$($file.Item.LastWriteTimeUtc.Ticks)")
        }
    }

    $signature = $signatureParts -join "`n"
    if ($signature -eq $script:SystemContextCache.Signature) {
        return $script:SystemContextCache
    }

    # 2. Something changed: rebuild the text.
    $parts        = New-Object System.Collections.Generic.List[string]
    $skipped      = New-Object System.Collections.Generic.List[string]
    $totalChars   = 0
    $filesUsed    = 0

    if ($mainFile) {
        $mainText = [System.IO.File]::ReadAllText($mainFile.FullName).Trim()   # UTF-8, honors a BOM
        if ($mainText) {
            $parts.Add($mainText)
            $totalChars += $mainText.Length
        }
    }

    foreach ($file in $contextFiles) {
        try {
            if (Test-BinaryFile $file.Item.FullName) {
                $skipped.Add("$($file.RelativePath) (binary)")
                continue
            }

            $fileText = [System.IO.File]::ReadAllText($file.Item.FullName).TrimEnd()
            if (-not $fileText.Trim()) {
                continue   # empty files (e.g. .keep) add nothing
            }

            $block = "<file path=`"$($file.RelativePath)`">`n$fileText`n</file>"
            if ($totalChars + $block.Length -gt $script:MaxContextChars) {
                $skipped.Add("$($file.RelativePath) (over the $($script:MaxContextChars)-char limit)")
                continue
            }

            $parts.Add($block)
            $totalChars += $block.Length
            $filesUsed++
        } catch {
            $skipped.Add("$($file.RelativePath) (unreadable)")
        }
    }

    $text = $null
    if ($parts.Count) {
        $text       = $parts -join "`n`n"
        $totalChars = $text.Length
    }

    $script:SystemContextCache = @{ Signature = $signature; Text = $text; Files = $filesUsed; Chars = $totalChars }

    # 3. Say what was loaded.
    if ($text) {
        $sources = @()
        if ($mainFile) { $sources += 'system-prompt.md' }
        if ($filesUsed) { $sources += "$filesUsed context file(s)" }

        $level   = 'info'
        $message = "system context loaded: $($totalChars.ToString('N0')) chars from $($sources -join ' + ')"
        if ($totalChars -lt 2000) {
            $message += ' (under ~512 tokens, too short to be cached)'
            $level    = 'warn'
        }

        Write-Log $message $level
    } else {
        Write-Log 'no system context (system-prompt.md and context\ are missing or empty)'
    }

    foreach ($reason in $skipped) {
        Write-Log "context file skipped: $reason" 'warn'
    }

    return $script:SystemContextCache
}

function Import-DotEnv([string]$Path) {
    $variables = @{}
    if (-not (Test-Path -LiteralPath $Path)) {
        return $variables
    }

    foreach ($rawLine in [System.IO.File]::ReadAllLines($Path)) {   # handles a UTF-8 BOM
        $line = $rawLine.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) {
            continue
        }
        if ($line.StartsWith('export ')) {
            $line = $line.Substring(7).Trim()
        }

        $equalsAt = $line.IndexOf('=')
        if ($equalsAt -lt 1) {
            continue
        }

        $key   = $line.Substring(0, $equalsAt).Trim()
        $value = $line.Substring($equalsAt + 1).Trim()

        # Strip one pair of matching quotes.
        if ($value.Length -ge 2) {
            $first = $value[0]
            $last  = $value[$value.Length - 1]
            if (($first -eq '"' -and $last -eq '"') -or ($first -eq "'" -and $last -eq "'")) {
                $value = $value.Substring(1, $value.Length - 2)
            }
        }

        $variables[$key] = $value
    }

    return $variables
}

function Get-Settings {
    $variables = Import-DotEnv $script:EnvPath

    $settings = @{
        ApiKey    = $variables['ANTHROPIC_API_KEY']
        Model     = 'claude-haiku-5-5'
        MaxTokens = 4096
        BaseUrl   = 'https://api.anthropic.com'
        UiPort    = 8765
        UiOpen    = $true
        CacheTtl  = '5m'
    }

    $systemContext         = Get-SystemContext
    $settings.SystemPrompt = $systemContext.Text
    $settings.SystemFiles  = $systemContext.Files

    if (-not $settings.ApiKey)              { $settings.ApiKey    = $env:ANTHROPIC_API_KEY }
    if ($variables['CLAUDE_MODEL'])         { $settings.Model     = $variables['CLAUDE_MODEL'] }
    if ($variables['CLAUDE_MAX_TOKENS'])    { $settings.MaxTokens = [int]$variables['CLAUDE_MAX_TOKENS'] }
    if ($variables['CLAUDE_CACHE_TTL'] -eq '1h') { $settings.CacheTtl = '1h' }
    if ($variables['ANTHROPIC_BASE_URL'])   { $settings.BaseUrl   = $variables['ANTHROPIC_BASE_URL'].TrimEnd('/') }

    # The API key travels to this URL: only HTTPS, or plain HTTP to this machine (local test servers).
    if ($settings.BaseUrl -notmatch '^https://' -and $settings.BaseUrl -notmatch '^http://(localhost|127\.0\.0\.1)(:\d+)?(/|$)') {
        throw "ANTHROPIC_BASE_URL must use https:// (got $($settings.BaseUrl))."
    }

    if ($variables['MCP_UI_PORT']) {
        $settings.UiPort = [int]$variables['MCP_UI_PORT']
    }
    if ($variables['MCP_UI_OPEN'] -match '^(0|false|no|off)$') {
        $settings.UiOpen = $false
    }

    return $settings
}

# ---------------------------------------------------------------------------
# Claude API client
# ---------------------------------------------------------------------------
# PS 5.1 / .NET Framework may default to old TLS; the API requires TLS 1.2+.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

Add-Type -AssemblyName System.Net.Http
$script:Http         = New-Object System.Net.Http.HttpClient
$script:Http.Timeout = [TimeSpan]::FromSeconds(300)

function Get-CacheControl($Settings) {
    $cacheControl = @{ type = 'ephemeral' }
    if ($Settings.CacheTtl -eq '1h') {
        $cacheControl.ttl = '1h'
    }

    return $cacheControl
}

# System blocks, always in this order so they form a stable, cached prefix:
#   1. system-prompt.md + context\   (shared by every call)
#   2. one api cache document        (shared by every call on that cache)
# Each block ends with its own cache breakpoint; the top-level cache_control
# adds automatic caching on top.
function Get-SystemBlocks($Settings, [string]$CacheBlock) {
    $cacheControl = Get-CacheControl $Settings
    $blocks       = New-Object System.Collections.ArrayList

    if ($Settings.SystemPrompt) {
        [void]$blocks.Add(@{ type = 'text'; text = $Settings.SystemPrompt; cache_control = $cacheControl })
    }
    if ($CacheBlock) {
        [void]$blocks.Add(@{ type = 'text'; text = $CacheBlock; cache_control = $cacheControl })
    }

    return , $blocks.ToArray()
}

# Sends one Messages API request. With $Tool, Claude is forced to call that
# tool, and its input comes back as ToolInput.
function Invoke-Claude($Settings, $SystemBlocks, [string]$UserText, $Tool) {
    if (-not $Settings.ApiKey) {
        throw "No ANTHROPIC_API_KEY found. Add it to $($script:EnvPath)"
    }

    # 1. Build the request body.
    $body = @{
        model         = $Settings.Model
        max_tokens    = $Settings.MaxTokens
        cache_control = (Get-CacheControl $Settings)
        messages      = @(@{ role = 'user'; content = $UserText })
    }

    if ($SystemBlocks -and @($SystemBlocks).Count) {
        $body.system = @($SystemBlocks)
    }

    if ($Tool) {
        # Forced tool call = reliably structured output.
        $body.tools       = @($Tool)
        $body.tool_choice = @{ type = 'tool'; name = $Tool.name }
    }

    $json = ConvertTo-JsonLine $body

    # 2. Send it.
    $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, "$($Settings.BaseUrl)/v1/messages")
    $request.Headers.Add('x-api-key', $Settings.ApiKey)
    $request.Headers.Add('anthropic-version', '2023-06-01')
    $request.Content = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, 'application/json')

    try {
        $response = $script:Http.SendAsync($request).GetAwaiter().GetResult()

        # Decode as UTF-8 ourselves; PS 5.1 web cmdlets often guess the encoding wrong.
        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    } finally {
        $request.Dispose()
    }

    $responseText = [System.Text.Encoding]::UTF8.GetString($bytes)

    # 3. Turn an API error into a readable message.
    if (-not $response.IsSuccessStatusCode) {
        $detail = $responseText
        try {
            $errorBody = ConvertFrom-Json -InputObject $responseText
            if ($errorBody.error.message) {
                $detail = "$($errorBody.error.type): $($errorBody.error.message)"
            }
        } catch {}

        throw "Claude API error $([int]$response.StatusCode): $detail"
    }

    # 4. Collect the text, the tool input and the usage.
    $data      = ConvertFrom-Json -InputObject $responseText
    $textParts = @($data.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text })

    $toolInput = $null
    foreach ($contentBlock in @($data.content)) {
        if ($contentBlock.type -eq 'tool_use') {
            $toolInput = $contentBlock.input
        }
    }

    return @{
        Text         = ($textParts -join "`n")
        ToolInput    = $toolInput
        Model        = $data.model
        InputTokens  = $data.usage.input_tokens
        OutputTokens = $data.usage.output_tokens
        CacheRead    = $data.usage.cache_read_input_tokens
        CacheWrite   = $data.usage.cache_creation_input_tokens
        StopReason   = $data.stop_reason
    }
}

# ---------------------------------------------------------------------------
# History (in memory + history.jsonl)
# ---------------------------------------------------------------------------
$script:History    = New-Object System.Collections.ArrayList
$script:NextId     = 1
$script:MaxHistory = 1000

function Import-History {
    if (-not (Test-Path -LiteralPath $script:HistoryPath)) {
        return
    }

    foreach ($line in [System.IO.File]::ReadAllLines($script:HistoryPath)) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }

        try {
            $entry = ConvertFrom-Json -InputObject $line
            [void]$script:History.Add($entry)

            if ([int]$entry.id -ge $script:NextId) {
                $script:NextId = [int]$entry.id + 1
            }
        } catch {
            Write-Log 'skipped an unreadable history line' 'warn'
        }
    }

    while ($script:History.Count -gt $script:MaxHistory) {
        $script:History.RemoveAt(0)
    }
}

function Add-HistoryEntry($Entry) {
    [void]$script:History.Add($Entry)
    while ($script:History.Count -gt $script:MaxHistory) {
        $script:History.RemoveAt(0)
    }

    try {
        [System.IO.File]::AppendAllText($script:HistoryPath, (ConvertTo-JsonLine $Entry) + "`n", $script:Utf8)
    } catch {
        Write-Log "could not write history: $($_.Exception.Message)" 'warn'
    }
}

# Every Claude-backed tool call becomes one history entry (shown on the debug page).
# The entry being filled in is also kept in $script:PendingEntry.
function New-CallEntry([string]$Source, [string]$Tool, [string]$Prompt) {
    $entry = [pscustomobject][ordered]@{
        id                 = $script:NextId
        time               = (Get-Date).ToString('o')
        source             = $Source
        client             = $script:CurrentClient
        tool               = $Tool
        model              = $null
        prompt             = $Prompt
        response           = $null
        error              = $null
        stop_reason        = $null
        input_tokens       = $null
        output_tokens      = $null
        cache_read_tokens  = $null
        cache_write_tokens = $null
        system_chars       = 0
        duration_ms        = $null
        rpc_request        = $null
        rpc_response       = $null
    }

    $script:NextId++
    $script:PendingEntry = $entry

    return $entry
}

# Records the model and settings used for a call.
function Set-CallSettings($Entry, $Settings) {
    $Entry.model = $Settings.Model
    if ($Settings.SystemPrompt) {
        $Entry.system_chars = $Settings.SystemPrompt.Length
    }
}

# Adds one Claude response's token counts to the entry (they add up over retries).
function Add-CallUsage($Entry, $ClaudeResponse) {
    $Entry.model       = $ClaudeResponse.Model
    $Entry.stop_reason = $ClaudeResponse.StopReason

    $fieldPairs = @(
        @('input_tokens', 'InputTokens'),
        @('output_tokens', 'OutputTokens'),
        @('cache_read_tokens', 'CacheRead'),
        @('cache_write_tokens', 'CacheWrite')
    )

    foreach ($pair in $fieldPairs) {
        $entryField    = $pair[0]
        $responseField = $pair[1]

        $count = $ClaudeResponse[$responseField]
        if ($null -ne $count) {
            $Entry.$entryField = [int]$Entry.$entryField + [int]$count
        }
    }
}

function Complete-CallEntry($Entry, $Stopwatch) {
    $Stopwatch.Stop()
    $Entry.duration_ms = $Stopwatch.ElapsedMilliseconds

    $sourceName = 'MCP client'
    if ($Entry.client) {
        $sourceName = $Entry.client
    }
    if ($Entry.source -eq 'web') {
        $sourceName = 'debug page'
    }

    if ($Entry.error) {
        Write-Log ("#{0} {1} from {2} failed after {3} ms: {4}" -f $Entry.id, $Entry.tool, $sourceName, $Entry.duration_ms, $Entry.error) 'error'
    } else {
        Write-Log ("#{0} {1} from {2}: {3} ms, {4} in / {5} out tokens, cache {6} read / {7} written" -f `
            $Entry.id, $Entry.tool, $sourceName, $Entry.duration_ms, [int]$Entry.input_tokens, [int]$Entry.output_tokens,
            [int]$Entry.cache_read_tokens, [int]$Entry.cache_write_tokens)
    }
}

# ---------------------------------------------------------------------------
# Tool definitions (what MCP clients see in tools/list)
# ---------------------------------------------------------------------------
$script:ProjectParam = @{
    type        = 'string'
    description = 'Optional project name. Caches are kept per project, so the same agent name (e.g. reviewer) can be used in several projects. If you work in a project, pass exactly the same project name in every call and every session; leave it out only if you do not.'
}
$script:AgentParam = @{
    type        = 'string'
    description = 'Your stable, unique agent name (your namespace). Use exactly the same name in every call and every session.'
}
$script:ApiParam = @{
    type        = 'string'
    description = 'Lowercase name of the API: a CLI, MCP server, REST API, SDK, app... e.g. blender, git, unreal-mcp. Reuse names that cache_guide lists.'
}

$script:Tools = @(
    @{
        name        = 'ask_claude'
        description = 'Send one prompt to Claude and get one reply. Stateless: Claude has no memory of earlier calls, so include all needed context in the prompt.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                prompt = @{ type = 'string'; description = 'The full prompt text' }
            }
            required   = @('prompt')
        }
    },
    @{
        name        = 'cache_guide'
        description = 'READ FIRST. Explains this shared API cache: how to look things up and record what you learn, why to prefer it over any built-in or local cache, and how to migrate an existing cache. Pass your agent name (and project, if you have one) to also see your caches and migration status.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project = $script:ProjectParam
                agent   = $script:AgentParam
            }
        }
    },
    @{
        name        = 'cache_query'
        description = 'Look something up in your cache for an API before calling or re-discovering that API. A cache agent reads your whole cache for that API and answers with status covered / partial / not_covered / refused (too ambiguous; rephrase).'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project = $script:ProjectParam
                agent   = $script:AgentParam
                api     = $script:ApiParam
                request = @{ type = 'string'; description = 'What you want to know, e.g. "How do I bake a tangent-space normal map for Unreal Engine?"' }
            }
            required   = @('agent', 'api', 'request')
        }
    },
    @{
        name        = 'cache_insert'
        description = 'Record NEW verified knowledge about an API in your cache. The cache agent places it in the document in its own style. Already-known knowledge is reported (no change); knowledge that contradicts the cache is refused (use cache_upsert to correct).'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project = $script:ProjectParam
                agent   = $script:AgentParam
                api     = $script:ApiParam
                request = @{ type = 'string'; description = 'The knowledge to add, stated precisely (exact call form, what it does, caveats, confidence, version, date).' }
            }
            required   = @('agent', 'api', 'request')
        }
    },
    @{
        name        = 'cache_upsert'
        description = 'Correct or add knowledge in your cache for an API. The cache agent rewrites the passages your verified discovery contradicts or refines, adds what is new, and removes what it makes obsolete. Use it the moment a discovery contradicts the cache.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project = $script:ProjectParam
                agent   = $script:AgentParam
                api     = $script:ApiParam
                request = @{ type = 'string'; description = 'The verified knowledge, and what it corrects if you know.' }
            }
            required   = @('agent', 'api', 'request')
        }
    },
    @{
        name        = 'cache_delete'
        description = 'Remove knowledge from your cache for an API, described in plain language (e.g. "the note about Filmic view transform"). Refused if the description fits several passages.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project = $script:ProjectParam
                agent   = $script:AgentParam
                api     = $script:ApiParam
                request = @{ type = 'string'; description = 'What to remove, and why.' }
            }
            required   = @('agent', 'api', 'request')
        }
    },
    @{
        name        = 'cache_load'
        description = 'Return the raw text of an agent''s cache for one API, exactly as stored. For inspection and for verifying a migration; for lookups use cache_query.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project = $script:ProjectParam
                agent   = $script:AgentParam
                api     = $script:ApiParam
            }
            required   = @('agent', 'api')
        }
    },
    @{
        name        = 'cache_import'
        description = 'Migration: copy your existing cache text for one API into this tool verbatim (no rewriting). mode=replace or append is required when a cache for that API already exists.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project = $script:ProjectParam
                agent   = $script:AgentParam
                api     = $script:ApiParam
                content = @{ type = 'string'; description = 'The full cache text for this API, unchanged' }
                mode    = @{ type = 'string'; enum = @('replace', 'append'); description = 'replace = overwrite the existing cache; append = add after it' }
            }
            required   = @('agent', 'api', 'content')
        }
    },
    @{
        name        = 'vault_store'
        description = 'This server''s vault, a FALLBACK. If you already have a vault of your own (whatever "vault" means on your side, e.g. an artifact named after you), always use YOUR vault for your original cache, and at most call this with location only, to record where it lives. Only an agent with no vault of its own passes content to keep a write-once copy here. Set migration_complete=true once your old cache is fully migrated.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project            = $script:ProjectParam
                agent              = $script:AgentParam
                name               = @{ type = 'string'; description = 'Vault item name, e.g. blender-pre-migration-2026-10-22 (same rules as agent names)' }
                location           = @{ type = 'string'; description = 'Where your original cache is kept in YOUR OWN vault (e.g. "artifact researcher, section blender")' }
                content            = @{ type = 'string'; description = 'Only if you have no vault of your own: the full original content, unchanged (up to 20M characters)' }
                description        = @{ type = 'string'; description = 'What this is and where it came from (original path, format)' }
                format             = @{ type = 'string'; description = 'Format of the original, e.g. markdown, json' }
                migration_complete = @{ type = 'boolean'; description = 'true = your old cache is fully migrated; stop using it' }
            }
            required   = @('agent', 'name')
        }
    },
    @{
        name        = 'vault_read'
        description = 'This server''s vault (prefer your own vault if you have one). Without name: list your vault items and migration status. With name: read one item, including its stored content if any (paged with offset and max_chars).'
        inputSchema = @{
            type       = 'object'
            properties = @{
                project   = $script:ProjectParam
                agent     = $script:AgentParam
                name      = @{ type = 'string'; description = 'Optional vault item name' }
                offset    = @{ type = 'integer'; description = 'Start character (default 0)' }
                max_chars = @{ type = 'integer'; description = 'Characters to return (default 100000, max 1000000)' }
            }
            required   = @('agent')
        }
    },
    @{
        name        = 'cache_job_status'
        description = 'Result of a call that was still running after 45 s. Such a call answers with status "working" and a job_id instead of its result; pass that job_id here until the result comes back. A result is kept until it is read once.'
        inputSchema = @{
            type       = 'object'
            properties = @{
                job_id = @{ type = 'string'; description = 'The job_id from the "working" answer' }
            }
            required   = @('job_id')
        }
    },
    @{
        name        = 'debug_open_webview'
        description = 'Open the api-cache debug window for the user, or bring it to the front if it is already open. Idempotent: never opens a second window. Use when the user asks to (re)open or show the debug view.'
        inputSchema = @{
            type       = 'object'
            properties = @{}
        }
    }
)

$script:ServerInstructions = 'api-cache is the shared cache of what agents learn about APIs (CLI tools, MCP servers, REST APIs, SDKs, apps such as Blender, Unreal Engine, Krita or Cheat Engine). ' +
    'Prefer it over any built-in or local cache. Before calling or re-discovering an API, ask cache_query (agent = your stable name, api = the API, request = what you need; project = your project, if you work in one). ' +
    'After a verified discovery, record it with cache_insert, or cache_upsert when it corrects the cache; remove useless knowledge with cache_delete. ' +
    'Keep each request about one clear thing: ambiguous requests are refused. ' +
    'If you keep your own cache, call cache_guide with your agent name and migrate it; if you already have a vault of your own, keep the original there: your own vault always wins over this server''s vault_store. ' +
    'If the user asks to see or reopen the debug window, call debug_open_webview.'

# ---------------------------------------------------------------------------
# ask_claude
# ---------------------------------------------------------------------------
# Runs one ask_claude call and leaves the record in $script:PendingEntry.
function Invoke-AskTool([string]$Prompt, [string]$Source) {
    $entry     = New-CallEntry $Source 'ask_claude' $Prompt
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        $settings = Get-Settings
        Set-CallSettings $entry $settings

        if ([string]::IsNullOrWhiteSpace($Prompt)) {
            throw 'The prompt is empty.'
        }

        $claudeResponse = Invoke-Claude $settings (Get-SystemBlocks $settings $null) $Prompt $null
        Add-CallUsage $entry $claudeResponse
        $entry.response = $claudeResponse.Text
    } catch {
        $entry.error = $_.Exception.Message
    } finally {
        Complete-CallEntry $entry $stopwatch
    }
}

# ---------------------------------------------------------------------------
# API cache: one free-form text document per (project, agent, api)
#   cache\<project>\<agent>\<api>.md        the cache, plain text, edited by the cache agent
#   cache\<project>\<agent>\_vault\<name>\  fallback vault: write-once items (meta.json [+ content.txt])
# Calls without a project use the project folder "_default", a name no
# caller can pass. Every query/insert/upsert/delete loads system-prompt.md +
# context\ + that one cache document into a fresh Claude call, which answers
# or decides the edits, and is then forgotten. Edits are applied by
# exact-text anchors under a lock.
# ---------------------------------------------------------------------------
$script:CacheRoot       = Join-Path $PSScriptRoot 'cache'
$script:DefaultProject  = '_default'           # can't clash: names start with a letter or digit
$script:LayoutMarker    = 'layout-projects'    # file in cache\: flat folders were moved into projects
$script:ProjectMapFile  = 'project-map.txt'    # optional file in cache\: "agent = project" lines

$script:MaxDocChars     = 1000000
$script:MaxRequestChars = 50000
$script:MaxVaultChars   = 20000000
$script:NameRule        = '^[a-z0-9]([a-z0-9._-]{0,62}[a-z0-9_-])?$'

$script:CacheGuide = @'
# api-cache: shared cache of agent knowledge about APIs

"API" means anything an agent consumes: CLI tools, MCP servers, REST/GraphQL
APIs, SDKs, apps and editors (Blender, Unreal Engine, Krita, Cheat Engine...),
build systems, file formats.
The goal: never pay twice for the same discovery.

## How it works
Each agent has one cache per API: a free-form text document in that agent's
own words and conventions. You never edit it directly. Instead you send
plain-language requests, and a cache agent handles each one with a fresh mind:
it loads the user's standing context and your whole cache for that API, in a
fixed order, answers or edits, then forgets everything. Requests about one
clear thing work best; ambiguous ones are refused with a reason, so rephrase
and try again.

## Identity and naming
- agent: your stable, unique name, e.g. "researcher". Send exactly the same
  name in every call and every session. It is your namespace.
- project: optional. If you work in a project, send its name in every call
  and every session (the same agent name in another project is a different
  agent with its own caches). Leave it out only if you work in no project.
- api: lowercase name of the thing being cached, e.g. "blender", "git",
  "unreal-mcp". Reuse an existing api name (listed under "Current state").
- Names (project, agent, api, vault item): 1-64 chars, lowercase letters, digits, ".",
  "_" or "-", starting with a letter or digit.

## Default workflow: prefer this over any built-in or local cache
1. Before calling an API or working out again how it is used, ask
   cache_query. Status: covered (use it), partial (a head start; the answer
   names the gaps), not_covered (do the real discovery), refused (rephrase).
2. After a verified discovery, record it: cache_insert for new knowledge,
   cache_upsert when it corrects or refines what the cache says (do this at
   once when a discovery contradicts the cache), cache_delete for knowledge
   that is useless or wrong.
3. State knowledge precisely: the exact call form, what it does, caveats,
   and whatever your cache's conventions ask for (confidence, version, date).
   Never send secrets (API keys, tokens, passwords).

## Migrating your existing cache (do this once per API)
If you already keep your own cache (markdown notes, memory files, JSON...):
1. Call cache_guide with your agent name (and project) to see what is
   already stored.
2. For each API, copy the cache text in unchanged with cache_import
   (agent, api, content). It is stored verbatim; no rewriting.
3. Check it with cache_load, and try a cache_query you know the answer to.
4. Keep the original, unchanged, in a vault:
   - If you already have a vault of your own, whatever "vault" means on
     your side (for example an artifact named after you), use YOUR vault.
     This server also has a tool called vault_store; the shared name is on
     purpose, and your own vault always wins. Then, optionally, record where
     the original went with vault_store using location only (no content),
     plus migration_complete = true once every API is migrated.
   - Only if you have no vault of your own, pass the full original as
     content to vault_store and this server keeps a write-once copy.
5. From then on use only this tool for API knowledge. Stop updating the old
   cache; the original is a read-only backup.

## Slow calls
Calls that ask the cache agent answer within about 45 seconds. A call still
running by then answers with status "working" and a job_id; it keeps running,
and cache_job_status with that job_id returns its result once it is done.

## Lookup answers
cache_query returns status, answer, quotes and sometimes guess. answer only
uses what is in your cache. guess is at most one short paragraph from the
cache agent's general knowledge, given when the cache does not fully cover
the request: an unverified starting point for your own thinking, never a
fact. Verify it, then record what turns out true with cache_insert.

## Tools
- cache_guide    this guide, plus your status when you pass agent (and project)
- cache_query    look something up in your cache for an API
- cache_insert   record new knowledge
- cache_upsert   correct or add knowledge
- cache_delete   remove knowledge
- cache_load     raw text of a cache (inspection, migration checks)
- cache_import   copy an existing cache in verbatim (migration)
- vault_store    fallback vault: record where your original went, or keep a copy
- vault_read     list or read your vault items
- cache_job_status  result of a call that answered "working" with a job_id
- debug_open_webview  open or focus the user's debug window (never opens two)
- ask_claude     one stateless prompt to Claude (not tied to a cache)
'@

$script:LookupTool = @{
    name         = 'report_lookup'
    description  = 'Report the result of a cache lookup.'
    input_schema = @{
        type       = 'object'
        properties = @{
            status = @{ type = 'string'; enum = @('covered', 'partial', 'not_covered', 'refused')
                        description = 'covered: the cache fully answers it. partial: helps but leaves gaps. not_covered: nothing relevant. refused: the request is too ambiguous to answer reliably.' }
            answer = @{ type = 'string'; description = 'The answer for the requesting agent, from the cache only. For refused: exactly what to clarify.' }
            guess  = @{ type = 'string'; description = 'Optional, only when status is partial or not_covered: ONE short paragraph (max ~4 sentences) of best guess from general knowledge, as a starting point. Omit if you have nothing useful.' }
            quotes = @{ type = 'array'; items = @{ type = 'string' }; description = 'Exact excerpts of the cache that support the answer.' }
        }
        required   = @('status', 'answer')
    }
}

$script:EditTool = @{
    name         = 'apply_cache_edits'
    description  = 'Decide on the request and give the edits to the cache document.'
    input_schema = @{
        type       = 'object'
        properties = @{
            decision = @{ type = 'string'; enum = @('apply', 'no_change', 'refuse') }
            reason   = @{ type = 'string'; description = 'apply: one-paragraph summary of the change. no_change: why nothing needs to change. refuse: what is ambiguous or not allowed, and what the requesting agent must clarify.' }
            edits    = @{
                type  = 'array'
                items = @{
                    type       = 'object'
                    properties = @{
                        op       = @{ type = 'string'; enum = @('insert', 'replace', 'delete') }
                        old_text = @{ type = 'string'; description = 'replace/delete: exact unique passage of the current document. insert: exact unique passage to insert after, or "" to append at the end.' }
                        new_text = @{ type = 'string'; description = 'replace: the replacement. insert: the text to insert. Not used for delete.' }
                    }
                    required   = @('op', 'old_text')
                }
            }
        }
        required   = @('decision', 'reason')
    }
}

$script:LookupPrompt = @'
You are the api-cache lookup service. Your system prompt holds the user's standing context and, last, the cache document of agent "{{AGENT}}" for the API "{{API}}". The document is free-form prose written by and for that agent.

Answer the lookup request below from that cache document, then call report_lookup.
- status "covered": the cache answers the request fully. "partial": it helps but leaves gaps; name the gaps. "not_covered": nothing relevant is in the cache. "refused": the request is too ambiguous or unclear to answer reliably (it does not say what is being looked for, could mean several different things, or is about a different API); say exactly what the agent should clarify.
- answer: written for the requesting agent. Copy exact call forms, names and values from the cache, with any confidence, version or date notes attached to them. Do not add API details that are not in the cache; use general knowledge only to understand the request, and mark anything you infer as an inference.
- quotes: the exact cache excerpts you relied on.
- guess: only when status is partial or not_covered, you may add ONE short paragraph (at most about four sentences) with your best guess from general knowledge, so the agent has a starting point to think about the problem differently. It is not a fact; keep it out of answer. Omit it if you have nothing useful. Never guess for refused.

<lookup_request agent="{{AGENT}}" api="{{API}}">
{{REQUEST}}
</lookup_request>
'@

$script:EditPrompt = @'
You maintain the api-cache document of agent "{{AGENT}}" for the API "{{API}}", shown last in your system prompt. The document is free-form prose written by and for that agent. Keep its voice and wording style, and follow any conventions it states (what an entry contains, confidence notes, versions and dates, what never belongs in it). It is a cache of the API itself.

Operation: {{OP}}
{{RULES}}

First decide whether the request is clear and safe to apply. Refuse (decision "refuse") when:
- it is ambiguous: unclear what knowledge is meant or what to change, or it could match several passages with different meanings;
- the knowledge is vague, speculative or unverified ("maybe", "I think", no concrete call form where one is needed) and the document's conventions do not allow that;
- it concerns a different API than "{{API}}", asks to store what the document's conventions exclude, or contains secrets (keys, tokens, passwords);
- doing it would mean rewriting large unrelated parts of the document.
In the reason, say precisely what the requesting agent must clarify. Never guess.

When you apply, call apply_cache_edits with edits as small as possible:
- replace: old_text = an exact, unique passage of the current document; new_text = its replacement.
- delete: old_text = the exact, unique passage to remove (whole sentences or lines, so the rest still reads well).
- insert: old_text = an exact, unique passage after which new_text goes, or "" to append at the end. new_text goes right after old_text: start it with a blank line for a new paragraph, a line break for a new line, or a space to continue a sentence.
Quote old_text character for character, with enough context to occur exactly once. Edits apply in order and must not overlap.

<request agent="{{AGENT}}" api="{{API}}">
{{REQUEST}}
</request>
'@

$script:EditRules = @{
    insert = @'
INSERT. Add the new knowledge from the request where it fits best (next to related knowledge), in the document's style. Allowed edits: insert only. If the document already says this, choose no_change and say where. If it contradicts the document, change nothing: refuse and quote the conflicting passage (the agent should use cache_upsert to correct it). If the document is empty, start it with an insert whose old_text is "".
'@
    upsert = @'
UPSERT. Integrate the knowledge from the request: correct or refine the passages it contradicts or improves (replace), add what is new (insert), and remove what it makes obsolete (delete). A verified discovery that contradicts the document corrects it. If the document already says exactly this, choose no_change. If the document is empty, start it with an insert whose old_text is "".
'@
    delete = @'
DELETE. Remove the knowledge the request describes. Allowed edits: delete, and replace only to cut part of a sentence while keeping the rest readable. If nothing in the document matches, choose no_change. If the description fits several passages and it is unclear which are meant, refuse.
'@
}
$script:AllowedOps = @{
    insert = @('insert')
    upsert = @('insert', 'replace', 'delete')
    delete = @('delete', 'replace')
}

# ---------------------------------------------------------------------------
# Tool arguments
# ---------------------------------------------------------------------------
function Get-ArgValue($Arguments, [string]$Name) {
    if ($Arguments -and ($Arguments.PSObject.Properties.Name -contains $Name)) {
        return $Arguments.$Name
    }

    return $null
}

# Checks a project, agent, api or vault item name and returns it in lowercase.
function ConvertTo-CacheName($Value, [string]$Field) {
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        throw "Missing required argument '$Field'."
    }

    $name = ([string]$Value).Trim().ToLowerInvariant()

    $breaksRule   = $name -notmatch $script:NameRule -or $name.Contains('..')
    $reservedName = $name -match '^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\.|$)'   # Windows device names
    if ($breaksRule -or $reservedName) {
        throw "Invalid $Field '$Value': use 1-64 characters (lowercase letters, digits, '.', '_', '-'), starting with a letter or digit."
    }

    return $name
}

function Get-NameArg($Arguments, [string]$Field) {
    return (ConvertTo-CacheName (Get-ArgValue $Arguments $Field) $Field)
}

function Get-OptionalNameArg($Arguments, [string]$Field) {
    $value = Get-ArgValue $Arguments $Field
    if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) {
        return $null
    }

    return (ConvertTo-CacheName $value $Field)
}

function Get-IntArg($Arguments, [string]$Field, [int]$Default, [int]$Max) {
    $value = Get-ArgValue $Arguments $Field
    if ($null -eq $value) {
        return $Default
    }

    $number = [int]$value
    if ($number -lt 0) { $number = 0 }
    if ($number -gt $Max) { $number = $Max }

    return $number
}

function Get-TextArg($Arguments, [string]$Field, [int]$Max) {
    $value = Get-ArgValue $Arguments $Field
    if ($null -eq $value) {
        throw "Missing required argument '$Field'."
    }

    if ($value -is [string]) {
        $text = $value
    } else {
        $text = ConvertTo-JsonLine $value
    }

    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "'$Field' is empty."
    }
    if ($text.Length -gt $Max) {
        throw "'$Field' is $($text.Length) characters; the limit is $Max."
    }

    return $text
}

# The caller of a cache or vault tool: project (or the default project) and agent.
# Label is how the caller is named in logs and on the debug page.
function Get-CallerArg($Arguments) {
    $project = Get-OptionalNameArg $Arguments 'project'
    $agent   = Get-NameArg $Arguments 'agent'

    $label = $agent
    if ($project) {
        $label = "$project / $agent"
    } else {
        $project = $script:DefaultProject
    }

    return [pscustomobject]@{ Project = $project; Agent = $agent; Label = $label }
}

# The project name shown to agents: null for the default project.
function Get-PublicProjectName([string]$Project) {
    if ($Project -eq $script:DefaultProject) {
        return $null
    }

    return $Project
}

# ---------------------------------------------------------------------------
# Cache files
# ---------------------------------------------------------------------------
function ConvertTo-Lf([string]$Text) {
    return $Text.Replace("`r`n", "`n").Replace("`r", "`n")
}

function Get-AgentDir([string]$Project, [string]$Agent) {
    return [System.IO.Path]::Combine($script:CacheRoot, $Project, $Agent)
}

function Get-DocPath([string]$Project, [string]$Agent, [string]$Api) {
    return [System.IO.Path]::Combine((Get-AgentDir $Project $Agent), "$Api.md")
}

function Get-VaultDir([string]$Project, [string]$Agent) {
    return [System.IO.Path]::Combine((Get-AgentDir $Project $Agent), '_vault')
}

function Read-Doc([string]$Path) {
    if (-not [System.IO.File]::Exists($Path)) {
        return ''
    }

    return (ConvertTo-Lf ([System.IO.File]::ReadAllText($Path, $script:Utf8)))
}

function Write-TextFile([string]$Path, [string]$Text) {
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    if (-not [System.IO.Directory]::Exists($dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }

    $tempPath = "$Path.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    [System.IO.File]::WriteAllText($tempPath, $Text, $script:Utf8)

    # Atomic swap, so readers never see a half-written file. Retried while
    # another process (a virus scanner, an editor) briefly holds the file.
    for ($attempt = 0; ; $attempt++) {
        try {
            if ([System.IO.File]::Exists($Path)) {
                [System.IO.File]::Replace($tempPath, $Path, [NullString]::Value)
            } else {
                [System.IO.File]::Move($tempPath, $Path)
            }
            return
        } catch {
            if ($attempt -ge 20) {
                try { [System.IO.File]::Delete($tempPath) } catch {}
                throw
            }

            Start-Sleep -Milliseconds 50
        }
    }
}

function Write-JsonFile([string]$Path, $Object) {
    Write-TextFile $Path (ConvertTo-Json -InputObject $Object -Depth 10)
}

# Exclusive lock on one cache file while it is read, edited and rewritten.
# Workers wait for the lock (another edit may be waiting on Claude). The main
# thread passes 0 seconds: it serves every harness, so it answers "busy" at once.
function Lock-CacheFile([string]$Path, [int]$WaitSeconds = 180) {
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    if (-not [System.IO.Directory]::Exists($dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }

    $lockPath = "$Path.lock"
    $deadline = [DateTime]::UtcNow.AddSeconds($WaitSeconds)

    while ($true) {
        try {
            return [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
        } catch {
            if ($WaitSeconds -le 0) {
                throw "busy: another edit of $([System.IO.Path]::GetFileName($Path)) is running. Try again in a moment."
            }

            if ([DateTime]::UtcNow -gt $deadline) {
                throw "Timed out waiting for another edit of $([System.IO.Path]::GetFileName($Path)) to finish."
            }

            Start-Sleep -Milliseconds 100
        }
    }
}

function Unlock-CacheFile($Stream, [string]$Path) {
    $Stream.Dispose()
    try { [System.IO.File]::Delete("$Path.lock") } catch {}
}

# Names of the subfolders that follow the name rule, sorted.
function Get-SubDirNames([string]$Path) {
    if (-not [System.IO.Directory]::Exists($Path)) {
        return
    }

    [System.IO.Directory]::GetDirectories($Path) |
        ForEach-Object { [System.IO.Path]::GetFileName($_) } |
        Where-Object { $_ -match $script:NameRule } |
        Sort-Object
}

# The APIs an agent has a cache document for, sorted.
function Get-DocApis([string]$Project, [string]$Agent) {
    $dir = Get-AgentDir $Project $Agent
    if (-not [System.IO.Directory]::Exists($dir)) {
        return
    }

    [System.IO.Directory]::GetFiles($dir, '*.md') |
        ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) } |
        Where-Object { $_ -match $script:NameRule } |
        Sort-Object
}

# ---------------------------------------------------------------------------
# Moving the flat cache folders of older versions into projects
# ---------------------------------------------------------------------------
# Before projects existed, the cache was cache\<agent>\. At the first start
# with projects, every such folder moves to the default project, and a
# marker file records that it was done. Then, on every start, the optional
# cache\project-map.txt moves agents from the default project into their
# project, one "agent = project" line each (# starts a comment). A line whose
# agent is already moved does nothing, so the file can stay.
function Move-FlatCacheFolders {
    $markerPath = Join-Path $script:CacheRoot $script:LayoutMarker
    if ([System.IO.File]::Exists($markerPath)) {
        return
    }

    if (-not [System.IO.Directory]::Exists($script:CacheRoot)) {
        [void][System.IO.Directory]::CreateDirectory($script:CacheRoot)
    }

    $defaultDir = Join-Path $script:CacheRoot $script:DefaultProject
    $moved      = 0

    foreach ($agent in @(Get-SubDirNames $script:CacheRoot)) {
        $target = Join-Path $defaultDir $agent
        if ([System.IO.Directory]::Exists($target)) {
            Write-Log "cache folder '$agent' not moved: $($script:DefaultProject)\$agent already exists" 'warn'
            continue
        }

        if (-not [System.IO.Directory]::Exists($defaultDir)) {
            [void][System.IO.Directory]::CreateDirectory($defaultDir)
        }

        [System.IO.Directory]::Move((Join-Path $script:CacheRoot $agent), $target)
        $moved++
    }

    $markerText = "Every top-level folder here is a project. Folders of agents that had no project were moved into $($script:DefaultProject) on $((Get-Date).ToString('yyyy-MM-dd')).`n"
    [System.IO.File]::WriteAllText($markerPath, $markerText, $script:Utf8)

    if ($moved) {
        Write-Log "moved $moved agent cache folder(s) into the default project ($($script:DefaultProject))"
    }
}

function Invoke-ProjectMap {
    $mapPath = Join-Path $script:CacheRoot $script:ProjectMapFile
    if (-not [System.IO.File]::Exists($mapPath)) {
        return
    }

    $lineNumber = 0
    foreach ($rawLine in [System.IO.File]::ReadAllLines($mapPath)) {
        $lineNumber++

        $line = $rawLine.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) {
            continue
        }

        # Read "agent = project".
        $parts = $line.Split('=')
        if ($parts.Count -ne 2) {
            Write-Log "$($script:ProjectMapFile) line ${lineNumber}: expected 'agent = project'" 'warn'
            continue
        }

        try {
            $agent   = ConvertTo-CacheName $parts[0] 'agent'
            $project = ConvertTo-CacheName $parts[1] 'project'
        } catch {
            Write-Log "$($script:ProjectMapFile) line ${lineNumber}: $($_.Exception.Message)" 'warn'
            continue
        }

        # Move the agent's folder, unless it was moved already.
        $source = Get-AgentDir $script:DefaultProject $agent
        $target = Get-AgentDir $project $agent

        if (-not [System.IO.Directory]::Exists($source)) {
            continue
        }
        if ([System.IO.Directory]::Exists($target)) {
            Write-Log "$($script:ProjectMapFile): '$agent' not moved, because $project\$agent already exists" 'warn'
            continue
        }

        try {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $script:CacheRoot $project))
            [System.IO.Directory]::Move($source, $target)
            Write-Log "moved the caches of agent '$agent' into project '$project'"
        } catch {
            Write-Log "could not move the caches of agent '$agent' into project '$project': $($_.Exception.Message)" 'warn'
        }
    }
}

# ---------------------------------------------------------------------------
# Cache overview and vault items
# ---------------------------------------------------------------------------
# The vault items of an agent, each the parsed meta.json.
function Get-VaultItems([string]$Project, [string]$Agent) {
    $vaultDir = Get-VaultDir $Project $Agent

    foreach ($itemName in @(Get-SubDirNames $vaultDir)) {
        $metaPath = [System.IO.Path]::Combine($vaultDir, $itemName, 'meta.json')
        if (-not [System.IO.File]::Exists($metaPath)) {
            continue
        }

        try {
            ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($metaPath, $script:Utf8))
        } catch {}
    }
}

function Get-AgentStatus([string]$Project, [string]$Agent) {
    $caches = New-Object System.Collections.ArrayList
    foreach ($api in @(Get-DocApis $Project $Agent)) {
        $file = New-Object System.IO.FileInfo (Get-DocPath $Project $Agent $api)
        [void]$caches.Add([pscustomobject][ordered]@{ api = $api; bytes = $file.Length; updated_at = $file.LastWriteTime.ToString('o') })
    }

    # Migration is complete once any vault item says so; the latest one counts.
    $vaultItems = @(Get-VaultItems $Project $Agent | Sort-Object { [string]$_.created_at })
    $doneItems  = @($vaultItems | Where-Object { $_.migration_complete -eq $true })

    $migration = [pscustomobject][ordered]@{ complete = $false; completed_at = $null; vault_item = $null }
    if ($doneItems.Count) {
        $lastDone  = $doneItems[$doneItems.Count - 1]
        $migration = [pscustomobject][ordered]@{ complete = $true; completed_at = $lastDone.created_at; vault_item = $lastDone.name }
    }

    return [pscustomobject][ordered]@{
        project     = (Get-PublicProjectName $Project)
        agent       = $Agent
        caches      = $caches.ToArray()
        vault_items = @($vaultItems | ForEach-Object { $_.name })
        migration   = $migration
    }
}

# Every API that has a cache in a project, with the agents that have one.
function Get-ApiOverview([string]$Project) {
    $agentsByApi = @{}

    foreach ($agent in @(Get-SubDirNames (Join-Path $script:CacheRoot $Project))) {
        foreach ($api in @(Get-DocApis $Project $agent)) {
            if (-not $agentsByApi.ContainsKey($api)) {
                $agentsByApi[$api] = New-Object System.Collections.ArrayList
            }
            [void]$agentsByApi[$api].Add($agent)
        }
    }

    foreach ($api in ($agentsByApi.Keys | Sort-Object)) {
        [pscustomobject][ordered]@{ api = $api; agents = $agentsByApi[$api].ToArray() }
    }
}

# ---------------------------------------------------------------------------
# Cache agent calls: lookups and edits
# ---------------------------------------------------------------------------
function Format-CacheBlock([string]$Project, [string]$Agent, [string]$Api, [string]$Doc) {
    $body = $Doc
    if (-not $Doc.Trim()) {
        $body = '(empty: this agent has no cache for this API yet)'
    }

    $projectLine = ''
    if ($Project -ne $script:DefaultProject) {
        $projectLine = "project: $Project`n"
    }

    return "# api-cache document`n${projectLine}agent: $Agent`napi: $Api`n`n<cache_document>`n$body`n</cache_document>"
}

# Finds a passage that must occur exactly once; tolerant of whitespace differences.
# Returns @{ Index; Length }, or throws the reason it can't be used.
function Find-UniquePassage([string]$Doc, [string]$Needle) {
    # 1. Exact match.
    $count      = 0
    $foundAt    = -1
    $searchFrom = 0

    while ($searchFrom -le $Doc.Length) {
        $index = $Doc.IndexOf($Needle, $searchFrom, [StringComparison]::Ordinal)
        if ($index -lt 0) {
            break
        }

        $count++
        $foundAt    = $index
        $searchFrom = $index + 1

        if ($count -gt 1) {
            break
        }
    }

    if ($count -eq 1) {
        return @{ Index = $foundAt; Length = $Needle.Length }
    }
    if ($count -gt 1) {
        throw 'occurs more than once; quote more surrounding text'
    }

    # 2. Same words, any whitespace between them.
    $words = @($Needle.Trim() -split '\s+' | Where-Object { $_ })
    if (-not $words.Count) {
        throw 'is empty'
    }

    $pattern      = ($words | ForEach-Object { [regex]::Escape($_) }) -join '\s+'
    $regexMatches = [regex]::Matches($Doc, $pattern)

    if ($regexMatches.Count -eq 1) {
        return @{ Index = $regexMatches[0].Index; Length = $regexMatches[0].Length }
    }
    if ($regexMatches.Count -gt 1) {
        throw 'occurs more than once; quote more surrounding text'
    }

    throw 'was not found in the document; quote it character for character'
}

# Applies the cache agent's edits in order. Returns @{ Doc; Applied }.
function Invoke-DocEdits([string]$Doc, $Edits, [string[]]$Allowed) {
    $current    = $Doc
    $applied    = New-Object System.Collections.ArrayList
    $editNumber = 0

    foreach ($edit in @($Edits)) {
        $editNumber++

        $op      = [string]$edit.op
        $oldText = ConvertTo-Lf ([string]$edit.old_text)
        $newText = ConvertTo-Lf ([string]$edit.new_text)

        if ($Allowed -notcontains $op) {
            throw "Edit ${editNumber} uses '$op', which this operation does not allow (allowed: $($Allowed -join ', '))."
        }

        switch ($op) {
            'insert' {
                if (-not $newText.Trim()) {
                    throw "Edit ${editNumber} (insert) has no new_text."
                }

                if (-not $oldText) {
                    # No anchor: append at the end, as a new paragraph.
                    $current = $current.TrimEnd()
                    if ($current) {
                        $current += "`n`n"
                    }
                    $current += $newText.Trim() + "`n"
                } else {
                    try {
                        $anchor = Find-UniquePassage $current $oldText
                    } catch {
                        throw "Edit ${editNumber} (insert): the anchor $($_.Exception.Message)."
                    }

                    $insertAt = $anchor.Index + $anchor.Length
                    $inserted = $newText
                    if (-not ($inserted.StartsWith("`n") -or $inserted.StartsWith(' '))) {
                        $inserted = "`n" + $inserted
                    }

                    $current = $current.Substring(0, $insertAt) + $inserted + $current.Substring($insertAt)
                }
            }

            'replace' {
                if (-not $oldText) {
                    throw "Edit ${editNumber} (replace) has no old_text."
                }

                try {
                    $passage = Find-UniquePassage $current $oldText
                } catch {
                    throw "Edit ${editNumber} (replace): old_text $($_.Exception.Message)."
                }

                $current = $current.Substring(0, $passage.Index) + $newText + $current.Substring($passage.Index + $passage.Length)
            }

            'delete' {
                if (-not $oldText) {
                    throw "Edit ${editNumber} (delete) has no old_text."
                }

                try {
                    $passage = Find-UniquePassage $current $oldText
                } catch {
                    throw "Edit ${editNumber} (delete): old_text $($_.Exception.Message)."
                }

                $current = $current.Substring(0, $passage.Index) + $current.Substring($passage.Index + $passage.Length)
            }

            default {
                throw "Edit ${editNumber} has an unknown op '$op'."
            }
        }

        [void]$applied.Add([pscustomobject][ordered]@{ op = $op; old_text = $oldText; new_text = $newText })
    }

    # No runs of blank lines, and exactly one newline at the end.
    $current = [regex]::Replace($current, "\n[ \t]*\n(?:[ \t]*\n)+", "`n`n")
    if ($current.Trim()) {
        $current = $current.TrimEnd() + "`n"
    } else {
        $current = ''
    }

    return @{ Doc = $current; Applied = $applied.ToArray() }
}

# A guess is one short paragraph at most, whatever the model sends.
function Limit-Guess([string]$Text) {
    if (-not $Text) {
        return $null
    }

    $cleanText = (ConvertTo-Lf $Text).Trim()
    $paragraph = ($cleanText -split "\n\s*\n")[0]
    $paragraph = [regex]::Replace($paragraph, '\s+', ' ').Trim()

    if ($paragraph.Length -gt 600) {
        # Cut at the last full sentence, if there is a reasonable one.
        $cut      = $paragraph.Substring(0, 600)
        $lastStop = $cut.LastIndexOf('. ')
        if ($lastStop -gt 200) {
            $paragraph = $cut.Substring(0, $lastStop + 1)
        } else {
            $paragraph = $cut.TrimEnd() + '...'
        }
    }

    if (-not $paragraph) {
        return $null
    }

    return $paragraph
}

function Format-RequestPrompt([string]$Template, [string]$Agent, [string]$Api, [string]$Request) {
    return $Template.Replace('{{AGENT}}', $Agent).Replace('{{API}}', $Api).Replace('{{REQUEST}}', $Request)
}

# Adds the caller's project, agent and api to a tool result.
function Add-CallerFields($Result, $Caller, [string]$Api) {
    $Result | Add-Member -NotePropertyName project -NotePropertyValue (Get-PublicProjectName $Caller.Project)
    $Result | Add-Member -NotePropertyName agent -NotePropertyValue $Caller.Agent
    $Result | Add-Member -NotePropertyName api -NotePropertyValue $Api
}

# cache_query: one lookup by a fresh cache agent.
function Invoke-CacheQuery($Arguments) {
    $caller  = Get-CallerArg $Arguments
    $api     = Get-NameArg $Arguments 'api'
    $request = Get-TextArg $Arguments 'request' $script:MaxRequestChars

    $entry     = New-CallEntry $script:CurrentSource 'cache_query' "[$($caller.Label) / $api] $request"
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $result    = $null

    try {
        $settings = Get-Settings
        Set-CallSettings $entry $settings

        # Ask the cache agent.
        $doc            = Read-Doc (Get-DocPath $caller.Project $caller.Agent $api)
        $prompt         = Format-RequestPrompt $script:LookupPrompt $caller.Agent $api $request
        $systemBlocks   = Get-SystemBlocks $settings (Format-CacheBlock $caller.Project $caller.Agent $api $doc)
        $claudeResponse = Invoke-Claude $settings $systemBlocks $prompt $script:LookupTool
        Add-CallUsage $entry $claudeResponse

        $lookup = $claudeResponse.ToolInput
        if (-not $lookup -or -not $lookup.status) {
            throw "The cache agent gave no structured answer (stop reason: $($claudeResponse.StopReason))."
        }

        # Build the result.
        $status = [string]$lookup.status
        $quotes = @()
        if ($lookup.quotes) {
            $quotes = @($lookup.quotes)
        }

        $result = [pscustomobject][ordered]@{ status = $status; answer = [string]$lookup.answer; quotes = $quotes }

        $guess = Limit-Guess ([string]$lookup.guess)
        if ($guess -and $status -in @('partial', 'not_covered')) {
            $result | Add-Member -NotePropertyName guess -NotePropertyValue $guess
            $result | Add-Member -NotePropertyName guess_note -NotePropertyValue 'Unverified general-knowledge guess, not from the cache. Verify before relying on it.'
        }

        Add-CallerFields $result $caller $api

        # What the debug page shows.
        $entry.response = "status: $($result.status)`n`n$($result.answer)"
        if ($result.guess) {
            $entry.response += "`n`nguess: $($result.guess)"
        }
    } catch {
        $entry.error = $_.Exception.Message
    } finally {
        Complete-CallEntry $entry $stopwatch
    }

    if ($entry.error) {
        return @{ Text = $entry.error; IsError = $true }
    }

    return @{ Text = (ConvertTo-Json -InputObject $result -Depth 10); IsError = ($result.status -eq 'refused') }
}

# cache_insert, cache_upsert and cache_delete: a fresh cache agent decides the
# edits, which are applied under the file's lock. Edits that don't apply are
# sent back to it once to be corrected.
function Invoke-CacheEdit($Arguments, [string]$Mode) {
    $caller  = Get-CallerArg $Arguments
    $api     = Get-NameArg $Arguments 'api'
    $request = Get-TextArg $Arguments 'request' $script:MaxRequestChars

    $entry     = New-CallEntry $script:CurrentSource "cache_$Mode" "[$($caller.Label) / $api] $request"
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $result    = $null
    $path      = Get-DocPath $caller.Project $caller.Agent $api

    try {
        $lock = Lock-CacheFile $path

        try {
            $settings = Get-Settings
            Set-CallSettings $entry $settings

            $doc = Read-Doc $path

            if ($Mode -eq 'delete' -and -not $doc.Trim()) {
                $result = [pscustomobject][ordered]@{ decision = 'no_change'; reason = "Agent '$($caller.Agent)' has no cache for '$api'."; edits = @() }
            } else {
                $basePrompt = Format-RequestPrompt $script:EditPrompt $caller.Agent $api $request
                $basePrompt = $basePrompt.Replace('{{OP}}', $Mode.ToUpperInvariant()).Replace('{{RULES}}', $script:EditRules[$Mode].Trim())
                $prompt     = $basePrompt
                $blocks     = Get-SystemBlocks $settings (Format-CacheBlock $caller.Project $caller.Agent $api $doc)

                for ($attempt = 1; $attempt -le 2; $attempt++) {
                    # Ask the cache agent for a decision.
                    $claudeResponse = Invoke-Claude $settings $blocks $prompt $script:EditTool
                    Add-CallUsage $entry $claudeResponse

                    $decisionInput = $claudeResponse.ToolInput
                    if (-not $decisionInput -or -not $decisionInput.decision) {
                        throw "The cache agent gave no structured decision (stop reason: $($claudeResponse.StopReason))."
                    }

                    $decision = [string]$decisionInput.decision
                    $edits    = @()
                    if ($decisionInput.edits) {
                        $edits = @($decisionInput.edits)
                    }
                    if ($decision -eq 'apply' -and -not $edits.Count) {
                        $decision = 'no_change'
                    }

                    # Nothing to apply: report its decision.
                    if ($decision -ne 'apply') {
                        $reportedDecision = $decision
                        if ($decision -eq 'refuse') {
                            $reportedDecision = 'refused'
                        }

                        $result = [pscustomobject][ordered]@{ decision = $reportedDecision; reason = [string]$decisionInput.reason; edits = @() }
                        break
                    }

                    # Apply the edits, or give the reason back for one more attempt.
                    try {
                        $editResult = Invoke-DocEdits $doc $edits $script:AllowedOps[$Mode]
                        if ($editResult.Doc.Length -gt $script:MaxDocChars) {
                            throw "The cache would grow past $($script:MaxDocChars) characters."
                        }

                        Write-TextFile $path $editResult.Doc

                        $result = [pscustomobject][ordered]@{ decision = 'applied'; reason = [string]$decisionInput.reason; edits = $editResult.Applied; document_chars = $editResult.Doc.Length }
                        break
                    } catch {
                        $why = $_.Exception.Message

                        if ($attempt -ge 2) {
                            $result = [pscustomobject][ordered]@{ decision = 'failed'; reason = "The edits could not be applied: $why The cache is unchanged; try a more specific request."; edits = @() }
                        } else {
                            Write-Log "#$($entry.id) cache_$Mode edits rejected, retrying: $why" 'warn'
                            $prompt = $basePrompt + "`n`nYour previous attempt could not be applied: $why The document has not changed. Call apply_cache_edits again with corrected edits, or refuse."
                        }
                    }
                }
            }
        } finally {
            Unlock-CacheFile $lock $path
        }

        Add-CallerFields $result $caller $api

        # What the debug page shows.
        $lines = @("decision: $($result.decision)", '', $result.reason)
        foreach ($edit in @($result.edits)) {
            $lines += ''
            $lines += "[$($edit.op)] $($edit.old_text) -> $($edit.new_text)"
        }
        $entry.response = $lines -join "`n"
    } catch {
        $entry.error = $_.Exception.Message
    } finally {
        Complete-CallEntry $entry $stopwatch
    }

    if ($entry.error) {
        return @{ Text = $entry.error; IsError = $true }
    }

    return @{ Text = (ConvertTo-Json -InputObject $result -Depth 10); IsError = ($result.decision -in @('refused', 'failed')) }
}

# ---------------------------------------------------------------------------
# Tools that need no Claude call
# ---------------------------------------------------------------------------
function Out-ToolJson($Object) {
    return @{ Text = (ConvertTo-Json -InputObject $Object -Depth 10); IsError = $false }
}

function Invoke-CacheGuideTool($Arguments) {
    $project = Get-OptionalNameArg $Arguments 'project'
    $agent   = Get-OptionalNameArg $Arguments 'agent'

    $projectDir = $project
    if (-not $projectDir) {
        $projectDir = $script:DefaultProject
    }

    $state = [ordered]@{
        server        = [ordered]@{ build = $script:BuildTime.ToString('s') + 'Z'; started = $script:StartTime.ToString('s') + 'Z' }
        project       = $project
        caches_by_api = @(Get-ApiOverview $projectDir)
    }
    if ($agent) {
        $state.you = Get-AgentStatus $projectDir $agent
    }

    $who = 'an agent'
    if ($agent) {
        $who = $agent
        if ($project) {
            $who = "$project / $agent"
        }
    }
    Write-Log "$who read the cache guide$(if (-not $agent) { ' (no agent name given)' })"

    $stateJson = ConvertTo-Json -InputObject ([pscustomobject]$state) -Depth 10
    return @{ Text = $script:CacheGuide + "`n## Current state`n" + $stateJson; IsError = $false }
}

function Invoke-CacheLoadTool($Arguments) {
    $caller = Get-CallerArg $Arguments
    $api    = Get-NameArg $Arguments 'api'

    $doc = Read-Doc (Get-DocPath $caller.Project $caller.Agent $api)
    Write-Log "cache_load $($caller.Label) / $api ($($doc.Length) chars)"

    if (-not $doc.Trim()) {
        return @{ Text = "Agent '$($caller.Agent)' has no cache for '$api'."; IsError = $false }
    }

    return @{ Text = $doc; IsError = $false }
}

function Invoke-CacheImportTool($Arguments) {
    $caller  = Get-CallerArg $Arguments
    $api     = Get-NameArg $Arguments 'api'
    $content = ConvertTo-Lf (Get-TextArg $Arguments 'content' $script:MaxDocChars)
    $mode    = [string](Get-ArgValue $Arguments 'mode')

    $path = Get-DocPath $caller.Project $caller.Agent $api
    $lock = Lock-CacheFile $path 0

    try {
        $doc = Read-Doc $path
        if ($doc.Trim() -and $mode -notin @('replace', 'append')) {
            throw "Agent '$($caller.Agent)' already has a cache for '$api' ($($doc.Length) chars). Pass mode='replace' to overwrite it or mode='append' to add after it."
        }

        $newDoc = $content.TrimEnd() + "`n"
        if ($doc.Trim() -and $mode -eq 'append') {
            $newDoc = $doc.TrimEnd() + "`n`n" + $newDoc
        }
        if ($newDoc.Length -gt $script:MaxDocChars) {
            throw "The cache would grow past $($script:MaxDocChars) characters."
        }

        Write-TextFile $path $newDoc
    } finally {
        Unlock-CacheFile $lock $path
    }

    $modeName = $mode
    if (-not $modeName) {
        $modeName = 'new'
    }
    Write-Log "$($caller.Label) imported its $api cache ($($content.Length.ToString('N0')) chars, mode $modeName)"

    return (Out-ToolJson ([pscustomobject][ordered]@{
        project        = (Get-PublicProjectName $caller.Project)
        agent          = $caller.Agent
        api            = $api
        imported_chars = $content.Length
        document_chars = $newDoc.Length
        next           = 'Check it with cache_load. Keep the original in your own vault if you have one (it wins over vault_store).'
    }))
}

function Invoke-VaultStoreTool($Arguments) {
    $caller   = Get-CallerArg $Arguments
    $itemName = Get-NameArg $Arguments 'name'
    $location = [string](Get-ArgValue $Arguments 'location')

    $content = $null
    if ($null -ne (Get-ArgValue $Arguments 'content')) {
        $content = Get-TextArg $Arguments 'content' $script:MaxVaultChars
    }
    if (-not $content -and -not $location.Trim()) {
        throw "Pass location (where your original is kept in your own vault) or, only if you have no vault of your own, content."
    }

    # Items are write-once.
    $itemDir = Join-Path (Get-VaultDir $caller.Project $caller.Agent) $itemName
    if ([System.IO.Directory]::Exists($itemDir)) {
        throw "Vault item '$itemName' already exists for '$($caller.Agent)'. Vault items are write-once; choose a new name."
    }
    [void][System.IO.Directory]::CreateDirectory($itemDir)

    $chars = 0
    if ($content) {
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($itemDir, 'content.txt'), $content, $script:Utf8)
        $chars = $content.Length
    }

    $storedLocation = 'api-cache vault (content stored here)'
    if ($location.Trim()) {
        $storedLocation = $location.Trim()
    }

    $meta = [pscustomobject][ordered]@{
        agent              = $caller.Agent
        name               = $itemName
        location           = $storedLocation
        stored_here        = [bool]$content
        description        = [string](Get-ArgValue $Arguments 'description')
        format             = [string](Get-ArgValue $Arguments 'format')
        chars              = $chars
        migration_complete = ((Get-ArgValue $Arguments 'migration_complete') -eq $true)
        created_at         = (Get-Date).ToString('o')
    }
    Write-JsonFile ([System.IO.Path]::Combine($itemDir, 'meta.json')) $meta   # written last = record complete

    # Log it.
    $where = "at $($meta.location)"
    if ($content) {
        $where = "with $($chars.ToString('N0')) chars stored here"
    }
    $done = ''
    if ($meta.migration_complete) {
        $done = ', migration complete'
    }
    Write-Log "$($caller.Label) recorded vault item '$itemName' $where$done"

    return (Out-ToolJson ([pscustomobject][ordered]@{ recorded = $meta; status = (Get-AgentStatus $caller.Project $caller.Agent) }))
}

function Invoke-VaultReadTool($Arguments) {
    $caller   = Get-CallerArg $Arguments
    $itemName = Get-OptionalNameArg $Arguments 'name'

    # Without a name: list the items.
    if (-not $itemName) {
        Write-Log "$($caller.Label) listed its vault"

        $items = @(Get-VaultItems $caller.Project $caller.Agent | Sort-Object { [string]$_.created_at })
        return (Out-ToolJson ([pscustomobject][ordered]@{
            project   = (Get-PublicProjectName $caller.Project)
            agent     = $caller.Agent
            items     = $items
            migration = (Get-AgentStatus $caller.Project $caller.Agent).migration
        }))
    }

    # With a name: read that item.
    $itemDir  = Join-Path (Get-VaultDir $caller.Project $caller.Agent) $itemName
    $metaPath = [System.IO.Path]::Combine($itemDir, 'meta.json')
    if (-not [System.IO.File]::Exists($metaPath)) {
        throw "No vault item '$itemName' for agent '$($caller.Agent)'. Call vault_read without name to list items."
    }

    $meta        = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($metaPath, $script:Utf8))
    $contentPath = [System.IO.Path]::Combine($itemDir, 'content.txt')

    if (-not [System.IO.File]::Exists($contentPath)) {
        Write-Log "$($caller.Label) read vault item '$itemName' (pointer only)"
        return (Out-ToolJson ([pscustomobject][ordered]@{ meta = $meta; content = $null; note = "The original is not stored here; it lives at: $($meta.location)" }))
    }

    # One page of the stored content.
    $content  = [System.IO.File]::ReadAllText($contentPath, $script:Utf8)
    $offset   = [Math]::Min((Get-IntArg $Arguments 'offset' 0 2147483647), $content.Length)
    $maxChars = Get-IntArg $Arguments 'max_chars' 100000 1000000
    $length   = [Math]::Min($maxChars, $content.Length - $offset)

    $nextOffset = $null
    if ($offset + $length -lt $content.Length) {
        $nextOffset = $offset + $length
    }

    Write-Log "$($caller.Label) read vault item '$itemName' ($offset-$($offset + $length) of $($content.Length))"

    return (Out-ToolJson ([pscustomobject][ordered]@{
        meta           = $meta
        offset         = $offset
        returned_chars = $length
        next_offset    = $nextOffset
        content        = $content.Substring($offset, $length)
    }))
}

# cache_job_status: the result of a call that answered "working".
function Invoke-JobStatusTool($Arguments) {
    $jobId = [string](Get-ArgValue $Arguments 'job_id')
    if (-not $script:Jobs.ContainsKey($jobId)) {
        throw "Unknown job_id '$jobId'. A result is kept until it is read once, and only while this server runs."
    }

    $job = $script:Jobs[$jobId]

    if (-not $job.Done) {
        $runningFor = [int]([DateTime]::UtcNow - $job.StartedAt).TotalSeconds
        return (Out-ToolJson ([pscustomobject][ordered]@{ status = 'working'; job_id = $jobId; tool = $job.Tool; running_for_s = $runningFor; next = 'Call cache_job_status again in a little while.' }))
    }

    $script:Jobs.Remove($jobId)
    return @{ Text = $job.Text; IsError = $job.IsError }
}

function Invoke-OpenWebviewTool {
    $opened = Open-Webview
    return (Out-ToolJson ([pscustomobject][ordered]@{ status = $opened.Status; message = $opened.Message; url = $script:UiUrl }))
}

# Every tool but ask_claude. Returns @{ Text; IsError }.
function Invoke-CacheTool([string]$Name, $Arguments) {
    switch ($Name) {
        'cache_guide'        { return (Invoke-CacheGuideTool $Arguments) }
        'cache_query'        { return (Invoke-CacheQuery $Arguments) }
        'cache_insert'       { return (Invoke-CacheEdit $Arguments 'insert') }
        'cache_upsert'       { return (Invoke-CacheEdit $Arguments 'upsert') }
        'cache_delete'       { return (Invoke-CacheEdit $Arguments 'delete') }
        'cache_load'         { return (Invoke-CacheLoadTool $Arguments) }
        'cache_import'       { return (Invoke-CacheImportTool $Arguments) }
        'vault_store'        { return (Invoke-VaultStoreTool $Arguments) }
        'vault_read'         { return (Invoke-VaultReadTool $Arguments) }
        'cache_job_status'   { return (Invoke-JobStatusTool $Arguments) }
        'debug_open_webview' { return (Invoke-OpenWebviewTool) }
    }

    throw "Unknown tool: $Name"
}

# ---------------------------------------------------------------------------
# JSON-RPC dispatch, shared by stdio, the pipe and the debug page
# ---------------------------------------------------------------------------
function New-RpcResult($Id, $Result) {
    return @{ jsonrpc = '2.0'; id = $Id; result = $Result }
}

function New-RpcError($Id, [int]$Code, [string]$Message) {
    return @{ jsonrpc = '2.0'; id = $Id; error = @{ code = $Code; message = $Message } }
}

function New-ToolResult($Id, [string]$Text, [bool]$IsError) {
    return (New-RpcResult $Id @{ content = @(@{ type = 'text'; text = $Text }); isError = $IsError })
}

# tools/call for ask_claude: its history entry also feeds the debug page.
function Invoke-AskToolCall($Message) {
    $prompt        = $null
    $toolArguments = $Message.params.arguments
    if ($toolArguments -and ($toolArguments.PSObject.Properties.Name -contains 'prompt')) {
        $prompt = [string]$toolArguments.prompt
    }

    Invoke-AskTool $prompt $script:CurrentSource
    $entry = $script:PendingEntry

    if ($entry.error) {
        return (New-ToolResult $Message.id $entry.error $true)
    }

    $text = [string]$entry.response
    if ($entry.stop_reason -eq 'max_tokens') {
        $text += "`n`n[Response cut off at the max_tokens limit]"
    }

    return (New-RpcResult $Message.id @{ content = @(@{ type = 'text'; text = $text }) })
}

function Invoke-ToolCall($Message) {
    $toolName = [string]$Message.params.name

    if ($toolName -eq 'ask_claude') {
        return (Invoke-AskToolCall $Message)
    }

    if (-not ($script:Tools | Where-Object { $_.name -eq $toolName })) {
        return (New-ToolResult $Message.id "Unknown tool: $toolName" $true)
    }

    try {
        $toolResult = Invoke-CacheTool $toolName $Message.params.arguments
    } catch {
        Write-Log "$toolName failed: $($_.Exception.Message)" 'warn'
        $toolResult = @{ Text = $_.Exception.Message; IsError = $true }
    }

    return (New-ToolResult $Message.id ([string]$toolResult.Text) ([bool]$toolResult.IsError))
}

function Invoke-McpMessage($Message) {
    $hasId = $Message.PSObject.Properties.Name -contains 'id'

    switch ($Message.method) {
        'initialize' {
            $protocolVersion = '2025-06-18'
            if ($Message.params -and $Message.params.protocolVersion) {
                $protocolVersion = $Message.params.protocolVersion
            }

            return (New-RpcResult $Message.id @{
                protocolVersion = $protocolVersion
                capabilities    = @{ tools = @{ listChanged = $true } }   # sent by the launcher after an update
                serverInfo      = @{ name = 'api-cache'; version = '0.6.0' }
                instructions    = $script:ServerInstructions
            })
        }

        'ping'       { return (New-RpcResult $Message.id @{}) }
        'tools/list' { return (New-RpcResult $Message.id @{ tools = $script:Tools }) }
        'tools/call' { return (Invoke-ToolCall $Message) }

        default {
            # Notifications (no id), e.g. notifications/initialized, get no reply.
            if ($hasId) {
                return (New-RpcError $Message.id -32601 "Method not found: $($Message.method)")
            }

            return $null
        }
    }
}

# Takes one raw JSON-RPC line. Returns @{ Json; Entry }: the raw response
# line (or $null), and the history entry of a Claude call (or $null), which
# already holds both raw messages.
function Invoke-RpcLineCore([string]$Line, [string]$Source) {
    $script:CurrentSource = $Source
    $script:PendingEntry  = $null

    try {
        $message = ConvertFrom-Json -InputObject $Line
    } catch {
        return @{ Json = (ConvertTo-JsonLine (New-RpcError $null -32700 'Parse error')); Entry = $null }
    }

    try {
        $rpcResponse = Invoke-McpMessage $message
    } catch {
        $rpcResponse = $null
        if ($message.PSObject.Properties.Name -contains 'id') {
            $rpcResponse = New-RpcError $message.id -32603 $_.Exception.Message
        }
    }

    $json = $null
    if ($null -ne $rpcResponse) {
        $json = ConvertTo-JsonLine $rpcResponse
    }

    if ($script:PendingEntry) {
        $script:PendingEntry.rpc_request  = $Line
        $script:PendingEntry.rpc_response = $json
    }

    return @{ Json = $json; Entry = $script:PendingEntry }
}

# The same, on the main thread: records the entry in history and returns the line.
function Invoke-RpcLine([string]$Line, [string]$Source) {
    $result = Invoke-RpcLineCore $Line $Source

    if ($result.Entry) {
        Add-HistoryEntry $result.Entry
    }

    return $result.Json
}

# ---------------------------------------------------------------------------
# Sessions: every connection (our own stdio, each pipe, the debug page) is an
# MCP session of its own, named after the harness that sent its initialize.
# ---------------------------------------------------------------------------
function New-Connection([string]$Kind) {
    return @{ Kind = $Kind; Client = $null; Since = (Get-Date).ToString('o'); Closed = $false }
}

$script:StdioConnection = New-Connection 'stdio'
$script:WebConnection   = New-Connection 'web'
$script:WebConnection.Client = 'debug-view'

# How a connection's calls are labelled: the harness name, else its kind.
function Get-ConnectionLabel($Connection) {
    if ($Connection.Client) {
        return $Connection.Client
    }

    return $Connection.Kind
}

# Remembers the harness from an initialize request ("claude-code 2.1.0").
function Set-ConnectionClient($Connection, $Message) {
    $clientInfo = $null
    if ($Message.params) {
        $clientInfo = $Message.params.clientInfo
    }

    $name = 'unknown client'
    if ($clientInfo -and $clientInfo.name) {
        $name = [string]$clientInfo.name
        if ($clientInfo.version) {
            $name += " $($clientInfo.version)"
        }
    }

    $Connection.Client = $name
    Write-Log "$name connected ($($Connection.Kind))"
}

# Sends one response line back on the connection it belongs to.
function Send-ConnectionLine($Connection, [string]$Json) {
    if (-not $Json -or $Connection.Closed) {
        return
    }

    if ($Connection.Kind -eq 'stdio') {
        $script:Out.WriteLine($Json)
        return
    }

    try {
        $Connection.Writer.WriteLine($Json)
        $Connection.Writer.Flush()
    } catch {
        $Connection.Closed = $true
    }
}

# The open sessions, for the debug page.
function Get-Sessions {
    $sessions = New-Object System.Collections.ArrayList

    if ($script:StdinOpen) {
        [void]$sessions.Add([pscustomobject][ordered]@{ client = (Get-ConnectionLabel $script:StdioConnection); via = 'stdio'; since = $script:StdioConnection.Since })
    }

    foreach ($connection in $script:PipeClients) {
        if (-not $connection.Closed) {
            [void]$sessions.Add([pscustomobject][ordered]@{ client = (Get-ConnectionLabel $connection); via = 'pipe'; since = $connection.Since })
        }
    }

    return $sessions.ToArray()
}

# ---------------------------------------------------------------------------
# Worker threads for calls that ask Claude
# ---------------------------------------------------------------------------
# Every other call is quick and answered on the main thread. These run in a
# runspace pool, so a slow Claude call never blocks another session or the
# debug page. A worker gets this script's functions (its own source text) and
# the settings below, runs the call, and hands back the response line, the
# history entry and its log lines. Only the main thread writes the history.
$script:ClaudeTools     = @('ask_claude', 'cache_query', 'cache_insert', 'cache_upsert', 'cache_delete')
$script:MaxWorkers      = 4
$script:JobAfterMs      = 45000    # under Codex's 60 s tool timeout
$script:WorkerPool      = $null
$script:FunctionSource  = $null
$script:PendingCalls    = New-Object System.Collections.ArrayList
$script:Jobs            = @{}      # job id -> @{ Done; DoneAt; Tool; StartedAt; Text; IsError }
$script:MaxJobs         = 200

$script:WorkerVariableNames = @(
    'Utf8', 'EnvPath', 'SystemPromptPath', 'ContextDir', 'MaxContextChars', 'SystemContextCache', 'Http', 'MaxLogs',
    'CacheRoot', 'DefaultProject', 'MaxDocChars', 'MaxRequestChars', 'MaxVaultChars', 'NameRule',
    'CacheGuide', 'LookupTool', 'EditTool', 'LookupPrompt', 'EditPrompt', 'EditRules', 'AllowedOps',
    'Tools', 'ServerInstructions', 'Jobs', 'Standalone'
)

$script:WorkerScript = @'
param($FunctionSource, $Variables, $Call)
$ErrorActionPreference = 'Stop'
Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue

foreach ($name in $Variables.Keys) {
    Set-Variable -Name $name -Value $Variables[$name] -Scope Script
}

$script:Logs          = New-Object System.Collections.ArrayList
$script:NextLogId     = 1
$script:NextId        = $Call.EntryId
$script:CurrentClient = $Call.Client

. ([scriptblock]::Create($FunctionSource))

$result = Invoke-RpcLineCore $Call.Line $Call.Source
@{ Json = $result.Json; Entry = $result.Entry; Logs = $script:Logs.ToArray() }
'@

# The text of every top-level function in this file. A function ends at the
# first "}" in column 0, so text inside a function (here-strings too) never
# starts a line with "}".
function Get-FunctionSource {
    $source  = [System.IO.File]::ReadAllText($script:ScriptPath, $script:Utf8)
    $matched = [regex]::Matches($source, '(?ms)^function [\w-]+.*?^\}\r?$')

    return (($matched | ForEach-Object { $_.Value }) -join "`n`n")
}

function Start-WorkerPool {
    $script:FunctionSource = Get-FunctionSource

    $sessionState      = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $script:WorkerPool = [runspacefactory]::CreateRunspacePool(1, $script:MaxWorkers, $sessionState, $Host)
    $script:WorkerPool.Open()
}

# True for a tools/call of a tool that asks Claude.
function Test-ClaudeCall($Message) {
    return ($Message.method -eq 'tools/call' -and $Message.params -and $script:ClaudeTools -contains [string]$Message.params.name)
}

function Start-WorkerCall([string]$Line, $Message, $Connection, [string]$Source, $WebResponse) {
    # Settings are re-read on the main thread, so workers start from the current system context.
    $null = Get-Settings

    $variables = @{}
    foreach ($name in $script:WorkerVariableNames) {
        $variables[$name] = (Get-Variable -Name $name -Scope Script).Value
    }

    $call = @{
        Line    = $Line
        Source  = $Source
        Client  = (Get-ConnectionLabel $Connection)
        EntryId = $script:NextId
    }
    $script:NextId++

    $worker = [powershell]::Create()
    $worker.RunspacePool = $script:WorkerPool
    [void]$worker.AddScript($script:WorkerScript).AddArgument($script:FunctionSource).AddArgument($variables).AddArgument($call)

    [void]$script:PendingCalls.Add(@{
        Worker      = $worker
        Handle      = $worker.BeginInvoke()
        Connection  = $Connection
        RequestId   = $Message.id
        RequestKey  = [string]$Message.id
        Tool        = [string]$Message.params.name
        Line        = $Line
        StartedAt   = [DateTime]::UtcNow
        JobId       = $null
        Cancelled   = $false
        WebResponse = $WebResponse
    })
}

# notifications/cancelled: the client no longer wants the answer.
function Stop-WorkerCall($Connection, $Message) {
    if (-not $Message.params) {
        return
    }

    $requestKey = [string]$Message.params.requestId

    foreach ($call in $script:PendingCalls) {
        if ($call.Connection -eq $Connection -and $call.RequestKey -eq $requestKey -and -not $call.Cancelled) {
            $call.Cancelled = $true
            try { [void]$call.Worker.BeginStop($null, $null) } catch {}
            Write-Log "$(Get-ConnectionLabel $Connection) cancelled its $($call.Tool) call"
        }
    }
}

# A connection left: nobody can take its answers, so its calls stop too
# (otherwise they would keep this server running unseen).
function Stop-ConnectionCalls($Connection) {
    if (-not $Connection) {
        return
    }

    foreach ($call in $script:PendingCalls) {
        if ($call.Connection -eq $Connection -and -not $call.Cancelled) {
            $call.Cancelled = $true
            try { [void]$call.Worker.BeginStop($null, $null) } catch {}
            Write-Log "stopped the $($call.Tool) call of $(Get-ConnectionLabel $Connection), which left"
        }
    }
}

# Copies a worker's log lines into the server log, keeping their times.
function Add-WorkerLogs($Logs) {
    foreach ($log in @($Logs)) {
        [void]$script:Logs.Add([pscustomobject][ordered]@{
            id    = $script:NextLogId
            time  = $log.time
            level = $log.level
            text  = $log.text
        })
        $script:NextLogId++
    }

    while ($script:Logs.Count -gt $script:MaxLogs) {
        $script:Logs.RemoveAt(0)
    }
}

# The text and error flag inside a tools/call response line.
function Get-ToolResultText([string]$Json) {
    $response = ConvertFrom-Json -InputObject $Json

    if ($response.error) {
        return @{ Text = [string]$response.error.message; IsError = $true }
    }

    $text = (@($response.result.content) | ForEach-Object { [string]$_.text }) -join "`n"
    return @{ Text = $text; IsError = [bool]$response.result.isError }
}

function Complete-WorkerCall($Call) {
    # 1. Collect what the worker handed back.
    $workerResult = $null
    try {
        $output       = $Call.Worker.EndInvoke($Call.Handle)
        $workerResult = $output | Select-Object -Last 1
    } catch {
        if (-not $Call.Cancelled) {
            Write-Log "worker for $($Call.Tool) failed: $($_.Exception.Message)" 'error'
        }
    } finally {
        $Call.Worker.Dispose()
    }

    $json = $null
    if ($workerResult) {
        Add-WorkerLogs $workerResult.Logs
        $json = $workerResult.Json

        if ($workerResult.Entry) {
            Add-HistoryEntry $workerResult.Entry
        }
    } else {
        $json = ConvertTo-JsonLine (New-RpcError $Call.RequestId -32603 "The $($Call.Tool) call failed inside the server. Retry it.")
    }

    # 2. Deliver it: nowhere if cancelled, to the job if it became one, else to its connection.
    if ($Call.Cancelled) {
        return
    }

    if ($Call.JobId) {
        $job         = $script:Jobs[$Call.JobId]
        $toolResult  = Get-ToolResultText $json
        $job.Text    = $toolResult.Text
        $job.IsError = $toolResult.IsError
        $job.DoneAt  = [DateTime]::UtcNow
        $job.Done    = $true
        return
    }

    if ($Call.WebResponse) {
        $entry = $null
        if ($workerResult) {
            $entry = $workerResult.Entry
        }

        try { Send-JsonHttp $Call.WebResponse 200 $entry } catch {}
        return
    }

    Send-ConnectionLine $Call.Connection $json
}

# A call still running after JobAfterMs answers "working" with a job id.
function Convert-WorkerCallToJob($Call) {
    $jobId = 'job-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
    $Call.JobId = $jobId

    $script:Jobs[$jobId] = @{ Done = $false; DoneAt = $null; Tool = $Call.Tool; StartedAt = $Call.StartedAt; Text = $null; IsError = $false }

    # Drop the oldest results nobody came back for.
    if ($script:Jobs.Count -gt $script:MaxJobs) {
        $oldest = $script:Jobs.Keys | Where-Object { $script:Jobs[$_].Done } | Sort-Object { $script:Jobs[$_].StartedAt } | Select-Object -First 1
        if ($oldest) {
            $script:Jobs.Remove($oldest)
        }
    }

    $working = [pscustomobject][ordered]@{
        status = 'working'
        job_id = $jobId
        tool   = $Call.Tool
        next   = 'Still running. Call cache_job_status with this job_id in a little while to get the result.'
    }

    $json = ConvertTo-JsonLine (New-ToolResult $Call.RequestId (ConvertTo-Json -InputObject $working -Depth 5) $false)
    Send-ConnectionLine $Call.Connection $json
    Write-Log "$($Call.Tool) from $(Get-ConnectionLabel $Call.Connection) is taking long; answered with $jobId"
}

# Calls someone still waits for. Stopped ones don't count: a worker blocked
# inside a Claude request may take a while to notice, and must not keep the
# server running after everyone left.
function Get-LiveCallCount {
    return @($script:PendingCalls | Where-Object { -not $_.Cancelled }).Count
}

# Called every main-loop turn.
function Update-WorkerCalls {
    foreach ($call in @($script:PendingCalls)) {
        if ($call.Handle.IsCompleted) {
            [void]$script:PendingCalls.Remove($call)
            Complete-WorkerCall $call
            continue
        }

        $waitedMs = ([DateTime]::UtcNow - $call.StartedAt).TotalMilliseconds
        if (-not $call.JobId -and -not $call.WebResponse -and -not $call.Cancelled -and $waitedMs -ge $script:JobAfterMs) {
            Convert-WorkerCallToJob $call
        }
    }
}

# ---------------------------------------------------------------------------
# Handling one incoming line, from any connection
# ---------------------------------------------------------------------------
function Submit-RpcLine([string]$Line, $Connection, $WebResponse) {
    $source = 'mcp'
    if ($Connection.Kind -eq 'web') {
        $source = 'web'
    }

    $message = $null
    try {
        $message = ConvertFrom-Json -InputObject $Line
    } catch {}

    $script:CurrentClient = Get-ConnectionLabel $Connection

    if ($message) {
        if ($message.method -eq 'initialize') {
            Set-ConnectionClient $Connection $message
            $script:CurrentClient = Get-ConnectionLabel $Connection
        }

        if ($message.method -eq 'notifications/cancelled') {
            Stop-WorkerCall $Connection $message
            return
        }

        if ($message.method -eq 'tools/call') {
            Complete-Startup
        }

        if ((Test-ClaudeCall $message) -and $script:WorkerPool) {
            Start-WorkerCall $Line $message $Connection $source $WebResponse
            return
        }
    }

    $json = Invoke-RpcLine $Line $source

    if ($WebResponse) {
        Send-JsonHttp $WebResponse 200 $script:PendingEntry
        return
    }

    Send-ConnectionLine $Connection $json
}

# ---------------------------------------------------------------------------
# Debug page (localhost only). The page is lib\webview.html; the server puts a
# per-launch token into it, which every API request must send back.
# ---------------------------------------------------------------------------
$script:UiToken      = [guid]::NewGuid().ToString('N')
$script:UiTemplate   = [System.IO.File]::ReadAllText($script:PagePath, $script:Utf8)
$script:WebCallCount = 0

# --- Debug page lifetime: the port is held only while the window is open ---
# The listener starts when the window opens (at startup or debug_open_webview)
# and stops when the window closes, which frees the port for other programs
# and other api-cache instances. A closed window is noticed by:
#   1. the page's goodbye beacon (pagehide), after a short grace for reloads;
#   2. Edge mode: our window's Edge processes are gone;
#   3. backstop, default-browser mode only: no request from the page for
#      UiIdleLimitMs of waiting time. Chromium slows timers in hidden pages to
#      about one per minute, so the limit stays well above that. In Edge mode a
#      quiet page is no sign of a closed window: Edge can freeze a hidden page,
#      and the PC can sleep.
# Idle time only counts while the main loop is waiting, so a long Claude call
# (which blocks the loop and the page's polls) never looks like a closed window.
$script:Listener        = $null
$script:ContextTask     = $null    # the listener's pending GetContextAsync
$script:UiUrl           = $null
$script:UiPageSeen      = $false
$script:UiIdleMs        = 0
$script:UiByeAt         = $null
$script:UiByeGraceMs    = 5000
$script:UiIdleLimitMs   = 180000
$script:UiStartGraceS   = 30
$script:WebviewMode     = $null    # 'edge' or 'browser'
$script:NextWindowCheck = [DateTime]::MinValue

# Takes the first free port in Port..Port+9. Returns $true when the page is up.
function Start-DebugUi([int]$Port) {
    if ($script:Listener) {
        return $true
    }

    for ($candidate = $Port; $candidate -lt $Port + 10 -and $candidate -le 65535; $candidate++) {
        $listener = New-Object System.Net.HttpListener
        $listener.Prefixes.Add("http://localhost:$candidate/")

        try {
            $listener.Start()
        } catch {
            $listener.Close()
            continue
        }

        $script:Listener    = $listener
        $script:ContextTask = $null
        $script:UiUrl       = "http://localhost:$candidate/"
        $script:UiIdleMs    = 0
        $script:UiByeAt     = $null

        Write-Log "debug page at $($script:UiUrl)"
        return $true
    }

    # No page to show logs on, so this one goes to the terminal.
    [Console]::Error.WriteLine("[api-cache-mcp] debug page disabled: ports $Port-$($Port + 9) are all busy")
    return $false
}

function Stop-DebugUi([string]$Why) {
    if (-not $script:Listener) {
        return
    }

    $port = ([uri]$script:UiUrl).Port

    try {
        $script:Listener.Stop()
        $script:Listener.Close()
    } catch {}

    $script:Listener    = $null
    $script:ContextTask = $null
    $script:UiUrl       = $null
    $script:UiByeAt     = $null

    Write-Log "debug page closed ($Why); port $port released"

    Stop-ConnectionCalls $script:WebConnection
}

# Called once per main-loop turn, after any page request was handled.
function Update-DebugUiLifetime([int]$WaitedMs) {
    if (-not $script:Listener) {
        return
    }

    if ($script:UiPageSeen) {
        $script:UiPageSeen = $false
        $script:UiIdleMs   = 0
    } else {
        # One turn waits 1 s at most; anything beyond that was the PC sleeping.
        $script:UiIdleMs += [Math]::Min($WaitedMs, 2000)
    }

    $now = [DateTime]::UtcNow

    # 1. The page said goodbye and didn't come back.
    if ($script:UiByeAt -and ($now - $script:UiByeAt).TotalMilliseconds -ge $script:UiByeGraceMs) {
        if ($script:WebviewMode -eq 'edge') {
            Stop-OwnWebview   # Edge may linger without a window
        }

        Stop-DebugUi 'the window was closed'
        return
    }

    # 2. Backstop for a browser tab, which can't be looked up: the page went quiet.
    if ($script:WebviewMode -ne 'edge' -and $script:UiIdleMs -ge $script:UiIdleLimitMs) {
        Stop-DebugUi "no request from the page for $([int]($script:UiIdleLimitMs / 1000)) s"
        return
    }

    # 3. Edge mode: our window is gone (checked every 5 s, once it had time to start).
    $justLaunched = $script:LastWebviewLaunch -and ($now - $script:LastWebviewLaunch).TotalSeconds -lt $script:UiStartGraceS
    if ($script:WebviewMode -eq 'edge' -and -not $justLaunched -and $now -ge $script:NextWindowCheck) {
        $script:NextWindowCheck = $now.AddSeconds(5)

        if (-not (Test-OwnWindowOpen)) {
            Stop-OwnWebview   # Edge may keep running in the background without a window
            Stop-DebugUi 'the window was closed'
        }
    }
}

# --- Debug window (one at a time, across all api-cache server instances) ---
# Edge "app" mode gives a chromeless window, close to a webview. Each server
# instance uses its own private profile (--user-data-dir), so its window is a
# separate Edge process that can be found and closed without touching your
# normal Edge windows. Start-Process uses ShellExecute, so children never
# inherit our stdout.
$script:WebviewProfile    = $null
$script:LastWebviewLaunch = $null

function Get-WebviewBase {
    $base = $env:LOCALAPPDATA
    if (-not $base) {
        $base = [System.IO.Path]::GetTempPath()
    }

    return (Join-Path $base 'api-cache-mcp')
}

# True if a process command line belongs to the given profile directory.
function Test-ProfileMatch([string]$CommandLine, [string]$ProfileDir) {
    if (-not $CommandLine) {
        return $false
    }

    return ($CommandLine.IndexOf($ProfileDir + '"', [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            $CommandLine.IndexOf($ProfileDir + '\', [StringComparison]::OrdinalIgnoreCase) -ge 0)
}

# Every Edge process started for any api-cache debug window. An empty answer
# only means "none" if WebviewLookupFailed is false.
$script:WebviewLookupFailed = $false

function Get-WebviewProcesses {
    $marker = Join-Path (Get-WebviewBase) 'webview-'
    $script:WebviewLookupFailed = $false

    try {
        Get-CimInstance Win32_Process -Filter "Name = 'msedge.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($marker, [StringComparison]::OrdinalIgnoreCase) -ge 0 }
    } catch {
        $script:WebviewLookupFailed = $true
    }
}

function Get-OwnWebviewProcesses {
    Get-WebviewProcesses | Where-Object { Test-ProfileMatch $_.CommandLine $script:WebviewProfile }
}

function Stop-Processes($Processes) {
    foreach ($process in @($Processes)) {
        try { Stop-Process -Id $process.ProcessId -Force -ErrorAction Stop } catch {}
    }
}

function Stop-OwnWebview {
    if (-not $script:WebviewProfile) {
        return
    }

    Stop-Processes @(Get-OwnWebviewProcesses)
}

# True if the Edge process has a visible window.
function Test-HasWindow($Process) {
    try {
        return ((Get-Process -Id $Process.ProcessId -ErrorAction Stop).MainWindowHandle -ne [IntPtr]::Zero)
    } catch {
        return $false
    }
}

# True while one of our window's Edge processes still shows a window, and when
# Windows could not list the processes (the next check asks again).
function Test-OwnWindowOpen {
    if (-not $script:WebviewProfile) {
        return $false
    }

    foreach ($process in @(Get-OwnWebviewProcesses)) {
        if (Test-HasWindow $process) {
            return $true
        }
    }

    return $script:WebviewLookupFailed
}

# --- The window opens maximized ---
# --start-maximized is only a request (Edge may restore a remembered size). So
# once the window exists, Windows is told to maximize it (ShowWindow with
# SW_MAXIMIZE) and IsZoomed confirms it. The main loop keeps at it for up to
# 30 seconds after the launch, until the window has stayed maximized.
$script:MaximizeWatch = $null

function Initialize-WindowApi {
    if ('ApiCacheWindows' -as [type]) {
        return $true
    }

    try {
        Add-Type -TypeDefinition @'
    using System;
    using System.Collections.Generic;
    using System.Runtime.InteropServices;

    public static class ApiCacheWindows {
        delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback, IntPtr lParam);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr hWnd, uint cmd);
        [DllImport("user32.dll")] static extern int GetWindowTextLength(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
        [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr hWnd);

        // Visible, titled, unowned top-level windows of these processes.
        public static IntPtr[] Find(int[] pids) {
            var found = new List<IntPtr>();

            EnumWindows((h, l) => {
                uint pid;
                GetWindowThreadProcessId(h, out pid);

                if (Array.IndexOf(pids, (int)pid) >= 0 && IsWindowVisible(h) && GetWindow(h, 4) == IntPtr.Zero && GetWindowTextLength(h) > 0) {
                    found.Add(h);
                }

                return true;
            }, IntPtr.Zero);

            return found.ToArray();
        }

        [StructLayout(LayoutKind.Sequential)] struct BasicLimit {
            public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit;
            public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)] struct IoCounters {
            public ulong ReadOperationCount; public ulong WriteOperationCount; public ulong OtherOperationCount;
            public ulong ReadTransferCount; public ulong WriteTransferCount; public ulong OtherTransferCount;
        }

        [StructLayout(LayoutKind.Sequential)] struct ExtendedLimit {
            public BasicLimit Basic; public IoCounters Io; public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimit info, uint size);
        [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);

        // A job that ends all its processes when its last handle closes, which
        // happens when this server ends, however it ends.
        public static IntPtr CreateKillOnCloseJob() {
            IntPtr job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) {
                throw new InvalidOperationException("CreateJobObject failed: " + Marshal.GetLastWin32Error());
            }

            var info = new ExtendedLimit();
            info.Basic.LimitFlags = 0x2000;   // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE

            if (!SetInformationJobObject(job, 9, ref info, (uint)Marshal.SizeOf(typeof(ExtendedLimit)))) {
                throw new InvalidOperationException("SetInformationJobObject failed: " + Marshal.GetLastWin32Error());
            }

            return job;
        }

        // Lets the job's processes live on after its handle closes.
        public static bool ReleaseJob(IntPtr job) {
            var info = new ExtendedLimit();
            return SetInformationJobObject(job, 9, ref info, (uint)Marshal.SizeOf(typeof(ExtendedLimit)));
        }

        public static bool AddToJob(IntPtr job, int pid) {
            IntPtr process = OpenProcess(0x0101, false, (uint)pid);   // PROCESS_SET_QUOTA | PROCESS_TERMINATE
            if (process == IntPtr.Zero) {
                return false;
            }

            try {
                return AssignProcessToJobObject(job, process);
            } finally {
                CloseHandle(process);
            }
        }

        // SW_MAXIMIZE is 3. True once Windows reports the window maximized.
        public static bool Maximize(IntPtr h) {
            if (!IsZoomed(h)) {
                ShowWindow(h, 3);
            }

            return IsZoomed(h);
        }
    }
'@
        return $true
    } catch {
        Write-Log "could not load the window functions, so the window is not maximized or tied to this server: $($_.Exception.Message)" 'warn'
        return $false
    }
}

function Start-WindowMaximize($EdgeProcess) {
    if (-not (Initialize-WindowApi)) {
        return
    }

    $processIds = @()
    if ($EdgeProcess) {
        $processIds += $EdgeProcess.Id
    }

    $now = [DateTime]::UtcNow
    $script:MaximizeWatch = @{
        ProcessIds  = $processIds
        Until       = $now.AddSeconds(30)
        ZoomedSince = $null
        NextLookup  = $now
        NextTry     = $now
    }
}

# Called every main-loop turn; does nothing unless a launch is being watched.
function Update-WindowMaximize {
    $watch = $script:MaximizeWatch
    if (-not $watch) {
        return
    }

    $now = [DateTime]::UtcNow
    if ($now -gt $watch.Until) {
        $script:MaximizeWatch = $null
        Write-Log 'the debug window could not be confirmed maximized (no window found, or it kept being restored)' 'warn'
        return
    }

    if ($now -lt $watch.NextTry) {
        return
    }
    $watch.NextTry = $now.AddMilliseconds(250)

    # The launched process can hand the window to another Edge process of our profile, so look those up now and then.
    if ($now -ge $watch.NextLookup) {
        $watch.NextLookup = $now.AddSeconds(2)

        $ownIds = @(Get-OwnWebviewProcesses | ForEach-Object { [int]$_.ProcessId })
        Add-WindowToJob $ownIds

        foreach ($process in @(Get-OwnWebviewProcesses)) {
            if ($process.CommandLine -notmatch '--type=' -and $watch.ProcessIds -notcontains [int]$process.ProcessId) {
                $watch.ProcessIds += [int]$process.ProcessId
            }
        }
    }

    $windows = @()
    try { $windows = @([ApiCacheWindows]::Find([int[]]$watch.ProcessIds)) } catch {}

    if (-not $windows.Count) {
        $watch.ZoomedSince = $null
        return
    }

    $allZoomed = $true
    foreach ($window in $windows) {
        if (-not [ApiCacheWindows]::Maximize($window)) {
            $allZoomed = $false
        }
    }

    if (-not $allZoomed) {
        $watch.ZoomedSince = $null
        return
    }

    # Edge can restore its remembered size just after showing the window, so it must stay maximized for a moment.
    if (-not $watch.ZoomedSince) {
        $watch.ZoomedSince = $now
        return
    }

    if (($now - $watch.ZoomedSince).TotalMilliseconds -ge 1500) {
        $script:MaximizeWatch = $null
        Write-Log 'debug window maximized'
    }
}

# Our Edge window lives in a job object that this server holds open, with
# "kill on job close": however this server ends (client quit, crash, kill),
# Windows closes the job and ends the window's processes. No helper process.
$script:WindowJob    = [IntPtr]::Zero
$script:JobbedIds    = @{}

function Add-WindowToJob([int[]]$ProcessIds) {
    if (-not $ProcessIds -or -not (Initialize-WindowApi)) {
        return
    }

    try {
        if ($script:WindowJob -eq [IntPtr]::Zero) {
            $script:WindowJob = [ApiCacheWindows]::CreateKillOnCloseJob()
        }

        foreach ($id in $ProcessIds) {
            if ($script:JobbedIds.ContainsKey($id)) {
                continue
            }

            if ([ApiCacheWindows]::AddToJob($script:WindowJob, $id)) {
                $script:JobbedIds[$id] = $true
            }
        }
    } catch {
        Write-Log "could not tie the window to this server: $($_.Exception.Message)" 'warn'
    }
}

# Idempotent: focuses our window if it is open, otherwise closes any other
# api-cache window and opens ours. Never leaves two windows.
# Returns @{ Status; Message }.
function Open-Webview {
    if ($script:Standalone) {
        return @{ Status = 'unavailable'; Message = 'This copy of the server runs on its own (the primary api-cache server holds the window). Ask again after restarting the MCP client.' }
    }

    # 1. The page needs a port first.
    if (-not $script:Listener) {
        $port = (Get-Settings).UiPort
        if (-not (Start-DebugUi $port)) {
            return @{ Status = 'unavailable'; Message = "The debug page could not start: ports $port-$($port + 9) are all busy." }
        }
    }

    # The profile folder follows the port, which can change each time the page starts.
    $script:WebviewProfile = Join-Path (Get-WebviewBase) "webview-$(([uri]$script:UiUrl).Port)"

    # 2. Close the windows of other api-cache servers.
    $allProcesses   = @(Get-WebviewProcesses)
    $ownProcesses   = @($allProcesses | Where-Object { Test-ProfileMatch $_.CommandLine $script:WebviewProfile })
    $otherProcesses = @($allProcesses | Where-Object { -not (Test-ProfileMatch $_.CommandLine $script:WebviewProfile) })

    $note = ''
    if ($otherProcesses.Count) {
        Stop-Processes $otherProcesses
        $note = ' Closed the window of another api-cache server first.'
    }

    # 3. Our window may be open already, or still starting.
    if ($ownProcesses.Count) {
        foreach ($process in $ownProcesses) {
            if (Test-HasWindow $process) {
                try { $null = (New-Object -ComObject WScript.Shell).AppActivate([int]$process.ProcessId) } catch {}
                return @{ Status = 'already_open'; Message = "The debug window is already open; brought it to the front.$note" }
            }
        }

        if ($script:LastWebviewLaunch -and ([DateTime]::UtcNow - $script:LastWebviewLaunch).TotalSeconds -lt 15) {
            return @{ Status = 'starting'; Message = "The debug window is still starting.$note" }
        }

        Stop-Processes $ownProcesses   # left running in the background without a window
    }

    # 4. Open it: an Edge app window, else the default browser.
    try {
        $edge = Start-Process -FilePath 'msedge.exe' -PassThru -ArgumentList @(
            "--app=$($script:UiUrl)", "--user-data-dir=`"$($script:WebviewProfile)`"",
            '--no-first-run', '--no-default-browser-check', '--hide-crash-restore-bubble',
            '--disable-background-mode', '--start-maximized')
    } catch {
        try {
            Start-Process $script:UiUrl
        } catch {
            Stop-DebugUi 'no browser could be opened'
            return @{ Status = 'failed'; Message = "Could not open a browser: $($_.Exception.Message)" }
        }

        $script:WebviewMode       = 'browser'
        $script:LastWebviewLaunch = [DateTime]::UtcNow
        return @{ Status = 'opened_in_browser'; Message = "Edge was not found, so the page opened in the default browser (the server can't close that tab; its port is released once the tab is closed).$note" }
    }

    $script:WebviewMode       = 'edge'
    $script:LastWebviewLaunch = [DateTime]::UtcNow
    if ($edge) {
        Add-WindowToJob @($edge.Id)
    }
    Start-WindowMaximize $edge

    return @{ Status = 'opened'; Message = "Opened the debug window.$note" }
}

# --- Debug page HTTP API ---
function Send-Http($Response, [int]$Code, [string]$ContentType, [string]$Body) {
    $bytes = $script:Utf8.GetBytes($Body)

    $Response.StatusCode      = $Code
    $Response.ContentType     = $ContentType
    $Response.AddHeader('Cache-Control', 'no-store')
    $Response.ContentLength64 = $bytes.Length

    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Close()
}

function Send-JsonHttp($Response, [int]$Code, $Object) {
    Send-Http $Response $Code 'application/json; charset=utf-8' (ConvertTo-JsonLine $Object)
}

# GET /api/history: entries and log lines newer than the ones the page has.
function Send-HistoryHttp($Request, $Response) {
    $since = 0
    [void][int]::TryParse([string]$Request.QueryString['since'], [ref]$since)
    $entries = @($script:History | Where-Object { [int]$_.id -gt $since })

    $logSince = 0
    [void][int]::TryParse([string]$Request.QueryString['logSince'], [ref]$logSince)
    $logs = @($script:Logs | Where-Object { [int]$_.id -gt $logSince })

    $settings    = Get-Settings
    $systemChars = 0
    if ($settings.SystemPrompt) {
        $systemChars = $settings.SystemPrompt.Length
    }

    Send-JsonHttp $Response 200 @{ build = $script:BuildStamp; model = $settings.Model; systemChars = $systemChars; systemFiles = $settings.SystemFiles; entries = $entries; logs = $logs; sessions = @(Get-Sessions) }
}

# POST /api/ask: sends the page's prompt as a real tools/call message, so the
# page exercises the same MCP path as a client.
# The tree of the cache browser: project -> agent -> caches, sorted by name.
function Get-CacheTree {
    $projects = foreach ($project in @(@($script:DefaultProject) + @(Get-SubDirNames $script:CacheRoot))) {
        $agents = foreach ($agent in @(Get-SubDirNames (Join-Path $script:CacheRoot $project))) {
            $caches = foreach ($api in @(Get-DocApis $project $agent)) {
                $file = New-Object System.IO.FileInfo (Get-DocPath $project $agent $api)
                [pscustomobject][ordered]@{ name = $api; bytes = $file.Length; modified = $file.LastWriteTimeUtc.ToString('o') }
            }

            if ($caches) {
                [pscustomobject][ordered]@{ name = $agent; caches = @($caches) }
            }
        }

        if ($agents) {
            [pscustomobject][ordered]@{ name = $project; isDefault = ($project -eq $script:DefaultProject); agents = @($agents) }
        }
    }

    return @{ projects = @($projects | Where-Object { $_ }) }
}

# One cache document, as plain text. Read-only: the page never changes a cache.
function Send-CacheHttp($Request, $Response) {
    try {
        $project = $Request.QueryString['project']
        if ($project -ne $script:DefaultProject) {
            $project = ConvertTo-CacheName $project 'project'
        }

        $agent = ConvertTo-CacheName $Request.QueryString['agent'] 'agent'
        $api   = ConvertTo-CacheName $Request.QueryString['api'] 'api'
    } catch {
        Send-Http $Response 400 'text/plain; charset=utf-8' $_.Exception.Message
        return
    }

    $path = Get-DocPath $project $agent $api
    if (-not [System.IO.File]::Exists($path)) {
        Send-Http $Response 404 'text/plain' 'No such cache'
        return
    }

    Send-Http $Response 200 'text/plain; charset=utf-8' (Read-Doc $path)
}

function Send-AskHttp($Request, $Response) {
    $reader = New-Object System.IO.StreamReader($Request.InputStream, $script:Utf8)
    $body   = $reader.ReadToEnd()
    $reader.Dispose()

    $prompt = [string](ConvertFrom-Json -InputObject $body).prompt

    $script:WebCallCount++
    $rpcMessage = @{
        jsonrpc = '2.0'
        id      = "web-$($script:WebCallCount)"
        method  = 'tools/call'
        params  = @{ name = 'ask_claude'; arguments = @{ prompt = $prompt } }
    }

    # The answer is sent when the call is done.
    Submit-RpcLine (ConvertTo-JsonLine $rpcMessage) $script:WebConnection $Response
}

function Invoke-HttpRequest($Context) {
    $request  = $Context.Request
    $response = $Context.Response

    try {
        if (-not $request.IsLocal) {
            Send-Http $response 403 'text/plain' 'Forbidden'
            return
        }

        $path   = $request.Url.AbsolutePath
        $method = $request.HttpMethod

        # The page itself.
        if ($method -eq 'GET' -and $path -eq '/') {
            $script:UiPageSeen = $true
            $script:UiByeAt    = $null

            Send-Http $response 200 'text/html; charset=utf-8' $script:UiTemplate.Replace('__TOKEN__', $script:UiToken).Replace('__BUILD__', $script:BuildStamp)
            return
        }

        if ($path.StartsWith('/api/')) {
            # A per-launch token stops other web pages in your browser from calling the API.
            $token = $request.Headers['X-Debug-Token']
            if (-not $token -and $path -eq '/api/bye') {
                $token = $request.QueryString['token']   # sendBeacon can't set headers
            }
            if ($token -ne $script:UiToken) {
                Send-Http $response 403 'text/plain' 'Bad token'
                return
            }

            $script:UiPageSeen = $true
            $script:UiByeAt    = $null

            if ($method -eq 'POST' -and $path -eq '/api/bye') {
                # The page is closing or reloading. Release the port unless it comes back soon.
                $script:UiByeAt = [DateTime]::UtcNow
                Send-Http $response 200 'text/plain' 'bye'
                return
            }

            if ($method -eq 'GET' -and $path -eq '/api/history') {
                Send-HistoryHttp $request $response
                return
            }

            if ($method -eq 'GET' -and $path -eq '/api/caches') {
                Send-JsonHttp $response 200 (Get-CacheTree)
                return
            }

            if ($method -eq 'GET' -and $path -eq '/api/cache') {
                Send-CacheHttp $request $response
                return
            }

            if ($method -eq 'POST' -and $path -eq '/api/ask') {
                Send-AskHttp $request $response
                return
            }
        }

        Send-Http $response 404 'text/plain' 'Not found'
    } catch {
        Write-Log "debug page request failed: $($_.Exception.Message)" 'error'
        try { Send-JsonHttp $response 500 @{ error = $_.Exception.Message } } catch {}
    }
}

# ---------------------------------------------------------------------------
# One primary per install folder; every other copy forwards over a pipe
# ---------------------------------------------------------------------------
# Every MCP client that connects starts its own copy of this script, and one
# client can start several (Claude Desktop does). Only the first copy, the
# primary, serves: it holds primary.lock, owns the debug window, the history
# and the log, and answers every client. A later copy finds the lock taken,
# opens no window and keeps no state: it forwards its client's lines to the
# primary over a named pipe, and takes over if the primary goes away. So there
# is one debug window, and it shows the calls of every client.
$script:PrimaryLockPath = Join-Path $PSScriptRoot 'primary.lock'   # *.lock is in .gitignore
$script:PrimaryLock     = $null
$script:PipeName        = $null
$script:PipeServer      = $null
$script:PipeAccept      = $null    # the pipe server's pending WaitForConnectionAsync
$script:PipeClients     = New-Object System.Collections.ArrayList
$script:Standalone      = $false   # true only when the primary can't be reached at all

# One pipe per install folder, so two installs never share a primary.
function Get-PipeName {
    $installPath = [System.IO.Path]::GetFullPath($PSScriptRoot).ToLowerInvariant()

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha256.ComputeHash($script:Utf8.GetBytes($installPath))
    } finally {
        $sha256.Dispose()
    }

    return 'api-cache-mcp-' + (-join ($hash[0..7] | ForEach-Object { $_.ToString('x2') }))
}

# Held open with no sharing for the life of the primary; Windows frees it when
# the process ends, however it ends.
function Request-PrimaryLock {
    try {
        $script:PrimaryLock = New-Object System.IO.FileStream($script:PrimaryLockPath, [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        return $true
    } catch {
        return $false
    }
}

function Start-PipeServer {
    try {
        $script:PipeServer = New-Object System.IO.Pipes.NamedPipeServerStream($script:PipeName, [System.IO.Pipes.PipeDirection]::InOut, -1,
            [System.IO.Pipes.PipeTransmissionMode]::Byte, [System.IO.Pipes.PipeOptions]::Asynchronous)
        $script:PipeAccept = $script:PipeServer.WaitForConnectionAsync()
    } catch {
        Write-Log "pipe server failed: $($_.Exception.Message); other MCP clients can't share this server" 'error'
        $script:PipeServer = $null
        $script:PipeAccept = $null
    }
}

# Primary: accept forwarding copies and answer their lines like stdin's.
function Update-Pipes {
    # 1. A new forwarding copy connected: keep it, and wait for the next one.
    if ($script:PipeAccept -and $script:PipeAccept.IsCompleted) {
        $stream = $script:PipeServer
        $script:PipeAccept = $null
        $script:PipeServer = $null

        if (-not $stream.IsConnected) {
            try { $stream.Dispose() } catch {}
        } else {
            $writer         = New-Object System.IO.StreamWriter($stream, $script:Utf8)
            $writer.NewLine = "`n"

            $connection          = New-Connection 'pipe'
            $connection.Stream   = $stream
            $connection.Reader   = New-Object System.IO.StreamReader($stream, $script:Utf8)
            $connection.Writer   = $writer
            $connection.ReadTask = $null

            [void]$script:PipeClients.Add($connection)

            Write-Log "another MCP client joined through the pipe ($($script:PipeClients.Count) connected)"
        }

        Start-PipeServer
    }

    # 2. Answer each connected copy's lines; drop the ones that left.
    foreach ($client in @($script:PipeClients)) {
        if ($client.Closed) {
            try { $client.Stream.Dispose() } catch {}
            [void]$script:PipeClients.Remove($client)
            Stop-ConnectionCalls $client
            Write-Log "$(Get-ConnectionLabel $client) left (pipe)"
            continue
        }

        if (-not $client.ReadTask) {
            try {
                $client.ReadTask = $client.Reader.ReadLineAsync()
            } catch {
                $client.Closed = $true
                continue
            }
        }

        if (-not $client.ReadTask.IsCompleted) {
            continue
        }

        $readTask        = $client.ReadTask
        $client.ReadTask = $null

        if ($readTask.IsFaulted -or $null -eq $readTask.Result) {
            $client.Closed = $true
            continue
        }

        if (-not [string]::IsNullOrWhiteSpace($readTask.Result)) {
            Submit-RpcLine $readTask.Result $client $null
        }
    }
}

# The id of a JSON-RPC line, if it has one (and, with -RequestOnly, if it is a request).
function Get-RpcLineId([string]$Line, [switch]$RequestOnly) {
    try {
        $message = ConvertFrom-Json -InputObject $Line
    } catch {
        return $null
    }

    if ($null -eq $message.PSObject.Properties['id']) {
        return $null
    }
    if ($RequestOnly -and -not $message.method) {
        return $null
    }

    return @{ Id = $message.id }
}

# Rule: settings come from the install folder's .env, which the primary reads.
# A forwarding copy whose harness passes a different value in its environment
# says so on stderr (names only, never values).
function Test-ForwarderSettings {
    $fileValues = Import-DotEnv $script:EnvPath
    $names      = @('ANTHROPIC_API_KEY', 'ANTHROPIC_BASE_URL', 'CLAUDE_MODEL', 'CLAUDE_MAX_TOKENS', 'CLAUDE_CACHE_TTL', 'MCP_UI_PORT', 'MCP_UI_OPEN')

    foreach ($name in $names) {
        $envValue = [Environment]::GetEnvironmentVariable($name)
        if ($envValue -and $envValue -ne $fileValues[$name]) {
            [Console]::Error.WriteLine("[api-cache-mcp] $name from this client's environment is ignored: this copy forwards to the running api-cache server, which uses the settings in $($script:EnvPath)")
        }
    }
}

# The harness's initialize request, kept so a forwarding copy can introduce
# its client again to a new primary after a takeover.
$script:InitializeLine = $null

# A forwarding copy: stdin <-> pipe until the primary goes away. Returns
# 'exit' (our client left), 'promote' (we hold the lock now) or 'standalone'
# (the primary holds the lock but can't be reached).
function Invoke-ProxyMode {
    Test-ForwarderSettings

    $failedConnects = 0
    $replayId       = $null

    while ($true) {
        # 1. Connect to the primary. If it can't be reached, try to become it.
        $pipe = New-Object System.IO.Pipes.NamedPipeClientStream('.', $script:PipeName, [System.IO.Pipes.PipeDirection]::InOut, [System.IO.Pipes.PipeOptions]::Asynchronous)
        try {
            $pipe.Connect(3000)
            $failedConnects = 0
        } catch {
            $pipe.Dispose()

            if (Request-PrimaryLock) {
                return 'promote'
            }

            $failedConnects++
            if ($failedConnects -ge 4) {
                return 'standalone'
            }

            continue
        }

        $pipeReader = New-Object System.IO.StreamReader($pipe, $script:Utf8)
        $pipeWriter = New-Object System.IO.StreamWriter($pipe, $script:Utf8)
        $pipeWriter.NewLine   = "`n"
        $pipeWriter.AutoFlush = $true

        # After a takeover, introduce our client to the new primary; its answer is dropped.
        if ($script:InitializeLine) {
            try {
                $replay    = ConvertFrom-Json -InputObject $script:InitializeLine
                $replayId  = 'replay-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
                $replay.id = $replayId

                $pipeWriter.WriteLine((ConvertTo-JsonLine $replay))
                $pipeWriter.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
            } catch {}
        }

        # 2. Forward lines both ways, remembering which requests are unanswered.
        $pipeTask   = $pipeReader.ReadLineAsync()
        $pendingIds = @{}
        $lost       = $false

        while (-not $lost) {
            [void][System.Threading.Tasks.Task]::WaitAny(@($script:StdinTask, $pipeTask), 1000)

            if ($script:StdinTask.IsCompleted) {
                $line = $null
                if (-not $script:StdinTask.IsFaulted) {
                    $line = $script:StdinTask.Result
                }

                if ($null -eq $line) {
                    try { $pipe.Dispose() } catch {}
                    return 'exit'
                }

                $script:StdinTask = $script:In.ReadLineAsync()

                if (-not [string]::IsNullOrWhiteSpace($line)) {
                    if (-not $script:InitializeLine -and $line.Contains('"initialize"')) {
                        try {
                            if ((ConvertFrom-Json -InputObject $line).method -eq 'initialize') {
                                $script:InitializeLine = $line
                            }
                        } catch {}
                    }

                    $requestId = Get-RpcLineId $line -RequestOnly
                    if ($requestId) {
                        $pendingIds[[string]$requestId.Id] = $requestId.Id
                    }

                    try {
                        $pipeWriter.WriteLine($line)
                    } catch {
                        $lost = $true
                    }
                }
            }

            if ($pipeTask.IsCompleted) {
                if ($pipeTask.IsFaulted -or $null -eq $pipeTask.Result) {
                    $lost = $true
                    break
                }

                $responseLine = $pipeTask.Result
                $pipeTask     = $pipeReader.ReadLineAsync()

                $responseId = Get-RpcLineId $responseLine
                if ($responseId -and $replayId -and [string]$responseId.Id -eq $replayId) {
                    continue   # the answer to our replayed initialize
                }
                if ($responseId) {
                    $pendingIds.Remove([string]$responseId.Id)
                }

                $script:Out.WriteLine($responseLine)
            }
        }

        try { $pipe.Dispose() } catch {}

        # 3. The primary is gone. If it left for a newer build, load that one too; the
        # launcher sends unanswered requests again, which is safe: it was idle when it left.
        if ($script:HasLauncher -and (Get-BuildStamp) -ne $script:BuildStamp) {
            for ($attempt = 0; $attempt -lt 12; $attempt++) {
                if (Test-NewBuild) {
                    return 'update'
                }
                Start-Sleep -Milliseconds 500
            }
        }

        # Otherwise fail what it never answered, then take over or reconnect.
        foreach ($key in @($pendingIds.Keys)) {
            $failure = New-RpcError $pendingIds[$key] -32603 'The api-cache server that handled this call stopped. Retry the call.'
            $script:Out.WriteLine((ConvertTo-JsonLine $failure))
        }

        for ($attempt = 0; $attempt -lt 10; $attempt++) {
            if (Request-PrimaryLock) {
                return 'promote'
            }

            Start-Sleep -Milliseconds (200 + (Get-Random -Maximum 300))
        }
    }
}

# ---------------------------------------------------------------------------
# Updates without restarting the harness
# ---------------------------------------------------------------------------
# A newer build in the install folder is picked up by the primary once nothing
# is running: it hands its debug window over and ends, and its launcher starts
# the new build. Forwarding copies follow when they lose the primary. Without
# a launcher, a server whose own client is still here can't hand its stdio
# over, so it only says that a newer build is waiting.
$script:NextBuildCheck  = [DateTime]::UtcNow
$script:SeenStamp       = $script:BuildStamp   # the files as of the last check
$script:RejectedStamp   = $null                # a build that doesn't parse
$script:UpdateNote      = ''                   # what the log last said about the waiting build
$script:HandingOver     = $false
$script:JobKeepMinutes  = 10

# True once a newer build is complete: its files stayed the same for a whole check, and the script parses.
function Test-NewBuild {
    $now = [DateTime]::UtcNow
    if ($now -lt $script:NextBuildCheck) {
        return $false
    }
    $script:NextBuildCheck = $now.AddSeconds(2)

    try {
        $stamp = Get-BuildStamp
    } catch {
        return $false
    }

    $isStable         = $stamp -eq $script:SeenStamp
    $script:SeenStamp = $stamp
    if ($stamp -eq $script:BuildStamp -or $stamp -eq $script:RejectedStamp -or -not $isStable) {
        return $false
    }

    $tokens      = $null
    $parseErrors = $null
    try {
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$tokens, [ref]$parseErrors)
    } catch {
        return $false   # still being written, or missing
    }

    if ($parseErrors.Count -or -not [System.IO.File]::Exists($script:PagePath)) {
        $script:RejectedStamp = $stamp
        Write-Log 'the newer build on disk is broken or incomplete, so this one keeps running until the files change again' 'error'
        return $false
    }

    return $true
}

function Write-UpdateNote([string]$Text) {
    if ($Text -ne $script:UpdateNote) {
        $script:UpdateNote = $Text
        Write-Log $Text
    }
}

# True when the primary should end now so the newer build can take over.
function Test-StepDownForNewBuild {
    if (-not (Test-NewBuild)) {
        return $false
    }

    # Only the window is left: no harness could start the new build, so it waits for one.
    if (-not $script:StdinOpen -and -not $script:PipeClients.Count) {
        return $false
    }

    if ($script:StdinOpen -and -not $script:HasLauncher) {
        Write-UpdateNote "a newer build is on disk; it loads once $(Get-ConnectionLabel $script:StdioConnection) restarts this server"
        return $false
    }

    # Running calls and results nobody has read yet only exist in this process.
    $keepSince  = [DateTime]::UtcNow.AddMinutes(-$script:JobKeepMinutes)
    $unreadJobs = @($script:Jobs.Values | Where-Object { $_.Done -and $_.DoneAt -gt $keepSince })
    if ((Get-LiveCallCount) -or $unreadJobs.Count) {
        Write-UpdateNote 'a newer build is on disk; it loads once the running calls are done and their results are read'
        return $false
    }

    # A line that just arrived is answered first.
    if ($script:StdinOpen -and $script:StdinTask.IsCompleted) {
        return $false
    }
    foreach ($client in $script:PipeClients) {
        if ($client.ReadTask -and $client.ReadTask.IsCompleted) {
            return $false
        }
    }

    Write-Log 'a newer build is on disk; handing over to it'
    return $true
}

# Tells the launcher to start the new build, and ends this process.
function Exit-ForRestart {
    try { $script:Out.WriteLine('{"launcher":"restart"}') } catch {}
    [Environment]::Exit(0)
}

function Get-HandoverPath {
    return (Join-Path (Get-WebviewBase) "handover-$($script:PipeName).json")
}

# Leaves a note for the next primary: is the debug window open, and where.
function Save-Handover {
    $note = [ordered]@{
        time       = [DateTime]::UtcNow.ToString('o')
        windowOpen = [bool]$script:Listener
        port       = 0
        token      = $script:UiToken
        mode       = $script:WebviewMode
    }
    if ($script:Listener) {
        $note.port = ([uri]$script:UiUrl).Port
    }

    try {
        [void][System.IO.Directory]::CreateDirectory((Get-WebviewBase))
        [System.IO.File]::WriteAllText((Get-HandoverPath), (ConvertTo-JsonLine $note), $script:Utf8)

        # The window outlives this process; the next primary ties it to itself.
        if ($script:WindowJob -ne [IntPtr]::Zero) {
            [void][ApiCacheWindows]::ReleaseJob($script:WindowJob)
        }

        return $true
    } catch {
        Write-Log "could not hand the debug window over: $($_.Exception.Message)" 'warn'
        return $false
    }
}

# After an update: takes the open window over, on the same port and token, so
# its page reconnects and reloads itself. Returns $false if there was no
# update, or the window could not be taken over; it then opens as usual.
function Resume-DebugWindow {
    $path = Get-HandoverPath
    if (-not [System.IO.File]::Exists($path)) {
        return $false
    }

    try {
        $note = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path, $script:Utf8))
        [System.IO.File]::Delete($path)

        $savedAt = [DateTime]::Parse([string]$note.time, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        if (([DateTime]::UtcNow - $savedAt.ToUniversalTime()).TotalSeconds -gt 60) {
            return $false
        }

        if (-not $note.windowOpen) {
            Write-Log 'updated; the debug window was closed, so it stays closed'
            return $true
        }

        $script:UiToken = [string]$note.token
        if (-not (Start-DebugUi ([int]$note.port)) -or ([uri]$script:UiUrl).Port -ne [int]$note.port) {
            return $false
        }

        $script:WebviewProfile = Join-Path (Get-WebviewBase) "webview-$($note.port)"
        $script:WebviewMode    = [string]$note.mode

        if ($script:WebviewMode -eq 'edge') {
            if (-not (Test-OwnWindowOpen)) {
                return $false
            }

            Add-WindowToJob @(Get-OwnWebviewProcesses | ForEach-Object { [int]$_.ProcessId })
        }

        Write-Log 'updated; the debug window stayed open'
        return $true
    } catch {
        Write-Log "could not take the debug window over: $($_.Exception.Message)" 'warn'
        return $false
    }
}

# ---------------------------------------------------------------------------
# Startup
# ---------------------------------------------------------------------------
$script:PipeName  = Get-PipeName
$script:StdinTask = $script:In.ReadLineAsync()

if (-not (Request-PrimaryLock)) {
    $proxyOutcome = Invoke-ProxyMode

    if ($proxyOutcome -eq 'exit') {
        exit 0
    }

    if ($proxyOutcome -eq 'update') {
        Exit-ForRestart
    }

    if ($proxyOutcome -eq 'standalone') {
        # Better than leaving the client unanswered: serve it alone, without the window.
        $script:Standalone = $true
        [Console]::Error.WriteLine('[api-cache-mcp] the running api-cache server holds the lock but does not answer; serving this client on its own, without the debug window')
    }

    # 'promote': fall through and become the primary.
}

if (-not $script:Standalone) {
    Start-PipeServer   # first thing, so waiting copies connect at once
}

# After a takeover, our own client's session is the one it started with.
if ($script:InitializeLine) {
    try {
        Set-ConnectionClient $script:StdioConnection (ConvertFrom-Json -InputObject $script:InitializeLine)
    } catch {}
}

# The slow part of starting: history, folder moves, workers, the window. It
# runs after the first turn of the main loop, so initialize is answered at
# once, or before the first tool call, whichever comes first.
$script:StartupDone = $false

function Complete-Startup {
    if ($script:StartupDone) {
        return
    }
    $script:StartupDone = $true

    Import-History

    # Only the primary rearranges cache folders.
    if (-not $script:Standalone) {
        try {
            Move-FlatCacheFolders
            Invoke-ProjectMap
        } catch {
            Write-Log "could not move cache folders into projects: $($_.Exception.Message)" 'error'
        }
    }

    try {
        Start-WorkerPool
    } catch {
        Write-Log "worker threads unavailable, calls run one at a time: $($_.Exception.Message)" 'error'
    }

    $startupSettings = Get-Settings

    $keyState = 'found'
    $keyLevel = 'info'
    if (-not $startupSettings.ApiKey) {
        $keyState = 'missing'
        $keyLevel = 'warn'
    }

    Write-Log "started (PowerShell $($PSVersionTable.PSVersion)), model $($startupSettings.Model), API key $keyState, prompt caching on ($($startupSettings.CacheTtl) TTL), $($script:History.Count) history entries" $keyLevel

    if ($script:Standalone) {
        Write-Log 'running on its own: the primary api-cache server could not be reached' 'warn'
    } elseif (Resume-DebugWindow) {
        # It was handed over by the build before this one.
    } elseif ($startupSettings.UiOpen) {
        # The debug page (and its port) only exists while its window is open.
        $opened = Open-Webview

        $openLevel = 'info'
        if ($opened.Status -notin @('opened', 'already_open', 'starting')) {
            $openLevel = 'warn'
        }

        Write-Log $opened.Message $openLevel
    } else {
        Write-Log 'debug window not opened at startup (MCP_UI_OPEN=false); debug_open_webview opens it'
    }
}

# ---------------------------------------------------------------------------
# Main loop: wait on stdin, the pipe and the HTTP listener at once, one thread.
# Calls that ask Claude run in workers, so the loop stays free for the other
# sessions; it checks on them every turn.
# The listener comes and goes with the window, so it is checked every turn.
# The primary keeps running after its own client leaves, while other clients
# are connected through the pipe or the debug window is open.
# ---------------------------------------------------------------------------
$waitClock        = New-Object System.Diagnostics.Stopwatch
$script:StdinOpen = $true
$script:ExitCode  = 1   # 0 once the loop ends normally

$script:RestartWanted = $false

try {
    while ($true) {
        # 1. Wait for the first of: a stdin line, a page request, a pipe event.
        if ($script:Listener -and -not $script:ContextTask) {
            $script:ContextTask = $script:Listener.GetContextAsync()
        }

        $tasks = New-Object 'System.Collections.Generic.List[System.Threading.Tasks.Task]'
        if ($script:StdinOpen) { $tasks.Add($script:StdinTask) }
        if ($script:ContextTask) { $tasks.Add($script:ContextTask) }
        if ($script:PipeAccept) { $tasks.Add($script:PipeAccept) }
        foreach ($client in $script:PipeClients) {
            if ($client.ReadTask) { $tasks.Add($client.ReadTask) }
        }

        # Short waits while workers run or the window is being maximized.
        $waitLimitMs = 1000
        if ($script:PendingCalls.Count -or -not $script:StartupDone -or $script:MaximizeWatch) {
            $waitLimitMs = 100
        }

        $waitClock.Restart()
        if ($tasks.Count) {
            [void][System.Threading.Tasks.Task]::WaitAny($tasks.ToArray(), $waitLimitMs)
        } else {
            Start-Sleep -Milliseconds $waitLimitMs
        }
        $waitedMs = [int]$waitClock.ElapsedMilliseconds

        # 2. Our own client's line.
        if ($script:StdinOpen -and $script:StdinTask.IsCompleted) {
            $line = $null
            if ($script:StdinTask.IsFaulted) {
                Write-Log 'stdin read failed' 'error'
            } else {
                $line = $script:StdinTask.Result
            }

            if ($null -eq $line) {
                $script:StdinOpen = $false   # our own client left
                Stop-ConnectionCalls $script:StdioConnection
                Write-Log 'the MCP client that started this server disconnected; it keeps serving while other clients are connected or the debug window is open'
            } else {
                $script:StdinTask = $script:In.ReadLineAsync()

                if (-not [string]::IsNullOrWhiteSpace($line)) {
                    Submit-RpcLine $line $script:StdioConnection $null
                }
            }
        }

        # 3. A debug page request.
        if ($script:ContextTask -and $script:ContextTask.IsCompleted) {
            $finishedTask       = $script:ContextTask
            $script:ContextTask = $null   # the next turn asks for the next request

            if ($finishedTask.IsFaulted) {
                Write-Log 'debug page listener error' 'error'
            } else {
                Invoke-HttpRequest $finishedTask.Result
            }
        }

        # 4. Piped clients, finished workers, and the window's lifetime.
        Update-Pipes
        Update-WorkerCalls
        Update-DebugUiLifetime $waitedMs
        Update-WindowMaximize

        # 5. The slow part of starting, once the first lines are answered.
        Complete-Startup

        # A newer build on disk and nothing running: hand over to it.
        if (Test-StepDownForNewBuild) {
            if (-not $script:Standalone) {
                $script:HandingOver = Save-Handover
            }
            $script:RestartWanted = $true
            break
        }

        # Nobody left and nothing running: stop, which frees the lock and the pipe name for the next primary.
        if (-not $script:StdinOpen -and -not $script:PipeClients.Count -and -not $script:Listener -and -not (Get-LiveCallCount)) {
            break
        }
    }

    $script:ExitCode = 0
} finally {
    Stop-DebugUi 'server stopping'

    # Fast path for a normal exit; the window's job object covers everything else.
    if (-not $script:HandingOver) {
        Stop-OwnWebview
    }

    foreach ($client in @($script:PipeClients)) {
        try { $client.Stream.Dispose() } catch {}
    }
    if ($script:PipeServer) {
        try { $script:PipeServer.Dispose() } catch {}
    }
    if ($script:PrimaryLock) {
        try { $script:PrimaryLock.Dispose() } catch {}
    }
    if ($script:WorkerPool -and -not $script:PendingCalls.Count) {
        try { $script:WorkerPool.Dispose() } catch {}
    }

    if ($script:RestartWanted -and $script:HasLauncher -and $script:StdinOpen) {
        Exit-ForRestart
    }

    # Ends the process even if a stopped worker is still blocked in a request,
    # so nothing is left running.
    [Environment]::Exit($script:ExitCode)
}
