# What happens after aria2 succeeds: check the file, then put it in the destination safely.

function Test-HaulHtml {
    <#
    .SYNOPSIS
    Returns $true if the file starts like an HTML page.

    .DESCRIPTION
    File hosts often answer an expired link with a web page and report success.
    A byte order mark and leading whitespace are skipped.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $fullPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
    # StreamReader recognizes a UTF-8 or UTF-16 byte order mark and leaves it out.
    $reader = [IO.StreamReader]::new($fullPath, [Text.UTF8Encoding]::new($false), $true)
    try {
        while ($reader.Peek() -ge 0 -and [char]::IsWhiteSpace([char]$reader.Peek())) {
            $null = $reader.Read()
        }
        $buffer = [char[]]::new('<!doctype html'.Length)
        $count = $reader.ReadBlock($buffer, 0, $buffer.Length)
    } finally {
        $reader.Dispose()
    }
    [string]::new($buffer, 0, $count) -match '^<(!doctype html|html)'
}

# The first of "name (2).ext", "name (3).ext" and so on that isn't taken.
function Get-HaulFreePath {
    param([string]$Path)

    $folder = [IO.Path]::GetDirectoryName($Path)
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    $extension = [IO.Path]::GetExtension($Path)
    # A name such as ".profile" is all extension to .NET. The number belongs after it.
    if (-not $name) {
        $name, $extension = $extension, ''
    }
    $number = 2
    do {
        $candidate = [IO.Path]::Combine($folder, "$name ($number)$extension")
        $number++
    } while (Test-Path -LiteralPath $candidate)
    $candidate
}

# Asks on the console and waits for K, R or S.
function Read-HaulConflictChoice {
    param([string]$Name)

    # Without a keyboard there's nobody to ask, and skipping loses nothing.
    if ([Console]::IsInputRedirected) { return 'S' }

    # Keys pressed during the download must not answer the question: one of them could be R.
    while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) }

    Write-Host "File exists: $Name  [K] Keep both  [R] Replace  [S] Skip"
    while ($true) {
        # ReadKey alone would block Ctrl+C until another key is pressed.
        while (-not [Console]::KeyAvailable) { Start-Sleep -Milliseconds 100 }
        $key = [string][Console]::ReadKey($true).KeyChar
        if ($key -in 'K', 'R', 'S') { return $key.ToUpperInvariant() }
    }
}

# Separate, so tests can replace it.
function Remove-HaulFileToRecycleBin {
    param([string]$Path)

    Add-Type -AssemblyName Microsoft.VisualBasic
    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
        $Path,
        [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
        [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
}

function Resolve-HaulConflict {
    <#
    .SYNOPSIS
    Returns the path to save to, or $null to leave the destination alone.

    .DESCRIPTION
    If something already has the target's name, asks what to do: K returns a free name,
    R moves the existing file to the Recycle Bin, S returns $null. There is no timeout.
    ChoiceProvider gets the file name and returns 'K', 'R' or 'S' instead of the question.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [scriptblock]$ChoiceProvider
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $fullPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
    if (-not (Test-Path -LiteralPath $fullPath)) { return $fullPath }

    $name = [IO.Path]::GetFileName($fullPath)
    $choice = if ($ChoiceProvider) { & $ChoiceProvider $name } else { Read-HaulConflictChoice $name }
    switch ($choice) {
        'K' { Get-HaulFreePath $fullPath }
        'R' {
            if (Test-Path -LiteralPath $fullPath -PathType Container) {
                throw "'$fullPath' is a folder, so it can't be replaced."
            }
            Remove-HaulFileToRecycleBin $fullPath
            $fullPath
        }
        'S' { $null }
        default { throw "The conflict choice must be K, R or S, not '$choice'." }
    }
}

function Move-HaulFile {
    <#
    .SYNOPSIS
    Moves a finished download into place and removes its partial folder. Never overwrites.

    .DESCRIPTION
    The partial folder is the source's folder. It is removed only if nothing is left in it,
    apart from the downloaded file's own .aria2 control file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Target
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $Source = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Source)
    $Target = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Target)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Target))
    # Not Move-Item: if the target is a folder, it moves the file into it.
    [IO.File]::Move($Source, $Target)

    # The file is in place by now, so a failed cleanup mustn't turn the download into a failure.
    $partialDir = [IO.Path]::GetDirectoryName($Source)
    try {
        $left = @([IO.Directory]::GetFileSystemEntries($partialDir))
        if ($left.Count -eq 1 -and $left[0] -eq "$Source.aria2" -and [IO.File]::Exists($left[0])) {
            [IO.File]::Delete($left[0])
            $left = @()
        }
        if ($left.Count -eq 0) {
            # Not recursive: it fails rather than delete anything that appeared meanwhile.
            [IO.Directory]::Delete($partialDir)
        }
    } catch {
        Write-Warning "Couldn't remove the partial folder '$partialDir': $($_.Exception.Message)"
    }
}

function Invoke-HaulItem {
    <#
    .SYNOPSIS
    Downloads one link from start to finish. Doesn't retry.

    .DESCRIPTION
    Returns Status (done, failed, conflict or stopped), File, Message and ItemId.
    File is the saved file when done, and the file in the partial folder after a conflict.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Options,
        [Parameter(Mandatory)][string]$Url,
        # Answers a file conflict instead of the console question. See Resolve-HaulConflict.
        [scriptblock]$ChoiceProvider
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $itemId = New-HaulItemId
    $status = 'failed'
    $file = $null
    try {
        $destination = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Options.Out)
        $partialDir = Get-HaulPartialDir -Destination $destination -ItemId $itemId
        $null = [IO.Directory]::CreateDirectory($partialDir)
        $logFile = [IO.Path]::Combine((Get-HaulPaths).LogDir, "$itemId.log")

        $download = Invoke-Aria2Download -Options $Options -Url $Url -PartialDir $partialDir -LogFile $logFile
        if ($download.Category -eq 'stopped') {
            $status = 'stopped'
            $message = $download.Message
        } elseif ($download.Category -ne 'ok') {
            $message = $download.Message
        } elseif (-not $Options.AllowHtml -and (Test-HaulHtml -Path $download.File)) {
            $message = 'The result is an HTML page, not a file. The link probably expired or needs ' +
                'a referer or cookie. If the page is what you want, use --allow-html.'
        } else {
            $wanted = [IO.Path]::Combine($destination, [IO.Path]::GetFileName($download.File))
            $target = Resolve-HaulConflict -Path $wanted -ChoiceProvider $ChoiceProvider
            if ($null -eq $target) {
                $status = 'conflict'
                $file = $download.File
                $message = "Skipped, because the file already exists. The download is in '$file'."
            } else {
                Move-HaulFile -Source $download.File -Target $target
                $status = 'done'
                $file = $target
                $message = "Saved to '$file'."
            }
        }
    } catch {
        $message = $_.Exception.Message
    }

    [pscustomobject]@{
        Status  = $status
        File    = $file
        Message = $message
        ItemId  = $itemId
    }
}
