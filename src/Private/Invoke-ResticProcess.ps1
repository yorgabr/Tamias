<#
    .SYNOPSIS
    Executes Restic subprocesses securely, capturing STDOUT/STDERR and handling stale repository locks.

    .DESCRIPTION
    Spawns restic process with redirected streams and environment variables for non-interactive execution.
    Output is captured in full and echoed to the console once the process exits.

    .PARAMETER Arguments
    Array of command line options to feed to the binary.

    .PARAMETER Environment
    Hashtable containing environment variables (e.g., RESTIC_REPOSITORY, RESTIC_PASSWORD).

    .PARAMETER TimeoutSeconds
    Maximum time to wait before terminating restic. 0 (the default) means no limit: an initial
    backup or a large prune can legitimately run for hours. Ctrl+C always stops restic cleanly.

    .PARAMETER SuppressAutoUnlock
    Internal recursion guard: prevents an unlock retry from itself triggering another unlock attempt.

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

    $binaryPath = Get-ResticBinary

    # Construct explicit process start information for strict channel control and windowless execution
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

    # Inject authentication credentials and repository parameters via environment variables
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
                        $pendingLine = $process.StandardOutput.ReadLineAsync()
                    }
                }
            } else {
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
        # other hosts), so 'restic unlock' - and this function's auto-unlock on the next
        # run - can clear it.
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

    # Detect a lock conflict primarily by restic's stderr message, which is stable across
    # versions: the pinned 0.16.4 returns the generic exit code 1 for every failure type.
    # From restic 0.17.0 on, exit code 11 also signals "repository already locked", so it is
    # accepted too - but never "any non-zero exit", which would unlock on unrelated failures
    # (wrong password, network error, full disk, or another job legitimately holding the lock).
    $isLockConflict = ($exitCode -eq 11) -or ($stdErrText -match 'repository is already locked') -or ($stdErrText -match 'unable to create lock')
    if ($exitCode -ne 0 -and $isLockConflict -and -not $SuppressAutoUnlock -and $Arguments -notcontains 'unlock') {
        Write-Warning 'Repository lock conflict detected. Attempting unlock routine to ensure repository idempotency...'
        if ($Environment.ContainsKey('RESTIC_REPOSITORY')) {
            $null = Invoke-ResticProcess -Arguments @('unlock') -Environment $Environment -SuppressAutoUnlock
        }
    }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        StdOut   = $stdOutText
        StdErr   = $stdErrText
    }
}
