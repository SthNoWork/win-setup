# win-setup

A public, forkable Windows PC bootstrapper powered by **WinGet**, **Chezmoi**, **Ludusavi**, **Task Scheduler**, and an optional **WPF Desktop UI**.

## Quick Start

Run directly from PowerShell (launches the WPF GUI by default):

```powershell
irm https://raw.githubusercontent.com/SthNoWork/win-setup/main/install.ps1 | iex
```

Or clone locally:

```powershell
git clone https://github.com/SthNoWork/win-setup.git
cd win-setup
.\install.ps1
```

## Fresh / Lightweight Windows Tip

Building a clean Windows 11 install before running `win-setup`?
- **[tiny11builder](https://github.com/ntdevlabs/tiny11builder)** — Create a stripped-down, lightweight Windows 11 ISO without bloatware.
- **Rufus** (`Rufus.Rufus`, included in `apps.json` under `tools`) — Flash your ISO to a bootable USB drive.

## WPF GUI Features (Sidebar Navigation & Live Runner)

- **Left Sidebar Navigation & Info Panel:** Switch between **Apps**, **Chezmoi**, **Ludusavi**, and **Install Locations** with live selection/location count badges, plus a footer card showing `install.ps1` version, `apps.json` source, active profile name, privilege mode (`Administrator` / `Standard User`), and background update check.
- **100+ Curated Fresh-PC Apps + Live Icons:** Categorized across `core`, `browsers`, `dev`, `tools`, and `gaming` (including Riot Games regional entries, game launchers, comms, creative, remote, and dev tools) with async app icons (and colored monogram fallbacks), status filter pills (`All` / `Selected` / `Not Installed` / `Installed`), and live online WinGet catalog search (`Search WinGet` -> `+ Add` to `CUSTOM`). VS Code (`Microsoft.VisualStudioCode`) includes an `override` so **"Open with Code"** context menu entries and `PATH` are enabled automatically. Apps marked `"selfUpdating": true` (browsers, Electron apps, game launchers) install normally on a fresh PC, but skip `winget upgrade` when already installed and remind you to use their built-in updater instead.
- **Chezmoi & Ludusavi:** Repo URL (`https://github.com/<user>/<reponame>.git` placeholder), `Create new private GitHub repo (via gh)` (defaults to `dotfiles` with `autoCommit`/`autoPush`, `.chezmoiignore`, and `sync-chezmoi.ps1`), detected AI/dotfile paths, `Use OneDrive` cloud backup wiring, and independent startup auto-sync toggles.
- **Install Locations (Drag & Drop):** Multi-select and **drag-and-drop** apps onto custom target folders (or reset to `Default (C:)`). Installers that reject `--location` automatically fall back to `C:` with a `[WARN]` log.
- **Dual Progress Bars, Smart Retry & Collapsible Log Drawer:** Displays real-time **per-app download progress** (`MB / MB` & `%`) above the **overall queue progress**, phase badge, live network speed (`Net: DL MB/s`), `Done / Skipped / Failed` counters, elapsed timer, a **`Retry`** button (`Retry Current` mid-run or `Retry Failed (N)` after completion), collapsible log drawer (`Show Log` / `Copy Log` / `Open Log` for `%TEMP%\win-setup-*.log`), and a **Dry-Run `Preview`** modal.
- **Existing-PC Auto-Detection (`Detect PC`) & Portable Profiles (`Import Profile` / `Export Profile`):** Detect installed apps/configs or export a portable `*.profile.json` (including custom install locations, with `%USERPROFILE%` paths and stripped Git credentials). See [profile.example.json](profile.example.json).

## CLI Switches (`-NoGui` & Automation)

Use `-NoGui` for headless or scripted setups:

| Parameter | Description |
| :--- | :--- |
| `-NoGui` | Run in terminal mode instead of launching the WPF window. |
| `-Unattended` | Skip interactive `Read-Host` prompts in `-NoGui` mode. |
| `-ProfilePath <string>` | Load a portable setup profile from a local `.json` file or URL. |
| `-Upgrade` | Upgrade already-installed apps via `winget upgrade`. |
| `-Categories <string[]>` | Filter categories in `-NoGui` mode (e.g. `-Categories core,dev`). |
| `-DotfilesRepo <string>` | Git repository URL passed to `chezmoi init --apply` (e.g. `https://github.com/<user>/<reponame>.git`). |
| `-CreateDotfilesRepo` | Create a new private GitHub repo via `gh` with starter `chezmoi.toml`, `.chezmoiignore`, and `sync-chezmoi.ps1`. |
| `-NewDotfilesRepoName <string>` | Name for the new private Chezmoi repo (defaults to `dotfiles` when blank). |
| `-LudusaviBackupPath <string>` | Custom Ludusavi backup directory (defaults to Ludusavi's built-in path). |
| `-SkipTasks` | Skip registering all Windows Task Scheduler logon tasks. |
| `-SkipChezmoiTask` | Skip registering the `SyncChezmoiDotfiles` startup task. |
| `-SkipLudusaviTask` | Skip registering the `LudusaviAutoBackup` startup task. |
| `-WinUtil` | Launch Chris Titus WinUtil (`irm https://christitus.com/win \| iex`) after setup. |
| `-AppsPath <string>` | Override `apps.json` with a custom local file path or URL. |
| `-RepoOwner <string>` | GitHub owner for remote `apps.json` fallback (default: `SthNoWork`). |
| `-RepoName <string>` | GitHub repo name for remote `apps.json` fallback (default: `win-setup`). |
| `-Branch <string>` | Git branch for remote `apps.json` fallback (default: `main`). |

Example unattended CLI run with a portable profile:

```powershell
.\install.ps1 -NoGui -Unattended -ProfilePath .\my-pc.profile.json
```

## Fork & Customize

1. Fork this repository.
2. Edit `apps.json` to add/remove WinGet IDs or toggle `"enabled": true` / `false` (versions are never hardcoded; WinGet always fetches the latest).
3. Update the default `$RepoOwner` / `$RepoName` / `$Branch` values at the top of `install.ps1` (or pass them as parameters).

## Scheduled Tasks

When enabled, `install.ps1` registers two current-user Windows Task Scheduler jobs at logon (`-AtLogOn`):

- **`SyncChezmoiDotfiles`** (20s delay): Runs `sync-chezmoi.ps1` from your Chezmoi source directory if present, otherwise runs `chezmoi update --force`.
- **`LudusaviAutoBackup`** (30s delay): Runs `ludusavi.exe backup --force` (with `--path` if a custom backup path was specified).

## Privacy & Security

This repository intentionally stores **no** private dotfiles URLs, tokens, credentials, personal usernames, or hardcoded app versions. Personal exported profiles (`profile.json` and `*.profile.json`) are excluded via `.gitignore`.
