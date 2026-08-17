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
    Encryption secret for unlocking the repository, as a SecureString. For interactive use:
    -Password (Read-Host -AsSecureString -Prompt 'Repository password')

    .PARAMETER PasswordFile
    Path to a credential file created via:
    Read-Host -AsSecureString | Export-Clixml -Path 'C:\path\to\repo.cred.xml'
    Recommended for non-interactive/scheduled use. The file is encrypted with Windows DPAPI
    and can only be decrypted by the same Windows user account on the same machine - it is
    not a portable secret, which is the point: it can't be copied off the machine and used
    elsewhere. Mutually exclusive with -Password.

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

    .PARAMETER Help
    Displays cmdlet detailed documentation.

    .PARAMETER Force
    Bypasses the confirmation prompt for destructive actions (gfs-prune, restore).

    .EXAMPLE
    $securePass = Read-Host -AsSecureString -Prompt 'Repository password'
    tamias backup -Repository "D:\BackupRepo" -Password $securePass -Source "C:\Users\Public\Documents"

    .EXAMPLE
    # Non-interactive / scheduled task usage: create the credential file once...
    Read-Host -AsSecureString -Prompt 'Repository password' | Export-Clixml -Path "$env:LOCALAPPDATA\Tamias\repo.cred.xml"
    # ...then reference it in unattended runs (decryptable only by this Windows user on this machine):
    tamias gfs-prune -Repository "D:\BackupRepo" -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" -KeepDaily 7 -KeepWeekly 4 -KeepMonthly 12 -KeepYearly 2 -Force

    .EXAMPLE
    tamias restore -Repository "D:\BackupRepo" -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" -Target "C:\RestoredData" -SnapshotId "latest" -Force

    .EXAMPLE
    tamias -Help
#>
function Get-TamiasVersion {
    [CmdletBinding()]
    param()
    # Kept in sync with ModuleVersion in Tamias.psd1 - update both together
    return '1.2.0'
}

function Invoke-Tamias {
    [CmdletBinding(DefaultParameterSetName = 'ActionSet', SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    [Alias('tamias')]
    param(
        [Parameter(Position = 0, Mandatory = $true, ParameterSetName = 'ActionSet')]
        [ValidateSet('init', 'backup', 'verify', 'restore', 'gfs-prune', 'snapshots')]
        [string]$Action,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$Repository,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [System.Security.SecureString]$Password,

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [string]$PasswordFile,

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

        [Parameter(Mandatory = $false, ParameterSetName = 'ActionSet')]
        [switch]$Force,

        [Parameter(Mandatory = $true, ParameterSetName = 'VersionSet')]
        [switch]$Version,

        # Help lives in its own parameter set: it must be usable stand-alone (e.g. `tamias -Help`)
        # without also having to satisfy the Mandatory -Action of ActionSet
        [Parameter(Mandatory = $true, ParameterSetName = 'HelpSet')]
        [switch]$Help
    )

    if ($PSCmdlet.ParameterSetName -eq 'VersionSet') {
        return Get-TamiasVersion
    }

    if ($PSCmdlet.ParameterSetName -eq 'HelpSet') {
        Get-Help -Name 'Invoke-Tamias' -Detailed
        return
    }

    # Every action below operates against a repository, so validate this once up front
    # instead of duplicating (or forgetting to duplicate) the check per-action
    if (-not $Repository) {
        throw 'Parameter -Repository is required for all actions.'
    }

    if ($Password -and $PasswordFile) {
        throw 'Parameters -Password and -PasswordFile are mutually exclusive; provide only one.'
    }

    # Setup environment variables map to avoid leaking passwords over CLI process arguments
    $envMap = @{}
    $envMap['RESTIC_REPOSITORY'] = $Repository

    # Resolve the effective secure password from whichever source was provided, then convert
    # to plain text only transiently, at the last moment it's actually needed (child process
    # environment variables are inherently plain text - there is no way around that once
    # handed to Process.StartInfo - but we avoid holding it as plain text anywhere else)
    $resolvedSecurePassword = $null
    if ($Password) {
        $resolvedSecurePassword = $Password
    } elseif ($PasswordFile) {
        if (-not (Test-Path -Path $PasswordFile)) {
            throw "PasswordFile '$PasswordFile' was not found. Create one with: Read-Host -AsSecureString | Export-Clixml -Path '$PasswordFile'"
        }
        $imported = Import-Clixml -Path $PasswordFile
        if ($imported -isnot [System.Security.SecureString]) {
            throw "PasswordFile '$PasswordFile' did not contain a SecureString. Create one with: Read-Host -AsSecureString | Export-Clixml -Path '$PasswordFile'"
        }
        $resolvedSecurePassword = $imported
    }

    if ($resolvedSecurePassword) {
        $envMap['RESTIC_PASSWORD'] = ConvertFrom-SecureStringToPlain -SecureValue $resolvedSecurePassword
    }

    $result = $null

    switch ($Action) {
        'init' {
            Write-Host "[Tamias] Initializing repository at '$Repository'..." -ForegroundColor Cyan
            $result = Invoke-ResticProcess -Arguments @('init') -Environment $envMap
        }
        'backup' {
            if (-not $Source) { throw 'Parameter -Source is required for backup operations.' }
            $cliArgs = @('backup') + $Source
            Write-Host "[Tamias] Executing deduplicated incremental backup for: $($Source -join ', ')..." -ForegroundColor Cyan
            $result = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap
        }
        'verify' {
            Write-Host "[Tamias] Verifying repository structural and data integrity..." -ForegroundColor Cyan
            $result = Invoke-ResticProcess -Arguments @('check', '--read-data-subset=1/10') -Environment $envMap
        }
        'restore' {
            if (-not $Target) { throw 'Parameter -Target is required for restore operations.' }

            # Restore overwrites files at -Target; require explicit confirmation unless
            # -Force or -Confirm:$false was passed
            if (-not ($Force -or $PSCmdlet.ShouldProcess("$Target (snapshot '$SnapshotId')", 'Restore (may overwrite existing files)'))) {
                Write-Host "[Tamias] Restore cancelled." -ForegroundColor Yellow
                return
            }

            Write-Host "[Tamias] Restoring snapshot '$SnapshotId' to target location '$Target'..." -ForegroundColor Cyan
            $cliArgs = @('restore', $SnapshotId, '--target', $Target)
            $result = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap
        }
        'gfs-prune' {
            # Prune permanently deletes data outside the retention window; require explicit
            # confirmation unless -Force or -Confirm:$false was passed
            if (-not ($Force -or $PSCmdlet.ShouldProcess($Repository, "Prune snapshots outside retention window (keep-daily=$KeepDaily, keep-weekly=$KeepWeekly, keep-monthly=$KeepMonthly, keep-yearly=$KeepYearly)"))) {
                Write-Host "[Tamias] Prune cancelled." -ForegroundColor Yellow
                return
            }

            Write-Host "[Tamias] Executing Grandfather-Father-Son (GFS) retention prune cycle..." -ForegroundColor Cyan
            $cliArgs = @(
                'forget',
                '--keep-daily', $KeepDaily.ToString(),
                '--keep-weekly', $KeepWeekly.ToString(),
                '--keep-monthly', $KeepMonthly.ToString(),
                '--keep-yearly', $KeepYearly.ToString(),
                '--prune'
            )
            $result = Invoke-ResticProcess -Arguments $cliArgs -Environment $envMap
        }
        'snapshots' {
            $result = Invoke-ResticProcess -Arguments @('snapshots') -Environment $envMap
        }
        default {
            # Defensive guard: ValidateSet already restricts $Action, but if a new action is
            # ever added to the ValidateSet without a matching case here, fail loudly instead
            # of silently leaving $result (and therefore $exitCode) undefined
            throw "[Tamias] Action '$Action' is recognized but has no implementation."
        }
    }

    if ($null -eq $result) {
        # Reached only if a case above returned without assigning $result (shouldn't happen
        # given the switch above, but guards against silent $null-based false negatives)
        return
    }

    if ($result.ExitCode -ne 0) {
        Write-Error "[Tamias] Action '$Action' failed with exit code $($result.ExitCode)."
    }

    return $result
}
