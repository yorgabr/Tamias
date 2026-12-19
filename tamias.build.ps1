<#
    .SYNOPSIS
    Invoke-Build orchestration file handling linting, testing, module packaging, and artifacts build.
#>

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

    $hash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    [System.IO.File]::WriteAllText("$zipPath.sha256", "$hash  Tamias-$version.zip`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[Build] SHA256 $hash" -ForegroundColor Green
}

task Install Stage, {
    Write-Host "[Build] Installing Tamias for the current user..." -ForegroundColor Yellow
    # Windows PowerShell 5.1 derives its CurrentUser module path from the Documents folder,
    # including when it is redirected (e.g. to OneDrive). The order of $env:PSModulePath is not
    # a contract - profiles, Scoop or other tools may put another entry first.
    $documentsPath = [Environment]::GetFolderPath('MyDocuments')
    if ([string]::IsNullOrWhiteSpace($documentsPath)) {
        throw 'Could not resolve the current user Documents folder.'
    }
    $userModulePath = Join-Path -Path $documentsPath -ChildPath 'WindowsPowerShell\Modules'

    $installPath = Join-Path -Path $userModulePath -ChildPath 'Tamias'
    $stagedModulePath = Join-Path -Path $BuildRoot -ChildPath 'output/Tamias'

    if (Test-Path -Path $installPath) {
        Remove-Item -Path $installPath -Recurse -Force
    }
    $null = New-Item -Path $userModulePath -ItemType Directory -Force
    Copy-Item -Path $stagedModulePath -Destination $userModulePath -Recurse -Force
    Write-Host "[Build] Tamias installed to $installPath" -ForegroundColor Green
}
