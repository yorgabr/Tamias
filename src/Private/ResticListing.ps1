<#
    .SYNOPSIS
    Converts a path from restic's snapshot form back to a Windows path.

    .DESCRIPTION
    Inverse of ConvertTo-ResticSnapshotPattern: '/C/Users/Public/report.docx' becomes
    'C:\Users\Public\report.docx' and '/C' becomes 'C:\'. A path whose first component is not
    a single drive letter (e.g. '/home/user' from a Linux machine) is returned unchanged, and
    ConvertTo-ResticSnapshotPattern passes such paths through, so values round-trip either way.

    .PARAMETER Path
    A path as stored inside a restic snapshot.

    .OUTPUTS
    [System.String] The Windows form of the path, or the input unchanged.
#>
function ConvertFrom-ResticSnapshotPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ($Path -match '^/(?<drive>[A-Za-z])(?:/(?<rest>.*))?$') {
        $rest = [string]$Matches['rest']
        return ('{0}:\{1}' -f $Matches['drive'].ToUpperInvariant(), ($rest -replace '/', '\'))
    }
    return $Path
}

<#
    .SYNOPSIS
    Parses a restic timestamp into a local DateTime.

    .DESCRIPTION
    restic writes RFC 3339 timestamps with nanosecond precision (9 fractional digits), which
    .NET cannot parse (it accepts at most 7), so the fraction is truncated to 7 digits first.

    .PARAMETER Value
    The timestamp text, e.g. '2024-03-05T10:20:30.123456789-03:00'.

    .OUTPUTS
    [System.DateTime] Local time, or $null when the value is empty or unparseable.
#>
function ConvertFrom-ResticTimestamp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }

    # Keep the dot and the first 7 digits ($1), drop the rest: '.123456789' -> '.1234567'
    $trimmed = $Value -replace '(\.\d{7})\d+', '$1'
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($trimmed, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $parsed.LocalDateTime
    }
    return $null
}

<#
    .SYNOPSIS
    Attaches a default display property set so objects show as a compact table.

    .DESCRIPTION
    PowerShell shows an object without a format definition as a list of ALL its properties.
    A DefaultDisplayPropertySet, stored in the object's PSStandardMembers, tells it which few
    to show by default - the same mechanism built-in cmdlets use - while every property stays
    on the object for Select-Object, Where-Object and scripts.

    .PARAMETER InputObject
    The object to decorate.

    .PARAMETER PropertyName
    Properties shown by default; all others remain available (e.g. via Select-Object *).
#>
function Set-TamiasDefaultDisplay {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$InputObject,

        [Parameter(Mandatory = $true)]
        [string[]]$PropertyName
    )

    $displaySet = New-Object System.Management.Automation.PSPropertySet('DefaultDisplayPropertySet', [string[]]$PropertyName)
    $standardMembers = [System.Management.Automation.PSMemberInfo[]]@($displaySet)
    $InputObject | Add-Member -MemberType MemberSet -Name PSStandardMembers -Value $standardMembers -Force
}

<#
    .SYNOPSIS
    Converts 'restic snapshots --json' output into Tamias.Snapshot objects.

    .PARAMETER Json
    The complete stdout of 'restic snapshots --json' (a single JSON array).

    .OUTPUTS
    [PSCustomObject] Tamias.Snapshot objects, oldest first (restic's order).
#>
function ConvertFrom-ResticSnapshotsJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Json
    )

    if ([string]::IsNullOrWhiteSpace($Json)) {
        return
    }

    # Assign first, then iterate: Windows PowerShell 5.1's ConvertFrom-Json emits a JSON array as
    # ONE pipeline object, so @($Json | ConvertFrom-Json) would wrap the whole array as a single
    # element. Assignment yields the array itself in both 5.1 and 7.
    $snapshots = $Json | ConvertFrom-Json
    foreach ($snapshot in $snapshots) {
        # PSTypeName gives the object a type name of its own, which tests and users can check
        $item = [PSCustomObject]@{
            PSTypeName = 'Tamias.Snapshot'
            Id         = [string]$snapshot.short_id
            Time       = ConvertFrom-ResticTimestamp -Value ([string]$snapshot.time)
            Hostname   = [string]$snapshot.hostname
            Username   = [string]$snapshot.username
            Paths      = [string[]]@($snapshot.paths)
            Tags       = [string[]]@($snapshot.tags | Where-Object { $_ })
            FullId     = [string]$snapshot.id
        }
        Set-TamiasDefaultDisplay -InputObject $item -PropertyName @('Id', 'Time', 'Hostname', 'Paths')
        # A bare expression writes the object to the pipeline (like 'return', but keeps looping)
        $item
    }
}

<#
    .SYNOPSIS
    Converts 'restic ls --json' output into Tamias.SnapshotEntry objects.

    .DESCRIPTION
    restic writes one JSON object per line: a snapshot header and one line per file or folder.
    restic 0.16 tells them apart with 'struct_type'; newer versions also use 'message_type',
    so both are accepted. Lines are parsed in batches - one ConvertFrom-Json call per line is
    very slow in Windows PowerShell 5.1 for listings with hundreds of thousands of entries.

    .PARAMETER Text
    The complete stdout of 'restic ls --json'.

    .PARAMETER BatchSize
    Number of lines parsed per ConvertFrom-Json call.

    .OUTPUTS
    [PSCustomObject] Tamias.SnapshotEntry objects whose Path is in Windows form.
#>
function ConvertFrom-ResticLsJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Text,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 100000)]
        [int]$BatchSize = 1000
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return
    }

    # Join a batch of lines into one JSON array text, '[line1,line2,...]', and parse it at once
    $lines = @($Text -split '\r?\n' | Where-Object { $_.TrimStart().StartsWith('{') })
    for ($offset = 0; $offset -lt $lines.Count; $offset += $BatchSize) {
        $last = [Math]::Min($offset + $BatchSize, $lines.Count) - 1
        $batchJson = '[' + ($lines[$offset..$last] -join ',') + ']'

        # Assign before iterating (see ConvertFrom-ResticSnapshotsJson for the 5.1 array quirk)
        $records = $batchJson | ConvertFrom-Json
        foreach ($record in $records) {
            $kind = if ($record.PSObject.Properties['struct_type']) { $record.struct_type } else { $record.message_type }
            # 'node' records are files and folders; skip the snapshot header and anything else
            if ($kind -ne 'node') {
                continue
            }

            # Folders carry no size
            $size = $null
            if ($record.PSObject.Properties['size']) {
                $size = [int64]$record.size
            }

            $item = [PSCustomObject]@{
                PSTypeName   = 'Tamias.SnapshotEntry'
                Path         = ConvertFrom-ResticSnapshotPath -Path ([string]$record.path)
                Name         = [string]$record.name
                Type         = [string]$record.type
                Size         = $size
                ModifiedTime = ConvertFrom-ResticTimestamp -Value ([string]$record.mtime)
                SnapshotPath = [string]$record.path
            }
            Set-TamiasDefaultDisplay -InputObject $item -PropertyName @('Type', 'Size', 'ModifiedTime', 'Path')
            $item
        }
    }
}

<#
    .SYNOPSIS
    Keeps only the snapshots taken on one computer, newest first.

    .DESCRIPTION
    restic records the computer's host name in every snapshot. Windows host names are
    case-insensitive, and restic stores whatever case Windows reported, so the comparison
    ignores case (PowerShell's -eq already does).

    .PARAMETER Snapshot
    Tamias.Snapshot objects (from ConvertFrom-ResticSnapshotsJson).

    .PARAMETER Hostname
    The computer whose snapshots to keep.
#>
function Select-TamiasHostSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [psobject[]]$Snapshot,

        [Parameter(Mandatory = $true)]
        [string]$Hostname
    )

    @($Snapshot | Where-Object { $_ -and $_.Hostname -eq $Hostname }) | Sort-Object -Property Time -Descending
}

<#
    .SYNOPSIS
    Builds the "which computers are in here" hint for host-name errors and warnings.

    .DESCRIPTION
    The usual reason for "no snapshot from that computer" is a misspelled or changed host
    name, so the message lists the names that ARE in the repository.

    .PARAMETER Snapshot
    Tamias.Snapshot objects of the whole repository.

    .OUTPUTS
    [System.String] A sentence listing the host names, or saying there are no snapshots.
#>
function Get-TamiasHostHint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [psobject[]]$Snapshot
    )

    $hostNames = @($Snapshot | Where-Object { $_ } | ForEach-Object { $_.Hostname } | Sort-Object -Unique)
    if (-not $hostNames.Count) {
        return 'The repository has no snapshots yet.'
    }
    return "Computers with snapshots in this repository: $($hostNames -join ', ')."
}

<#
    .SYNOPSIS
    Returns the full id of the newest snapshot taken on a given computer.

    .DESCRIPTION
    Used by restore, ls and restore-test with -Hostname - typically on a replacement computer,
    restoring the backups of one that is gone. restic's own 'latest' would be the newest
    snapshot of ANY computer sharing the repository.

    .PARAMETER Hostname
    The computer whose newest snapshot is wanted.

    .PARAMETER Environment
    restic environment (RESTIC_REPOSITORY, RESTIC_PASSWORD).

    .PARAMETER TimeoutSeconds
    Time limit for the 'restic snapshots' run; 0 = no limit.

    .OUTPUTS
    [System.String] The snapshot's full id.
#>
function Resolve-TamiasHostSnapshotId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Hostname,

        [Parameter(Mandatory = $true)]
        [hashtable]$Environment,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 2147483647)]
        [int]$TimeoutSeconds = 0
    )

    $listing = Invoke-ResticProcess -Arguments @('snapshots', '--json') -Environment $Environment -TimeoutSeconds $TimeoutSeconds -CaptureOnly
    if ($listing.ExitCode -ne 0) {
        throw "Could not list the snapshots of repository '$($Environment['RESTIC_REPOSITORY'])' (restic exit code $($listing.ExitCode))."
    }

    $allSnapshots = @(ConvertFrom-ResticSnapshotsJson -Json $listing.StdOut)
    $latest = Select-TamiasHostSnapshot -Snapshot $allSnapshots -Hostname $Hostname | Select-Object -First 1
    if (-not $latest) {
        throw "Repository '$($Environment['RESTIC_REPOSITORY'])' has no snapshot taken on computer '$Hostname'. $(Get-TamiasHostHint -Snapshot $allSnapshots)"
    }
    # Said out loud, not just in -Verbose: on a replacement computer, knowing WHICH backup is
    # about to be restored (and how old it is) matters
    Write-Host "[Tamias] Newest snapshot from '$Hostname': $($latest.Id), taken $($latest.Time) ($($latest.Paths -join ', '))." -ForegroundColor Cyan
    return $latest.FullId
}
