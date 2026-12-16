<#
    .SYNOPSIS
    Resolves the default DPAPI credential file path inside per-user local storage.

    .OUTPUTS
    [System.String] Default credential file path.
#>
function Get-DefaultTamiasCredentialPath {
    [CmdletBinding()]
    param()

    return (Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\repo.cred.xml')
}

<#
    .SYNOPSIS
    Validates and reads a DPAPI-encrypted SecureString from an Export-Clixml file.

    .PARAMETER Path
    Path to the DPAPI credential XML file.

    .OUTPUTS
    [System.Security.SecureString] Decrypted SecureString bound to the current session.
#>
function Read-TamiasCredentialFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path -Path $Path -PathType Leaf)) {
        throw "PasswordFile '$Path' was not found. Create one with: tamias cred-save -PasswordFile '$Path' (or Read-Host -AsSecureString | Export-Clixml -Path '$Path')."
    }

    try {
        $imported = Import-Clixml -Path $Path
    }
    catch {
        throw "PasswordFile '$Path' could not be decrypted or parsed via Windows DPAPI: $($_.Exception.Message)"
    }

    if ($imported -isnot [System.Security.SecureString]) {
        throw "PasswordFile '$Path' did not contain a SecureString. Create one with: tamias cred-save -PasswordFile '$Path'."
    }

    if ($imported.Length -le 0) {
        throw "PasswordFile '$Path' contains an empty SecureString."
    }

    return $imported
}

<#
    .SYNOPSIS
    Writes a SecureString to a DPAPI-encrypted Clixml file atomically.

    .PARAMETER Path
    Target file path for the DPAPI credential file.

    .PARAMETER SecurePassword
    The SecureString secret to encrypt and persist.

    .PARAMETER Force
    Allows overwriting an existing credential file.

    .OUTPUTS
    [System.IO.FileInfo] File metadata for the saved credential file.
#>
function Save-TamiasCredentialFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [System.Security.SecureString]$SecurePassword,

        [Parameter(Mandatory = $false)]
        [switch]$Force
    )

    if ($SecurePassword.Length -le 0) {
        throw 'Cannot save an empty password to a DPAPI credential file.'
    }

    if ((Test-Path -Path $Path) -and -not $Force) {
        throw "Credential file '$Path' already exists. Pass -Force to overwrite it."
    }

    $parentDir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -Path $parentDir)) {
        $null = New-Item -Path $parentDir -ItemType Directory -Force
    }

    $tempPath = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        Export-Clixml -InputObject $SecurePassword -Path $tempPath -Force
        Move-TamiasFileReplacing -Source $tempPath -Destination $Path
    }
    finally {
        if (Test-Path -Path $tempPath) {
            Remove-Item -Path $tempPath -Force -ErrorAction SilentlyContinue
        }
    }

    return (Get-Item -Path $Path)
}

<#
    .SYNOPSIS
    Moves a file onto a destination, atomically replacing the destination when it exists.

    .DESCRIPTION
    Move-Item -Force over an existing file deletes the destination and then moves, leaving a
    window in which no file exists at all. File.Replace swaps the content in a single
    NTFS operation, so a crash or interruption leaves either the old or the new file -
    never neither. Source and destination must be on the same volume (callers create the
    source next to the destination).

    .PARAMETER Source
    The file to move. It no longer exists afterwards.

    .PARAMETER Destination
    The target path, created or replaced.
#>
function Move-TamiasFileReplacing {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Source,

        [Parameter(Mandatory = $true)]
        [string]$Destination
    )

    # .NET resolves relative paths against the process working directory, not PowerShell's
    # current location, so resolve both through the provider first
    $fullSource = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Source)
    $fullDestination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)

    if ([System.IO.File]::Exists($fullDestination)) {
        # [NullString]::Value, not $null: PowerShell converts $null to "" for .NET string
        # parameters, and File.Replace rejects an empty backup path ("no backup" must be null)
        [System.IO.File]::Replace($fullSource, $fullDestination, [NullString]::Value)
    } else {
        [System.IO.File]::Move($fullSource, $fullDestination)
    }
}

<#
    .SYNOPSIS
    Writes a SecureString as plain text to a short-lived file readable only by the current user.

    .DESCRIPTION
    Some restic options accept secrets only from a file (e.g. 'key passwd --new-password-file';
    there is no environment variable for the new password). The file is created empty, its
    ACL is reduced to the current user alone (inheritance removed) before any secret is
    written, and the content is written as UTF-8 without BOM and without a trailing newline.
    The caller MUST delete the file in a finally block.

    .PARAMETER SecureValue
    The secret to write.

    .PARAMETER Directory
    Directory in which to create the file; keep it user-private (e.g. next to the DPAPI
    credential file under %LOCALAPPDATA%\Tamias).

    .OUTPUTS
    [System.String] Full path of the created file.
#>
function New-TamiasSecretTempFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Security.SecureString]$SecureValue,

        [Parameter(Mandatory = $true)]
        [string]$Directory
    )

    $fullDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Directory)
    if (-not (Test-Path -Path $fullDirectory)) {
        $null = New-Item -Path $fullDirectory -ItemType Directory -Force
    }

    $path = Join-Path -Path $fullDirectory -ChildPath (".tamias-{0}.secret.tmp" -f [Guid]::NewGuid().ToString('N'))

    # Create the file empty and lock its ACL down to the current user BEFORE writing the secret.
    # A freshly constructed FileSecurity only carries the sections modified here (the DACL),
    # so SetAccessControl does not attempt to rewrite owner or SACL (which would need extra privileges).
    [System.IO.File]::WriteAllText($path, '')
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($currentUser, 'FullControl', 'Allow')
    $acl.AddAccessRule($rule)
    [System.IO.File]::SetAccessControl($path, $acl)

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, (ConvertFrom-SecureStringToPlain -SecureValue $SecureValue), $utf8NoBom)

    return $path
}

<#
    .SYNOPSIS
    Tests whether a DPAPI credential file exists, parses cleanly, and decrypts to a non-empty SecureString.

    .PARAMETER Path
    Path to the DPAPI credential XML file.

    .OUTPUTS
    [PSCustomObject] Diagnostic metadata without exposing secret material: not even the
    secret's length is reported, only whether it is non-empty (HasContent).
#>
function Test-TamiasCredentialFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $exists = Test-Path -Path $Path -PathType Leaf
    if (-not $exists) {
        return [PSCustomObject]@{
            Path          = $Path
            Exists        = $false
            Valid         = $false
            HasContent    = $false
            LastWriteTime = $null
            Error         = 'File not found.'
        }
    }

    $fileItem = Get-Item -Path $Path
    try {
        $secure = Read-TamiasCredentialFile -Path $Path
        return [PSCustomObject]@{
            Path          = $fileItem.FullName
            Exists        = $true
            Valid         = $true
            HasContent    = ($secure.Length -gt 0)
            LastWriteTime = $fileItem.LastWriteTime
            Error         = $null
        }
    }
    catch {
        return [PSCustomObject]@{
            Path          = $fileItem.FullName
            Exists        = $true
            Valid         = $false
            HasContent    = $false
            LastWriteTime = $fileItem.LastWriteTime
            Error         = $_.Exception.Message
        }
    }
}

<#
    .SYNOPSIS
    Deletes a DPAPI-encrypted credential file from disk.

    .PARAMETER Path
    Path to the DPAPI credential XML file.
#>
function Remove-TamiasCredentialFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path -Path $Path -PathType Leaf)) {
        throw "PasswordFile '$Path' was not found."
    }

    Remove-Item -Path $Path -Force
}