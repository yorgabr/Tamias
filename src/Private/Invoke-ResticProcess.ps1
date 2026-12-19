<#
    .SYNOPSIS
    Runs restic once: spawns it with redirected streams and environment variables, captures its
    output and returns the result. Lock handling lives in Invoke-ResticProcess.

    .PARAMETER Arguments
    Array of command line options to feed to the binary.

    .PARAMETER Environment
    Hashtable containing environment variables (e.g., RESTIC_REPOSITORY, RESTIC_PASSWORD).

    .PARAMETER TimeoutSeconds
    Maximum time to wait before terminating restic. 0 (the default) means no limit: an initial
    backup or a large prune can legitimately run for hours. Ctrl+C always stops restic cleanly.

    .PARAMETER CaptureOnly
    Captures stdout without echoing it to the console, for machine-readable output (e.g.
    'snapshots --json') that the caller turns into objects. stderr is still shown.

    .PARAMETER OutputLineHandler
    Script block invoked with each stdout line as soon as restic writes it (e.g. to render
    --json progress). When given, stdout is not echoed again at the end; StdOut in the result
    still holds every line. A failing handler is disabled with a warning, never aborting restic.

    .OUTPUTS
    [PSCustomObject] with ExitCode, StdOut, and StdErr properties.
#>
function Invoke-ResticProcessOnce {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [hashtable]$Environment = @{},

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 2147483647)]
        [int]$TimeoutSeconds = 0,

        [Parameter(Mandatory = $false)]
        [scriptblock]$OutputLineHandler,

        [Parameter(Mandatory = $false)]
        [switch]$CaptureOnly
    )

    $binaryPath = Get-ResticBinary

    # UseShellExecute = $false is required to redirect the standard streams; it also starts
    # restic directly instead of through the Windows shell. CreateNoWindow keeps a console
    # window from flashing up, e.g. when a scheduled job runs.
    $pinfo = New-Object System.Diagnostics.ProcessStartInfo
    $pinfo.FileName = $binaryPath
    $pinfo.UseShellExecute = $false
    $pinfo.RedirectStandardOutput = $true
    $pinfo.RedirectStandardError = $true
    $pinfo.RedirectStandardInput = $true
    $pinfo.CreateNoWindow = $true

    # restic writes UTF-8; .NET Framework would otherwise decode the pipes with the OEM code
    # page and mangle accented folder names in captured output
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $pinfo.StandardOutputEncoding = $utf8NoBom
    $pinfo.StandardErrorEncoding = $utf8NoBom

    # ProcessStartInfo.ArgumentList does not exist on .NET Framework (Windows PowerShell 5.1),
    # so arguments go through the single Arguments string, each token quoted per Win32 rules;
    # a plain space-join would break on any path containing a space (e.g. "C:\My Documents")
    $quotedArguments = foreach ($arg in $Arguments) {
        ConvertTo-Win32Argument -Value $arg
    }
    $pinfo.Arguments = $quotedArguments -join ' '

    # The password and repository travel as environment variables of the CHILD process only:
    # command-line arguments are visible to every user in Task Manager and process listings,
    # while a process's environment is readable only by its owner and administrators.
    # EnvironmentVariables starts as a copy of ours; .Add would throw on a key that exists.
    foreach ($key in $Environment.Keys) {
        if ($pinfo.EnvironmentVariables.ContainsKey($key)) {
            $pinfo.EnvironmentVariables[$key] = [string]$Environment[$key]
        } else {
            $pinfo.EnvironmentVariables.Add($key, [string]$Environment[$key])
        }
    }

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $pinfo
    $started = $false

    try {
        $started = $process.Start()
        if (-not $started) {
            throw 'Failed to spawn restic process.'
        }

        # Tamias never answers restic interactively. With stdin closed, a missing password makes
        # restic fail at once (empty password) instead of blocking forever on a prompt nobody sees
        $process.StandardInput.Close()

        # stderr is drained in the background as a whole; stdout is read line by line below so
        # callers can react while restic runs (e.g. show backup progress). Reading both pipes
        # concurrently also avoids a full-pipe-buffer deadlock. (This replaces earlier
        # Register-ObjectEvent handlers, whose queued actions could be dropped, losing stderr.)
        # ReadToEndAsync / ReadLineAsync return a Task: a handle to a read that completes later.
        # Task.Wait(ms) waits at most that long and says whether it finished; GetAwaiter().
        # GetResult() then returns the value (rethrowing a read error as is, unlike .Result,
        # which would wrap it in an AggregateException).
        $stdErrTask = $process.StandardError.ReadToEndAsync()
        $stdOutBuilder = New-Object System.Text.StringBuilder
        $pendingLine = $process.StandardOutput.ReadLineAsync()
        $handlerFailed = $false

        # Loop until stdout reaches EOF and restic has exited. Each pass blocks for at most
        # 250 ms: PowerShell only honors Ctrl+C between statements, so one long blocking wait
        # would make an hours-long backup impossible to interrupt. No limit unless
        # -TimeoutSeconds is given.
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($null -ne $pendingLine -or -not $process.HasExited) {
            if ($null -ne $pendingLine) {
                if ($pendingLine.Wait(250)) {
                    $line = $pendingLine.GetAwaiter().GetResult()
                    # $null (not '') means end of stream: restic closed stdout
                    if ($null -eq $line) {
                        $pendingLine = $null
                    } else {
                        $null = $stdOutBuilder.AppendLine($line)
                        if ($OutputLineHandler -and -not $handlerFailed) {
                            try {
                                & $OutputLineHandler $line
                            } catch {
                                # A display problem must never abort (and thereby kill) a backup
                                $handlerFailed = $true
                                Write-Warning "[Tamias] Live output handling failed and was disabled for this run: $($_.Exception.Message)"
                            }
                        }
                        # Start reading the next line; only one read may be pending at a time
                        $pendingLine = $process.StandardOutput.ReadLineAsync()
                    }
                }
            } else {
                # stdout is finished but restic has not exited yet: just wait for it
                $null = $process.WaitForExit(250)
            }

            if ($TimeoutSeconds -gt 0 -and $stopwatch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                throw "Restic process timed out after $TimeoutSeconds seconds and was terminated."
            }
        }

        # stdout is complete (EOF seen); the stderr pipe closes when restic exits
        $stdOutText = $stdOutBuilder.ToString()
        $stdErrText = $stdErrTask.GetAwaiter().GetResult()
        $exitCode = $process.ExitCode
    }
    finally {
        # Reached on timeout, on Ctrl+C (pipeline stop) and on any other error: never leave
        # restic running in the background, still holding the repository lock. restic treats
        # the lock of a dead process as stale at once on the same host (after 30 minutes from
        # other hosts), so 'restic unlock' - and Invoke-ResticProcess's auto-unlock on the
        # next run - can clear it.
        if ($started -and -not $process.HasExited) {
            try {
                $process.Kill()
                $null = $process.WaitForExit(5000)
            } catch {
                Write-Warning "Failed to terminate restic process: $($_.Exception.Message)"
            }
        }
        $process.Dispose()
    }

    # Surface restic's output to the console after completion (stdout as host text unless a
    # handler already presented it live, stderr as warnings), keeping the captured strings
    # intact for callers that parse them
    if (-not $OutputLineHandler -and -not $CaptureOnly) {
        foreach ($line in ($stdOutText -split '\r?\n')) {
            if ($line) { Write-Host $line }
        }
    }
    foreach ($line in ($stdErrText -split '\r?\n')) {
        if ($line) { Write-Warning $line }
    }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        StdOut   = $stdOutText
        StdErr   = $stdErrText
    }
}

<#
    .SYNOPSIS
    Tells whether a failed restic run failed only because the repository was locked.

    .DESCRIPTION
    Detects a lock conflict primarily by restic's stderr message, which is stable across
    versions: restic before 0.17 (possibly still on PATH) returns the generic exit code 1 for
    every failure type. From restic 0.17.0 on, exit code 11 also signals "repository already
    locked", so it is accepted too - but never "any non-zero exit", which would unlock and
    retry on unrelated failures (wrong password, network error, full disk).

    Background: restic writes a lock file into the repository while it works, so two runs
    never modify it at the same time. A run that is killed or crashes leaves its lock behind,
    and every later run refuses to start until 'restic unlock' removes it.

    .PARAMETER Result
    A result object from Invoke-ResticProcessOnce (ExitCode, StdErr).
#>
function Test-ResticLockConflict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$Result
    )

    if ($Result.ExitCode -eq 0) {
        return $false
    }
    return (($Result.ExitCode -eq 11) -or ($Result.StdErr -match 'repository is already locked') -or ($Result.StdErr -match 'unable to create lock'))
}

<#
    .SYNOPSIS
    Executes Restic subprocesses securely, capturing STDOUT/STDERR and handling stale repository locks.

    .DESCRIPTION
    Runs restic through Invoke-ResticProcessOnce. When the run fails only because the
    repository is locked, it runs 'restic unlock' and, if that succeeds, retries the original
    command ONCE.

    restic does not skip stale locks when it locks the repository - a lock left by a crashed
    or killed run blocks every later run until 'restic unlock' removes it - so without the
    retry a scheduled backup would fail once after every crash. 'unlock' removes only stale
    locks (a dead process on this host, or older than 30 minutes from another host), never one
    held by a live run, so a repository genuinely in use by another job stays locked and the
    retry fails with the same conflict; it is not retried again. Retrying is safe for every
    restic command Tamias runs: restic takes the lock before doing any work, so the failed
    attempt changed nothing. The retry gets its own -TimeoutSeconds budget.

    .PARAMETER Arguments
    Array of command line options to feed to the binary.

    .PARAMETER Environment
    Hashtable containing environment variables (e.g., RESTIC_REPOSITORY, RESTIC_PASSWORD).

    .PARAMETER TimeoutSeconds
    Maximum time for each restic run (the command, the unlock and the retry); 0 = no limit.

    .PARAMETER SuppressAutoUnlock
    Never unlock or retry; return the first result as is.

    .PARAMETER CaptureOnly
    Captures stdout without echoing it to the console (see Invoke-ResticProcessOnce).

    .PARAMETER OutputLineHandler
    Script block invoked with each stdout line as it arrives (see Invoke-ResticProcessOnce).

    .OUTPUTS
    [PSCustomObject] with ExitCode, StdOut, and StdErr properties - of the retry, when one ran.
#>
function Invoke-ResticProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [hashtable]$Environment = @{},

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 2147483647)]
        [int]$TimeoutSeconds = 0,

        [Parameter(Mandatory = $false)]
        [switch]$SuppressAutoUnlock,

        [Parameter(Mandatory = $false)]
        [scriptblock]$OutputLineHandler,

        [Parameter(Mandatory = $false)]
        [switch]$CaptureOnly
    )

    # "Splatting": a hashtable passed with @runParams binds each key to the parameter of the
    # same name, so the first run and the retry are guaranteed to use identical settings
    $runParams = @{
        Arguments         = $Arguments
        Environment       = $Environment
        TimeoutSeconds    = $TimeoutSeconds
        OutputLineHandler = $OutputLineHandler
        CaptureOnly       = $CaptureOnly
    }
    $result = Invoke-ResticProcessOnce @runParams

    # Recovery makes sense only for a repository command (RESTIC_REPOSITORY set) that is not
    # itself an unlock, and only when the caller did not opt out
    $canRecover = (-not $SuppressAutoUnlock) -and ($Arguments -notcontains 'unlock') -and $Environment.ContainsKey('RESTIC_REPOSITORY')
    if (-not $canRecover -or -not (Test-ResticLockConflict -Result $result)) {
        return $result
    }

    Write-Warning '[Tamias] Repository is locked. Removing stale locks (left by restic runs that no longer exist) and retrying once...'
    # 'restic unlock' removes only stale locks, never one held by a live run
    $unlockResult = Invoke-ResticProcessOnce -Arguments @('unlock') -Environment $Environment -TimeoutSeconds $TimeoutSeconds
    if ($unlockResult.ExitCode -ne 0) {
        Write-Warning "[Tamias] 'restic unlock' failed with exit code $($unlockResult.ExitCode); not retrying."
        return $result
    }

    # Exactly one retry: if a live run holds the lock, waiting here could take hours
    $retryResult = Invoke-ResticProcessOnce @runParams
    if (Test-ResticLockConflict -Result $retryResult) {
        Write-Warning '[Tamias] The repository is still locked: another restic run (on this or another computer) is using it right now. Try again when it finishes; a lock left by a crashed run on another computer becomes removable after 30 minutes.'
    }
    return $retryResult
}
