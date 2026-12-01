#Requires -Version 7.4
# The same parameters as Invoke-Haul. Passing @args on instead would be shorter, but it turns
# -Switch:$false into a switch that is on, plus an extra value "False".
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments)][string[]]$Url,
    [Alias('o')][string]$Out,
    [Alias('n')][string]$Name,
    [Alias('r')][string]$Referer,
    # No short alias: PowerShell ignores case, so -H would be the same as -h.
    [string[]]$Header,
    [Alias('x')][int]$Connections,
    [Alias('ua')][string]$UserAgent,
    [switch]$DisableIpv6,
    [switch]$AllowHtml,
    [Alias('e')][string]$Extract,
    [Alias('h')][switch]$Help,
    [switch]$Version
)

# -Force, so an open session picks up a newer version of the module.
Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
Invoke-Haul @PSBoundParameters
