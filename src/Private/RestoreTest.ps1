<#
    .SYNOPSIS
    Proves that a snapshot can really be restored: restores a random sample of its files into a
    scratch folder, verifies them and deletes them again.

    .DESCRIPTION
    'restic check' proves the repository is consistent; only a restore proves the data comes
    back. This restores SampleSize random files (each at most MaxFileBytes, so the test stays
    quick) with 'restic restore --verify', which reads every restored file again and checks
    its content against the repository. On top of that, each restored file must exist with
    the size the snapshot records, and a file whose source is still unchanged on disk (same
    size, same modification time) is compared byte for byte with it - a check that does not
    trust restic at all.

    The scratch folder lives under %LOCALAPPDATA%\Tamias\restore-test (owner-only by profile
    permissions) and is always deleted, because restored files may be confidential.

    .PARAMETER SnapshotId
    Snapshot to test: an id or 'latest'. 'latest' is pinned to a concrete id first, so a backup
    finishing in between cannot make the listing and the restore look at different snapshots.

    .PARAMETER Environment
    restic environment (RESTIC_REPOSITORY, RESTIC_PASSWORD, ...).

    .PARAMETER TimeoutSeconds
    Time limit for each restic run; 0 = no limit.

    .PARAMETER SampleSize
    How many files to test.

    .PARAMETER MaxFileBytes
    Larger files are never sampled. Default 64 MiB.

    .PARAMETER WorkRoot
    Parent of the scratch folder; defaults to %LOCALAPPDATA%\Tamias\restore-test.

    .OUTPUTS
    Tamias.RestoreTest: SnapshotId, Passed, FilesTested, BytesTested, ComparedWithSource,
    Failures, Files (one Tamias.RestoreTestFile per sampled file).
#>
function Invoke-TamiasRestoreTest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SnapshotId,

        [Parameter(Mandatory = $true)]
        [hashtable]$Environment,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 2147483647)]
        [int]$TimeoutSeconds = 0,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 1000)]
        [int]$SampleSize = 5,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, [int64]::MaxValue)]
        [int64]$MaxFileBytes = 64MB,

        [Parameter(Mandatory = $false)]
        [string]$WorkRoot = (Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\restore-test')
    )

    $listing = Invoke-ResticProcess -Arguments @('ls', $SnapshotId, '--json') -Environment $Environment -TimeoutSeconds $TimeoutSeconds -CaptureOnly
    if ($listing.ExitCode -ne 0) {
        throw "Could not list snapshot '$SnapshotId' for the restore test (restic exit code $($listing.ExitCode))."
    }

    # The first line of 'ls --json' describes the snapshot itself; pin its id
    $pinnedId = $null
    foreach ($line in ($listing.StdOut -split '\r?\n')) {
        if ($line -notmatch '^\s*\{') { continue }
        try { $record = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        $kind = if ($record.PSObject.Properties['struct_type']) { $record.struct_type } else { $record.message_type }
        if ($kind -eq 'snapshot' -and $record.PSObject.Properties['id']) {
            $pinnedId = [string]$record.id
            break
        }
    }
    if (-not $pinnedId) {
        $pinnedId = $SnapshotId
    }

    # Only regular files small enough to restore quickly. Glob characters (* ? [ ]) in a path
    # would turn an exact --include into a pattern that could match other files, so such files
    # are skipped rather than escaped
    $candidates = @(ConvertFrom-ResticLsJson -Text $listing.StdOut | Where-Object {
            $_.Type -eq 'file' -and $null -ne $_.Size -and $_.Size -le $MaxFileBytes -and $_.SnapshotPath -notmatch '[\*\?\[\]]'
        })
    if ($candidates.Count -eq 0) {
        throw "Snapshot '$pinnedId' has no file of at most $(Format-TamiasByteSize -Bytes $MaxFileBytes) to test-restore."
    }
    # A random sample: over many runs, every part of the backup gets tested eventually
    $sample = @(Get-Random -InputObject $candidates -Count ([Math]::Min($SampleSize, $candidates.Count)))

    # Generic lists grow in place; '+=' on an array would copy the whole array on every add
    $failures = New-Object System.Collections.Generic.List[string]
    $files = New-Object System.Collections.Generic.List[object]
    $workDirectory = Join-Path -Path $WorkRoot -ChildPath ([Guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $workDirectory -ItemType Directory -Force
    try {
        # One restore for the whole sample: each --include names one exact file.
        # --verify makes restic read every restored file back and check it against the
        # repository's checksums before reporting success.
        $restoreArgs = @('restore', $pinnedId, '--target', $workDirectory, '--verify')
        foreach ($entry in $sample) {
            $restoreArgs += @('--include', $entry.SnapshotPath)
        }
        $restoreArgs += '--json'
        $restore = Invoke-ResticProcess -Arguments $restoreArgs -Environment $Environment -TimeoutSeconds $TimeoutSeconds -CaptureOnly
        if ($restore.ExitCode -ne 0) {
            $failures.Add("restic restore --verify failed with exit code $($restore.ExitCode)")
        }

        foreach ($entry in $sample) {
            # restic recreates the snapshot path under the target: /C/Users/x -> <target>\C\Users\x
            $restoredPath = Join-Path -Path $workDirectory -ChildPath ($entry.SnapshotPath.TrimStart('/').Replace('/', '\'))
            $file = [PSCustomObject]@{
                PSTypeName         = 'Tamias.RestoreTestFile'
                Path               = $entry.Path
                Size               = $entry.Size
                Restored           = $false
                ComparedWithSource = $false
                Passed             = $false
            }

            $restored = Get-Item -LiteralPath $restoredPath -ErrorAction SilentlyContinue
            if (-not $restored) {
                $failures.Add("'$($entry.Path)' was not restored")
            } elseif ($restored.Length -ne $entry.Size) {
                $file.Restored = $true
                $failures.Add("'$($entry.Path)' came back with $($restored.Length) bytes instead of $($entry.Size)")
            } else {
                $file.Restored = $true
                $file.Passed = $true

                # Independent check, without trusting restic: when the original file still has
                # the size and modification time recorded in the snapshot (within 2 seconds,
                # since file systems store times with different precision), it should be
                # byte-for-byte identical to the restored copy
                $source = Get-Item -LiteralPath $entry.Path -ErrorAction SilentlyContinue
                $unchanged = $source -and $entry.ModifiedTime -and $source.Length -eq $entry.Size -and
                    [Math]::Abs(($source.LastWriteTimeUtc - $entry.ModifiedTime.ToUniversalTime()).TotalSeconds) -lt 2
                if ($unchanged) {
                    $file.ComparedWithSource = $true
                    $restoredHash = (Get-FileHash -LiteralPath $restoredPath -Algorithm SHA256).Hash
                    $sourceHash = (Get-FileHash -LiteralPath $entry.Path -Algorithm SHA256 -ErrorAction SilentlyContinue).Hash
                    if ($sourceHash -and $restoredHash -ne $sourceHash) {
                        $file.Passed = $false
                        $failures.Add("'$($entry.Path)' differs from its unchanged source file")
                    }
                }
            }
            $files.Add($file)
        }
    }
    finally {
        # Always, even after an error: the folder holds copies of the user's files
        Remove-Item -LiteralPath $workDirectory -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $workDirectory) {
            Write-Warning "[Tamias] Could not delete the restore test folder '$workDirectory'; it holds restored copies of your files, delete it by hand."
        }
    }

    $result = [PSCustomObject]@{
        PSTypeName         = 'Tamias.RestoreTest'
        SnapshotId         = $pinnedId.Substring(0, [Math]::Min(8, $pinnedId.Length))
        Passed             = ($failures.Count -eq 0)
        FilesTested        = $sample.Count
        BytesTested        = [int64](($sample | Measure-Object -Property Size -Sum).Sum)
        ComparedWithSource = @($files | Where-Object { $_.ComparedWithSource }).Count
        Failures           = [string[]]$failures.ToArray()
        Files              = $files.ToArray()
    }
    Set-TamiasDefaultDisplay -InputObject $result -PropertyName @('SnapshotId', 'Passed', 'FilesTested', 'BytesTested', 'ComparedWithSource', 'Failures')
    return $result
}
