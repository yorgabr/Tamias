<#
    .SYNOPSIS
    Returns the current Semantic Version of Tamias directly from the module manifest.

    .DESCRIPTION
    Reads ModuleVersion from Tamias.psd1 via Import-PowerShellDataFile so the manifest
    remains the single source of truth for versioning.

    .OUTPUTS
    [System.String] Current Semantic Version (e.g. '2.1.0').
#>
function Get-TamiasVersion {
    [CmdletBinding()]
    param()

    # $PSScriptRoot is this file's folder (Public\); the manifest sits one level up
    $moduleRoot = Split-Path -Parent $PSScriptRoot
    $manifestPath = Join-Path -Path $moduleRoot -ChildPath 'Tamias.psd1'
    $manifestData = Import-PowerShellDataFile -Path $manifestPath
    return [string]$manifestData.ModuleVersion
}

<#
    .SYNOPSIS
    Main CLI entrypoint for Tamias backup orchestration engine and DPAPI credential management.

    .DESCRIPTION
    One command, also available as 'tamias', for everything Tamias does. -Action picks the
    operation:

      Credentials   cred-save, cred-test, cred-rotate, cred-remove
                    Store the repository password encrypted with Windows DPAPI (readable
                    only by you, on this computer), check it, change it, delete it.
      Keys          key-list, key-add, key-remove
                    Manage the repository's passwords themselves: restic accepts several,
                    so a second "recovery" password, kept away from this computer, can
                    open the repository if this computer and its credential file are lost.
      Repository    init, backup, verify, restore, gfs-prune, snapshots, ls, restore-test
                    Run restic on a repository: create it, back up, check its integrity,
                    restore, apply the retention policy, list snapshots and their files, and
                    prove that a snapshot really restores.
      Scheduling    schedule, unschedule, schedules
                    Register unattended backups with Windows Task Scheduler for the current
                    user, without administrator rights.

    The password never appears on a command line: restic receives it through its process
    environment only. Destructive actions (restore, gfs-prune, cred-rotate, key-remove,
    overwriting or removing a credential, replacing or removing a job) ask for confirmation
    unless -Force is given, and all of them support -WhatIf.

    .PARAMETER Action
    The operational command: init, backup, verify, restore, gfs-prune, snapshots, ls,
    cred-save, cred-test, cred-rotate, cred-remove, key-list, key-add, key-remove, schedule,
    unschedule, schedules, restore-test. 'restore-test' restores a random sample of a
    snapshot's files to a scratch folder, verifies them and deletes them again, returning a
    Tamias.RestoreTest object. 'snapshots' returns Tamias.Snapshot objects, 'ls' returns
    Tamias.SnapshotEntry objects, 'key-list' and 'key-add' return Tamias.RepositoryKey objects
    and 'schedules' returns Tamias.ScheduledJob objects; the other repository actions return
    the restic result (ExitCode, StdOut, StdErr).

    .PARAMETER Repository
    Target directory path or remote URL for the Restic repository. Required for all repository
    operations and cred-rotate.

    .PARAMETER Password
    Encryption secret for unlocking the repository or saving a DPAPI credential file, as a SecureString.

    .PARAMETER NewPassword
    New encryption secret as a SecureString: the new password for cred-rotate, or the password
    of the additional key for key-add. When omitted, cred-rotate prompts once and key-add
    prompts twice (a recovery password is usually written down, so a typo must be caught now).

    .PARAMETER PasswordFile
    Path to a DPAPI-encrypted credential file (.cred.xml). Defaults to
    %LOCALAPPDATA%\Tamias\repo.cred.xml when omitted: for cred-* actions always, and for
    repository operations whenever -Password is not given and that file exists. Mutually
    exclusive with -Password during repository operations.

    .PARAMETER Source
    Path(s) to include in backup operation.

    .PARAMETER Target
    Destination path for restore operations.

    .PARAMETER Exclude
    Paths or patterns to leave out (backup and restore), matched case-insensitively like
    Windows paths. For backup, use normal Windows paths (e.g. 'C:\Data\cache', '*.tmp'). For
    restore, Windows paths are converted to restic's snapshot form ('/C/Data/cache')
    automatically.

    .PARAMETER Path
    Folder to list with 'ls' (default: the whole snapshot), as a Windows path such as
    'C:\Users\Public' - converted to restic's snapshot form automatically.

    .PARAMETER Recurse
    With 'ls' and -Path, also list everything below that folder (without -Path, restic
    already lists the whole snapshot recursively).

    .PARAMETER Include
    Paths or patterns to restore instead of the whole snapshot (restore only), matched
    case-insensitively. Windows paths such as 'C:\Users\Public\report.docx' are converted to
    restic's snapshot form automatically.

    .PARAMETER SnapshotId
    Target snapshot identifier for restore routines (defaults to 'latest').

    .PARAMETER Hostname
    Work with the snapshots of one computer (snapshots, ls, restore, restore-test): snapshots
    lists only that computer's snapshots, and ls, restore and restore-test use the newest
    snapshot taken there instead of restic's 'latest' of the whole repository. Meant for
    restoring on another computer, where -JobName is not available. Not combined with
    -SnapshotId or -JobName, which already pick the snapshot.

    .PARAMETER KeyId
    The key to remove with key-remove: its Id from key-list (at least 4 characters of it).

    .PARAMETER KeyLabel
    A user name recorded in the new key by key-add (e.g. 'recovery'), so key-list shows which
    key is which. Letters, digits, '.', '_', '@' and '-'. By default restic records the
    current Windows user name.

    .PARAMETER KeepDaily
    Number of daily snapshots to retain in GFS cycle. GFS ("grandfather-father-son") keeps the
    newest snapshot of each of the last N days, weeks, months and years, so recent history is
    fine-grained while old history stays available at a coarser grain.

    .PARAMETER KeepWeekly
    Number of weekly snapshots to retain in GFS cycle.

    .PARAMETER KeepMonthly
    Number of monthly snapshots to retain in GFS cycle.

    .PARAMETER KeepYearly
    Number of yearly snapshots to retain in GFS cycle.

    .PARAMETER JobName
    Name of a scheduled backup job; defaults to 'Backup' for schedule and unschedule. Letters,
    digits, '_', '-' and inner spaces. The Task Scheduler task is called 'Tamias - <JobName>'.
    With backup, verify, restore, snapshots, ls, gfs-prune, restore-test and the key-* actions
    it reads the repository and credential file from that job (so -Repository and
    -PasswordFile are refused), and:
    backup uses the job's sources, excludes and timeout unless given; gfs-prune uses the job's
    retention unless given; snapshots lists only the job's snapshots taken on this computer;
    restore and ls without -SnapshotId use the newest of those, not restic's 'latest' of the
    whole repository.

    .PARAMETER At
    Time of day the scheduled backup runs (schedule only), e.g. '21:00'.

    .PARAMETER DaysOfWeek
    Run the scheduled backup weekly on these days (schedule only), e.g. 'Monday','Thursday';
    when omitted, it runs daily.

    .PARAMETER SampleSize
    How many random files restore-test restores and verifies (default 5, files up to 64 MiB).

    .PARAMETER RestoreTest
    Make the scheduled job also run restore-test (default sample) after each backup that saved
    a snapshot, before any prune (schedule only). A failed test fails the run.

    .PARAMETER PruneAfterBackup
    Make the scheduled job also run gfs-prune, with the -Keep* values given to schedule, after
    each successful backup (schedule only).

    .PARAMETER Version
    Displays current Semantic Version of Tamias.

    .PARAMETER Help
    Displays cmdlet detailed documentation.

    .PARAMETER Force
    Bypasses confirmation prompts and allows overwriting existing DPAPI credential files.

    .PARAMETER TimeoutSeconds
    Maximum time in seconds a single restic run may take before it is terminated. 0 (the
    default) means no limit, since an initial backup or a large prune can legitimately take
    hours; set it for unattended jobs that must not run past a maintenance window.

    .EXAMPLE
    tamias restore -Repository "D:\BackupRepo" -Target "C:\Restored" -Include "C:\Users\Public\Documents\report.docx"

    .EXAMPLE
    tamias cred-save -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml"

    .EXAMPLE
    tamias cred-test -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml"

    .EXAMPLE
    tamias cred-rotate -Repository "D:\BackupRepo" -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" -Force

    .EXAMPLE
    tamias backup -Repository "D:\BackupRepo" -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" -Source "C:\Users\Public\Documents"

    .EXAMPLE
    tamias schedule -Repository "D:\BackupRepo" -Source "$env:USERPROFILE\Documents" -At '21:00' -PruneAfterBackup

    .EXAMPLE
    tamias schedules

    .EXAMPLE
    tamias restore -JobName Nightly -Target "D:\Restored" -Include "C:\Users\Public\Documents\report.docx"

    .EXAMPLE
    tamias restore -Repository "\\nas\backup\repo" -Hostname OLD-PC -Target "D:\Restored"

    .EXAMPLE
    tamias key-add -Repository "D:\BackupRepo" -KeyLabel recovery
#>
function Invoke-Tamias {
    # SupportsShouldProcess adds -WhatIf and -Confirm. ConfirmImpact 'High' means that, with
    # PowerShell's default $ConfirmPreference, every $PSCmdlet.ShouldProcess() call below asks
    # the user before going on - which is why only destructive operations call it.
    # Parameter sets: -Version and -Help stand alone; everything else needs -Action.
    [CmdletBinding(DefaultParameterSetName = 'ActionSet', SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    [Alias('tamias')]
    param(
        [Parameter(Position = 0, Mandatory = $true, ParameterSetName = 'ActionSet')]
        [ValidateSet('init', 'backup', 'verify', 'restore', 'gfs-prune', 'snapshots', 'ls', 'cred-save', 'cred-test', 'cred-rotate', 'cred-remove', 'key-list', 'key-add', 'key-remove', 'schedule', 'unschedule', 'schedules', 'restore-test')]
        [string]$Action,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$Repository,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [System.Security.SecureString]$Password,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [System.Security.SecureString]$NewPassword,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$PasswordFile,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string[]]$Source,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string[]]$Exclude,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string[]]$Include,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$Path,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [switch]$Recurse,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$Target,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$SnapshotId = 'latest',

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [ValidateNotNullOrEmpty()]
        [string]$Hostname,

        # Hex only: a key id is a SHA-256 in hex, and 4 characters is the shortest prefix
        # restic itself accepts
        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [ValidatePattern('^[0-9A-Fa-f]{4,64}$')]
        [string]$KeyId,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [ValidatePattern('^[A-Za-z0-9._@-]{1,64}$')]
        [string]$KeyLabel,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [int]$KeepDaily = 7,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [int]$KeepWeekly = 4,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [int]$KeepMonthly = 12,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [int]$KeepYearly = 1,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [switch]$Force,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [ValidateRange(0, 2147483647)]
        [int]$TimeoutSeconds = 0,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [ValidatePattern('^[A-Za-z0-9_-]([A-Za-z0-9 _-]*[A-Za-z0-9_-])?$')]
        [string]$JobName = 'Backup',

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [datetime]$At,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [System.DayOfWeek[]]$DaysOfWeek,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [switch]$PruneAfterBackup,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [switch]$RestoreTest,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [ValidateRange(1, 1000)]
        [int]$SampleSize = 5,

        # ValidatePattern on -JobName above: see Register-TamiasScheduledJob for why job names
        # are restricted
        [Parameter(Mandatory = $true, ParameterSetName = 'VersionSet')]
        [switch]$Version,

        # Alias 'h': PowerShell accepts any unique prefix of a parameter name, and '-h' stopped
        # being unique when -Hostname arrived. An exact alias wins over prefix matching, so
        # 'tamias -h' keeps meaning -Help.
        [Parameter(Mandatory = $true, ParameterSetName = 'HelpSet')]
        [Alias('h')]
        [switch]$Help
    )

    if ($PSCmdlet.ParameterSetName -eq 'VersionSet') {
        return Get-TamiasVersion
    }

    if ($PSCmdlet.ParameterSetName -eq 'HelpSet') {
        Get-Help -Name 'Invoke-Tamias' -Detailed
        return
    }

    # Filters only exist for these restic commands; failing loudly beats silently ignoring them
    # (restic's backup has no include filter at all)
    if ($Include -and $Action -ne 'restore') {
        throw "Parameter -Include is only supported for the restore action (got '$Action')."
    }
    if ($Exclude -and $Action -notin @('backup', 'restore', 'schedule')) {
        throw "Parameter -Exclude is only supported for the backup, restore and schedule actions (got '$Action')."
    }
    # $PSBoundParameters holds only what the caller actually passed, so a parameter with a
    # default value (like -JobName 'Backup') counts only when it was given explicitly
    $jobNameActions = @('schedule', 'unschedule', 'backup', 'verify', 'restore', 'snapshots', 'ls', 'gfs-prune', 'restore-test', 'key-list', 'key-add', 'key-remove')
    if ($PSBoundParameters.ContainsKey('JobName') -and $Action -notin $jobNameActions) {
        throw "Parameter -JobName is only supported for the $($jobNameActions -join ', ') actions (got '$Action')."
    }
    if ($PSBoundParameters.ContainsKey('SampleSize') -and $Action -ne 'restore-test') {
        throw "Parameter -SampleSize is only supported for the restore-test action (got '$Action')."
    }
    foreach ($scheduleParameter in @('At', 'DaysOfWeek', 'PruneAfterBackup', 'RestoreTest')) {
        if ($PSBoundParameters.ContainsKey($scheduleParameter) -and $Action -ne 'schedule') {
            throw "Parameter -$scheduleParameter is only supported for the schedule action (got '$Action')."
        }
    }
    if (($Path -or $Recurse) -and $Action -ne 'ls') {
        throw "Parameters -Path and -Recurse are only supported for the ls action (got '$Action')."
    }
    if ($PSBoundParameters.ContainsKey('Hostname')) {
        if ($Action -notin @('snapshots', 'ls', 'restore', 'restore-test')) {
            throw "Parameter -Hostname is only supported for the snapshots, ls, restore and restore-test actions (got '$Action')."
        }
        # Each of these already decides which snapshot is meant; two answers to one question
        # would leave the user guessing which one won
        if ($PSBoundParameters.ContainsKey('SnapshotId')) {
            throw '-Hostname picks the newest snapshot of that computer; do not combine it with -SnapshotId, which already names one snapshot.'
        }
        if ($PSBoundParameters.ContainsKey('JobName')) {
            throw '-Hostname and -JobName both choose whose snapshots to use; give only one (-JobName means this computer).'
        }
    }
    if ($PSBoundParameters.ContainsKey('KeyId') -and $Action -ne 'key-remove') {
        throw "Parameter -KeyId is only supported for the key-remove action (got '$Action')."
    }
    if ($PSBoundParameters.ContainsKey('KeyLabel') -and $Action -ne 'key-add') {
        throw "Parameter -KeyLabel is only supported for the key-add action (got '$Action')."
    }
    if ($PSBoundParameters.ContainsKey('NewPassword') -and $Action -notin @('cred-rotate', 'key-add')) {
        throw "Parameter -NewPassword is only supported for the cred-rotate and key-add actions (got '$Action')."
    }
    # An explicitly passed but empty -Include (e.g. a pipeline filter that matched nothing) would
    # otherwise fall through to "no filter" and restore the WHOLE snapshot
    if ($PSBoundParameters.ContainsKey('Include') -and -not @($Include | Where-Object { $_ }).Count) {
        throw 'Parameter -Include was given but is empty; refusing to restore the whole snapshot. Omit -Include to restore everything.'
    }

    # Handle standalone DPAPI credential lifecycle actions that do not require a Restic repository
    if ($Action -in @('cred-save', 'cred-test', 'cred-remove')) {
        $effectiveCredPath = if ([string]::IsNullOrWhiteSpace($PasswordFile)) {
            Get-DefaultTamiasCredentialPath
        } else {
            $PasswordFile
        }

        switch ($Action) {
            'cred-save' {
                $secretToSave = if ($Password) {
                    $Password
                } else {
                    Read-Host -AsSecureString -Prompt 'Enter repository password to encrypt with Windows DPAPI'
                }

                $credFileExists = Test-Path -Path $effectiveCredPath
                if ($credFileExists -and -not ($Force -or $PSCmdlet.ShouldProcess($effectiveCredPath, 'Overwrite existing DPAPI credential file'))) {
                    Write-Host '[Tamias] Credential save cancelled.' -ForegroundColor Yellow
                    return
                }

                # Reaching this point with an existing file means overwriting was already approved
                # (-Force or a confirmed prompt), so the save itself must be allowed to overwrite;
                # passing -Force:$Force made a confirmed "Yes" fail with "already exists"
                $savedFile = Save-TamiasCredentialFile -Path $effectiveCredPath -SecurePassword $secretToSave -Force:$credFileExists
                Write-Host "[Tamias] DPAPI credential file saved to '$($savedFile.FullName)'." -ForegroundColor Green
                return [PSCustomObject]@{
                    Path          = $savedFile.FullName
                    Saved         = $true
                    LastWriteTime = $savedFile.LastWriteTime
                }
            }
            'cred-test' {
                return (Test-TamiasCredentialFile -Path $effectiveCredPath)
            }
            'cred-remove' {
                if (-not (Test-Path -Path $effectiveCredPath -PathType Leaf)) {
                    throw "PasswordFile '$effectiveCredPath' was not found."
                }

                if (-not ($Force -or $PSCmdlet.ShouldProcess($effectiveCredPath, 'Delete DPAPI credential file'))) {
                    Write-Host '[Tamias] Credential removal cancelled.' -ForegroundColor Yellow
                    return
                }

                Remove-TamiasCredentialFile -Path $effectiveCredPath
                Write-Host "[Tamias] DPAPI credential file '$effectiveCredPath' removed." -ForegroundColor Yellow
                return [PSCustomObject]@{
                    Path    = $effectiveCredPath
                    Removed = $true
                }
            }
        }
    }

    # Scheduled jobs: registered with Task Scheduler for the current user, no admin rights needed
    if ($Action -eq 'schedules') {
        return (Get-TamiasScheduledJob)
    }

    if ($Action -eq 'unschedule') {
        $taskName = Get-TamiasScheduledTaskName -JobName $JobName
        if (-not ($Force -or $PSCmdlet.ShouldProcess($taskName, 'Remove scheduled task and its job script'))) {
            Write-Host '[Tamias] Unschedule cancelled.' -ForegroundColor Yellow
            return
        }
        $removed = Unregister-TamiasScheduledJob -JobName $JobName
        Write-Host "[Tamias] Scheduled job '$JobName' removed (its logs are kept)." -ForegroundColor Yellow
        return $removed
    }

    # schedule checks everything that would make the job fail later, when nobody is watching,
    # and refuses now with a clear message instead
    if ($Action -eq 'schedule') {
        if (-not $Repository) { throw 'Parameter -Repository is required for the schedule action.' }
        if (-not $Source) { throw 'Parameter -Source is required for the schedule action.' }
        if (-not $PSBoundParameters.ContainsKey('At')) { throw "Parameter -At is required for the schedule action (e.g. -At '21:00')." }
        if ($Password) {
            throw "A scheduled job cannot use -Password: nobody is there to type it. Save it once with 'tamias cred-save', then schedule with -PasswordFile (or the default credential file)."
        }

        # The task starts in another working directory: every local path must be absolute
        $jobCredPath = if ([string]::IsNullOrWhiteSpace($PasswordFile)) {
            Get-DefaultTamiasCredentialPath
        } else {
            Resolve-TamiasAbsolutePath -Path $PasswordFile
        }
        if (-not (Test-Path -LiteralPath $jobCredPath -PathType Leaf)) {
            throw "Credential file '$jobCredPath' was not found. Run 'tamias cred-save' first (as the same Windows user the job will run as)."
        }
        # The job runs as this same user, so if this session can decrypt the file, the job can
        $credCheck = Test-TamiasCredentialFile -Path $jobCredPath
        if (-not $credCheck.Valid) {
            throw "Credential file '$jobCredPath' cannot be decrypted by this user on this machine ($($credCheck.Error)). Save it again with 'tamias cred-save'."
        }

        # The job imports Tamias by name, so it must be installed, not just imported from source
        if (-not (Get-Module -ListAvailable -Name 'Tamias')) {
            throw "Tamias is not installed in a module folder, so a scheduled job could not import it. Install it first (from the repository: 'Invoke-Build Install')."
        }
        # The job is a local script: Restricted blocks it and AllSigned requires signing it
        $effectivePolicy = [string](Get-ExecutionPolicy)
        if ($effectivePolicy -in @('Restricted', 'AllSigned')) {
            throw "The effective execution policy is '$effectivePolicy', which would block the generated job script. Allow local scripts for your account, e.g. 'Set-ExecutionPolicy -Scope CurrentUser RemoteSigned' (no admin needed, unless a Group Policy enforces it)."
        }

        # Local repositories (relative paths) become absolute; drive paths, UNC paths and
        # backend URLs ('sftp:', 's3:', 'rest:http://...') are kept as given
        $jobRepository = $Repository
        # The regex matches anything that starts with 'letters:' - a drive ('D:') as well as a
        # backend scheme ('sftp:') - neither of which may be resolved against the current folder
        if ($Repository -notmatch '^[A-Za-z][A-Za-z0-9+.-]*:' -and -not $Repository.StartsWith('\\')) {
            $jobRepository = Resolve-TamiasAbsolutePath -Path $Repository
        }
        $jobSources = @($Source | ForEach-Object { Resolve-TamiasAbsolutePath -Path $_ })

        $taskName = Get-TamiasScheduledTaskName -JobName $JobName
        $existingTask = Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue
        # Only replacing a job asks for confirmation (like cred-save), but -WhatIf must still
        # stop a brand-new registration
        $scheduleOperation = if ($existingTask) { 'Replace existing scheduled job' } else { 'Register scheduled job' }
        # ($WhatIfPreference is $true inside this function when the caller passed -WhatIf)
        if (($existingTask -or $WhatIfPreference) -and -not ($Force -or $PSCmdlet.ShouldProcess($taskName, $scheduleOperation))) {
            Write-Host '[Tamias] Schedule cancelled.' -ForegroundColor Yellow
            return
        }

        # Keep the previous script so a failed registration leaves the old job exactly as it was
        $jobScriptPath = Join-Path -Path (Get-TamiasJobDirectory) -ChildPath "$JobName.ps1"
        $previousScript = $null
        if (Test-Path -LiteralPath $jobScriptPath -PathType Leaf) {
            $previousScript = [System.IO.File]::ReadAllBytes($jobScriptPath)
        }

        $jobScriptParams = @{
            JobName          = $JobName
            Repository       = $jobRepository
            Source           = $jobSources
            Exclude          = $Exclude
            PasswordFile     = $jobCredPath
            PruneAfterBackup = $PruneAfterBackup
            RestoreTest      = $RestoreTest
            KeepDaily        = $KeepDaily
            KeepWeekly       = $KeepWeekly
            KeepMonthly      = $KeepMonthly
            KeepYearly       = $KeepYearly
            TimeoutSeconds   = $TimeoutSeconds
        }
        $jobScriptPath = New-TamiasJobScript @jobScriptParams

        # The script is written before the task is registered (the task needs its path). If the
        # registration fails, put the old script back - or remove the new one - so the job is
        # left exactly as it was before this call
        try {
            $null = Register-TamiasScheduledJob -JobName $JobName -ScriptPath $jobScriptPath -At $At -DaysOfWeek $DaysOfWeek
        }
        catch {
            if ($null -ne $previousScript) {
                [System.IO.File]::WriteAllBytes($jobScriptPath, $previousScript)
            } else {
                Remove-Item -LiteralPath $jobScriptPath -Force -ErrorAction SilentlyContinue
            }
            throw "Could not register scheduled task '$taskName': $($_.Exception.Message)"
        }

        $scheduleText = if ($DaysOfWeek) {
            'Weekly on {0} at {1:HH:mm}' -f ($DaysOfWeek -join ', '), $At
        } else {
            'Daily at {0:HH:mm}' -f $At
        }
        Write-Host "[Tamias] Scheduled job '$JobName' registered: $scheduleText." -ForegroundColor Green
        Write-Host '[Tamias] It runs only while you are logged on; a missed run starts as soon as possible afterwards.' -ForegroundColor Cyan
        return [PSCustomObject]@{
            Name         = $JobName
            TaskName     = $taskName
            Schedule     = $scheduleText
            Prune        = [bool]$PruneAfterBackup
            ScriptPath   = $jobScriptPath
            LogDirectory = Join-Path -Path (Get-TamiasLogDirectory) -ChildPath $JobName
        }
    }

    # -JobName on a repository action: everything the job knows comes from its job script, so
    # a restore during an incident needs nothing but the job's name
    $jobDefinition = $null
    if ($PSBoundParameters.ContainsKey('JobName') -and $Action -notin @('schedule', 'unschedule')) {
        if ($PSBoundParameters.ContainsKey('Repository') -or $PSBoundParameters.ContainsKey('PasswordFile')) {
            throw '-JobName takes the repository and credential file from the scheduled job; do not combine it with -Repository or -PasswordFile.'
        }
        $jobDefinition = Get-TamiasJobDefinition -JobName $JobName
        $Repository = $jobDefinition.Repository
        if (-not $Password) {
            $PasswordFile = $jobDefinition.PasswordFile
        }
        if (-not $PSBoundParameters.ContainsKey('TimeoutSeconds')) {
            $TimeoutSeconds = $jobDefinition.TimeoutSeconds
        }
        if ($Action -eq 'backup') {
            if (-not $PSBoundParameters.ContainsKey('Source')) { $Source = $jobDefinition.Source }
            if (-not $PSBoundParameters.ContainsKey('Exclude')) { $Exclude = $jobDefinition.Exclude }
        }
        if ($Action -eq 'gfs-prune' -and $jobDefinition.Prune) {
            if (-not $PSBoundParameters.ContainsKey('KeepDaily')) { $KeepDaily = $jobDefinition.KeepDaily }
            if (-not $PSBoundParameters.ContainsKey('KeepWeekly')) { $KeepWeekly = $jobDefinition.KeepWeekly }
            if (-not $PSBoundParameters.ContainsKey('KeepMonthly')) { $KeepMonthly = $jobDefinition.KeepMonthly }
            if (-not $PSBoundParameters.ContainsKey('KeepYearly')) { $KeepYearly = $jobDefinition.KeepYearly }
        }
    }

    if (-not $Repository) {
        throw 'Parameter -Repository is required for all actions.'
    }

    # cred-rotate changes the repository password AND the saved credential. The two must never
    # end up out of step, or the repository could no longer be opened. The order is:
    #   1. stage the new password, DPAPI-encrypted, as '<credential>.pending';
    #   2. let restic switch the repository key ('key passwd');
    #   3. on success, swap '.pending' in over the old credential file;
    #      on failure, delete '.pending' - the old credential is still correct.
    # Whatever is interrupted, one of the two files on disk matches the repository.
    if ($Action -eq 'cred-rotate') {
        if ($Password) {
            throw 'Action cred-rotate operates on a DPAPI credential file; use -PasswordFile and -NewPassword instead of -Password.'
        }

        $effectiveCredPath = if ([string]::IsNullOrWhiteSpace($PasswordFile)) {
            Get-DefaultTamiasCredentialPath
        } else {
            $PasswordFile
        }

        $currentSecure = Read-TamiasCredentialFile -Path $effectiveCredPath
        $nextSecure = if ($NewPassword) {
            $NewPassword
        } else {
            Read-Host -AsSecureString -Prompt 'Enter new repository password to rotate and encrypt with Windows DPAPI'
        }

        # Empty, or with leading/trailing whitespace that restic would trim away: either way
        # the repository key would differ from the saved credential
        Assert-TamiasNewPassword -SecureValue $nextSecure

        if (-not ($Force -or $PSCmdlet.ShouldProcess("$Repository / $effectiveCredPath", 'Rotate Restic repository key and overwrite DPAPI credential file'))) {
            Write-Host '[Tamias] Credential rotation cancelled.' -ForegroundColor Yellow
            return
        }

        $credDirectory = Split-Path -Parent $effectiveCredPath
        if ([string]::IsNullOrWhiteSpace($credDirectory)) {
            $credDirectory = '.'
        }
        $pendingPath = "$effectiveCredPath.pending"

        # A rotation killed outright (no finally block) can leave the new password on disk in
        # plain text; clear abandoned leftovers before creating a new one
        $removedLeftovers = Remove-StaleTamiasSecretTempFile -Directory $credDirectory
        if ($removedLeftovers -gt 0) {
            Write-Warning "[Tamias] Removed $removedLeftovers leftover plain-text password file(s) from an interrupted cred-rotate in '$credDirectory'."
        }

        # Stage the new credential (DPAPI-encrypted) BEFORE touching the repository: if anything
        # fails after restic has switched keys, the new password is still recorded on disk
        $null = Save-TamiasCredentialFile -Path $pendingPath -SecurePassword $nextSecure -Force

        # 'restic key passwd' reads the new password only from a file (--new-password-file);
        # there is no environment variable for it. The file is owner-only and always deleted.
        $newPasswordFile = $null
        $resticInvoked = $false
        try {
            $newPasswordFile = New-TamiasSecretTempFile -SecureValue $nextSecure -Directory $credDirectory
            $rotateEnv = @{
                'RESTIC_REPOSITORY' = $Repository
                'RESTIC_PASSWORD'   = ConvertFrom-SecureStringToPlain -SecureValue $currentSecure
            }

            Write-Host "[Tamias] Rotating repository encryption key at '$Repository'..." -ForegroundColor Cyan
            $resticInvoked = $true
            $rotateResult = Invoke-ResticProcess -Arguments @('key', 'passwd', '--new-password-file', $newPasswordFile) -Environment $rotateEnv -TimeoutSeconds $TimeoutSeconds
        }
        catch {
            if (-not $resticInvoked) {
                # Failed before restic ran: the repository is untouched, so the staged credential is moot
                Remove-Item -LiteralPath $pendingPath -Force -ErrorAction SilentlyContinue
                throw
            }
            # Spawn failure or timeout: restic may or may not have switched keys, so keep both
            # credentials and tell the user exactly where each one is
            throw "Credential rotation did not complete ($($_.Exception.Message)). The repository may hold either key: the current credential is still at '$effectiveCredPath' and the new one is staged at '$pendingPath'."
        }
        finally {
            if ($newPasswordFile -and (Test-Path -LiteralPath $newPasswordFile)) {
                Remove-Item -LiteralPath $newPasswordFile -Force
            }
        }

        if ($rotateResult.ExitCode -ne 0) {
            # restic refused the change, so the repository key is untouched: discard the staged credential
            Remove-Item -LiteralPath $pendingPath -Force -ErrorAction SilentlyContinue
            Write-Error "[Tamias] Action 'cred-rotate' failed with exit code $($rotateResult.ExitCode)."
            return $rotateResult
        }

        # Promote the staged credential atomically over the old one
        try {
            Move-TamiasFileReplacing -Source $pendingPath -Destination $effectiveCredPath
        }
        catch {
            throw "Repository key was rotated, but promoting the new credential failed ($($_.Exception.Message)). The new password is preserved, DPAPI-encrypted, at '$pendingPath': rename it to '$effectiveCredPath' to finish the rotation."
        }

        $savedRotated = Get-Item -LiteralPath $effectiveCredPath
        Write-Host "[Tamias] Repository key rotated and DPAPI credential file updated at '$($savedRotated.FullName)'." -ForegroundColor Green
        return $rotateResult
    }

    if ($Password -and $PasswordFile) {
        throw 'Parameters -Password and -PasswordFile are mutually exclusive; provide only one.'
    }

    $envMap = @{}
    $envMap['RESTIC_REPOSITORY'] = $Repository

    $resolvedSecurePassword = $null
    if ($Password) {
        $resolvedSecurePassword = $Password
    } elseif ($PasswordFile) {
        $resolvedSecurePassword = Read-TamiasCredentialFile -Path $PasswordFile
    } else {
        # Same default the cred-* actions use: a credential saved with plain 'tamias cred-save'
        # must also unlock plain 'tamias backup', instead of leaving restic to prompt or fail
        $defaultCredPath = Get-DefaultTamiasCredentialPath
        if (Test-Path -Path $defaultCredPath -PathType Leaf) {
            Write-Verbose "[Tamias] No -Password/-PasswordFile given; using default credential file '$defaultCredPath'."
            $resolvedSecurePassword = Read-TamiasCredentialFile -Path $defaultCredPath
        }
    }

    if ($resolvedSecurePassword) {
        $envMap['RESTIC_PASSWORD'] = ConvertFrom-SecureStringToPlain -SecureValue $resolvedSecurePassword
    }

    # With --json, restic emits status lines at up to 60 per second by default; two per second
    # is plenty for a progress bar and keeps Windows PowerShell 5.1 responsive. An explicit
    # RESTIC_PROGRESS_FPS in the caller's environment always wins.
    if (-not $env:RESTIC_PROGRESS_FPS) {
        $envMap['RESTIC_PROGRESS_FPS'] = '2'
    }

    # With -JobName, a restore or ls without -SnapshotId uses the newest snapshot of THAT job on
    # THIS computer: restic's own 'latest' may belong to another job or computer sharing the
    # repository. An explicit -SnapshotId (even 'latest') is used as given.
    if ($jobDefinition -and $Action -in @('restore', 'ls', 'restore-test') -and -not $PSBoundParameters.ContainsKey('SnapshotId')) {
        if ($Action -eq 'restore' -and -not $Target) { throw 'Parameter -Target is required for restore operations.' }
        $SnapshotId = Resolve-TamiasJobSnapshotId -Definition $jobDefinition -Environment $envMap -TimeoutSeconds $TimeoutSeconds
    }

    # The same idea for another computer's backups (validated above: no -SnapshotId, no -JobName)
    if ($PSBoundParameters.ContainsKey('Hostname') -and $Action -in @('restore', 'ls', 'restore-test')) {
        if ($Action -eq 'restore' -and -not $Target) { throw 'Parameter -Target is required for restore operations.' }
        $SnapshotId = Resolve-TamiasHostSnapshotId -Hostname $Hostname -Environment $envMap -TimeoutSeconds $TimeoutSeconds
    }

    $result = $null

    switch ($Action) {
        'init' {
            Write-Host "[Tamias] Initializing repository at '$Repository'..." -ForegroundColor Cyan
            $result = Invoke-ResticProcess -Arguments @('init') -Environment $envMap -TimeoutSeconds $TimeoutSeconds
        }
        'backup' {
            if (-not $Source) { throw 'Parameter -Source is required for backup operations.' }
            # Backup excludes match the native Windows path, so they are passed through unchanged
            # (unlike restore filters, which use the snapshot form); --iexclude because Windows
            # paths are case-insensitive. --json makes restic report progress as JSON lines,
            # which Write-TamiasResticJsonLine turns into a progress bar while the backup runs.
            $filterArgs = @()
            foreach ($pattern in $Exclude) {
                $filterArgs += @('--iexclude', $pattern)
            }
            $cliArgs = @('backup') + $Source + $filterArgs + @('--json')
            Write-Host "[Tamias] Executing deduplicated incremental backup for: $($Source -join ', ')..." -ForegroundColor Cyan
            $progressHandler = { param($line) Write-TamiasResticJsonLine -Line $line -Activity 'Tamias backup' }
            try {
                $result = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap -TimeoutSeconds $TimeoutSeconds -OutputLineHandler $progressHandler
            } finally {
                # Remove the progress bar even when the backup fails or is interrupted
                Write-Progress -Id 1 -Activity 'Tamias backup' -Completed
            }
        }
        'verify' {
            Write-Host '[Tamias] Verifying repository structural and data integrity...' -ForegroundColor Cyan
            # 'restic check' verifies the repository's structure; --read-data-subset=1/10 also
            # reads and verifies part 1 of the stored data split into 10 parts - a middle ground
            # between structure-only and reading everything. Note that 'n/t' always selects the
            # SAME part; restic picks a random subset only for the 'x%' or size forms.
            $result = Invoke-ResticProcess -Arguments @('check', '--read-data-subset=1/10') -Environment $envMap -TimeoutSeconds $TimeoutSeconds
        }
        'restore' {
            if (-not $Target) { throw 'Parameter -Target is required for restore operations.' }

            if (-not ($Force -or $PSCmdlet.ShouldProcess("$Target (snapshot '$SnapshotId')", 'Restore (may overwrite existing files)'))) {
                Write-Host '[Tamias] Restore cancelled.' -ForegroundColor Yellow
                return
            }

            Write-Host "[Tamias] Restoring snapshot '$SnapshotId' to target location '$Target'..." -ForegroundColor Cyan
            # Restore filters match restic's snapshot paths ('/C/Users/...'), not Windows paths
            $filterArgs = @()
            foreach ($pattern in $Include) {
                $filterArgs += @('--iinclude', (ConvertTo-ResticSnapshotPattern -Pattern $pattern))
            }
            foreach ($pattern in $Exclude) {
                $filterArgs += @('--iexclude', (ConvertTo-ResticSnapshotPattern -Pattern $pattern))
            }
            $cliArgs = @('restore', $SnapshotId, '--target', $Target) + $filterArgs + @('--json')
            # Called for every line restic prints, while it prints it (see Invoke-ResticProcessOnce)
            $progressHandler = { param($line) Write-TamiasResticJsonLine -Line $line -Activity 'Tamias restore' }
            try {
                $result = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap -TimeoutSeconds $TimeoutSeconds -OutputLineHandler $progressHandler
            } finally {
                Write-Progress -Id 1 -Activity 'Tamias restore' -Completed
            }
        }
        'gfs-prune' {
            if (-not ($Force -or $PSCmdlet.ShouldProcess($Repository, "Prune snapshots outside retention window (keep-daily=$KeepDaily, keep-weekly=$KeepWeekly, keep-monthly=$KeepMonthly, keep-yearly=$KeepYearly)"))) {
                Write-Host '[Tamias] Prune cancelled.' -ForegroundColor Yellow
                return
            }

            Write-Host '[Tamias] Executing Grandfather-Father-Son (GFS) retention prune cycle...' -ForegroundColor Cyan
            # 'forget' decides which snapshots fall outside the policy and drops them from the
            # list; '--prune' then actually deletes the data no remaining snapshot needs. Without
            # --prune, forgotten snapshots would still take up space.
            $cliArgs = @(
                'forget',
                '--keep-daily', $KeepDaily.ToString(),
                '--keep-weekly', $KeepWeekly.ToString(),
                '--keep-monthly', $KeepMonthly.ToString(),
                '--keep-yearly', $KeepYearly.ToString(),
                '--prune'
            )
            $result = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap -TimeoutSeconds $TimeoutSeconds
        }
        'snapshots' {
            $result = Invoke-ResticProcess -Arguments @('snapshots', '--json') -Environment $envMap -TimeoutSeconds $TimeoutSeconds -CaptureOnly
        }
        'ls' {
            # restic only accepts absolute snapshot-form folders here ('/C/Users/...')
            $cliArgs = @('ls', $SnapshotId)
            if ($Path) {
                $cliArgs += ConvertTo-ResticSnapshotPattern -Pattern $Path
            }
            $cliArgs += '--json'
            if ($Recurse) {
                $cliArgs += '--recursive'
            }
            $result = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap -TimeoutSeconds $TimeoutSeconds -CaptureOnly
        }
        'key-list' {
            $result = Invoke-ResticProcess -Arguments @('key', 'list', '--json') -Environment $envMap -TimeoutSeconds $TimeoutSeconds -CaptureOnly
        }
        'key-add' {
            # Adding a key destroys nothing, so - like a new schedule - it asks only under -WhatIf;
            # checked first so that -WhatIf does not ask for a password it will not use
            if ($WhatIfPreference -and -not $PSCmdlet.ShouldProcess($Repository, 'Add a repository key (an additional password)')) {
                return
            }

            $newSecure = if ($NewPassword) {
                $NewPassword
            } else {
                Read-TamiasNewPassword -Prompt 'Enter the password for the new repository key' -Twice
            }
            Assert-TamiasNewPassword -SecureValue $newSecure
            # restic would accept it, but a second key with the same password protects against
            # nothing: losing one means losing both
            if ($resolvedSecurePassword -and (Test-TamiasSecureStringEqual -First $newSecure -Second $resolvedSecurePassword)) {
                throw "The new key's password is the same as the current one; an additional key is only useful with a different password."
            }

            # Listing first also proves the current password opens the repository, before any
            # plain-text file is written. The new key is then the one not in this list.
            $keysBefore = @(Get-TamiasRepositoryKey -Environment $envMap -TimeoutSeconds $TimeoutSeconds)

            # Like cred-rotate: restic takes the new password only from a file, created
            # owner-only in the user's private Tamias folder and always deleted afterwards
            $secretDirectory = Split-Path -Parent (Get-DefaultTamiasCredentialPath)
            $removedLeftovers = Remove-StaleTamiasSecretTempFile -Directory $secretDirectory
            if ($removedLeftovers -gt 0) {
                Write-Warning "[Tamias] Removed $removedLeftovers leftover plain-text password file(s) from an interrupted run in '$secretDirectory'."
            }
            $newPasswordFile = $null
            try {
                $newPasswordFile = New-TamiasSecretTempFile -SecureValue $newSecure -Directory $secretDirectory
                $cliArgs = @('key', 'add', '--new-password-file', $newPasswordFile)
                if ($KeyLabel) {
                    $cliArgs += @('--user', $KeyLabel)
                }
                Write-Host "[Tamias] Adding a repository key at '$Repository'..." -ForegroundColor Cyan
                $result = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap -TimeoutSeconds $TimeoutSeconds
            }
            finally {
                if ($newPasswordFile -and (Test-Path -LiteralPath $newPasswordFile)) {
                    Remove-Item -LiteralPath $newPasswordFile -Force
                }
            }

            if ($result.ExitCode -eq 0) {
                $beforeIds = @($keysBefore | ForEach-Object { $_.FullId })
                $newKey = $null
                try {
                    $newKey = @(Get-TamiasRepositoryKey -Environment $envMap -TimeoutSeconds $TimeoutSeconds) |
                        Where-Object { $beforeIds -notcontains $_.FullId } | Select-Object -First 1
                }
                catch {
                    # The key WAS added; only the follow-up listing failed
                    Write-Warning "[Tamias] The key was added, but listing the keys afterwards failed: $($_.Exception.Message)"
                }
                Write-Host '[Tamias] Repository key added. Keep its password away from this computer (a password manager, or paper in a safe place): it is what opens the repository if this computer is lost.' -ForegroundColor Green
                if ($newKey) {
                    return $newKey
                }
            }
        }
        'key-remove' {
            if (-not $KeyId) { throw "Parameter -KeyId is required for key-remove (the Id shown by 'tamias key-list')." }

            # Checked here rather than left to restic, for clear messages - and so that a prefix
            # can never silently match a different key than the one the user looked at
            $keys = @(Get-TamiasRepositoryKey -Environment $envMap -TimeoutSeconds $TimeoutSeconds)
            $keyMatches = @($keys | Where-Object { $_.FullId.StartsWith($KeyId, [System.StringComparison]::OrdinalIgnoreCase) })
            if ($keyMatches.Count -eq 0) {
                throw "Repository '$Repository' has no key '$KeyId'. Its keys: $(@($keys | ForEach-Object { $_.Id }) -join ', ')."
            }
            if ($keyMatches.Count -gt 1) {
                throw "Key id '$KeyId' matches $($keyMatches.Count) keys ($(@($keyMatches | ForEach-Object { $_.FullId }) -join ', ')); give more characters."
            }
            $keyToRemove = $keyMatches[0]
            # restic refuses this too, but the reason deserves a sentence: it is the key the
            # password of THIS run opened
            if ($keyToRemove.Current) {
                throw "Key $($keyToRemove.Id) is the one the password in use opens, so it cannot be removed with that password. To remove it, run key-remove with another key's password (-Password)."
            }

            $keyDescription = "key $($keyToRemove.Id) ($($keyToRemove.UserName)@$($keyToRemove.HostName), created $($keyToRemove.Created))"
            if (-not ($Force -or $PSCmdlet.ShouldProcess("$Repository, $keyDescription", 'Remove repository key (its password will no longer open the repository)'))) {
                Write-Host '[Tamias] Key removal cancelled.' -ForegroundColor Yellow
                return
            }

            Write-Host "[Tamias] Removing $keyDescription..." -ForegroundColor Cyan
            $result = Invoke-ResticProcess -Arguments @('key', 'remove', $keyToRemove.FullId) -Environment $envMap -TimeoutSeconds $TimeoutSeconds
        }
        'restore-test' {
            Write-Host "[Tamias] Test-restoring $SampleSize random file(s) of snapshot '$SnapshotId'..." -ForegroundColor Cyan
            $testResult = Invoke-TamiasRestoreTest -SnapshotId $SnapshotId -Environment $envMap -TimeoutSeconds $TimeoutSeconds -SampleSize $SampleSize
            if ($testResult.Passed) {
                Write-Host ("[Tamias] Restore test passed: {0} file(s), {1}, from snapshot {2}; {3} also matched their unchanged source." -f `
                        $testResult.FilesTested, (Format-TamiasByteSize -Bytes ([double]$testResult.BytesTested)), $testResult.SnapshotId, $testResult.ComparedWithSource) -ForegroundColor Green
            } else {
                Write-Error "[Tamias] Restore test of snapshot $($testResult.SnapshotId) failed: $($testResult.Failures -join '; ')."
            }
            # Not a restic result: skip the ExitCode handling below
            return $testResult
        }
        default {
            throw "[Tamias] Action '$Action' is recognized but has no implementation."
        }
    }

    if ($null -eq $result) {
        return
    }

    # restic exit code 3: the snapshot WAS saved, but some files (or, from restic 0.19 on, some
    # source paths) could not be read. That is a warning, not a failure: the result keeps
    # ExitCode 3 and gains Incomplete = $true and the SnapshotId
    if ($Action -eq 'backup' -and $result.ExitCode -eq 3) {
        $backupSummary = Get-ResticBackupSummary -StdOut $result.StdOut
        if ($backupSummary) {
            $snapshotId = [string]$backupSummary.snapshot_id
            $result | Add-Member -NotePropertyName 'Incomplete' -NotePropertyValue $true -Force
            $result | Add-Member -NotePropertyName 'SnapshotId' -NotePropertyValue $snapshotId -Force
            Write-Warning "[Tamias] Snapshot $($snapshotId.Substring(0, [Math]::Min(8, $snapshotId.Length))) was saved, but restic could not read everything (see the warnings above), so it is incomplete."
            return $result
        }
    }

    # Write-Error, not throw: the failure is reported through the error stream (so -ErrorAction
    # and try/catch work as usual) while the caller still receives the result, with restic's
    # stderr, to inspect
    if ($result.ExitCode -ne 0) {
        Write-Error "[Tamias] Action '$Action' failed with exit code $($result.ExitCode)."
        if ($Action -in @('snapshots', 'ls', 'key-list')) {
            # These actions return objects; a raw result on failure would mix types in the pipeline
            return
        }
        return $result
    }

    # Listing actions return objects, ready for Where-Object/Sort-Object and for feeding a
    # Tamias.SnapshotEntry's Path straight into 'restore -Include'
    switch ($Action) {
        'snapshots' {
            $snapshotObjects = @(ConvertFrom-ResticSnapshotsJson -Json $result.StdOut)
            if ($jobDefinition) {
                return (Select-TamiasJobSnapshot -Snapshot $snapshotObjects -Definition $jobDefinition)
            }
            if ($PSBoundParameters.ContainsKey('Hostname')) {
                $hostSnapshots = @(Select-TamiasHostSnapshot -Snapshot $snapshotObjects -Hostname $Hostname)
                # An empty answer is valid, but usually means a misspelled host name: say which exist
                if (-not $hostSnapshots.Count) {
                    Write-Warning "[Tamias] No snapshot was taken on computer '$Hostname'. $(Get-TamiasHostHint -Snapshot $snapshotObjects)"
                }
                return $hostSnapshots
            }
            return $snapshotObjects
        }
        'ls' { return (ConvertFrom-ResticLsJson -Text $result.StdOut) }
        'key-list' { return (ConvertFrom-ResticKeyListJson -Json $result.StdOut) }
    }

    return $result
}