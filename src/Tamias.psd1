<#
    .SYNOPSIS
    Module manifest for Tamias backup orchestration engine.
#>
@{
    RootModule           = 'Tamias.psm1'
    ModuleVersion        = '1.3.1'
    GUID                 = 'e2b3c4d5-6e7f-8a9b-0c1d-2e3f4a5b6c7d'
    Author               = 'Yorga Babuscan'
    CompanyName          = 'yorgabr'
    Copyright            = '(c) 2026 Yorga Babuscan. All rights reserved.'
    Description          = 'Enterprise GFS deduplicated backup, verify, and restore wrapper for Restic on Windows without admin requirements.'
    PowerShellVersion    = '5.1'
    FunctionsToExport    = @('Invoke-Tamias', 'Get-TamiasVersion', 'New-Tamias')
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @('tamias')
    PrivateData          = @{
        PSData = @{
            Tags       = @('backup', 'restic', 'gfs', 'deduplication', 'windows', 'powershell', 'dpapi')
            LicenseUri = 'https://github.com/yorgabr/Tamias/blob/main/LICENSE'
            ProjectUri = 'https://github.com/yorgabr/Tamias'
        }
    }
}