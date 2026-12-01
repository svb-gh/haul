function Get-DefaultConfig {
    [ordered]@{
        downloadDir  = $null
        connections  = 16
        sound        = $true
        disableIpv6  = $true
        userAgent    = $null
        retry        = [ordered]@{
            attempts    = 4
            waitSeconds = @(15, 60, 180)
        }
        stallMinutes = 5
        extractor    = $null
    }
}

# Copies the user's values over the defaults, so missing keys keep their default.
function Merge-ConfigValue {
    param(
        [Collections.Specialized.OrderedDictionary]$Target,
        [Collections.IDictionary]$Source,
        [string]$File,
        [string]$Prefix = ''
    )
    foreach ($key in $Source.Keys) {
        $fullKey = "$Prefix$key"
        if (-not $Target.Contains($key)) {
            Write-Warning "Unknown key '$fullKey' in config file '$File'. It is ignored."
        } elseif ($Target[$key] -is [Collections.IDictionary]) {
            if ($Source[$key] -isnot [Collections.IDictionary]) {
                throw "Invalid config file '$File': '$fullKey' must be an object."
            }
            Merge-ConfigValue -Target $Target[$key] -Source $Source[$key] -File $File -Prefix "$fullKey."
        } else {
            $Target[$key] = $Source[$key]
        }
    }
}

# True for a JSON number. Booleans and numeric strings don't count.
function Test-ConfigNumber {
    param($Value)
    $Value -is [int] -or $Value -is [long] -or $Value -is [decimal] -or
        ($Value -is [double] -and [double]::IsFinite($Value))
}

function Test-ConfigInteger {
    param($Value, [int]$Minimum, [int]$Maximum)
    ($Value -is [int] -or $Value -is [long]) -and $Value -ge $Minimum -and $Value -le $Maximum
}

function Assert-ConfigRule {
    param([bool]$Passed, [string]$File, [string]$Key, [string]$Rule)
    if (-not $Passed) {
        throw "Invalid config file '$File': '$Key' must be $Rule."
    }
}

function Assert-ConfigValue {
    param([Collections.IDictionary]$Config, [string]$File)

    Assert-ConfigRule (Test-ConfigInteger $Config.connections 1 16) $File 'connections' 'a whole number from 1 to 16'
    Assert-ConfigRule ((Test-ConfigNumber $Config.stallMinutes) -and $Config.stallMinutes -ge 1) `
        $File 'stallMinutes' 'a number, 1 or more'
    Assert-ConfigRule (Test-ConfigInteger $Config.retry.attempts 1 20) `
        $File 'retry.attempts' 'a whole number from 1 to 20'

    $waits = $Config.retry.waitSeconds
    $badWaits = @($waits | Where-Object { -not ((Test-ConfigNumber $_) -and $_ -gt 0) })
    Assert-ConfigRule ($waits -is [array] -and $waits.Count -gt 0 -and $badWaits.Count -eq 0) `
        $File 'retry.waitSeconds' 'a non-empty list of positive numbers'

    # A string such as "false" would count as true, so the type is checked too.
    foreach ($key in 'sound', 'disableIpv6') {
        Assert-ConfigRule ($Config[$key] -is [bool]) $File $key 'true or false'
    }
    foreach ($key in 'downloadDir', 'userAgent', 'extractor') {
        $value = $Config[$key]
        Assert-ConfigRule ($null -eq $value -or ($value -is [string] -and $value.Trim())) `
            $File $key 'null or a non-empty string'
    }
}

# $HOME\Downloads is only a guess: the user can move the Downloads folder anywhere.
function Get-DownloadsFolder {
    if (-not ('Haul.KnownFolder' -as [type])) {
        Add-Type -Namespace Haul -Name KnownFolder -MemberDefinition @'
[DllImport("shell32.dll")]
public static extern int SHGetKnownFolderPath(
    [MarshalAs(UnmanagedType.LPStruct)] System.Guid rfid, uint dwFlags, System.IntPtr hToken,
    out System.IntPtr ppszPath);
'@
    }
    $downloads = [guid]'374DE290-123F-4565-9164-39C4925E467B'   # FOLDERID_Downloads
    $pointer = [IntPtr]::Zero
    try {
        $result = [Haul.KnownFolder]::SHGetKnownFolderPath($downloads, 0, [IntPtr]::Zero, [ref]$pointer)
        if ($result -ne 0) {
            throw (("Windows couldn't return the Downloads folder (error 0x{0:X8}). " -f $result) +
                "Set 'downloadDir' in the config file.")
        }
        [Runtime.InteropServices.Marshal]::PtrToStringUni($pointer)
    } finally {
        # The API requires freeing the buffer even when it fails.
        [Runtime.InteropServices.Marshal]::FreeCoTaskMem($pointer)
    }
}

function Get-HaulConfig {
    <#
    .SYNOPSIS
    Loads and checks the config file. Creates it with the defaults if it's missing.

    .DESCRIPTION
    Keys that are missing from the file get their default value, but the file isn't rewritten.
    A null downloadDir is returned as the user's Downloads folder.
    #>
    [CmdletBinding()]
    param()
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $file = (Get-HaulPaths).ConfigFile
    $config = Get-DefaultConfig

    if (Test-Path -LiteralPath $file) {
        try {
            $loaded = [IO.File]::ReadAllText($file) | ConvertFrom-Json -AsHashtable -NoEnumerate
        } catch {
            # The parser's message names the key and line where it stopped.
            throw "Invalid config file '$file': it isn't valid JSON. $($_.Exception.Message)"
        }
        if ($loaded -isnot [Collections.IDictionary]) {
            throw "Invalid config file '$file': it must contain a JSON object."
        }
        Merge-ConfigValue -Target $config -Source $loaded -File $file
        Assert-ConfigValue -Config $config -File $file
    } else {
        $json = $config | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText($file, "$json`n", [Text.UTF8Encoding]::new($false))
    }

    if ($null -eq $config.downloadDir) {
        $config.downloadDir = Get-DownloadsFolder
    }
    $config.retry = [pscustomobject]$config.retry
    [pscustomobject]$config
}
