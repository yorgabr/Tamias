<#
    .SYNOPSIS
    Locates or boots a local standalone Restic binary inside user-writable storage.

    .DESCRIPTION
    Scans systemic PATH environment variables and falls back to a isolated per-user installation 
    dir (%LOCALAPPDATA%\Tamias\bin) to maintain full operational capability without local administrator rights.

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

        # Fetch official static x64 Windows binary asset from GitHub release mirrors
        $resticUrl = 'https://github.com/restic/restic/releases/download/v0.16.4/restic_0.16.4_windows_amd64.zip'
        $zipPath = Join-Path -Path $userBinDir -ChildPath 'restic.zip'

        # Use standard WebClient to work around ExecutionPolicies or missing PowerShell Core web cmdlets
        $webClient = New-Object System.Net.WebClient
        $webClient.DownloadFile($resticUrl, $zipPath)

        # Native .NET Framework assembly expansion compatible with PowerShell 5.1
        Add-Type -AssemblyName 'System.IO.Compression.FileSystem'
        $zipArchive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
        try {
            $exeEntry = $zipArchive.Entries | Where-Name { $_.Name -eq 'restic.exe' } | Select-Object -First 1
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