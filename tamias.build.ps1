<#
    .SYNOPSIS
    Invoke-Build orchestration file handling linting, testing, module packaging, and artifacts build.

    .DESCRIPTION
    Invoke-Build runs "tasks"; 'task Name A, B, { ... }' means: run tasks A and B first, then
    this block. Each task runs at most once per build, so shared dependencies are not repeated.

        Default   -> Test
        Test      -> Analyze, then the Pester suites
        Stage     -> Clean, Test, then copy src\ to output\Tamias
        Package   -> Stage, then output\Tamias-<version>.zip and its .sha256
        Install   -> Stage, then copy to the user's module folder
        Uninstall    (removes what Install put there)
        Release   -> Test, then tools\Publish-TamiasRelease.ps1

    $BuildRoot is set by Invoke-Build to this file's folder. Inside tasks, Invoke-Build sets
    $ErrorActionPreference to 'Stop', so any error fails the build.
#>
param(
    # Release: overrides the bump type detected from the commits
    [ValidateSet('', 'Major', 'Minor', 'Patch')]
    [string]$BumpType = '',

    # Release: local clone of the Scoop bucket (default: $env:TAMIAS_SCOOP_BUCKET, then a
    # 'scoop-bucket' folder next to this clone)
    [string]$ScoopBucketPath = ''
)

task Default Test

task Clean {
    $buildDir = Join-Path -Path $BuildRoot -ChildPath 'output'
    if (Test-Path -Path $buildDir) {
        Remove-Item -Path $buildDir -Recurse -Force
    }
}

task Analyze {
    Write-Host "[Build] Running PSScriptAnalyzer static analysis..." -ForegroundColor Yellow
    $settings = Join-Path -Path $BuildRoot -ChildPath 'tests/PSScriptAnalyzer.Settings.psd1'
    # tools/ is analyzed too: it holds release-critical scripts (version bump/tagging) that the
    # test suite never executes, so static analysis is their only automated safety net
    $results = foreach ($folder in @('src', 'tools')) {
        Invoke-ScriptAnalyzer -Path (Join-Path -Path $BuildRoot -ChildPath $folder) -Settings $settings -Recurse
    }
    if ($results) {
        $results | Format-Table -AutoSize
        throw 'Static analysis failed with rule violations.'
    }
}

task Test Analyze, {
    Write-Host "[Build] Running Pester unit and integration tests..." -ForegroundColor Yellow
    $outputDir = Join-Path -Path $BuildRoot -ChildPath 'output'
    $null = New-Item -Path $outputDir -ItemType Directory -Force

    # Load a Pester that meets the shared minimum explicitly: Windows ships Pester 3.4.0 side by
    # side, and module auto-loading alone gives no guarantee about which version answers
    $dependencies = Import-PowerShellDataFile -Path (Join-Path -Path $BuildRoot -ChildPath 'tools/DevDependencies.psd1')
    Import-Module -Name Pester -MinimumVersion ([version]$dependencies.Pester) -Force -ErrorAction Stop

    $pesterConfig = New-PesterConfiguration
    $pesterConfig.Run.Path = @(
        (Join-Path -Path $BuildRoot -ChildPath 'tests/Unit'),
        (Join-Path -Path $BuildRoot -ChildPath 'tests/Integration')
    )
    $pesterConfig.Output.Verbosity = 'Detailed'

    # Throw instead of exit: Run.Exit calls 'exit' from inside Invoke-Build, which reported the
    # task as 'Done' despite failing tests. A thrown error fails this task - and therefore the
    # build and its process exit code - through Invoke-Build's normal error handling.
    $pesterConfig.Run.Exit = $false
    $pesterConfig.Run.Throw = $true

    # Emit a machine-readable results file so CI (or any other consumer) has something to
    # publish/parse beyond the console transcript.
    $pesterConfig.TestResult.Enabled = $true
    $pesterConfig.TestResult.OutputFormat = 'NUnitXml'
    $pesterConfig.TestResult.OutputPath = Join-Path -Path $outputDir -ChildPath 'TestResults.xml'

    Invoke-Pester -Configuration $pesterConfig
}

task Stage Clean, Test, {
    Write-Host "[Build] Staging module package for deployment..." -ForegroundColor Yellow
    # output\Tamias is exactly what gets installed and shipped; Clean ran first, so no file
    # deleted from src\ can linger in it
    $outputDir = Join-Path -Path $BuildRoot -ChildPath 'output/Tamias'
    $null = New-Item -Path $outputDir -ItemType Directory -Force
    Copy-Item -Path (Join-Path -Path $BuildRoot -ChildPath 'src/*') -Destination $outputDir -Recurse -Force
}

task Package Stage, {
    # Release archive for GitHub releases and the Scoop bucket: the module files at the root of
    # the zip (Scoop's psmodule install expects Tamias.psd1 there), plus a .sha256 file that
    # Scoop's autoupdate reads the hash from
    $manifest = Import-PowerShellDataFile -Path (Join-Path -Path $BuildRoot -ChildPath 'src/Tamias.psd1')
    $version = [string]$manifest.ModuleVersion
    $stagedModulePath = Join-Path -Path $BuildRoot -ChildPath 'output/Tamias'
    $zipPath = Join-Path -Path $BuildRoot -ChildPath "output/Tamias-$version.zip"
    Write-Host "[Build] Packaging Tamias $version into $zipPath..." -ForegroundColor Yellow

    if (Test-Path -LiteralPath $zipPath) {
        Remove-Item -LiteralPath $zipPath -Force
    }
    # ZipFile instead of Compress-Archive: Windows PowerShell 5.1's Compress-Archive writes
    # entry names with backslashes, which other unzip tools may not treat as folders
    Add-Type -AssemblyName 'System.IO.Compression.FileSystem'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($stagedModulePath, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)

    # The usual 'sha256sum' format: '<hash>  <file name>' (two spaces)
    $hash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    [System.IO.File]::WriteAllText("$zipPath.sha256", "$hash  Tamias-$version.zip`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[Build] SHA256 $hash" -ForegroundColor Green
}

# Windows PowerShell 5.1 derives its CurrentUser module path from the Documents folder,
# including when it is redirected (e.g. to OneDrive). The order of $env:PSModulePath is not a
# contract - profiles, Scoop or other tools may put another entry first.
function Get-TamiasUserInstallPath {
    $documentsPath = [Environment]::GetFolderPath('MyDocuments')
    if ([string]::IsNullOrWhiteSpace($documentsPath)) {
        throw 'Could not resolve the current user Documents folder.'
    }
    return (Join-Path -Path $documentsPath -ChildPath 'WindowsPowerShell\Modules\Tamias')
}

task Install Stage, {
    Write-Host "[Build] Installing Tamias for the current user..." -ForegroundColor Yellow
    $installPath = Get-TamiasUserInstallPath
    $userModulePath = Split-Path -Parent $installPath
    $stagedModulePath = Join-Path -Path $BuildRoot -ChildPath 'output/Tamias'

    # Replace, never merge: a file removed from the module must not survive in the install
    if (Test-Path -Path $installPath) {
        Remove-Item -Path $installPath -Recurse -Force
    }
    $null = New-Item -Path $userModulePath -ItemType Directory -Force
    Copy-Item -Path $stagedModulePath -Destination $userModulePath -Recurse -Force
    Write-Host "[Build] Tamias installed to $installPath" -ForegroundColor Green
}

task Uninstall {
    # Removes only what 'Install' put in place: the module folder. Credentials, job scripts,
    # logs and the downloaded restic under %LOCALAPPDATA%\Tamias are user data and are kept,
    # and so is any other copy (e.g. 'scoop install tamias'), which Scoop manages itself.
    $installPath = Get-TamiasUserInstallPath
    if (-not (Test-Path -LiteralPath $installPath -PathType Container)) {
        Write-Host "[Build] Tamias is not installed at $installPath; nothing to remove." -ForegroundColor Yellow
        return
    }
    # Never delete a folder that is not a Tamias module, whatever ended up at that path
    if (-not (Test-Path -LiteralPath (Join-Path -Path $installPath -ChildPath 'Tamias.psd1') -PathType Leaf)) {
        throw "'$installPath' does not contain Tamias.psd1; refusing to delete it."
    }

    Write-Host "[Build] Uninstalling Tamias from $installPath..." -ForegroundColor Yellow
    # Unload it from this session first, so nothing keeps running from the deleted files
    Get-Module -Name Tamias | Where-Object { $_.ModuleBase -eq $installPath } | Remove-Module -Force
    Remove-Item -LiteralPath $installPath -Recurse -Force
    Write-Host "[Build] Tamias removed from $installPath" -ForegroundColor Green

    $remaining = @(Get-Module -ListAvailable -Name Tamias | Where-Object { $_.ModuleBase -ne $installPath })
    foreach ($copy in $remaining) {
        Write-Host "[Build] Another copy stays installed: Tamias $($copy.Version) at $($copy.ModuleBase)" -ForegroundColor Cyan
    }

    # Scheduled jobs import Tamias by name: with no copy left, every run would fail
    $jobs = @(Get-ScheduledTask -TaskPath '\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'Tamias - *' })
    if ($jobs.Count -gt 0 -and $remaining.Count -eq 0) {
        Write-Warning ("[Build] {0} scheduled Tamias job(s) will now fail, since no Tamias is left to import: {1}. Remove them with 'tamias unschedule -JobName <name>' before uninstalling, or install Tamias again." -f $jobs.Count, (($jobs | ForEach-Object { $_.TaskName }) -join ', '))
    }
}

# Tests locally first, so a broken commit is never tagged and pushed; then the whole release.
# Resumable: after a failure, fix the cause and run it again (see tools/Publish-TamiasRelease.ps1).
task Release Test, {
    $releaseParams = @{ RepositoryRoot = $BuildRoot; BumpType = $BumpType }
    if ($ScoopBucketPath) { $releaseParams['ScoopBucketPath'] = $ScoopBucketPath }
    & (Join-Path -Path $BuildRoot -ChildPath 'tools/Publish-TamiasRelease.ps1') @releaseParams
}
