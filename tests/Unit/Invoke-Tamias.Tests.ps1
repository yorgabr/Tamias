<#
    .SYNOPSIS
    Unit testing specification suite for Tamias using Pester 5+.
#>

BeforeAll {
    # Import the manifest to load functions and environment state into isolation context
    Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '../../src/Tamias.psd1') -Force

    # Shared helper: build a SecureString in-memory for test invocations, without ever
    # touching disk or the real DPAPI-backed credential file flow
    function New-TestSecureString {
        param([string]$PlainText)
        return (ConvertTo-SecureString -String $PlainText -AsPlainText -Force)
    }
}

Describe 'Tamias Module Core Test Suite' {

    Context 'Version Verification' {
        It 'Returns the same version declared in the module manifest' {
            # Deliberately not a hardcoded version string: hardcoding would break this test
            # on every legitimate release bump. Instead this guards the invariant that
            # matters - Get-TamiasVersion and Tamias.psd1's ModuleVersion must never drift
            # apart, regardless of what the current version actually is.
            $manifestPath = Join-Path -Path $PSScriptRoot -ChildPath '../../src/Tamias.psd1'
            $expectedVersion = (Import-PowerShellDataFile -Path $manifestPath).ModuleVersion

            $versionOutput = Invoke-Tamias -Version
            $versionOutput | Should -Be $expectedVersion
        }
    }

    Context 'Help Parameter Set' {
        It 'Accepts -Help stand-alone without requiring -Action' {
            # Regression test: -Help previously shared ActionSet with a Mandatory -Action,
            # which made `tamias -Help` alone fail parameter binding
            Mock -ModuleName 'Tamias' -CommandName 'Get-Help' -MockWith { }
            { Invoke-Tamias -Help } | Should -Not -Throw
        }
    }

    Context 'Repository Validation' {
        It 'Throws when -Repository is missing for any action' {
            { Invoke-Tamias -Action 'snapshots' } | Should -Throw -ExpectedMessage '*Repository is required*'
        }
    }

    Context 'Password / PasswordFile Resolution' {
        It 'Throws when both -Password and -PasswordFile are supplied' {
            $secure = New-TestSecureString -PlainText 'Pass'
            { Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -Password $secure -PasswordFile 'C:\creds.xml' } |
                Should -Throw -ExpectedMessage '*mutually exclusive*'
        }

        It 'Throws a helpful error when -PasswordFile does not exist on disk' {
            { Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -PasswordFile 'C:\does-not-exist.xml' } |
                Should -Throw -ExpectedMessage '*was not found*'
        }

        It 'Throws when -PasswordFile does not contain a SecureString' {
            $tempFile = Join-Path -Path $TestDrive -ChildPath 'bad-cred.xml'
            'not a secure string' | Export-Clixml -Path $tempFile
            { Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -PasswordFile $tempFile } |
                Should -Throw -ExpectedMessage '*did not contain a SecureString*'
        }

        It 'Reads a valid -PasswordFile and forwards its decrypted value via environment only' {
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

            $tempFile = Join-Path -Path $TestDrive -ChildPath 'good-cred.xml'
            New-TestSecureString -PlainText 'FromFileSecret' | Export-Clixml -Path $tempFile

            Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -PasswordFile $tempFile

            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Environment['RESTIC_PASSWORD'] -eq 'FromFileSecret' -and ($Arguments -join ' ') -notmatch 'FromFileSecret'
            }
        }
    }

    Context 'Execution & Mocked System Integration' {
        BeforeEach {
            # Mock low-level system process execution engine to avoid real binary invocation.
            # Invoke-ResticProcess now returns a structured object (ExitCode/StdOut/StdErr)
            # rather than a bare exit code integer.
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

            $script:TestPassword = New-TestSecureString -PlainText 'Pass'
        }

        It 'Invokes Restic init correctly when action is init' {
            Invoke-Tamias -Action 'init' -Repository 'C:\TestRepo' -Password $script:TestPassword
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments -contains 'init' -and $Environment['RESTIC_REPOSITORY'] -eq 'C:\TestRepo'
            }
        }

        It 'Triggers incremental backup with correct source parameters' {
            Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword -Source 'C:\Data'
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments[0] -eq 'backup' -and $Arguments[1] -eq 'C:\Data'
            }
        }

        It 'Throws validation exception when backup lacks -Source parameter' {
            { Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword } |
                Should -Throw -ExpectedMessage '*Source is required*'
        }

        It 'Applies Grandfather-Father-Son retention parameters properly during gfs-prune with -Force' {
            Invoke-Tamias -Action 'gfs-prune' -Repository 'C:\TestRepo' -Password $script:TestPassword -KeepDaily 10 -KeepWeekly 5 -Force
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments -contains '--keep-daily' -and $Arguments -contains '10' -and $Arguments -contains '--prune'
            }
        }

        It 'Does not invoke Restic for gfs-prune when confirmation is declined via -WhatIf' {
            # -WhatIf causes ShouldProcess to return $false without prompting, exercising the
            # cancellation path without needing an interactive confirmation host
            Invoke-Tamias -Action 'gfs-prune' -Repository 'C:\TestRepo' -Password $script:TestPassword -WhatIf
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly
        }

        It 'Restores files to target folder using snapshot reference with -Force' {
            Invoke-Tamias -Action 'restore' -Repository 'C:\TestRepo' -Password $script:TestPassword -Target 'C:\RestoreFolder' -SnapshotId 'abc1234' -Force
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments[0] -eq 'restore' -and $Arguments[1] -eq 'abc1234' -and $Arguments[3] -eq 'C:\RestoreFolder'
            }
        }

        It 'Does not invoke Restic for restore when confirmation is declined via -WhatIf' {
            Invoke-Tamias -Action 'restore' -Repository 'C:\TestRepo' -Password $script:TestPassword -Target 'C:\RestoreFolder' -WhatIf
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly
        }

        It 'Throws validation exception when restore lacks -Target parameter' {
            { Invoke-Tamias -Action 'restore' -Repository 'C:\TestRepo' -Password $script:TestPassword -Force } |
                Should -Throw -ExpectedMessage '*Target is required*'
        }

        It 'Executes verify with the expected check arguments' {
            Invoke-Tamias -Action 'verify' -Repository 'C:\TestRepo' -Password $script:TestPassword
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments -contains 'check' -and $Arguments -contains '--read-data-subset=1/10'
            }
        }

        It 'Executes snapshots action' {
            Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -Password $script:TestPassword
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments -contains 'snapshots'
            }
        }

        It 'Never passes the password as a bare CLI argument (regression: credentials must travel via environment only)' {
            $secret = New-TestSecureString -PlainText 'SuperSecretValue'
            Invoke-Tamias -Action 'init' -Repository 'C:\TestRepo' -Password $secret
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                ($Arguments -join ' ') -notmatch 'SuperSecretValue' -and $Environment['RESTIC_PASSWORD'] -eq 'SuperSecretValue'
            }
        }
    }

    Context 'Failure Reporting' {
        It 'Writes a non-terminating error when Restic exits non-zero' {
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Fatal: some failure' }
            }
            Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

            $secure = New-TestSecureString -PlainText 'Pass'
            Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -Password $secure -ErrorAction SilentlyContinue -ErrorVariable capturedError
            $capturedError.Count | Should -BeGreaterThan 0
            $capturedError[0].Exception.Message | Should -Match 'failed with exit code 1'
        }
    }
}

Describe 'ConvertFrom-SecureStringToPlain' {
    It 'Round-trips a SecureString back to its original plain-text value' {
        $secure = ConvertTo-SecureString -String 'RoundTripMe' -AsPlainText -Force
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Secure = $secure } {
            param($Secure)
            ConvertFrom-SecureStringToPlain -SecureValue $Secure | Should -Be 'RoundTripMe'
        }
    }
}

Context 'DPAPI Credential Lifecycle (CLI)' {
    It 'Saves, validates, and removes a DPAPI credential file via CLI actions' {
        $credPath = Join-Path -Path $TestDrive -ChildPath 'sub\tamias-test.cred.xml'
        $secret = New-TestSecureString -PlainText 'VaultSecret123'

        $saved = Invoke-Tamias -Action 'cred-save' -PasswordFile $credPath -Password $secret -Force
        $saved.Saved | Should -BeTrue
        Test-Path -Path $credPath | Should -BeTrue

        $check = Invoke-Tamias -Action 'cred-test' -PasswordFile $credPath
        $check.Exists | Should -BeTrue
        $check.Valid | Should -BeTrue
        $check.Length | Should -Be 14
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

Context 'Fluent Builder Interface (New-Tamias)' {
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
}

Describe 'ConvertTo-Win32Argument' {
    # Expected values follow the CommandLineToArgvW rules restic (Go) uses to split its command line
    It 'Quotes <Raw> as <Expected>' -TestCases @(
        @{ Raw = 'backup'; Expected = 'backup' }
        @{ Raw = '--read-data-subset=1/10'; Expected = '--read-data-subset=1/10' }
        @{ Raw = 'C:\My Documents'; Expected = '"C:\My Documents"' }
        @{ Raw = 'C:\My Docs\'; Expected = '"C:\My Docs\\"' }
        @{ Raw = 'a"b'; Expected = '"a\"b"' }
        @{ Raw = 'a\"b'; Expected = '"a\\\"b"' }
        @{ Raw = ''; Expected = '""' }
        @{ Raw = '\\server\share\pasta com espaco\'; Expected = '"\\server\share\pasta com espaco\\"' }
    ) {
        param($Raw, $Expected)
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Raw = $Raw; Expected = $Expected } {
            param($Raw, $Expected)
            ConvertTo-Win32Argument -Value $Raw | Should -BeExactly $Expected
        }
    }
}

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
}
