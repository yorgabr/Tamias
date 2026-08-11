<#
    .SYNOPSIS
    Unit testing specification suite for Tamias using Pester 5+.
#>

BeforeAll {
    # Import the manifest to load functions and environment state into isolation context
    Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '../../src/Tamias.psd1') -Force
}

Describe 'Tamias Module Core Test Suite' {

    Context 'Version Verification' {
        It 'Returns valid Semantic Version string on -Version invocation' {
            $ver = Invoke-Tamias -Version$ver | Should -Be '1.0.0'
        }
    }

    Context 'Execution & Mocked System Integration' {
        BeforeEach {
            # Mock low-level system process execution engine to avoid real binary invocation
            Mock Invoke-ResticProcess { return 0 } -ModuleName 'Tamias'
            Mock Get-ResticBinary { return 'C:\Mock\restic.exe' } -ModuleName 'Tamias'
        }

        It 'Invokes Restic init correctly when action is init' {
            Invoke-Tamias -Action 'init' -Repository 'C:\TestRepo' -Password 'Pass'
            Assert-MockCalled Invoke-ResticProcess -Times 1 -Exactly -Scope It -ModuleName 'Tamias' -ParameterFilter {
                $Arguments -contains 'init' -and$Environment['RESTIC_REPOSITORY'] -eq 'C:\TestRepo'
            }
        }

        It 'Triggers incremental backup with correct source parameters' {
            Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password 'Pass' -Source 'C:\Data'
            Assert-MockCalled Invoke-ResticProcess -Times 1 -Exactly -Scope It -ModuleName 'Tamias' -ParameterFilter {
                $Arguments[0] -eq 'backup' -and$Arguments[1] -eq 'C:\Data'
            }
        }

        It 'Throws validation exception when backup lacks -Source parameter' {
            { Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password 'Pass' } | Should -Throw '*Source is required*'
        }

        It 'Applies Grandfather-Father-Son retention parameters properly during gfs-prune' {
            Invoke-Tamias -Action 'gfs-prune' -Repository 'C:\TestRepo' -Password 'Pass' -KeepDaily 10 -KeepWeekly 5
            Assert-MockCalled Invoke-ResticProcess -Times 1 -Exactly -Scope It -ModuleName 'Tamias' -ParameterFilter {
                $Arguments -contains '--keep-daily' -and $Arguments -contains '10' -and$Arguments -contains '--prune'
            }
        }

        It 'Restores files to target folder using snapshot reference' {
            Invoke-Tamias -Action 'restore' -Repository 'C:\TestRepo' -Password 'Pass' -Target 'C:\RestoreFolder' -SnapshotId 'abc1234'
            Assert-MockCalled Invoke-ResticProcess -Times 1 -Exactly -Scope It -ModuleName 'Tamias' -ParameterFilter {
                $Arguments[0] -eq 'restore' -and $Arguments[1] -eq 'abc1234' -and$Arguments[3] -eq 'C:\RestoreFolder'
            }
        }
    }
}