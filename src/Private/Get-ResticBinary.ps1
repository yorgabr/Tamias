<#
    Pinned restic release used when no restic.exe is on PATH. To upgrade, change both values
    together: the hash is the restic_<version>_windows_amd64.zip line of the SHA256SUMS file
    published with that GitHub release. A wrong hash fails safe - the download is refused.

    Why pin at all: Tamias downloads and runs an executable on the user's behalf. Pinning an
    exact version and its hash means that what runs is exactly the file that was reviewed, even
    if the download were tampered with on the way. $script: variables live for the whole
    module, so the tests can read them too.
#>
$script:TamiasResticVersion = '0.19.1'
$script:TamiasResticSha256 = 'DA948AD707ED690426473AABA2046CD61F8F90F6F0E7DAB6BE0D5796531DE67D'

<#
    .SYNOPSIS
    Locates or boots a local standalone Restic binary inside user-writable storage.

    .DESCRIPTION
    Uses a restic.exe found on PATH when there is one (for example from 'scoop install restic'),
    because the user chose and maintains that copy. Otherwise it downloads the pinned release
    into a per-user folder (%LOCALAPPDATA%\Tamias\bin\<version>\restic.exe), which needs no
    administrator rights. A downloaded archive is checked against the pinned SHA256 checksum
    before anything is extracted from it.

    Each pinned version gets its own folder, so upgrading Tamias also upgrades the restic it
    downloaded: a cached binary of an older pin is never reused. After a successful install,
    binaries of other pins (including the pre-versioned %LOCALAPPDATA%\Tamias\bin\restic.exe)
    are removed; one still in use by a running job is simply left for next time.

    .OUTPUTS
    [System.String] Path to verified executable.
#>
function Get-ResticBinary {
    [CmdletBinding()]
    param()

    # A restic.exe on PATH wins: its version is the user's choice (Tamias needs 0.16 or later)
    $systemBinary = Get-Command -Name 'restic.exe' -ErrorAction SilentlyContinue
    if ($systemBinary) {
        return $systemBinary.Source
    }

    # Otherwise use (or create) the per-user copy of the pinned version
    $binRoot = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\bin'
    $userBinDir = Join-Path -Path $binRoot -ChildPath $script:TamiasResticVersion
    $targetExe = Join-Path -Path $userBinDir -ChildPath 'restic.exe'

    if (-not (Test-Path -Path $targetExe)) {
        # Ensure target folder hierarchy exists in user scope
        $null = New-Item -Path $userBinDir -ItemType Directory -Force

        # The URL is built from the pinned version; the pinned hash is what the download must
        # match, so a tampered or wrong file can never be run silently
        $resticVersion = $script:TamiasResticVersion
        $resticUrl = "https://github.com/restic/restic/releases/download/v$resticVersion/restic_${resticVersion}_windows_amd64.zip"
        $expectedSha256 = $script:TamiasResticSha256
        $zipPath = Join-Path -Path $userBinDir -ChildPath 'restic.zip'

        # Windows PowerShell 5.1 runs on .NET Framework, which depending on the installed version
        # and registry settings may still offer only TLS 1.0/1.1 - and GitHub refuses both.
        # Note that this setting applies to the whole PowerShell process, not just this call.
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        # WebClient instead of Invoke-WebRequest: in 5.1, Invoke-WebRequest redraws a progress
        # bar for every chunk (making large downloads very slow) and depends on Internet
        # Explorer's engine unless -UseBasicParsing is given
        $webClient = New-Object System.Net.WebClient
        try {
            $webClient.DownloadFile($resticUrl, $zipPath)
        }
        finally {
            $webClient.Dispose()
        }

        # Verify downloaded archive integrity against the pinned checksum before ever extracting it
        $actualSha256 = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash
        if ($actualSha256 -ne $expectedSha256) {
            Remove-Item -Path $zipPath -Force -ErrorAction SilentlyContinue
            throw "Restic download integrity check failed. Expected SHA256 '$expectedSha256' but got '$actualSha256'. Aborting to avoid executing an unverified binary."
        }

        # Open the zip with .NET instead of Expand-Archive, to extract just the one executable
        # straight to its final name
        Add-Type -AssemblyName 'System.IO.Compression.FileSystem'
        $zipArchive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
        try {
            # Release archives name the binary restic_<version>_windows_amd64.exe (older ones:
            # restic.exe); take the single .exe whatever it is called
            $exeEntry = $zipArchive.Entries | Where-Object { $_.Name -like 'restic*.exe' } | Select-Object -First 1
            if ($exeEntry) {
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($exeEntry, $targetExe, $true)
            } else {
                throw 'No restic executable was found in the downloaded archive.'
            }
        }
        finally {
            $zipArchive.Dispose()
            if (Test-Path -Path $zipPath) {
                Remove-Item -Path $zipPath -Force
            }
        }

        # Binaries of other pins are dead weight now; a locked one (a job still running it)
        # is skipped silently and removed on a later install. Only folders named like a
        # version (x.y.z) are touched, never anything else a user may have put there.
        $legacyExe = Join-Path -Path $binRoot -ChildPath 'restic.exe'
        if (Test-Path -LiteralPath $legacyExe -PathType Leaf) {
            Remove-Item -LiteralPath $legacyExe -Force -ErrorAction SilentlyContinue
        }
        Get-ChildItem -LiteralPath $binRoot -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' -and $_.Name -ne $script:TamiasResticVersion } |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }

    return $targetExe
}
