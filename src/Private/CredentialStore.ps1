<#
    .SYNOPSIS
    Resolves the default DPAPI credential file path inside per-user local storage.

    .DESCRIPTION
    How Tamias stores the repository password: Export-Clixml writes a SecureString encrypted
    with DPAPI (the Windows Data Protection API). DPAPI derives the key from the current user's
    logon secret on this machine, so only the same Windows user on the same computer can
    decrypt the file - no key or password has to be stored anywhere, and a copied file is
    useless elsewhere. The price is that the file must be created again for another user or
    computer, and that whatever decrypts it (including a scheduled task) must run as that user
    with their profile loaded.

    %LOCALAPPDATA% is per-user and not roamed, which matches DPAPI's own scope.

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

    # Import-Clixml recognizes the encrypted SecureString in the XML and decrypts it with
    # DPAPI on the fly; it fails when the file was made by another user or on another machine
    try {
        $imported = Import-Clixml -Path $Path
    }
    catch {
        throw "PasswordFile '$Path' could not be decrypted or parsed via Windows DPAPI: $($_.Exception.Message)"
    }

    # A valid Clixml file can hold any object; only a SecureString is a credential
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

    # Write to a temporary file next to the target first, then swap it in: an interrupted save
    # can leave a stray .tmp file, but never a half-written credential file. The GUID keeps two
    # concurrent saves from writing the same temporary file.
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
    # (isProtected = $true, preserveInheritance = $false): stop inheriting permissions from the
    # folder and do not copy the inherited ones either, so the rule added below is the only one
    $acl.SetAccessRuleProtection($true, $false)
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($currentUser, 'FullControl', 'Allow')
    $acl.AddAccessRule($rule)
    [System.IO.File]::SetAccessControl($path, $acl)

    # No BOM and no newline: restic would otherwise read them as part of the password (it trims
    # surrounding whitespace, but a BOM is not whitespace)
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
    # The only reliable test of a DPAPI file is to decrypt it; the result never leaves here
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
<#
    .SYNOPSIS
    Deletes plain-text password files left behind by an interrupted cred-rotate.

    .DESCRIPTION
    Files created by New-TamiasSecretTempFile are deleted in a finally block, which does not
    run when the process is killed outright, so a plain-text password can be left on disk.
    Only leftovers older than -MinimumAge are removed: a younger file may belong to a rotation
    still running in another session (a key change normally takes seconds, but restic may wait
    for a slow or remote repository), and deleting it would make that rotation fail.

    .PARAMETER Directory
    The credential file's directory, where New-TamiasSecretTempFile creates its files.

    .PARAMETER MinimumAge
    How old a leftover must be before it is considered abandoned. Defaults to 2 hours.

    .OUTPUTS
    [System.Int32] Number of files removed.
#>
function Remove-StaleTamiasSecretTempFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Directory,

        [Parameter(Mandatory = $false)]
        [timespan]$MinimumAge = (New-TimeSpan -Hours 2)
    )

    $fullDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Directory)
    if (-not (Test-Path -LiteralPath $fullDirectory -PathType Container)) {
        return 0
    }

    $cutoff = (Get-Date) - $MinimumAge
    $staleFiles = @(
        Get-ChildItem -LiteralPath $fullDirectory -Filter '.tamias-*.secret.tmp' -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $cutoff }
    )

    $removed = 0
    foreach ($file in $staleFiles) {
        try {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
            $removed++
        }
        catch {
            Write-Warning "[Tamias] Could not remove leftover plain-text password file '$($file.FullName)': $($_.Exception.Message)"
        }
    }

    return $removed
}

<#
    .SYNOPSIS
    Prompts for a new password, optionally twice, and returns it as a SecureString.

    .DESCRIPTION
    -Twice asks a second time and refuses the password when the two entries differ. Use it
    when nothing else will ever hold a copy of what was typed - e.g. a recovery key whose
    password goes on paper: a typo there is only discovered when the key is needed, and then
    the key cannot open the repository. (cred-rotate needs no second prompt: the DPAPI file it
    saves holds exactly what was typed, typo included, so repository and credential still
    match.)

    .PARAMETER Prompt
    The text shown for the first prompt.

    .PARAMETER Twice
    Ask a second time and compare the two entries.

    .OUTPUTS
    [System.Security.SecureString] The password typed.
#>
function Read-TamiasNewPassword {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Prompt,

        [Parameter(Mandatory = $false)]
        [switch]$Twice
    )

    $first = Read-Host -AsSecureString -Prompt $Prompt
    if ($Twice) {
        $second = Read-Host -AsSecureString -Prompt 'Type the same password again to confirm'
        if (-not (Test-TamiasSecureStringEqual -First $first -Second $second)) {
            throw 'The two passwords typed do not match; nothing was changed.'
        }
    }
    return $first
}

<#
    .SYNOPSIS
    Compares two SecureStrings, case-sensitively, without keeping a plain-text copy.

    .DESCRIPTION
    A SecureString cannot be compared directly: -eq on two of them compares object identity,
    not content. Both are converted to plain text just for the comparison, and the copies are
    dropped right after, as everywhere else in Tamias. -ceq because passwords are
    case-sensitive (plain -eq ignores case in PowerShell).

    .PARAMETER First
    One of the values to compare.

    .PARAMETER Second
    The other value.

    .OUTPUTS
    [System.Boolean] $true when both hold the same text.
#>
function Test-TamiasSecureStringEqual {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [System.Security.SecureString]$First,

        [Parameter(Mandatory = $true)]
        [System.Security.SecureString]$Second
    )

    $firstPlain = ConvertFrom-SecureStringToPlain -SecureValue $First
    $secondPlain = ConvertFrom-SecureStringToPlain -SecureValue $Second
    $equal = ($firstPlain -ceq $secondPlain)
    $firstPlain = $null
    $secondPlain = $null
    return $equal
}

<#
    .SYNOPSIS
    Rejects a new repository password restic would store differently from what was typed.

    .DESCRIPTION
    restic reads a new password from a file ('--new-password-file') and trims surrounding
    whitespace from it. A password typed with a leading or trailing space would therefore not
    be the password the repository key ends up with - the person keeping it would hold the
    wrong one. An empty password is refused too.

    .PARAMETER SecureValue
    The new password.
#>
function Assert-TamiasNewPassword {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [System.Security.SecureString]$SecureValue
    )

    if ($null -eq $SecureValue -or $SecureValue.Length -le 0) {
        throw 'New password cannot be empty.'
    }

    $plainCheck = ConvertFrom-SecureStringToPlain -SecureValue $SecureValue
    $hasEdgeWhitespace = ($plainCheck -ne $plainCheck.Trim())
    # Drop the plain-text copy as soon as it has been checked
    $plainCheck = $null
    if ($hasEdgeWhitespace) {
        throw 'New password cannot start or end with whitespace: restic trims it when reading the new password, so the repository key would not match what was typed.'
    }
}
