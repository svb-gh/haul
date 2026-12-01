#Requires -Version 7.4
<#
.SYNOPSIS
Adds Haul's bin folder to the user PATH, so that 'haul' works from any folder.

.DESCRIPTION
Changes only the user PATH, never the machine PATH or the PowerShell profile.
It says what it will do and asks before changing anything.

.PARAMETER Uninstall
Removes the bin folder from the user PATH.

.EXAMPLE
./tools/Install-HaulPath.ps1

.EXAMPLE
./tools/Install-HaulPath.ps1 -Uninstall
#>
[CmdletBinding()]
param([switch]$Uninstall)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new()

$bin = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\bin'))

$userPath = [string][Environment]::GetEnvironmentVariable('Path', 'User')

# .NET returns %VARIABLES% already expanded, so writing the value back would replace them for good.
$key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
try {
    $rawPath = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
} finally {
    $key.Dispose()
}
if ($rawPath -cne $userPath) {
    throw ('Your user PATH contains %VARIABLES%, which this script would replace with their current values. ' +
        "Nothing was changed. Edit the PATH by hand. Haul's folder is: $bin")
}

$entries = @($userPath -split ';')
# The same folder can be written with quotes, a trailing backslash or other letter case.
$others = @($entries | Where-Object { $_.Trim().Trim('"').TrimEnd('\') -ine $bin })
$present = $others.Count -lt $entries.Count

if ($Uninstall) {
    if (-not $present) {
        Write-Host "Nothing to do: $bin is not on the user PATH."
        return
    }
    $newPath = $others -join ';'
    Write-Host "This will remove from your user PATH: $bin"
} else {
    if ($present) {
        Write-Host "Nothing to do: $bin is already on the user PATH."
        return
    }
    $newPath = (@($userPath.TrimEnd(';'), $bin) | Where-Object { $_ }) -join ';'
    Write-Host "This will add to your user PATH: $bin"
}

if ((Read-Host 'Continue? [y/N]') -notmatch '^\s*y(es)?\s*$') {
    Write-Host 'Cancelled. Nothing was changed.'
    return
}

[Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
Write-Host 'Done. Open a new terminal to use the new PATH.'
