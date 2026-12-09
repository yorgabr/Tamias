<p align="center"><img src="https://img.shields.io/github/actions/workflow/status/yorgabr/Tamias/ci.yml?branch=main&style=flat-square&logo=github" alt="CI Status"></p>

<p align="center">
  <a href="https://www.powershellgallery.com/packages/Tamias"><img src="https://img.shields.io/powershellgallery/v/Tamias?style=flat-square&logo=powershell" alt="PSGallery Version"></a>
  <a href="https://github.com/yorgabr/Tamias/blob/main/LICENSE"><img src="https://img.shields.io/github/license/yorgabr/Tamias?style=flat-square" alt="License"></a>
  <a href="https://github.com/pester/Pester"><img src="https://img.shields.io/badge/tested%20with-Pester%205%2B-blue?style=flat-square" alt="Pester"></a>
</p>

<h1 align="center">Tamias</h1>

<p align="center">
  <strong>Enterprise-Grade, Deduplicated GFS Backup &amp; Restore Engine for Windows Restricted Environments</strong>
</p>

<p align="center">
  <img src="https://upload.wikimedia.org/wikipedia/commons/thumb/f/f4/Tamias_striatus_CT.jpg/960px-Tamias_striatus_CT.jpg" alt="Tamias Banner" width="700" style="border-radius: 8px;">
</p>

## At a glance...

**Tamias** (*tam-ee-as*, Greek for *steward* or *storekeeper*, named after the chipmunk genus known for storing provisions) is an open-source backup orchestration system built natively for **PowerShell 5.1 and Windows** environments where elevated permissions may not be available.

By leveraging **Restic** as its underlying storage driver, Tamias provides encrypted, content-addressable, chunk-level deduplicated backups with native support for **Grandfather-Father-Son (GFS)** retention. It is designed to run under an ordinary Windows user account and exposes a concise command-line interface for automation, scheduled jobs, and interactive administration.

## Table of Contents

- [At a glance...](#at-a-glance)
- [Use Cases](#use-cases)
  - [Protect Personal Documents and Work Projects](#protect-personal-documents-and-work-projects)
  - [Automate Backups with Scheduled Tasks](#automate-backups-with-scheduled-tasks)
  - [Apply a GFS Retention Policy](#apply-a-gfs-retention-policy)
  - [Recover Data after Deletion or Failure](#recover-data-after-deletion-or-failure)
  - [Periodically Verify Repository Integrity](#periodically-verify-repository-integrity)
  - [Operate on Machines without Administrative Privileges](#operate-on-machines-without-administrative-privileges)
- [Architecture & Key Features](#architecture--key-features)
- [Installation Guide](#installation-guide)
  - [Option A: PowerShell Gallery (Recommended)](#option-a-powershell-gallery-recommended)
  - [Option B: Scoop Package Manager](#option-b-scoop-package-manager)
  - [Option C: Winget Package Manager](#option-c-winget-package-manager)
- [CLI Quickstart & Subcommands](#cli-quickstart--subcommands)
  - [1. Initialize Repository](#1-initialize-repository)
  - [2. Perform Incremental Backup](#2-perform-incremental-backup)
  - [3. Run GFS Retention Maintenance](#3-run-gfs-retention-maintenance)
  - [4. Verify Repository Data Integrity](#4-verify-repository-data-integrity)
  - [5. Granular Restoration](#5-granular-restoration)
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

### Automate Backups with Scheduled Tasks

Create a DPAPI-encrypted credential once and reuse it from a script or scheduled task running as the same user and on the same computer:

```powershell
Read-Host -AsSecureString -Prompt 'Repository password' |
  Export-Clixml -Path "$env:LOCALAPPDATA\Tamias\repo.cred.xml"

# Example scheduled task script:
tamias backup `
  -Repository "D:\Backups\ScheduledRepo" `
  -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" `
  -Source "C:\Data", "C:\Config"
```

The credential file cannot be reused directly by another Windows user or computer. Passwords are not passed as command-line arguments.

### Apply a GFS Retention Policy

Combine daily, weekly, monthly, and yearly retention in a recurring maintenance job:

```powershell
tamias gfs-prune `
  -Repository "D:\Backups\CorporateRepo" `
  -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" `
  -KeepDaily 7 `
  -KeepWeekly 4 `
  -KeepMonthly 12 `
  -KeepYearly 2
```

Because pruning permanently deletes snapshots, Tamias asks for confirmation before it continues. Use `-Force` only in trusted scripts that have been reviewed and tested:

```powershell
tamias gfs-prune `
  -Repository "D:\Backups\CorporateRepo" `
  -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" `
  -KeepDaily 7 `
  -KeepWeekly 4 `
  -KeepMonthly 12 `
  -KeepYearly 2 `
  -Force
```

### Recover Data after Deletion or Failure

List available snapshots and restore the latest snapshot to a dedicated recovery folder:

```powershell
tamias snapshots `
  -Repository "D:\Backups\CorporateRepo" `
  -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml"

tamias restore `
  -Repository "D:\Backups\CorporateRepo" `
  -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" `
  -Target "C:\RestoredFiles" `
  -SnapshotId "latest"
```

To recover a specific version, replace `latest` with a snapshot ID returned by `snapshots`. Restores are confirmed before existing files can be overwritten; use `-Force` only for valid automated recovery workflows.

### Periodically Verify Repository Integrity

Run Restic structural checks and a sampled read check of repository data:

```powershell
tamias verify `
  -Repository "D:\Backups\CorporateRepo" `
  -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml"
```

The `verify` action runs `check --read-data-subset=1/10`, allowing periodic integrity checks without reading the entire repository every time.

### Operate on Machines without Administrative Privileges

Tamias first searches for an existing `restic.exe` installation in `PATH`. If no installation is found, it downloads pinned Restic 0.16.4 to:

```text
%LOCALAPPDATA%\Tamias\bin
```

The downloaded archive is verified with SHA256 before extraction. This keeps the module and executable in locations writable by the current user, without opening the PowerShell session as administrator.

## Architecture & Key Features

- **Non-Admin Operational Scope:** Executes in a standard user context (`CurrentUser`). Locates or downloads Restic to `%LOCALAPPDATA%\Tamias\bin` and verifies downloads with a pinned SHA256 checksum.
- **Content-Addressable Deduplication:** Uses Restic's variable-size chunk deduplication so identical blocks across files or snapshots consume no additional storage.
- **GFS Retention Engine:** Automates pruning with `--keep-daily`, `--keep-weekly`, `--keep-monthly`, and `--keep-yearly`. Destructive operations require confirmation unless `-Force` or `-Confirm:$false` is supplied.
- **Idempotency & Auto-Healing:** Detects stale or conflicting repository locks through stable Restic error messages and attempts to unlock the repository.
- **Native Tab Completion:** Registers dynamic completers for both `Invoke-Tamias` and the `tamias` alias.
- **Secure Credential Handling:** Supports `SecureString` input and machine/user-bound DPAPI credential files (`-PasswordFile`) while forwarding secrets to Restic through environment variables rather than command-line arguments.

## Installation Guide

### Option A: PowerShell Gallery (Recommended)

```powershell
Install-Module -Name Tamias -Scope CurrentUser -Force
```

### Option B: Scoop Package Manager

```powershell
scoop bucket add yorgabr https://github.com/yorgabr/Tamias
scoop install tamias
```

### Option C: Winget Package Manager

```cmd
winget install yorgabr.Tamias
```

## CLI Quickstart & Subcommands

Repository passwords are never accepted as plain-text strings. Choose one of:

```powershell
# Interactive: prompt once per invocation, then reuse $securePass in the same session
$securePass = Read-Host -AsSecureString -Prompt 'Repository password'

# Non-interactive / scheduled tasks: create a DPAPI-encrypted credential file once
# (decryptable only by this Windows user on this machine), then use -PasswordFile
Read-Host -AsSecureString -Prompt 'Repository password' |
    Export-Clixml -Path "$env:LOCALAPPDATA\Tamias\repo.cred.xml"
```

### 1. Initialize Repository

```powershell
tamias init -Repository "D:\Backups\CorporateRepo" -Password $securePass
```

### 2. Perform Incremental Backup

```powershell
tamias backup -Repository "D:\Backups\CorporateRepo" -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" -Source "C:\Users\Public\Documents", "C:\Projects"
```

### 3. Run GFS Retention Maintenance

```powershell
tamias gfs-prune -Repository "D:\Backups\CorporateRepo" -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" -KeepDaily 7 -KeepWeekly 4 -KeepMonthly 12 -KeepYearly 2 -Force
```

### 4. Verify Repository Data Integrity

```powershell
tamias verify -Repository "D:\Backups\CorporateRepo" -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml"
```

### 5. Granular Restoration

```powershell
tamias restore -Repository "D:\Backups\CorporateRepo" -PasswordFile "$env:LOCALAPPDATA\Tamias\repo.cred.xml" -Target "C:\RestoredFiles" -SnapshotId "latest" -Force
```

> `gfs-prune` permanently deletes data outside the retention window, and `restore` may overwrite existing files at `-Target`; both operations prompt for confirmation unless `-Force` is passed.

## Developer Environment & Building

To bootstrap dependencies, execute tests, and run static code analysis:

```powershell
# 1. Clone and enter the repository
git clone https://github.com/yorgabr/Tamias.git
Set-Location Tamias

# 2. Bootstrap development dependencies (Pester 5+, PSScriptAnalyzer, Invoke-Build)
.\tools\Initialize-DevEnvironment.ps1

# 3. Trigger the automated build pipeline
Invoke-Build -File .\tamias.build.ps1
```

The default Invoke-Build task runs PSScriptAnalyzer and the Pester unit suite. Test output is written to `output/TestResults.xml` in NUnit XML format.

## License & Author

- **Author:** Yorga Babuscan ([yorgabr](https://github.com/yorgabr))
- **Email:** [yorgabr@gmail.com](mailto:yorgabr@gmail.com)
- **License:** MIT License
