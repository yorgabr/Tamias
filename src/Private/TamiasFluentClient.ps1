<#
    .SYNOPSIS
    Constructs a fluent Tamias client object supporting method chaining for DPAPI credential
    management and Restic repository operations.

    .DESCRIPTION
    Every step fails fast: a failed, cancelled or invalid step throws and the rest of the chain
    is not run. Destructive steps (Restore, GfsPrune, RotateCredential, RemoveCredential, and
    SaveCredential over an existing file) ask for confirmation like the CLI does, unless
    WithForce() was called - required for unattended use.

    .OUTPUTS
    [PSCustomObject] Fluent Tamias builder instance.
#>
function New-TamiasFluentObject {
    [CmdletBinding()]
    param()

    $state = [PSCustomObject]@{
        Repository   = $null
        Password     = $null
        PasswordFile = $null
        Force        = $false
        LastResult   = $null
    }

    $client = [PSCustomObject]@{
        PSTypeName = 'Tamias.FluentClient'
        State      = $state
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'WithRepository' -Value {
        param([Parameter(Mandatory = $true)][string]$Repository)
        $this.State.Repository = $Repository
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'WithPassword' -Value {
        param([Parameter(Mandatory = $true)][System.Security.SecureString]$Password)
        $this.State.Password = $Password
        $this.State.PasswordFile = $null
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'WithPasswordFile' -Value {
        param([Parameter(Mandatory = $false)][string]$PasswordFile)
        if ([string]::IsNullOrWhiteSpace($PasswordFile)) {
            $this.State.PasswordFile = Get-DefaultTamiasCredentialPath
        } else {
            $this.State.PasswordFile = $PasswordFile
        }
        $this.State.Password = $null
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'WithForce' -Value {
        param([bool]$Force = $true)
        $this.State.Force = $Force
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'SaveCredential' -Value {
        param(
            [Parameter(Mandatory = $false)][System.Security.SecureString]$Password,
            [Parameter(Mandatory = $false)][string]$Path
        )

        $targetPath = if (-not [string]::IsNullOrWhiteSpace($Path)) {
            $Path
        } elseif (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) {
            $this.State.PasswordFile
        } else {
            Get-DefaultTamiasCredentialPath
        }

        $invokeParams = @{
            Action       = 'cred-save'
            PasswordFile = $targetPath
        }

        if ($null -ne $Password) {
            $invokeParams['Password'] = $Password
        } elseif ($null -ne $this.State.Password) {
            $invokeParams['Password'] = $this.State.Password
        }

        if ($this.State.Force) {
            $invokeParams['Force'] = $true
        }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'SaveCredential'
        $this.State.PasswordFile = $targetPath
        $this.State.Password = $null
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'TestCredential' -Value {
        param([Parameter(Mandatory = $false)][string]$Path)

        $targetPath = if (-not [string]::IsNullOrWhiteSpace($Path)) {
            $Path
        } elseif (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) {
            $this.State.PasswordFile
        } else {
            Get-DefaultTamiasCredentialPath
        }

        $this.State.LastResult = Invoke-Tamias -Action 'cred-test' -PasswordFile $targetPath
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'TestCredential'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'RotateCredential' -Value {
        param(
            [Parameter(Mandatory = $false)][System.Security.SecureString]$NewPassword,
            [Parameter(Mandatory = $false)][string]$Path
        )

        $targetPath = if (-not [string]::IsNullOrWhiteSpace($Path)) {
            $Path
        } elseif (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) {
            $this.State.PasswordFile
        } else {
            Get-DefaultTamiasCredentialPath
        }

        $invokeParams = @{
            Action       = 'cred-rotate'
            Repository   = $this.State.Repository
            PasswordFile = $targetPath
        }

        if ($null -ne $NewPassword) {
            $invokeParams['NewPassword'] = $NewPassword
        }

        if ($this.State.Force) {
            $invokeParams['Force'] = $true
        }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'RotateCredential'
        $this.State.PasswordFile = $targetPath
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'RemoveCredential' -Value {
        param([Parameter(Mandatory = $false)][string]$Path)

        $targetPath = if (-not [string]::IsNullOrWhiteSpace($Path)) {
            $Path
        } elseif (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) {
            $this.State.PasswordFile
        } else {
            Get-DefaultTamiasCredentialPath
        }

        $invokeParams = @{
            Action       = 'cred-remove'
            PasswordFile = $targetPath
        }

        if ($this.State.Force) {
            $invokeParams['Force'] = $true
        }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'RemoveCredential'
        if ($this.State.PasswordFile -eq $targetPath) {
            $this.State.PasswordFile = $null
        }
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Init' -Value {
        $invokeParams = @{
            Action     = 'init'
            Repository = $this.State.Repository
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Init'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Backup' -Value {
        param(
            [Parameter(Mandatory = $true)][string[]]$Source,
            [Parameter(Mandatory = $false)][string[]]$Exclude
        )

        $invokeParams = @{
            Action     = 'backup'
            Repository = $this.State.Repository
            Source     = $Source
        }
        if ($Exclude) { $invokeParams['Exclude'] = $Exclude }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Backup'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Verify' -Value {
        $invokeParams = @{
            Action     = 'verify'
            Repository = $this.State.Repository
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Verify'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Restore' -Value {
        param(
            [Parameter(Mandatory = $true)][string]$Target,
            [Parameter(Mandatory = $false)][string]$SnapshotId = 'latest',
            # Sentinel default: a script method cannot tell an omitted argument from an explicit
            # $null, and an empty selection (e.g. $wanted.Path matching nothing) must reach
            # Invoke-Tamias - which refuses it - instead of silently restoring the whole snapshot
            [Parameter(Mandatory = $false)][string[]]$Include = '::tamias-not-specified::',
            [Parameter(Mandatory = $false)][string[]]$Exclude
        )

        $invokeParams = @{
            Action     = 'restore'
            Repository = $this.State.Repository
            Target     = $Target
            SnapshotId = $SnapshotId
        }
        if (@($Include) -notcontains '::tamias-not-specified::') { $invokeParams['Include'] = $Include }
        if ($Exclude) { $invokeParams['Exclude'] = $Exclude }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Restore'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'GfsPrune' -Value {
        param(
            [int]$KeepDaily = 7,
            [int]$KeepWeekly = 4,
            [int]$KeepMonthly = 12,
            [int]$KeepYearly = 1
        )

        $invokeParams = @{
            Action      = 'gfs-prune'
            Repository  = $this.State.Repository
            KeepDaily   = $KeepDaily
            KeepWeekly  = $KeepWeekly
            KeepMonthly = $KeepMonthly
            KeepYearly  = $KeepYearly
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'GfsPrune'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Snapshots' -Value {
        $invokeParams = @{
            Action      = 'snapshots'
            Repository  = $this.State.Repository
            # Listing actions return objects, and an empty repository legitimately returns none,
            # so failure is detected through the error stream rather than Assert-TamiasFluentResult
            ErrorAction = 'Stop'
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }

        $this.State.LastResult = @(Invoke-Tamias @invokeParams)
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Ls' -Value {
        param(
            [Parameter(Mandatory = $false)][string]$SnapshotId = 'latest',
            [Parameter(Mandatory = $false)][string]$Path,
            [Parameter(Mandatory = $false)][bool]$Recurse = $false
        )

        $invokeParams = @{
            Action      = 'ls'
            Repository  = $this.State.Repository
            SnapshotId  = $SnapshotId
            ErrorAction = 'Stop'
        }
        if ($Path) { $invokeParams['Path'] = $Path }
        if ($Recurse) { $invokeParams['Recurse'] = $true }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }

        $this.State.LastResult = @(Invoke-Tamias @invokeParams)
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Result' -Value {
        return $this.State.LastResult
    }

    return $client
}
<#
    .SYNOPSIS
    Stops a fluent Tamias chain when the step just executed did not succeed.

    .DESCRIPTION
    Invoke-Tamias reports a failed restic run as a non-terminating error and a declined
    confirmation by returning nothing. Inside a method chain neither stops the next step
    (e.g. Backup() would still run after a failed Init()), so both - plus an invalid credential
    reported by cred-test - become a terminating error naming the step that failed.

    .PARAMETER Result
    The value Invoke-Tamias returned for the step.

    .PARAMETER Operation
    Name of the fluent method, used in the error message.
#>
function Assert-TamiasFluentResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [object]$Result,

        [Parameter(Mandatory = $true)]
        [string]$Operation
    )

    if ($null -eq $Result) {
        throw "[Tamias] $Operation() was cancelled or produced no result; the remaining chained operations were not run."
    }

    if ($Result.PSObject.Properties['ExitCode'] -and $Result.ExitCode -ne 0) {
        $detail = if ($Result.StdErr) { " restic reported: $($Result.StdErr.Trim())" } else { '' }
        throw "[Tamias] $Operation() failed with exit code $($Result.ExitCode); the remaining chained operations were not run.$detail"
    }

    if ($Result.PSObject.Properties['Valid'] -and -not $Result.Valid) {
        throw "[Tamias] $Operation() found an invalid credential file '$($Result.Path)': $($Result.Error)"
    }
}
