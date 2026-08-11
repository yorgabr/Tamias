@{
    Severity = @('Error', 'Warning')
    IncludeRules = @(
        'PSAvoidUsingCmdletAliases',
        'PSProvideCommentHelp',
        'PSUseDeclaredVarsMoreThanAssignments',
        'PSAvoidUsingPlainTextForPassword'
    )
    ExcludeRules = @()
}