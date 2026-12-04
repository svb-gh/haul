# Haul

A terminal download manager for Windows, built on aria2.

Copy some links, type `haul`, press Enter. Haul downloads them one after another, resumes what gets interrupted, and tells you at the end what worked and what didn't.

> A personal project, shared as is. Windows 11 and PowerShell 7 only. No support is offered.

## Why

Big downloads from file hosts often go wrong. A browser download stops halfway and starts over from zero. A link expires overnight. The host saves an error page and names it as if it were the file. The PC goes to sleep in the middle.

[aria2](https://aria2.github.io/) solves most of the download part: it's fast, uses several connections and can resume. But it has hundreds of options, and you have to remember the right ones every time. Haul wraps aria2 with a fixed set of good defaults and adds what's missing around it:

- links come from the clipboard, so there's nothing to type
- several links form a queue, and one failure doesn't stop the rest
- unfinished downloads are remembered, so you can resume them later or continue them with a fresh link
- a web page saved instead of the file is caught and reported
- an existing file is never overwritten without asking
- archives can be extracted when the download finishes
- the PC stays awake until the queue is done, and a sound tells you it's over

## Requirements

- Windows 11 and PowerShell 7.4 or later
- aria2
- [yt-dlp](https://github.com/yt-dlp/yt-dlp), only for audio
- 7-Zip or NanaZip, only for extraction

## Install

Run these in PowerShell 7:

1. Clone the repository. Haul runs from this folder, so keep it somewhere permanent.

   ```powershell
   git clone https://github.com/svb-gh/haul.git
   cd haul
   ```

2. Install aria2:

   ```powershell
   winget install aria2.aria2
   ```

   For audio, install yt-dlp too:

   ```powershell
   winget install yt-dlp.yt-dlp
   ```

3. Add Haul's `bin` folder to your user PATH. The script asks before it changes anything.

   ```powershell
   ./tools/Install-HaulPath.ps1
   ```

4. Open a new terminal and check it works:

   ```powershell
   haul --version
   ```

## Usage

Copy one HTTP or HTTPS link per line and run `haul`. If the clipboard has no links, paste them when prompted. A link may leave out `https://` if it starts with `www.` or has a path, such as `example.com/file.zip`.

```text
Links (from clipboard):
  1  https://example.com/file.zip
Destination: D:\Files   Connections: 16   Extract: off   Audio: off
Command: haul 'https://example.com/file.zip'

[Enter] Start  [A] Add links  [E] Edit options  [U] Audio  [Q] Quit
```

In the options editor, press Enter at a prompt to keep the current value or type `-` to reset it to its default.

To start immediately, quote the links and pass any options on the command line. `haul --help` lists every option.

```powershell
haul 'https://example.com/file.zip' -o 'D:\Files' -x 4
```

If a download is interrupted or fails, run `haul` again. It lists the unfinished downloads first and offers to resume each one, continue it with a new link (when the old one expired), or discard it.

### Audio

With `--audio` (`-a`), or `U` in the menu, Haul downloads each link with yt-dlp instead of aria2. It's meant for a book or a course with one link per chapter: copy all the links in order, then run one of these.

```powershell
haul --audio -o 'D:\Books\My book'
```

```powershell
haul 'https://example.com/ch1' 'https://example.com/ch2' -a -o 'D:\Books\My book'
```

- Files are named `01 - <title>`, `02 - <title>` and so on, in the order of the links. Numbering starts at 01 in every run, with three digits for 100 links or more.
- You get the best separate audio stream in its original format; nothing is converted. If a link only offers video with sound, that file is kept and the summary says so.
- A chapter that fails or is stopped keeps its number when you resume it. If you stop a run, the chapters that hadn't started are saved too, so `haul` can finish the book later. With a new link, that chapter starts over.
- Playlists aren't supported, `--name` can't be used, and `--connections` and `--allow-html` have no effect.
- When links that used to work stop working, update yt-dlp: `winget upgrade yt-dlp.yt-dlp`.

## Configuration

The first run creates a config file at `%APPDATA%\Haul\config.json` with the defaults: destination folder, connections, sound, IPv6, User-Agent, retries, stall timeout and extractor. Edit it to set your own defaults. Options on the command line or in the menu override them for one run.

Logs are kept in `%LOCALAPPDATA%\Haul\logs`. They contain the links you downloaded.

## Updating

```powershell
git pull
```

Then check [CHANGELOG.md](CHANGELOG.md) for what changed.

## Uninstall

```powershell
./tools/Install-HaulPath.ps1 -Uninstall
```

Then delete the repository folder, and `%APPDATA%\Haul` and `%LOCALAPPDATA%\Haul` if you don't want to keep the config and logs.

## Versioning

Haul uses version numbers in the form `MAJOR.MINOR.PATCH`, following Semantic Versioning (semver.org). `haul --version` shows the installed one. The flags, the config file and the menu count as Haul's interface:

- **MAJOR** goes up when something that worked before stops working the same way: a flag or config key is removed or renamed, its meaning changes, or unfinished downloads from the previous version can no longer be resumed.
- **MINOR** goes up for new features, such as a new flag, config key or menu option. Everything that worked before keeps working.
- **PATCH** goes up for bug fixes and clearer messages or help text, with no new features.

Changes that only touch tests or developer tools don't need a new version. Each version is a git tag (`v1.0.0`) with a GitHub release, and [CHANGELOG.md](CHANGELOG.md) lists what changed in each one.

## License

[MIT License](LICENSE)
