<#
    .SYNOPSIS
    Converts a Windows path or pattern into the path form restic uses inside snapshots.

    .DESCRIPTION
    restic stores Windows paths in a snapshot without the drive colon and with forward
    slashes: 'C:\Users\Public\report.docx' is '/C/Users/Public/report.docx'. Restore filters
    (--include/--exclude and their case-insensitive variants) match against that form, so a
    natural Windows path matches nothing unless it is converted first. Backup excludes are
    different - they match the native Windows path - and must NOT go through this function.

    Conversions:
      'C:\Users\Public\report.docx' -> '/C/Users/Public/report.docx'
      'c:/Users/Public/'            -> '/C/Users/Public'   (drive upper-cased, trailing / removed)
      'C:\Users\*\Documents'        -> '/C/Users/*/Documents'
      'docs\*.txt'                  -> 'docs/*.txt'        (relative patterns keep their meaning)
      '/C/Users/Public'             -> unchanged           (already in snapshot form)

    On Windows a backslash in a restic pattern is a path separator, never an escape character,
    so replacing it with '/' does not change what the pattern matches.

    .PARAMETER Pattern
    A Windows path, a glob pattern, or a path already in snapshot form.

    .OUTPUTS
    [System.String] The pattern in snapshot path form.
#>
function ConvertTo-ResticSnapshotPattern {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Pattern
    )

    # Work with forward slashes only; '\\' is a regex matching ONE literal backslash
    $normalized = $Pattern -replace '\\', '/'

    # Absolute drive path: 'C:/...' or a bare 'C:' becomes '/C/...'. A drive-relative form such
    # as 'C:folder' has no snapshot equivalent and is passed through for restic to reject.
    if ($normalized -match '^(?<drive>[A-Za-z]):(?:/(?<rest>.*))?$') {
        $drive = $Matches['drive'].ToUpperInvariant()
        $rest = ([string]$Matches['rest']).TrimEnd('/')
        if ($rest) {
            return "/$drive/$rest"
        }
        return "/$drive"
    }

    # Snapshot-form or relative patterns: only drop a trailing slash (but keep a lone '/')
    if ($normalized.Length -gt 1) {
        return $normalized.TrimEnd('/')
    }
    return $normalized
}
