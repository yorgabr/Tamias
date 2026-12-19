<#
    .SYNOPSIS
    Returns tab-completion results for -JobName: the names of the current user's Tamias
    scheduled jobs.

    .DESCRIPTION
    Everything else about Invoke-Tamias completes natively from its own metadata, with nothing
    to keep in sync by hand: action names from the -Action ValidateSet (also positionally, as in
    'tamias sch<Tab>'), parameter names, and -DaysOfWeek values from the DayOfWeek enum. Job
    names are the one value PowerShell cannot know, so they are read from Task Scheduler.

    .PARAMETER WordToComplete
    What has been typed so far, possibly with an opening quote.

    .OUTPUTS
    [System.Management.Automation.CompletionResult] One per matching job, quoted when the name
    contains spaces.
#>
function Get-TamiasJobNameCompletion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$WordToComplete = ''
    )

    # Task Scheduler cmdlets exist on Windows 8 / Server 2012 and later only
    if (-not (Get-Command -Name 'Get-ScheduledTask' -ErrorAction SilentlyContinue)) {
        return
    }

    # Task names are 'Tamias - <job>'; the prefix is stripped to offer just the job names
    $prefix = Get-TamiasScheduledTaskName -JobName ''
    # The user may already have typed an opening quote ('My J<Tab>)
    $typed = $WordToComplete.Trim("'", '"')

    $names = @(Get-ScheduledTask -TaskPath '\' -ErrorAction SilentlyContinue |
            Where-Object { $_ -and $_.TaskName -and $_.TaskName.StartsWith($prefix) } |
            ForEach-Object { $_.TaskName.Substring($prefix.Length) } |
            Where-Object { $_ -like "$typed*" } |
            Sort-Object)

    foreach ($name in $names) {
        # A name with a space must be inserted quoted, or it would become two arguments
        $completionText = if ($name -match '\s') { "'" + $name.Replace("'", "''") + "'" } else { $name }
        [System.Management.Automation.CompletionResult]::new($completionText, $name, 'ParameterValue', "Scheduled job '$name'")
    }
}

<#
    .SYNOPSIS
    Registers the -JobName tab completer for Invoke-Tamias and its tamias alias.

    .DESCRIPTION
    A completer must be registered per parameter (-ParameterName): one registered without it is
    only consulted for native executables, never for a PowerShell function.
#>
function Register-TamiasArgumentCompleter {
    [CmdletBinding()]
    param()

    if (-not (Get-Command -Name 'Register-ArgumentCompleter' -ErrorAction SilentlyContinue)) {
        return
    }

    # Defined inside the module, so it can call the module's private functions when it runs
    $jobNameCompleter = {
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        Get-TamiasJobNameCompletion -WordToComplete $wordToComplete
    }

    foreach ($command in @('Invoke-Tamias', 'tamias')) {
        Register-ArgumentCompleter -CommandName $command -ParameterName 'JobName' -ScriptBlock $jobNameCompleter
    }
}
