function Invoke-Haul {
    <#
    .SYNOPSIS
    Runs Haul. So far only -Version does something.
    #>
    # bin/haul.ps1 repeats this parameter block. Change both together; a test compares them.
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
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $previousEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new()

        if ($Version) {
            "haul $($MyInvocation.MyCommand.Module.Version)"
            return
        }

        # Loading the config creates it on the first run.
        $null = Get-HaulConfig
        'Not implemented yet'
        "Config: $((Get-HaulPaths).ConfigFile)"
    } finally {
        [Console]::OutputEncoding = $previousEncoding
    }
}
