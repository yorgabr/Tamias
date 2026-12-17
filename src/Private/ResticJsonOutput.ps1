<#
    .SYNOPSIS
    Formats a byte count as a short human-readable size (B, KiB, MiB, GiB, TiB).

    .PARAMETER Bytes
    The size in bytes.

    .OUTPUTS
    [System.String] e.g. '1.5 GiB' (decimal separator follows the current culture).
#>
function Format-TamiasByteSize {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [double]$Bytes
    )

    $units = @('B', 'KiB', 'MiB', 'GiB', 'TiB')
    $value = $Bytes
    $unitIndex = 0
    while ($value -ge 1024 -and $unitIndex -lt ($units.Count - 1)) {
        $value = $value / 1024
        $unitIndex++
    }

    if ($unitIndex -eq 0) {
        return ('{0:N0} {1}' -f $value, $units[$unitIndex])
    }
    return ('{0:N1} {1}' -f $value, $units[$unitIndex])
}

<#
    .SYNOPSIS
    Presents one line of restic --json output (backup or restore) while restic runs.

    .DESCRIPTION
    Used as Invoke-ResticProcess's -OutputLineHandler. Message types documented for restic
    0.16: 'status' becomes a Write-Progress update, 'error' an immediate warning, and
    'summary' a one-line result on the host. Anything that is not a JSON object (or an
    unknown message type) is shown as-is, so nothing restic prints is lost.

    .PARAMETER Line
    One stdout line from restic.

    .PARAMETER Activity
    Progress bar title, e.g. 'Tamias backup'.
#>
function Write-TamiasResticJsonLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Line,

        [Parameter(Mandatory = $true)]
        [string]$Activity
    )

    if ([string]::IsNullOrWhiteSpace($Line)) {
        return
    }

    $message = $null
    if ($Line.TrimStart().StartsWith('{')) {
        try {
            $message = $Line | ConvertFrom-Json -ErrorAction Stop
        } catch {
            $message = $null
        }
    }

    if ($null -eq $message -or -not $message.PSObject.Properties['message_type']) {
        Write-Host $Line
        return
    }

    switch ($message.message_type) {
        'status' {
            $percent = [int][Math]::Floor([double]$message.percent_done * 100)
            $percent = [Math]::Max(0, [Math]::Min(100, $percent))

            # Backup reports files_done/bytes_done, restore files_restored/bytes_restored
            $filesDone = if ($message.PSObject.Properties['files_done']) { $message.files_done } else { $message.files_restored }
            $bytesDone = if ($message.PSObject.Properties['bytes_done']) { $message.bytes_done } else { $message.bytes_restored }

            $statusText = if ([double]$message.total_bytes -gt 0) {
                '{0}% - {1} of {2} files, {3} of {4}' -f $percent, [int64]$filesDone, [int64]$message.total_files,
                    (Format-TamiasByteSize -Bytes ([double]$bytesDone)), (Format-TamiasByteSize -Bytes ([double]$message.total_bytes))
            } else {
                'Scanning...'
            }

            $progressParams = @{
                Id              = 1
                Activity        = $Activity
                Status          = $statusText
                PercentComplete = $percent
            }
            if ($message.PSObject.Properties['seconds_remaining'] -and [int64]$message.seconds_remaining -gt 0) {
                $progressParams['SecondsRemaining'] = [int]$message.seconds_remaining
            }
            if ($message.PSObject.Properties['current_files'] -and $message.current_files) {
                $progressParams['CurrentOperation'] = @($message.current_files)[0]
            }
            Write-Progress @progressParams
        }
        'error' {
            # restic 0.16 may serialize the error itself as an object; fall back to its JSON
            $errorText = $message.error
            if ($errorText -isnot [string]) {
                if ($errorText -and $errorText.PSObject.Properties['message']) {
                    $errorText = $errorText.message
                } else {
                    $errorText = $Line
                }
            }
            Write-Warning ("[restic] {0} ({1} {2})" -f $errorText, $message.during, $message.item)
        }
        'summary' {
            if ($message.PSObject.Properties['snapshot_id']) {
                $shortId = ([string]$message.snapshot_id).Substring(0, [Math]::Min(8, ([string]$message.snapshot_id).Length))
                Write-Host ("[Tamias] Snapshot {0} saved: {1} new, {2} changed, {3} unchanged files; {4} added in {5:N0} s." -f `
                        $shortId, $message.files_new, $message.files_changed, $message.files_unmodified,
                        (Format-TamiasByteSize -Bytes ([double]$message.data_added)), [double]$message.total_duration) -ForegroundColor Green
            } else {
                Write-Host ("[Tamias] Restored {0} of {1} files ({2}) in {3:N0} s." -f `
                        $message.files_restored, $message.total_files,
                        (Format-TamiasByteSize -Bytes ([double]$message.bytes_restored)), [double]$message.seconds_elapsed) -ForegroundColor Green
            }
        }
        default {
            # e.g. verbose_status, or message types added by newer restic versions
            Write-Host $Line
        }
    }
}

<#
    .SYNOPSIS
    Returns the summary message of a 'restic backup --json' run, or nothing when there is none.

    .DESCRIPTION
    restic prints the summary (with snapshot_id) only after the snapshot was saved, so its
    presence tells "saved, but incomplete" (exit code 3) apart from a backup that saved nothing.

    .PARAMETER StdOut
    The complete stdout of the backup run.
#>
function Get-ResticBackupSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$StdOut
    )

    if ([string]::IsNullOrEmpty($StdOut)) {
        return
    }

    foreach ($line in ($StdOut -split '\r?\n')) {
        if ($line -notmatch '^\s*\{') {
            continue
        }
        try {
            $message = $line | ConvertFrom-Json -ErrorAction Stop
        } catch {
            continue
        }
        if ($message.PSObject.Properties['message_type'] -and $message.message_type -eq 'summary' -and
            $message.PSObject.Properties['snapshot_id'] -and $message.snapshot_id) {
            return $message
        }
    }
}
