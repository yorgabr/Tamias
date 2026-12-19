<p align="center">
  <a href="https://github.com/yorgabr/Tamias/actions"><img src="https://img.shields.io/github/actions/workflow/status/yorgabr/Tamias/ci.yml?branch=main&style=flat-square&logo=github" alt="CI Status"></a>
  <a href="https://github.com/yorgabr/Tamias/blob/main/LICENSE"><img src="https://img.shields.io/github/license/yorgabr/Tamias?style=flat-square" alt="License"></a>
  <a href="https://github.com/pester/Pester"><img src="https://img.shields.io/badge/tested%20with-Pester%205.2%2B-blue?style=flat-square" alt="Pester"></a>
</p>

<h1 align="center">Tamias</h1>

<p align="center">
  <img src="https://upload.wikimedia.org/wikipedia/commons/thumb/f/f4/Tamias_striatus_CT.jpg/960px-Tamias_striatus_CT.jpg" alt="Tamias Banner" width="700" style="border-radius: 8px;">
</p>

<p align="center">
  <strong>A fluffy organizer for your Restic nuts.</strong>
</p>

## At a glance...

**Tamias** (*tam-ee-as*, Greek for *steward* or *storekeeper*, named after the chipmunk genus known for storing provisions) is an open-source backup orchestration system built natively for **PowerShell 5.1 and Windows** environments where elevated permissions may not be available.

By leveraging **Restic** as its underlying storage driver, Tamias provides encrypted, content-addressable, chunk-level deduplicated backups with native support for **Grandfather-Father-Son (GFS)** retention. It is designed to run under an ordinary Windows user account and exposes a concise command-line interface - plus a chainable PowerShell API - for automation, scheduled jobs, and interactive administration.

## Table of Contents

- [Use Cases](#use-cases)
  - [Protect Personal Documents and Work Projects](#protect-personal-documents-and-work-projects)
  - [Automate Backups with Scheduled Tasks](#automate-backups-with-scheduled-tasks)
  - [Apply a GFS Retention Policy](#apply-a-gfs-retention-policy)
  - [Recover Data after Deletion or Failure](#recover-data-after-deletion-or-failure)
  - [Periodically Verify Repository Integrity](#periodically-verify-repository-integrity)
  - [Operate on Machines without Administrative Privileges](#operate-on-machines-without-administrative-privileges)
- [Architecture & Key Features](#architecture--key-features)
- [Installation Guide](#installation-guide)
  - [Option A: From Source (Recommended)](#option-a-from-source-recommended)
  - [Option B: PowerShell Gallery (Planned)](#option-b-powershell-gallery-planned)
  - [Option C: Scoop Package Manager](#option-c-scoop-package-manager)
  - [Option D: Winget Package Manager (Planned)](#option-d-winget-package-manager-planned)
- [Credential Management](#credential-management)
- [CLI Quickstart & Subcommands](#cli-quickstart--subcommands)
  - [1. Initialize Repository](#1-initialize-repository)
  - [2. Perform Incremental Backup](#2-perform-incremental-backup)
  - [3. Run GFS Retention Maintenance](#3-run-gfs-retention-maintenance)
  - [4. Verify Repository Data Integrity](#4-verify-repository-data-integrity)
  - [5. Granular Restoration](#5-granular-restoration)
  - [6. Browse Snapshots](#6-browse-snapshots)
  - [7. Schedule Unattended Backups](#7-schedule-unattended-backups)
- [Fluent PowerShell API](#fluent-powershell-api)
- [Developer Environment & Building](#developer-environment--building)
- [License & Author](#license--author)

## Use Cases

### Protect Personal Documents and Work Projects

Back up several folders in one incremental operation, including project directories and shared documents:

```powershell
$securePass = Read-Host -AsSecureString -Prompt 'Repository password'

tamias backup `
  -Repository "D:\Backups\PersonalRepo" `
  -Password $securePass `
  -Source "C:\Users\Public\Documents", "C:\Projects"
```

Restic deduplicates repeated blocks within and across snapshots, so small changes and similar files can consume significantly less storage in subsequent backups.

Leave out caches, temporary files or anything else with `-Exclude`, using normal Windows paths or patterns (matched case-insensitively, like Windows itself):

```powershell
tamias backup `
  -Repository "D:\Backups\PersonalRepo" `
  -Source "C:\Projects" `
  -Exclude "C:\Projects\*\node_modules", "*.tmp"
```

### Automate Backups with Scheduled Tasks

Save a DPAPI-encrypted credential once, then let Tamias register the scheduled task for you - no administrator rights, no stored Windows password:

```powershell
# Prompts for the password and saves it to %LOCALAPPDATA%\Tamias\repo.cred.xml
tamias cred-save

# Every day at 21:00, back up and then apply the GFS retention policy
tamias schedule `
  -Repository "D:\Backups\ScheduledRepo" `
  -Source "$env:USERPROFILE\Documents", "$env:USERPROFILE\Projects" `
  -At "21:00" -PruneAfterBackup

# Status of every Tamias job: State, NextRunTime, LastRunTime, LastTaskResult
tamias schedules
```

The task runs as you, only while you are logged on, and a missed run starts as soon as possible afterwards - see [7. Schedule Unattended Backups](#7-schedule-unattended-backups) for why, and for the logs. The credential file cannot be reused by another Windows user or computer, and passwords are never passed as command-line arguments. Runs have no time limit by default, because an initial backup can take hours; add `-TimeoutSeconds` when a job must not run past a maintenance window.

If you prefer to write the job yourself, unattended scripts cannot answer confirmation prompts, so destructive actions (`gfs-prune`, `restore`) must be given `-Force` there - see below.

### Apply a GFS Retention Policy

Combine daily, weekly, monthly, and yearly retention in a recurring maintenance job:

```powershell
tamias gfs-prune `
  -Repository "D:\Backups\CorporateRepo" `
  -KeepDaily 7 `
  -KeepWeekly 4 `
  -KeepMonthly 12 `
  -KeepYearly 2
```

Because pruning permanently deletes snapshots, Tamias asks for confirmation before it continues; `-WhatIf` shows what would happen without changing anything. Use `-Force` only in trusted scripts that have been reviewed and tested:

```powershell
tamias gfs-prune `
  -Repository "D:\Backups\CorporateRepo" `
  -KeepDaily 7 `
  -KeepWeekly 4 `
  -KeepMonthly 12 `
  -KeepYearly 2 `
  -Force
```

### Recover Data after Deletion or Failure

List available snapshots and restore the latest snapshot to a dedicated recovery folder:

```powershell
tamias snapshots -Repository "D:\Backups\CorporateRepo"

tamias restore `
  -Repository "D:\Backups\CorporateRepo" `
  -Target "C:\RestoredFiles" `
  -SnapshotId "latest"
```

To recover a specific version, replace `latest` with a snapshot ID returned by `snapshots`. Restores are confirmed before existing files can be overwritten; use `-Force` only for validated automated recovery workflows.

To recover only some files or folders, list them with `-Include` (and leave things out with `-Exclude`), using the same Windows paths they had when they were backed up:

```powershell
tamias restore `
  -Repository "D:\Backups\CorporateRepo" `
  -Target "C:\RestoredFiles" `
  -Include "C:\Users\Public\Documents\report.docx", "C:\Projects\Tamias"
```

Inside a snapshot, restic stores `C:\Users\...` as `/C/Users/...`, and its restore filters only match that form - a plain Windows path silently matches nothing. Tamias converts Windows paths for you; paths already in `/C/...` form and relative patterns such as `*.docx` are passed through. Files are restored under `-Target` with their full original path, e.g. `C:\RestoredFiles\C\Users\Public\Documents\report.docx`.

`snapshots` and `ls` return PowerShell objects, so finding what to restore is ordinary pipeline work. `ls` reports paths in Windows form, ready to pass to `-Include`:

```powershell
# Snapshots from the last week
tamias snapshots -Repository "D:\Backups\CorporateRepo" |
  Where-Object Time -gt (Get-Date).AddDays(-7)

# Every .docx in the latest snapshot that changed this month, restored in one go
$wanted = tamias ls -Repository "D:\Backups\CorporateRepo" -Path "C:\Users\Public\Documents" -Recurse |
  Where-Object { $_.Type -eq 'file' -and $_.Path -like '*.docx' -and $_.ModifiedTime -gt (Get-Date -Day 1) }

tamias restore -Repository "D:\Backups\CorporateRepo" -Target "C:\RestoredFiles" -Include $wanted.Path
```

### Periodically Verify Repository Integrity

Run Restic structural checks and a sampled read check of repository data:

```powershell
tamias verify -Repository "D:\Backups\CorporateRepo"
```

The `verify` action runs `check --read-data-subset=1/10`, allowing periodic integrity checks without reading the entire repository every time.

### Operate on Machines without Administrative Privileges

Tamias first searches for an existing `restic.exe` installation in `PATH`. If no installation is found, it downloads pinned Restic 0.19.1 to:

```text
%LOCALAPPDATA%\Tamias\bin\<version>
```

Each pinned version gets its own folder, so upgrading Tamias also upgrades the restic it downloaded; binaries of older pins are removed after the new one is installed. A `restic.exe` found in `PATH` (for example from `scoop install restic`) is always preferred and used as is, so keep it at 0.16 or later.

The downloaded archive is verified with SHA256 before extraction. This keeps the module and executable in locations writable by the current user, without opening the PowerShell session as administrator.

## Architecture & Key Features

- **Non-Admin Operational Scope:** Executes in a standard user context (`CurrentUser`). Locates or downloads Restic to `%LOCALAPPDATA%\Tamias\bin` and verifies downloads with a pinned SHA256 checksum.
- **Content-Addressable Deduplication:** Uses Restic's variable-size chunk deduplication so identical blocks across files or snapshots consume no additional storage.
- **GFS Retention Engine:** Automates pruning with `--keep-daily`, `--keep-weekly`, `--keep-monthly`, and `--keep-yearly`. Destructive operations require confirmation unless `-Force` or `-Confirm:$false` is supplied, and support `-WhatIf`.
- **Idempotency & Auto-Healing:** Detects repository lock conflicts (Restic's lock error message, or exit code 11 on Restic 0.17+), runs `restic unlock` and retries the command once, so a lock left by a crashed or killed run no longer fails the next backup. `unlock` removes only stale locks - never one held by another running job, in which case the retry fails with a clear message instead of retrying forever. Other failures (wrong password, network errors, full disk) never trigger an unlock.
- **Secure Credential Handling:** Accepts `SecureString` input and machine/user-bound DPAPI credential files, with a `cred-*` lifecycle (save, test, rotate, remove). Credential files are written atomically, and secrets reach Restic through environment variables rather than command-line arguments.
- **Fluent API:** `New-Tamias` returns a chainable client that stops at the first failed, cancelled or invalid step.
- **Live Progress:** `backup` and `restore` run Restic with `--json` and show a progress bar (`Write-Progress`) with percentage, files, bytes and time remaining, raise unreadable-file errors as warnings the moment they happen, and finish with a one-line summary (snapshot ID, new/changed files, data added). The raw JSON lines remain available in the returned object's `StdOut`.
- **Failure Notifications:** a scheduled run that fails or saves an incomplete snapshot shows a Windows notification that opens its log when clicked.
- **Restore Tests:** `restore-test` restores and verifies a random sample of a snapshot, compares unchanged files with their sources and cleans up after itself; scheduled jobs can run it after every backup.
- **Incomplete Is Not Failed:** when restic saves the snapshot but cannot read some files (exit code 3), `backup` warns and returns the result with `Incomplete = $true` and the `SnapshotId` instead of reporting an error; fluent chains and scheduled jobs (`LastTaskResult` 2) carry on.
- **Interruptible, Never Orphaned:** Long runs have no time limit unless `-TimeoutSeconds` is given, and Ctrl+C or a timeout stops restic instead of leaving it running in the background. Restic never waits for console input: a missing password fails immediately instead of hanging.
- **Scheduled Backups without Admin:** `tamias schedule` registers a per-user Task Scheduler job (backup, optional GFS prune, per-run logs) after checking the credential, installation and execution policy it will depend on; `schedules` and `unschedule` manage it.
- **Tab Completion:** Actions (`tamias sch<Tab>`), parameters and `-DaysOfWeek` values complete from the command's own definition, so they never fall out of date; `-JobName` completes with your scheduled Tamias jobs. Works for both `Invoke-Tamias` and the `tamias` alias.

## Installation Guide

### Option A: From Source (Recommended)

Builds, tests and installs the module into your user module folder (`Documents\WindowsPowerShell\Modules`, including when Documents is redirected, e.g. to OneDrive):

```powershell
git clone https://github.com/yorgabr/Tamias.git
Set-Location Tamias
.\tools\Initialize-DevEnvironment.ps1
Invoke-Build Install
```

`Invoke-Build Uninstall` removes that module folder again. It keeps your credentials, job scripts and logs under `%LOCALAPPDATA%\Tamias`, leaves any Scoop copy alone, and warns when scheduled Tamias jobs would be left with no Tamias to import.

### Option B: PowerShell Gallery (Planned)

> **Planned** - Tamias is not published to the PowerShell Gallery yet; this command will work once it is.

```powershell
Install-Module -Name Tamias -Scope CurrentUser -Force
```

### Option C: Scoop Package Manager

Installs the latest release for the current user, without admin rights, and puts Scoop's module folder on `PSModulePath`:

```powershell
scoop bucket add yorgabr https://github.com/yorgabr/scoop-bucket
scoop install yorgabr/tamias
scoop install restic   # optional: Tamias prefers a restic.exe on PATH over its own download
```

`scoop update tamias` upgrades it; scheduled jobs import Tamias by name, so they use the new version from their next run. Use either Scoop or `Invoke-Build Install`, not both: with two copies on `PSModulePath`, `Import-Module Tamias` loads the highest version. To switch from a source install to Scoop, run `Invoke-Build Uninstall` in your clone first.

### Option D: Winget Package Manager (Planned)

> **Planned** - Tamias is not in the Winget repository yet; this command will work once it is.

```cmd
winget install yorgabr.Tamias
```

## Credential Management

The `cred-*` actions manage DPAPI-encrypted credential files. When `-PasswordFile` is omitted they use `%LOCALAPPDATA%\Tamias\repo.cred.xml`, which repository actions also fall back to whenever neither `-Password` nor `-PasswordFile` is given.

```powershell
# Save (prompts for the password unless -Password is given); asks before overwriting
tamias cred-save

# Check that the file exists and decrypts - reports Path, Exists, Valid, HasContent,
# LastWriteTime and Error, never the secret or its length
tamias cred-test

# Change the repository key and the saved credential together
tamias cred-rotate -Repository "D:\Backups\CorporateRepo"

# Delete the credential file (asks for confirmation)
tamias cred-remove
```

`cred-rotate` stages the new credential next to the current one (`repo.cred.xml.pending`) before touching the repository, passes the new password to `restic key passwd` through a short-lived file readable only by your user, and replaces the saved credential only after Restic accepts the change. If anything fails midway, both credentials stay on disk and the error says where each one is. If the process is killed outright, the short-lived plain-text file can survive; the next `cred-rotate` deletes such leftovers once they are more than two hours old, with a warning. New passwords cannot start or end with whitespace, because Restic trims it when reading the new password.

## CLI Quickstart & Subcommands

Repository passwords are never accepted as plain-text strings. Either pass a `SecureString` with `-Password`, or save a credential once with `tamias cred-save` and omit the password from every command:

```powershell
# Interactive: prompt once, then reuse $securePass in the same session
$securePass = Read-Host -AsSecureString -Prompt 'Repository password'

# Recurring / scheduled use: save once, then omit -Password
tamias cred-save
```

### 1. Initialize Repository

```powershell
tamias init -Repository "D:\Backups\CorporateRepo" -Password $securePass
```

### 2. Perform Incremental Backup

```powershell
tamias backup -Repository "D:\Backups\CorporateRepo" -Source "C:\Users\Public\Documents", "C:\Projects"
```

### 3. Run GFS Retention Maintenance

```powershell
tamias gfs-prune -Repository "D:\Backups\CorporateRepo" -KeepDaily 7 -KeepWeekly 4 -KeepMonthly 12 -KeepYearly 2
```

### 4. Verify Repository Data Integrity

```powershell
tamias verify -Repository "D:\Backups\CorporateRepo"
```

### 5. Granular Restoration

```powershell
tamias restore -Repository "D:\Backups\CorporateRepo" -Target "C:\RestoredFiles" -SnapshotId "latest"
```

Restore only part of a snapshot:

```powershell
tamias restore -Repository "D:\Backups\CorporateRepo" -Target "C:\RestoredFiles" -Include "C:\Users\Public\Documents"
```

### 6. Browse Snapshots

```powershell
# Tamias.Snapshot objects: Id, Time, Hostname, Paths (plus Username, Tags, FullId)
tamias snapshots -Repository "D:\Backups\CorporateRepo"

# Tamias.SnapshotEntry objects: Type, Size, ModifiedTime, Path (plus Name, SnapshotPath)
tamias ls -Repository "D:\Backups\CorporateRepo" -SnapshotId "latest" -Path "C:\Users\Public"
```

Without `-Path`, `ls` lists the whole snapshot; with `-Path`, only that folder, or everything below it with `-Recurse`.

### 7. Schedule Unattended Backups

```powershell
# Daily at 21:00 (job name 'Backup' unless -JobName is given)
tamias schedule -Repository "D:\Backups\CorporateRepo" -Source "C:\Users\Public\Documents" -At "21:00"

# Weekly, with exclusions, GFS prune after each successful backup and a 4-hour limit per restic run
tamias schedule -JobName "Projects" -Repository "D:\Backups\CorporateRepo" `
  -Source "C:\Projects" -Exclude "node_modules", "*.tmp" `
  -At "12:30" -DaysOfWeek Monday, Thursday `
  -PruneAfterBackup -KeepDaily 7 -KeepWeekly 4 -KeepMonthly 12 -KeepYearly 2 -TimeoutSeconds 14400

tamias schedules                       # Tamias.ScheduledJob objects
tamias unschedule -JobName "Projects"  # removes the task and its job script, keeps the logs
```

Once a job exists, its name is all you need to work with its repository - handy when you have to restore something and no longer remember where the backups go:

```powershell
tamias snapshots -JobName "Nightly"            # only this job's snapshots, taken on this computer
tamias ls -JobName "Nightly" -Path "C:\Users\Public\Documents"
tamias restore -JobName "Nightly" -Target "D:\Restored" -Include "C:\Users\Public\Documents\report.docx"
tamias backup -JobName "Nightly"               # run the job's backup now
tamias restore-test -JobName "Nightly"         # prove the newest snapshot restores (see below)
```

With `-JobName`, the repository and credential file come from the job's script (so `-Repository` and `-PasswordFile` are refused), and so do the job's sources, excludes, timeout and retention, unless you pass them. `restore` and `ls` without `-SnapshotId` use the newest snapshot **of that job on this computer** - restic's own `latest` would be the newest snapshot of anything in the repository, which may belong to another job or computer sharing it. Pass `-SnapshotId latest` to get restic's meaning instead. The job script is only parsed, never run, to read these settings.

#### Prove that restores work

`restic check` proves the repository is consistent; only a restore proves your files come back. `restore-test` restores a random sample of a snapshot's files (`-SampleSize`, default 5, files up to 64 MiB) into a scratch folder under `%LOCALAPPDATA%\Tamias\restore-test`, then:

- runs the restore with `restic restore --verify`, which reads every restored file again and checks its content against the repository;
- checks that each file came back with the size the snapshot records;
- compares a file byte for byte with its source when the source is still unchanged (same size and modification time) - a check that does not rely on restic at all;
- deletes the scratch folder, since it holds copies of your files.

It returns a `Tamias.RestoreTest` object (`Passed`, `FilesTested`, `BytesTested`, `ComparedWithSource`, `Failures`, `Files`) and reports a failure through the error stream.

```powershell
tamias restore-test -Repository "D:\Backups\CorporateRepo" -SampleSize 20
tamias schedule -JobName "Nightly" -Repository "D:\Backups\CorporateRepo" -Source "C:\Data" -At "21:00" -RestoreTest -PruneAfterBackup
```

With `-RestoreTest`, the scheduled job tests the snapshot it has just saved, **before** any prune deletes older ones, and a failed test fails the run (`LastTaskResult` 1). In the fluent API: `(New-Tamias).WithJob('Nightly').TestRestore().Result()`.

`schedule` writes a small job script to `%LOCALAPPDATA%\Tamias\jobs\<JobName>.ps1` and registers the Task Scheduler task `Tamias - <JobName>` to run it with Windows PowerShell 5.1. Each run is recorded with `Start-Transcript` in `%LOCALAPPDATA%\Tamias\logs\<JobName>\` (the 30 most recent logs are kept), and the run's exit code shows up in `tamias schedules` as `LastTaskResult`: `0` success, `1` failure, `2` snapshot saved but incomplete because some files could not be read (typically files another program keeps open), `267011` not run yet. Jobs scheduled before this distinction existed report an incomplete snapshot as `1` until you run `schedule` for them again. A failed or incomplete run also shows a Windows notification; clicking it opens that run's log. Notifications need nothing installed and no admin rights, but Focus Assist or a policy that disables notifications can hide them - the exit code stays the reliable signal. A run that cannot even import Tamias (for example after uninstalling it) cannot show one. Running `schedule` again with the same `-JobName` replaces the job, after confirmation.

Before registering anything, `schedule` checks what would make the job fail at 21:00 instead of now, and refuses with a clear message when:

- `-Password` is given: nobody is there to type it, so the job needs a credential file (`-PasswordFile`, or the default one saved by `tamias cred-save`);
- the credential file is missing or cannot be decrypted by your user on this machine;
- Tamias is not installed in a module folder (`Invoke-Build Install`), since the job imports it by name - which also means module upgrades apply to existing jobs automatically;
- the effective execution policy is `Restricted` or `AllSigned`, which would block the job script (`Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` needs no admin rights, unless a Group Policy enforces the policy).

Relative paths are made absolute, since the task starts in another folder.

**Why only while you are logged on:** a task that runs whether or not the user is logged on uses the *Password* or *S4U* logon type, and both require the "Log on as a batch job" right, which only Administrators and Backup Operators have by default ([Microsoft: Security contexts for running tasks](https://learn.microsoft.com/en-us/windows/win32/taskschd/security-contexts-for-running-tasks)). An S4U task also cannot use your DPAPI keys, so it could not decrypt the credential file anyway. Tamias therefore registers an *Interactive* task with limited rights, which any standard user can create for their own account. A console window may flash briefly when the job starts.

> `gfs-prune` permanently deletes data outside the retention window, and `restore` may overwrite existing files at `-Target`; both prompt for confirmation unless `-Force` is passed, and both support `-WhatIf`.

## Fluent PowerShell API

`New-Tamias` returns a client whose methods return the client itself, so steps can be chained:

```powershell
$tamias = (New-Tamias).WithRepository('D:\Backups\CorporateRepo').WithPasswordFile()

$tamias.TestCredential().Backup(@('C:\Data', 'C:\Projects')).Verify().Result()

# Nightly backup at 21:00 with GFS prune, at most 4 hours per restic run
$tamias.WithRetention(7, 4, 12, 2).WithTimeout(14400).Schedule(@('C:\Data'), '21:00', 'Nightly', $null, $null, $true).Result()
```

- `WithPasswordFile()` without an argument uses the default credential file; `WithPassword($secureString)` uses an in-memory `SecureString` instead.
- `Backup($sources, $exclude)` and `Restore($target, $snapshotId, $include, $exclude)` accept the same filters as the CLI; the last arguments are optional.
- Every step fails fast: a failed, cancelled or invalid step throws, and the rest of the chain does not run.
- Destructive steps (`Restore`, `GfsPrune`, `RotateCredential`, `RemoveCredential`, and `SaveCredential` over an existing file) ask for confirmation like the CLI. Call `WithForce()` to skip it - required for unattended use.
- `Snapshots()` and `Ls($snapshotId, $path, $recurse)` store the listed objects; an empty result is not an error.
- `WithTimeout($seconds)` limits every later restic run like `-TimeoutSeconds` (0 = no limit), and `WithRetention($daily, $weekly, $monthly, $yearly)` sets the policy `GfsPrune()` and `Schedule()` use; `GfsPrune()` arguments still override it.
- `Schedule($sources, $at, $jobName, $daysOfWeek, $exclude, $pruneAfterBackup)` (everything after `$at` optional), `Unschedule($jobName)` and `Schedules()` mirror the CLI actions; a schedule needs `WithPasswordFile()`, since an in-memory password cannot be used by a scheduled job.
- `WithJob($jobName)` points `Backup()`, `Verify()`, `Restore()`, `GfsPrune()`, `Snapshots()` and `Ls()` at a scheduled job, like `-JobName` on the CLI: `(New-Tamias).WithJob('Nightly').Restore('D:\Restored').Result()` restores the newest snapshot of that job, and `Backup()` needs no sources. `Init()`, the credential steps and `Schedule()` keep using `WithRepository()` and `WithPasswordFile()`.
- `Result()` returns the output of the last step.

## Developer Environment & Building

To bootstrap dependencies, execute tests, and run static code analysis:

```powershell
# 1. Clone and enter the repository
git clone https://github.com/yorgabr/Tamias.git
Set-Location Tamias

# 2. Bootstrap development dependencies (minimum versions in tools/DevDependencies.psd1)
.\tools\Initialize-DevEnvironment.ps1

# 3. Trigger the automated build pipeline
Invoke-Build -File .\tamias.build.ps1
```

The default task runs PSScriptAnalyzer over `src/` and `tools/`, then the Pester unit (`tests/Unit`) and integration (`tests/Integration`) suites; results are written to `output/TestResults.xml` in NUnit XML format. `Invoke-Build Stage` packages the module into `output/Tamias`, `Invoke-Build Install` installs it for the current user, and `Invoke-Build Uninstall` removes that installation. Maintainers release with `Invoke-Build Release`, which runs everything from the version bump to the Scoop bucket update. See [CONTRIBUTING.md](CONTRIBUTING.md) for coding standards, test guidelines and the release process.

## License & Author

- **Author:** Yorga Babuscan ([yorgabr](https://github.com/yorgabr))
- **Email:** [yorgabr@gmail.com](mailto:yorgabr@gmail.com)
- **License:** MIT License
