<#
  api-cache launcher, for Windows PowerShell 5.1.

  Each harness runs mcp-server.bat, which runs this script. It holds the
  harness's stdin and stdout and passes every line on to the server,
  mcp-server.ps1, which it runs as a child process. So the server can be
  replaced while the harness stays connected:

  - When the server finds a newer build in the install folder and is idle, it
    writes a restart line and ends. This script starts the new build, repeats
    the harness's initialize to it, and tells the harness that the tools may
    have changed.
  - When the server stops by itself (a crash), it is started again. If it
    keeps failing, calls are answered with the reason, and the next try comes
    when a server file changes or a call arrives 30 s or more later.

  The server ends with this script: its stdin closes, which it takes as "the
  client left". This file changes rarely, because a new version of it only
  loads when the harness restarts it.
#>

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

trap {
    [Console]::Error.WriteLine("[api-cache-mcp] launcher failed: $($_.Exception.Message)")
    exit 1
}

$script:ServerPath   = Join-Path $PSScriptRoot 'mcp-server.ps1'
$script:PagePath     = [System.IO.Path]::Combine($PSScriptRoot, 'lib', 'webview.html')
$script:RestartLine  = '{"launcher":"restart"}'   # written by the server as its last line
$script:MaxFailures  = 3
$script:RetryAfterS  = 30
$script:CloseGraceMs = 5000

# PS 5.1 quirk: without this, ConvertTo-Json emits arrays as {"value":[...],"Count":n}.
Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue

$env:API_CACHE_LAUNCHER = '1'   # inherited by the server: it may ask for a restart

# Raw stdin/stdout as UTF-8 without BOM, bypassing console code pages.
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
$script:In   = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $script:Utf8)
$script:Out  = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $script:Utf8)

$script:Out.NewLine   = "`n"
$script:Out.AutoFlush = $true

# The running server: @{ Process; Writer; Queue; WriteTask; OutTask; ErrTask; StartedAt }, or $null.
$script:Server = $null

$script:InitializeLine = $null       # the harness's own initialize, repeated to every new server
$script:ReplayId       = $null       # the id of that repeat; its answer is not passed on
$script:Unanswered     = [ordered]@{}   # request id -> @{ Id; Line }

$script:Failures     = 0             # server ends in a row without a restart line
$script:NextStart    = [DateTime]::UtcNow
$script:LastError    = ''
$script:FailedStamp  = $null         # the server files' stamp when it kept failing

function Write-ErrorLine([string]$Text) {
    try { [Console]::Error.WriteLine($Text) } catch {}
}

# Changes whenever one of the server's files changes.
function Get-BuildStamp {
    $parts = foreach ($path in @($script:ServerPath, $script:PagePath)) {
        $file = New-Object System.IO.FileInfo $path
        if ($file.Exists) {
            "$($file.LastWriteTimeUtc.Ticks):$($file.Length)"
        } else {
            'missing'
        }
    }

    return ($parts -join '|')
}

# ---------------------------------------------------------------------------
# The server process
# ---------------------------------------------------------------------------
function Start-Server {
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName               = Join-Path $PSHOME 'powershell.exe'
    $startInfo.Arguments              = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$($script:ServerPath)`""
    $startInfo.UseShellExecute        = $false
    $startInfo.CreateNoWindow         = $true
    $startInfo.RedirectStandardInput  = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError  = $true
    $startInfo.StandardOutputEncoding = $script:Utf8
    $startInfo.StandardErrorEncoding  = $script:Utf8

    $process = [System.Diagnostics.Process]::Start($startInfo)

    # Process.StandardInput would use the console code page.
    $writer = New-Object System.IO.StreamWriter($process.StandardInput.BaseStream, $script:Utf8)
    $writer.NewLine   = "`n"
    $writer.AutoFlush = $true

    $script:Server = @{
        Process   = $process
        Writer    = $writer
        Queue     = New-Object 'System.Collections.Generic.Queue[string]'
        WriteTask = $null
        OutTask   = $process.StandardOutput.ReadLineAsync()
        ErrTask   = $process.StandardError.ReadLineAsync()
        StartedAt = [DateTime]::UtcNow
    }

    # Introduce the harness, unless its own initialize is still unanswered and is sent again below.
    $script:ReplayId = $null
    if ($script:InitializeLine) {
        $initialize = ConvertFrom-Json -InputObject $script:InitializeLine

        if (-not $script:Unanswered.Contains([string]$initialize.id)) {
            $script:ReplayId = 'launcher-' + [guid]::NewGuid().ToString('N')
            $initialize.id   = $script:ReplayId

            $script:Server.Queue.Enqueue((ConvertTo-Json -InputObject $initialize -Depth 20 -Compress))
            $script:Server.Queue.Enqueue('{"jsonrpc":"2.0","method":"notifications/initialized"}')
        }
    }

    # Requests the previous server never took.
    foreach ($request in @($script:Unanswered.Values)) {
        $script:Server.Queue.Enqueue($request.Line)
    }
}

# Sends queued lines without blocking, so a server that is busy writing can't lock up both sides.
function Send-QueuedLines {
    $server = $script:Server

    while ($server.Queue.Count -and (-not $server.WriteTask -or $server.WriteTask.IsCompleted)) {
        try {
            $server.WriteTask = $server.Writer.WriteLineAsync($server.Queue.Dequeue())
        } catch {
            $server.Queue.Clear()   # the server is gone; its output ends too, which is handled there
            return
        }
    }
}

# Closes the server's stdin and waits for it to end; one that doesn't is ended.
function Close-Server {
    $server        = $script:Server
    $script:Server = $null

    try { $server.Process.StandardInput.BaseStream.Dispose() } catch {}

    try {
        if (-not $server.Process.WaitForExit($script:CloseGraceMs)) {
            $server.Process.Kill()
        }
    } catch {}

    try { $server.Process.Dispose() } catch {}
}

# ---------------------------------------------------------------------------
# Lines
# ---------------------------------------------------------------------------
function Send-Unavailable($Request) {
    $reason = 'The api-cache server is not running and will be started again. Retry the call.'
    if ($script:LastError) {
        $reason += " Last error: $($script:LastError)"
    }

    $answer = [ordered]@{ jsonrpc = '2.0'; id = $Request.Id; error = [ordered]@{ code = -32603; message = $reason } }
    $script:Out.WriteLine((ConvertTo-Json -InputObject $answer -Depth 5 -Compress))
}

# A line from the harness.
function Receive-HarnessLine([string]$Line) {
    if ([string]::IsNullOrWhiteSpace($Line)) {
        return
    }

    $message = $null
    try { $message = ConvertFrom-Json -InputObject $Line } catch {}

    $request = $null
    if ($message -and $message.method -and $null -ne $message.id) {
        $request = @{ Id = $message.id; Line = $Line }

        if ($message.method -eq 'initialize') {
            $script:InitializeLine = $Line
        }
    }

    # A cancelled request gets no answer, and must not be sent to the next server.
    if ($message -and $message.method -eq 'notifications/cancelled' -and $message.params) {
        $script:Unanswered.Remove([string]$message.params.requestId)
    }

    if ($script:Server) {
        if ($request) {
            $script:Unanswered[[string]$request.Id] = $request
        }
        $script:Server.Queue.Enqueue($Line)
        return
    }

    # The server is down. After repeated failures say so; otherwise it starts within a second and gets the request then.
    if (-not $request) {
        return
    }

    if ($script:Failures -ge $script:MaxFailures -and [DateTime]::UtcNow -lt $script:NextStart) {
        Send-Unavailable $request
        return
    }
    $script:Unanswered[[string]$request.Id] = $request
}

# A line from the server.
function Receive-ServerLine([string]$Line) {
    $id = $null

    if ($Line -match '^\{"jsonrpc":"2\.0","id":(-?\d+|"[\w.:-]*")[,}]') {
        $id = $Matches[1].Trim('"')
    } else {
        try { $id = (ConvertFrom-Json -InputObject $Line).id } catch {}
    }

    if ($null -ne $id) {
        if ($script:ReplayId -and [string]$id -eq $script:ReplayId) {
            # The new server is up. Its tools may differ from the old one's.
            $script:ReplayId = $null
            $script:Failures = 0
            $script:Out.WriteLine('{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}')
            return
        }

        $script:Failures = 0
        $script:Unanswered.Remove([string]$id)
    }

    $script:Out.WriteLine($Line)
}

# The server ended without asking for a restart.
function Receive-ServerFailure {
    Close-Server

    $script:Failures++
    $script:NextStart = [DateTime]::UtcNow.AddSeconds(1)

    # Unlike after a restart line, the server may have worked on these, so they are not sent again.
    foreach ($request in @($script:Unanswered.Values)) {
        Send-Unavailable $request
    }
    $script:Unanswered.Clear()

    if ($script:Failures -ge $script:MaxFailures) {
        $script:NextStart   = [DateTime]::UtcNow.AddSeconds($script:RetryAfterS)
        $script:FailedStamp = Get-BuildStamp
        Write-ErrorLine "[api-cache-mcp] the server ended $($script:Failures) times in a row; it is tried again when its files change or a call arrives in $($script:RetryAfterS) s or later"
    }
}

# True when a stopped server should be started now.
function Test-StartDue {
    if ($script:Failures -lt $script:MaxFailures) {
        return ([DateTime]::UtcNow -ge $script:NextStart)
    }

    # It kept failing: a changed file or a waiting call starts it.
    if ((Get-BuildStamp) -ne $script:FailedStamp) {
        $script:Failures  = 0
        $script:NextStart = [DateTime]::UtcNow.AddSeconds(3)   # the other files may still be on their way
        return $false
    }

    return [bool]$script:Unanswered.Count
}

# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------
$stdinTask = $script:In.ReadLineAsync()
$closingAt = $null   # when the harness left

while ($true) {
    # 1. Start the server if it isn't running.
    if (-not $script:Server) {
        if ($closingAt) {
            break
        }

        if (Test-StartDue) {
            Start-Server
        }
    }

    # 2. Wait for a line from either side.
    $tasks = New-Object 'System.Collections.Generic.List[System.Threading.Tasks.Task]'
    if (-not $closingAt) {
        $tasks.Add($stdinTask)
    }
    if ($script:Server) {
        Send-QueuedLines

        $tasks.Add($script:Server.OutTask)
        if ($script:Server.ErrTask) {
            $tasks.Add($script:Server.ErrTask)
        }
        if ($script:Server.Queue.Count) {
            $tasks.Add($script:Server.WriteTask)
        }
    }

    if ($tasks.Count) {
        [void][System.Threading.Tasks.Task]::WaitAny($tasks.ToArray(), 500)
    } else {
        Start-Sleep -Milliseconds 500
    }

    # 3. The harness: a line, or the end of its stdin.
    if (-not $closingAt -and $stdinTask.IsCompleted) {
        $line = $null
        if (-not $stdinTask.IsFaulted) {
            $line = $stdinTask.Result
        }

        if ($null -eq $line) {
            $closingAt = [DateTime]::UtcNow
        } else {
            $stdinTask = $script:In.ReadLineAsync()
            Receive-HarnessLine $line
        }
    }

    if (-not $script:Server) {
        continue
    }

    # 4. The server's stderr: passed on, and kept as the reason if it fails.
    if ($script:Server.ErrTask -and $script:Server.ErrTask.IsCompleted) {
        $errorText = $null
        if (-not $script:Server.ErrTask.IsFaulted) {
            $errorText = $script:Server.ErrTask.Result
        }

        if ($null -eq $errorText) {
            $script:Server.ErrTask = $null
        } else {
            $script:Server.ErrTask = $script:Server.Process.StandardError.ReadLineAsync()
            Write-ErrorLine $errorText

            if ($errorText.Trim()) {
                $script:LastError = $errorText.Trim()
            }
        }
    }

    # 5. The server's stdout: an answer, the restart line, or its end.
    if ($script:Server.OutTask.IsCompleted) {
        $line = $null
        if (-not $script:Server.OutTask.IsFaulted) {
            $line = $script:Server.OutTask.Result
        }

        if ($null -eq $line) {
            Receive-ServerFailure
        } elseif ($line -eq $script:RestartLine) {
            Close-Server
            $script:Failures  = 0
            $script:LastError = ''
            $script:NextStart = [DateTime]::UtcNow
        } else {
            $script:Server.OutTask = $script:Server.Process.StandardOutput.ReadLineAsync()
            Receive-ServerLine $line
        }
    }

    # 6. The harness left: let the server finish what it was asked, for a moment, then go.
    if ($closingAt -and $script:Server) {
        $finished = -not $script:Unanswered.Count -and -not $script:Server.Queue.Count
        $waitedMs = ([DateTime]::UtcNow - $closingAt).TotalMilliseconds

        if ($finished -or $waitedMs -ge $script:CloseGraceMs) {
            break
        }
    }
}

# The server sees its stdin end. It stops, or keeps serving other harnesses or its open window.
if ($script:Server) {
    try { $script:Server.Process.StandardInput.BaseStream.Dispose() } catch {}
}

[Environment]::Exit(0)
