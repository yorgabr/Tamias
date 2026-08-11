<#
    .SYNOPSIS
    Executes Restic subprocesses securely, streaming STDOUT/STDERR and handling stale repository locks.

    .PARAMETER Arguments
    Array of command line options to feed to the binary.

    .PARAMETER Environment
    Hashtable containing environment variables (e.g., RESTIC_REPOSITORY, RESTIC_PASSWORD).
#>
function Invoke-ResticProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [hashtable]$Environment = @{}
    )

    $binaryPath = Get-ResticBinary

    # Construct explicit process start information for strict channel control and windowless execution
    $pinfo = New-Object System.Diagnostics.ProcessStartInfo
    $pinfo.FileName =$binaryPath
    $pinfo.Arguments = ($Arguments -join ' ')
    $pinfo.UseShellExecute =$false
    $pinfo.RedirectStandardOutput =$true
    $pinfo.RedirectStandardError =$true
    $pinfo.CreateNoWindow =$true

    # Inject authentication credentials and repository parameters via environment variables rather than CLI options
    foreach ($key in$Environment.Keys) {
        if ($pinfo.EnvironmentVariables.ContainsKey($key)) {
            $pinfo.EnvironmentVariables[$key] = [string]$Environment[$key]
        } else {
            $pinfo.EnvironmentVariables.Add($key, [string]$Environment[$key])
        }
    }

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo =$pinfo

    # Asynchronous output handlers preserve stream synchronization and permit realtime console output
    $outScript = { if ($Event.SourceEventArgs.Data) { Write-Host $Event.SourceEventArgs.Data } }$errScript = { if ($Event.SourceEventArgs.Data) { Write-Warning$Event.SourceEventArgs.Data } }

    $null = Register-ObjectEvent -InputObject$process -EventName 'OutputDataReceived' -Action $outScript$null = Register-ObjectEvent -InputObject $process -EventName 'ErrorDataReceived' -Action$errScript

    $started =$process.Start()
    if (-not $started) {
        throw 'Failed to spawn restic process.'
    }

    $process.BeginOutputReadLine()$process.BeginErrorReadLine()

    # Block until execution concludes or an external interrupt signal is intercepted
    $process.WaitForExit()

    # Automatic recovery mechanism: remove lingering locks if an interrupted backup job left repository locked
    if ($process.ExitCode -ne 0 -and$Arguments -notcontains 'unlock') {
        Write-Warning 'Process exited with non-zero code. Attempting unlock routine to ensure repository idempotency...'
        $unlockArgs = @('unlock')
        if ($Environment.ContainsKey('RESTIC_REPOSITORY')) {
            Invoke-ResticProcess -Arguments $unlockArgs -Environment$Environment
        }
    }

    return $process.ExitCode
}<#
    .SYNOPSIS
    Executes Restic subprocesses securely, streaming STDOUT/STDERR and handling stale repository locks.

    .PARAMETER Arguments
    Array of command line options to feed to the binary.

    .PARAMETER Environment
    Hashtable containing environment variables (e.g., RESTIC_REPOSITORY, RESTIC_PASSWORD).
#>
function Invoke-ResticProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $false)]
        [hashtable]$Environment = @{}
    )

    $binaryPath = Get-ResticBinary

    # Construct explicit process start information for strict channel control and windowless execution
    $pinfo = New-Object System.Diagnostics.ProcessStartInfo
    $pinfo.FileName =$binaryPath
    $pinfo.Arguments = ($Arguments -join ' ')
    $pinfo.UseShellExecute =$false
    $pinfo.RedirectStandardOutput =$true
    $pinfo.RedirectStandardError =$true
    $pinfo.CreateNoWindow =$true

    # Inject authentication credentials and repository parameters via environment variables rather than CLI options
    foreach ($key in$Environment.Keys) {
        if ($pinfo.EnvironmentVariables.ContainsKey($key)) {
            $pinfo.EnvironmentVariables[$key] = [string]$Environment[$key]
        } else {
            $pinfo.EnvironmentVariables.Add($key, [string]$Environment[$key])
        }
    }

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo =$pinfo

    # Asynchronous output handlers preserve stream synchronization and permit realtime console output
    $outScript = { if ($Event.SourceEventArgs.Data) { Write-Host $Event.SourceEventArgs.Data } }$errScript = { if ($Event.SourceEventArgs.Data) { Write-Warning$Event.SourceEventArgs.Data } }

    $null = Register-ObjectEvent -InputObject$process -EventName 'OutputDataReceived' -Action $outScript$null = Register-ObjectEvent -InputObject $process -EventName 'ErrorDataReceived' -Action$errScript

    $started =$process.Start()
    if (-not $started) {
        throw 'Failed to spawn restic process.'
    }

    $process.BeginOutputReadLine()$process.BeginErrorReadLine()

    # Block until execution concludes or an external interrupt signal is intercepted
    $process.WaitForExit()

    # Automatic recovery mechanism: remove lingering locks if an interrupted backup job left repository locked
    if ($process.ExitCode -ne 0 -and$Arguments -notcontains 'unlock') {
        Write-Warning 'Process exited with non-zero code. Attempting unlock routine to ensure repository idempotency...'
        $unlockArgs = @('unlock')
        if ($Environment.ContainsKey('RESTIC_REPOSITORY')) {
            Invoke-ResticProcess -Arguments $unlockArgs -Environment$Environment
        }
    }

    return $process.ExitCode
}