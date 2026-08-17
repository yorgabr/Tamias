<#
    .SYNOPSIS
    Bumps the Tamias module version by inspecting Conventional Commit history, and keeps
    both version sources (Tamias.psd1 and Get-TamiasVersion) in sync.

    .DESCRIPTION
    Determines the release type by scanning commits since the last annotated git tag:
      - Any commit with a '!' before the colon (e.g. 'feat!: ...') or a 'BREAKING CHANGE:'
        footer -> Major
      - Any 'feat:' commit (and no breaking change) -> Minor
      - Any 'fix:' commit (and no feat/breaking change) -> Patch
      - Only 'docs:', 'chore:', 'style:', 'test:', etc. -> no automatic bump; pass -BumpType
        explicitly if you want to release anyway (e.g. a docs-only release)

    If no prior tag exists, the entire history is scanned (first release).

    This mirrors (and was validated against) the same classification logic prototyped and
    tested against a real git history before this script was written - see the project's
    commit history/PR discussion for the validation transcript.

    .PARAMETER BumpType
    Overrides auto-detection. One of 'Major', 'Minor', 'Patch'.

    .PARAMETER CreateTag
    Creates an annotated git tag 'vX.Y.Z' after committing the version bump.

    .PARAMETER Commit
    Commits the version-file changes with message 'chore(release): vX.Y.Z'.
    Required for -CreateTag (a tag needs something committed to point at).

    .PARAMETER AllowDirty
    Bypasses the clean-working-tree check. Off by default so a version bump never gets
    silently mixed into an unrelated in-progress change.

    .EXAMPLE
    # Preview only - shows detected bump type and new version, changes nothing
    .\Update-TamiasVersion.ps1 -WhatIf

    .EXAMPLE
    # Auto-detect from commit history, write the version files, commit, and tag
    .\Update-TamiasVersion.ps1 -Commit -CreateTag

    .EXAMPLE
    # Force a Major bump regardless of what the commit history alone would suggest
    .\Update-TamiasVersion.ps1 -BumpType Major -Commit -CreateTag
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Major', 'Minor', 'Patch')]
    [string]$BumpType,

    [Parameter(Mandatory = $false)]
    [switch]$CreateTag,

    [Parameter(Mandatory = $false)]
    [switch]$Commit,

    [Parameter(Mandatory = $false)]
    [switch]$AllowDirty
)

# Resolve repo paths relative to this script's location (tools/) rather than the caller's
# current directory, so it works the same regardless of where it's invoked from
$repoRoot = Split-Path -Parent $PSScriptRoot
$psd1Path = Join-Path -Path $repoRoot -ChildPath 'src\Tamias.psd1'
$invokeTamiasPath = Join-Path -Path $repoRoot -ChildPath 'src\Public\Invoke-Tamias.ps1'

if (-not (Test-Path -Path $psd1Path)) {
    throw "Could not find '$psd1Path'. Run this script from within the Tamias repository (tools\Update-TamiasVersion.ps1)."
}

if ($CreateTag -and -not $Commit) {
    throw 'Parameter -CreateTag requires -Commit (a tag needs a commit to point at).'
}

# Guard against mixing a version bump into an unrelated in-progress change, unless the
# caller explicitly opts out
if (-not $AllowDirty) {
    $dirtyStatus = git -C $repoRoot status --porcelain
    if ($LASTEXITCODE -ne 0) {
        throw 'Not inside a git repository (or git is not on PATH). Use -AllowDirty to skip this check if that is expected.'
    }
    if ($dirtyStatus) {
        throw "Working tree has uncommitted changes. Commit or stash them first, or re-run with -AllowDirty if this is intentional.`n$dirtyStatus"
    }
}

<#
    .SYNOPSIS
    Classifies a set of Conventional Commit subject/body pairs into a SemVer bump level.
#>
function Get-ConventionalCommitBumpType {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Commits
    )

    $hasBreaking = $false
    $hasFeat = $false
    $hasFix = $false

    foreach ($commit in $Commits) {
        if ($commit.Subject -match '^\w+(\([^)]*\))?!:') { $hasBreaking = $true }
        if ($commit.Body -match 'BREAKING[ -]CHANGE:') { $hasBreaking = $true }
        if ($commit.Subject -match '^feat(\([^)]*\))?:') { $hasFeat = $true }
        if ($commit.Subject -match '^fix(\([^)]*\))?:') { $hasFix = $true }
    }

    if ($hasBreaking) { return 'Major' }
    if ($hasFeat) { return 'Minor' }
    if ($hasFix) { return 'Patch' }
    return $null
}

<#
    .SYNOPSIS
    Retrieves commit subject/body pairs since the given tag (or the full history if no
    tag is supplied), as an array of objects with Subject/Body properties.
#>
function Get-CommitsSinceTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$SinceTag
    )

    $range = if ($SinceTag) { "$SinceTag..HEAD" } else { 'HEAD' }
    $hashes = git -C $repoRoot log $range --pretty=format:'%H' 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $hashes) {
        return @()
    }

    $results = @()
    foreach ($hash in $hashes) {
        $subject = git -C $repoRoot log -1 --pretty=%s $hash
        $body = git -C $repoRoot log -1 --pretty=%b $hash
        $results += [PSCustomObject]@{ Subject = $subject; Body = $body }
    }
    return $results
}

# Discover the last release tag, if any (first release has none)
$lastTag = git -C $repoRoot describe --tags --abbrev=0 2>$null
if ($LASTEXITCODE -ne 0) {
    $lastTag = $null
    Write-Host '[Bump] No prior tag found; treating this as the first release and scanning full history.' -ForegroundColor Yellow
} else {
    Write-Host "[Bump] Last tag: $lastTag" -ForegroundColor Cyan
}

$commits = Get-CommitsSinceTag -SinceTag $lastTag

if (-not $BumpType) {
    $BumpType = Get-ConventionalCommitBumpType -Commits $commits
    if (-not $BumpType) {
        throw "No 'feat:', 'fix:', or breaking-change commits found since '$lastTag'. Nothing to release automatically - pass -BumpType explicitly if you want to release anyway (e.g. a docs-only release)."
    }
    Write-Host "[Bump] Auto-detected bump type from $($commits.Count) commit(s): $BumpType" -ForegroundColor Cyan
} else {
    Write-Host "[Bump] Using explicit -BumpType override: $BumpType" -ForegroundColor Cyan
}

# Read the current version via Import-PowerShellDataFile (restricted-language parser -
# never executes arbitrary code from the .psd1, unlike dot-sourcing or Invoke-Expression)
$manifest = Import-PowerShellDataFile -Path $psd1Path
$currentVersion = [version]$manifest.ModuleVersion

$newVersion = switch ($BumpType) {
    'Major' { [version]::new($currentVersion.Major + 1, 0, 0) }
    'Minor' { [version]::new($currentVersion.Major, $currentVersion.Minor + 1, 0) }
    'Patch' { [version]::new($currentVersion.Major, $currentVersion.Minor, $currentVersion.Build + 1) }
}

Write-Host "[Bump] $currentVersion -> $newVersion" -ForegroundColor Green

if (-not $PSCmdlet.ShouldProcess("$psd1Path, $invokeTamiasPath", "Bump version to $newVersion")) {
    return
}

# Update Tamias.psd1's ModuleVersion via a scoped regex replace rather than re-serializing
# the hashtable, so comments/formatting/key order in the manifest are preserved untouched
$psd1Content = Get-Content -Path $psd1Path -Raw
$psd1Pattern = "(ModuleVersion\s*=\s*')$([regex]::Escape($currentVersion.ToString()))(')"
$psd1Matches = [regex]::Matches($psd1Content, $psd1Pattern)
if ($psd1Matches.Count -ne 1) {
    throw "Expected exactly one ModuleVersion match in '$psd1Path' but found $($psd1Matches.Count). Aborting without writing to avoid a wrong or partial edit."
}
$updatedPsd1 = [regex]::Replace($psd1Content, $psd1Pattern, "`${1}$newVersion`$2")
Set-Content -Path $psd1Path -Value $updatedPsd1 -NoNewline

# Update the hardcoded version returned by Get-TamiasVersion, scoped to that function's
# body specifically (DOTALL match anchored on the function name) so a similar-looking
# version string elsewhere in the file (e.g. an .EXAMPLE block) can never be touched
$invokeTamiasContent = Get-Content -Path $invokeTamiasPath -Raw
$fnPattern = "(function Get-TamiasVersion.*?return ')$([regex]::Escape($currentVersion.ToString()))(')"
$fnMatches = [regex]::Matches($invokeTamiasContent, $fnPattern, [Text.RegularExpressions.RegexOptions]::Singleline)
if ($fnMatches.Count -ne 1) {
    throw "Expected exactly one Get-TamiasVersion return-value match in '$invokeTamiasPath' but found $($fnMatches.Count). Aborting without writing to avoid a wrong or partial edit."
}
$updatedInvokeTamias = [regex]::Replace($invokeTamiasContent, $fnPattern, "`${1}$newVersion`$2", [Text.RegularExpressions.RegexOptions]::Singleline)
Set-Content -Path $invokeTamiasPath -Value $updatedInvokeTamias -NoNewline

Write-Host "[Bump] Updated ModuleVersion in Tamias.psd1 and the return value in Get-TamiasVersion." -ForegroundColor Green

if ($Commit) {
    if ($PSCmdlet.ShouldProcess("git commit", "chore(release): v$newVersion")) {
        git -C $repoRoot add -- $psd1Path $invokeTamiasPath
        git -C $repoRoot commit -m "chore(release): v$newVersion"
        if ($LASTEXITCODE -ne 0) {
            throw 'git commit failed. Check the output above.'
        }
    }
}

if ($CreateTag) {
    if ($PSCmdlet.ShouldProcess("git tag", "v$newVersion")) {
        git -C $repoRoot tag -a "v$newVersion" -m "v$newVersion"
        if ($LASTEXITCODE -ne 0) {
            throw 'git tag failed. Check the output above.'
        }
        Write-Host "[Bump] Created annotated tag v$newVersion. Push it explicitly when ready: git push origin v$newVersion" -ForegroundColor Green
    }
}

return $newVersion
