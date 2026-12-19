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

It uses **[Restic](https://restic.net)** as its storage engine - encrypted, deduplicated, verifiable backups - and adds what a Windows user without administrator rights needs around it: a password that is stored safely, backups that run on a schedule, a retention policy, restores that understand Windows paths, and proof that the backups can actually be restored. Everything runs under your ordinary Windows account, through one command (`tamias`) or a chainable PowerShell API.

```powershell
tamias cred-save                                                  # store the repository password, encrypted for you only
tamias init     -Repository "D:\Backups\Repo"                     # create the repository
tamias schedule -Repository "D:\Backups\Repo" -Source "$env:USERPROFILE\Documents" `
                -At "21:00" -PruneAfterBackup -RestoreTest         # back up, test and prune every night
```

## Table of Contents

- [Why Tamias?](#why-tamias)
- [Concepts in Five Minutes](#concepts-in-five-minutes)
- [Installation](#installation)
  - [Option A: Scoop (Recommended)](#option-a-scoop-recommended)
  - [Option B: From Source](#option-b-from-source)
  - [Option C: PowerShell Gallery (Planned)](#option-c-powershell-gallery-planned)
  - [Option D: Winget (Planned)](#option-d-winget-planned)
- [Quickstart](#quickstart)
- [User Guide](#user-guide)
  - [Credentials](#credentials)
  - [Repository Keys and a Recovery Password](#repository-keys-and-a-recovery-password)
  - [Backing Up](#backing-up)
  - [Browsing Snapshots](#browsing-snapshots)
  - [Restoring](#restoring)
  - [Restoring on Another Computer](#restoring-on-another-computer)
  - [Applying a Retention Policy](#applying-a-retention-policy)
  - [Verifying Integrity and Proving Restores](#verifying-integrity-and-proving-restores)
  - [Scheduling Unattended Backups](#scheduling-unattended-backups)
  - [Working with a Job by Name](#working-with-a-job-by-name)
- [How Tamias Behaves](#how-tamias-behaves)
- [Fluent PowerShell API](#fluent-powershell-api)
- [Command Reference](#command-reference)
- [Developer Environment & Building](#developer-environment--building)
- [License & Author](#license--author)

## Why Tamias?

Restic is an excellent backup engine, but on a Windows machine where you are not an administrator, a working backup *routine* needs more than the engine. You have to keep the repository password somewhere a script can read but nobody else can; run backups on a schedule without the rights Task Scheduler normally asks for; thin out old snapshots without losing history; deal with restic storing `C:\Users\...` as `/C/Users/...`; clean up after a run that crashed and left the repository locked; and, sooner or later, find out whether the backups can really be restored.

Tamias is the steward that takes care of those chores. It follows a few principles throughout:

- **No administrator rights, ever.** Tamias, restic, credentials, job scripts and logs all live in your own profile, and scheduled jobs are registered for your own account only.
- **Secrets never appear in plain text** - not on disk, where the password is encrypted with Windows DPAPI, and not on a command line, where every user could see it in Task Manager. Restic receives it through its process environment only.
- **Refuse early, fail loudly.** Parameters that make no sense for an action are rejected instead of ignored, and `schedule` checks everything that would make a job fail at 21:00 - while you are still there to fix it.
- **Destructive means deliberate.** Restoring over files, pruning snapshots and replacing credentials or jobs always ask first, unless you say `-Force`; all of them support `-WhatIf`.
- **A backup is only as good as its last restore.** `restore-test` restores a sample of files, verifies them and compares them with the originals, and scheduled jobs can do it every night.
- **Objects, not text.** Snapshots, file listings, jobs and test results are PowerShell objects, ready for `Where-Object`, `Sort-Object` and your own scripts.

## Concepts in Five Minutes

**Repository.** The place where restic keeps your backups: a folder (`D:\Backups\Repo`), a network share (`\\nas\backup`) or a remote backend (`sftp:`, `s3:`, `rest:` and others restic supports). Everything in it is encrypted with the repository password.

**Snapshot.** One backup run: the state of the chosen folders at that moment, with an ID such as `4f2a9c1b`. Restoring means picking a snapshot and copying files out of it.

**Deduplication.** Restic splits files into chunks and stores each distinct chunk once. A nightly backup of a folder that barely changed adds very little data, even though every snapshot looks complete.

**Retention (GFS).** Keeping every snapshot forever wastes space; keeping only the newest loses history. *Grandfather-Father-Son* keeps the newest snapshot of each of the last N days, weeks, months and years. With the defaults (7 daily, 4 weekly, 12 monthly, 1 yearly) you can go back to any of the last seven days, any week of the last month, any month of the last year - and the space used stays bounded.

**Credential file.** The repository password, saved with `tamias cred-save` and encrypted with DPAPI, the Windows Data Protection API. Only your Windows user on this computer can decrypt it, without any extra key to manage - and a copy of the file is useless anywhere else.

**Repository key.** Restic accepts several passwords for one repository; each is stored in the repository as a *key*. All keys open the same data. A second key whose password you keep away from this computer is what lets you restore when this computer - and with it the credential file - is gone.

**Job.** A scheduled backup registered with `tamias schedule`: a Task Scheduler task called `Tamias - <JobName>` that runs a small script Tamias generates. Once a job exists, its name is enough to back up, browse, restore or test it.

## Installation

Tamias needs Windows 10 or 11 with Windows PowerShell 5.1, the version built into Windows. It uses a `restic.exe` found on `PATH` (for example from `scoop install restic`; version 0.16 or later); if there is none, it downloads a pinned, checksum-verified restic into `%LOCALAPPDATA%\Tamias\bin` on first use.

### Option A: Scoop (Recommended)

Installs the latest release for the current user, without admin rights, and puts Scoop's module folder on `PSModulePath`:

```powershell
scoop bucket add yorgabr https://github.com/yorgabr/scoop-bucket
scoop install yorgabr/tamias
scoop install restic   # optional: Tamias prefers a restic.exe on PATH over its own download
```

`scoop update tamias` upgrades it. Scheduled jobs import Tamias by name, so they use the new version from their next run.

### Option B: From Source

Builds, tests and installs the module into your user module folder (`Documents\WindowsPowerShell\Modules`, including when Documents is redirected, e.g. to OneDrive):

```powershell
git clone https://github.com/yorgabr/Tamias.git
Set-Location Tamias
.\tools\Initialize-DevEnvironment.ps1
Invoke-Build Install
```

`Invoke-Build Uninstall` removes that module folder again. It keeps your credentials, job scripts and logs under `%LOCALAPPDATA%\Tamias`, leaves any Scoop copy alone, and warns when scheduled Tamias jobs would be left with no Tamias to import.

> Use either Scoop or `Invoke-Build Install`, not both: with two copies on `PSModulePath`, `Import-Module Tamias` loads the highest version. To switch from a source install to Scoop, run `Invoke-Build Uninstall` in your clone first.

### Option C: PowerShell Gallery (Planned)

> **Planned** - Tamias is not published to the PowerShell Gallery yet; this command will work once it is.

```powershell
Install-Module -Name Tamias -Scope CurrentUser -Force
```

### Option D: Winget (Planned)

> **Planned** - Tamias is not in the Winget repository yet; this command will work once it is.

```cmd
winget install yorgabr.Tamias
```

## Quickstart

From an empty disk to a nightly, self-testing backup:

```powershell
# 1. Save the repository password once (you are prompted for it); every later command uses it
tamias cred-save

# 2. Create the repository
tamias init -Repository "D:\Backups\Repo"

# 3. First backup - the slowest one; later backups only add what changed
tamias backup -Repository "D:\Backups\Repo" -Source "$env:USERPROFILE\Documents", "C:\Projects"

# 4. See what was saved
tamias snapshots -Repository "D:\Backups\Repo"

# 5. From now on: every night at 21:00, back up, prove the snapshot restores, apply retention
tamias schedule -JobName "Nightly" -Repository "D:\Backups\Repo" `
  -Source "$env:USERPROFILE\Documents", "C:\Projects" `
  -At "21:00" -RestoreTest -PruneAfterBackup

# 6. Check on it now and then (LastTaskResult 0 = success)
tamias schedules
```

When something goes wrong, `tamias restore -JobName "Nightly" -Target "D:\Restored" -Include "C:\Projects\report.docx"` brings a file back without having to remember where the backups are.

## User Guide

### Credentials

Restic encrypts the repository with a password, and every command needs it. Typing it each time does not work for scheduled backups; storing it in a text file would expose it. Tamias stores it **encrypted with DPAPI**: Windows derives the key from your logon, so only your user, on this computer, can decrypt the file - nothing else to keep secret, and a copied file is useless elsewhere. The flip side: a credential file must be created again for another user or computer.

The `cred-*` actions manage that file. Without `-PasswordFile` they use `%LOCALAPPDATA%\Tamias\repo.cred.xml`, and every repository action falls back to the same file when neither `-Password` nor `-PasswordFile` is given:

```powershell
# Save (prompts for the password unless -Password is given); asks before overwriting
tamias cred-save

# Check that the file exists and decrypts - reports Path, Exists, Valid, HasContent,
# LastWriteTime and Error, never the secret or even its length
tamias cred-test

# Change the repository password and the saved credential together
tamias cred-rotate -Repository "D:\Backups\Repo"

# Delete the credential file (asks for confirmation)
tamias cred-remove
```

For a one-off command you can also pass the password as a `SecureString`; plain-text strings are never accepted:

```powershell
$securePass = Read-Host -AsSecureString -Prompt 'Repository password'
tamias snapshots -Repository "D:\Backups\Other" -Password $securePass
```

**How `cred-rotate` stays safe.** The repository password and the saved credential must never get out of step, or the repository could no longer be opened. So `cred-rotate`:

1. stages the new password, DPAPI-encrypted, next to the current file (`repo.cred.xml.pending`);
2. lets restic change the repository key (`restic key passwd`), handing it the new password through a short-lived file readable only by your user - restic takes a new password non-interactively only from a file;
3. on success, swaps the staged file in over the old one; on failure, deletes it, because the old credential is still the right one.

Whatever is interrupted, one of the two files on disk matches the repository, and the error message says which file is where. If the process is killed outright, the short-lived plain-text file can survive; the next `cred-rotate` deletes such leftovers once they are more than two hours old, with a warning. New passwords cannot start or end with whitespace, because restic trims it when reading the new password and the two would no longer match.

**The credential file is not a backup of the password.** It protects the password on this computer, and dies with it. Without the password the repository cannot be read by anyone - restic has no way around it, by design. Keep the password itself somewhere else too, or, better, add a recovery key (next section).

### Repository Keys and a Recovery Password

A restic repository is not locked by one password but by *keys*: each key is a small file in the repository that holds the repository's master key, encrypted with one password. Every key opens the same data, and removing a key only stops *its* password from working. So you can give a repository a second, **recovery** password, kept away from this computer:

```powershell
# Add a key; you type its password twice, because a typo here is found only when it is too late
tamias key-add -Repository "\\nas\backup\repo" -KeyLabel recovery

# Tamias.RepositoryKey objects: Id, Current, UserName, HostName, Created (plus FullId)
tamias key-list -Repository "\\nas\backup\repo"

# Remove a key you no longer trust (asks first); its password stops opening the repository
tamias key-remove -Repository "\\nas\backup\repo" -KeyId 5c657874
```

Keep the recovery password in a password manager or on paper in a safe place - not in a file next to the backups. Day to day nothing changes: the credential file keeps opening the repository with the original key. If the recovery password leaks, `key-remove` revokes it without touching the everyday password; `cred-rotate` changes only the everyday key and leaves the recovery key alone.

Some rules that keep this safe:

- `key-add` refuses a password equal to the one in use (it would protect against nothing), and, like `cred-rotate`, passwords that start or end with whitespace. Restic reads the new password from a short-lived file readable only by you, deleted right afterwards.
- `-KeyLabel` records a name in the key (restic's "user" field), so `key-list` shows which key is which; without it, restic records your Windows user name.
- `key-remove` takes the `Id` from `key-list` (four or more characters of it) and refuses a prefix that matches more than one key. It also refuses the key marked `Current`: that is the key the password in use opens. To remove it, run `key-remove` with another key's password.
- With `-JobName`, the key actions use the job's repository and credential file.

### Backing Up

```powershell
tamias backup -Repository "D:\Backups\Repo" -Source "C:\Users\Public\Documents", "C:\Projects"
```

Each backup creates a new snapshot. Thanks to deduplication only changed data is stored, so frequent backups are cheap. While restic works, a progress bar shows percentage, files, bytes and time remaining; files that cannot be read are reported as warnings the moment they occur; and a one-line summary closes the run (snapshot ID, new and changed files, data added).

Leave out caches, temporary files or anything else with `-Exclude`, using normal Windows paths or patterns (matched case-insensitively, like Windows itself):

```powershell
tamias backup -Repository "D:\Backups\Repo" -Source "C:\Projects" -Exclude "C:\Projects\*\node_modules", "*.tmp"
```

**Incomplete is not failed.** When restic saves the snapshot but cannot read some files - typically a file another program keeps open, such as a mailbox - it ends with exit code 3. Tamias reports that as a warning, not an error, and the result carries `Incomplete = $true` and the `SnapshotId`: the snapshot exists and can be restored, it just lacks those files. An exit code 3 without a saved snapshot is still a failure.

### Browsing Snapshots

`snapshots` and `ls` return PowerShell objects:

```powershell
# Tamias.Snapshot objects: Id, Time, Hostname, Paths (plus Username, Tags, FullId)
tamias snapshots -Repository "D:\Backups\Repo"

# Tamias.SnapshotEntry objects: Type, Size, ModifiedTime, Path (plus Name, SnapshotPath)
tamias ls -Repository "D:\Backups\Repo" -SnapshotId "latest" -Path "C:\Users\Public"
```

Without `-Path`, `ls` lists the whole snapshot; with `-Path`, only that folder, or everything below it with `-Recurse`. When several computers back up into the same repository, `-Hostname` keeps the snapshots of one of them (see [Restoring on Another Computer](#restoring-on-another-computer)). Paths are shown in their Windows form, so finding what to restore is ordinary pipeline work:

```powershell
# Snapshots from the last week
tamias snapshots -Repository "D:\Backups\Repo" | Where-Object Time -gt (Get-Date).AddDays(-7)
```

### Restoring

Restore a whole snapshot into a recovery folder:

```powershell
tamias restore -Repository "D:\Backups\Repo" -Target "C:\RestoredFiles" -SnapshotId "latest"
```

Replace `latest` with an ID from `snapshots` to go back to an older version. Restoring asks for confirmation, because files already at `-Target` may be overwritten; `-WhatIf` shows what would happen.

To restore only some files or folders, list them with `-Include` (and leave things out with `-Exclude`), using the Windows paths they had when they were backed up:

```powershell
tamias restore -Repository "D:\Backups\Repo" -Target "C:\RestoredFiles" `
  -Include "C:\Users\Public\Documents\report.docx", "C:\Projects\Tamias"
```

**Why Tamias converts paths.** Inside a snapshot, restic stores `C:\Users\...` as `/C/Users/...`, and its restore filters only match that form - a plain Windows path would silently match nothing and restore nothing. Tamias converts Windows paths for you; paths already in `/C/...` form and relative patterns such as `*.docx` pass through unchanged. Files are restored under `-Target` with their full original path, e.g. `C:\RestoredFiles\C\Users\Public\Documents\report.docx`, so nothing at the original location is touched.

Because `ls` reports Windows paths, its output feeds `-Include` directly:

```powershell
# Every .docx changed this month, restored in one go
$wanted = tamias ls -Repository "D:\Backups\Repo" -Path "C:\Users\Public\Documents" -Recurse |
  Where-Object { $_.Type -eq 'file' -and $_.Path -like '*.docx' -and $_.ModifiedTime -gt (Get-Date -Day 1) }

tamias restore -Repository "D:\Backups\Repo" -Target "C:\RestoredFiles" -Include $wanted.Path
```

If such a filter matches nothing, `-Include` arrives empty and Tamias refuses to restore, instead of quietly restoring the whole snapshot.

### Restoring on Another Computer

A repository belongs to no computer: whoever can reach it and knows a password can restore from it. That is what makes it a backup. On a new or borrowed computer, four things differ from the one that made the backups:

1. **Reach the repository.** A network share or an external disk works; a repository on the old computer's internal disk travels only with that disk.
2. **Bring the password, not the credential file.** The DPAPI file cannot be decrypted on another computer. Type the password - the everyday one or a [recovery key](#repository-keys-and-a-recovery-password)'s - and either save it for this computer with `tamias cred-save`, or pass it just for the session with `-Password (Read-Host -AsSecureString)`.
3. **Name the old computer, not a job.** The old computer's scheduled job does not exist here, so `-JobName` cannot pick the snapshot. `-Hostname` does: `snapshots` lists only that computer's snapshots, and `ls`, `restore` and `restore-test` use the newest snapshot taken there - restic's own `latest` would be the newest snapshot of *any* computer in the repository.
4. **Restore into a new folder.** Files come back under `-Target` with their full original path. Without administrator rights, their original owners and NTFS permissions may not all come back; the content does.

```powershell
$pass = Read-Host -AsSecureString -Prompt 'Repository password'

# Which computers have snapshots here? (the Hostname column)
tamias snapshots -Repository "\\nas\backup\repo" -Password $pass

# The old computer's snapshots, newest first; then look inside the newest one
tamias snapshots -Repository "\\nas\backup\repo" -Password $pass -Hostname OLD-PC
tamias ls -Repository "\\nas\backup\repo" -Password $pass -Hostname OLD-PC -Path "C:\Users\Public\Documents"

# Restore its documents from the newest snapshot
tamias restore -Repository "\\nas\backup\repo" -Password $pass -Hostname OLD-PC -Target "D:\Restored" `
  -Include "C:\Users\Public\Documents"
```

Host names are compared ignoring case, and a name that matches nothing gets an answer listing the computers that *are* in the repository. `-Hostname` picks the snapshot itself, so it is not combined with `-SnapshotId` (an ID already names one computer's snapshot) or `-JobName` (which means this computer). If the old computer ran several jobs, its newest snapshot is that of whichever job ran last: list them with `snapshots -Hostname` and pass the `Id` you want with `-SnapshotId`.

Rehearse this once, while the old computer still works: restore a few files on another computer with only the password - or only the recovery password. `restore-test` proves that the data comes back, but it runs where the credential file is, so it cannot prove that *you* can get in without it.

### Applying a Retention Policy

```powershell
tamias gfs-prune -Repository "D:\Backups\Repo" -KeepDaily 7 -KeepWeekly 4 -KeepMonthly 12 -KeepYearly 2
```

`gfs-prune` runs `restic forget --prune`: *forget* decides which snapshots fall outside the policy (see [Retention (GFS)](#concepts-in-five-minutes)) and removes them from the list, and *prune* deletes the data no remaining snapshot needs. Because that data is gone for good, Tamias asks for confirmation first, and `-WhatIf` shows what would happen. Pass `-Force` only in reviewed, tested scripts - or let a scheduled job do it with `-PruneAfterBackup`.

### Verifying Integrity and Proving Restores

There are two different questions, and Tamias answers both.

**Is the repository intact?**

```powershell
tamias verify -Repository "D:\Backups\Repo"
```

`verify` runs `restic check --read-data-subset=1/10`: it checks the repository's structure and also reads back and verifies one tenth of the stored data, without the time and bandwidth of reading the whole repository. That tenth is always the same one (part 1 of 10); to cover all data, run `restic check --read-data` directly from time to time.

**Do my files really come back?** A consistent repository does not yet prove that your files can be restored, and a backup nobody has ever restored is only a hope. `restore-test` answers that question directly:

```powershell
tamias restore-test -Repository "D:\Backups\Repo" -SampleSize 20
```

It restores a random sample of a snapshot's files (`-SampleSize`, default 5, files up to 64 MiB) into a scratch folder under `%LOCALAPPDATA%\Tamias\restore-test`, then:

- restores with `restic restore --verify`, which reads every restored file again and checks it against the repository;
- checks that each file came back with the size the snapshot records;
- compares a file byte for byte with its original when the original is still unchanged (same size and modification time) - a check that does not rely on restic at all;
- deletes the scratch folder, since it holds copies of your files.

It returns a `Tamias.RestoreTest` object (`Passed`, `FilesTested`, `BytesTested`, `ComparedWithSource`, `Failures`, `Files`) and reports a failure through the error stream. Because the sample is random, repeated tests cover more and more of the backup.

### Scheduling Unattended Backups

Save the credential once, then let Tamias register the task - no administrator rights, no stored Windows password:

```powershell
tamias cred-save

# Daily at 21:00 (job name 'Backup' unless -JobName is given)
tamias schedule -Repository "D:\Backups\Repo" -Source "C:\Users\Public\Documents" -At "21:00"

# Weekly, with exclusions, a restore test and GFS prune after each backup, and a 4-hour limit per restic run
tamias schedule -JobName "Projects" -Repository "D:\Backups\Repo" `
  -Source "C:\Projects" -Exclude "node_modules", "*.tmp" `
  -At "12:30" -DaysOfWeek Monday, Thursday `
  -RestoreTest -PruneAfterBackup -KeepDaily 7 -KeepWeekly 4 -KeepMonthly 12 -KeepYearly 2 -TimeoutSeconds 14400

tamias schedules                       # Tamias.ScheduledJob objects: State, NextRunTime, LastRunTime, LastTaskResult
tamias unschedule -JobName "Projects"  # removes the task and its job script, keeps the logs
```

**What a job is.** `schedule` writes a small script to `%LOCALAPPDATA%\Tamias\jobs\<JobName>.ps1` and registers the Task Scheduler task `Tamias - <JobName>` to run it with Windows PowerShell 5.1. A script keeps the task's command line short and readable, and it is also the job's definition: Tamias reads the settings back from it when you use [`-JobName`](#working-with-a-job-by-name). Each run then:

1. backs up;
2. with `-RestoreTest`, test-restores the snapshot it has just saved - **before** any prune deletes older ones;
3. with `-PruneAfterBackup`, applies the retention policy;
4. records everything with `Start-Transcript` in `%LOCALAPPDATA%\Tamias\logs\<JobName>\` (the 30 most recent logs are kept);
5. on failure or an incomplete snapshot, shows a Windows notification that opens that run's log when clicked;
6. ends with an exit code that `tamias schedules` shows as `LastTaskResult`.

| `LastTaskResult` | Meaning |
| --- | --- |
| `0` | Success |
| `1` | Failure (including a failed restore test) |
| `2` | Snapshot saved but incomplete: some files could not be read, typically because another program keeps them open |
| `267011` | The task has not run yet |

Notifications need nothing installed and no admin rights, but Focus Assist or a policy that disables notifications can hide them; the exit code stays the reliable signal. A run that cannot even import Tamias (for example after uninstalling it) cannot show one. Jobs created by older Tamias versions gain the newer behaviors (exit code 2, notifications, restore tests) when you run `schedule` for them again with the same `-JobName`, which replaces a job after confirmation.

**Checked before registering.** A job fails at night, when nobody is watching, so `schedule` refuses up front, with a clear message, when:

- `-Password` is given - nobody will be there to type it, so a job needs a credential file (`-PasswordFile`, or the default one saved by `tamias cred-save`);
- the credential file is missing, or your user cannot decrypt it on this machine;
- Tamias is not installed in a module folder (Scoop or `Invoke-Build Install`), since the job imports it by name - which is also why module upgrades reach existing jobs automatically;
- the effective execution policy is `Restricted` or `AllSigned`, which would block the job script (`Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` needs no admin rights, unless a Group Policy enforces the policy).

Relative paths are made absolute, since the task starts in another folder. Runs have no time limit unless `-TimeoutSeconds` is given, because a first backup can take hours.

**Why jobs run only while you are logged on.** A task that runs whether or not the user is logged on uses the *Password* or *S4U* logon type, and both require the "Log on as a batch job" right, which only Administrators and Backup Operators have by default ([Microsoft: Security contexts for running tasks](https://learn.microsoft.com/en-us/windows/win32/taskschd/security-contexts-for-running-tasks)). An S4U task could not use your DPAPI keys either, so it could not decrypt the credential file. Tamias therefore registers an *Interactive* task with limited rights, which any standard user can create for their own account. A run missed because you were logged off starts as soon as possible afterwards. A console window may flash briefly when the job starts.

If you prefer to write your own scheduled script instead, remember that it cannot answer confirmation prompts: destructive actions (`gfs-prune`, `restore`) need `-Force` there.

### Working with a Job by Name

Once a job exists, its name is all you need to work with its repository - handy when you have to restore something and no longer remember where the backups go:

```powershell
tamias snapshots    -JobName "Nightly"     # only this job's snapshots, taken on this computer
tamias ls           -JobName "Nightly" -Path "C:\Users\Public\Documents"
tamias restore      -JobName "Nightly" -Target "D:\Restored" -Include "C:\Users\Public\Documents\report.docx"
tamias backup       -JobName "Nightly"     # run the job's backup now
tamias restore-test -JobName "Nightly"     # prove the newest snapshot restores
```

With `-JobName`, the repository and credential file come from the job's script (so `-Repository` and `-PasswordFile` are refused), and so do the job's sources, excludes, timeout and retention, unless you pass them yourself. The script is only parsed, never run, to read these settings.

**What "latest" means here.** A repository can be shared by several jobs and computers, so restic's own `latest` is simply the newest snapshot of *anything* in it. With `-JobName`, `restore`, `ls` and `restore-test` without `-SnapshotId` use instead the newest snapshot **of that job on this computer** - same source folders, same host. Pass `-SnapshotId latest` explicitly to get restic's meaning.

## How Tamias Behaves

**Confirmation.** `restore`, `gfs-prune`, `cred-rotate`, `key-remove`, overwriting or removing a credential file, and replacing or removing a job ask before they act. `-WhatIf` shows what would happen without changing anything; `-Force` skips the question and is meant for reviewed, unattended scripts.

**Passwords.** Restic receives the repository password through the environment of its own process, never as a command-line argument - those are visible to every user in Task Manager.

**Live progress.** `backup` and `restore` run restic with `--json` and turn its output into a progress bar, immediate warnings and a one-line summary. The raw JSON lines stay available in the returned object's `StdOut`.

**Interruptible, never orphaned.** There is no time limit unless `-TimeoutSeconds` is given. Ctrl+C or a timeout stops restic instead of leaving it running in the background, and restic never waits for console input: a missing password fails at once instead of hanging on a prompt nobody sees.

**Stale locks.** Restic locks the repository while it works, and a run that crashed or was killed leaves its lock behind - restic does not skip such locks on its own, so every later run would fail. When a command fails only because of a lock (restic's lock message, or exit code 11 on restic 0.17+), Tamias runs `restic unlock` and retries the command once. `unlock` removes only stale locks, never one held by another running job; if the retry meets a live lock, Tamias says so and stops instead of retrying forever. Other failures - wrong password, network errors, a full disk - never trigger an unlock.

**Which restic.** A `restic.exe` on `PATH` is always preferred and used as is (keep it at 0.16 or later). Otherwise Tamias downloads the pinned version (currently 0.19.1) into `%LOCALAPPDATA%\Tamias\bin\<version>` and checks the archive against its pinned SHA256 checksum before extracting anything. Each pinned version gets its own folder, so upgrading Tamias also upgrades the restic it downloaded; binaries of older pins are removed afterwards.

**Results.** `snapshots`, `ls`, `key-list`, `key-add`, `schedules` and `restore-test` return objects (`Tamias.Snapshot`, `Tamias.SnapshotEntry`, `Tamias.RepositoryKey`, `Tamias.ScheduledJob`, `Tamias.RestoreTest`); the other repository actions return restic's result (`ExitCode`, `StdOut`, `StdErr`). A failure is reported through the error stream (`Write-Error`), so `-ErrorAction` and `try`/`catch` work as usual, and the result is still returned for inspection.

**Tab completion.** Actions (`tamias sch<Tab>`), parameters and `-DaysOfWeek` values complete from the command's own definition, so they never fall out of date; `-JobName` completes with your scheduled Tamias jobs. This works for both `Invoke-Tamias` and the `tamias` alias.

## Fluent PowerShell API

For scripts, `New-Tamias` returns a client that remembers its settings and whose methods return the client itself, so a whole workflow reads as one chain:

```powershell
$tamias = (New-Tamias).WithRepository('D:\Backups\Repo').WithPasswordFile()

$tamias.TestCredential().Backup(@('C:\Data', 'C:\Projects')).Verify().Result()

# Nightly backup at 21:00 with GFS prune, at most 4 hours per restic run
$tamias.WithRetention(7, 4, 12, 2).WithTimeout(14400).Schedule(@('C:\Data'), '21:00', 'Nightly', $null, $null, $true).Result()

# Restore the newest snapshot of a job, and prove a job's backups restore
(New-Tamias).WithJob('Nightly').WithForce().Restore('D:\Restored').Result()
(New-Tamias).WithJob('Nightly').TestRestore().Result()

# On a replacement computer: restore the old computer's newest snapshot
(New-Tamias).WithRepository('\\nas\backup\repo').WithPassword($pass).FromHost('OLD-PC').WithForce().Restore('D:\Restored').Result()
```

Every step **fails fast**: a failed, cancelled or invalid step throws, and the rest of the chain does not run - a backup never runs after a failed `TestCredential()`, and a prune never runs after a failed backup. An incomplete backup is not a failure, so the chain goes on.

| Group | Methods |
| --- | --- |
| Settings | `WithRepository($path)`, `WithPassword($secureString)`, `WithPasswordFile($path)` (no argument: the default credential file), `WithForce()`, `WithTimeout($seconds)`, `WithRetention($daily, $weekly, $monthly, $yearly)`, `WithJob($jobName)`, `FromHost($hostname)` |
| Credentials | `SaveCredential()`, `TestCredential()`, `RotateCredential()`, `RemoveCredential()` |
| Keys | `Keys()`, `AddKey($newPassword, $label)` (no password: prompted for twice), `RemoveKey($keyId)` |
| Repository | `Init()`, `Backup($sources, $exclude)`, `Verify()`, `Restore($target, $snapshotId, $include, $exclude)`, `GfsPrune()`, `Snapshots()`, `Ls($snapshotId, $path, $recurse)`, `TestRestore($sampleSize, $snapshotId)` |
| Scheduling | `Schedule($sources, $at, $jobName, $daysOfWeek, $exclude, $pruneAfterBackup)`, `Unschedule($jobName)`, `Schedules()` |
| Result | `Result()` - the output of the last step |

Arguments after the first are optional. Some details worth knowing:

- Destructive steps (`Restore`, `GfsPrune`, `RotateCredential`, `RemoveCredential`, `RemoveKey`, `SaveCredential` over an existing file, `Unschedule`, `Schedule` over an existing job) ask for confirmation like the CLI. `WithForce()` skips it, which unattended scripts need.
- `WithTimeout()` limits every later restic run like `-TimeoutSeconds` (0 = no limit). `WithRetention()` sets the policy `GfsPrune()` and `Schedule()` use; `GfsPrune()` arguments still override it.
- `WithJob()` points `Backup()`, `Verify()`, `Restore()`, `GfsPrune()`, `Snapshots()`, `Ls()` and `TestRestore()` (and the key steps) at a scheduled job, like `-JobName`: `Backup()` then needs no sources, and `Restore()` uses the job's newest snapshot. `Init()`, the credential steps and `Schedule()` keep using `WithRepository()` and `WithPasswordFile()`.
- `FromHost()` makes `Snapshots()`, `Ls()`, `Restore()` and `TestRestore()` use another computer's snapshots, like `-Hostname`.
- `Schedule()` needs `WithPasswordFile()`: an in-memory password cannot be used by a scheduled job.
- `Snapshots()`, `Ls()` and `Keys()` store the listed objects; an empty result is not an error.
- A failed step ends with the chain's own exception, including restic's error output - also when your script runs with `$ErrorActionPreference = 'Stop'`.

## Command Reference

Run `tamias -Help` for the full parameter documentation, and `tamias -Version` for the installed version.

| Action | What it does | Main parameters |
| --- | --- | --- |
| `cred-save` | Saves the repository password, DPAPI-encrypted | `-PasswordFile`, `-Password`, `-Force` |
| `cred-test` | Checks that a credential file exists and decrypts | `-PasswordFile` |
| `cred-rotate` | Changes the repository password and the saved credential together | `-Repository`, `-PasswordFile`, `-NewPassword` |
| `cred-remove` | Deletes a credential file | `-PasswordFile`, `-Force` |
| `key-list` | Lists the repository's keys (passwords) as objects | `-Repository` or `-JobName` |
| `key-add` | Adds a key with another password, e.g. for recovery | `-NewPassword`, `-KeyLabel` |
| `key-remove` | Removes a key, so its password no longer works | `-KeyId`, `-Force` |
| `init` | Creates a repository | `-Repository` |
| `backup` | Saves a new snapshot | `-Repository` or `-JobName`, `-Source`, `-Exclude` |
| `snapshots` | Lists snapshots as objects | `-Repository` or `-JobName`, `-Hostname` |
| `ls` | Lists a snapshot's files as objects | `-SnapshotId` or `-Hostname`, `-Path`, `-Recurse` |
| `restore` | Restores a snapshot, or part of it | `-Target`, `-SnapshotId` or `-Hostname`, `-Include`, `-Exclude` |
| `gfs-prune` | Applies the GFS retention policy | `-KeepDaily`, `-KeepWeekly`, `-KeepMonthly`, `-KeepYearly` |
| `verify` | Checks repository structure and one tenth of the data | `-Repository` or `-JobName` |
| `restore-test` | Restores and verifies a random sample of files | `-SampleSize`, `-SnapshotId` or `-Hostname` |
| `schedule` | Registers or replaces a scheduled job | `-JobName`, `-Source`, `-At`, `-DaysOfWeek`, `-RestoreTest`, `-PruneAfterBackup` |
| `schedules` | Lists Tamias jobs and their last results | |
| `unschedule` | Removes a job and its script (keeps the logs) | `-JobName` |

Every repository action also accepts `-Password` or `-PasswordFile` (otherwise the default credential file is used) and `-TimeoutSeconds`.

## Developer Environment & Building

```powershell
git clone https://github.com/yorgabr/Tamias.git
Set-Location Tamias
.\tools\Initialize-DevEnvironment.ps1     # Pester, PSScriptAnalyzer, Invoke-Build (minimum versions in tools/DevDependencies.psd1)
Invoke-Build                              # static analysis, then the unit and integration tests
```

`Invoke-Build Stage` assembles the module in `output/Tamias`, `Invoke-Build Package` builds the release zip, `Invoke-Build Install` and `Invoke-Build Uninstall` manage a source installation, and maintainers release with `Invoke-Build Release`, which runs everything from the version bump to the Scoop bucket update. [CONTRIBUTING.md](CONTRIBUTING.md) explains the project's design rules, the Windows PowerShell 5.1 pitfalls it guards against, how the tests are organized and how releases work.

## License & Author

- **Author:** Yorga Babuscan ([yorgabr](https://github.com/yorgabr))
- **Email:** [yorgabr@gmail.com](mailto:yorgabr@gmail.com)
- **License:** MIT License
