<div align="center">

# Ray's mpv Setup

**A batteries-included [mpv](https://mpv.io) configuration for Windows: one-key, correctly-synced subtitles, persistent watch history and resume-anywhere playback.**

[![mpv](https://img.shields.io/badge/mpv-config%20%2B%20Lua%20scripts-691F69?logo=mpv&logoColor=white)](https://mpv.io)
[![Lua](https://img.shields.io/badge/Lua-4%20scripts-2C2D72?logo=lua&logoColor=white)](scripts/)
[![Windows](https://img.shields.io/badge/Windows-one--click%20install-0078D6?logo=windows&logoColor=white)](#quick-setup)

</div>

---

## Highlights

| | Feature | What it does |
|---|---|---|
| 🎯 | **Exact-match subtitles** | Press `b` (English) or `n` (Bengali). Subtitles are found by file hash, then IMDb id, then verified against the title, year, season and episode, and ranked by release tags. It never loads a subtitle for the wrong title. |
| 🔀 | **Three subtitle providers** | Gestdown (Addic7ed), OpenSubtitles and SubDL are searched together; `Shift`+`b` cycles to the next candidate if the sync is off. |
| 🕘 | **Persistent history** | Two-column overlay of local files and online streams that survives reboots (`h`). Opening mpv with no file shows it, so you can pick up where you left off. |
| ⏯️ | **Resume everywhere** | Remembers your position in every file, the last episode in a playlist, and the last file in a folder. |
| 🔊 | **Volume boost** | Volume up to 300% for quiet sources. |
| ⚡ | **Zero dependencies** | Pure Lua plus the `curl` that ships with Windows 10+. No Python, no extra installs. |

### Why the subtitle script exists

Most subtitle plugins trust the provider's fuzzy text search, which is often wrong. Searching OpenSubtitles for `The.Fantastic.Four.First.Steps.2025...mkv` returns 2,269 results and none of them is the film. Resolving the title to its IMDb id first returns 29 correct ones. `autosub.lua` (~1,000 lines) is built around that observation; [how it works](#how-it-finds-the-exact-subtitle) is explained below.

## Quick setup

### Windows (One-Click Install)

1. Download this repository or clone it:
   ```bash
   git clone https://github.com/rayedriasat/Rays_mpv_conf.git
   cd Rays_mpv_conf
   ```

2. Run the setup script:
   
   **Option A - Batch file (Easiest):**
   - Double-click `setup-mpv-config.bat`
   
   **Option B - PowerShell script:**
   - Right-click on `setup-mpv-config.ps1` and select **"Run with PowerShell"**
   - Or open PowerShell in this directory and run:
     ```powershell
     .\setup-mpv-config.ps1
     ```

The script will:
- Copy `mpv.conf` to `%APPDATA%\mpv\`
- Copy all Lua scripts to `%APPDATA%\mpv\scripts\`
- Copy `script-opts\*.conf` to `%APPDATA%\mpv\script-opts\` (existing files are kept, so your API key is never overwritten)
- Show installation instructions if MPV is not installed

### Manual Setup

1. Copy `mpv.conf` to `%APPDATA%\mpv\mpv.conf`
2. Copy all files from `scripts\` to `%APPDATA%\mpv\scripts\`
3. Copy all files from `script-opts\` to `%APPDATA%\mpv\script-opts\`

## MPV Installation

If MPV is not installed, choose one of these methods:

### Option 1: Chocolatey (Recommended)
```powershell
choco install mpvio
```

### Option 2: Official Website
Download from: https://mpv.io/installation/

### Option 3: Scoop
```powershell
scoop bucket add extras
scoop install extras/mpv
```


## Configuration Details

### Main Configuration (`mpv.conf`)

- Volume boost up to 300%
- Auto-save playback position on quit
- Resume playback from saved position
- Auto-load matching subtitle files
- Preferred subtitle language: English

### Included Scripts

- **auto_resume_playlist.lua**: Remembers last played episode in playlist files (m3u8, etc.)
- **remember-folder-position.lua**: Remembers last played file in folders
- **playback-history.lua**: **Persistent** playback history (stored in `playback-history.json`, survives reboots) with two columns: **Local files** and **Online streams**. When you start MPV with no file, the history overlay is shown. **h** = toggle history; **Tab** = switch column; **↑/↓** = move selection; **Enter** = play; **Del** or **Backspace** = remove from history; **h** = close. Local entries for missing files are shown with strikethrough. Both local and online entries can be played from the list.
- **autosub.lua**: Subtitle search & downloader. See [Subtitles](#subtitles) below.

## Empty start and history

- **Empty start**: When you open MPV without a file (e.g. from the Start Menu), the **playback history** overlay is shown. You can pick any previous local file or online stream from the list, or press **h** to close the overlay for a blank player.
- **Persistent history**: All played files and streams are stored in `%APPDATA%\\mpv\\playback-history.json` (up to 500 entries). History survives reboots. Local and online entries are shown in two columns; you can remove entries with **Del**.

## Subtitles

Press one key and the correct subtitle for the episode or movie you are watching
is downloaded and loaded.

| Key | Action |
| --- | --- |
| `b` | Search + load **English** subtitle |
| `n` | Search + load **Bengali** subtitle |
| `Shift`+`b` | Load the **next** English candidate (use if the sync is off) |
| `Shift`+`n` | Load the **next** Bengali candidate |

### How it finds the *exact* subtitle

1. **File hash matching.** mpv computes the OSDb hash of the video file (its size
   plus the first and last 64 KiB) and asks OpenSubtitles for subtitles uploaded
   against that *exact* file. A hit means the timing was made for your release,
   so it is in sync frame-for-frame.
2. **IMDb id lookup.** If no hash match exists, the title is resolved to an
   IMDb id first, and subtitles are then requested *by id*. This matters a lot:
   the providers' fuzzy text search is not trustworthy. Asking OpenSubtitles for
   `The.Fantastic.Four.First.Steps.2025...mkv` returns **2269 results, none of
   which are the film** — just other 2025 movies sharing the words "first" and
   "four". The same title resolved by id returns 29 clean, correct results.
   A raw-filename search is kept as a last resort.
3. **Match verification.** Every result is checked against the title, year,
   season and episode parsed from your filename, and anything that does not
   match is thrown away. This matters more than it sounds: searching for
   *Severance S01E01* also returns `Castle Rock S01E01` and
   `The Marvelous Misadventures of Flapjack S01E01`, because those episodes are
   *titled* "Severance". Without this check the most-downloaded impostor wins.
4. **Release-tag ranking.** Survivors are ranked by how many release tags they
   share with your file (`1080p`, `WEB-DL`, group name...), so the one that is
   actually in sync comes first.
5. **Three providers, best result wins.**
   - **Gestdown** (an Addic7ed proxy) — TV episodes, no account and no key needed.
   - **OpenSubtitles.com** — movies *and* TV, ~50 languages including Bengali.
   - **SubDL** — an independent archive, 300 downloads/day free. Optional, but
     it means a bad OpenSubtitles entry is not your only option: `Shift`+`b`
     cycles into results from a different pool entirely.

If nothing survives verification the script says so — it will never fall back to
loading a subtitle for a different title.

The downloaded file is saved next to the video as `<video>.en.srt`, so the next
time you play it there is no network call at all — mpv's `sub-auto=fuzzy` picks
it up instantly.

### Optional: enable OpenSubtitles (needed for movies and Bengali)

Out of the box the script works with **no configuration**, but Gestdown only
covers **TV episodes in English**. For movies and for Bengali, add a free
OpenSubtitles API key:

1. Register at <https://www.opensubtitles.com>
2. Open <https://www.opensubtitles.com/en/consumers> and click **New consumer**
3. Name it `mpv` and copy the API key
4. Paste it into `%APPDATA%\mpv\script-opts\autosub.conf`:
   ```ini
   os_api_key=YOUR_KEY_HERE
   ```

Optionally also set `os_username` and `os_password` in that file — this raises
the free download limit from 5/day (anonymous) to 20/day.

### Optional: add SubDL as a second source

OpenSubtitles is the largest archive but its quality is uneven. SubDL is an
independent pool with a far larger free allowance (**300 downloads/day**, 2000
searches/day). Register at <https://subdl.com>, copy the API key from your
account settings, and add it to the same file:

```ini
subdl_api_key=YOUR_KEY_HERE
```

Both providers are searched together and the best release match wins, so adding
this only ever gives you more options.

All other settings (languages, automatic search on file open, release matching)
are documented inline in `script-opts/autosub.conf`.

### Troubleshooting

Set `debug=yes` in `script-opts/autosub.conf` and start mpv from a terminal to
see every request the script makes.

- **"No English subtitle found"** for a *movie* — you have not set `os_api_key`;
  Gestdown does not carry movies.
- **"OpenSubtitles daily download quota reached"** — you hit the 5/day anonymous
  limit. Add `os_username`/`os_password` for 20/day.
- **Subtitle is out of sync** — press `Shift`+`b` to cycle to the next candidate.
- **"No subtitle found for X (N result(s) were for other titles)"** — the
  providers returned matches, but none were actually your film or episode, so
  they were rejected rather than loaded. This means the IMDb id lookup did not
  find your title, so it fell back to text search. Renaming the file to
  `Title.Year.mkv` or `Show.S01E01.mkv` almost always fixes it.
- **Subtitle quality is poor / looks like gibberish** — press `Shift`+`b` to
  cycle to the next candidate, and add a `subdl_api_key` so alternatives come
  from a second, independent archive rather than only OpenSubtitles.

Credentials are never written to the log, and the login request passes them in a
short-lived temp file rather than on the command line, so they do not appear in
the process list either.

## Notes

- Subtitle downloading requires `curl`, which ships with Windows 10 1803 and
  newer at `C:\Windows\System32\curl.exe`. No Python installation is needed.
- Some scripts may create state files in `%APPDATA%\mpv\` for tracking playback positions
- Configuration is compatible with MPV on Windows

## License

Free to use, modify and share.
