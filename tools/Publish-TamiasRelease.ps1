<#
    .SYNOPSIS
    Releases Tamias end to end: version bump, tag, GitHub release, Scoop bucket update and,
    when Tamias is installed through Scoop here, the local upgrade.

    .DESCRIPTION
    Runs every step of the release in order and stops at the first one that leaves the happy
    path, saying what went wrong and how to continue:

      1. Preflight: on the default branch, clean tree, not behind origin, gh signed in, Scoop
         present, bucket clone clean and up to date.
      2. Version: bump with tools\Update-TamiasVersion.ps1 -UpdateManifest (commit + tag).
      3. Push: branch and tag in one atomic push, which starts .github\workflows\release.yml.
      4. CI: waits for that workflow run and fails if it fails.
      5. Release: checks that the GitHub release carries the zip and its .sha256.
      6. Bucket: runs Scoop's checkver -Update, verifies version, URL and hash against the
         release, then commits and pushes bucket\tamias.json.
      7. Local: if Tamias is installed through Scoop on this machine, updates it and checks the
         installed version.

    It is resumable: every step first checks whether it is already done. After a failure, fix
    the cause and run it again; a HEAD that is already a tagged 'chore(release): vX.Y.Z' commit
    is released as that version instead of being bumped a second time.

    Native commands are checked through $LASTEXITCODE and their stderr is never redirected:
    under Invoke-Build's ErrorActionPreference 'Stop', Windows PowerShell 5.1 turns redirected
    native stderr into a terminating error. The bump tool and Scoop's checkver, which do
    redirect, run in a child powershell.exe for the same reason.

    .PARAMETER RepositoryRoot
    The Tamias clone. Defaults to the parent of this script's folder.

    .PARAMETER ScoopBucketPath
    The local clone of the Scoop bucket. Defaults to $env:TAMIAS_SCOOP_BUCKET, then to a
    'scoop-bucket' folder next to the Tamias clone.

    .PARAMETER BumpType
    Overrides the bump type detected from the commits (Major, Minor or Patch).

    .PARAMETER WorkflowTimeoutMinutes
    How long to wait for the release workflow, including for its run to appear. Default 30.

    .EXAMPLE
    Invoke-Build Release

    .EXAMPLE
    Invoke-Build Release -BumpType Major -ScoopBucketPath D:\src\scoop-bucket
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$RepositoryRoot = (Split-Path -Parent $PSScriptRoot),

    [Parameter(Mandatory = $false)]
    [string]$ScoopBucketPath,

    [Parameter(Mandatory = $false)]
    [ValidateSet('', 'Major', 'Minor', 'Patch')]
    [string]$BumpType = '',

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 360)]
    [int]$WorkflowTimeoutMinutes = 30
)

<#
    .SYNOPSIS
    Runs a native command, returns its stdout lines and throws on an unexpected exit code.

    .PARAMETER FilePath
    The executable (git, gh, ...).

    .PARAMETER ArgumentList
    Its arguments.

    .PARAMETER AllowedExitCode
    Exit codes that count as success. Default 0.

    .PARAMETER Purpose
    What the call is for, used in the error message.

    .PARAMETER Stream
    Show the command's output live instead of returning it (for long-running steps).
#>
function Invoke-ReleaseNative {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [string[]]$ArgumentList = @(),

        [Parameter(Mandatory = $false)]
        [int[]]$AllowedExitCode = @(0),

        [Parameter(Mandatory = $true)]
        [string]$Purpose,

        [Parameter(Mandatory = $false)]
        [switch]$Stream
    )

    if ($Stream) {
        # Out-Host prints the output as it arrives instead of collecting it
        & $FilePath @ArgumentList | Out-Host
        $output = @()
    } else {
        $output = & $FilePath @ArgumentList
    }
    # $LASTEXITCODE holds the exit code of the last native program that ran
    if ($AllowedExitCode -notcontains $LASTEXITCODE) {
        throw "[Release] $Purpose failed: '$FilePath $($ArgumentList -join ' ')' exited with code $LASTEXITCODE."
    }
    # PowerShell unrolls what a function returns, so a one-line answer reaches the caller as a
    # plain string. Callers that want the first line therefore write
    # [string](@(Invoke-ReleaseNative ...)[0]): without the @(), [string](...)[0] would cast
    # first and then take the first CHARACTER of the text.
    return @($output)
}

<#
    .SYNOPSIS
    Writes one release step heading.

    .PARAMETER Message
    The step description.
#>
function Write-ReleaseStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    Write-Host "[Release] $Message" -ForegroundColor Cyan
}

<#
    .SYNOPSIS
    Returns 'owner/name' of a clone's origin remote on GitHub.

    .PARAMETER Path
    The clone.
#>
function Get-ReleaseGitHubRepository {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $url = [string](@(Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $Path, 'remote', 'get-url', 'origin') -Purpose "Reading the origin of '$Path'")[0])
    if ($url -notmatch 'github\.com[:/](?<repo>[^/]+/[^/]+?)(\.git)?/?$') {
        throw "[Release] The origin of '$Path' ($url) is not a GitHub repository."
    }
    return $Matches['repo']
}

<#
    .SYNOPSIS
    Runs a Scoop command in a child powershell.exe and throws when it reports failure.

    .DESCRIPTION
    Scoop is a PowerShell script that redirects native stderr internally; run in this
    session, under ErrorActionPreference 'Stop', that would turn harmless git messages into
    terminating errors. Callers still verify the effect, since Scoop does not always set an
    exit code.

    .PARAMETER ArgumentList
    Scoop's arguments (plain words, no quoting needed).

    .PARAMETER Purpose
    What the call is for, used in the error message.
#>
function Invoke-ReleaseScoop {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$ArgumentList,

        [Parameter(Mandatory = $true)]
        [string]$Purpose
    )

    $command = 'scoop {0}; exit $LASTEXITCODE' -f ($ArgumentList -join ' ')
    $null = Invoke-ReleaseNative -FilePath $script:PowerShellExe -ArgumentList @('-NoProfile', '-Command', $command) -Purpose $Purpose -Stream
}

<#
    .SYNOPSIS
    Checks that a clone is clean, on its default branch and not behind its origin.

    .PARAMETER Path
    The clone.

    .PARAMETER Name
    A label for messages.

    .PARAMETER FastForward
    Fast-forward a clone that is behind instead of failing (for the bucket, which its
    Excavator workflow may have updated).
#>
function Assert-ReleaseCloneReady {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        [switch]$FastForward
    )

    $status = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $Path, 'status', '--porcelain') -Purpose "Checking $Name for changes"
    if ($status | Where-Object { $_ }) {
        throw "[Release] $Name has uncommitted changes. Commit or stash them first:`n$($status -join "`n")"
    }

    $null = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $Path, 'fetch', '--quiet', '--tags', 'origin') -Purpose "Fetching $Name"
    $defaultRef = [string](@(Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $Path, 'symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD') -AllowedExitCode @(0, 1) -Purpose "Finding the default branch of $Name")[0])
    $defaultBranch = if ($defaultRef) { $defaultRef -replace '^origin/', '' } else { 'main' }
    $branch = [string](@(Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $Path, 'rev-parse', '--abbrev-ref', 'HEAD') -Purpose "Reading the branch of $Name")[0])
    if ($branch -ne $defaultBranch) {
        throw "[Release] $Name is on branch '$branch'; releases are made from '$defaultBranch'."
    }

    $counts = [string](@(Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $Path, 'rev-list', '--left-right', '--count', "HEAD...origin/$defaultBranch") -Purpose "Comparing $Name with origin")[0])
    $behind = [int](($counts -split '\s+')[1])
    if ($behind -gt 0 -and $FastForward) {
        $null = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $Path, 'merge', '--ff-only', '--quiet', "origin/$defaultBranch") -Purpose "Fast-forwarding $Name (it has local commits that are not on origin)"
    } elseif ($behind -gt 0) {
        throw "[Release] $Name is $behind commit(s) behind origin/$defaultBranch. Merge them first (git merge origin/$defaultBranch; never rebase over a pushed tag)."
    }
    return $defaultBranch
}

$script:PowerShellExe = Join-Path -Path $PSHOME -ChildPath 'powershell.exe'
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).ProviderPath
if ([string]::IsNullOrWhiteSpace($ScoopBucketPath)) {
    $ScoopBucketPath = if ($env:TAMIAS_SCOOP_BUCKET) { $env:TAMIAS_SCOOP_BUCKET } else { Join-Path -Path (Split-Path -Parent $RepositoryRoot) -ChildPath 'scoop-bucket' }
}
$manifestPath = Join-Path -Path $RepositoryRoot -ChildPath 'src\Tamias.psd1'

# --- 1. Preflight: everything that can be checked before anything is changed -----------------
Write-ReleaseStep 'Checking prerequisites...'
foreach ($tool in @('git', 'gh', 'scoop')) {
    if (-not (Get-Command -Name $tool -ErrorAction SilentlyContinue)) {
        throw "[Release] '$tool' was not found on PATH."
    }
}
$null = Invoke-ReleaseNative -FilePath 'gh' -ArgumentList @('auth', 'status') -Purpose 'Checking that gh is signed in (run: gh auth login)'

$bucketManifestPath = Join-Path -Path $ScoopBucketPath -ChildPath 'bucket\tamias.json'
if (-not (Test-Path -LiteralPath $bucketManifestPath -PathType Leaf)) {
    throw "[Release] No Scoop bucket clone with bucket\tamias.json at '$ScoopBucketPath'. Clone it there, set `$env:TAMIAS_SCOOP_BUCKET, or pass -ScoopBucketPath."
}

$tamiasRepo = Get-ReleaseGitHubRepository -Path $RepositoryRoot
$branch = Assert-ReleaseCloneReady -Path $RepositoryRoot -Name 'The Tamias clone'
$bucketBranch = Assert-ReleaseCloneReady -Path $ScoopBucketPath -Name 'The Scoop bucket clone' -FastForward

# Scoop's own folders, from its shim (%USERPROFILE%\scoop\shims or $env:SCOOP\shims)
$scoopRoot = Split-Path -Parent (Split-Path -Parent (Get-Command -Name 'scoop').Source)
$checkver = Join-Path -Path $scoopRoot -ChildPath 'apps\scoop\current\bin\checkver.ps1'
if (-not (Test-Path -LiteralPath $checkver -PathType Leaf)) {
    throw "[Release] Scoop's checkver.ps1 was not found at '$checkver'."
}

# --- 2. Version: bump, unless HEAD already is a release commit (resuming) ----------------------
$headSubject = [string](@(Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $RepositoryRoot, 'log', '-1', '--format=%s') -Purpose 'Reading the last commit')[0])
$manifestVersion = [string](Import-PowerShellDataFile -Path $manifestPath).ModuleVersion
$headTags = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $RepositoryRoot, 'tag', '--points-at', 'HEAD') -Purpose 'Reading the tags of HEAD'

if ($headSubject -eq "chore(release): v$manifestVersion" -and $headTags -contains "v$manifestVersion") {
    $version = $manifestVersion
    Write-ReleaseStep "HEAD is already release v$version; resuming."
} else {
    Write-ReleaseStep 'Bumping the version...'
    $bumpArgs = @('-NoProfile', '-File', (Join-Path -Path $RepositoryRoot -ChildPath 'tools\Update-TamiasVersion.ps1'), '-UpdateManifest')
    if ($BumpType) { $bumpArgs += @('-BumpType', $BumpType) }
    $null = Invoke-ReleaseNative -FilePath $script:PowerShellExe -ArgumentList $bumpArgs -Purpose 'Bumping the version (if there is no feat/fix commit since the last tag, nothing needs releasing; to release anyway: Invoke-Build Release -BumpType Patch)' -Stream
    $version = [string](Import-PowerShellDataFile -Path $manifestPath).ModuleVersion
    $headTags = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $RepositoryRoot, 'tag', '--points-at', 'HEAD') -Purpose 'Reading the tags of HEAD'
    if ($headTags -notcontains "v$version") {
        throw "[Release] The bump did not tag HEAD as v$version."
    }
}
$tag = "v$version"
$tagCommit = [string](@(Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $RepositoryRoot, 'rev-parse', "$tag^{commit}") -Purpose "Resolving $tag")[0])

# --- 3. Push: branch and tag together, or neither ---------------------------------------------
Write-ReleaseStep "Pushing $branch and $tag..."
$null = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $RepositoryRoot, 'push', '--atomic', 'origin', $branch, $tag) -Purpose "Pushing $branch and $tag" -Stream

# --- 4. CI: wait for the release workflow, unless the release already exists ------------------
$releases = Invoke-ReleaseNative -FilePath 'gh' -ArgumentList @('release', 'list', '--repo', $tamiasRepo, '--limit', '100', '--json', 'tagName', '--jq', '.[].tagName') -Purpose 'Listing releases'
if ($releases -contains $tag) {
    Write-ReleaseStep "Release $tag already exists; not waiting for CI."
} else {
    Write-ReleaseStep "Waiting for the release workflow of $tag..."
    $deadline = (Get-Date).AddMinutes($WorkflowTimeoutMinutes)
    $runId = $null
    while (-not $runId) {
        # Filtered here, not with --jq: Windows PowerShell 5.1 mangles embedded double quotes
        # in native arguments
        $runsJson = (Invoke-ReleaseNative -FilePath 'gh' -ArgumentList @('run', 'list', '--repo', $tamiasRepo, '--workflow', 'release.yml', '--branch', $tag, '--limit', '5', '--json', 'databaseId,headSha') -Purpose 'Looking for the release workflow run') -join "`n"
        $runs = $runsJson | ConvertFrom-Json
        $runId = @($runs | Where-Object { $_.headSha -eq $tagCommit } | ForEach-Object { $_.databaseId }) | Select-Object -First 1
        if (-not $runId) {
            if ((Get-Date) -gt $deadline) {
                throw "[Release] No release workflow run for $tag appeared within $WorkflowTimeoutMinutes minute(s). Check the Actions tab, then run the release again."
            }
            Start-Sleep -Seconds 5
        }
    }
    # --exit-status makes gh fail when the run fails
    $null = Invoke-ReleaseNative -FilePath 'gh' -ArgumentList @('run', 'watch', [string]$runId, '--repo', $tamiasRepo, '--exit-status', '--interval', '15') -Purpose "The release workflow (log: gh run view $runId --repo $tamiasRepo --log-failed; for a passing glitch: gh run rerun $runId --repo $tamiasRepo --failed, then run the release again)" -Stream
}

# --- 5. Release: both assets, and the hash Scoop must end up with -----------------------------
Write-ReleaseStep "Checking the assets of release $tag..."
$zipName = "Tamias-$version.zip"
$assets = Invoke-ReleaseNative -FilePath 'gh' -ArgumentList @('release', 'view', $tag, '--repo', $tamiasRepo, '--json', 'assets', '--jq', '.assets[].name') -Purpose "Reading release $tag"
foreach ($asset in @($zipName, "$zipName.sha256")) {
    if ($assets -notcontains $asset) {
        throw "[Release] Release $tag has no asset '$asset'."
    }
}
$downloadDir = Join-Path -Path $RepositoryRoot -ChildPath "output\release-$version"
$null = New-Item -Path $downloadDir -ItemType Directory -Force
$null = Invoke-ReleaseNative -FilePath 'gh' -ArgumentList @('release', 'download', $tag, '--repo', $tamiasRepo, '--pattern', "$zipName.sha256", '--dir', $downloadDir, '--clobber') -Purpose 'Downloading the release checksum'
$releaseHash = ([System.IO.File]::ReadAllText((Join-Path -Path $downloadDir -ChildPath "$zipName.sha256")).Trim() -split '\s+')[0].ToLowerInvariant()
if ($releaseHash -notmatch '^[0-9a-f]{64}$') {
    throw "[Release] '$zipName.sha256' does not start with a SHA256 hash."
}

# --- 6. Bucket: checkver, verify, commit, push -------------------------------------------------
$expectedUrl = "https://github.com/$tamiasRepo/releases/download/$tag/$zipName"
$bucketManifest = Get-Content -LiteralPath $bucketManifestPath -Raw | ConvertFrom-Json
if ($bucketManifest.version -eq $version -and ([string]$bucketManifest.hash).ToLowerInvariant() -eq $releaseHash) {
    Write-ReleaseStep "The bucket already offers Tamias $version."
} else {
    Write-ReleaseStep "Updating the Scoop bucket to $version..."
    $null = Invoke-ReleaseNative -FilePath $script:PowerShellExe -ArgumentList @('-NoProfile', '-File', $checkver, '-App', 'tamias', '-Dir', (Join-Path -Path $ScoopBucketPath -ChildPath 'bucket'), '-Update') -Purpose 'Running Scoop checkver' -Stream

    # checkver does not always report failure through its exit code: verify the result itself
    $bucketManifest = Get-Content -LiteralPath $bucketManifestPath -Raw | ConvertFrom-Json
    $problems = @()
    if ($bucketManifest.version -ne $version) { $problems += "version is '$($bucketManifest.version)'" }
    if ($bucketManifest.url -ne $expectedUrl) { $problems += "url is '$($bucketManifest.url)'" }
    if (([string]$bucketManifest.hash).ToLowerInvariant() -ne $releaseHash) { $problems += "hash is '$($bucketManifest.hash)', not the release's '$releaseHash'" }
    if ($problems.Count -gt 0) {
        $null = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $ScoopBucketPath, 'checkout', '--', 'bucket/tamias.json') -Purpose 'Discarding the unverified manifest'
        throw "[Release] checkver did not produce the expected manifest ($($problems -join '; ')). Nothing was committed to the bucket."
    }

    $null = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $ScoopBucketPath, 'add', 'bucket/tamias.json') -Purpose 'Staging the manifest'
    $null = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $ScoopBucketPath, 'commit', '--quiet', '-m', "tamias: Update to version $version") -Purpose 'Committing the manifest'
    $null = Invoke-ReleaseNative -FilePath 'git' -ArgumentList @('-C', $ScoopBucketPath, 'push', 'origin', $bucketBranch) -Purpose 'Pushing the bucket' -Stream
}

# --- 7. Local: upgrade a Scoop install of Tamias on this machine -------------------------------
$installedManifest = Join-Path -Path $scoopRoot -ChildPath 'apps\tamias\current\Tamias.psd1'
if (Test-Path -LiteralPath $installedManifest -PathType Leaf) {
    Write-ReleaseStep 'Updating the Scoop install of Tamias on this machine...'
    Invoke-ReleaseScoop -ArgumentList @('update') -Purpose 'Updating Scoop buckets'
    Invoke-ReleaseScoop -ArgumentList @('update', 'tamias') -Purpose 'Updating Tamias through Scoop'
    $installedVersion = [string](Import-PowerShellDataFile -Path $installedManifest).ModuleVersion
    if ($installedVersion -ne $version) {
        throw "[Release] Scoop still has Tamias $installedVersion installed after 'scoop update tamias' (expected $version)."
    }
}

Write-Host "[Release] Tamias $version is released: GitHub release $tag, Scoop bucket updated." -ForegroundColor Green
