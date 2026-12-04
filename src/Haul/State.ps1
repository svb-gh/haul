# What is remembered about an item: a state file while it's unfinished, and Haul's own log.
# Both hold real links, so they live only under the user's local app data.

function Get-HaulStatePath {
    param([string]$Id)

    [IO.Path]::Combine((Get-HaulPaths).StateDir, "$Id.json")
}

function New-HaulItemState {
    <#
    .SYNOPSIS
    Returns the state of a new item for one link. Nothing is saved or created yet.

    .DESCRIPTION
    Options are kept without the list of links, so one item never holds the links of the others.
    Number is an audio item's place in its run, such as '01'. It starts the file name.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Options,
        [Parameter(Mandatory)][string]$Url,
        [string]$Number
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $kept = [ordered]@{}
    foreach ($property in $Options.PSObject.Properties) {
        if ($property.Name -ne 'Urls') { $kept[$property.Name] = $property.Value }
    }
    # Many chapters can be saved within one second, and the random part of an ID is short.
    do { $id = New-HaulItemId } while ([IO.File]::Exists((Get-HaulStatePath $id)))
    # Absolute, so the item can be continued from another folder.
    $destination = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Options.Out)
    if ($kept['Extract']) {
        $kept['Extract'] = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($kept['Extract'])
    }
    $logDir = (Get-HaulPaths).LogDir
    # UTC, so the order of items doesn't change when the clocks do.
    $now = [datetime]::UtcNow

    [pscustomobject]@{
        Id           = $id
        Url          = $Url
        Number       = $Number ? $Number : $null
        Options      = [pscustomobject]$kept
        Destination  = $destination
        PartialDir   = Get-HaulPartialDir -Destination $destination -ItemId $id
        Status       = 'queued'
        Attempts     = 0
        LastError    = $null
        LastCategory = $null
        Created      = $now
        Updated      = $now
        Aria2Log     = [IO.Path]::Combine($logDir, "$id.log")
        HaulLog      = [IO.Path]::Combine($logDir, "$id.haul.log")
        # The finished file in the partial folder, after a conflict.
        File         = $null
    }
}

# Separate, so a test can fail between writing the new state and putting it in place.
function Move-HaulStateFile {
    param([string]$Source, [string]$Target)

    # Replaces the target in one step. Move-Item -Force can delete the target first.
    [IO.File]::Move($Source, $Target, $true)
}

function Save-HaulItemState {
    <#
    .SYNOPSIS
    Writes an item's state file. At any moment the file holds either the old or the new state.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Item)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $Item.Updated = [datetime]::UtcNow
    $file = Get-HaulStatePath $Item.Id
    $json = $Item | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText("$file.tmp", "$json`n", [Text.UTF8Encoding]::new($false))
    Move-HaulStateFile -Source "$file.tmp" -Target $file
}

# Reads one state file and gives its values back the types that JSON doesn't keep.
function Read-HaulStateFile {
    param([string]$File)

    $item = [IO.File]::ReadAllText($File) | ConvertFrom-Json
    # State files from 1.0.0 have no audio properties, and strict mode can't read missing ones.
    if (-not $item.PSObject.Properties['Number']) {
        $item | Add-Member -NotePropertyName Number -NotePropertyValue $null
    }
    foreach ($options in $item.Options, $item.Options.Defaults) {
        if (-not $options.PSObject.Properties['Audio']) {
            $options | Add-Member -NotePropertyName Audio -NotePropertyValue $false
        }
    }
    $item.Attempts = [int]$item.Attempts
    $item.Created = ([datetime]$item.Created).ToUniversalTime()
    $item.Updated = ([datetime]$item.Updated).ToUniversalTime()
    $item.Options.Connections = [int]$item.Options.Connections
    foreach ($options in $item.Options, $item.Options.Defaults) {
        $options.Headers = [string[]]@($options.Headers)
    }
    $item
}

function Get-HaulItemState {
    <#
    .SYNOPSIS
    Returns the saved state of an item, or nothing if it has no state file.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $file = Get-HaulStatePath $Id
    if ([IO.File]::Exists($file)) { Read-HaulStateFile $file }
}

function Get-HaulUnfinishedItems {
    <#
    .SYNOPSIS
    Returns the items that failed, were stopped or ended in a conflict, oldest first.

    .DESCRIPTION
    A state file that can't be read is left where it is, with a warning.
    #>
    [CmdletBinding()]
    param()
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $items = foreach ($file in [IO.Directory]::GetFiles((Get-HaulPaths).StateDir, '*.json')) {
        try {
            $item = Read-HaulStateFile $file
            if ($item.Status -in 'failed', 'stopped', 'conflict') { $item }
        } catch {
            # One damaged file mustn't hide the other items.
            Write-Warning "Couldn't read the state file '$file': $($_.Exception.Message)"
        }
    }
    $items | Sort-Object -Property Created, Id
}

function Remove-HaulItemState {
    <#
    .SYNOPSIS
    Deletes an item's state file, if there is one. Logs and partial files stay.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $file = Get-HaulStatePath $Id
    # Does nothing for a file that doesn't exist.
    [IO.File]::Delete("$file.tmp")
    [IO.File]::Delete($file)
}

function Write-HaulLog {
    <#
    .SYNOPSIS
    Adds a line with the time to an item's Haul log. Warns instead of throwing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Item,
        [Parameter(Mandatory)][string]$Message
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $time = [datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
    # One message, one line: an exception message may have several.
    $text = $Message -replace '\r?\n', ' '
    try {
        [IO.File]::AppendAllText($Item.HaulLog, "$time  $text`r`n", [Text.UTF8Encoding]::new($false))
    } catch {
        # A log that can't be written mustn't turn a good download into a failed one.
        Write-Warning "Couldn't write the log '$($Item.HaulLog)': $($_.Exception.Message)"
    }
}
