Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A fixed order, so loading never depends on how the file system sorts names.
foreach ($file in 'Paths.ps1', 'Config.ps1', 'Options.ps1', 'Aria2.ps1', 'Audio.ps1', 'Power.ps1', 'Sound.ps1',
    'RecycleBin.ps1', 'State.ps1', 'Finish.ps1', 'Extract.ps1', 'Queue.ps1', 'Unfinished.ps1', 'Menu.ps1',
    'Invoke-Haul.ps1') {
    . (Join-Path $PSScriptRoot $file)
}

# Which of the functions are public is decided by FunctionsToExport in Haul.psd1.
