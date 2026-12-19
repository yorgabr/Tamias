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

`tools/Update-TamiasVersion.ps1` derives the next version from the commits since the last tag: a breaking change bumps Major, `feat:` bumps Minor, `fix:` bumps Patch, and anything else needs an explicit `-BumpType`.

```powershell
# Preview: shows the detected bump and the tag that would be created
.\tools\Update-TamiasVersion.ps1 -WhatIf

# Release: set ModuleVersion, commit "chore(release): vX.Y.Z" and tag HEAD
.\tools\Update-TamiasVersion.ps1 -UpdateManifest

# Tag only (no file changes), optionally an earlier commit
.\tools\Update-TamiasVersion.ps1 -Commit abc1234

# Override the detected bump type
.\tools\Update-TamiasVersion.ps1 -BumpType Major -UpdateManifest
```

`-UpdateManifest` requires a clean working tree (or `-AllowDirty`) and only works on `HEAD`, since the tool never rewrites existing commits. It never overwrites an existing tag and never pushes. Push the tag yourself: `git push origin vX.Y.Z`.

Pushing the tag starts `.github/workflows/release.yml`, which:

1. refuses a tag that does not match `ModuleVersion` (`v` + the version);
2. runs `Invoke-Build Package` - analysis, all tests, staging, then `output/Tamias-X.Y.Z.zip` (module files at the root) and `output/Tamias-X.Y.Z.zip.sha256`;
3. creates the GitHub release with both files and notes generated from the commits.

The Scoop bucket ([yorgabr/scoop-bucket](https://github.com/yorgabr/scoop-bucket)) picks the release up on its own: its Excavator workflow runs `checkver`, which reads the newest release, rewrites `bucket/tamias.json` with the new URL and the hash from the `.sha256` file, and commits it. To update it by hand instead, run Scoop's `bin\checkver.ps1 -App tamias -Dir <bucket>\bucket -Update` from `scoop prefix scoop`.

---

## Submitting Pull Requests (MR/PR)

1. **Create a Branch:**
   ```powershell
   git checkout -b feature/my-new-feature
   ```
2. **Commit Changes:** Use Conventional Commits (see above).
3. **Execute Full Pipeline:** Ensure `Invoke-Build` passes completely before pushing.
4. **Open Pull Request:** Target the `main` branch, describing the architectural intent and referencing any related issues.
