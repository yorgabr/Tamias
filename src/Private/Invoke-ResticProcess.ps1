<#
    .SYNOPSIS
    Executes Restic subprocesses securely, streaming STDOUT/STDERR and handling stale repository locks.

    .DESCRIPTION
    Spawns restic process with redirected streams and environment variables for non-interactive execution.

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

    # Add each argument individually via ArgumentList so the CLR performs correct Win32
    # quoting/escaping per-token; joining into a single space-delimited string (the previous
    # approach) breaks silently on any path containing a space (e.g. "C:\My Documents")
    foreach ($arg in $Arguments) {
        $pinfo.ArgumentList.Add($arg)
    }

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

    # Accumulate output as structured text (in addition to live Write-Host/Write-Warning
    # streaming) so callers can inspect it afterward - e.g. to detect a lock conflict by
    # message text, or to parse 'snapshots' output programmatically
    $stdOutBuilder = New-Object System.Text.StringBuilder
    $stdErrBuilder = New-Object System.Text.StringBuilder

    $outputSubscriber = Register-ObjectEvent -InputObject $process -EventName 'OutputDataReceived' -MessageData $stdOutBuilder -Action {
        if ($Event.SourceEventArgs.Data) {
            Write-Host $Event.SourceEventArgs.Data
            $null = $Event.MessageData.AppendLine($Event.SourceEventArgs.Data)
        }
    }
    $errorSubscriber = Register-ObjectEvent -InputObject $process -EventName 'ErrorDataReceived' -MessageData $stdErrBuilder -Action {
        if ($Event.SourceEventArgs.Data) {
            Write-Warning $Event.SourceEventArgs.Data
            $null = $Event.MessageData.AppendLine($Event.SourceEventArgs.Data)
        }
    }

    try {
        $started = $process.Start()
        if (-not $started) {
            throw 'Failed to spawn restic process.'
        }

        $process.BeginOutputReadLine()
        $process.BeginErrorReadLine()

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

        $exitCode = $process.ExitCode
    }
    finally {
        # Always release event subscriptions tied to this process instance; leaving them
        # registered leaks memory and can duplicate output handlers across repeated calls
        # in a long-lived session (e.g. a scheduled/looping backup job)
        Unregister-Event -SourceIdentifier $outputSubscriber.Name -ErrorAction SilentlyContinue
        Unregister-Event -SourceIdentifier $errorSubscriber.Name -ErrorAction SilentlyContinue
        Remove-Job -Name $outputSubscriber.Name -Force -ErrorAction SilentlyContinue
        Remove-Job -Name $errorSubscriber.Name -Force -ErrorAction SilentlyContinue
    }

    $stdOutText = $stdOutBuilder.ToString()
    $stdErrText = $stdErrBuilder.ToString()

    # Detect a lock conflict by restic's stable stderr message rather than by exit code.
    # Restic only started returning a dedicated exit code (11) for lock conflicts as of
    # v0.17.0; the version pinned by Get-ResticBinary (0.16.4) still returns the generic
    # exit code 1 for every failure type, so exit-code-based detection would either never
    # fire (too version-fragile) or fire on unrelated failures (wrong password, network
    # error, full disk). The stderr text is stable across restic versions.
    $isLockConflict = $stdErrText -match 'repository is already locked' -or $stdErrText -match 'unable to create lock'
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
