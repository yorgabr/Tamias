<#
    .SYNOPSIS
    Invoke-Build orchestration file handling linting, testing, module packaging, and artifacts build.
#>

# Tarefa padrão que dispara a suíte inteira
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
    $results = Invoke-ScriptAnalyzer -Path (Join-Path -Path $BuildRoot -ChildPath 'src') -Settings $settings -Recurse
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
    # publish/parse beyond the console transcript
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
