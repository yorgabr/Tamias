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
    Write-Host "[Build] Running Pester 5+ unit tests with 100% mocked I/O..." -ForegroundColor Yellow
    $outputDir = Join-Path -Path $BuildRoot -ChildPath 'output'
    $null = New-Item -Path $outputDir -ItemType Directory -Force

    $pesterConfig = New-PesterConfiguration
    $pesterConfig.Run.Path = Join-Path -Path $BuildRoot -ChildPath 'tests/Unit'
    $pesterConfig.Output.Verbosity = 'Detailed'
    $pesterConfig.Run.Exit = $true

    # Emit a machine-readable results file so CI (or any other consumer) has something to
    # publish/parse beyond the console transcript.
    $pesterConfig.TestResult.Enabled = $true
    $pesterConfig.TestResult.OutputFormat = 'NUnitXml'
    $pesterConfig.TestResult.OutputPath = Join-Path -Path $outputDir -ChildPath 'TestResults.xml'

    $res = Invoke-Pester -Configuration $pesterConfig
}

task Stage Clean, Test, {
    Write-Host "[Build] Staging module package for deployment..." -ForegroundColor Yellow
    $outputDir = Join-Path -Path $BuildRoot -ChildPath 'output/Tamias'
    $null = New-Item -Path $outputDir -ItemType Directory -Force
    Copy-Item -Path (Join-Path -Path $BuildRoot -ChildPath 'src/*') -Destination $outputDir -Recurse -Force
}

task Install Stage, {
    Write-Host "[Build] Installing Tamias for the current user..." -ForegroundColor Yellow
    $userModulePath = ($env:PSModulePath -split [IO.Path]::PathSeparator | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($userModulePath)) {
        throw 'Could not determine the current user module path from PSModulePath.'
    }

    $installPath = Join-Path -Path $userModulePath -ChildPath 'Tamias'
    $stagedModulePath = Join-Path -Path $BuildRoot -ChildPath 'output/Tamias'

    if (Test-Path -Path $installPath) {
        Remove-Item -Path $installPath -Recurse -Force
    }
    $null = New-Item -Path $userModulePath -ItemType Directory -Force
    Copy-Item -Path $stagedModulePath -Destination $userModulePath -Recurse -Force
    Write-Host "[Build] Tamias installed to $installPath" -ForegroundColor Green
}
