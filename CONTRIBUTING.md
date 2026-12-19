# Contributing to Tamias

Thank you for contributing to **Tamias**! This document provides technical instructions for setup, coding standards, writing tests, releasing, and proposing Merge/Pull Requests.

---

## Development Environment Setup

Tamias does **not require administrator privileges** for local development.

1. **Clone the repository:**
   ```powershell
   git clone https://github.com/yorgabr/Tamias.git
   cd Tamias
   ```

2. **Initialize development dependencies:**
   Run the bootstrapper to install `Pester`, `PSScriptAnalyzer` and `InvokeBuild` under the `CurrentUser` scope:
   ```powershell
   .\tools\Initialize-DevEnvironment.ps1
   ```
   Minimum versions live in `tools/DevDependencies.psd1`, which the build reads too. Pester must be **5.2 or newer** (the build relies on `Run.Throw`); the Pester 3.4.0 that ships with Windows is ignored.

---

## Code Standards & Style Requirements

* **PowerShell 5.1 Compatibility:** Do not introduce syntaxes unique to PowerShell 7+ (e.g., ternary operators `? :` or null-coalescing `??`).
* **Docstrings:** All exported and private functions must include Comment-Based Help blocks (`.SYNOPSIS`, `.DESCRIPTION`, `.PARAMETER`).
* **Code Intent Comments:** Every non-obvious code block must feature explanatory comments describing its architectural purpose. Avoid prefixes like `"Purpose: "`.
* **Static Analysis:** Code in `src/` and `tools/` must yield 0 warnings or errors under `PSScriptAnalyzer`.

To verify compliance locally:
```powershell
Invoke-Build -Task Analyze -File .\tamias.build.ps1
```

### Windows PowerShell 5.1 pitfalls

The first of these shipped as a real bug in Tamias; the others were caught in review:

* **.NET Framework, not .NET Core:** check that every .NET API exists on .NET Framework 4.x. For example, `ProcessStartInfo.ArgumentList` does not; quote arguments with `ConvertTo-Win32Argument` and use `ProcessStartInfo.Arguments`.
* **`$null` becomes `""` in .NET calls:** PowerShell passes an empty string for a `$null` string argument. Use `[NullString]::Value` when a .NET method needs a real null (e.g. `File.Replace` without a backup file).
* **Native commands and `$ErrorActionPreference = 'Stop'`:** with stderr redirected (`git ... 2>$null`), any stderr line becomes a terminating error. Check `$LASTEXITCODE` instead.
* **Relative paths in .NET calls:** .NET resolves them against the process working directory, not PowerShell's current location. Resolve them first with `$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath()`.
* **Encoding:** PowerShell 5.1 reads `.ps1`/`.psm1`/`.psd1` files without a BOM as ANSI, mangling any non-ASCII character. Save every PowerShell file as UTF-8 **with** BOM (CRLF line endings), and still prefer ASCII-only content. Files copied from a browser download also carry the "downloaded from the internet" mark, which makes `RemoteSigned` refuse to load them: run `Unblock-File` on them.

---

## Testing Guidelines (Pester 5.2+)

All new functionality or bug fixes **must** include corresponding tests.

* **`tests/Unit/`** - mock everything outside the function under test: no child processes and no network; filesystem effects only inside `$TestDrive`.
* **`tests/Integration/`** - end-to-end flows across components (CLI credential lifecycle, fluent chains) and the real child-process path. Still no network, no real Restic repositories, and nothing outside `$TestDrive`.
* Never read or write the real `%LOCALAPPDATA%\Tamias` (credential file, Restic binary): redirect it into `$TestDrive` or mock `Get-DefaultTamiasCredentialPath`, as the existing tests do.
* Use Pester 5 block syntax (`BeforeAll`, `Describe`, `Context`, `It`, `Should`).

Run both suites locally (results go to `output/TestResults.xml`):
```powershell
Invoke-Build -Task Test -File .\tamias.build.ps1
```

---

## Commits & Branches

* **Commits** follow [Conventional Commits](https://www.conventionalcommits.org/): `feat:`, `fix:`, `docs:`, `test:`, `build:`, `chore:` and so on. Mark breaking changes with `!` after the type or a `BREAKING CHANGE:` footer - the release tooling derives the next version from them.
* **Branches** follow [Conventional Branch](https://conventional-branch.github.io/) prefixes: `feature/`, `bugfix/`, `hotfix/`, `release/` and `chore/`. CI runs on pushes to these branches and to `main`.

---

## Releasing

The version lives in one place, `ModuleVersion` in `src/Tamias.psd1`; `Get-TamiasVersion` reads it at runtime. Changelogs are generated from commit history, so the repository keeps no `CHANGELOG.md`.

### One command

```powershell
Invoke-Build Release                       # bump type from the commits
Invoke-Build Release -BumpType Major       # or forced
```

It needs `git`, `gh` (signed in: `gh auth login`) and Scoop on `PATH`, and a clone of [yorgabr/scoop-bucket](https://github.com/yorgabr/scoop-bucket) - by default in a `scoop-bucket` folder next to this clone, or wherever `$env:TAMIAS_SCOOP_BUCKET` or `-ScoopBucketPath` points. It then runs every step and stops at the first one that leaves the happy path:

1. runs the analysis and all tests locally;
2. checks that this clone is clean, on the default branch and not behind `origin`, and that the bucket clone is clean (fast-forwarding it if its Excavator workflow committed meanwhile);
3. bumps the version with `tools/Update-TamiasVersion.ps1 -UpdateManifest` (commit `chore(release): vX.Y.Z` and annotated tag);
4. pushes the branch and the tag in one atomic push, which starts `.github/workflows/release.yml`;
5. waits for that workflow - it refuses a tag that does not match `ModuleVersion`, runs the full build and creates the GitHub release with `Tamias-X.Y.Z.zip` and its `.sha256` - and fails if it fails;
6. checks both release assets and reads the published hash;
7. runs Scoop's `checkver -Update` on the bucket, verifies version, URL and hash against the release, then commits `tamias: Update to version X.Y.Z` and pushes it;
8. if Tamias is installed through Scoop on this machine, runs `scoop update tamias` and checks the installed version.

It is **resumable**: each step first checks whether it is already done, and a `HEAD` that already is a tagged `chore(release): vX.Y.Z` commit is released as that version instead of being bumped again. After a failure, fix the cause and run `Invoke-Build Release` again. If the workflow fails because of the code, prefer a new patch release over moving the published tag.

### The pieces, for doing it by hand

`tools/Update-TamiasVersion.ps1` derives the next version from the commits since the last tag: a breaking change bumps Major, `feat:` bumps Minor, `fix:` bumps Patch, and anything else needs an explicit `-BumpType`.

```powershell
.\tools\Update-TamiasVersion.ps1 -WhatIf            # preview the bump and the tag
.\tools\Update-TamiasVersion.ps1 -UpdateManifest    # set ModuleVersion, commit, tag HEAD
.\tools\Update-TamiasVersion.ps1 -Commit abc1234    # tag only, optionally an earlier commit
```

`-UpdateManifest` requires a clean working tree (or `-AllowDirty`) and only works on `HEAD`; the tool never rewrites commits, never overwrites a tag and never pushes. `Invoke-Build Package` builds the release zip and `.sha256` locally into `output/`. The bucket's Excavator workflow also picks new releases up on its own schedule, as a fallback.

---

## Submitting Pull Requests (MR/PR)

1. **Create a Branch:**
   ```powershell
   git checkout -b feature/my-new-feature
   ```
2. **Commit Changes:** Use Conventional Commits (see above).
3. **Execute Full Pipeline:** Ensure `Invoke-Build` passes completely before pushing.
4. **Open Pull Request:** Target the `main` branch, describing the architectural intent and referencing any related issues.
