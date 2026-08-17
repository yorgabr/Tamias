<#
    .SYNOPSIS
    Bootstraps current-user development dependencies (Pester, PSScriptAnalyzer, Invoke-Build).
#>
[CmdletBinding()]
param()

# Forces TLS 1.2 usage for secure PackageManagement API interactions on older Windows 11 builds
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Scope module repository installs strictly to CurrentUser to bypass admin privilege requirements
Set-PSRepository -Name 'PSGallery' -InstallationPolicy Trusted

$modules = @('Pester', 'PSScriptAnalyzer', 'InvokeBuild')
foreach ($mod in $modules) {
    if (-not (Get-Module -ListAvailable -Name $mod)) {
        Write-Host "Installing dev dependency '$mod' to CurrentUser scope..." -ForegroundColor Cyan
        Install-Module -Name $mod -Scope CurrentUser -Force -AllowClobber
    } else {
        Write-Host "Dependency '$mod' is already present." -ForegroundColor Green
    }
}
