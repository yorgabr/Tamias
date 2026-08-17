<#
    .SYNOPSIS
    Locates or boots a local standalone Restic binary inside user-writable storage.

    .DESCRIPTION
    Scans systemic PATH environment variables and falls back to a isolated per-user installation
    dir (%LOCALAPPDATA%\Tamias\bin) to maintain full operational capability without local administrator rights.
    Downloaded binaries are validated against a pinned SHA256 checksum before use.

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
    $userBinDir = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Tamias\bin'
    $targetExe = Join-Path -Path $userBinDir -ChildPath 'restic.exe'

    if (-not (Test-Path -Path $targetExe)) {
        # Ensure target folder hierarchy exists in user scope
        $null = New-Item -Path $userBinDir -ItemType Directory -Force

        # Pin the exact release version and its official published SHA256 checksum so a
        # compromised mirror or MITM cannot substitute a malicious binary silently
        $resticVersion = '0.16.4'
        $resticUrl = "https://github.com/restic/restic/releases/download/v$resticVersion/restic_${resticVersion}_windows_amd64.zip"
        # Hash confirmed directly against the 'SHA256SUMS' file published alongside the
        # v0.16.4 GitHub release. If you bump $resticVersion, update this hash to match.
        $expectedSha256 = '911A1B84F2100D2AC691C0BB28955FD2AB65E76CB2DBE651B21F6072A508E2BE'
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
            $exeEntry = $zipArchive.Entries | Where-Object { $_.Name -eq 'restic.exe' } | Select-Object -First 1
            if ($exeEntry) {
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($exeEntry, $targetExe, $true)
            } else {
                throw 'Executable restic.exe was not located within the downloaded archive.'
            }
        }
        finally {
            $zipArchive.Dispose()
            if (Test-Path -Path $zipPath) {
                Remove-Item -Path $zipPath -Force
            }
        }
    }

    return $targetExe
}
