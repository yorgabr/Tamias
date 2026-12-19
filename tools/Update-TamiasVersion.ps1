<#
    .SYNOPSIS
    Calculates the next SemVer version from Conventional Commit history and tags a commit
    with it.

    .DESCRIPTION
    Determines the release type by scanning commits between the last tag reachable from the
    target commit and the target itself (HEAD by default, or -Commit if specified):
      - Any commit with a '!' before the colon (e.g. 'feat!: ...') or a 'BREAKING CHANGE:'
        footer -> Major
      - Any 'feat:' commit (and no breaking change) -> Minor
      - Any 'fix:' commit (and no feat/breaking change) -> Patch
      - Only 'docs:', 'chore:', 'style:', 'test:', etc. -> no automatic bump; pass -BumpType
        explicitly if you want to tag anyway

    By default this ONLY creates an annotated git tag; it touches no files and never pushes.
    Pass -UpdateManifest to also set ModuleVersion in src\Tamias.psd1 - the single source of
    truth, since Get-TamiasVersion reads it at runtime - and commit that change before tagging.
    -UpdateManifest is only valid when tagging HEAD: syncing requires a new commit, and this
    tool never rewrites an already-existing one.

    .PARAMETER BumpType
    Overrides auto-detection. One of 'Major', 'Minor', 'Patch'.

    .PARAMETER Commit
    The commit-ish to tag. Defaults to 'HEAD'.

    .PARAMETER UpdateManifest
    Also updates ModuleVersion in Tamias.psd1 and commits it ('chore(release): vX.Y.Z')
    before tagging. Only valid when tagging HEAD.

    .PARAMETER AllowDirty
    Bypasses the clean-working-tree check that applies when -UpdateManifest is used.

    .EXAMPLE
    # Preview only - shows the detected bump type and the tag that would be created
    .\tools\Update-TamiasVersion.ps1 -WhatIf

    .EXAMPLE
    # Calculate from commits since the last tag, sync the manifest, commit and tag HEAD
    .\tools\Update-TamiasVersion.ps1 -UpdateManifest

    .EXAMPLE
    # Tag a specific earlier commit instead of HEAD (no manifest sync possible)
    .\tools\Update-TamiasVersion.ps1 -Commit abc1234

    .EXAMPLE
    # Force a Major bump regardless of what the commit history alone would suggest
    .\tools\Update-TamiasVersion.ps1 -BumpType Major -UpdateManifest
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Major', 'Minor', 'Patch')]
    [string]$BumpType,

    [Parameter(Mandatory = $false)]
    [string]$Commit = 'HEAD',

    [Parameter(Mandatory = $false)]
    [switch]$UpdateManifest,

    [Parameter(Mandatory = $false)]
    [switch]$AllowDirty
)

# No script-wide $ErrorActionPreference = 'Stop' on purpose: in Windows PowerShell 5.1 it turns
# any stderr line from a redirected native command (git ... 2>$null) into a terminating error.
# Failures are checked explicitly through $LASTEXITCODE instead.

# Resolve paths relative to this script (tools\), not the caller's current directory
$repoRoot = Split-Path -Parent $PSScriptRoot
$psd1Path = Join-Path -Path $repoRoot -ChildPath 'src\Tamias.psd1'

if (-not (Test-Path -Path $psd1Path)) {
    throw "Could not find '$psd1Path'. Run this script from within the Tamias repository (tools\Update-TamiasVersion.ps1)."
}

# Syncing the manifest commits on top of the target, which only makes sense for the branch tip
if ($UpdateManifest -and $Commit -ne 'HEAD') {
    throw '-UpdateManifest is only valid when tagging HEAD (the default). Rewriting an already-existing commit is not something this tool will do.'
}

# Resolve the target to a concrete hash up front so every later git call uses the same commit
$targetHash = git -C $repoRoot rev-parse --verify "$Commit^{commit}" 2>$null
if ($LASTEXITCODE -ne 0 -or -not $targetHash) {
    throw "'$Commit' does not resolve to a valid commit in this repository."
}

if ($UpdateManifest -and -not $AllowDirty) {
    $dirtyStatus = git -C $repoRoot status --porcelain
    if ($dirtyStatus) {
        throw "Working tree has uncommitted changes. Commit or stash them first, or re-run with -AllowDirty if this is intentional.`n$($dirtyStatus -join "`n")"
    }
}

<#
    .SYNOPSIS
    Classifies Conventional Commit subject/body pairs into a SemVer bump level.

    .PARAMETER Commits
    Objects with Subject and Body properties.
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

    # Conventional Commits: 'type(optional scope): description'. A '!' right before the colon
    # ('feat!:', 'fix(api)!:') or a 'BREAKING CHANGE:' footer marks a breaking change.
    foreach ($item in $Commits) {
        if ($item.Subject -match '^\w+(\([^)]*\))?!:') { $hasBreaking = $true }
        if ($item.Body -match 'BREAKING[ -]CHANGE:') { $hasBreaking = $true }
        if ($item.Subject -match '^feat(\([^)]*\))?:') { $hasFeat = $true }
        if ($item.Subject -match '^fix(\([^)]*\))?:') { $hasFix = $true }
    }

    if ($hasBreaking) { return 'Major' }
    if ($hasFeat) { return 'Minor' }
    if ($hasFix) { return 'Patch' }
    return $null
}

<#
    .SYNOPSIS
    Returns commit subject/body pairs between a tag (exclusive) and a target commit
    (inclusive), or the full history reachable from the target when no tag is given.

    .PARAMETER SinceTag
    The last release tag, or $null for the first release.

    .PARAMETER Target
    The commit hash being tagged.
#>
function Get-CommitsInRange {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$SinceTag,

        [Parameter(Mandatory = $true)]
        [string]$Target
    )

    # 'A..B' means: commits reachable from B but not from A - i.e. everything since the tag
    $range = if ($SinceTag) { "$SinceTag..$Target" } else { $Target }
    $hashes = git -C $repoRoot log $range --pretty=format:'%H' 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $hashes) {
        return @()
    }

    $results = @()
    foreach ($hash in $hashes) {
        $subject = git -C $repoRoot log -1 --pretty=%s $hash
        $body = (git -C $repoRoot log -1 --pretty=%b $hash) -join "`n"
        $results += [PSCustomObject]@{ Subject = $subject; Body = $body }
    }
    return $results
}

# Last tag reachable from the TARGET (not always HEAD): tagging an older commit must only
# consider history up to that commit
$lastTag = git -C $repoRoot describe --tags --abbrev=0 $targetHash 2>$null
if ($LASTEXITCODE -ne 0) {
    $lastTag = $null
    Write-Host "[Bump] No tag reachable from '$Commit'; scanning full history up to it (first release)." -ForegroundColor Yellow
} else {
    Write-Host "[Bump] Last tag reachable from '$Commit': $lastTag" -ForegroundColor Cyan
}

# @() keeps an empty range as an empty array; a bare empty return would arrive as $null and
# fail to bind to the mandatory -Commits parameter below
$commits = @(Get-CommitsInRange -SinceTag $lastTag -Target $targetHash)

# A separate variable on purpose: -BumpType keeps its ValidateSet after binding, so assigning
# it an empty detection result would raise a ValidationMetadataException of its own
$effectiveBumpType = $BumpType
if (-not $effectiveBumpType) {
    $effectiveBumpType = Get-ConventionalCommitBumpType -Commits $commits
    if (-not $effectiveBumpType) {
        throw "No 'feat:', 'fix:' or breaking-change commits found between '$lastTag' and '$Commit'. Nothing to tag automatically - pass -BumpType explicitly to tag anyway."
    }
    Write-Host "[Bump] Auto-detected bump type from $($commits.Count) commit(s): $effectiveBumpType" -ForegroundColor Cyan
} else {
    Write-Host "[Bump] Using explicit -BumpType override: $effectiveBumpType" -ForegroundColor Cyan
}

# Baseline: the last tag's version; fall back to the manifest for the very first release
$manifestVersion = [version](Import-PowerShellDataFile -Path $psd1Path).ModuleVersion
if ($lastTag -and $lastTag -match '^v?(?<ver>\d+\.\d+\.\d+)$') {
    $currentVersion = [version]$Matches['ver']
} else {
    $currentVersion = $manifestVersion
    if ($lastTag) {
        Write-Warning "Tag '$lastTag' doesn't look like 'vX.Y.Z'; using Tamias.psd1's ModuleVersion ($manifestVersion) as the baseline."
    }
}

$newVersion = switch ($effectiveBumpType) {
    'Major' { New-Object System.Version -ArgumentList ($currentVersion.Major + 1), 0, 0 }
    'Minor' { New-Object System.Version -ArgumentList $currentVersion.Major, ($currentVersion.Minor + 1), 0 }
    'Patch' { New-Object System.Version -ArgumentList $currentVersion.Major, $currentVersion.Minor, ($currentVersion.Build + 1) }
}
$newTag = "v$newVersion"

Write-Host "[Bump] $currentVersion -> $newVersion (tag $newTag on $($targetHash.Substring(0, 8)))" -ForegroundColor Green

# Never silently move an existing tag
$existingTag = git -C $repoRoot rev-parse --verify --quiet "refs/tags/$newTag" 2>$null
if ($LASTEXITCODE -eq 0) {
    throw "Tag '$newTag' already exists (pointing at $existingTag). Delete it first if you really mean to move it: git tag -d $newTag"
}

$actionText = if ($UpdateManifest) { "Set ModuleVersion to $newVersion, commit, and create tag $newTag" } else { "Create tag $newTag on $($targetHash.Substring(0, 8))" }
if (-not $PSCmdlet.ShouldProcess($repoRoot, $actionText)) {
    return
}

if ($UpdateManifest) {
    # Scoped regex replace instead of re-serializing the hashtable, so comments, formatting and
    # line endings in the manifest stay untouched; abort unless exactly one match is found
    $psd1Content = [System.IO.File]::ReadAllText($psd1Path)
    $psd1Pattern = "(ModuleVersion\s*=\s*')$([regex]::Escape($manifestVersion.ToString()))(')"
    $psd1Matches = [regex]::Matches($psd1Content, $psd1Pattern)
    if ($psd1Matches.Count -ne 1) {
        throw "Expected exactly one ModuleVersion '$manifestVersion' in '$psd1Path' but found $($psd1Matches.Count). Aborting without writing."
    }
    $updatedPsd1 = [regex]::Replace($psd1Content, $psd1Pattern, "`${1}$newVersion`$2")
    # ReadAllText drops the UTF-8 BOM from the text it returns, so the encoding passed here
    # decides whether the file keeps one. Windows PowerShell 5.1 reads a BOM-less .psd1 as ANSI,
    # so the manifest is written WITH a BOM, like every PowerShell file in this repository.
    [System.IO.File]::WriteAllText($psd1Path, $updatedPsd1, (New-Object System.Text.UTF8Encoding($true)))

    git -C $repoRoot add -- $psd1Path
    git -C $repoRoot commit -m "chore(release): $newTag"
    if ($LASTEXITCODE -ne 0) {
        throw 'git commit failed. Check the output above.'
    }

    # The release commit just created is the real target to tag
    $targetHash = git -C $repoRoot rev-parse HEAD
    Write-Host "[Bump] Committed manifest update as $($targetHash.Substring(0, 8))." -ForegroundColor Green
}

git -C $repoRoot tag -a $newTag -m $newTag $targetHash
if ($LASTEXITCODE -ne 0) {
    throw 'git tag failed. Check the output above.'
}

Write-Host "[Bump] Created annotated tag $newTag. Push it when ready: git push origin $newTag" -ForegroundColor Green
return $newTag
