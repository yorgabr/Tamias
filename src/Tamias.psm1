<#
    .SYNOPSIS
    Root script module loading private and public sub-routines.
#>

$privateScripts = Get-ChildItem -Path (Join-Path -Path $PSScriptRoot -ChildPath 'Private/*.ps1') -ErrorAction SilentlyContinue
foreach ($script in $privateScripts) {
    . $script.FullName
}

$publicScripts = Get-ChildItem -Path (Join-Path -Path $PSScriptRoot -ChildPath 'Public/*.ps1') -ErrorAction SilentlyContinue
foreach ($script in $publicScripts) {
    . $script.FullName
}

Register-TamiasArgumentCompleter

Set-Alias -Name 'tamias' -Value 'Invoke-Tamias'
Export-ModuleMember -Function 'Invoke-Tamias', 'Get-TamiasVersion', 'New-Tamias' -Alias 'tamias'