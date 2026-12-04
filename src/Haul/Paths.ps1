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

# Returns the item's partial folder, after making sure that deleting in it is safe.
function Assert-HaulPartialDir {
    param($Item)

    # State files are user-editable. Only delete the item's own folder under .haul.
    if ($Item.Id -cnotmatch '^\d{8}-\d{6}-[a-z0-9]{4}\z') {
        throw 'Invalid item ID. The partial folder was kept.'
    }
    $expected = Get-HaulPartialDir -Destination $Item.Destination -ItemId $Item.Id
    $actual = [IO.Path]::GetFullPath($Item.PartialDir)
    if ($actual -ne [IO.Path]::GetFullPath($expected)) {
        throw 'The state points outside the expected partial folder. The partial folder was kept.'
    }
    foreach ($path in [IO.Path]::GetDirectoryName($actual), $actual) {
        if ((Test-Path -LiteralPath $path) -and
            ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'The partial folder or its parent is a filesystem link. The partial folder was kept.'
        }
    }
    $actual
}

# Deletes the .haul folder that held an item's partial folder, unless something is still in it.
function Remove-HaulEmptyRoot {
    param([string]$PartialDir)

    $root = [IO.Path]::GetDirectoryName($PartialDir)
    if ([IO.Path]::GetFileName($root) -ne '.haul') { return }
    try {
        if (@([IO.Directory]::GetFileSystemEntries($root)).Count -eq 0) {
            # Not recursive: it fails rather than delete what another Haul just put there.
            [IO.Directory]::Delete($root)
        }
    } catch [IO.IOException], [UnauthorizedAccessException] {
        # An empty folder that stays behind does no harm, and the next download tries again.
    }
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
