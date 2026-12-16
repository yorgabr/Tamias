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
    Maximum time to wait for the subprocess before forcibly terminating it. Defaults to 3600 (1 hour).

    .PARAMETER SuppressAutoUnlock
    Internal recursion guard: prevents an unlock retry from itself triggering another unlock attempt.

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
        [int]$TimeoutSeconds = 3600,

        [Parameter(Mandatory = $false)]
        [switch]$SuppressAutoUnlock
    )

    $binaryPath = Get-ResticBinary

    # Construct explicit process start information for strict channel control and windowless execution
    $pinfo = New-Object System.Diagnostics.ProcessStartInfo
    $pinfo.FileName = $binaryPath
    $pinfo.UseShellExecute = $false
    $pinfo.RedirectStandardOutput = $true
    $pinfo.RedirectStandardError = $true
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

    try {
        $started = $process.Start()
        if (-not $started) {
            throw 'Failed to spawn restic process.'
        }

        # Drain both pipes concurrently from the start. This replaces the previous
        # Register-ObjectEvent handlers, whose actions only run when the engine is idle (not
        # during the blocking wait below) and could still be queued when the subscriptions
        # were removed - silently losing stderr and, with it, lock-conflict detection.
        # Reading both streams at once also avoids a full-pipe-buffer deadlock.
        $stdOutTask = $process.StandardOutput.ReadToEndAsync()
        $stdErrTask = $process.StandardError.ReadToEndAsync()

        # Bound the wait: an unresponsive or hung restic process (e.g. blocked on an unexpected
        # interactive prompt, or a network share that stopped responding) must not hang the
        # calling pipeline forever
        $exited = $process.WaitForExit($TimeoutSeconds * 1000)
        if (-not $exited) {
            try {
                $process.Kill()
            } catch {
                Write-Warning "Failed to terminate timed-out restic process: $($_.Exception.Message)"
            }
            throw "Restic process timed out after $TimeoutSeconds seconds and was terminated."
        }

        # Both pipes reach EOF once the process has exited; awaiting the read tasks guarantees
        # the captured text is complete before anything inspects it
        $stdOutText = $stdOutTask.GetAwaiter().GetResult()
        $stdErrText = $stdErrTask.GetAwaiter().GetResult()
        $exitCode = $process.ExitCode
    }
    finally {
        $process.Dispose()
    }

    # Surface restic's output to the console after completion (stdout as host text, stderr as
    # warnings), keeping the captured strings intact for callers that parse them
    foreach ($line in ($stdOutText -split '\r?\n')) {
        if ($line) { Write-Host $line }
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
