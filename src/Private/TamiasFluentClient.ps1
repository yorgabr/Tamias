<#
    .SYNOPSIS
    Constructs a fluent Tamias client object supporting method chaining for DPAPI credential
    management and Restic repository operations.

    .DESCRIPTION
    How it is built: Windows PowerShell 5.1 classes are awkward inside modules, so the client
    is a plain object with ScriptMethod members. Inside a ScriptMethod, $this is the object the
    method was called on; every method stores what it needs in $this.State and returns $this,
    which is what makes chaining possible. Each operation is a thin layer over Invoke-Tamias:
    it collects the parameters from State into a hashtable and splats it (@invokeParams).

    Rules every step follows:
      - Fail fast: a failed, cancelled or invalid step throws, and the rest of the chain is not
        run (Assert-TamiasFluentResult, at the end of this file).
      - Same safety as the CLI: destructive steps (Restore, GfsPrune, RotateCredential,
        RemoveCredential, SaveCredential over an existing file, Unschedule, Schedule over an
        existing job) ask for confirmation unless WithForce() was called - which unattended
        scripts need.
      - Informative failures: a failing step ends in the chain's own exception, with restic's
        stderr, also when the caller runs with $ErrorActionPreference = 'Stop'. Steps call
        Invoke-Tamias with -ErrorAction Continue so its error record cannot pre-empt that
        message.
      - Defaults: WithTimeout() and WithRetention() apply to every later step, including
        Schedule. WithJob() points Backup, Verify, Restore, GfsPrune, Snapshots, Ls,
        TestRestore and the key steps at a scheduled job instead of
        WithRepository()/WithPasswordFile(). FromHost() makes Snapshots, Ls, Restore and
        TestRestore use another computer's snapshots, like -Hostname.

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
        Force          = $false
        TimeoutSeconds = 0
        KeepDaily      = 7
        KeepWeekly     = 4
        KeepMonthly    = 12
        KeepYearly     = 1
        RetentionSet   = $false
        JobName        = $null
        Hostname       = $null
        LastResult     = $null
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
        # A password and a password file are alternatives: setting one clears the other, just
        # as Invoke-Tamias refuses -Password together with -PasswordFile
        $this.State.Password = $Password
        $this.State.PasswordFile = $null
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'WithPasswordFile' -Value {
        param([Parameter(Mandatory = $false)][string]$PasswordFile)
        # No argument means the default credential file that 'tamias cred-save' writes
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

    $client | Add-Member -MemberType ScriptMethod -Name 'WithTimeout' -Value {
        param([Parameter(Mandatory = $true)][int]$Seconds)
        # Same contract as -TimeoutSeconds: per restic run, 0 = no limit
        if ($Seconds -lt 0) {
            throw '[Tamias] WithTimeout() needs 0 (no limit) or a positive number of seconds.'
        }
        $this.State.TimeoutSeconds = $Seconds
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'WithJob' -Value {
        param([Parameter(Mandatory = $true)][string]$Name)
        # Backup, Verify, Restore, GfsPrune, Snapshots and Ls then take the repository and
        # credential file from that scheduled job, like -JobName on the CLI; Init, the
        # credential steps and Schedule keep using WithRepository()/WithPasswordFile()
        if ([string]::IsNullOrWhiteSpace($Name)) {
            throw '[Tamias] WithJob() needs the name of a scheduled job.'
        }
        $this.State.JobName = $Name
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'FromHost' -Value {
        param([Parameter(Mandatory = $true)][string]$Hostname)
        # Like -Hostname: Snapshots() lists that computer's snapshots, and Ls(), Restore() and
        # TestRestore() without a snapshot id use the newest one taken there
        if ([string]::IsNullOrWhiteSpace($Hostname)) {
            throw '[Tamias] FromHost() needs the name of the computer whose snapshots to use.'
        }
        $this.State.Hostname = $Hostname
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'WithRetention' -Value {
        param(
            [Parameter(Mandatory = $true)][int]$KeepDaily,
            [Parameter(Mandatory = $true)][int]$KeepWeekly,
            [Parameter(Mandatory = $true)][int]$KeepMonthly,
            [Parameter(Mandatory = $true)][int]$KeepYearly
        )
        foreach ($keep in @($KeepDaily, $KeepWeekly, $KeepMonthly, $KeepYearly)) {
            if ($keep -lt 0) {
                throw '[Tamias] WithRetention() values cannot be negative.'
            }
        }
        $this.State.KeepDaily = $KeepDaily
        $this.State.KeepWeekly = $KeepWeekly
        $this.State.KeepMonthly = $KeepMonthly
        $this.State.KeepYearly = $KeepYearly
        $this.State.RetentionSet = $true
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

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'SaveCredential'
        # From now on, later steps unlock the repository with the file just written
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
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        if ($this.State.Force) {
            $invokeParams['Force'] = $true
        }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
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

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'RemoveCredential'
        # Forget a file that no longer exists, so a later step cannot try to use it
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
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Init'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Backup' -Value {
        param(
            # Optional with WithJob(): the job's sources are used
            [Parameter(Mandatory = $false)][string[]]$Source,
            [Parameter(Mandatory = $false)][string[]]$Exclude
        )

        $invokeParams = @{
            Action = 'backup'
        }
        if ($Source) { $invokeParams['Source'] = $Source }
        if ($Exclude) { $invokeParams['Exclude'] = $Exclude }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Backup'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Verify' -Value {
        $invokeParams = @{
            Action     = 'verify'
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Verify'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Restore' -Value {
        param(
            [Parameter(Mandatory = $true)][string]$Target,
            # Omitted = 'latest', or with WithJob() the newest snapshot of that job on this computer
            [Parameter(Mandatory = $false)][string]$SnapshotId,
            # Sentinel default: a script method cannot tell an omitted argument from an explicit
            # $null, and an empty selection (e.g. $wanted.Path matching nothing) must reach
            # Invoke-Tamias - which refuses it - instead of silently restoring the whole snapshot
            [Parameter(Mandatory = $false)][string[]]$Include = '::tamias-not-specified::',
            [Parameter(Mandatory = $false)][string[]]$Exclude
        )

        $invokeParams = @{
            Action = 'restore'
            Target = $Target
        }
        if (-not [string]::IsNullOrWhiteSpace($SnapshotId)) { $invokeParams['SnapshotId'] = $SnapshotId }
        if (@($Include) -notcontains '::tamias-not-specified::') { $invokeParams['Include'] = $Include }
        if ($Exclude) { $invokeParams['Exclude'] = $Exclude }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        Set-TamiasFluentHost -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Restore'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'GfsPrune' -Value {
        # -1 = not given: use WithRetention() (by default 7/4/12/1, the same as the CLI)
        param(
            [int]$KeepDaily = -1,
            [int]$KeepWeekly = -1,
            [int]$KeepMonthly = -1,
            [int]$KeepYearly = -1
        )

        $invokeParams = @{
            Action = 'gfs-prune'
        }
        # With WithJob() and no WithRetention(), values not given come from the job's retention
        $useJobRetention = (-not [string]::IsNullOrWhiteSpace($this.State.JobName)) -and -not $this.State.RetentionSet
        $keepGiven = @{ KeepDaily = $KeepDaily; KeepWeekly = $KeepWeekly; KeepMonthly = $KeepMonthly; KeepYearly = $KeepYearly }
        # For each value: an explicit argument wins; otherwise WithRetention()/the defaults,
        # unless the job's own retention should apply (then the parameter is left out)
        foreach ($keepName in @($keepGiven.Keys)) {
            if ($keepGiven[$keepName] -ge 0) {
                $invokeParams[$keepName] = $keepGiven[$keepName]
            } elseif (-not $useJobRetention) {
                $invokeParams[$keepName] = $this.State.$keepName
            }
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'GfsPrune'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Snapshots' -Value {
        $invokeParams = @{
            Action      = 'snapshots'
            # Listing actions return objects, and an empty repository legitimately returns none,
            # so failure is detected through the error stream rather than Assert-TamiasFluentResult
            ErrorAction = 'Stop'
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        Set-TamiasFluentHost -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        $this.State.LastResult = @(Invoke-Tamias @invokeParams)
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Ls' -Value {
        param(
            # Omitted = 'latest', or with WithJob() the newest snapshot of that job on this computer
            [Parameter(Mandatory = $false)][string]$SnapshotId,
            [Parameter(Mandatory = $false)][string]$Path,
            [Parameter(Mandatory = $false)][bool]$Recurse = $false
        )

        $invokeParams = @{
            Action      = 'ls'
            ErrorAction = 'Stop'
        }
        if (-not [string]::IsNullOrWhiteSpace($SnapshotId)) { $invokeParams['SnapshotId'] = $SnapshotId }
        if ($Path) { $invokeParams['Path'] = $Path }
        if ($Recurse) { $invokeParams['Recurse'] = $true }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        Set-TamiasFluentHost -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        $this.State.LastResult = @(Invoke-Tamias @invokeParams)
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'TestRestore' -Value {
        param(
            [Parameter(Mandatory = $false)][int]$SampleSize = 5,
            # Omitted = 'latest', or with WithJob() the newest snapshot of that job on this computer
            [Parameter(Mandatory = $false)][string]$SnapshotId
        )

        $invokeParams = @{
            Action     = 'restore-test'
            SampleSize = $SampleSize
        }
        if (-not [string]::IsNullOrWhiteSpace($SnapshotId)) { $invokeParams['SnapshotId'] = $SnapshotId }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        Set-TamiasFluentHost -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        # A failed test is also reported through the error stream; the assert stops the chain
        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction SilentlyContinue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'TestRestore'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Keys' -Value {
        # Like Snapshots(): objects, failure through the error stream
        $invokeParams = @{
            Action      = 'key-list'
            ErrorAction = 'Stop'
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        $this.State.LastResult = @(Invoke-Tamias @invokeParams)
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'AddKey' -Value {
        param(
            # Omitted = prompted for twice
            [Parameter(Mandatory = $false)][System.Security.SecureString]$NewPassword,
            [Parameter(Mandatory = $false)][string]$Label
        )

        $invokeParams = @{
            Action = 'key-add'
        }
        if ($null -ne $NewPassword) { $invokeParams['NewPassword'] = $NewPassword }
        if (-not [string]::IsNullOrWhiteSpace($Label)) { $invokeParams['KeyLabel'] = $Label }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'AddKey'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'RemoveKey' -Value {
        param([Parameter(Mandatory = $true)][string]$KeyId)

        $invokeParams = @{
            Action = 'key-remove'
            KeyId  = $KeyId
        }
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        Set-TamiasFluentTarget -State $this.State -Parameters $invokeParams
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'RemoveKey'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Schedule' -Value {
        param(
            [Parameter(Mandatory = $true)][string[]]$Source,
            [Parameter(Mandatory = $true)][datetime]$At,
            [Parameter(Mandatory = $false)][string]$JobName = 'Backup',
            [Parameter(Mandatory = $false)][System.DayOfWeek[]]$DaysOfWeek,
            [Parameter(Mandatory = $false)][string[]]$Exclude,
            [Parameter(Mandatory = $false)][bool]$PruneAfterBackup = $false
        )

        $invokeParams = @{
            Action      = 'schedule'
            Repository  = $this.State.Repository
            Source      = $Source
            At          = $At
            JobName     = $JobName
            KeepDaily   = $this.State.KeepDaily
            KeepWeekly  = $this.State.KeepWeekly
            KeepMonthly = $this.State.KeepMonthly
            KeepYearly  = $this.State.KeepYearly
        }
        if ($DaysOfWeek) { $invokeParams['DaysOfWeek'] = $DaysOfWeek }
        if ($Exclude) { $invokeParams['Exclude'] = $Exclude }
        if ($PruneAfterBackup) { $invokeParams['PruneAfterBackup'] = $true }
        # Forwarded on purpose: Invoke-Tamias refuses -Password for a schedule with an explanation
        if ($null -ne $this.State.Password) { $invokeParams['Password'] = $this.State.Password }
        if (-not [string]::IsNullOrWhiteSpace($this.State.PasswordFile)) { $invokeParams['PasswordFile'] = $this.State.PasswordFile }
        if ($this.State.TimeoutSeconds -gt 0) { $invokeParams['TimeoutSeconds'] = $this.State.TimeoutSeconds }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Schedule'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Unschedule' -Value {
        param([Parameter(Mandatory = $false)][string]$JobName = 'Backup')

        $invokeParams = @{
            Action  = 'unschedule'
            JobName = $JobName
        }
        if ($this.State.Force) { $invokeParams['Force'] = $true }

        $this.State.LastResult = Invoke-Tamias @invokeParams -ErrorAction Continue
        Assert-TamiasFluentResult -Result $this.State.LastResult -Operation 'Unschedule'
        return $this
    }

    $client | Add-Member -MemberType ScriptMethod -Name 'Schedules' -Value {
        # Like Snapshots(): objects, and none is a valid answer
        $this.State.LastResult = @(Invoke-Tamias -Action 'schedules' -ErrorAction Stop)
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

    # Invoke-Tamias answers in three shapes: a restic result (ExitCode), a restore test (Passed)
    # and a credential check (Valid). Nothing at all means a declined confirmation or -WhatIf.
    if ($null -eq $Result) {
        throw "[Tamias] $Operation() was cancelled or produced no result; the remaining chained operations were not run."
    }

    # An incomplete backup (snapshot saved, some files unreadable) was already reported as a
    # warning and the snapshot exists, so the chain may go on (e.g. to GfsPrune)
    $incomplete = $Result.PSObject.Properties['Incomplete'] -and $Result.Incomplete
    if ($Result.PSObject.Properties['ExitCode'] -and $Result.ExitCode -ne 0 -and -not $incomplete) {
        $detail = if ($Result.StdErr) { " restic reported: $($Result.StdErr.Trim())" } else { '' }
        throw "[Tamias] $Operation() failed with exit code $($Result.ExitCode); the remaining chained operations were not run.$detail"
    }

    if ($Result.PSObject.Properties['Passed'] -and -not $Result.Passed) {
        throw "[Tamias] $Operation() failed: $(@($Result.Failures) -join '; ')."
    }

    if ($Result.PSObject.Properties['Valid'] -and -not $Result.Valid) {
        throw "[Tamias] $Operation() found an invalid credential file '$($Result.Path)': $($Result.Error)"
    }
}

<#
    .SYNOPSIS
    Points a fluent step's Invoke-Tamias parameters at a scheduled job or at a repository.

    .DESCRIPTION
    With WithJob(), only -JobName is passed: Invoke-Tamias refuses -Repository and
    -PasswordFile next to it. Otherwise the repository and the credential file are passed.

    .PARAMETER State
    The fluent client's State.

    .PARAMETER Parameters
    The step's Invoke-Tamias parameters, changed in place.
#>
function Set-TamiasFluentTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$State,

        [Parameter(Mandatory = $true)]
        [hashtable]$Parameters
    )

    if (-not [string]::IsNullOrWhiteSpace($State.JobName)) {
        $Parameters['JobName'] = $State.JobName
        return
    }
    $Parameters['Repository'] = $State.Repository
    if (-not [string]::IsNullOrWhiteSpace($State.PasswordFile)) {
        $Parameters['PasswordFile'] = $State.PasswordFile
    }
}

<#
    .SYNOPSIS
    Adds -Hostname to a fluent step's Invoke-Tamias parameters when FromHost() was called.

    .PARAMETER State
    The fluent client's State.

    .PARAMETER Parameters
    The step's Invoke-Tamias parameters, changed in place.
#>
function Set-TamiasFluentHost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$State,

        [Parameter(Mandatory = $true)]
        [hashtable]$Parameters
    )

    if (-not [string]::IsNullOrWhiteSpace($State.Hostname)) {
        $Parameters['Hostname'] = $State.Hostname
    }
}
