# CYPC

CYPC is a safety-first Windows PowerShell 5.1 cleanup script for Windows 10 and Windows 11. It removes temporary files, GPU shader caches, browser caches, Delivery Optimization cache data, DNS cache entries, and—with explicit confirmation—Windows activity history and Recycle Bin contents.

CYPC is built around narrow, auditable cleanup targets:

- **No blind recursive deletes:** Every folder is validated and cleaned through an explicit depth-first traversal that inspects entries before acting and never follows junctions, symbolic links, or volume mount points.
- **Dry-run support (`-WhatIf`):** Preview every file, link, registry value, and system cache action before changing anything.
- **Transparent reporting:** Tracks targeted, deleted, locked, and access-denied items separately, measures actual volume free space before and after cleanup, and distinguishes clean runs from partial runs, warnings, declined prompts, and errors.

## What CYPC Cleans

| Step | Target Locations / Command | Confirmation Required | Requires Admin |
| --- | --- | --- | --- |
| **User temp files** | Contents of `$env:TEMP` (validated to ensure the folder shape is `...\Temp` or `...\Temp\<session>`) | No | No (cleans the elevated account's `%TEMP%`) |
| **Windows temp files** | Contents of `$env:windir\Temp` | No | **Yes** |
| **GPU shader caches** | Contents of `%LOCALAPPDATA%\D3DSCache`, `%LOCALAPPDATA%\NVIDIA\GLCache`, `%LOCALAPPDATA%\NVIDIA\DXCache`, `%LOCALAPPDATA%\NVIDIA Corporation\NV_Cache`, `%ProgramData%\NVIDIA Corporation\NV_Cache`, and `%LOCALAPPDATA%\AMD\DxCache` | No | **Yes** (for `%ProgramData%`) |
| **Google Chrome cache** | `Cache`, `Code Cache`, and `GPUCache` inside every profile folder under `%LOCALAPPDATA%\Google\Chrome\User Data` that contains a `Preferences` file | No (skipped if `chrome` is running) | No |
| **Microsoft Edge cache** | `Cache`, `Code Cache`, and `GPUCache` inside every profile folder under `%LOCALAPPDATA%\Microsoft\Edge\User Data` that contains a `Preferences` file | No (skipped if `msedge` is running) | No |
| **Firefox cache** | `cache2` inside every profile folder under `%LOCALAPPDATA%\Mozilla\Firefox\Profiles` | No (skipped if `firefox` is running) | No |
| **Delivery Optimization cache** | Built-in `Delete-DeliveryOptimizationCache -Force` cmdlet when available (skipped cleanly if unavailable; never falls back to manual file deletion) | No | **Yes** |
| **Activity history** | Top-level `*.lnk` shortcuts in `%APPDATA%\Microsoft\Windows\Recent`, plus registry values under `HKCU:\...\Explorer\RunMRU` and `HKCU:\...\Explorer\TypedPaths` | **Yes** (unless `-Force` is passed) | No |
| **DNS cache** | `Clear-DnsClientCache` | No | No |
| **Recycle Bin** | `Clear-RecycleBin` across drives (item count measured before and after) | **Yes** (unless `-Force` is passed) | No |

Cleanup roots themselves are preserved; only their contents are removed.

## What CYPC Deliberately Does Not Clean

- **Windows Prefetch (`%windir%\Prefetch`):** Windows uses Prefetch traces to speed up boot and application launches. Deleting Prefetch does not improve steady-state performance and temporarily slows startups while Windows rebuilds it.
- **Windows Setup & Upgrade logs (`%windir%\Panther`):** Preserved because these logs are small and essential for diagnosing Windows feature update or setup failures.
- **Windows diagnostic logs (`*.log` under `%windir%`):** Preserved because recursive log deletion across the Windows directory is slow, removes CBS/DISM/Windows Update troubleshooting history, and risks matching system metadata on volumes with legacy short names.
- **Personal browser data:** Browser profiles, bookmarks, saved passwords, history, cookies, extensions, sessions, and `%APPDATA%\Mozilla\Firefox` profile data are never touched.
- **Taskbar & Start Jump Lists:** When Recent shortcuts are cleared, `AutomaticDestinations`, `CustomDestinations`, and `desktop.ini` are preserved so pinned and frequent Jump List entries remain intact.

## Requirements

- **OS:** Windows 10 or Windows 11
- **Shell:** Windows PowerShell 5.1 (`powershell.exe`)
- **Privileges:** **Administrator privileges are required.**

`CYPC.ps1` begins with `#Requires -RunAsAdministrator` so it cannot run unprivileged and print misleading cleanup results. Because PowerShell evaluates `#Requires` before running the script, **even `-WhatIf` dry runs must be run from an elevated PowerShell window.**

> **Note on user accounts:** Per-user cleanup targets (`%TEMP%`, browser caches, `Recent`, `RunMRU`, `TypedPaths`, and the current user's Recycle Bin) belong to the Windows account running the elevated PowerShell session. If you sign in as a standard user and elevate using a *different* administrator account, CYPC cleans that administrator account's profile rather than the standard user's profile.

## Usage

1. Download a release or clone this repository.
2. Close Google Chrome, Microsoft Edge, and Mozilla Firefox if you want their caches cleaned.
3. Open **Windows PowerShell as Administrator** and change to the folder containing `CYPC.ps1`.

### Preview with a Dry Run (`-WhatIf`)

Run `-WhatIf` first to inspect every action CYPC would take without modifying files, registry values, or system caches:

```powershell
.\CYPC.ps1 -WhatIf
```

### Standard Interactive Run

Runs automatic cache/temp cleanup and prompts before clearing Windows activity history and before emptying the Recycle Bin:

```powershell
.\CYPC.ps1
```

### Unattended Run (`-Force`)

Skips **only** the two privacy confirmation prompts (Activity history and Recycle Bin) and skips the final `Press ENTER` pause:

```powershell
.\CYPC.ps1 -Force
```

- `-WhatIf` always takes precedence over `-Force` (`.\CYPC.ps1 -WhatIf -Force` still performs a dry run and never deletes anything).
- `-Force` never bypasses junction/symlink protections and never force-unlocks files in use.

### Per-Item Confirmation (`-Confirm`)

Prompts before individual low-level operations via PowerShell's `ShouldProcess` mechanism:

```powershell
.\CYPC.ps1 -Confirm
```

### Execution Policy

If your PowerShell execution policy blocks local scripts, launch `powershell.exe` with a process-scoped bypass:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\CYPC.ps1 -WhatIf
powershell -NoProfile -ExecutionPolicy Bypass -File .\CYPC.ps1
```

## Browser Handling

CYPC checks whether `chrome`, `msedge`, or `firefox` processes are running before touching each browser's cache. If a browser is active:

- Its cache step is marked **`Skipped`** with a warning (`browser is running`).
- CYPC never force-deletes locked browser files, avoiding partial deletions that can corrupt an open browser's cache index.

**Microsoft Edge background mode:** Edge frequently keeps `msedge.exe` processes running after all browser windows are closed (due to *Startup boost* or *Continue running background extensions and apps when Microsoft Edge is closed*). Check the system tray or Task Manager and close Edge completely before running CYPC if Edge cache cleanup is skipped.

## Side Effects and Trade-Offs

Not every cleanup action is free of trade-offs:

- **GPU shader caches:** Games may stutter briefly during the first launch or level load after cleanup while DirectX, NVIDIA, or AMD drivers recompile shaders.
- **Browser caches:** First loads of frequently visited sites may be slightly slower while cached scripts and assets are downloaded again.
- **Temp folders:** Files held open by running apps or background updaters cannot be deleted; CYPC leaves them intact and reports the step as `Partial`.
- **Activity history (optional, confirmed):** Clears `Win+R` Run history, Explorer typed address paths, and Recent file shortcuts.
- **Recycle Bin (optional, confirmed):** Permanently deletes items currently in the Recycle Bin. This cannot be undone.
- **Delivery Optimization:** Removes cached Windows Update peer/download data via Windows' built-in servicing cmdlet.

## Link Protection and Security Scope

- **No link traversal:** Every cleanup root and its parent chain are checked before traversal. If a target root (such as a redirected `%TEMP%` or relocated cache folder) is a junction, symbolic link, or volume mount point—or sits beneath one—CYPC refuses that root and reports `Failed`.
- **Nested links:** Reparse points encountered inside a cleanup folder (matching the step's filter) are unlinked as links (`File.Delete` for file links, non-recursive `Directory.Delete` for directory junctions/symlinks/mount points) without opening or deleting their target contents. During `Recent` cleanup (`*.lnk` top-level only), all directories and directory junctions—even one ending in `.lnk`—and non-`.lnk` links are left untouched.
- **Literal path handling:** Path validation rejects wildcards (`*`, `?`), UNC/device paths, and drive-relative paths while preserving valid Windows path characters such as square brackets (`[`, `]`).
- **Concurrency & attribution limitations:** CYPC re-checks directory attributes immediately before enumeration, which protects against accidental traversal of static links and junctions. However, path-based user-mode checks in PowerShell cannot guarantee protection against a malicious concurrent process actively racing to swap filesystem entries (TOCTOU) between inspection and deletion. Similarly, because `.NET`'s `File.Delete` does not throw when a target file is already absent, CYPC checks entry existence both before and after each delete (recording pre-delete disappearances as `Already gone`); if another running process deletes the same file between those two checks, user-mode code cannot distinguish that concurrent removal from CYPC's own deletion.

## Reading the Summary

At the end of each run, CYPC reports:

- **Per-step status:**
  - `Success` — All targeted items were removed (or the target was already empty).
  - `Partial` — Some items could not be removed or restored cleanly because they were in use (`Files in use`), denied by permissions (`Access denied`), failed empty-subfolder removal (`Folders not removed`), failed read-only attribute restoration after a failed delete (`Attribute restores failed`), unreadable (`Unreadable folders`), or declined under `-Confirm`.
  - `Skipped` — Target folder is not present on this PC (neutral), or skipped with a warning because a browser is running or `Delete-DeliveryOptimizationCache` is unavailable.
  - `Declined` — You answered **No** to a confirmation prompt (or ran non-interactively without `-Force`).
  - `Failed` — A root failed safety validation, could not be read, or a system cmdlet threw an error.
  - `WhatIf` — Dry-run preview count.
- **Separate item counters:**
  - `Files deleted` vs `Files targeted`, plus `Already gone` (files that vanished between directory listing and pre-delete check; qualified by the concurrent-deletion attribution limit noted above).
  - `Files in use` (sharing/lock violations) vs `Access denied` vs `Other file errors`.
  - `Folders not removed` (`DirsRemoveFailed`), `Attribute restores failed` (`AttributeRestoreFailed`), and `Unreadable folders` (`DirsUnreadable`).
  - `Links removed`, `Registry values removed`, and `Recycle Bin items removed` (measured before/after and reported separately from `Files deleted`).
- **Disk space before and after:** Measured from actual volume `AvailableFreeSpace` on the affected fixed drives before and after the run. Because Windows and background applications may write or release disk space while CYPC runs, the net free-space delta can differ slightly from the size of deleted files.
- **Final banner & exit code:**
  - **Cyan (`exit 0`):** Dry run (`-WhatIf`); nothing was changed.
  - **Red (`exit 1`):** One or more operations `Failed`.
  - **Yellow (`exit 0`):** Completed with warnings (`Partial` steps, active browsers skipped, or unavailable servicing cmdlet).
  - **Neutral white (`exit 0`):** All executed steps succeeded, and one or more optional confirmation steps were `Declined`.
  - **Green (`exit 0`):** Clean run with no errors, warnings, or declined steps.

## Releases

Official packaged versions of CYPC are available on GitHub Releases:

```text
https://github.com/oggiesutrisna/CYPC/releases
```

## Author

Created by Oggie Sutrisna.
