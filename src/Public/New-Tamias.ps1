<#
    .SYNOPSIS
    Creates a new fluent Tamias client builder for chaining DPAPI credential management
    and Restic backup orchestration calls.

    .DESCRIPTION
    Returns a stateful fluent object whose methods (.WithRepository, .WithPassword,
    .WithPasswordFile, .WithForce, .WithTimeout, .WithRetention, .WithJob, .SaveCredential,
    .TestCredential, .RotateCredential, .RemoveCredential, .Init, .Backup, .Verify, .Restore,
    .GfsPrune, .Snapshots, .Ls, .TestRestore, .Schedule, .Unschedule, .Schedules, .Result) return the client
    instance for concise, readable pipelines without ever storing passwords in plain text.

    .PARAMETER Repository
    Optional initial Restic repository path or URL.

    .PARAMETER PasswordFile
    Optional initial path to a DPAPI-encrypted credential XML file.

    .EXAMPLE
    New-Tamias -Repository 'D:\BackupRepo' -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" |
        ForEach-Object { $_.SaveCredential($securePass).Init().Backup(@('C:\Data')).Result() }

    .EXAMPLE
    $tamias = (New-Tamias).WithRepository('D:\BackupRepo').WithPasswordFile("$env:LOCALAPPDATA\Tamias\repo.cred.xml")
    $tamias.TestCredential().Backup(@('C:\Docs')).Verify().Result()

    .EXAMPLE
    (New-Tamias -Repository 'D:\BackupRepo').WithPasswordFile().WithRetention(7, 4, 12, 2).WithTimeout(14400).Schedule(@('C:\Docs'), '21:00', 'Nightly', $null, $null, $true).Result()

    .OUTPUTS
    [PSCustomObject] Fluent Tamias builder instance (Tamias.FluentClient).
#>
function New-Tamias {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$Repository,

        [Parameter(Mandatory = $false)]
        [string]$PasswordFile
    )

    $client = New-TamiasFluentObject

    if (-not [string]::IsNullOrWhiteSpace($Repository)) {
        $null = $client.WithRepository($Repository)
    }

    if (-not [string]::IsNullOrWhiteSpace($PasswordFile)) {
        $null = $client.WithPasswordFile($PasswordFile)
    }

    return $client
}