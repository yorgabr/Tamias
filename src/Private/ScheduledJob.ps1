<#
    .SYNOPSIS
    Quotes a value as a PowerShell single-quoted string literal.

    .DESCRIPTION
    Inside single quotes nothing is expanded; the only special character is the single quote
    itself, which is doubled. The result can be embedded in generated code without any risk of
    injection, whatever the value contains ($, backticks, quotes, semicolons).

    .PARAMETER Value
    The text to quote.

    .OUTPUTS
    [System.String] e.g. 'D:\Backups\O''Brien' for D:\Backups\O'Brien.
#>
function ConvertTo-PowerShellLiteral {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Value
    )

    return "'" + $Value.Replace("'", "''") + "'"
}

<#
    .SYNOPSIS
    Returns the Task Scheduler name used for a Tamias job.

    .PARAMETER JobName
    The job name given to 'tamias schedule' (letters, digits, '_', '-' and inner spaces).
#>
function Get-TamiasScheduledTaskName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$JobName
    )

    return "Tamias - $JobName"
}

<#
    .SYNOPSIS
    Returns the per-user folder holding generated job scripts (%LOCALAPPDATA%\Tamias\jobs).
#>
function Get-TamiasJobDirectory {
    [CmdletBinding()]
    param()

    return (Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\jobs')
}

<#
    .SYNOPSIS
    Returns the per-user folder holding scheduled job logs (%LOCALAPPDATA%\Tamias\logs).
#>
function Get-TamiasLogDirectory {
    [CmdletBinding()]
    param()

    return (Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\logs')
}

<#
    .SYNOPSIS
    Writes the PowerShell script a scheduled task runs for a Tamias backup job.

    .DESCRIPTION
    Why a script file: Task Scheduler starts one program with one argument string. Putting the
    whole job on that command line would mean another layer of quoting, a length limit and
    settings nobody can read. A small generated script is easy to inspect, runs the same way
    every time, and doubles as the job's definition (Get-TamiasJobDefinition reads it back).

    The script imports Tamias by name (so module upgrades apply automatically), runs the backup,
    optionally a restore test and a GFS prune, records everything in a per-run transcript, keeps the 30 most
    recent logs, and exits with 1 on any failure - or 2 when the snapshot was saved but is
    incomplete - so Task Scheduler's "Last Run Result" shows it. Both also show a Windows
    notification that opens the run's log when clicked. An incomplete backup still runs the
    prune.

    Every value is embedded as a single-quoted literal (ConvertTo-PowerShellLiteral), and the
    file is written as UTF-8 WITH a BOM: Windows PowerShell 5.1 reads BOM-less scripts as ANSI,
    which would corrupt non-ASCII paths such as 'C:\Users\Joao\Documentos\Area de Trabalho'
    with accents.

    .PARAMETER JobName
    Job name; also the script and log file name prefix.

    .PARAMETER Repository
    Restic repository path or URL.

    .PARAMETER Source
    Paths to back up.

    .PARAMETER Exclude
    Optional backup exclusions.

    .PARAMETER PasswordFile
    DPAPI credential file the job unlocks the repository with.

    .PARAMETER PruneAfterBackup
    Also run gfs-prune (with -Force) after a successful backup.

    .PARAMETER RestoreTest
    Run restore-test on the new snapshot after each backup that saved one, before the prune;
    a failed test fails the run.

    .PARAMETER KeepDaily
    GFS daily retention used with -PruneAfterBackup.

    .PARAMETER KeepWeekly
    GFS weekly retention used with -PruneAfterBackup.

    .PARAMETER KeepMonthly
    GFS monthly retention used with -PruneAfterBackup.

    .PARAMETER KeepYearly
    GFS yearly retention used with -PruneAfterBackup.

    .PARAMETER TimeoutSeconds
    Per-run restic time limit passed to each Invoke-Tamias call (0 = no limit).

    .PARAMETER JobDirectory
    Folder for the script; defaults to Get-TamiasJobDirectory.

    .PARAMETER LogDirectory
    Parent log folder (defaults to Get-TamiasLogDirectory); each job logs to its own
    '<LogDirectory>\<JobName>' subfolder, so log rotation never touches another job's logs.

    .OUTPUTS
    [System.String] Full path of the written script.
#>
function New-TamiasJobScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z0-9_-]([A-Za-z0-9 _-]*[A-Za-z0-9_-])?$')]
        [string]$JobName,

        [Parameter(Mandatory = $true)]
        [string]$Repository,

        [Parameter(Mandatory = $true)]
        [string[]]$Source,

        [Parameter(Mandatory = $false)]
        [string[]]$Exclude,

        [Parameter(Mandatory = $true)]
        [string]$PasswordFile,

        [Parameter(Mandatory = $false)]
        [switch]$PruneAfterBackup,

        [Parameter(Mandatory = $false)]
        [switch]$RestoreTest,

        [Parameter(Mandatory = $false)]
        [int]$KeepDaily = 7,

        [Parameter(Mandatory = $false)]
        [int]$KeepWeekly = 4,

        [Parameter(Mandatory = $false)]
        [int]$KeepMonthly = 12,

        [Parameter(Mandatory = $false)]
        [int]$KeepYearly = 1,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 2147483647)]
        [int]$TimeoutSeconds = 0,

        [Parameter(Mandatory = $false)]
        [string]$JobDirectory = (Get-TamiasJobDirectory),

        [Parameter(Mandatory = $false)]
        [string]$LogDirectory = (Get-TamiasLogDirectory)
    )

    # Integers need no quoting; 0 (no limit) is simply left out
    $timeoutArgument = ''
    if ($TimeoutSeconds -gt 0) {
        $timeoutArgument = " -TimeoutSeconds $TimeoutSeconds"
    }

    $repositoryLiteral = ConvertTo-PowerShellLiteral -Value $Repository
    $passwordFileLiteral = ConvertTo-PowerShellLiteral -Value $PasswordFile
    $sourceLiteral = '@(' + (($Source | ForEach-Object { ConvertTo-PowerShellLiteral -Value $_ }) -join ', ') + ')'

    $excludeArgument = ''
    if ($Exclude) {
        $excludeArgument = ' -Exclude @(' + (($Exclude | ForEach-Object { ConvertTo-PowerShellLiteral -Value $_ }) -join ', ') + ')'
    }

    # Before the prune: prove the new snapshot restores before older ones are deleted. With
    # -JobName, restore-test picks this job's newest snapshot: the one just saved.
    #
    # These blocks are double-quoted here-strings (@" ... "@), so $JobName and the other values
    # are filled in NOW, while `$failed (with a backtick) stays a literal '$failed' that the
    # generated script will evaluate when it runs.
    $restoreTestBlock = ''
    if ($RestoreTest) {
        $restoreTestBlock = @"

    if (-not `$failed) {
        `$restoreTest = Invoke-Tamias -Action restore-test -JobName '$JobName'
        if (`$null -eq `$restoreTest -or -not `$restoreTest.Passed) {
            `$failed = `$true
        }
    }
"@
    }

    $pruneBlock = ''
    if ($PruneAfterBackup) {
        # Unattended runs cannot answer the prune confirmation, hence -Force
        $pruneBlock = @"

    if (-not `$failed) {
        `$prune = Invoke-Tamias -Action gfs-prune -Repository $repositoryLiteral -PasswordFile $passwordFileLiteral -KeepDaily $KeepDaily -KeepWeekly $KeepWeekly -KeepMonthly $KeepMonthly -KeepYearly $KeepYearly$timeoutArgument -Force
        if (`$null -eq `$prune -or `$prune.ExitCode -ne 0) {
            `$failed = `$true
        }
    }
"@
    }

    # Single-quoted template: nothing in it is expanded here; placeholders are replaced below
    # with literals that were already escaped
    $template = @'
# Generated by Tamias on __GENERATED__ for scheduled job '__JOBNAME__'.
# Recreate it with 'tamias schedule'; manual edits are overwritten.
$ProgressPreference = 'SilentlyContinue'
$logDirectory = __LOGDIRECTORY__
$null = New-Item -Path $logDirectory -ItemType Directory -Force
$logFile = Join-Path -Path $logDirectory -ChildPath ('{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))
$null = Start-Transcript -Path $logFile
$failed = $false
$incomplete = $false
try {
    Import-Module -Name Tamias -ErrorAction Stop

    $backup = Invoke-Tamias -Action backup -Repository __REPOSITORY__ -Source __SOURCE____EXCLUDE__ -PasswordFile __PASSWORDFILE____TIMEOUT__
    if ($null -eq $backup -or ($backup.ExitCode -ne 0 -and -not $backup.Incomplete)) {
        $failed = $true
    } elseif ($backup.Incomplete) {
        $incomplete = $true
    }
__RESTORETEST____PRUNE__
}
catch {
    $failed = $true
    Write-Error -ErrorRecord $_ -ErrorAction Continue
}
finally {
    $null = Stop-Transcript
}

# Keep the 30 most recent logs of this job (the folder holds this job's logs only)
Get-ChildItem -LiteralPath $logDirectory -Filter '*.log' |
    Sort-Object -Property LastWriteTime -Descending |
    Select-Object -Skip 30 |
    Remove-Item -Force -ErrorAction SilentlyContinue

# Tell the user right away instead of waiting for them to check 'tamias schedules'. Runs after
# Stop-Transcript, so the log the toast opens is complete. Needs the module loaded, so a run
# that could not even import Tamias is visible only through its exit code.
if ($failed -or $incomplete) {
    $tamiasModule = Get-Module -Name Tamias
    if ($tamiasModule) {
        $kind = if ($failed) { 'Failed' } else { 'Incomplete' }
        $null = & $tamiasModule { param($Kind, $JobName, $LogFile) Show-TamiasJobNotification -Kind $Kind -JobName $JobName -LogFile $LogFile } $kind '__JOBNAME__' $logFile
    }
}

# The exit code becomes the task's "Last Run Result" in Task Scheduler:
# 1 = failed, 2 = snapshot saved but incomplete (some files could not be read)
if ($failed) {
    exit 1
}
if ($incomplete) {
    exit 2
}
exit 0
'@

    # One pass over the template: a value that happens to contain a placeholder name (say a
    # repository path with '__PRUNE__' in it) is inserted verbatim and never expanded again
    $placeholders = @{
        'GENERATED'    = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        'JOBNAME'      = $JobName
        'LOGDIRECTORY' = (ConvertTo-PowerShellLiteral -Value (Join-Path -Path $LogDirectory -ChildPath $JobName))
        'REPOSITORY'   = $repositoryLiteral
        'SOURCE'       = $sourceLiteral
        'EXCLUDE'      = $excludeArgument
        'PASSWORDFILE' = $passwordFileLiteral
        'TIMEOUT'      = $timeoutArgument
        'RESTORETEST'  = $restoreTestBlock
        'PRUNE'        = $pruneBlock
    }
    # [regex]::Replace calls the script block once per match (PowerShell converts it to a .NET
    # MatchEvaluator) and inserts what it returns
    $content = [regex]::Replace($template, '__([A-Z]+)__', {
            param($match)
            $key = $match.Groups[1].Value
            if (-not $placeholders.ContainsKey($key)) {
                throw "Job script template has an unknown placeholder '__$($key)__'."
            }
            return [string]$placeholders[$key]
        })

    $fullDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($JobDirectory)
    if (-not (Test-Path -Path $fullDirectory)) {
        $null = New-Item -Path $fullDirectory -ItemType Directory -Force
    }
    $scriptPath = Join-Path -Path $fullDirectory -ChildPath "$JobName.ps1"

    # CRLF line endings and UTF-8 WITH a BOM: Windows PowerShell 5.1 reads a script without a
    # BOM in the legacy ANSI code page, which would corrupt any accented path in it
    $content = ($content -replace '\r?\n', "`r`n")
    [System.IO.File]::WriteAllText($scriptPath, $content, (New-Object System.Text.UTF8Encoding($true)))
    return $scriptPath
}

<#
    .SYNOPSIS
    Converts a path to an absolute one, resolved against the current PowerShell location.

    .DESCRIPTION
    A scheduled task starts in a different working directory, so every path baked into a job
    must be absolute. Paths that already are ('C:\...', '\\server\share') are returned as
    given, so a drive that is absent right now (a USB disk) does not fail the scheduling.
    Anything else goes through the provider (not .NET), so '.\data' means the current
    PowerShell location, not the process working directory.
#>
function Resolve-TamiasAbsolutePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ($Path -match '^[A-Za-z]:\\' -or $Path.StartsWith('\\')) {
        return $Path
    }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

<#
    .SYNOPSIS
    Registers (or replaces) the Task Scheduler task that runs a Tamias job script.

    .DESCRIPTION
    The task runs as the CURRENT user with the Interactive logon type and Limited run level,
    which a standard user can register without administrator rights or a stored password.
    Interactive is deliberate: Password and S4U tasks need the "Log on as a batch job" right
    (Administrators and Backup Operators only, by default), and an S4U task cannot use the
    user's DPAPI keys, so it could not decrypt the credential file anyway. The trade-off is
    that the task only runs while the user is logged on; StartWhenAvailable makes a missed run
    start as soon as possible afterwards.

    The task lives in the root Task Scheduler folder: creating a subfolder may need
    administrator rights on locked-down machines.

    .PARAMETER JobName
    Job name; the task is called 'Tamias - <JobName>'.

    .PARAMETER ScriptPath
    Full path of the job script (from New-TamiasJobScript).

    .PARAMETER At
    Time of day to run (the date part is ignored by Task Scheduler for recurring triggers).

    .PARAMETER DaysOfWeek
    Run weekly on these days; when omitted, the task runs daily.

    .OUTPUTS
    The registered CimInstance (MSFT_ScheduledTask).
#>
function Register-TamiasScheduledJob {
    [CmdletBinding()]
    param(
        # Letters, digits, '_' and '-', with spaces allowed only inside the name: a job name
        # becomes a file name and a task name, and Windows silently drops trailing spaces from
        # file names, which would make the two disagree
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z0-9_-]([A-Za-z0-9 _-]*[A-Za-z0-9_-])?$')]
        [string]$JobName,

        [Parameter(Mandatory = $true)]
        [string]$ScriptPath,

        [Parameter(Mandatory = $true)]
        [datetime]$At,

        [Parameter(Mandatory = $false)]
        [System.DayOfWeek[]]$DaysOfWeek
    )

    $taskName = Get-TamiasScheduledTaskName -JobName $JobName

    # Always the Windows PowerShell 5.1 host by full path; never whatever 'powershell' resolves to
    $powershellExe = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # -NoProfile: the user's profile must not change how a backup behaves; -NonInteractive:
    # nothing may wait for input nobody will type; no -ExecutionPolicy override, so the job
    # respects the policy (schedule checks it beforehand)
    $actionArguments = '-NoProfile -NonInteractive -WindowStyle Hidden -File "{0}"' -f $ScriptPath
    $action = New-ScheduledTaskAction -Execute $powershellExe -Argument $actionArguments

    if ($DaysOfWeek) {
        $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $DaysOfWeek -At $At
    } else {
        $trigger = New-ScheduledTaskTrigger -Daily -At $At
    }

    # Run as the current user ('DOMAIN\user'), without elevation, only while they are logged on
    $userId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited

    # No execution time limit (a first backup can take many hours), catch up on missed runs,
    # keep laptops backing up on battery, and never start a second copy over a running one
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

    $description = "Tamias scheduled backup '$JobName'. Script: $ScriptPath"
    return (Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $description -Force -ErrorAction Stop)
}

<#
    .SYNOPSIS
    Removes a Tamias scheduled task and its generated job script.

    .PARAMETER JobName
    Job name given to 'tamias schedule'.

    .PARAMETER JobDirectory
    Folder holding job scripts; defaults to Get-TamiasJobDirectory.

    .OUTPUTS
    [PSCustomObject] Name, TaskName, ScriptPath, Removed. Logs are kept on purpose.
#>
function Unregister-TamiasScheduledJob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z0-9_-]([A-Za-z0-9 _-]*[A-Za-z0-9_-])?$')]
        [string]$JobName,

        [Parameter(Mandatory = $false)]
        [string]$JobDirectory = (Get-TamiasJobDirectory)
    )

    $taskName = Get-TamiasScheduledTaskName -JobName $JobName
    $existing = Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue
    if (-not $existing) {
        throw "Scheduled job '$JobName' (task '$taskName') was not found."
    }

    # -Confirm:$false: the caller (Invoke-Tamias) has already asked through ShouldProcess
    Unregister-ScheduledTask -TaskPath '\' -TaskName $taskName -Confirm:$false -ErrorAction Stop

    $scriptPath = Join-Path -Path $JobDirectory -ChildPath "$JobName.ps1"
    if (Test-Path -LiteralPath $scriptPath -PathType Leaf) {
        Remove-Item -LiteralPath $scriptPath -Force
    }

    return [PSCustomObject]@{
        Name       = $JobName
        TaskName   = $taskName
        ScriptPath = $scriptPath
        Removed    = $true
    }
}

<#
    .SYNOPSIS
    Lists the Tamias scheduled tasks of the current user with their run status.

    .OUTPUTS
    Tamias.ScheduledJob objects: Name, State, NextRunTime, LastRunTime, LastTaskResult,
    TaskName, ScriptPath, LogDirectory. LastTaskResult 0 means success, 1 failure, 2 a saved
    but incomplete snapshot; 267011 (0x41303) means the task has not run yet.
#>
function Get-TamiasScheduledJob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$JobDirectory = (Get-TamiasJobDirectory),

        [Parameter(Mandatory = $false)]
        [string]$LogDirectory = (Get-TamiasLogDirectory)
    )

    $prefix = Get-TamiasScheduledTaskName -JobName ''
    # No match is not an error here: it just means nothing is scheduled yet
    $tasks = @(Get-ScheduledTask -TaskPath '\' -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.TaskName -and $_.TaskName.StartsWith($prefix) })

    foreach ($task in $tasks) {
        $name = $task.TaskName.Substring($prefix.Length)
        $info = Get-ScheduledTaskInfo -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction SilentlyContinue

        $job = [PSCustomObject]@{
            PSTypeName     = 'Tamias.ScheduledJob'
            Name           = $name
            State          = [string]$task.State
            NextRunTime    = if ($info) { $info.NextRunTime } else { $null }
            LastRunTime    = if ($info) { $info.LastRunTime } else { $null }
            LastTaskResult = if ($info) { $info.LastTaskResult } else { $null }
            TaskName       = $task.TaskName
            ScriptPath     = Join-Path -Path $JobDirectory -ChildPath "$name.ps1"
            LogDirectory   = Join-Path -Path $LogDirectory -ChildPath $name
        }
        Set-TamiasDefaultDisplay -InputObject $job -PropertyName @('Name', 'State', 'NextRunTime', 'LastRunTime', 'LastTaskResult')
        $job
    }
}

<#
    .SYNOPSIS
    Reads the settings of a scheduled job back from its generated job script.

    .DESCRIPTION
    The job script is the single source of truth: there is no second copy of the settings to
    drift from what the task actually runs. The script is parsed, never executed, and only
    literal values are accepted (the generator writes nothing else), so even an edited script
    cannot make this function run code.

    .PARAMETER JobName
    Job name given to 'tamias schedule'.

    .PARAMETER JobDirectory
    Folder holding job scripts; defaults to Get-TamiasJobDirectory.

    .OUTPUTS
    Tamias.JobDefinition: Name, Repository, PasswordFile, Source, Exclude, TimeoutSeconds,
    Prune, RestoreTest, KeepDaily, KeepWeekly, KeepMonthly, KeepYearly, ScriptPath.
#>
function Get-TamiasJobDefinition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z0-9_-]([A-Za-z0-9 _-]*[A-Za-z0-9_-])?$')]
        [string]$JobName,

        [Parameter(Mandatory = $false)]
        [string]$JobDirectory = (Get-TamiasJobDirectory)
    )

    $scriptPath = Join-Path -Path $JobDirectory -ChildPath "$JobName.ps1"
    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        throw "Scheduled job '$JobName' was not found (no '$scriptPath'). 'tamias schedules' lists the jobs."
    }

    $tokens = $null
    $parseErrors = $null
    # PowerShell's own parser turns the file into a syntax tree (AST) without running anything;
    # [ref] lets it hand back the tokens and any syntax errors through those two variables
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors) {
        throw "Job script '$scriptPath' cannot be parsed ($($parseErrors[0].Message)). Recreate the job with 'tamias schedule'."
    }

    # Named arguments of every Invoke-Tamias call, keyed by action, e.g.
    #   $calls['backup'] = @{ Action = 'backup'; Repository = 'D:\Repo'; Source = @('C:\Data'); ... }
    $calls = @{}
    $commands = $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-Tamias'
        }, $true)
    foreach ($command in $commands) {
        $arguments = @{}
        # CommandElements is the command split into pieces: [0] the name, then '-Name' parameter
        # pieces each followed by their value - or by another parameter, for a switch like -Force
        $elements = @($command.CommandElements)
        for ($i = 1; $i -lt $elements.Count; $i++) {
            $element = $elements[$i]
            if ($element -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                continue
            }
            $next = if ($i + 1 -lt $elements.Count) { $elements[$i + 1] } else { $null }
            if ($null -eq $next -or $next -is [System.Management.Automation.Language.CommandParameterAst]) {
                $arguments[$element.ParameterName] = $true
                continue
            }
            try {
                # SafeGetValue accepts constants and arrays of constants only: never runs code
                $arguments[$element.ParameterName] = $next.SafeGetValue()
            } catch {
                throw "Job script '$scriptPath' has a non-literal value for -$($element.ParameterName). Recreate the job with 'tamias schedule'."
            }
            # The value was consumed together with its parameter
            $i++
        }
        if ($arguments.ContainsKey('Action')) {
            $calls[[string]$arguments['Action']] = $arguments
        }
    }

    $backup = $calls['backup']
    if (-not $backup -or -not $backup['Repository'] -or -not $backup['Source'] -or -not $backup['PasswordFile']) {
        throw "Job script '$scriptPath' does not contain a Tamias backup call. Recreate the job with 'tamias schedule'."
    }
    $prune = $calls['gfs-prune']

    return [PSCustomObject]@{
        PSTypeName     = 'Tamias.JobDefinition'
        Name           = $JobName
        Repository     = [string]$backup['Repository']
        PasswordFile   = [string]$backup['PasswordFile']
        Source         = [string[]]@($backup['Source'])
        Exclude        = [string[]]@($backup['Exclude'] | Where-Object { $_ })
        TimeoutSeconds = if ($backup['TimeoutSeconds']) { [int]$backup['TimeoutSeconds'] } else { 0 }
        Prune          = [bool]$prune
        RestoreTest    = [bool]$calls['restore-test']
        KeepDaily      = if ($prune) { [int]$prune['KeepDaily'] } else { $null }
        KeepWeekly     = if ($prune) { [int]$prune['KeepWeekly'] } else { $null }
        KeepMonthly    = if ($prune) { [int]$prune['KeepMonthly'] } else { $null }
        KeepYearly     = if ($prune) { [int]$prune['KeepYearly'] } else { $null }
        ScriptPath     = $scriptPath
    }
}

<#
    .SYNOPSIS
    Keeps only the snapshots a scheduled job made: same source paths, taken on this computer.

    .DESCRIPTION
    A repository may hold snapshots of several jobs and computers, so restic's own 'latest'
    can be someone else's snapshot. Paths are compared as a set, case-insensitively and without
    trailing backslashes; the host name is compared with both the DNS host name (what restic
    records) and %COMPUTERNAME% (its NetBIOS form). Output is newest first.

    .PARAMETER Snapshot
    Tamias.Snapshot objects (from ConvertFrom-ResticSnapshotsJson).

    .PARAMETER Definition
    A Tamias.JobDefinition (from Get-TamiasJobDefinition).
#>
function Select-TamiasJobSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [psobject[]]$Snapshot,

        [Parameter(Mandatory = $true)]
        [psobject]$Definition
    )

    # Turns a list of paths into one comparable key: Windows form, no trailing '\', upper case,
    # sorted and de-duplicated, e.g. @('c:\data\', 'C:\Projects') -> 'C:\DATA|C:\PROJECTS'
    $normalize = {
        param([string[]]$Paths)
        (@($Paths | ForEach-Object {
                    $windowsPath = ConvertFrom-ResticSnapshotPath -Path $_
                    $windowsPath.TrimEnd('\').ToUpperInvariant()
                }) | Sort-Object -Unique) -join '|'
    }

    $jobPaths = & $normalize $Definition.Source
    $hostNames = @([System.Net.Dns]::GetHostName(), $env:COMPUTERNAME) | Where-Object { $_ }

    @($Snapshot | Where-Object {
            $_ -and ($hostNames -contains $_.Hostname) -and ((& $normalize $_.Paths) -eq $jobPaths)
        }) | Sort-Object -Property Time -Descending
}

<#
    .SYNOPSIS
    Returns the full id of the newest snapshot a scheduled job made on this computer.

    .PARAMETER Definition
    A Tamias.JobDefinition (from Get-TamiasJobDefinition).

    .PARAMETER Environment
    restic environment (RESTIC_REPOSITORY, RESTIC_PASSWORD) for the job's repository.

    .PARAMETER TimeoutSeconds
    Time limit for the 'restic snapshots' run; 0 = no limit.
#>
function Resolve-TamiasJobSnapshotId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$Definition,

        [Parameter(Mandatory = $true)]
        [hashtable]$Environment,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 2147483647)]
        [int]$TimeoutSeconds = 0
    )

    $listing = Invoke-ResticProcess -Arguments @('snapshots', '--json') -Environment $Environment -TimeoutSeconds $TimeoutSeconds -CaptureOnly
    if ($listing.ExitCode -ne 0) {
        throw "Could not list the snapshots of job '$($Definition.Name)' (restic exit code $($listing.ExitCode))."
    }

    $latest = Select-TamiasJobSnapshot -Snapshot @(ConvertFrom-ResticSnapshotsJson -Json $listing.StdOut) -Definition $Definition |
        Select-Object -First 1
    if (-not $latest) {
        throw "Repository '$($Definition.Repository)' has no snapshot of job '$($Definition.Name)' ($($Definition.Source -join ', ')) taken on this computer. List them with 'tamias snapshots -Repository ...' and pass -SnapshotId."
    }
    Write-Verbose "[Tamias] Latest snapshot of job '$($Definition.Name)': $($latest.Id) ($($latest.Time))."
    return $latest.FullId
}
