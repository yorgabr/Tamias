# Minimum versions of the development dependencies - the single source of truth read by both
# tools/Initialize-DevEnvironment.ps1 (what to install) and tamias.build.ps1 (what to load).
@{
    # Run.Throw, which tamias.build.ps1 relies on to fail the build on test failures, was added
    # in Pester 5.2.0. Windows 10/11 also ship Pester 3.4.0, which must never be accepted.
    Pester           = '5.2.0'

    # No known minimum: any installed version is accepted.
    PSScriptAnalyzer = '0.0.0'
    InvokeBuild      = '0.0.0'
}
