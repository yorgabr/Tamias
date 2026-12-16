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

        It 'Returns a plain Major.Minor.Patch version string' {
            # Get-TamiasVersion now reads the manifest itself, so the equality above mostly guards
            # its path resolution; this guards the shape release tags (vX.Y.Z) depend on
            Invoke-Tamias -Version | Should -Match '^\d+\.\d+\.\d+$'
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

    Context 'Default Credential Fallback' {
        BeforeEach {
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
            }
            Mock -ModuleName 'Tamias' -CommandName 'Get-ResticBinary' -MockWith { return 'C:\Mock\restic.exe' }

            # Point the default credential path into TestDrive so the real
            # %LOCALAPPDATA%\Tamias\repo.cred.xml of the developer's machine is never read; a
            # unique folder per test keeps "file exists" and "file missing" cases independent
            $script:DefaultCredPath = Join-Path -Path $TestDrive -ChildPath ("default-{0}\repo.cred.xml" -f [Guid]::NewGuid().ToString('N'))
            Mock -ModuleName 'Tamias' -CommandName 'Get-DefaultTamiasCredentialPath' -MockWith { return $script:DefaultCredPath }
        }

        It 'Uses the default credential file for repository actions when no password is given' {
            $null = New-Item -Path (Split-Path -Parent $script:DefaultCredPath) -ItemType Directory -Force
            New-TestSecureString -PlainText 'DefaultSecret' | Export-Clixml -Path $script:DefaultCredPath

            Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo'

            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Environment['RESTIC_PASSWORD'] -eq 'DefaultSecret'
            }
        }

        It 'Leaves RESTIC_PASSWORD unset when no password is given and no default file exists' {
            Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo'

            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                -not $Environment.ContainsKey('RESTIC_PASSWORD')
            }
        }

        It 'Prefers an explicit -Password over the default credential file' {
            $null = New-Item -Path (Split-Path -Parent $script:DefaultCredPath) -ItemType Directory -Force
            New-TestSecureString -PlainText 'DefaultSecret' | Export-Clixml -Path $script:DefaultCredPath

            Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -Password (New-TestSecureString -PlainText 'ExplicitSecret')

            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Environment['RESTIC_PASSWORD'] -eq 'ExplicitSecret'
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

        It 'Runs restic with no time limit by default' {
            # A fixed limit killed long initial backups and prunes; 0 means unlimited
            Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword -Source 'C:\Data'
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $TimeoutSeconds -eq 0
            }
        }

        It 'Forwards -TimeoutSeconds to restic' {
            Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword -Source 'C:\Data' -TimeoutSeconds 7200
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $TimeoutSeconds -eq 7200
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

Describe 'Get-ResticBinary' {
    BeforeEach {
        # Redirect %LOCALAPPDATA% into TestDrive so no test ever touches the real per-user
        # restic install; a unique folder per test keeps cached/not-cached cases independent
        $script:OriginalLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path -Path $TestDrive -ChildPath ("lad-{0}" -f [Guid]::NewGuid().ToString('N'))
        $script:BinDir = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\bin'

        # Pretend restic is not on PATH (it may well be on a developer machine)
        Mock -ModuleName 'Tamias' -CommandName 'Get-Command' -ParameterFilter { $Name -eq 'restic.exe' } -MockWith { $null }
    }

    AfterEach {
        $env:LOCALAPPDATA = $script:OriginalLocalAppData
    }

    It 'Returns restic from PATH without downloading anything' {
        Mock -ModuleName 'Tamias' -CommandName 'Get-Command' -ParameterFilter { $Name -eq 'restic.exe' } -MockWith {
            [PSCustomObject]@{ Source = 'C:\Tools\restic.exe' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -MockWith { throw 'must not download' }

        InModuleScope -ModuleName 'Tamias' { Get-ResticBinary } | Should -Be 'C:\Tools\restic.exe'
        Should -Invoke -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -Times 0 -Exactly
    }

    It 'Returns the cached per-user binary without downloading again' {
        $null = New-Item -Path $script:BinDir -ItemType Directory -Force
        $cachedExe = Join-Path -Path $script:BinDir -ChildPath 'restic.exe'
        [System.IO.File]::WriteAllText($cachedExe, 'cached')
        Mock -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -MockWith { throw 'must not download' }

        InModuleScope -ModuleName 'Tamias' { Get-ResticBinary } | Should -Be $cachedExe
        Should -Invoke -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -Times 0 -Exactly
    }

    It 'Rejects and deletes a download whose SHA256 does not match the pinned checksum' {
        # Fake WebClient: "downloads" bytes that cannot match the pinned restic hash
        Mock -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -MockWith {
            $fake = [PSCustomObject]@{}
            $fake | Add-Member -MemberType ScriptMethod -Name 'DownloadFile' -Value {
                param($Address, $FileName)
                [System.IO.File]::WriteAllText($FileName, 'not a real restic archive')
            }
            $fake | Add-Member -MemberType ScriptMethod -Name 'Dispose' -Value { }
            $fake
        }

        { InModuleScope -ModuleName 'Tamias' { Get-ResticBinary } } | Should -Throw -ExpectedMessage '*integrity check failed*'

        Test-Path -LiteralPath (Join-Path -Path $script:BinDir -ChildPath 'restic.zip') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path -Path $script:BinDir -ChildPath 'restic.exe') | Should -BeFalse
    }
}

Describe 'Remove-StaleTamiasSecretTempFile' {
    BeforeEach {
        $script:SecretDir = Join-Path -Path $TestDrive -ChildPath ("secrets-{0}" -f [Guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $script:SecretDir -ItemType Directory -Force
    }

    It 'Removes only abandoned leftovers and keeps recent or unrelated files' {
        $old = Join-Path -Path $script:SecretDir -ChildPath '.tamias-old.secret.tmp'
        $recent = Join-Path -Path $script:SecretDir -ChildPath '.tamias-recent.secret.tmp'
        $unrelated = Join-Path -Path $script:SecretDir -ChildPath 'repo.cred.xml'
        foreach ($file in @($old, $recent, $unrelated)) {
            [System.IO.File]::WriteAllText($file, 'content')
        }
        # Only the old leftover is past the 2-hour default; an old file with another name must survive
        (Get-Item -LiteralPath $old).LastWriteTime = (Get-Date).AddHours(-3)
        (Get-Item -LiteralPath $unrelated).LastWriteTime = (Get-Date).AddDays(-30)

        $removed = InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $script:SecretDir } {
            param($Dir)
            Remove-StaleTamiasSecretTempFile -Directory $Dir
        }

        $removed | Should -Be 1
        Test-Path -LiteralPath $old | Should -BeFalse
        Test-Path -LiteralPath $recent | Should -BeTrue
        Test-Path -LiteralPath $unrelated | Should -BeTrue
    }

    It 'Returns 0 when the directory does not exist' {
        $missing = Join-Path -Path $TestDrive -ChildPath 'does-not-exist'
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $missing } {
            param($Dir)
            Remove-StaleTamiasSecretTempFile -Directory $Dir
        } | Should -Be 0
    }
}
