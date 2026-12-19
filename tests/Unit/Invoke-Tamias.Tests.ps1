<#
    .SYNOPSIS
    Unit testing specification suite for Tamias using Pester 5+.

    .DESCRIPTION
    Pester in a nutshell, for reading these tests:
      - Describe / Context group tests; It is one test; BeforeAll / BeforeEach run setup code.
      - Mock -ModuleName 'Tamias' -CommandName X replaces command X, but only for calls made
        from INSIDE the module, so a test can control what restic or Windows "answers".
      - Should -Invoke checks afterwards how a mock was called (-Times, -ParameterFilter).
      - InModuleScope runs a block inside the module, where the private helpers are visible.
      - TestDrive is a temporary folder Pester creates per test file and deletes afterwards;
        tests redirect %LOCALAPPDATA% into it so nothing real is ever touched.
      - -TestCases runs the same It once per hashtable, each passed in as parameters.
    Unit tests mock every external effect (restic, Task Scheduler, the network); real child
    processes and real DPAPI files are covered by tests\Integration.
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

# Invoke-Tamias as a user sees it: parameter validation, credential resolution, the restic
# arguments each action builds and how failures are reported. restic itself is mocked
# (Invoke-ResticProcess), so these tests check what Tamias ASKS restic to do.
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

        It 'Requests JSON output and live progress for backup, throttling restic status lines' {
            $savedFps = $env:RESTIC_PROGRESS_FPS
            try {
                $env:RESTIC_PROGRESS_FPS = $null
                Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword -Source 'C:\Data'
            } finally {
                $env:RESTIC_PROGRESS_FPS = $savedFps
            }
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments[-1] -eq '--json' -and $null -ne $OutputLineHandler -and $Environment['RESTIC_PROGRESS_FPS'] -eq '2'
            }
        }

        It 'Keeps a RESTIC_PROGRESS_FPS already set by the caller' {
            $savedFps = $env:RESTIC_PROGRESS_FPS
            try {
                $env:RESTIC_PROGRESS_FPS = '5'
                Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword -Source 'C:\Data'
            } finally {
                $env:RESTIC_PROGRESS_FPS = $savedFps
            }
            # Not overridden: restic inherits the caller's value from the parent environment
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                -not $Environment.ContainsKey('RESTIC_PROGRESS_FPS')
            }
        }

        It 'Requests JSON output and live progress for restore' {
            Invoke-Tamias -Action 'restore' -Repository 'C:\TestRepo' -Password $script:TestPassword -Target 'C:\RestoreFolder' -Force
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments[0] -eq 'restore' -and $Arguments[-1] -eq '--json' -and $null -ne $OutputLineHandler
            }
        }

        It 'Passes backup excludes unchanged as case-insensitive --iexclude' {
            # Backup excludes match native Windows paths, so no conversion happens here
            Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword -Source 'C:\Data' -Exclude 'C:\Data\cache', '*.tmp'
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments[1] -eq 'C:\Data' -and
                ($Arguments -join '|').Contains('|--iexclude|C:\Data\cache|--iexclude|*.tmp|') -and
                $Arguments[-1] -eq '--json'
            }
        }

        It 'Converts restore filters to snapshot paths as --iinclude/--iexclude' {
            Invoke-Tamias -Action 'restore' -Repository 'C:\TestRepo' -Password $script:TestPassword -Target 'C:\RestoreFolder' -SnapshotId 'abc1234' `
                -Include 'C:\Users\Public\report.docx' -Exclude 'C:\Users\Public\tmp\' -Force
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments[1] -eq 'abc1234' -and $Arguments[3] -eq 'C:\RestoreFolder' -and
                ($Arguments -join '|').Contains('|--iinclude|/C/Users/Public/report.docx|--iexclude|/C/Users/Public/tmp|') -and
                $Arguments[-1] -eq '--json'
            }
        }

        It 'Rejects -Include outside restore before running restic' {
            { Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword -Source 'C:\Data' -Include 'C:\Data\x' } |
                Should -Throw -ExpectedMessage '*Include is only supported for the restore action*'
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly
        }

        It 'Rejects -Exclude for actions that have no filters' {
            { Invoke-Tamias -Action 'verify' -Repository 'C:\TestRepo' -Password $script:TestPassword -Exclude '*.tmp' } |
                Should -Throw -ExpectedMessage '*Exclude is only supported for the backup, restore and schedule actions*'
        }

        It 'Returns snapshots as Tamias.Snapshot objects' {
            $script:SnapshotsJson = '[{"time":"2024-03-05T10:20:30.123456789-03:00","tree":"t1","paths":["C:\\Projects"],"hostname":"WS01","username":"WS01\\mvale","id":"aaaaaaaa11111111aaaaaaaa11111111aaaaaaaa11111111aaaaaaaa11111111","short_id":"aaaaaaaa"},{"time":"2024-03-06T10:20:30Z","tree":"t2","paths":["C:\\Projects","C:\\Data"],"hostname":"WS01","username":"WS01\\mvale","tags":["daily"],"id":"bbbbbbbb22222222bbbbbbbb22222222bbbbbbbb22222222bbbbbbbb22222222","short_id":"bbbbbbbb"}]'
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{ ExitCode = 0; StdOut = $script:SnapshotsJson; StdErr = '' }
            }

            $snapshots = @(Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -Password $script:TestPassword)

            $snapshots.Count | Should -Be 2
            $snapshots[0].PSObject.TypeNames | Should -Contain 'Tamias.Snapshot'
            $snapshots[0].Id | Should -Be 'aaaaaaaa'
            $snapshots[0].Time | Should -BeOfType [datetime]
            # 9 fractional digits from restic, truncated to the 7 .NET supports
            $snapshots[0].Time.ToUniversalTime().ToString('o') | Should -Be '2024-03-05T13:20:30.1234567Z'
            $snapshots[1].Paths | Should -Contain 'C:\Data'
            $snapshots[1].Tags | Should -Contain 'daily'
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments[0] -eq 'snapshots' -and $Arguments -contains '--json' -and $CaptureOnly
            }
        }

        It 'Returns no objects for a repository without snapshots' {
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{ ExitCode = 0; StdOut = '[]'; StdErr = '' }
            }
            @(Invoke-Tamias -Action 'snapshots' -Repository 'C:\TestRepo' -Password $script:TestPassword).Count | Should -Be 0
        }

        It 'Lists snapshot entries as Tamias.SnapshotEntry objects with Windows paths' {
            # restic 0.16 marks lines with struct_type; newer versions use message_type
            $script:LsOutput = @(
                '{"time":"2024-03-05T10:20:30Z","tree":"t","paths":["C:\\Projects"],"hostname":"WS01","id":"aaa","short_id":"aaa","struct_type":"snapshot"}'
                '{"name":"Projects","type":"dir","path":"/C/Projects","mtime":"2024-03-01T08:00:00.5-03:00","struct_type":"node"}'
                '{"name":"report.docx","type":"file","path":"/C/Projects/report.docx","size":2048,"mtime":"2024-03-02T09:30:00.123456789-03:00","struct_type":"node"}'
                '{"message_type":"node","name":"notes.txt","type":"file","path":"/C/Projects/notes.txt","size":10,"mtime":"2024-03-02T09:30:00Z"}'
            ) -join "`n"
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{ ExitCode = 0; StdOut = $script:LsOutput; StdErr = '' }
            }

            $entries = @(Invoke-Tamias -Action 'ls' -Repository 'C:\TestRepo' -Password $script:TestPassword)

            $entries.Count | Should -Be 3
            $entries[0].PSObject.TypeNames | Should -Contain 'Tamias.SnapshotEntry'
            $entries[0].Type | Should -Be 'dir'
            $entries[0].Path | Should -Be 'C:\Projects'
            $entries[0].Size | Should -BeNullOrEmpty
            $entries[1].Path | Should -Be 'C:\Projects\report.docx'
            $entries[1].SnapshotPath | Should -Be '/C/Projects/report.docx'
            $entries[1].Size | Should -Be 2048
            $entries[1].ModifiedTime | Should -BeOfType [datetime]
            $entries[2].Path | Should -Be 'C:\Projects\notes.txt'
        }

        It 'Passes ls -Path in snapshot form and -Recurse as --recursive' {
            Invoke-Tamias -Action 'ls' -Repository 'C:\TestRepo' -Password $script:TestPassword -SnapshotId 'abc1234' -Path 'C:\Users\Public' -Recurse
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
                $Arguments[0] -eq 'ls' -and $Arguments[1] -eq 'abc1234' -and $Arguments[2] -eq '/C/Users/Public' -and
                $Arguments -contains '--json' -and $Arguments -contains '--recursive' -and $CaptureOnly
            }
        }

        It 'Refuses an empty -Include instead of restoring the whole snapshot' {
            # e.g. -Include $wanted.Path where the Where-Object filter matched nothing
            $nothingSelected = @()
            { Invoke-Tamias -Action 'restore' -Repository 'C:\TestRepo' -Password $script:TestPassword -Target 'C:\RestoreFolder' -Include $nothingSelected -Force } |
                Should -Throw -ExpectedMessage '*Include was given but is empty*'
            { Invoke-Tamias -Action 'restore' -Repository 'C:\TestRepo' -Password $script:TestPassword -Target 'C:\RestoreFolder' -Include $null -Force } |
                Should -Throw -ExpectedMessage '*Include was given but is empty*'
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly
        }

        It 'Rejects -Path and -Recurse outside ls' {
            { Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $script:TestPassword -Source 'C:\Data' -Path 'C:\Data' } |
                Should -Throw -ExpectedMessage '*Path and -Recurse are only supported for the ls action*'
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

        It 'Reports a saved but incomplete backup (exit code 3 with a summary) as a warning, not an error' {
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{
                    ExitCode = 3
                    StdOut   = '{"message_type":"error","error":{"message":"access denied"},"during":"archival","item":"C:\\Data\\open.pst"}' + "`n" +
                               '{"message_type":"summary","files_new":1,"files_changed":0,"files_unmodified":5,"data_added":10,"total_duration":1.5,"snapshot_id":"0123456789abcdef0123"}'
                    StdErr   = ''
                }
            }

            $secure = New-TestSecureString -PlainText 'Pass'
            $output = Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $secure -Source 'C:\Data' -ErrorVariable capturedError 3>&1 6>$null
            $warnings = @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | ForEach-Object { $_.Message })
            $result = @($output | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })[-1]

            $capturedError.Count | Should -Be 0
            $result.ExitCode | Should -Be 3
            $result.Incomplete | Should -BeTrue
            $result.SnapshotId | Should -Be '0123456789abcdef0123'
            ($warnings -join ' ') | Should -Match 'Snapshot 01234567 was saved.*incomplete'
        }

        It 'Still reports exit code 3 as a failure when no snapshot was saved' {
            Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -MockWith {
                [PSCustomObject]@{ ExitCode = 3; StdOut = ''; StdErr = 'Fatal: unable to save snapshot' }
            }

            $secure = New-TestSecureString -PlainText 'Pass'
            $result = Invoke-Tamias -Action 'backup' -Repository 'C:\TestRepo' -Password $secure -Source 'C:\Data' -ErrorAction SilentlyContinue -ErrorVariable capturedError 6>$null
            $capturedError[0].Exception.Message | Should -Match 'failed with exit code 3'
            $result.PSObject.Properties['Incomplete'] | Should -BeNullOrEmpty
        }
    }
}

# The one place a SecureString becomes plain text (for restic's environment).
Describe 'ConvertFrom-SecureStringToPlain' {
    It 'Round-trips a SecureString back to its original plain-text value' {
        $secure = ConvertTo-SecureString -String 'RoundTripMe' -AsPlainText -Force
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Secure = $secure } {
            param($Secure)
            ConvertFrom-SecureStringToPlain -SecureValue $Secure | Should -Be 'RoundTripMe'
        }
    }
}

# Command-line quoting: each case is a value restic must receive back exactly as written.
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

# Finding or downloading restic. No real download happens: WebClient and the hash check are
# mocked, and %LOCALAPPDATA% points into TestDrive so the real per-user install is never touched.
Describe 'Get-ResticBinary' {
    BeforeEach {
        # Redirect %LOCALAPPDATA% into TestDrive so no test ever touches the real per-user
        # restic install; a unique folder per test keeps cached/not-cached cases independent
        $script:OriginalLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path -Path $TestDrive -ChildPath ("lad-{0}" -f [Guid]::NewGuid().ToString('N'))
        $script:BinRoot = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\bin'
        $script:PinnedVersion = InModuleScope -ModuleName 'Tamias' { $script:TamiasResticVersion }
        $script:PinnedHash = InModuleScope -ModuleName 'Tamias' { $script:TamiasResticSha256 }
        $script:BinDir = Join-Path -Path $script:BinRoot -ChildPath $script:PinnedVersion

        # Pretend restic is not on PATH (it may well be on a developer machine)
        Mock -ModuleName 'Tamias' -CommandName 'Get-Command' -ParameterFilter { $Name -eq 'restic.exe' } -MockWith { $null }
    }

    AfterEach {
        $env:LOCALAPPDATA = $script:OriginalLocalAppData
    }

    It 'Pins a plain version together with a full SHA256' {
        $script:PinnedVersion | Should -Match '^\d+\.\d+\.\d+$'
        $script:PinnedHash | Should -Match '^[0-9A-F]{64}$'
    }

    It 'Returns restic from PATH without downloading anything' {
        Mock -ModuleName 'Tamias' -CommandName 'Get-Command' -ParameterFilter { $Name -eq 'restic.exe' } -MockWith {
            [PSCustomObject]@{ Source = 'C:\Tools\restic.exe' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -MockWith { throw 'must not download' }

        InModuleScope -ModuleName 'Tamias' { Get-ResticBinary } | Should -Be 'C:\Tools\restic.exe'
        Should -Invoke -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -Times 0 -Exactly
    }

    It 'Returns the cached binary of the pinned version without downloading again' {
        $null = New-Item -Path $script:BinDir -ItemType Directory -Force
        $cachedExe = Join-Path -Path $script:BinDir -ChildPath 'restic.exe'
        [System.IO.File]::WriteAllText($cachedExe, 'cached')
        Mock -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -MockWith { throw 'must not download' }

        InModuleScope -ModuleName 'Tamias' { Get-ResticBinary } | Should -Be $cachedExe
        Should -Invoke -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -Times 0 -Exactly
    }

    It 'Installs the pinned version over an older cached one and removes the old binaries' {
        # Binaries left by older Tamias versions: the pre-versioned layout and an older pin
        $null = New-Item -Path (Join-Path -Path $script:BinRoot -ChildPath '0.16.4') -ItemType Directory -Force
        [System.IO.File]::WriteAllText((Join-Path -Path $script:BinRoot -ChildPath 'restic.exe'), 'legacy')
        [System.IO.File]::WriteAllText((Join-Path -Path $script:BinRoot -ChildPath '0.16.4\restic.exe'), 'old pin')

        # Fake WebClient: "downloads" a real zip laid out like a restic release archive
        Mock -ModuleName 'Tamias' -CommandName 'New-Object' -ParameterFilter { $TypeName -eq 'System.Net.WebClient' } -MockWith {
            $fake = [PSCustomObject]@{}
            $fake | Add-Member -MemberType ScriptMethod -Name 'DownloadFile' -Value {
                param($Address, $FileName)
                Add-Type -AssemblyName 'System.IO.Compression'
                Add-Type -AssemblyName 'System.IO.Compression.FileSystem'
                $zip = [System.IO.Compression.ZipFile]::Open($FileName, [System.IO.Compression.ZipArchiveMode]::Create)
                try {
                    $entry = $zip.CreateEntry('restic_9.9.9_windows_amd64.exe')
                    $writer = New-Object System.IO.StreamWriter($entry.Open())
                    try { $writer.Write('new restic') } finally { $writer.Dispose() }
                } finally {
                    $zip.Dispose()
                }
            }
            $fake | Add-Member -MemberType ScriptMethod -Name 'Dispose' -Value { }
            $fake
        }
        # The fake archive cannot match the real pinned hash, so the hash check is satisfied here;
        # the mismatch path has its own test below
        Mock -ModuleName 'Tamias' -CommandName 'Get-FileHash' -MockWith {
            [PSCustomObject]@{ Hash = $script:PinnedHash }
        }

        $exe = InModuleScope -ModuleName 'Tamias' { Get-ResticBinary }

        $exe | Should -Be (Join-Path -Path $script:BinDir -ChildPath 'restic.exe')
        [System.IO.File]::ReadAllText($exe) | Should -Be 'new restic'
        Test-Path -LiteralPath (Join-Path -Path $script:BinDir -ChildPath 'restic.zip') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path -Path $script:BinRoot -ChildPath 'restic.exe') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path -Path $script:BinRoot -ChildPath '0.16.4') | Should -BeFalse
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

# Clean-up of plain-text password files left behind by an interrupted cred-rotate.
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

# Human-readable sizes; the patterns accept ',' or '.' because the output follows the culture.
Describe 'Format-TamiasByteSize' {
    # The decimal separator follows the current culture (e.g. '1,5' under pt-BR)
    It 'Formats <Bytes> bytes as <Pattern>' -TestCases @(
        @{ Bytes = 512; Pattern = '^512 B$' }
        @{ Bytes = 1536; Pattern = '^1[.,]5 KiB$' }
        @{ Bytes = 1073741824; Pattern = '^1[.,]0 GiB$' }
    ) {
        param($Bytes, $Pattern)
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Bytes = $Bytes } {
            param($Bytes)
            Format-TamiasByteSize -Bytes $Bytes
        } | Should -Match $Pattern
    }
}

# Rendering restic's --json lines: progress bar, warnings and the one-line summary.
Describe 'Write-TamiasResticJsonLine' {
    BeforeEach {
        Mock -ModuleName 'Tamias' -CommandName 'Write-Progress' -MockWith { }
        Mock -ModuleName 'Tamias' -CommandName 'Write-Host' -MockWith { }
        Mock -ModuleName 'Tamias' -CommandName 'Write-Warning' -MockWith { }

        # Calls the private presenter with one restic --json line
        function Invoke-JsonLine {
            param([string]$Line, [string]$Activity = 'Tamias backup')
            InModuleScope -ModuleName 'Tamias' -Parameters @{ Line = $Line; Activity = $Activity } {
                param($Line, $Activity)
                Write-TamiasResticJsonLine -Line $Line -Activity $Activity
            }
        }
    }

    It 'Turns a backup status line into a progress update' {
        Invoke-JsonLine -Line '{"message_type":"status","seconds_elapsed":5,"seconds_remaining":15,"percent_done":0.4231,"total_files":200,"files_done":80,"total_bytes":2147483648,"bytes_done":908066816,"error_count":0,"current_files":["C:\\Data\\big.iso"]}'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Progress' -Times 1 -Exactly -ParameterFilter {
            $PercentComplete -eq 42 -and $SecondsRemaining -eq 15 -and $Status -like '*80 of 200 files*' -and $CurrentOperation -eq 'C:\Data\big.iso'
        }
    }

    It 'Turns a restore status line into a progress update' {
        Invoke-JsonLine -Activity 'Tamias restore' -Line '{"message_type":"status","seconds_elapsed":3,"percent_done":0.5,"total_files":10,"files_restored":5,"total_bytes":2048,"bytes_restored":1024}'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Progress' -Times 1 -Exactly -ParameterFilter {
            $Activity -eq 'Tamias restore' -and $PercentComplete -eq 50 -and $Status -like '*5 of 10 files*'
        }
    }

    It 'Reports a scanning state while totals are still unknown' {
        Invoke-JsonLine -Line '{"message_type":"status","seconds_elapsed":1,"percent_done":0,"total_files":0,"files_done":0,"total_bytes":0,"bytes_done":0}'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Progress' -Times 1 -Exactly -ParameterFilter {
            $Status -eq 'Scanning...' -and $PercentComplete -eq 0
        }
    }

    It 'Shows the backup summary as one line with a short snapshot id' {
        Invoke-JsonLine -Line '{"message_type":"summary","files_new":3,"files_changed":1,"files_unmodified":96,"dirs_new":0,"dirs_changed":1,"dirs_unmodified":9,"data_blobs":4,"tree_blobs":2,"data_added":1048576,"total_files_processed":100,"total_bytes_processed":5242880,"total_duration":12.5,"snapshot_id":"abcdef1234567890abcdef1234567890"}'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Host' -Times 1 -Exactly -ParameterFilter {
            "$Object" -like '*Snapshot abcdef12 saved: 3 new, 1 changed, 96 unchanged files*'
        }
    }

    It 'Shows the restore summary as one line' {
        Invoke-JsonLine -Activity 'Tamias restore' -Line '{"message_type":"summary","seconds_elapsed":7,"total_files":12,"files_restored":12,"total_bytes":4096,"bytes_restored":4096}'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Host' -Times 1 -Exactly -ParameterFilter {
            "$Object" -like '*Restored 12 of 12 files*'
        }
    }

    It 'Raises restic error messages as warnings immediately' {
        Invoke-JsonLine -Line '{"message_type":"error","error":"access denied","during":"archival","item":"C:\\Locked\\file.db"}'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Warning' -Times 1 -Exactly -ParameterFilter {
            $Message -like '*access denied*archival*Locked*file.db*'
        }
    }

    It 'Understands an error serialized as an object' {
        Invoke-JsonLine -Line '{"message_type":"error","error":{"message":"file vanished"},"during":"scan","item":"C:\\Temp\\x"}'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Warning' -Times 1 -Exactly -ParameterFilter {
            $Message -like '*file vanished*'
        }
    }

    It 'Passes non-JSON lines through unchanged' {
        Invoke-JsonLine -Line 'plain text from restic'

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Host' -Times 1 -Exactly -ParameterFilter {
            "$Object" -eq 'plain text from restic'
        }
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Write-Progress' -Times 0 -Exactly
    }
}

# Windows paths -> restic's snapshot form ('/C/...'), used by restore filters and ls.
Describe 'ConvertTo-ResticSnapshotPattern' {
    # restic stores 'C:\Users\x' as '/C/Users/x' inside snapshots; restore filters must use that form
    It 'Converts <Pattern> to <Expected>' -TestCases @(
        @{ Pattern = 'C:\Users\Public\Docs\report.docx'; Expected = '/C/Users/Public/Docs/report.docx' }
        @{ Pattern = 'c:/Users/Public/'; Expected = '/C/Users/Public' }
        @{ Pattern = 'C:\Users\*\Documents'; Expected = '/C/Users/*/Documents' }
        @{ Pattern = 'D:\'; Expected = '/D' }
        @{ Pattern = 'D:'; Expected = '/D' }
        @{ Pattern = '/C/Users/Public'; Expected = '/C/Users/Public' }
        @{ Pattern = '*.docx'; Expected = '*.docx' }
        @{ Pattern = 'docs\*.txt'; Expected = 'docs/*.txt' }
    ) {
        param($Pattern, $Expected)
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Pattern = $Pattern } {
            param($Pattern)
            ConvertTo-ResticSnapshotPattern -Pattern $Pattern
        } | Should -BeExactly $Expected
    }
}

# The reverse conversion, and the round trip that lets an ls Path feed restore -Include.
Describe 'ConvertFrom-ResticSnapshotPath' {
    It 'Converts <SnapshotPath> to <Expected>' -TestCases @(
        @{ SnapshotPath = '/C/Users/Public/report.docx'; Expected = 'C:\Users\Public\report.docx' }
        @{ SnapshotPath = '/c/Users'; Expected = 'C:\Users' }
        @{ SnapshotPath = '/D'; Expected = 'D:\' }
        @{ SnapshotPath = '/home/user/file'; Expected = '/home/user/file' }
        @{ SnapshotPath = '/'; Expected = '/' }
    ) {
        param($SnapshotPath, $Expected)
        InModuleScope -ModuleName 'Tamias' -Parameters @{ SnapshotPath = $SnapshotPath } {
            param($SnapshotPath)
            ConvertFrom-ResticSnapshotPath -Path $SnapshotPath
        } | Should -BeExactly $Expected
    }

    It 'Round-trips with ConvertTo-ResticSnapshotPattern, so an ls Path works as restore -Include' {
        InModuleScope -ModuleName 'Tamias' {
            ConvertTo-ResticSnapshotPattern -Pattern (ConvertFrom-ResticSnapshotPath -Path '/C/Projects/a b/report.docx')
        } | Should -BeExactly '/C/Projects/a b/report.docx'
    }
}

# Finding the summary that proves a backup saved a snapshot (incomplete vs failed).
Describe 'Get-ResticBackupSummary' {
    It 'Finds the summary among status lines, other JSON and plain text' {
        $stdout = "plain text`n" + '{"message_type":"status","percent_done":0.5}' + "`n" + '{"message_type":"summary","snapshot_id":"abc123"}'
        $summary = InModuleScope -ModuleName 'Tamias' -Parameters @{ Text = $stdout } {
            param($Text)
            Get-ResticBackupSummary -StdOut $Text
        }
        $summary.snapshot_id | Should -Be 'abc123'
    }

    It 'Returns nothing without a summary that names a snapshot' -TestCases @(
        @{ Text = '' }
        @{ Text = '{"message_type":"status","percent_done":1}' }
        @{ Text = '{"message_type":"summary","files_restored":3}' }
        @{ Text = '{ broken json' }
    ) {
        param($Text)
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Text = $Text } {
            param($Text)
            Get-ResticBackupSummary -StdOut $Text
        } | Should -BeNullOrEmpty
    }
}

# restic's nanosecond timestamps, which .NET cannot parse as they are.
Describe 'ConvertFrom-ResticTimestamp' {
    It 'Parses nanosecond timestamps by truncating to .NET precision' {
        InModuleScope -ModuleName 'Tamias' {
            (ConvertFrom-ResticTimestamp -Value '2024-03-05T10:20:30.123456789-03:00').ToUniversalTime().ToString('o')
        } | Should -Be '2024-03-05T13:20:30.1234567Z'
    }

    It 'Returns $null for <Value>' -TestCases @(
        @{ Value = '' }
        @{ Value = 'not a date' }
    ) {
        param($Value)
        InModuleScope -ModuleName 'Tamias' -Parameters @{ Value = $Value } {
            param($Value)
            ConvertFrom-ResticTimestamp -Value $Value
        } | Should -BeNullOrEmpty
    }
}

# The generated job script: it must parse, embed every value as an exact literal (no
# injection) and use the encoding Windows PowerShell 5.1 needs.
Describe 'New-TamiasJobScript' {
    BeforeEach {
        $script:JobDir = Join-Path -Path $TestDrive -ChildPath ("jobs-{0}" -f [Guid]::NewGuid().ToString('N'))
        $script:LogDir = Join-Path -Path $TestDrive -ChildPath 'logs'
    }

    It 'Writes a script that parses cleanly and embeds hostile values as exact literals' {
        # Apostrophe, variable syntax, subexpression and a placeholder name: none may be expanded
        $repo = 'D:\Repo of O''Brien $env:USERNAME $(Get-Date) __PRUNE__'
        $source = 'C:\Data\it''s'
        $scriptPath = InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $script:JobDir; Logs = $script:LogDir; Repo = $repo; Src = $source } {
            param($Dir, $Logs, $Repo, $Src)
            New-TamiasJobScript -JobName 'Nightly' -Repository $Repo -Source @($Src, 'C:\Other') -Exclude @('*.tmp') -PasswordFile 'C:\Cred\repo.cred.xml' -JobDirectory $Dir -LogDirectory $Logs
        }

        $scriptPath | Should -Be (Join-Path -Path $script:JobDir -ChildPath 'Nightly.ps1')
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty

        $call = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-Tamias'
            }, $true) | Select-Object -First 1
        $call | Should -Not -BeNullOrEmpty
        $elements = @($call.CommandElements)
        $repoArgument = $null
        for ($i = 0; $i -lt $elements.Count - 1; $i++) {
            if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq 'Repository') {
                $repoArgument = $elements[$i + 1]
            }
        }
        $repoArgument | Should -BeOfType ([System.Management.Automation.Language.StringConstantExpressionAst])
        $repoArgument.Value | Should -BeExactly $repo

        $content = [System.IO.File]::ReadAllText($scriptPath)
        $content | Should -Match ([regex]::Escape("'C:\Data\it''s', 'C:\Other'"))
        $content | Should -Match ([regex]::Escape("-Exclude @('*.tmp')"))
        $content | Should -Not -Match 'gfs-prune'
        # Task Scheduler sees 2 for a saved but incomplete snapshot, 1 for a failure
        $content | Should -Match 'exit 2'
        $content | Should -Match '-not \$backup\.Incomplete'
        $content | Should -Not -Match 'TimeoutSeconds'
        # Each job logs to its own folder, so rotating its logs never touches another job's
        $content | Should -Match ([regex]::Escape((Join-Path -Path $script:LogDir -ChildPath 'Nightly')))
    }

    It 'Writes UTF-8 with a BOM and CRLF line endings for Windows PowerShell 5.1' {
        $scriptPath = InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $script:JobDir; Logs = $script:LogDir } {
            param($Dir, $Logs)
            New-TamiasJobScript -JobName 'Nightly' -Repository 'D:\Repo' -Source 'C:\Data' -PasswordFile 'C:\Cred\repo.cred.xml' -JobDirectory $Dir -LogDirectory $Logs
        }
        $bytes = [System.IO.File]::ReadAllBytes($scriptPath)
        $bytes[0..2] | Should -Be @(0xEF, 0xBB, 0xBF)
        $text = [System.IO.File]::ReadAllText($scriptPath)
        ($text -replace "`r`n", '') | Should -Not -Match "`n"
    }

    It 'Adds a forced gfs-prune and the timeout when requested' {
        $scriptPath = InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $script:JobDir; Logs = $script:LogDir } {
            param($Dir, $Logs)
            New-TamiasJobScript -JobName 'Nightly' -Repository 'D:\Repo' -Source 'C:\Data' -PasswordFile 'C:\Cred\repo.cred.xml' -PruneAfterBackup -KeepDaily 3 -KeepWeekly 2 -KeepMonthly 6 -KeepYearly 5 -TimeoutSeconds 7200 -JobDirectory $Dir -LogDirectory $Logs
        }
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty

        $content = [System.IO.File]::ReadAllText($scriptPath)
        $content | Should -Match '-Action gfs-prune .*-KeepDaily 3 -KeepWeekly 2 -KeepMonthly 6 -KeepYearly 5 -TimeoutSeconds 7200 -Force'
        $content | Should -Match '-Action backup .*-TimeoutSeconds 7200'
    }

    It 'Rejects job names that are unsafe as file and task names' -TestCases @(
        @{ Name = '..\evil' }
        @{ Name = 'a;b' }
        @{ Name = ' padded ' }
    ) {
        param($Name)
        {
            InModuleScope -ModuleName 'Tamias' -Parameters @{ Name = $Name; Dir = $script:JobDir } {
                param($Name, $Dir)
                New-TamiasJobScript -JobName $Name -Repository 'D:\Repo' -Source 'C:\Data' -PasswordFile 'C:\c.xml' -JobDirectory $Dir
            }
        } | Should -Throw
    }
}

# The task definition handed to Task Scheduler. Register-ScheduledTask is mocked, so no real
# task is created; the task objects themselves are built by the real New-ScheduledTask* cmdlets.
Describe 'Register-TamiasScheduledJob' {
    BeforeEach {
        Mock -ModuleName 'Tamias' -CommandName 'Register-ScheduledTask' -MockWith { [PSCustomObject]@{ TaskName = $TaskName } }
    }

    It 'Registers a daily, interactive, limited task for the current user without a time limit' {
        InModuleScope -ModuleName 'Tamias' {
            $null = Register-TamiasScheduledJob -JobName 'Nightly' -ScriptPath 'C:\Jobs\Nightly.ps1' -At ([datetime]'2026-01-01 21:30')
        }

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Register-ScheduledTask' -Times 1 -Exactly -ParameterFilter {
            # Enum-valued CIM properties may surface as names or numbers depending on the host
            $TaskName -eq 'Tamias - Nightly' -and
            $TaskPath -eq '\' -and
            $Force -and
            @('Interactive', '3') -contains [string]$Principal.LogonType -and
            @('Limited', '0') -contains [string]$Principal.RunLevel -and
            $Principal.UserId -eq [System.Security.Principal.WindowsIdentity]::GetCurrent().Name -and
            $Trigger[0].CimClass.CimClassName -eq 'MSFT_TaskDailyTrigger' -and
            $Settings.ExecutionTimeLimit -eq 'PT0S' -and
            $Settings.StartWhenAvailable -and
            $Action[0].Execute -like '*\System32\WindowsPowerShell\v1.0\powershell.exe' -and
            $Action[0].Arguments -eq '-NoProfile -NonInteractive -WindowStyle Hidden -File "C:\Jobs\Nightly.ps1"'
        }
    }

    It 'Uses a weekly trigger when days of the week are given' {
        InModuleScope -ModuleName 'Tamias' {
            $null = Register-TamiasScheduledJob -JobName 'Weekly' -ScriptPath 'C:\Jobs\Weekly.ps1' -At ([datetime]'2026-01-01 08:00') -DaysOfWeek @('Monday', 'Thursday')
        }

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Register-ScheduledTask' -Times 1 -Exactly -ParameterFilter {
            $Trigger[0].CimClass.CimClassName -eq 'MSFT_TaskWeeklyTrigger'
        }
    }
}

# Reading a job's settings back from its script - without ever running the script.
Describe 'Get-TamiasJobDefinition' {
    BeforeEach {
        $script:JobDir = Join-Path -Path $TestDrive -ChildPath ("jobs-{0}" -f [Guid]::NewGuid().ToString('N'))
    }

    It 'Reads back exactly what the job script was generated with' {
        $repo = 'D:\Repo of O''Brien $env:USERNAME'
        $definition = InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $script:JobDir; Repo = $repo } {
            param($Dir, $Repo)
            $null = New-TamiasJobScript -JobName 'Nightly' -Repository $Repo -Source @('C:\Data', 'C:\It''s') -Exclude @('*.tmp') -PasswordFile 'C:\Cred\repo.cred.xml' -PruneAfterBackup -KeepDaily 3 -KeepWeekly 2 -KeepMonthly 6 -KeepYearly 5 -TimeoutSeconds 7200 -JobDirectory $Dir
            Get-TamiasJobDefinition -JobName 'Nightly' -JobDirectory $Dir
        }

        $definition.PSObject.TypeNames | Should -Contain 'Tamias.JobDefinition'
        $definition.Repository | Should -BeExactly $repo
        $definition.PasswordFile | Should -Be 'C:\Cred\repo.cred.xml'
        (@($definition.Source) -join '|') | Should -Be "C:\Data|C:\It's"
        (@($definition.Exclude) -join '|') | Should -Be '*.tmp'
        $definition.TimeoutSeconds | Should -Be 7200
        $definition.Prune | Should -BeTrue
        $definition.KeepDaily | Should -Be 3
        $definition.KeepYearly | Should -Be 5
    }

    It 'Reports a job without prune, excludes or timeout as such' {
        $definition = InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $script:JobDir } {
            param($Dir)
            $null = New-TamiasJobScript -JobName 'Plain' -Repository 'D:\Repo' -Source 'C:\Data' -PasswordFile 'C:\c.xml' -JobDirectory $Dir
            Get-TamiasJobDefinition -JobName 'Plain' -JobDirectory $Dir
        }

        $definition.Prune | Should -BeFalse
        # An empty list may come back as nothing at all
        @($definition.Exclude | Where-Object { $_ }).Count | Should -Be 0
        $definition.TimeoutSeconds | Should -Be 0
        $definition.KeepDaily | Should -BeNullOrEmpty
    }

    It 'Fails clearly for a missing job' {
        {
            InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $script:JobDir } {
                param($Dir)
                Get-TamiasJobDefinition -JobName 'Missing' -JobDirectory $Dir
            }
        } | Should -Throw -ExpectedMessage "*'Missing' was not found*"
    }

    It 'Never runs code from an edited job script' -TestCases @(
        @{ Body = 'Invoke-Tamias -Action backup -Repository (New-Item -Path $env:TEMP\pwned.txt) -Source C:\Data -PasswordFile C:\c.xml'; Message = '*non-literal*' }
        @{ Body = 'Write-Host hello'; Message = '*does not contain a Tamias backup call*' }
        @{ Body = 'Invoke-Tamias -Action backup -Repository ('; Message = '*cannot be parsed*' }
    ) {
        param($Body, $Message)
        $null = New-Item -Path $script:JobDir -ItemType Directory -Force
        [System.IO.File]::WriteAllText((Join-Path -Path $script:JobDir -ChildPath 'Edited.ps1'), $Body)

        {
            InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $script:JobDir } {
                param($Dir)
                Get-TamiasJobDefinition -JobName 'Edited' -JobDirectory $Dir
            }
        } | Should -Throw -ExpectedMessage $Message
        Test-Path -LiteralPath (Join-Path -Path $env:TEMP -ChildPath 'pwned.txt') | Should -BeFalse
    }
}

# Which snapshots belong to a job: same sources, same computer.
Describe 'Select-TamiasJobSnapshot' {
    It 'Keeps only snapshots of the same sources taken on this computer, newest first' {
        $here = [System.Net.Dns]::GetHostName()
        $snapshots = @(
            [PSCustomObject]@{ Id = 'old'; Time = [datetime]'2026-12-01'; Hostname = $here; Paths = @('C:\Data', 'C:\Projects') }
            [PSCustomObject]@{ Id = 'new'; Time = [datetime]'2026-12-10'; Hostname = $here.ToLowerInvariant(); Paths = @('c:\projects\', 'C:\DATA') }
            [PSCustomObject]@{ Id = 'otherhost'; Time = [datetime]'2026-12-11'; Hostname = 'SOMEWHERE-ELSE'; Paths = @('C:\Data', 'C:\Projects') }
            [PSCustomObject]@{ Id = 'otherjob'; Time = [datetime]'2026-12-12'; Hostname = $here; Paths = @('C:\Data') }
        )
        $definition = [PSCustomObject]@{ Source = @('C:\Projects', 'C:\Data') }

        $selected = InModuleScope -ModuleName 'Tamias' -Parameters @{ Snaps = $snapshots; Def = $definition } {
            param($Snaps, $Def)
            @(Select-TamiasJobSnapshot -Snapshot $Snaps -Definition $Def)
        }

        (@($selected | ForEach-Object { $_.Id }) -join ',') | Should -Be 'new,old'
    }
}

# -JobName on repository actions: settings come from the job, and 'latest' means the job's
# newest snapshot on this computer.
Describe 'Repository actions with -JobName' {
    BeforeEach {
        $script:Here = [System.Net.Dns]::GetHostName()
        $script:JobSnapshotsJson = (@(
                '{"time":"2026-12-01T21:00:00Z","paths":["C:\\Data"],"hostname":"' + $script:Here + '","id":"' + ('1' * 64) + '","short_id":"11111111"}'
                '{"time":"2026-12-10T21:00:00Z","paths":["C:\\Data"],"hostname":"' + $script:Here + '","id":"' + ('2' * 64) + '","short_id":"22222222"}'
                '{"time":"2026-12-15T21:00:00Z","paths":["C:\\Data"],"hostname":"OTHER-PC","id":"' + ('3' * 64) + '","short_id":"33333333"}'
                '{"time":"2026-12-16T21:00:00Z","paths":["C:\\Other"],"hostname":"' + $script:Here + '","id":"' + ('4' * 64) + '","short_id":"44444444"}'
            ) -join ',')
        $script:JobSnapshotsJson = '[' + $script:JobSnapshotsJson + ']'

        Mock -ModuleName 'Tamias' -CommandName 'Get-TamiasJobDefinition' -MockWith {
            [PSCustomObject]@{
                PSTypeName = 'Tamias.JobDefinition'; Name = $JobName; Repository = 'D:\JobRepo'; PasswordFile = 'C:\Cred\job.cred.xml'
                Source = [string[]]@('C:\Data'); Exclude = [string[]]@('*.tmp'); TimeoutSeconds = 3600
                Prune = $true; KeepDaily = 3; KeepWeekly = 2; KeepMonthly = 6; KeepYearly = 5; ScriptPath = 'C:\jobs\x.ps1'
            }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Read-TamiasCredentialFile' -MockWith { New-TestSecureString -PlainText 'JobPass' }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'snapshots' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = $script:JobSnapshotsJson; StdErr = '' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -ne 'snapshots' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
    }

    It 'Restores the newest snapshot of the job on this computer, from the job repository' {
        $null = Invoke-Tamias -Action 'restore' -JobName 'Nightly' -Target 'D:\Restored' -Force 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Read-TamiasCredentialFile' -Times 1 -Exactly -ParameterFilter { $Path -eq 'C:\Cred\job.cred.xml' }
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $Arguments[0] -eq 'restore' -and $Arguments[1] -eq ('2' * 64) -and
            $Environment['RESTIC_REPOSITORY'] -eq 'D:\JobRepo' -and $Environment['RESTIC_PASSWORD'] -eq 'JobPass' -and $TimeoutSeconds -eq 3600
        }
    }

    It 'Uses an explicit -SnapshotId as given, without listing snapshots' {
        $null = Invoke-Tamias -Action 'ls' -JobName 'Nightly' -SnapshotId 'latest' 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'ls' -and $Arguments[1] -eq 'latest' }
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'snapshots' }
    }

    It 'Fails clearly when the job has no snapshot on this computer yet' {
        $script:JobSnapshotsJson = '[]'
        { Invoke-Tamias -Action 'restore' -JobName 'Nightly' -Target 'D:\Restored' -Force 6>$null } |
            Should -Throw -ExpectedMessage "*no snapshot of job 'Nightly'*"
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'restore' }
    }

    It 'Lists only the snapshots of the job' {
        $snapshots = @(Invoke-Tamias -Action 'snapshots' -JobName 'Nightly')
        (@($snapshots | ForEach-Object { $_.Id }) -join ',') | Should -Be '22222222,11111111'
    }

    It 'Runs the job backup now with its sources, excludes and timeout' {
        $null = Invoke-Tamias -Action 'backup' -JobName 'Nightly' 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $Arguments[0] -eq 'backup' -and $Arguments[1] -eq 'C:\Data' -and ($Arguments -join ' ') -match '--iexclude \*\.tmp' -and $TimeoutSeconds -eq 3600
        }
    }

    It 'Prunes with the job retention unless told otherwise' {
        $null = Invoke-Tamias -Action 'gfs-prune' -JobName 'Nightly' -KeepYearly 9 -Force 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $line = $Arguments -join ' '
            $line -match '--keep-daily 3 ' -and $line -match '--keep-weekly 2 ' -and $line -match '--keep-monthly 6 ' -and $line -match '--keep-yearly 9 '
        }
    }

    It 'Refuses -Repository or -PasswordFile together with -JobName' -TestCases @(
        @{ Splat = @{ Repository = 'D:\Other' } }
        @{ Splat = @{ PasswordFile = 'C:\other.cred.xml' } }
    ) {
        param($Splat)
        { Invoke-Tamias -Action 'verify' -JobName 'Nightly' @Splat } | Should -Throw -ExpectedMessage '*do not combine it*'
    }

    It 'Still rejects -JobName on actions that have no job meaning' {
        { Invoke-Tamias -Action 'init' -JobName 'Nightly' -Repository 'D:\Repo' } | Should -Throw -ExpectedMessage '*only supported*'
    }
}

# The restore test engine. The fake restore writes files the way restic lays them out, so the
# checks (size, byte-for-byte comparison, clean-up) run against real files in TestDrive.
Describe 'Invoke-TamiasRestoreTest' {
    BeforeEach {
        $script:WorkRoot = Join-Path -Path $TestDrive -ChildPath ("rt-{0}" -f [Guid]::NewGuid().ToString('N'))
        $script:RestoreExit = 0
        $script:SkipPaths = @()
        $script:RestoredContent = @{}

        # A source file that has not changed since the "snapshot": same size and mtime
        $script:LiveFile = Join-Path -Path $TestDrive -ChildPath ("live-{0}\same.txt" -f [Guid]::NewGuid().ToString('N'))
        $null = New-Item -Path (Split-Path -Parent $script:LiveFile) -ItemType Directory -Force
        [System.IO.File]::WriteAllText($script:LiveFile, 'hello')
        (Get-Item -LiteralPath $script:LiveFile).LastWriteTimeUtc = [datetime]::SpecifyKind([datetime]'2026-01-02 03:04:05', 'Utc')
        $script:LiveSnapshotPath = InModuleScope -ModuleName 'Tamias' -Parameters @{ P = $script:LiveFile } { param($P) ConvertTo-ResticSnapshotPattern -Pattern $P }

        $script:LsOutput = @(
            '{"struct_type":"snapshot","id":"' + ('9' * 64) + '","short_id":"99999999","paths":["C:\\Data"]}'
            '{"struct_type":"node","name":"Data","type":"dir","path":"/C/Data","mtime":"2026-01-01T00:00:00Z"}'
            '{"struct_type":"node","name":"a.txt","type":"file","path":"/C/NoSuchDir/a.txt","size":3,"mtime":"2026-01-01T00:00:00Z"}'
            '{"struct_type":"node","name":"big.iso","type":"file","path":"/C/Data/big.iso","size":104857600,"mtime":"2026-01-01T00:00:00Z"}'
            '{"struct_type":"node","name":"[a].txt","type":"file","path":"/C/Data/[a].txt","size":1,"mtime":"2026-01-01T00:00:00Z"}'
            ('{"struct_type":"node","name":"same.txt","type":"file","path":"' + $script:LiveSnapshotPath + '","size":5,"mtime":"2026-01-02T03:04:05Z"}')
        ) -join "`n"

        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'ls' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = $script:LsOutput; StdErr = '' }
        }
        # Fake restore: writes each --include file under --target, the way restic lays it out
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'restore' } -MockWith {
            $target = $Arguments[[array]::IndexOf($Arguments, '--target') + 1]
            for ($i = 0; $i -lt $Arguments.Count; $i++) {
                if ($Arguments[$i] -ne '--include') { continue }
                $snapshotPath = $Arguments[$i + 1]
                if ($script:SkipPaths -contains $snapshotPath) { continue }
                $out = Join-Path -Path $target -ChildPath ($snapshotPath.TrimStart('/').Replace('/', '\'))
                $null = New-Item -Path (Split-Path -Parent $out) -ItemType Directory -Force
                $content = if ($script:RestoredContent.ContainsKey($snapshotPath)) { $script:RestoredContent[$snapshotPath] } elseif ($snapshotPath -eq $script:LiveSnapshotPath) { 'hello' } else { 'abc' }
                [System.IO.File]::WriteAllText($out, $content)
            }
            [PSCustomObject]@{ ExitCode = $script:RestoreExit; StdOut = ''; StdErr = '' }
        }
    }

    It 'Restores an eligible sample with --verify from the pinned snapshot, checks it and cleans up' {
        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ Root = $script:WorkRoot } {
            param($Root)
            Invoke-TamiasRestoreTest -SnapshotId 'latest' -Environment @{ RESTIC_REPOSITORY = 'D:\Repo' } -SampleSize 10 -WorkRoot $Root
        }

        $result.PSObject.TypeNames | Should -Contain 'Tamias.RestoreTest'
        $result.Passed | Should -BeTrue
        $result.SnapshotId | Should -Be '99999999'
        # Only a.txt and same.txt qualify: the folder, the 100 MiB file and the glob name never do
        $result.FilesTested | Should -Be 2
        $result.BytesTested | Should -Be 8
        $result.ComparedWithSource | Should -Be 1
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $line = $Arguments -join ' '
            $Arguments[0] -eq 'restore' -and $Arguments[1] -eq ('9' * 64) -and $Arguments -contains '--verify' -and
            $line -notmatch 'big\.iso' -and $line -notmatch '\[a\]'
        }
        # Restored copies of the user's files never stay behind
        @(Get-ChildItem -LiteralPath $script:WorkRoot -Force).Count | Should -Be 0
    }

    It 'Fails a file whose restored copy differs from its unchanged source' {
        $script:RestoredContent[$script:LiveSnapshotPath] = 'HELLO'
        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ Root = $script:WorkRoot } {
            param($Root)
            Invoke-TamiasRestoreTest -SnapshotId 'latest' -Environment @{} -SampleSize 10 -WorkRoot $Root
        }

        $result.Passed | Should -BeFalse
        ($result.Failures -join ' ') | Should -Match 'differs from its unchanged source'
    }

    It 'Fails a file that was not restored, or restored with the wrong size' {
        $script:SkipPaths = @('/C/NoSuchDir/a.txt')
        $script:RestoredContent[$script:LiveSnapshotPath] = 'hi'
        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ Root = $script:WorkRoot } {
            param($Root)
            Invoke-TamiasRestoreTest -SnapshotId 'latest' -Environment @{} -SampleSize 10 -WorkRoot $Root
        }

        $result.Passed | Should -BeFalse
        ($result.Failures -join ' ') | Should -Match 'was not restored'
        ($result.Failures -join ' ') | Should -Match 'came back with 2 bytes instead of 5'
    }

    It 'Fails when restic restore --verify fails' {
        $script:RestoreExit = 1
        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ Root = $script:WorkRoot } {
            param($Root)
            Invoke-TamiasRestoreTest -SnapshotId 'latest' -Environment @{} -WorkRoot $Root
        }

        $result.Passed | Should -BeFalse
        ($result.Failures -join ' ') | Should -Match 'exit code 1'
    }

    It 'Refuses a snapshot with nothing it could test' {
        $script:LsOutput = '{"struct_type":"node","name":"Data","type":"dir","path":"/C/Data","mtime":"2026-01-01T00:00:00Z"}'
        {
            InModuleScope -ModuleName 'Tamias' -Parameters @{ Root = $script:WorkRoot } {
                param($Root)
                Invoke-TamiasRestoreTest -SnapshotId 'latest' -Environment @{} -WorkRoot $Root
            }
        } | Should -Throw -ExpectedMessage '*no file of at most*'
    }
}

# The restore-test action and the scheduled job's -RestoreTest option.
Describe 'restore-test action' {
    BeforeEach {
        $script:TestPassed = $true
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-TamiasRestoreTest' -MockWith {
            [PSCustomObject]@{
                PSTypeName = 'Tamias.RestoreTest'; SnapshotId = 'abcd1234'; Passed = $script:TestPassed; FilesTested = 3
                BytesTested = 30; ComparedWithSource = 1; Failures = [string[]]@(if (-not $script:TestPassed) { "'C:\x' was not restored" }); Files = @()
            }
        }
    }

    It 'Tests the requested sample of the given repository' {
        $secure = New-TestSecureString -PlainText 'Pass'
        $result = Invoke-Tamias -Action 'restore-test' -Repository 'D:\Repo' -Password $secure -SampleSize 3 6>$null

        $result.Passed | Should -BeTrue
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-TamiasRestoreTest' -Times 1 -Exactly -ParameterFilter {
            $SnapshotId -eq 'latest' -and $SampleSize -eq 3 -and $Environment['RESTIC_REPOSITORY'] -eq 'D:\Repo'
        }
    }

    It 'Reports a failed test through the error stream and still returns the details' {
        $script:TestPassed = $false
        $secure = New-TestSecureString -PlainText 'Pass'
        $result = Invoke-Tamias -Action 'restore-test' -Repository 'D:\Repo' -Password $secure -ErrorAction SilentlyContinue -ErrorVariable capturedError 6>$null

        $result.Passed | Should -BeFalse
        $capturedError[0].Exception.Message | Should -Match 'Restore test of snapshot abcd1234 failed'
    }

    It 'Rejects -SampleSize and -RestoreTest on actions they do not belong to' {
        { Invoke-Tamias -Action 'backup' -Repository 'D:\Repo' -Source 'C:\Data' -SampleSize 3 } | Should -Throw -ExpectedMessage '*-SampleSize is only supported*'
        { Invoke-Tamias -Action 'backup' -Repository 'D:\Repo' -Source 'C:\Data' -RestoreTest } | Should -Throw -ExpectedMessage '*-RestoreTest is only supported*'
    }

    It 'Adds the restore test to a job script, before the prune, and reads it back' {
        $jobDir = Join-Path -Path $TestDrive -ChildPath ("jobs-{0}" -f [Guid]::NewGuid().ToString('N'))
        $definition = InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $jobDir } {
            param($Dir)
            $null = New-TamiasJobScript -JobName 'Nightly' -Repository 'D:\Repo' -Source 'C:\Data' -PasswordFile 'C:\c.xml' -RestoreTest -PruneAfterBackup -JobDirectory $Dir
            Get-TamiasJobDefinition -JobName 'Nightly' -JobDirectory $Dir
        }

        $content = [System.IO.File]::ReadAllText((Join-Path -Path $jobDir -ChildPath 'Nightly.ps1'))
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($content, [ref]$null, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $content | Should -Match ([regex]::Escape("-Action restore-test -JobName 'Nightly'"))
        $content.IndexOf('restore-test') | Should -BeLessThan $content.IndexOf('gfs-prune')
        $definition.RestoreTest | Should -BeTrue
        $definition.Prune | Should -BeTrue
    }
}

# Toast notifications for failed or incomplete runs (no real toast is shown).
Describe 'Job failure notifications' {
    It 'Builds toast XML with every value escaped and a click that opens the log' {
        $xmlText = InModuleScope -ModuleName 'Tamias' {
            New-TamiasToastXml -Title "Job 'A&B' <x>" -Message 'a "quoted" > b' -OpenFile 'C:\Users\Me\AppData\Local\Tamias\logs\My Job\20261218-210000.log'
        }

        $xml = [xml]$xmlText
        $xml.toast.activationType | Should -Be 'protocol'
        $xml.toast.launch | Should -Be 'file:///C:/Users/Me/AppData/Local/Tamias/logs/My%20Job/20261218-210000.log'
        $texts = @($xml.toast.visual.binding.text)
        $texts[0] | Should -BeExactly "Job 'A&B' <x>"
        $texts[1] | Should -BeExactly 'a "quoted" > b'
    }

    It 'Leaves out the click target when there is no log' {
        $xml = [xml](InModuleScope -ModuleName 'Tamias' { New-TamiasToastXml -Title 't' -Message 'm' })
        $xml.toast.HasAttribute('launch') | Should -BeFalse
    }

    It 'Never throws when a notification cannot be shown' {
        Mock -ModuleName 'Tamias' -CommandName 'New-TamiasToastXml' -MockWith { throw 'no desktop' }
        $shown = InModuleScope -ModuleName 'Tamias' { Show-TamiasToast -Title 't' -Message 'm' 3>$null }
        $shown | Should -BeFalse
    }

    It 'Words failed and incomplete runs differently and passes the log along' -TestCases @(
        @{ Kind = 'Failed'; Expected = "*'Nightly' failed" }
        @{ Kind = 'Incomplete'; Expected = "*'Nightly' is incomplete" }
    ) {
        param($Kind, $Expected)
        Mock -ModuleName 'Tamias' -CommandName 'Show-TamiasToast' -MockWith { $true }

        $null = InModuleScope -ModuleName 'Tamias' -Parameters @{ Kind = $Kind } {
            param($Kind)
            Show-TamiasJobNotification -Kind $Kind -JobName 'Nightly' -LogFile 'C:\logs\run.log'
        }

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Show-TamiasToast' -Times 1 -Exactly -ParameterFilter {
            $Title -like $Expected -and $OpenFile -eq 'C:\logs\run.log'
        }
    }

    It 'Makes the job script notify on failure or incomplete runs, after the transcript ends' {
        $jobDir = Join-Path -Path $TestDrive -ChildPath ("jobs-{0}" -f [Guid]::NewGuid().ToString('N'))
        $scriptPath = InModuleScope -ModuleName 'Tamias' -Parameters @{ Dir = $jobDir } {
            param($Dir)
            New-TamiasJobScript -JobName 'Nightly' -Repository 'D:\Repo' -Source 'C:\Data' -PasswordFile 'C:\c.xml' -JobDirectory $Dir
        }

        $content = [System.IO.File]::ReadAllText($scriptPath)
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($content, [ref]$null, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $content | Should -Match ([regex]::Escape("Show-TamiasJobNotification -Kind `$Kind -JobName `$JobName -LogFile `$LogFile } `$kind 'Nightly' `$logFile"))
        $content.IndexOf('Show-TamiasJobNotification') | Should -BeGreaterThan $content.IndexOf('Stop-Transcript')
    }
}

# schedule / unschedule / schedules end to end, with Task Scheduler mocked. Every refusal
# here prevents a job that would only fail later, at night, with nobody watching.
Describe 'Scheduled job management' {
    BeforeEach {
        # Everything per-user (credential, job scripts, logs) lands in TestDrive
        $script:OriginalLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path -Path $TestDrive -ChildPath ("lad-{0}" -f [Guid]::NewGuid().ToString('N'))
        $script:JobDir = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\jobs'
        $script:CredPath = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\repo.cred.xml'
        $null = New-Item -Path (Split-Path -Parent $script:CredPath) -ItemType Directory -Force
        [System.IO.File]::WriteAllText($script:CredPath, 'placeholder')

        Mock -ModuleName 'Tamias' -CommandName 'Test-TamiasCredentialFile' -MockWith { [PSCustomObject]@{ Valid = $true; Error = $null } }
        Mock -ModuleName 'Tamias' -CommandName 'Get-Module' -ParameterFilter { $ListAvailable } -MockWith { [PSCustomObject]@{ Name = 'Tamias' } }
        Mock -ModuleName 'Tamias' -CommandName 'Get-ExecutionPolicy' -MockWith { 'RemoteSigned' }
        Mock -ModuleName 'Tamias' -CommandName 'Get-ScheduledTask' -MockWith { }
        Mock -ModuleName 'Tamias' -CommandName 'Register-TamiasScheduledJob' -MockWith { [PSCustomObject]@{ TaskName = 'mock' } }
        # No test may ever reach the real Task Scheduler
        Mock -ModuleName 'Tamias' -CommandName 'Register-ScheduledTask' -MockWith { throw 'must not register a real task' }
        Mock -ModuleName 'Tamias' -CommandName 'Unregister-ScheduledTask' -MockWith { throw 'must not unregister a real task' }
    }

    AfterEach {
        $env:LOCALAPPDATA = $script:OriginalLocalAppData
    }

    Context 'schedule' {
        It 'Generates the job with absolute paths and registers it' {
            $workDir = Join-Path -Path $TestDrive -ChildPath 'cwd'
            $null = New-Item -Path $workDir -ItemType Directory -Force
            Push-Location -Path $workDir
            try {
                $job = Invoke-Tamias -Action 'schedule' -Repository '.\repo' -Source '.\data' -At '21:00' -JobName 'Nightly'
            }
            finally {
                Pop-Location
            }

            $job.Name | Should -Be 'Nightly'
            $job.TaskName | Should -Be 'Tamias - Nightly'
            $job.Schedule | Should -Be 'Daily at 21:00'
            $job.ScriptPath | Should -Be (Join-Path -Path $script:JobDir -ChildPath 'Nightly.ps1')

            $content = [System.IO.File]::ReadAllText($job.ScriptPath)
            $content | Should -Match ([regex]::Escape("-Repository '" + (Join-Path -Path $workDir -ChildPath 'repo') + "'"))
            $content | Should -Match ([regex]::Escape("-Source @('" + (Join-Path -Path $workDir -ChildPath 'data') + "')"))
            $content | Should -Match ([regex]::Escape("-PasswordFile '$($script:CredPath)'"))

            Should -Invoke -ModuleName 'Tamias' -CommandName 'Register-TamiasScheduledJob' -Times 1 -Exactly -ParameterFilter {
                $JobName -eq 'Nightly' -and $At.Hour -eq 21 -and -not $DaysOfWeek
            }
        }

        It 'Keeps backend URLs and UNC repositories exactly as given' -TestCases @(
            @{ Repo = 'sftp:backup@nas:/srv/restic' }
            @{ Repo = '\\nas\share\restic' }
        ) {
            param($Repo)
            $job = Invoke-Tamias -Action 'schedule' -Repository $Repo -Source 'C:\Data' -At '21:00'
            $literal = "'" + $Repo.Replace("'", "''") + "'"
            [System.IO.File]::ReadAllText($job.ScriptPath) | Should -Match ([regex]::Escape("-Repository $literal"))
        }

        It 'Refuses -Password, since nobody can type it at run time' {
            $secure = New-TestSecureString -PlainText 'Pass'
            { Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' -At '21:00' -Password $secure } |
                Should -Throw -ExpectedMessage '*cannot use -Password*'
        }

        It 'Refuses when no credential file exists' {
            Remove-Item -LiteralPath $script:CredPath -Force
            { Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' -At '21:00' } |
                Should -Throw -ExpectedMessage "*cred-save*"
        }

        It 'Refuses a credential file this user cannot decrypt' {
            Mock -ModuleName 'Tamias' -CommandName 'Test-TamiasCredentialFile' -MockWith { [PSCustomObject]@{ Valid = $false; Error = 'Key not valid' } }
            { Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' -At '21:00' } |
                Should -Throw -ExpectedMessage '*cannot be decrypted*'
        }

        It 'Refuses when Tamias is not installed as a module' {
            Mock -ModuleName 'Tamias' -CommandName 'Get-Module' -ParameterFilter { $ListAvailable } -MockWith { $null }
            { Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' -At '21:00' } |
                Should -Throw -ExpectedMessage '*not installed*'
        }

        It 'Refuses an execution policy that would block the job script' -TestCases @(
            @{ Policy = 'Restricted' }
            @{ Policy = 'AllSigned' }
        ) {
            param($Policy)
            Mock -ModuleName 'Tamias' -CommandName 'Get-ExecutionPolicy' -MockWith { $Policy }
            { Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' -At '21:00' } |
                Should -Throw -ExpectedMessage "*'$Policy'*"
        }

        It 'Requires -At' {
            { Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' } |
                Should -Throw -ExpectedMessage '*-At is required*'
        }

        It 'Registers nothing under -WhatIf' {
            $null = Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' -At '21:00' -WhatIf
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Register-TamiasScheduledJob' -Times 0 -Exactly
            Test-Path -LiteralPath (Join-Path -Path $script:JobDir -ChildPath 'Backup.ps1') | Should -BeFalse
        }

        It 'Restores the previous job script when registration fails' {
            $null = New-Item -Path $script:JobDir -ItemType Directory -Force
            $scriptPath = Join-Path -Path $script:JobDir -ChildPath 'Backup.ps1'
            [System.IO.File]::WriteAllText($scriptPath, 'previous job')
            Mock -ModuleName 'Tamias' -CommandName 'Get-ScheduledTask' -MockWith { [PSCustomObject]@{ TaskName = 'Tamias - Backup' } }
            Mock -ModuleName 'Tamias' -CommandName 'Register-TamiasScheduledJob' -MockWith { throw 'Access is denied' }

            { Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' -At '21:00' -Force } |
                Should -Throw -ExpectedMessage '*Access is denied*'
            [System.IO.File]::ReadAllText($scriptPath) | Should -Be 'previous job'
        }

        It 'Removes a brand-new job script when registration fails' {
            Mock -ModuleName 'Tamias' -CommandName 'Register-TamiasScheduledJob' -MockWith { throw 'Access is denied' }
            { Invoke-Tamias -Action 'schedule' -Repository 'D:\Repo' -Source 'C:\Data' -At '21:00' } | Should -Throw
            Test-Path -LiteralPath (Join-Path -Path $script:JobDir -ChildPath 'Backup.ps1') | Should -BeFalse
        }

        It 'Rejects schedule-only parameters on other actions' -TestCases @(
            @{ Splat = @{ At = '21:00' } }
            @{ Splat = @{ PruneAfterBackup = $true } }
        ) {
            param($Splat)
            { Invoke-Tamias -Action 'backup' -Repository 'D:\Repo' -Source 'C:\Data' @Splat } |
                Should -Throw -ExpectedMessage '*only supported*'
        }
    }

    Context 'unschedule and schedules' {
        It 'Removes the task and its job script' {
            $null = New-Item -Path $script:JobDir -ItemType Directory -Force
            $scriptPath = Join-Path -Path $script:JobDir -ChildPath 'Nightly.ps1'
            [System.IO.File]::WriteAllText($scriptPath, 'job')
            Mock -ModuleName 'Tamias' -CommandName 'Get-ScheduledTask' -MockWith { [PSCustomObject]@{ TaskName = 'Tamias - Nightly' } }
            Mock -ModuleName 'Tamias' -CommandName 'Unregister-ScheduledTask' -MockWith { }

            $removed = Invoke-Tamias -Action 'unschedule' -JobName 'Nightly' -Force

            $removed.Removed | Should -BeTrue
            Test-Path -LiteralPath $scriptPath | Should -BeFalse
            Should -Invoke -ModuleName 'Tamias' -CommandName 'Unregister-ScheduledTask' -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Tamias - Nightly' }
        }

        It 'Fails clearly when the job does not exist' {
            { Invoke-Tamias -Action 'unschedule' -JobName 'Missing' -Force } | Should -Throw -ExpectedMessage "*'Missing'*not found*"
        }

        It 'Lists only Tamias tasks, with their run status' {
            Mock -ModuleName 'Tamias' -CommandName 'Get-ScheduledTask' -MockWith {
                [PSCustomObject]@{ TaskName = 'Tamias - Nightly'; TaskPath = '\'; State = 'Ready' }
                [PSCustomObject]@{ TaskName = 'SomeoneElse'; TaskPath = '\'; State = 'Ready' }
            }
            Mock -ModuleName 'Tamias' -CommandName 'Get-ScheduledTaskInfo' -MockWith {
                [PSCustomObject]@{ NextRunTime = [datetime]'2026-12-17 21:00'; LastRunTime = [datetime]'2026-12-16 21:00'; LastTaskResult = 0 }
            }

            $jobs = @(Invoke-Tamias -Action 'schedules')

            $jobs.Count | Should -Be 1
            $jobs[0].PSObject.TypeNames | Should -Contain 'Tamias.ScheduledJob'
            $jobs[0].Name | Should -Be 'Nightly'
            $jobs[0].LastTaskResult | Should -Be 0
            $jobs[0].ScriptPath | Should -Be (Join-Path -Path $script:JobDir -ChildPath 'Nightly.ps1')
        }

        It 'Returns nothing when no job is scheduled' {
            @(Invoke-Tamias -Action 'schedules').Count | Should -Be 0
        }
    }
}

# Tab completion through TabExpansion2, the same function the console calls on Tab.
Describe 'Tab completion' {
    BeforeEach {
        Mock -ModuleName 'Tamias' -CommandName 'Get-ScheduledTask' -MockWith {
            [PSCustomObject]@{ TaskName = 'Tamias - Weekly Projects'; TaskPath = '\' }
            [PSCustomObject]@{ TaskName = 'Tamias - Nightly'; TaskPath = '\' }
            [PSCustomObject]@{ TaskName = 'SomeoneElse'; TaskPath = '\' }
        }
    }

    It 'Completes action names natively from the -Action ValidateSet, also through the alias' -TestCases @(
        @{ Line = 'Invoke-Tamias sched' }
        @{ Line = 'tamias sched' }
    ) {
        param($Line)
        $completion = TabExpansion2 -inputScript $Line -cursorColumn $Line.Length
        $texts = @($completion.CompletionMatches | ForEach-Object { $_.CompletionText })
        $texts | Should -Contain 'schedule'
        $texts | Should -Contain 'schedules'
    }

    It 'Completes -JobName with the scheduled Tamias jobs only' -TestCases @(
        @{ Line = 'Invoke-Tamias unschedule -JobName ' }
        @{ Line = 'tamias unschedule -JobName ' }
    ) {
        param($Line)
        $completion = TabExpansion2 -inputScript $Line -cursorColumn $Line.Length
        $texts = @($completion.CompletionMatches | ForEach-Object { $_.CompletionText })
        $texts | Should -Be @('Nightly', "'Weekly Projects'")
    }

    It 'Filters by what was typed, with or without an opening quote' -TestCases @(
        @{ Word = 'Ni'; Expected = @('Nightly') }
        @{ Word = "'We"; Expected = @("'Weekly Projects'") }
        @{ Word = 'x'; Expected = @() }
    ) {
        param($Word, $Expected)
        $texts = InModuleScope -ModuleName 'Tamias' -Parameters @{ Word = $Word } {
            param($Word)
            @(Get-TamiasJobNameCompletion -WordToComplete $Word | ForEach-Object { $_.CompletionText })
        }
        # Joined, because an empty array piped into Should arrives as no input at all
        (@($texts) -join '|') | Should -Be (@($Expected) -join '|')
    }
}

# Unlock-and-retry after a lock conflict, with single restic runs mocked.
Describe 'Invoke-ResticProcess lock recovery' {
    BeforeEach {
        $script:RepoEnv = @{ RESTIC_REPOSITORY = 'C:\TestRepo'; RESTIC_PASSWORD = 'secret' }
        $script:Locked = [PSCustomObject]@{ ExitCode = 1; StdOut = ''; StdErr = 'unable to create lock in backend: repository is already locked by PID 4242 on HOST by user' }
        $script:Success = [PSCustomObject]@{ ExitCode = 0; StdOut = 'done'; StdErr = '' }
        # One queue of results for the command itself; 'unlock' succeeds unless a test says otherwise
        $script:CommandResults = New-Object System.Collections.Queue
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -ne 'unlock' } -MockWith { $script:CommandResults.Dequeue() }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -eq 'unlock' } -MockWith { [PSCustomObject]@{ ExitCode = 0; StdOut = 'successfully removed locks'; StdErr = '' } }
    }

    It 'Removes stale locks and retries the command once, returning the retry result' {
        $script:CommandResults.Enqueue($script:Locked)
        $script:CommandResults.Enqueue($script:Success)

        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ RepoEnv = $script:RepoEnv } {
            param($RepoEnv)
            Invoke-ResticProcess -Arguments @('backup', 'C:\Data') -Environment $RepoEnv 3>$null
        }

        $result.ExitCode | Should -Be 0
        $result.StdOut | Should -Be 'done'
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -eq 'unlock' } -Times 1 -Exactly
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -eq 'backup' } -Times 2 -Exactly
    }

    It 'Gives the retry the same handler, capture mode and timeout as the first run' {
        $script:CommandResults.Enqueue($script:Locked)
        $script:CommandResults.Enqueue($script:Success)

        $null = InModuleScope -ModuleName 'Tamias' -Parameters @{ RepoEnv = $script:RepoEnv } {
            param($RepoEnv)
            Invoke-ResticProcess -Arguments @('snapshots', '--json') -Environment $RepoEnv -TimeoutSeconds 90 -CaptureOnly -OutputLineHandler { param($line) } 3>$null
        }

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -Times 2 -Exactly -ParameterFilter {
            $Arguments[0] -eq 'snapshots' -and $CaptureOnly -and $TimeoutSeconds -eq 90 -and $null -ne $OutputLineHandler
        }
    }

    It 'Recognizes exit code 11 (restic 0.17+) as a lock conflict' {
        $script:CommandResults.Enqueue([PSCustomObject]@{ ExitCode = 11; StdOut = ''; StdErr = '' })
        $script:CommandResults.Enqueue($script:Success)

        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ RepoEnv = $script:RepoEnv } {
            param($RepoEnv)
            Invoke-ResticProcess -Arguments @('forget', '--prune') -Environment $RepoEnv 3>$null
        }

        $result.ExitCode | Should -Be 0
    }

    It 'Retries only once, and explains, when another run still holds the lock' {
        $script:CommandResults.Enqueue($script:Locked)
        $script:CommandResults.Enqueue($script:Locked)

        # Warnings merged into the output (3>&1) so the test can inspect them
        $output = InModuleScope -ModuleName 'Tamias' -Parameters @{ RepoEnv = $script:RepoEnv } {
            param($RepoEnv)
            Invoke-ResticProcess -Arguments @('backup', 'C:\Data') -Environment $RepoEnv 3>&1
        }
        $warnings = @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | ForEach-Object { $_.Message })
        $result = @($output | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })[-1]

        $result.ExitCode | Should -Be 1
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -eq 'backup' } -Times 2 -Exactly
        ($warnings -join ' ') | Should -Match 'still locked'
    }

    It 'Does not retry when the unlock itself fails' {
        $script:CommandResults.Enqueue($script:Locked)
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -eq 'unlock' } -MockWith { [PSCustomObject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Fatal: wrong password' } }

        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ RepoEnv = $script:RepoEnv } {
            param($RepoEnv)
            Invoke-ResticProcess -Arguments @('backup', 'C:\Data') -Environment $RepoEnv 3>$null
        }

        $result.StdErr | Should -Match 'already locked'
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -eq 'backup' } -Times 1 -Exactly
    }

    It 'Neither unlocks nor retries on failures that are not lock conflicts' {
        $script:CommandResults.Enqueue([PSCustomObject]@{ ExitCode = 1; StdOut = ''; StdErr = 'Fatal: wrong password or no key found' })

        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ RepoEnv = $script:RepoEnv } {
            param($RepoEnv)
            Invoke-ResticProcess -Arguments @('backup', 'C:\Data') -Environment $RepoEnv 3>$null
        }

        $result.ExitCode | Should -Be 1
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -eq 'unlock' } -Times 0 -Exactly
    }

    It 'Leaves the result alone with -SuppressAutoUnlock' {
        $script:CommandResults.Enqueue($script:Locked)

        $result = InModuleScope -ModuleName 'Tamias' -Parameters @{ RepoEnv = $script:RepoEnv } {
            param($RepoEnv)
            Invoke-ResticProcess -Arguments @('backup', 'C:\Data') -Environment $RepoEnv -SuppressAutoUnlock 3>$null
        }

        $result.ExitCode | Should -Be 1
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcessOnce' -ParameterFilter { $Arguments[0] -eq 'unlock' } -Times 0 -Exactly
    }
}

# -Hostname: another computer's snapshots - typically restoring on a replacement computer,
# where the old computer's scheduled job (and so -JobName) does not exist.
Describe 'Snapshots of another computer (-Hostname)' {
    BeforeEach {
        # Two snapshots of OLD-PC (its host name recorded in different case) and one of NEW-PC
        $script:HostSnapshotsJson = '[' + (@(
                '{"time":"2026-12-01T21:00:00Z","paths":["C:\\Data"],"hostname":"OLD-PC","id":"' + ('1' * 64) + '","short_id":"11111111"}'
                '{"time":"2026-12-10T21:00:00Z","paths":["C:\\Projects"],"hostname":"old-pc","id":"' + ('2' * 64) + '","short_id":"22222222"}'
                '{"time":"2026-12-15T21:00:00Z","paths":["C:\\Data"],"hostname":"NEW-PC","id":"' + ('3' * 64) + '","short_id":"33333333"}'
            ) -join ',') + ']'
        $script:HostPassword = New-TestSecureString -PlainText 'Pass'
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'snapshots' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = $script:HostSnapshotsJson; StdErr = '' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -ne 'snapshots' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
    }

    It "Lists only that computer's snapshots, ignoring the case of the name, newest first" {
        $snapshots = @(Invoke-Tamias -Action 'snapshots' -Repository 'D:\Repo' -Password $script:HostPassword -Hostname 'Old-PC')
        (@($snapshots | ForEach-Object { $_.Id }) -join ',') | Should -Be '22222222,11111111'
    }

    It 'Warns, naming the computers that do have snapshots, when none match' {
        $output = @(Invoke-Tamias -Action 'snapshots' -Repository 'D:\Repo' -Password $script:HostPassword -Hostname 'TYPO-PC' 3>&1)
        $warnings = @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
        $snapshots = @($output | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })

        $snapshots.Count | Should -Be 0
        $warnings.Count | Should -Be 1
        $warnings[0].Message | Should -Match "TYPO-PC.*NEW-PC"
    }

    It 'Restores the newest snapshot taken on that computer' {
        $null = Invoke-Tamias -Action 'restore' -Repository 'D:\Repo' -Password $script:HostPassword -Hostname 'OLD-PC' -Target 'D:\Restored' -Force 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $Arguments[0] -eq 'restore' -and $Arguments[1] -eq ('2' * 64)
        }
    }

    It "Lists the files of that computer's newest snapshot" {
        $null = Invoke-Tamias -Action 'ls' -Repository 'D:\Repo' -Password $script:HostPassword -Hostname 'NEW-PC' 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $Arguments[0] -eq 'ls' -and $Arguments[1] -eq ('3' * 64)
        }
    }

    It 'Fails clearly, naming the computers in the repository, when that computer has no snapshot' {
        { Invoke-Tamias -Action 'restore' -Repository 'D:\Repo' -Password $script:HostPassword -Hostname 'TYPO-PC' -Target 'D:\Restored' -Force 6>$null } |
            Should -Throw -ExpectedMessage "*no snapshot taken on computer 'TYPO-PC'*NEW-PC*"
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'restore' }
    }

    It 'Refuses -Hostname where another parameter already picks the snapshot, or where it means nothing' -TestCases @(
        @{ Splat = @{ Action = 'restore'; Repository = 'D:\Repo'; Target = 'D:\Restored'; SnapshotId = 'abc1234' }; Message = '*do not combine it with -SnapshotId*' }
        @{ Splat = @{ Action = 'ls'; JobName = 'Nightly' }; Message = '*give only one*' }
        @{ Splat = @{ Action = 'verify'; Repository = 'D:\Repo' }; Message = '*only supported for the snapshots, ls, restore and restore-test*' }
    ) {
        param($Splat, $Message)
        { Invoke-Tamias @Splat -Hostname 'OLD-PC' -Password $script:HostPassword } | Should -Throw -ExpectedMessage $Message
    }

    It "Keeps 'tamias -h' meaning -Help although -Hostname also starts with h" {
        # Regression guard: without the 'h' alias on -Help, '-h' is an ambiguous prefix
        Mock -ModuleName 'Tamias' -CommandName 'Get-Help' -MockWith { }
        { Invoke-Tamias -h } | Should -Not -Throw
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Get-Help' -Times 1 -Exactly
    }
}

# Repository keys: restic accepts several passwords per repository. A second, "recovery"
# password is what opens the repository once this computer and its DPAPI credential are gone.
Describe 'Repository keys (key-list, key-add, key-remove)' {
    BeforeEach {
        # The plain-text file key-add hands to restic is created next to the default credential;
        # point that into TestDrive so the real %LOCALAPPDATA%\Tamias is never touched
        $script:KeyCredDir = Join-Path -Path $TestDrive -ChildPath ("keys-{0}" -f [Guid]::NewGuid().ToString('N'))
        Mock -ModuleName 'Tamias' -CommandName 'Get-DefaultTamiasCredentialPath' -MockWith { Join-Path -Path $script:KeyCredDir -ChildPath 'repo.cred.xml' }

        $script:CurrentKeyJson = '{"current":true,"id":"' + ('a' * 64) + '","userName":"mvale","hostName":"OLD-PC","created":"2026-12-01 10:00:00"}'
        $script:OtherKeyJson = '{"current":false,"id":"' + ('b' * 64) + '","userName":"recovery","hostName":"OLD-PC","created":"2026-12-19 18:00:00"}'
        $script:KeyListJson = "[$($script:CurrentKeyJson)]"
        $script:SecretSeen = $null
        $script:SecretFile = $null
        $script:KeyPassword = New-TestSecureString -PlainText 'CurrentPass'

        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'key' -and $Arguments[1] -eq 'list' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = $script:KeyListJson; StdErr = '' }
        }
        # A fake 'key add': records what restic would read from the password file, and makes
        # the next listing show the new key
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'key' -and $Arguments[1] -eq 'add' } -MockWith {
            $script:SecretFile = $Arguments[3]
            $script:SecretSeen = [System.IO.File]::ReadAllText($Arguments[3])
            $script:KeyListJson = "[$($script:CurrentKeyJson),$($script:OtherKeyJson)]"
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        Mock -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -ParameterFilter { $Arguments[0] -eq 'key' -and $Arguments[1] -eq 'remove' } -MockWith {
            [PSCustomObject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
    }

    It 'Lists keys as objects with a short Id, the current marker and the creation time' {
        $script:KeyListJson = "[$($script:CurrentKeyJson),$($script:OtherKeyJson)]"
        $keys = @(Invoke-Tamias -Action 'key-list' -Repository 'D:\Repo' -Password $script:KeyPassword)

        $keys.Count | Should -Be 2
        $keys[0].Id | Should -Be 'aaaaaaaa'
        $keys[0].FullId | Should -Be ('a' * 64)
        $keys[0].Current | Should -BeTrue
        $keys[1].Current | Should -BeFalse
        $keys[1].UserName | Should -Be 'recovery'
        $keys[1].Created | Should -Be ([datetime]::new(2026, 12, 19, 18, 0, 0))
    }

    It 'Also reads the short ids of restic versions before 0.17' {
        $script:KeyListJson = '[{"current":true,"id":"abcd1234","userName":"u","hostName":"h","created":"2024-01-02 03:04:05"}]'
        $keys = @(Invoke-Tamias -Action 'key-list' -Repository 'D:\Repo' -Password $script:KeyPassword)
        $keys[0].Id | Should -Be 'abcd1234'
        $keys[0].FullId | Should -Be 'abcd1234'
    }

    It 'Adds a key through a short-lived password file and returns the new key' {
        $newKey = Invoke-Tamias -Action 'key-add' -Repository 'D:\Repo' -Password $script:KeyPassword -NewPassword (New-TestSecureString -PlainText 'Recovery-Pass') -KeyLabel 'recovery' 6>$null

        $newKey.Id | Should -Be 'bbbbbbbb'
        # restic read exactly the new password (no BOM, no newline), and the file is gone
        $script:SecretSeen | Should -BeExactly 'Recovery-Pass'
        Test-Path -LiteralPath $script:SecretFile | Should -BeFalse
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $line = $Arguments -join ' '
            $Arguments[1] -eq 'add' -and $line -match '--user recovery' -and $line -notmatch 'Recovery-Pass' -and $Environment['RESTIC_PASSWORD'] -eq 'CurrentPass'
        }
    }

    It 'Asks for the new password twice and adds the key when both match' {
        Mock -ModuleName 'Tamias' -CommandName 'Read-Host' -MockWith { New-TestSecureString -PlainText 'Same-Pass' }

        $null = Invoke-Tamias -Action 'key-add' -Repository 'D:\Repo' -Password $script:KeyPassword 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Read-Host' -Times 2 -Exactly
        $script:SecretSeen | Should -BeExactly 'Same-Pass'
    }

    It 'Refuses two different entries without touching the repository' {
        $script:Typed = New-Object System.Collections.Queue
        $script:Typed.Enqueue('First-Pass')
        $script:Typed.Enqueue('Other-Pass')
        Mock -ModuleName 'Tamias' -CommandName 'Read-Host' -MockWith { New-TestSecureString -PlainText ([string]$script:Typed.Dequeue()) }

        { Invoke-Tamias -Action 'key-add' -Repository 'D:\Repo' -Password $script:KeyPassword 6>$null } | Should -Throw -ExpectedMessage '*do not match*'
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly
    }

    It 'Refuses a new password that is useless or would be stored differently' -TestCases @(
        @{ Plain = 'CurrentPass'; Message = '*same as the current one*' }
        @{ Plain = ' Padded'; Message = '*whitespace*' }
    ) {
        param($Plain, $Message)
        { Invoke-Tamias -Action 'key-add' -Repository 'D:\Repo' -Password $script:KeyPassword -NewPassword (New-TestSecureString -PlainText $Plain) 6>$null } |
            Should -Throw -ExpectedMessage $Message
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly -ParameterFilter { $Arguments[1] -eq 'add' }
    }

    It 'Changes nothing and asks for no password under -WhatIf' {
        Mock -ModuleName 'Tamias' -CommandName 'Read-Host' -MockWith { throw 'must not prompt' }

        $null = Invoke-Tamias -Action 'key-add' -Repository 'D:\Repo' -Password $script:KeyPassword -WhatIf

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Read-Host' -Times 0 -Exactly
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly
    }

    It 'Removes a key given by a prefix of its id, passing restic the full id' {
        $script:KeyListJson = "[$($script:CurrentKeyJson),$($script:OtherKeyJson)]"
        $null = Invoke-Tamias -Action 'key-remove' -Repository 'D:\Repo' -Password $script:KeyPassword -KeyId 'BBBB' -Force 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 1 -Exactly -ParameterFilter {
            $Arguments[1] -eq 'remove' -and $Arguments[2] -eq ('b' * 64)
        }
    }

    It 'Asks before removing a key (nothing happens under -WhatIf)' {
        $script:KeyListJson = "[$($script:CurrentKeyJson),$($script:OtherKeyJson)]"
        $null = Invoke-Tamias -Action 'key-remove' -Repository 'D:\Repo' -Password $script:KeyPassword -KeyId 'bbbb' -WhatIf 6>$null

        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly -ParameterFilter { $Arguments[1] -eq 'remove' }
    }

    It 'Refuses to remove the wrong key, an unknown one or an ambiguous prefix' -TestCases @(
        @{ KeyId = 'aaaa'; Message = '*password in use opens*' }
        @{ KeyId = 'cccc'; Message = "*no key 'cccc'*aaaaaaaa, bbbbbbbb*" }
        @{ KeyId = 'bbbb'; Message = '*matches 2 keys*' }
    ) {
        param($KeyId, $Message)
        # A third key whose id also starts with 'bbbb', for the ambiguous case
        $thirdKeyJson = '{"current":false,"id":"bbbb' + ('c' * 60) + '","userName":"x","hostName":"y","created":"2026-12-19 19:00:00"}'
        $script:KeyListJson = "[$($script:CurrentKeyJson),$($script:OtherKeyJson),$thirdKeyJson]"
        if ($KeyId -eq 'cccc') {
            $script:KeyListJson = "[$($script:CurrentKeyJson),$($script:OtherKeyJson)]"
        }

        { Invoke-Tamias -Action 'key-remove' -Repository 'D:\Repo' -Password $script:KeyPassword -KeyId $KeyId -Force 6>$null } | Should -Throw -ExpectedMessage $Message
        Should -Invoke -ModuleName 'Tamias' -CommandName 'Invoke-ResticProcess' -Times 0 -Exactly -ParameterFilter { $Arguments[1] -eq 'remove' }
    }

    It 'Requires -KeyId for key-remove' {
        { Invoke-Tamias -Action 'key-remove' -Repository 'D:\Repo' -Password $script:KeyPassword } | Should -Throw -ExpectedMessage '*KeyId is required*'
    }

    It 'Rejects the key parameters on other actions' -TestCases @(
        @{ Splat = @{ Action = 'key-list'; KeyId = 'abcd' }; Message = '*-KeyId is only supported*' }
        @{ Splat = @{ Action = 'key-remove'; KeyLabel = 'x'; KeyId = 'abcd' }; Message = '*-KeyLabel is only supported*' }
        @{ Splat = @{ Action = 'backup'; Source = 'C:\Data' }; NewPassword = $true; Message = '*-NewPassword is only supported*' }
    ) {
        param($Splat, $Message, $NewPassword)
        if ($NewPassword) {
            $Splat['NewPassword'] = New-TestSecureString -PlainText 'Whatever'
        }
        { Invoke-Tamias @Splat -Repository 'D:\Repo' -Password $script:KeyPassword } | Should -Throw -ExpectedMessage $Message
    }
}
