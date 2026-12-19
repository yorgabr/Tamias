<#
    .SYNOPSIS
    Converts 'restic key list --json' output into Tamias.RepositoryKey objects.

    .DESCRIPTION
    A restic repository can be opened by several passwords. Each one is a "key": a small file
    in the repository holding the repository's master key, encrypted with that password. All
    keys open the same data, and removing a key only stops ITS password from working.

    restic lists them as one JSON array of { current, id, userName, hostName, created }.
    'current' marks the key that the password of this run opened. restic 0.17+ gives the full
    id; older versions gave only its first 8 characters, so Id is always cut to 8 and FullId
    keeps whatever restic gave. 'created' is local time as 'yyyy-MM-dd HH:mm:ss'.

    .PARAMETER Json
    The complete stdout of 'restic key list --json'.

    .OUTPUTS
    [PSCustomObject] Tamias.RepositoryKey objects.
#>
function ConvertFrom-ResticKeyListJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Json
    )

    if ([string]::IsNullOrWhiteSpace($Json)) {
        return
    }

    # Assign before iterating (see ConvertFrom-ResticSnapshotsJson for the 5.1 array quirk)
    $keys = $Json | ConvertFrom-Json
    foreach ($key in $keys) {
        $fullId = [string]$key.id
        # PowerShell 7's ConvertFrom-Json may already have turned the text into a DateTime;
        # Windows PowerShell 5.1 leaves it as text, which is parsed in restic's exact format
        $created = $null
        $parsed = [datetime]::MinValue
        if ($key.created -is [datetime]) {
            $created = $key.created
        } elseif ([datetime]::TryParseExact([string]$key.created, 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed)) {
            $created = $parsed
        }

        $item = [PSCustomObject]@{
            PSTypeName = 'Tamias.RepositoryKey'
            Id         = $fullId.Substring(0, [Math]::Min(8, $fullId.Length))
            Current    = [bool]$key.current
            UserName   = [string]$key.userName
            HostName   = [string]$key.hostName
            Created    = $created
            FullId     = $fullId
        }
        Set-TamiasDefaultDisplay -InputObject $item -PropertyName @('Id', 'Current', 'UserName', 'HostName', 'Created')
        $item
    }
}

<#
    .SYNOPSIS
    Lists a repository's keys, failing with restic's message when that is not possible.

    .DESCRIPTION
    key-add and key-remove both need the list first (key-add to find the key it created,
    key-remove to check the key it is asked to remove), and both must stop if it cannot be
    read - typically a wrong password - before changing anything.

    .PARAMETER Environment
    restic environment (RESTIC_REPOSITORY, RESTIC_PASSWORD).

    .PARAMETER TimeoutSeconds
    Time limit for the restic run; 0 = no limit.

    .OUTPUTS
    [PSCustomObject] Tamias.RepositoryKey objects.
#>
function Get-TamiasRepositoryKey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Environment,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 2147483647)]
        [int]$TimeoutSeconds = 0
    )

    $listing = Invoke-ResticProcess -Arguments @('key', 'list', '--json') -Environment $Environment -TimeoutSeconds $TimeoutSeconds -CaptureOnly
    if ($listing.ExitCode -ne 0) {
        $detail = if ($listing.StdErr) { " restic reported: $($listing.StdErr.Trim())" } else { '' }
        throw "Could not list the keys of repository '$($Environment['RESTIC_REPOSITORY'])' (restic exit code $($listing.ExitCode)).$detail"
    }
    ConvertFrom-ResticKeyListJson -Json $listing.StdOut
}
