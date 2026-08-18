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
