<#
    .SYNOPSIS
    Bootstraps current-user development dependencies (Pester, PSScriptAnalyzer, Invoke-Build).

    .DESCRIPTION
    Installs whatever tools\DevDependencies.psd1 lists and is missing or too old, into the
    CurrentUser scope (Documents\WindowsPowerShell\Modules), so no administrator rights are
    needed. Safe to run again at any time: modules that are already suitable are skipped. The
    CI workflow runs this same script, so local and CI builds use the same tools.
#>
[CmdletBinding()]
param()

# The PowerShell Gallery requires TLS 1.2, which .NET Framework does not always offer by default
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Trust the PowerShell Gallery for this user, so Install-Module does not stop to ask about an
# "untrusted repository" for every module (the installs below use -Scope CurrentUser)
Set-PSRepository -Name 'PSGallery' -InstallationPolicy Trusted

# Minimum versions come from the same file tamias.build.ps1 reads, so both always agree
$dependencies = Import-PowerShellDataFile -Path (Join-Path -Path $PSScriptRoot -ChildPath 'DevDependencies.psd1')

foreach ($mod in $dependencies.Keys) {
    $minimumVersion = [version]$dependencies[$mod]

    # Version-aware check: Windows 10/11 ship Pester 3.4.0 under Program Files, which a plain
    # "is it installed?" test would accept even though the build needs a much newer Pester
    $suitable = Get-Module -ListAvailable -Name $mod |
        Where-Object { $_.Version -ge $minimumVersion } |
        Sort-Object -Property Version -Descending |
        Select-Object -First 1

    if ($suitable) {
        Write-Host "Dependency '$mod' $($suitable.Version) is already present." -ForegroundColor Green
        continue
    }

    Write-Host "Installing dev dependency '$mod' (>= $minimumVersion) to CurrentUser scope..." -ForegroundColor Cyan
    try {
        Install-Module -Name $mod -MinimumVersion $minimumVersion -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
    }
    catch {
        # Pester's signing certificate differs from the Microsoft-signed 3.4.0 bundled with
        # Windows, and changed again in 5.6.0; Install-Module rejects that publisher mismatch.
        # Pester's documentation resolves it with -SkipPublisherCheck, so only that exact
        # failure, and only for Pester, is retried with the check skipped.
        if ($mod -ne 'Pester' -or $_.Exception.Message -notmatch 'publisher|SkipPublisherCheck|Authenticode') {
            throw
        }
        Write-Warning "Pester's publisher differs from the installed copy; retrying with -SkipPublisherCheck."
        Install-Module -Name $mod -MinimumVersion $minimumVersion -Scope CurrentUser -Force -AllowClobber -SkipPublisherCheck -ErrorAction Stop
    }
}
