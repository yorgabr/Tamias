<#
    .SYNOPSIS
    Constructs a fluent Tamias client object supporting method chaining for DPAPI credential
    management and Restic repository operations.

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
            Confirm      = $false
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
            Confirm      = $false
        }

        if ($null -ne $NewPassword) {
            $invokeParams['NewPassword'] = $NewPassword
        }

        if ($this.State.Force) {
            $invokeParams['Force'] = $true
        }

        $this.State.LastResult = Invoke-Tamias @invokeParams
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
            Confirm      = $false
        }

        if ($this.State.Force) {
            $invokeParams['Force'] = $true
        }

        $this.State.LastResult = Invoke-Tamias @invokeParams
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
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Backup' -Value {
        param([Parameter(Mandatory = $true)][string[]]$Source)

        $invokeParams = @{
            Action     = 'backup'
            Repository = $this.State.Repository
            Source     = $Source
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }

        $this.State.LastResult = Invoke-Tamias @invokeParams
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
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Restore' -Value {
        param(
            [Parameter(Mandatory = $true)][string]$Target,
            [Parameter(Mandatory = $false)][string]$SnapshotId = 'latest'
        )

        $invokeParams = @{
            Action     = 'restore'
            Repository = $this.State.Repository
            Target     = $Target
            SnapshotId = $SnapshotId
            Confirm    = $false
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams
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
            Confirm     = $false
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Snapshots' -Value {
        $invokeParams = @{
            Action     = 'snapshots'
            Repository = $this.State.Repository
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }

        $this.State.LastResult = Invoke-Tamias @invokeParams
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Result' -Value {
        return $this.State.LastResult
    }

    return $client
}