# Haul

Terminal download manager for Windows, built on aria2.

> Unfinished personal project. Windows 11 and PowerShell 7 only. No support, no stability promises.

## Requirements

- PowerShell 7
- aria2 (installed separately)
- 7-Zip or a compatible tool, for extraction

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

3. Add Haul's `bin` folder to your user PATH. The script asks before it changes anything, and `-Uninstall` removes the folder again.

   ```powershell
   ./tools/Install-HaulPath.ps1
   ```

4. Open a new terminal and run:

   ```powershell
   haul --help
   ```

## Usage

Copy one HTTP or HTTPS link per line and run `haul`. If the clipboard has no links, paste them when prompted.

```text
Links (from clipboard):
  1  https://example.com/file.zip
Destination: D:\Files   Connections: 16   Extract: off
Command: haul 'https://example.com/file.zip'

[Enter] Start  [A] Add links  [E] Edit options  [Q] Quit
```

In the options editor, press Enter at a prompt to keep the current value or type `-` to reset it to its default.

To start immediately, quote the links and pass any options on the command line.

```powershell
haul 'https://example.com/file.zip' -o 'D:\Files' -x 4
```

## License

[MIT License](LICENSE)
