<#
    .SYNOPSIS
    Integration test suite for Tamias using Pester 5+.

    .DESCRIPTION
    Exercises end-to-end flows across components (CLI credential lifecycle, fluent chains) and
    the real child-process path. Restic, the network and real repositories stay mocked or
    simulated; filesystem effects stay inside $TestDrive.

    "Integration" here means real Windows mechanisms instead of mocks: real DPAPI encryption
    of credential files, real file replacement, and real child processes (cmd.exe standing in
    for restic) to prove that output capture, closed stdin, timeouts and live line delivery
    work the way Invoke-ResticProcess relies on.
#>

BeforeAll {
    # Import the manifest to load functions and environment state into isolation context
    Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '../../src/Tamias.psd1') -Force

    # Shared helper: build a SecureString in-memory for test invocations
    function New-TestSecureString {
        param([string]$PlainText)
        return (ConvertTo-SecureString -String $PlainText -AsPlainText -Force)
    }
}

# Credential files are really encrypted with DPAPI and written to TestDrive; only restic is
# mocked (for cred-rotate's 'key passwd').
Describe 'DPAPI Credential Lifecycle (CLI)' {
    It 'Saves, validates, and removes a DPAPI credential file via CLI actions' {
        $credPath = Join-Path -Path $TestDrive -ChildPath 'sub\tamias-test.cred.xml'
        $secret = New-TestSecureString -PlainText 'VaultSecret123'

        $saved = Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password $secret -Force
        $saved.Saved | Should -BeTrue
        Test-Path -Path $credPath | Should -BeTrue

        $check = Invoke-Tamias -Action 'cred-test' -PasswordFile $credPath
        $check.Exists | Should -BeTrue
        $check.Valid | Should -BeTrue
        $check.HasContent | Should -BeTrue
        $check.PSObject.Properties.Name | Should -Not -Contain 'Length'
        $check.Error | Should -BeNullOrEmpty

        $removed = Invoke-Tamias -Action 'cred-remove' -PasswordFile $credPath -Force
        $removed.Removed | Should -BeTrue
        Test-Path -Path $credPath | Should -BeFalse
    }

    It 'Does not overwrite an existing DPAPI credential file when confirmation is declined via -WhatIf' {
        $credPath = Join-Path -Path $TestDrive -ChildPath 'existing.cred.xml'
        $original = New-TestSecureString -PlainText 'OriginalSecret'
        $replacement = New-TestSecureString -PlainText 'NewSecret'

        Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password $original -Force
        Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password $replacement -WhatIf

        $restored = Import-Clixml -Path $credPath
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Secure = $restored } {
            param($Secure)
            ConvertFrom-SecureStringToPlain -SecureValue $Secure | Should -Be 'OriginalSecret'
        }
    }

    It 'Overwrites an existing DPAPI credential file once the overwrite is confirmed' {
        # -Confirm:$false answers "Yes" to the ShouldProcess prompt without -Force. Before the fix,
        # the confirmed save still failed with "already exists. Pass -Force to overwrite it."
        $credPath = Join-Path -Path $TestDrive -ChildPath 'confirmed-overwrite.cred.xml'
        Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password (New-TestSecureString -PlainText 'OriginalSecret') -Force

        $saved = Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password (New-TestSecureString -PlainText 'ReplacedSecret') -Confirm:$false
        $saved.Saved | Should -BeTrue

        $restored = Import-Clixml -Path $credPath
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Secure = $restored } {
            param($Secure)
            ConvertFrom-SecureStringToPlain -SecureValue $Secure | Should -Be 'ReplacedSecret'
        }
    }

    It 'Reports Valid = $false on cred-test when file is missing or malformed' {
        $missingPath = Join-Path -Path $TestDrive -ChildPath 'missing.cred.xml'
        $missingCheck = Invoke-Tamias -Action 'cred-test' -PasswordFile $missingPath
        $missingCheck.Exists | Should -BeFalse
        $missingCheck.Valid | Should -BeFalse

        $badPath = Join-Path -Path $TestDrive -ChildPath 'malformed.cred.xml'
        'invalid-xml' | Set-Content -Path $badPath
        $badCheck = Invoke-Tamias -Action 'cred-test' -PasswordFile $badPath
        $badCheck.Exists | Should -BeTrue
        $badCheck.Valid | Should -BeFalse
        $badCheck.Error | Should -Not -BeNullOrEmpty
    }

    It 'Rotates the repository key via --new-password-file and promotes the staged DPAPI credential' {
        # restic has no environment variable for the new key password; 'key passwd' reads it only
        # from --new-password-file. The mock captures that file while it still exists.
        $script:RotationCapture = @{ TempFilePath = $null; NewPasswordFromFile = $null }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
            $fileIndex = [array]::IndexOf($Arguments, '--new-password-file') + 1
            $script:RotationCapture.TempFilePath = $Arguments[$fileIndex]
            $script:RotationCapture.NewPasswordFromFile = [System.IO.File]::ReadAllText($Arguments[$fileIndex])
            [PSCustomObject]@{ ExitCode = 0; StdOut = 'saved new key'; StdErr = '' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

        $credPath = Join-Path -Path $TestDrive -ChildPath 'rotate.cred.xml'
        $oldSecret = New-TestSecureString -PlainText 'OldKey123'
        $newSecret = New-TestSecureString -PlainText 'NewKey456'

        Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password $oldSecret -Force
        $rotateRes = Invoke-Tamias -Action 'cred-rotate' -Repository 'C:\TestRepo' -PasswordFile $credPath -NewPassword $newSecret -Force
        $rotateRes.ExitCode | Should -Be 0

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $Arguments[0] -eq 'key' -and
            $Arguments[1] -eq 'passwd' -and
            $Arguments -contains '--new-password-file' -and
            $Environment['RESTIC_PASSWORD'] -eq 'OldKey123' -and
            -not $Environment.ContainsKey('RESTIC_NEW_PASSWORD')
        }

        # Written without trailing newline, next to the credential file, and deleted afterwards
        $script:RotationCapture.NewPasswordFromFile | Should -BeExactly 'NewKey456'
        Split-Path -Parent $script:RotationCapture.TempFilePath | Should -Be $TestDrive
        Test-Path -LiteralPath $script:RotationCapture.TempFilePath | Should -BeFalse
        Test-Path -LiteralPath "$credPath.pending" | Should -BeFalse

        $persisted = Import-Clixml -Path $credPath
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Secure = $persisted } {
            param($Secure)
            ConvertFrom-SecureStringToPlain -SecureValue $Secure | Should -Be 'NewKey456'
        }
    }

    It 'Keeps the current credential and discards the staged one when restic rejects the rotation' {
        $script:RotationCapture = @{ TempFilePath = $null }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
            $script:RotationCapture.TempFilePath = $Arguments[[array]::IndexOf($Arguments, '--new-password-file') + 1]
            [PSCustomObject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Fatal: wrong password or no key found' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

        $credPath = Join-Path -Path $TestDrive -ChildPath 'rotate-fail.cred.xml'
        Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password (New-TestSecureString -PlainText 'OldKey123') -Force

        $rotateRes = Invoke-Tamias -Action 'cred-rotate' -Repository 'C:\TestRepo' -PasswordFile $credPath -NewPassword (New-TestSecureString -PlainText 'NewKey456') -Force -ErrorAction SilentlyContinue
        $rotateRes.ExitCode | Should -Be 1

        Test-Path -LiteralPath $script:RotationCapture.TempFilePath | Should -BeFalse
        Test-Path -LiteralPath "$credPath.pending" | Should -BeFalse

        $persisted = Import-Clixml -Path $credPath
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Secure = $persisted } {
            param($Secure)
            ConvertFrom-SecureStringToPlain -SecureValue $Secure | Should -Be 'OldKey123'
        }
    }

    It 'Removes an abandoned plain-text password file before rotating, with a warning' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = 'saved new key'; StdErr = '' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

        $credPath = Join-Path -Path $TestDrive -ChildPath 'rotate-leftover\repo.cred.xml'
        Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password (New-TestSecureString -PlainText 'OldKey123') -Force

        # Simulate a previous cred-rotate killed before its finally block could run
        $leftover = Join-Path -Path (Split-Path -Parent $credPath) -ChildPath '.tamias-abandoned.secret.tmp'
        [System.IO.File]::WriteAllText($leftover, 'PlainTextFromAKilledRotation')
        (Get-Item -LiteralPath $leftover).LastWriteTime = (Get-Date).AddHours(-3)

        $null = Invoke-Tamias -Action 'cred-rotate' -Repository 'C:\TestRepo' -PasswordFile $credPath -NewPassword (New-TestSecureString -PlainText 'NewKey456') -Force -WarningAction SilentlyContinue -WarningVariable rotateWarnings

        Test-Path -LiteralPath $leftover | Should -BeFalse
        ($rotateWarnings | Out-String) | Should -Match 'leftover plain-text password'
    }

    It 'Rejects a new password with leading or trailing whitespace before touching the repository' {
        # restic applies strings.TrimSpace to --new-password-file, so such a password would leave
        # the repository key and the saved credential out of sync
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

        $credPath = Join-Path -Path $TestDrive -ChildPath 'rotate-ws.cred.xml'
        Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password (New-TestSecureString -PlainText 'OldKey123') -Force

        { Invoke-Tamias -Action 'cred-rotate' -Repository 'C:\TestRepo' -PasswordFile $credPath -NewPassword (New-TestSecureString -PlainText 'NewKey456 ') -Force } |
            Should -Throw -ExpectedMessage '*whitespace*'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly
        Test-Path -LiteralPath "$credPath.pending" | Should -BeFalse
    }
}

# The fluent API on top of the real Invoke-Tamias: what each step forwards, and that a failed
# step stops the chain.
Describe 'Fluent Builder Interface (New-Tamias)' {
    It 'Chains DPAPI credential management and backup operations seamlessly' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

        $credPath = Join-Path -Path $TestDrive -ChildPath 'fluent.cred.xml'
        $secret = New-TestSecureString -PlainText 'FluentSecret99'

        $client = (New-Tamias).
            WithRepository('C:\FluentRepo').
            WithPasswordFile($credPath).
            WithForce($true).
            SaveCredential($secret).
            Init().
            Backup(@('C:\ProjectA', 'C:\ProjectB'))

        $client.Result().ExitCode | Should -Be 0
        $client.TestCredential().Result().Valid | Should -BeTrue

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $Arguments[0] -eq 'backup' -and
            $Arguments[1] -eq 'C:\ProjectA' -and
            $Arguments[2] -eq 'C:\ProjectB' -and
            $Environment['RESTIC_PASSWORD'] -eq 'FluentSecret99'
        }

        $null = $client.RemoveCredential()
        Test-Path -Path $credPath | Should -BeFalse
    }

    It 'Stops the chain when a step fails instead of running the next one' {
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'init' } -MockWith {
            [PSCustomObject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Fatal: create repository failed' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'backup' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $client = (New-Tamias).WithRepository('C:\FluentRepo').WithPassword((New-TestSecureString -PlainText 'Secret'))
        { $client.Init().Backup(@('C:\Data')) } | Should -Throw -ExpectedMessage '*Init()*exit code 1*'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'backup' } -Times 0 -Exactly
    }

    It 'Reports a failed step the same way when the caller uses ErrorActionPreference Stop' {
        # Regression: GitHub Actions' powershell shell starts every step with
        # $ErrorActionPreference = 'stop', which turned Invoke-Tamias' Write-Error into a
        # terminating error before the chain could raise its own, more useful message
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
            [PSCustomObject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Fatal: repository does not exist' }
        }

        $ErrorActionPreference = 'Stop'
        $client = (New-Tamias -Repository 'C:\FluentRepo').WithPassword((New-TestSecureString -PlainText 'Secret'))
        { $client.Init() } | Should -Throw -ExpectedMessage '*Init()*exit code 1*repository does not exist*'
    }

    It 'Stops the chain when TestCredential finds an invalid credential file' {
        $missingPath = Join-Path -Path $TestDrive -ChildPath 'does-not-exist.cred.xml'
        { (New-Tamias).WithPasswordFile($missingPath).TestCredential() } | Should -Throw -ExpectedMessage '*TestCredential()*invalid credential file*'
    }

    It 'Forwards Exclude and Include from Backup() and Restore()' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $client = (New-Tamias -Repository 'C:\FluentRepo').WithForce($true)
        $null = $client.Backup(@('C:\Data'), @('C:\Data\cache'))
        $null = $client.Restore('C:\Target', 'latest', @('C:\Data\report.docx'), @('C:\Data\tmp'))

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'backup' -and $Exclude -contains 'C:\Data\cache' -and -not $Include
        }
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'restore' -and $Include -contains 'C:\Data\report.docx' -and $Exclude -contains 'C:\Data\tmp'
        }
    }

    It 'Returns snapshot objects from Snapshots(), including none for an empty repository' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ PSTypeName = 'Tamias.Snapshot'; Id = 'aaaaaaaa' }
        }
        $found = (New-Tamias -Repository 'C:\FluentRepo').Snapshots().Result()
        @($found).Count | Should -Be 1
        @($found)[0].Id | Should -Be 'aaaaaaaa'

        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith { }
        { (New-Tamias -Repository 'C:\FluentRepo').Snapshots() } | Should -Not -Throw
        @((New-Tamias -Repository 'C:\FluentRepo').Snapshots().Result()).Count | Should -Be 0
    }

    It 'Stops the chain when Snapshots() fails' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            Write-Error "[Tamias] Action 'snapshots' failed with exit code 1."
        }
        { (New-Tamias -Repository 'C:\FluentRepo').Snapshots() } | Should -Throw -ExpectedMessage "*'snapshots' failed with exit code 1*"
    }

    It 'Forwards SnapshotId, Path and Recurse from Ls()' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith { }
        $null = (New-Tamias -Repository 'C:\FluentRepo').Ls('abc1234', 'C:\Users\Public', $true)
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'ls' -and $SnapshotId -eq 'abc1234' -and $Path -eq 'C:\Users\Public' -and $Recurse
        }
    }

    It 'Refuses an empty Include in Restore() instead of restoring the whole snapshot' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        $nothingSelected = @()
        $client = (New-Tamias -Repository 'C:\FluentRepo').WithPassword((New-TestSecureString -PlainText 'Secret')).WithForce($true)

        { $client.Restore('C:\Target', 'latest', $null) } | Should -Throw -ExpectedMessage '*Include was given but is empty*'
        { $client.Restore('C:\Target', 'latest', $nothingSelected) } | Should -Throw -ExpectedMessage '*Include was given but is empty*'
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly
    }

    It 'Leaves destructive steps to ShouldProcess unless WithForce() is used' {
        # Destructive fluent steps must neither suppress confirmation (no hard-coded -Confirm:$false)
        # nor force it on their own: -Force is passed only after WithForce()
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $null = (New-Tamias -Repository 'C:\FluentRepo').Restore('C:\RestoreTarget')
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'restore' -and -not $PesterBoundParameters.ContainsKey('Confirm') -and -not $Force
        }

        $null = (New-Tamias -Repository 'C:\FluentRepo').WithForce($true).GfsPrune()
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'gfs-prune' -and -not $PesterBoundParameters.ContainsKey('Confirm') -and $Force
        }
    }

    It 'Continues the chain after an incomplete backup, but not after a failed one' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -ParameterFilter { $Action -eq 'backup' } -MockWith {
            [PSCustomObject]@{ ExitCode = 3; StdOut = ''; StdErr = ''; Incomplete = $true; SnapshotId = 'abc' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -ParameterFilter { $Action -eq 'verify' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        { $null = (New-Tamias -Repository 'C:\FluentRepo').Backup(@('C:\Data')).Verify() } | Should -Not -Throw
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter { $Action -eq 'verify' }

        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -ParameterFilter { $Action -eq 'backup' } -MockWith {
            [PSCustomObject]@{ ExitCode = 3; StdOut = ''; StdErr = 'Fatal: unable to save snapshot' }
        }
        { (New-Tamias -Repository 'C:\FluentRepo').Backup(@('C:\Data')).Verify() } | Should -Throw -ExpectedMessage '*Backup() failed with exit code 3*'
    }

    It 'Points job-aware steps at WithJob() and passes no repository or credential file' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $client = (New-Tamias -Repository 'C:\Ignored').WithPasswordFile('C:\ignored.cred.xml').WithJob('Nightly').WithForce($true)
        $null = $client.Backup().Verify().Restore('D:\Restored').GfsPrune().Snapshots().Ls()

        # Not $action: PowerShell variable names ignore case, so inside the filter that would be
        # the mocked command's own -Action parameter and the comparison would always be true
        foreach ($expectedAction in @('backup', 'verify', 'restore', 'gfs-prune', 'snapshots', 'ls')) {
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
                $Action -eq $expectedAction -and $JobName -eq 'Nightly' -and
                -not $PesterBoundParameters.ContainsKey('Repository') -and -not $PesterBoundParameters.ContainsKey('PasswordFile')
            }
        }
        # Left out, so Invoke-Tamias uses the job's sources, newest job snapshot and retention
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 0 -Exactly -ParameterFilter {
            $PesterBoundParameters.ContainsKey('Source') -or $PesterBoundParameters.ContainsKey('SnapshotId') -or $PesterBoundParameters.ContainsKey('KeepDaily')
        }
    }

    It 'Still forwards explicit arguments and WithRetention() next to WithJob()' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $client = (New-Tamias).WithJob('Nightly').WithForce($true)
        $null = $client.Restore('D:\Restored', 'abc1234').GfsPrune(10)
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter { $Action -eq 'restore' -and $SnapshotId -eq 'abc1234' }
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'gfs-prune' -and $KeepDaily -eq 10 -and -not $PesterBoundParameters.ContainsKey('KeepWeekly')
        }

        $null = (New-Tamias).WithJob('Nightly').WithForce($true).WithRetention(3, 2, 6, 5).GfsPrune()
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'gfs-prune' -and $KeepDaily -eq 3 -and $KeepYearly -eq 5
        }
    }

    It 'Runs TestRestore() against the job and stops the chain when it fails' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -ParameterFilter { $Action -eq 'restore-test' } -MockWith {
            [PSCustomObject]@{ SnapshotId = 'abcd1234'; Passed = $true; FilesTested = 2; Failures = [string[]]@() }
        }

        $null = (New-Tamias).WithJob('Nightly').TestRestore(7)
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'restore-test' -and $JobName -eq 'Nightly' -and $SampleSize -eq 7 -and -not $PesterBoundParameters.ContainsKey('SnapshotId')
        }

        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -ParameterFilter { $Action -eq 'restore-test' } -MockWith {
            [PSCustomObject]@{ SnapshotId = 'abcd1234'; Passed = $false; FilesTested = 2; Failures = [string[]]@("'C:\x' was not restored") }
        }
        { (New-Tamias).WithJob('Nightly').TestRestore() } | Should -Throw -ExpectedMessage "*TestRestore() failed: 'C:\x' was not restored*"
    }

    It 'Keeps Init on WithRepository() even after WithJob()' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $null = (New-Tamias -Repository 'C:\FluentRepo').WithJob('Nightly').Init()
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'init' -and $Repository -eq 'C:\FluentRepo' -and -not $PesterBoundParameters.ContainsKey('JobName')
        }
        { (New-Tamias).WithJob(' ') } | Should -Throw -ExpectedMessage '*WithJob()*'
    }

    It 'Forwards WithTimeout() to every repository step, and nothing without it' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $null = (New-Tamias -Repository 'C:\FluentRepo').WithTimeout(600).Init().Backup(@('C:\Data')).Verify()
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 3 -Exactly -ParameterFilter { $TimeoutSeconds -eq 600 }

        $null = (New-Tamias -Repository 'C:\FluentRepo').Verify()
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'verify' -and -not $PesterBoundParameters.ContainsKey('TimeoutSeconds')
        }
    }

    It 'Rejects a negative WithTimeout() or WithRetention()' {
        { (New-Tamias).WithTimeout(-1) } | Should -Throw -ExpectedMessage '*WithTimeout()*'
        { (New-Tamias).WithRetention(7, -4, 12, 1) } | Should -Throw -ExpectedMessage '*cannot be negative*'
    }

    It 'Uses WithRetention() in GfsPrune(), while explicit arguments still win' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $null = (New-Tamias -Repository 'C:\FluentRepo').WithForce($true).GfsPrune()
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $KeepDaily -eq 7 -and $KeepWeekly -eq 4 -and $KeepMonthly -eq 12 -and $KeepYearly -eq 1
        }

        $null = (New-Tamias -Repository 'C:\FluentRepo').WithForce($true).WithRetention(3, 2, 6, 5).GfsPrune(10)
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $KeepDaily -eq 10 -and $KeepWeekly -eq 2 -and $KeepMonthly -eq 6 -and $KeepYearly -eq 5
        }
    }

    It 'Forwards everything Schedule() needs, including retention, timeout and credential file' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith { [PSCustomObject]@{ Name = 'Nightly' } }
        $credPath = Join-Path -Path $TestDrive -ChildPath 'schedule.cred.xml'

        $client = (New-Tamias -Repository 'C:\FluentRepo').
            WithPasswordFile($credPath).
            WithRetention(3, 2, 6, 5).
            WithTimeout(14400).
            WithForce($true).
            Schedule(@('C:\Data'), '21:00', 'Nightly', @('Monday', 'Friday'), @('*.tmp'), $true)

        $client.Result().Name | Should -Be 'Nightly'
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'schedule' -and $Repository -eq 'C:\FluentRepo' -and @($Source) -contains 'C:\Data' -and
            $At.Hour -eq 21 -and $JobName -eq 'Nightly' -and @($DaysOfWeek).Count -eq 2 -and
            @($Exclude) -contains '*.tmp' -and $PruneAfterBackup -and
            $KeepDaily -eq 3 -and $KeepYearly -eq 5 -and $TimeoutSeconds -eq 14400 -and
            $PasswordFile -eq $credPath -and $Force
        }
    }

    It 'Lets Invoke-Tamias refuse a Schedule() that only has an in-memory password' {
        $client = (New-Tamias -Repository 'C:\FluentRepo').WithPassword((New-TestSecureString -PlainText 'Secret'))
        { $client.Schedule(@('C:\Data'), '21:00') } | Should -Throw -ExpectedMessage '*cannot use -Password*'
    }

    It 'Forwards Unschedule() and returns Schedules() as objects, including none' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -ParameterFilter { $Action -eq 'unschedule' } -MockWith {
            [PSCustomObject]@{ Name = $JobName; Removed = $true }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -ParameterFilter { $Action -eq 'schedules' } -MockWith {
            [PSCustomObject]@{ Name = 'Nightly' }
            [PSCustomObject]@{ Name = 'Weekly' }
        }

        (New-Tamias).WithForce($true).Unschedule('Nightly').Result().Removed | Should -BeTrue
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'unschedule' -and $JobName -eq 'Nightly' -and $Force
        }

        @((New-Tamias).Schedules().Result()).Count | Should -Be 2

        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -ParameterFilter { $Action -eq 'schedules' } -MockWith { }
        @((New-Tamias).Schedules().Result()).Count | Should -Be 0
    }

    It 'Forwards FromHost() to the snapshot steps, and the key steps like the CLI' {
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }

        $client = (New-Tamias -Repository 'D:\Repo').WithForce($true).FromHost('OLD-PC')
        $null = $client.Snapshots().Ls().Restore('D:\Restored').TestRestore()
        foreach ($expectedAction in @('snapshots', 'ls', 'restore', 'restore-test')) {
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
                $Action -eq $expectedAction -and $Hostname -eq 'OLD-PC'
            }
        }

        $null = $client.Keys().AddKey($null, 'recovery').RemoveKey('bbbb')
        # The key steps are about the repository, not about one computer's snapshots
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'key-list' -and $Repository -eq 'D:\Repo' -and -not $PesterBoundParameters.ContainsKey('Hostname')
        }
        # No password given: Invoke-Tamias prompts for it (twice)
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'key-add' -and $KeyLabel -eq 'recovery' -and -not $PesterBoundParameters.ContainsKey('NewPassword')
        }
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-Tamias' -Times 1 -Exactly -ParameterFilter {
            $Action -eq 'key-remove' -and $KeyId -eq 'bbbb' -and $Force
        }
    }

    It 'Rejects FromHost() without a computer name' {
        { (New-Tamias).FromHost(' ') } | Should -Throw -ExpectedMessage '*FromHost()*'
    }
}

# cmd.exe plays restic here, so the process plumbing is exercised for real. Skipped where
# there is no cmd.exe (non-Windows).
Describe 'Invoke-ResticProcess against a real child process' -Skip:([System.Environment]::OSVersion.Platform -ne 'Win32NT') {
    # Deliberately NOT mocking the process layer: every other test mocks Invoke-ResticProcess,
    # which is how a .NET Core-only API (ProcessStartInfo.ArgumentList) once shipped unnoticed.
    # cmd.exe stands in for restic so the real ProcessStartInfo/pipe/exit-code path runs on
    # whatever runtime executes the suite (Windows PowerShell 5.1 in CI).
    It 'Spawns the process, captures stdout and stderr completely and returns the exit code' {
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return $env:ComSpec }

        $result = InModuleScope -ModuleName 'Tamias' {
            Invoke-ResticProcess -Arguments @('/c', 'echo captured-out& echo captured-err 1>&2& exit /b 3') -TimeoutSeconds 60 3>$null 6>$null
        }

        $result.ExitCode | Should -Be 3
        $result.StdOut | Should -Match 'captured-out'
        $result.StdErr | Should -Match 'captured-err'
    }

    It 'Closes stdin so a child that reads input continues instead of waiting for a prompt' {
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return $env:ComSpec }

        # 'set /p' reads a line from stdin; with stdin closed it returns at once, just as restic
        # fails at once on a missing password. The timeout only turns a regression into a
        # failure instead of a hang.
        $result = InModuleScope -ModuleName 'Tamias' {
            Invoke-ResticProcess -Arguments @('/c', 'set /p unused=& echo after-input') -TimeoutSeconds 30 3>$null 6>$null
        }

        $result.StdOut | Should -Match 'after-input'
    }

    It 'Terminates the child when -TimeoutSeconds elapses' {
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return $env:ComSpec }

        $elapsed = Measure-Command {
            {
                InModuleScope -ModuleName 'Tamias' {
                    Invoke-ResticProcess -Arguments @('/c', 'ping -n 30 127.0.0.1 >nul') -TimeoutSeconds 2 3>$null 6>$null
                }
            } | Should -Throw -ExpectedMessage '*timed out after 2 seconds*'
        }

        $elapsed.TotalSeconds | Should -BeLessThan 15
    }

    It 'Hands each stdout line to -OutputLineHandler as it arrives, not only after exit' {
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return $env:ComSpec }

        # ~2 s pass between the two lines; if output were only delivered after exit, both
        # would reach the handler at practically the same moment
        $seen = New-Object System.Collections.ArrayList
        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ Seen = $seen } {
            param($Seen)
            $handler = { param($line) $null = $Seen.Add([PSCustomObject]@{ Line = $line.Trim(); At = [DateTime]::UtcNow }) }.GetNewClosure()
            Invoke-ResticProcess -Arguments @('/c', 'echo first& ping -n 3 127.0.0.1 >nul& echo second') -TimeoutSeconds 60 -OutputLineHandler $handler 3>$null 6>$null
        }

        @($seen | ForEach-Object { $_.Line }) | Should -Be @('first', 'second')
        ($seen[1].At - $seen[0].At).TotalSeconds | Should -BeGreaterThan 1
        $result.StdOut | Should -Match 'second'
    }

    It 'Disables a failing -OutputLineHandler with a warning instead of aborting the run' {
        Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return $env:ComSpec }

        $outcome = InModuleScope -ModuleName 'Tamias' {
            $result = Invoke-ResticProcess -Arguments @('/c', 'echo one& echo two') -TimeoutSeconds 60 -OutputLineHandler { throw 'display bug' } -WarningAction SilentlyContinue -WarningVariable handlerWarnings 6>$null
            [PSCustomObject]@{ Result = $result; Warnings = ($handlerWarnings | Out-String) }
        }

        $outcome.Result.ExitCode | Should -Be 0
        $outcome.Result.StdOut | Should -Match 'two'
        $outcome.Warnings | Should -Match 'disabled'
    }
}

