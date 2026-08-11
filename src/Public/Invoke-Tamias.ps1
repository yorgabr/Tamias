<#
    .SYNOPSIS
    Main CLI entrypoint for Tamias backup orchestration engine.

    .DESCRIPTION
    Exposes high-level commands to initialize, perform incremental deduplicated backups, 
    run GFS retention cycles, verify repository integrity, and restore files from snapshots.

    .PARAMETER Action
    The operational command: init, backup, verify, restore, gfs-prune, snapshots.

    .PARAMETER Repository
    Target directory path or remote URL for the Restic repository.

    .PARAMETER Password
    Encryption secret for unlocking the repository.

    .PARAMETER Source
    Path(s) to include in backup operation.

    .PARAMETER Target
    Destination path for restore operations.

    .PARAMETER SnapshotId
    Target snapshot identifier for restore routines (defaults to 'latest').

    .PARAMETER KeepDaily
    Number of daily snapshots to retain in GFS cycle.

    .PARAMETER KeepWeekly
    Number of weekly snapshots to retain in GFS cycle.

    .PARAMETER KeepMonthly
    Number of monthly snapshots to retain in GFS cycle.

    .PARAMETER KeepYearly
    Number of yearly snapshots to retain in GFS cycle.

    .PARAMETER Version
    Displays current Semantic Version of Tamias.

    .EXAMPLE
    tamias backup -Repository "D:\BackupRepo" -Password "Secret123" -Source "C:\Users\Public\Documents"

    .EXAMPLE
    tamias gfs-prune -Repository "D:\BackupRepo" -Password "Secret123" -KeepDaily 7 -KeepWeekly 4 -KeepMonthly 12 -KeepYearly 2

    .EXAMPLE
    tamias restore -Repository "D:\BackupRepo" -Password "Secret123" -Target "C:\RestoredData" -SnapshotId "latest"
#>
function Get-TamiasVersion {
    [CmdletBinding()]
    param()
    return '1.0.0'
}

function Invoke-Tamias {
    [CmdletBinding(DefaultParameterSetName = 'ActionSet')]
    [Alias('tamias')]
    param(
        [Parameter(Position = 0, Mandatory = $true, ParameterSetName = 'ActionSet')]
        [ValidateSet('init', 'backup', 'verify', 'restore', 'gfs-prune', 'snapshots')]
        [string]$Action,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$Repository,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$Password,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string[]]$Source,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$Target,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$SnapshotId = 'latest',

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [int]$KeepDaily = 7,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [int]$KeepWeekly = 4,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [int]$KeepMonthly = 12,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [int]$KeepYearly = 1,

        [Parameter(Mandatory = $true, ParameterSetName = 'VersionSet')]
        [switch]$Version,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [switch]$Help
    )

    if ($PSCmdlet.ParameterSetName -eq 'VersionSet') {
        return Get-TamiasVersion
    }

    if ($Help) {
        Get-Help -Name 'Invoke-Tamias' -Detailed
        return
    }

    # Setup environment variables map to avoid leaking passwords over CLI process arguments
    $envMap = @{}
    if ($Repository) { $envMap['RESTIC_REPOSITORY'] = $Repository }
    if ($Password)   { $envMap['RESTIC_PASSWORD']   = $Password }

    switch ($Action) {
        'init' {
            Write-Host "[Tamias] Initializing repository at '$Repository'..." -ForegroundColor Cyan
            $exitCode = Invoke-ResticProcess -Arguments @('init') -Environment $envMap
        }
        'backup' {
            if (-not $Source) { throw 'Parameter -Source is required for backup operations.' }
            $cliArgs = @('backup') + $Source
            Write-Host "[Tamias] Executing deduplicated incremental backup for: $($Source -join ', ')..." -ForegroundColor Cyan
            $exitCode = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap
        }
        'verify' {
            Write-Host "[Tamias] Verifying repository structural and data integrity..." -ForegroundColor Cyan
            $exitCode = Invoke-ResticProcess -Arguments @('check', '--read-data-subset=1/10') -Environment $envMap
        }
        'restore' {
            if (-not $Target) { throw 'Parameter -Target is required for restore operations.' }
            Write-Host "[Tamias] Restoring snapshot '$SnapshotId' to target location '$Target'..." -ForegroundColor Cyan
            $cliArgs = @('restore', $SnapshotId, '--target', $Target)
            $exitCode = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap
        }
        'gfs-prune' {
            Write-Host "[Tamias] Executing Grandfather-Father-Son (GFS) retention prune cycle..." -ForegroundColor Cyan
            $cliArgs = @(
                'forget',
                '--keep-daily', $KeepDaily.ToString(),
                '--keep-weekly', $KeepWeekly.ToString(),
                '--keep-monthly', $KeepMonthly.ToString(),
                '--keep-yearly', $KeepYearly.ToString(),
                '--prune'
            )
            $exitCode = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap
        }
        'snapshots' {
            $exitCode = Invoke-ResticProcess -Arguments @('snapshots') -Environment $envMap
        }
    }

    if ($exitCode -ne 0) {
        Write-Error "[Tamias] Action '$Action' failed with exit code $exitCode."
    }
}