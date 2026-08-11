<#
    .SYNOPSIS
    Root script module loading private and public sub-routines.
#>

# Dot-source all private utilities first so public abstractions can consume them during loading
$privateScripts = Get-ChildItem -Path (Join-Path -Path $PSScriptRoot -ChildPath 'Private/*.ps1') -ErrorAction SilentlyContinue
foreach ($script in $privateScripts) {
    . $script.FullName
}

# Dot-source all public interfaces exposed to the end user
$publicScripts = Get-ChildItem -Path (Join-Path -Path $PSScriptRoot -ChildPath 'Public/*.ps1') -ErrorAction SilentlyContinue
foreach ($script in $publicScripts) {
    . $script.FullName
}

# Register command completion logic into the current host environment
Register-TamiasArgumentCompleter

Set-Alias -Name 'tamias' -Value 'Invoke-Tamias' -Scope Option -Option AllScope
Export-ModuleMember -Function 'Invoke-Tamias', 'Get-TamiasVersion' -Alias 'tamias'