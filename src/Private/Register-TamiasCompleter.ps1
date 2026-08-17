<#
    .SYNOPSIS
    Registers dynamic tab-completion for the tamias command and its alias.
#>
function Register-TamiasArgumentCompleter {
    [CmdletBinding()]
    param()

    $scriptBlock = {
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)

        $subCommands = @('init', 'backup', 'verify', 'restore', 'gfs-prune', 'snapshots')
        $switches = @('-Repository', '-Password', '-Source', '-Target', '-SnapshotId', '-KeepDaily', '-KeepWeekly', '-KeepMonthly', '-KeepYearly', '-Version', '-Help', '-Force')

        # Evaluate token positions to determine context-sensitive completions
        $elements = $commandAst.CommandElements
        if ($elements.Count -eq 2 -and $wordToComplete -ne '') {
            $subCommands | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
                [System.Management.Automation.CompletionResult]::new($_, $_, 'Method', "Subcommand $_")
            }
        } else {
            $switches | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
                [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterName', "Parameter $_")
            }
        }
    }

    if (Get-Command -Name 'Register-ArgumentCompleter' -ErrorAction SilentlyContinue) {
        Register-ArgumentCompleter -CommandName 'Invoke-Tamias' -ScriptBlock $scriptBlock
        Register-ArgumentCompleter -CommandName 'tamias' -ScriptBlock $scriptBlock
    }
}
