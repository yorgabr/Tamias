# Contributing to Tamias

Thank you for contributing to **Tamias**! This guide explains how the project is put together, the rules its code follows and why, the Windows PowerShell 5.1 pitfalls it guards against, how it is tested, and how releases are made. Read the [README](README.md) first: its "Why Tamias?" section describes the principles everything here serves.

---

## How the Project Is Organized

```text
src/
  Tamias.psd1          module manifest - the single source of truth for the version
  Tamias.psm1          loads every file below and decides what the module exports
  Public/              the commands users call: Invoke-Tamias (alias 'tamias'), New-Tamias
  Private/             internal helpers, one area per file
    Invoke-ResticProcess.ps1    runs restic: quoting, streams, timeout, Ctrl+C, lock recovery
    CredentialStore.ps1         DPAPI credential files, short-lived secret files, new passwords
    RepositoryKey.ps1           the repository's keys (passwords): listing them as objects
    ScheduledJob.ps1            job scripts, Task Scheduler registration, reading jobs back
    RestoreTest.ps1             the restore-test engine
    ResticJsonOutput.ps1        progress bar and summary from restic's --json output
    ResticListing.ps1           snapshot and file listings as objects; picking by host name
    TamiasFluentClient.ps1      the object behind New-Tamias
    ...                         path conversion, notifications, tab completion, restic download
tests/
  Unit/                fast tests with every external effect mocked
  Integration/         real DPAPI, real files, real child processes
tools/                 developer and release scripts (bootstrap, version bump, release)
tamias.build.ps1       Invoke-Build tasks: Analyze, Test, Stage, Package, Install, Release, ...
.github/workflows/     CI on every push; the release workflow on version tags
```

### How a command flows through the code

Following one command end to end is the quickest way into the code base. For `tamias backup -Repository D:\Repo -Source C:\Data`:

1. **`Invoke-Tamias`** (`src/Public/Invoke-Tamias.ps1`) validates the parameters first: a parameter that makes no sense for the action is rejected, never silently ignored.
2. It resolves the password: `-Password`, else `-PasswordFile`, else the default credential file. The `SecureString` is converted to plain text only to be placed in the environment of the restic process (`RESTIC_PASSWORD`).
3. It builds restic's arguments - here `backup C:\Data --json` - and passes a line handler that turns restic's JSON lines into a progress bar (`Write-TamiasResticJsonLine`).
4. **`Invoke-ResticProcess`** runs restic through `Invoke-ResticProcessOnce`. That function quotes every argument by the Windows rules, reads the output line by line while restic runs, closes stdin so restic can never wait for input, and kills restic on a timeout or Ctrl+C. If the run failed only because of a stale lock, `Invoke-ResticProcess` unlocks and retries once.
5. Back in `Invoke-Tamias`, the result is interpreted: exit code 3 with a saved snapshot becomes a warning, any other failure is reported with `Write-Error`, and listing actions turn restic's JSON into objects.

`New-Tamias` adds no logic of its own: each fluent method collects its settings and calls `Invoke-Tamias`, so both interfaces always behave the same.

---

## Design Rules

These rules turn the project's principles into code. Reviews check them, and each exists because breaking it hurts a user.

* **No administrator rights.** Install into the user's profile, keep data under `%LOCALAPPDATA%\Tamias`, register tasks for the current user only. Anything that would need elevation is a design problem, not a documentation note.
* **Secrets never in plain text, never on a command line.** Passwords travel as `SecureString`, rest in DPAPI files and reach restic through its process environment. When restic insists on a file (`key passwd --new-password-file`), the file is created owner-only before the secret is written, and deleted in a `finally` block.
* **Validate early.** Reject what cannot work before doing anything - and for scheduled jobs, before registering them, since a job fails at night with nobody watching.
* **Destructive operations go through `ShouldProcess`.** Anything that deletes or overwrites user data asks first, honors `-WhatIf` and is skipped only with `-Force`.
* **Report, do not hide.** Failures from restic are reported with `Write-Error` while the result is still returned, so callers can use `-ErrorAction`, `try`/`catch` and the result's `StdErr`. Throw for invalid input and broken preconditions.
* **Return objects.** Listings and results are `PSCustomObject`s with a `PSTypeName` and a compact default display (`Set-TamiasDefaultDisplay`), not formatted text.
* **Leave things as they were on failure.** A failed save keeps the previous credential, a failed registration restores the previous job script, a failed rotation leaves one credential that matches the repository. Write to a temporary file and swap it in, rather than overwriting in place.
* **Tooling is resumable.** Release and maintenance scripts check whether a step is already done, so running them again after fixing a failure continues instead of repeating work.

---

## Development Environment Setup

Tamias does **not require administrator privileges** for local development either.

1. **Clone the repository:**
   ```powershell
   git clone https://github.com/yorgabr/Tamias.git
   cd Tamias
   ```

2. **Install the development tools** - `Pester`, `PSScriptAnalyzer` and `InvokeBuild` - into the `CurrentUser` scope:
   ```powershell
   .\tools\Initialize-DevEnvironment.ps1
   ```
   Minimum versions live in `tools/DevDependencies.psd1`, which the build reads too, so both always agree. Pester must be **5.2 or newer** (the build relies on `Run.Throw`); the Pester 3.4.0 that ships with Windows is ignored. The script is safe to run again at any time.

3. **Build:**
   ```powershell
   Invoke-Build
   ```
   This runs the static analysis and both test suites, exactly as CI does.

---

## Code Standards & Style Requirements

* **PowerShell 5.1 only.** Do not use syntax unique to PowerShell 7+ (e.g. the ternary operator `? :`, null-coalescing `??`, pipeline chains `&&`), and check that every .NET API you call exists on .NET Framework 4.x.
* **Comment-based help** (`.SYNOPSIS`, `.DESCRIPTION`, `.PARAMETER`, `.OUTPUTS`) on every function, public or private.
* **Comments for the next reader.** Write for a junior developer who knows PowerShell basics: every non-obvious line gets a comment explaining its *intent* - why it is there and what would break without it - not a restatement of the code. When a line works around a Windows or restic quirk, say which quirk. Avoid prefixes like `"Purpose: "`.
* **Static analysis.** Code in `src/` and `tools/` must produce no `PSScriptAnalyzer` findings (rules in `tests/PSScriptAnalyzer.Settings.psd1`):
  ```powershell
  Invoke-Build Analyze
  ```
* **Files.** Save every PowerShell file as UTF-8 **with** BOM and CRLF line endings, and keep the content ASCII-only (see the encoding pitfall below).

### Windows PowerShell 5.1 pitfalls

Each of these has caused a real bug or a failed build in Tamias. They are easy to miss because PowerShell 7 behaves differently or because they only show up in one environment.

* **.NET Framework, not .NET Core.** `ProcessStartInfo.ArgumentList` does not exist in Windows PowerShell; arguments must go through the single `Arguments` string, each one quoted with `ConvertTo-Win32Argument`. A plain space-join breaks on the first path with a space in it.
* **`$null` becomes `""` in .NET calls.** PowerShell passes an empty string for a `$null` string argument. Use `[NullString]::Value` when a .NET method needs a real null (e.g. `File.Replace` without a backup file).
* **Native commands under `$ErrorActionPreference = 'Stop'`.** With stderr redirected (`git ... 2>$null`), any stderr line becomes a terminating error. Check `$LASTEXITCODE` instead, and run scripts that redirect internally (Scoop, the bump tool) in a child `powershell.exe`. Invoke-Build tasks *and* GitHub Actions' `powershell` steps run with `Stop`, so code that passes locally can fail there.
* **Embedded double quotes in native arguments** are not escaped by Windows PowerShell 5.1 and reach the program mangled (e.g. a `--jq` filter containing `"`). Fetch the raw output and filter it in PowerShell instead.
* **Relative paths in .NET calls** are resolved against the process working directory, not PowerShell's current location. Resolve them first with `$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath()`.
* **`ConvertFrom-Json` emits a JSON array as one object.** `@($json | ConvertFrom-Json)` therefore wraps the whole array as a single element. Assign the result to a variable first, then iterate over it.
* **Functions unroll what they return.** A one-element array returned from a function arrives as a plain value, and `[string](...)[0]` casts *before* indexing - giving the first character, not the first line. Write `[string](@(...)[0])`.
* **Empty results.** A function that returns nothing gives `$null`, which does not bind to a mandatory array parameter. Wrap calls in `@()` when an empty list is a valid answer.
* **Validation attributes stick to variables.** A parameter declared with `[ValidateSet(...)]` keeps that validation after binding, so assigning it a value outside the set later raises an error. Use a separate variable for derived values.
* **Variable names ignore case.** Inside a Pester `-ParameterFilter`, `$action` *is* the mocked command's `$Action` parameter. Give test variables names that cannot collide.
* **Encoding.** Windows PowerShell 5.1 reads `.ps1`/`.psm1`/`.psd1` files without a BOM in the legacy ANSI code page, mangling any non-ASCII character. Save PowerShell files as UTF-8 with BOM, and generated scripts too (`New-TamiasJobScript` does). Files copied from a browser download also carry the "downloaded from the internet" mark, which makes `RemoteSigned` refuse to load them: run `Unblock-File` on them.

---

## Testing Guidelines (Pester 5.2+)

All new functionality and every bug fix **must** come with tests. A bug fix starts with a test that fails because of the bug; keep it, with a comment saying which regression it guards against.

The suites are split by what they are allowed to touch:

* **`tests/Unit/`** checks what Tamias *decides*: which arguments it builds, what it refuses, how it interprets results. Everything outside the function under test is mocked - restic (`Invoke-ResticProcess`), Task Scheduler, the network - and filesystem effects stay inside `$TestDrive`. These tests run in seconds and never depend on the machine.
* **`tests/Integration/`** checks that the Windows mechanisms Tamias relies on really behave as assumed: real DPAPI encryption of credential files, real file replacement, and real child processes (`cmd.exe` standing in for restic) for output capture, closed stdin, timeouts and live line delivery. Still no network, no real restic repositories, and nothing outside `$TestDrive`.

Rules that keep tests trustworthy:

* Never read or write the real `%LOCALAPPDATA%\Tamias` (credential file, job scripts, restic binary): point `$env:LOCALAPPDATA` into `$TestDrive` in `BeforeEach` and restore it in `AfterEach`, or mock `Get-DefaultTamiasCredentialPath`, as the existing tests do.
* Never register a real scheduled task or show a real notification; mock `Register-ScheduledTask`, `Unregister-ScheduledTask` and `Show-TamiasToast`.
* Mock with `-ModuleName 'Tamias'`, since the calls you want to intercept happen inside the module, and use `InModuleScope` to call private functions directly.
* Prefer asserting what was asked for (`Should -Invoke ... -ParameterFilter`) over asserting console output.
* Use Pester 5 block syntax (`BeforeAll`, `Describe`, `Context`, `It`, `Should`) and remember that CI runs a different Pester version than your machine may have; both must be at least the minimum.

Run both suites locally (results go to `output/TestResults.xml`):
```powershell
Invoke-Build Test
```

---

## Commits & Branches

* **Commits** follow [Conventional Commits](https://www.conventionalcommits.org/): `feat:`, `fix:`, `docs:`, `test:`, `build:`, `ci:`, `chore:` and so on. Mark breaking changes with `!` after the type or a `BREAKING CHANGE:` footer. This is not just style: the release tooling derives the next version from these prefixes, and the release notes are generated from them.
* **Branches** follow [Conventional Branch](https://conventional-branch.github.io/) prefixes: `feature/`, `bugfix/`, `hotfix/`, `release/` and `chore/`. CI runs on pushes to these branches and to `main`.

---

## Releasing

The version lives in one place, `ModuleVersion` in `src/Tamias.psd1`; `Get-TamiasVersion` reads it at run time. Versions follow [Semantic Versioning](https://semver.org/) and are derived from the commits: a breaking change bumps Major, `feat:` bumps Minor, `fix:` bumps Patch, and anything else (`docs:`, `build:`, ...) releases nothing on its own. Changelogs come from the commit history, so the repository keeps no `CHANGELOG.md`.

### One command

```powershell
Invoke-Build Release                       # bump type from the commits
Invoke-Build Release -BumpType Patch       # or forced, e.g. to ship build-only changes
```

It needs `git`, `gh` (signed in: `gh auth login`) and Scoop on `PATH`, and a clone of [yorgabr/scoop-bucket](https://github.com/yorgabr/scoop-bucket) - by default in a `scoop-bucket` folder next to this clone, or wherever `$env:TAMIAS_SCOOP_BUCKET` or `-ScoopBucketPath` points. It then runs every step and stops at the first one that leaves the happy path:

1. runs the analysis and all tests locally, so a broken commit is never tagged;
2. checks that this clone is clean, on the default branch and not behind `origin`, and that the bucket clone is clean (fast-forwarding it if its Excavator workflow committed meanwhile);
3. bumps the version with `tools/Update-TamiasVersion.ps1 -UpdateManifest` (commit `chore(release): vX.Y.Z` and annotated tag);
4. pushes the branch and the tag in one atomic push - both or neither - which starts `.github/workflows/release.yml`;
5. waits for that workflow - it refuses a tag that does not match `ModuleVersion`, runs the full build and creates the GitHub release with `Tamias-X.Y.Z.zip` and its `.sha256` - and fails if it fails;
6. checks both release assets and reads the published hash;
7. runs Scoop's `checkver -Update` on the bucket, verifies version, URL and hash against the release, then commits `tamias: Update to version X.Y.Z` and pushes it;
8. if Tamias is installed through Scoop on this machine, runs `scoop update tamias` and checks the installed version.

It is **resumable**: each step first checks whether it is already done, and a `HEAD` that already is a tagged `chore(release): vX.Y.Z` commit is released as that version instead of being bumped again. After a failure, fix the cause and run `Invoke-Build Release` again. If the release workflow fails because of the code, fix it in a new commit and release a new patch version rather than moving the published tag: a tag that changes meaning is worse than a skipped version number. Never rebase over a pushed tag; merge instead.

### The pieces, for doing it by hand

```powershell
.\tools\Update-TamiasVersion.ps1 -WhatIf            # preview the bump and the tag
.\tools\Update-TamiasVersion.ps1 -UpdateManifest    # set ModuleVersion, commit, tag HEAD
.\tools\Update-TamiasVersion.ps1 -Commit abc1234    # tag only, optionally an earlier commit
```

`-UpdateManifest` requires a clean working tree (or `-AllowDirty`) and only works on `HEAD`; the tool never rewrites commits, never overwrites a tag and never pushes. `Invoke-Build Package` builds the release zip and `.sha256` locally into `output/`. The bucket's Excavator workflow also picks new releases up on its own schedule, as a fallback for the bucket step.

---

## Submitting Pull Requests (MR/PR)

1. **Create a branch:**
   ```powershell
   git checkout -b feature/my-new-feature
   ```
2. **Commit** using Conventional Commits (see above), one logical change per commit.
3. **Run the full pipeline** - `Invoke-Build` must pass completely before you push.
4. **Open the pull request** against `main`, describing the intent of the change (what problem it solves and why this way) and referencing any related issues.
