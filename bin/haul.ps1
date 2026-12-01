#Requires -Version 7.4
# No parameter block, so every argument reaches Haul as typed.

# -Force, so an open session picks up a newer version of the module.
Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
Invoke-Haul @args
