<#
    .SYNOPSIS
    Root script module: loads the private helpers and the public commands of Tamias.

    .DESCRIPTION
    Every function lives in its own file under Private\ (internal helpers) or Public\ (the
    commands users call). This file dot-sources all of them into the module's scope, registers
    tab completion and decides what the module exports. Anything not exported - every Private
    function - stays invisible to the user's session but remains callable from inside the
    module, which is also how the tests reach them (InModuleScope).
#>

# Dot-sourcing ('. file') runs each file in THIS scope, so the functions it defines become part
# of the module. Private files come first because public commands call them. A missing folder
# yields nothing (SilentlyContinue) instead of breaking the import.
$privateScripts = Get-ChildItem -Path (Join-Path -Path $PSScriptRoot -ChildPath 'Private/*.ps1') -ErrorAction SilentlyContinue
foreach ($script in $privateScripts) {
    . $script.FullName
}

$publicScripts = Get-ChildItem -Path (Join-Path -Path $PSScriptRoot -ChildPath 'Public/*.ps1') -ErrorAction SilentlyContinue
foreach ($script in $publicScripts) {
    . $script.FullName
}

# Tab completion for -JobName (everything else completes from Invoke-Tamias' own metadata)
Register-TamiasArgumentCompleter

# 'tamias' is the short command people type; the explicit export list keeps every private
# helper out of the user's session
Set-Alias -Name 'tamias' -Value 'Invoke-Tamias'
Export-ModuleMember -Function 'Invoke-Tamias', 'Get-TamiasVersion', 'New-Tamias' -Alias 'tamias'