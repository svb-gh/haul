function Get-HaulPaths {
    <#
    .SYNOPSIS
    Returns Haul's config file, state folder and log folder, and creates the folders.
    #>
    [CmdletBinding()]
    param()
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    # An empty variable would silently turn these into paths relative to the current folder.
    foreach ($name in 'APPDATA', 'LOCALAPPDATA') {
        if (-not [Environment]::GetEnvironmentVariable($name)) {
            throw "The environment variable $name is not set."
        }
    }

    $configDir = [IO.Path]::Combine($env:APPDATA, 'Haul')
    $dataDir = [IO.Path]::Combine($env:LOCALAPPDATA, 'Haul')
    $paths = [pscustomobject]@{
        ConfigFile = [IO.Path]::Combine($configDir, 'config.json')
        StateDir   = [IO.Path]::Combine($dataDir, 'state')
        LogDir     = [IO.Path]::Combine($dataDir, 'logs')
    }
    foreach ($dir in $configDir, $paths.StateDir, $paths.LogDir) {
        $null = [IO.Directory]::CreateDirectory($dir)
    }
    $paths
}

function Get-HaulPartialDir {
    <#
    .SYNOPSIS
    Returns the folder for an item's partial download. Doesn't create it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$ItemId
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    # Inside the destination, so it's on the same drive and finishing is a rename.
    # Path.Combine, because Join-Path fails when the drive doesn't exist.
    [IO.Path]::Combine($Destination, '.haul', $ItemId)
}

function New-HaulItemId {
    <#
    .SYNOPSIS
    Returns a new item ID: yyyyMMdd-HHmmss- and 4 random lowercase letters or digits.
    #>
    [CmdletBinding()]
    param()
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789'
    $suffix = -join (1..4 | ForEach-Object { $alphabet[(Get-Random -Maximum $alphabet.Length)] })
    # Invariant culture: some cultures use another calendar, which would change the year.
    $time = [datetime]::Now.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
    "$time-$suffix"
}
