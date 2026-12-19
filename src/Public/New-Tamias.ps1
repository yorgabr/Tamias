<#
    .SYNOPSIS
    Creates a new fluent Tamias client builder for chaining DPAPI credential management
    and Restic backup orchestration calls.

    .DESCRIPTION
    A "fluent" API lets you write a whole workflow as one chain of method calls, where each
    method returns the same object so the next call can follow:

        (New-Tamias).WithRepository('D:\Repo').WithPasswordFile().Backup(@('C:\Data')).Verify()

    The object remembers its settings (repository, credential, force, timeout, retention, job,
    host)
    and passes them to Invoke-Tamias for every step, so the chain reads like a recipe instead of
    repeating the same parameters on every command.

    Methods:
      Settings   .WithRepository, .WithPassword, .WithPasswordFile, .WithForce, .WithTimeout,
                 .WithRetention, .WithJob, .FromHost
      Credential .SaveCredential, .TestCredential, .RotateCredential, .RemoveCredential
      Keys       .Keys, .AddKey, .RemoveKey
      Repository .Init, .Backup, .Verify, .Restore, .GfsPrune, .Snapshots, .Ls, .TestRestore
      Scheduling .Schedule, .Unschedule, .Schedules
      Result     .Result - the output of the last step

    Every step fails fast: a failed, cancelled or invalid step throws, so the rest of the chain
    never runs on top of a broken step. Passwords are only ever held as SecureString objects
    or in DPAPI credential files, never in plain text.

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

    .EXAMPLE
    (New-Tamias -Repository '\\nas\backup\repo').WithPassword($securePass).FromHost('OLD-PC').WithForce().Restore('D:\Restored').Result()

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

    # The object and all its methods are built in Private\TamiasFluentClient.ps1
    $client = New-TamiasFluentObject

    if (-not [string]::IsNullOrWhiteSpace($Repository)) {
        $null = $client.WithRepository($Repository)
    }

    if (-not [string]::IsNullOrWhiteSpace($PasswordFile)) {
        $null = $client.WithPasswordFile($PasswordFile)
    }

    return $client
}