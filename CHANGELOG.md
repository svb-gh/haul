# Changelog

All notable changes to Haul are listed here, newest first. Version numbers follow the rules in the README's [Versioning](README.md#versioning) section.

## [Unreleased]

## [1.1.0] - 2026-12-04

### Added

- Audio mode (`--audio`, `-a`, or `U` in the menu): downloads each link with yt-dlp as one chapter and numbers the files in the order of the links. After a stopped run, the remaining chapters can be resumed under their numbers.

### Changed

- Links without `https://` are accepted if they start with `www.` or have a path.
- The working folder `.haul` is deleted from the destination once no unfinished download needs it.

## [1.0.0] - 2026-12-02

The first release.

### Added

- Downloads with aria2, one link at a time, using up to 16 connections per download.
- `haul` with no arguments opens a menu that takes its links from the clipboard. You can add links, edit the options and see the equivalent command before you start.
- `haul '<link>' [options]` starts right away. Run with options but no links, it uses the clipboard if the clipboard contains only links.
- Options for the destination folder, file name, referer, extra headers, connections, User-Agent, IPv6 and extraction. `haul --help` lists them all.
- A config file with your defaults, created on the first run.
- Retries after failed runs, plus a stall watcher that restarts a download once it stops growing.
- Unfinished downloads survive Ctrl+C and failures. The next `haul` offers to resume each one, continue it with a new link, or discard it.
- Checks for a web page saved instead of the real file, which usually means the link expired or needs a referer or cookie.
- When a file already exists, a prompt to keep both, replace the old file (it goes to the Recycle Bin) or skip.
- Extraction of `.zip`, `.rar` and `.7z` archives into a new folder after the download, with separate messages for a wrong password, a damaged archive and a full disk. The archive is always kept.
- A summary table at the end of each run, a sound when the run ends, and the PC kept awake while downloads run.
- A script that adds Haul to your user PATH.

[Unreleased]: https://github.com/svb-gh/haul/compare/v1.1.0...HEAD
[1.1.0]: https://github.com/svb-gh/haul/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/svb-gh/haul/releases/tag/v1.0.0
