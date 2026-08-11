<p align="center">
  <img src="https://upload.wikimedia.org/wikipedia/commons/thumb/f/f4/Tamias_striatus_CT.jpg/960px-Tamias_striatus_CT.jpg" alt="Tamias Banner" width="700" style="border-radius: 8px;">
</p>

<h1 align="center">Tamias (tamias)</h1>

<p align="center">
  <strong>Enterprise-Grade, Deduplicated GFS Backup & Restore Engine for Windows Environments</strong>
</p>

<p align="center">
  <a href="https://github.com/yorgabr/Tamias/actions"><img src="https://img.shields.io/github/actions/workflow/status/yorgabr/Tamias/ci.yml?branch=main&style=flat-square&logo=github" alt="CI Status"></a>
  <a href="https://www.powershellgallery.com/packages/Tamias"><img src="https://img.shields.io/powershellgallery/v/Tamias?style=flat-square&logo=powershell" alt="PSGallery Version"></a>
  <a href="https://github.com/yorgabr/Tamias/blob/main/LICENSE"><img src="https://img.shields.io/github/license/yorgabr/Tamias?style=flat-square" alt="License"></a>
  <a href="https://github.com/pester/Pester"><img src="https://img.shields.io/badge/tested%20with-Pester%205%2B-blue?style=flat-square" alt="Pester"></a>
</p>

---

## Executive Summary

**Tamias** (*tam-ee-as*, Greek for *steward* or *storekeeper*, named after the chipmunk genus known for storing provisions) is an open-source backup orchestration system built natively for **PowerShell 5.1+**. Designed specifically for enterprise corporate workstations where **local administrative rights are absent**, standard system agents are restricted, and data integrity is paramount.

By leveraging **Restic** as its underlying storage driver, Tamias provides encrypted, content-addressable, chunk-level deduplicated backups with native support for **Grandfather-Father-Son (GFS)** snapshot retention policies, interrupt-resilient lock cleanup, and full state idempotency.

---

## Table of Contents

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

---

## Architecture & Key Features

* **Non-Admin Operational Scope:** Executes seamlessly in standard user context (`CurrentUser`). Resolves or auto-downloads static Restic binaries to `%LOCALAPPDATA%\Tamias\bin`.
* **Content-Addressable Deduplication:** Uses Rabin Fingerprinting for variable-size chunking, ensuring identical blocks across files or history consume zero extra space.
* **GFS Retention Engine:** Automated pruning according to explicit `--keep-daily`, `--keep-weekly`, `--keep-monthly`, and `--keep-yearly` windows.
* **Idempotency & Auto-Healing:** Traps termination signals and automatically dispatches repository `unlock` routines upon unexpected job interrupts.
* **Native Tab Completion:** Dynamic completers registered for both `Invoke-Tamias` and shortcut alias `tamias`.

---

## Installation Guide

### Option A: PowerShell Gallery (Recommended)

```powershell
Install-Module -Name Tamias -Scope CurrentUser -Force
```

### Option B: Scoop Package Manager

```powershell
scoop bucket add yorgabr [https://github.com/yorgabr/Tamias](https://github.com/yorgabr/Tamias)
scoop install tamias
```

### Option C: Winget Package Manager

```cmd
winget install yorgabr.Tamias
```

---

## CLI Quickstart & Subcommands

### 1. Initialize Repository

```powershell
tamias init -Repository "D:\Backups\CorporateRepo" -Password "StrongSecret123!"
```

### 2. Perform Incremental Backup

```powershell
tamias backup -Repository "D:\Backups\CorporateRepo" -Password "StrongSecret123!" -Source "C:\Users\Public\Documents", "C:\Projects"
```

### 3. Run GFS Retention Maintenance

```powershell
tamias gfs-prune -Repository "D:\Backups\CorporateRepo" -Password "StrongSecret123!" -KeepDaily 7 -KeepWeekly 4 -KeepMonthly 12 -KeepYearly 2
```

### 4. Verify Repository Data Integrity

```powershell
tamias verify -Repository "D:\Backups\CorporateRepo" -Password "StrongSecret123!"
```

### 5. Granular Restoration

```powershell
tamias restore -Repository "D:\Backups\CorporateRepo" -Password "StrongSecret123!" -Target "C:\RestoredFiles" -SnapshotId "latest"
```

---

## Developer Environment & Building

To bootstrap dependencies, execute tests, and run static code analysis:

```powershell
# 1. Bootstrap dev dependencies (Pester 5+, PSScriptAnalyzer, Invoke-Build)
.\Initialize-DevEnvironment.ps1

# 2. Trigger automated build pipeline
Invoke-Build -File .\tamias.build.ps1
```

---

## License & Author

* **Author:** Yorga Babuscan ([yorgabr](https://github.com/yorgabr))
* **Email:** [yorgabr@gmail.com](mailto:yorgabr@gmail.com)
* **License:** MIT License