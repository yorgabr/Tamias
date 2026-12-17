<#
    Pinned restic release used when no restic.exe is on PATH. To upgrade, change both values
    together: the hash is the restic_<version>_windows_amd64.zip line of the SHA256SUMS file
    published with that GitHub release. A wrong hash fails safe - the download is refused.
#>
$script:TamiasResticVersion = '0.19.1'
$script:TamiasResticSha256 = 'DA948AD707ED690426473AABA2046CD61F8F90F6F0E7DAB6BE0D5796531DE67D'

<#
    .SYNOPSIS
    Locates or boots a local standalone Restic binary inside user-writable storage.

    .DESCRIPTION
    Scans systemic PATH environment variables and falls back to a isolated per-user installation
    (%LOCALAPPDATA%\Tamias\bin\<version>\restic.exe) to maintain full operational capability
    without local administrator rights. Downloaded binaries are validated against a pinned
    SHA256 checksum before use.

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

    # Search current system PATH first to leverage existing installations if available
    $systemBinary = Get-Command -Name 'restic.exe' -ErrorAction SilentlyContinue
    if ($systemBinary) {
        return $systemBinary.Source
    }

    # Fall back to localized user-profile storage path when administrative elevation is restricted
    $binRoot = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\bin'
    $userBinDir = Join-Path -Path $binRoot -ChildPath $script:TamiasResticVersion
    $targetExe = Join-Path -Path $userBinDir -ChildPath 'restic.exe'

    if (-not (Test-Path -Path $targetExe)) {
        # Ensure target folder hierarchy exists in user scope
        $null = New-Item -Path $userBinDir -ItemType Directory -Force

        # Pin the exact release version and its official published SHA256 checksum so a
        # compromised mirror or MITM cannot substitute a malicious binary silently
        $resticVersion = $script:TamiasResticVersion
        $resticUrl = "https://github.com/restic/restic/releases/download/v$resticVersion/restic_${resticVersion}_windows_amd64.zip"
        $expectedSha256 = $script:TamiasResticSha256
        $zipPath = Join-Path -Path $userBinDir -ChildPath 'restic.zip'

        # Force TLS 1.2 explicitly: older .NET Framework / Windows 11 builds may otherwise
        # negotiate a weaker protocol or fail the handshake entirely against GitHub's endpoint
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        # Use standard WebClient to work around ExecutionPolicies or missing PowerShell Core web cmdlets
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

        # Native .NET Framework assembly expansion compatible with PowerShell 5.1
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
        # is skipped silently and removed on a later install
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
