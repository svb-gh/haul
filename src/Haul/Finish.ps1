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

function Resolve-HaulConflict {
    <#
    .SYNOPSIS
    Returns the path to save to, or $null to leave the destination alone.

    .DESCRIPTION
    If something already has the target's name, asks what to do: K returns a free name,
    R moves the existing file to the Recycle Bin, S returns $null. There is no timeout.
    R throws, and keeps the existing file, if it can't be recycled. It never deletes for good.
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
            Remove-HaulEmptyRoot $partialDir
        }
    } catch {
        Write-Warning "Couldn't remove the partial folder '$partialDir': $($_.Exception.Message)"
    }
}

# The default wait between attempts: counts the seconds down on one line.
function Wait-HaulRetry {
    param([double]$Seconds, [int]$Attempt, [int]$Attempts)

    # Without a console, a line can't be rewritten, so it's printed once.
    $redirected = [Console]::IsOutputRedirected
    $shown = $null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (($left = $Seconds - $clock.Elapsed.TotalSeconds) -gt 0) {
        $whole = [Math]::Ceiling($left)
        if ($null -eq $shown -or (-not $redirected -and $whole -ne $shown)) {
            # The spaces erase what is left of a longer number.
            Write-Host "`rRetry $Attempt/$Attempts in $whole s...   " -NoNewline
            $shown = $whole
        }
        # Short sleeps, so the number stays right and Ctrl+C acts at once.
        Start-Sleep -Milliseconds ([Math]::Min(200, [Math]::Ceiling($left * 1000)))
    }
    Write-Host ''
}

# Runs aria2, or yt-dlp for audio, in the item's partial folder until it succeeds, fails for good
# or runs out of attempts, and returns the last result. Resuming is the tool's job.
function Invoke-HaulAttempts {
    param($Item, $Options, $Retry, [scriptblock]$SleepAction)

    $waits = @($Retry.waitSeconds)
    for ($attempt = 1; ; $attempt++) {
        $Item.Status = 'downloading'
        $Item.Attempts = $attempt
        Save-HaulItemState -Item $Item
        Write-HaulLog -Item $Item -Message "Attempt $attempt/$($Retry.attempts) started."

        $run = @{ Options = $Options; Url = $Item.Url; PartialDir = $Item.PartialDir; LogFile = $Item.Aria2Log }
        if ($Options.Audio) {
            $tool = 'yt-dlp'
            $download = Invoke-YtDlpDownload @run -Number $Item.Number
        } else {
            $tool = 'aria2'
            $download = Invoke-Aria2Download @run
        }
        Write-HaulLog -Item $Item -Message ("Attempt $attempt/$($Retry.attempts): $($download.Category), " +
            "$tool exit code $($download.ExitCode). $($download.Message)")

        if ($download.Category -ne 'retry' -or $attempt -ge $Retry.attempts) { return $download }

        $Item.LastError = $download.Message
        $Item.LastCategory = $download.Category
        Save-HaulItemState -Item $Item
        $seconds = $waits[[Math]::Min($attempt, $waits.Count) - 1]
        Write-HaulLog -Item $Item -Message "Waiting $seconds s before the next attempt."
        Write-Host $download.Message
        if ($SleepAction) {
            # Its output mustn't become part of this function's result.
            $null = & $SleepAction $seconds
        } else {
            Wait-HaulRetry -Seconds $seconds -Attempt ($attempt + 1) -Attempts $Retry.attempts
        }
    }
}

# Logs and saves how an item ended. A finished item needs no state file anymore.
function Complete-HaulItem {
    param($Item, [string]$Status, [string]$Category, [string]$Message, [string]$File)

    Write-HaulLog -Item $Item -Message "Final status: $Status. $Message"
    $Item.Status = $Status
    $Item.LastCategory = $Category
    $Item.LastError = $Status -eq 'done' ? $null : $Message
    if ($Status -ne 'stopped') {
        $Item.File = $Status -eq 'conflict' ? $File : $null
    }
    try {
        if ($Status -eq 'done') {
            Remove-HaulItemState -Id $Item.Id
        } else {
            Save-HaulItemState -Item $Item
        }
    } catch {
        # This must not hide how the download itself ended.
        Write-Warning "Couldn't update the state of item $($Item.Id): $($_.Exception.Message)"
    }
}

function Invoke-HaulItem {
    <#
    .SYNOPSIS
    Downloads one link from start to finish, or resumes a saved item, with retries.

    .DESCRIPTION
    Returns Status (done, failed or conflict), Category, File, Message, Note, ItemId, Aria2Log and HaulLog.
    Note says what is unusual about a downloaded audio file, if anything. Aria2Log is the log of
    aria2 or, for audio, of yt-dlp.
    File is the saved file when done, and the file in the partial folder after a conflict.

    A failed run is retried as 'retry' in the config says, but only if a retry can help.
    The item keeps its state file unless it ends as done.

    When the download is stopped, the item is saved as stopped and an exception is thrown, so that
    the caller stops too: OperationCanceledException, or what PowerShell throws for Ctrl+C.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ParameterSetName = 'New')]$Options,
        [Parameter(Mandatory, ParameterSetName = 'New')][string]$Url,
        # The place of an audio link in its run, such as '01'.
        [Parameter(ParameterSetName = 'New')][string]$Number,
        [Parameter(Mandatory, ParameterSetName = 'Resume')]$ExistingItem,
        [Parameter(ParameterSetName = 'Resume')][string]$NewUrl,
        # Answers a file conflict instead of the console question. See Resolve-HaulConflict.
        [scriptblock]$ChoiceProvider,
        # Waits between attempts instead of the countdown. It gets the number of seconds.
        [scriptblock]$SleepAction
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $item = $ExistingItem
    # These stay if the function ends early: for Ctrl+C, only the finally block is sure to run.
    $status = 'stopped'
    $category = 'stopped'
    $message = 'The download was stopped.'
    $file = $null
    $note = $null
    try {
        $download = $null
        if ($item) {
            $wasStarted = $item.Attempts -gt 0
            $item.Attempts = 0
            $Options = $item.Options.PSObject.Copy()
            if (-not [IO.Directory]::Exists($item.PartialDir)) {
                # A chapter that was never started has no folder yet.
                if ($wasStarted) { Write-Warning 'The partial folder is missing. Starting the download over.' }
            } elseif ($item.Status -in 'conflict', 'stopped' -and [IO.File]::Exists($item.File)) {
                $download = @{ Category = 'ok'; File = $item.File; Note = $null }
            } elseif ($Options.Audio) {
                # yt-dlp continues a .part file without checking that it belongs to the same file,
                # so a new link starts the chapter over.
                if ($NewUrl) {
                    foreach ($path in [IO.Directory]::GetFiles((Assert-HaulPartialDir $item))) {
                        [IO.File]::Delete($path)
                    }
                }
            } else {
                $files = @(Get-PartialFile $item.PartialDir)
                if ($files.Count -eq 1 -and [IO.File]::Exists("$($files[0]).aria2")) {
                    # The new URL or response can name the file differently. Use the existing control file.
                    $Options.Name = [IO.Path]::GetFileName($files[0])
                } elseif ($NewUrl -and $files.Count -gt 0) {
                    throw 'Cannot verify the size of the partial download without its aria2 control file. The partial download was kept.'
                }
            }
            if ($NewUrl -and -not $download) { $item.Url = $NewUrl }
            Write-HaulLog -Item $item -Message 'Item resumed.'
        } else {
            $item = New-HaulItemState -Options $Options -Url $Url -Number $Number
            Save-HaulItemState -Item $item
            Write-HaulLog -Item $item -Message 'Item created.'
        }

        if (-not $download) {
            $item.File = $null
            $null = [IO.Directory]::CreateDirectory($item.PartialDir)
            $download = Invoke-HaulAttempts -Item $item -Options $Options -Retry (Get-HaulConfig).retry `
                -SleepAction $SleepAction
        }
        if ($download.Category -eq 'stopped') {
            throw [OperationCanceledException]::new($message)
        }

        # Only yt-dlp has something to note.
        if ($Options.Audio -and $download.Category -eq 'ok') { $note = $download.Note }

        if ($download.Category -ne 'ok') {
            $status = 'failed'
            $category = $download.Category
            $message = $download.Message
            if ($category -eq 'expired?') {
                $message += ' The link may have expired. Run haul to give this item a new link.'
            }
        } else {
            $isHtml = -not $Options.AllowHtml -and (Test-HaulHtml -Path $download.File)
            $check = if ($Options.AllowHtml) { 'skipped (--allow-html)' }
            elseif ($isHtml) { 'the result is an HTML page' }
            else { 'passed' }
            Write-HaulLog -Item $item -Message "HTML check: $check."

            if ($isHtml) {
                $status = 'failed'
                # The usual reason is an expired link, and the same link would give the same page.
                $category = 'expired?'
                $message = 'The result is an HTML page, not a file. The link probably expired or ' +
                    'needs a referer or cookie. If the page is what you want, use --allow-html.'
            } else {
                # If Ctrl+C interrupts the conflict prompt, the complete file can still be reused.
                $item.File = $download.File
                $wanted = [IO.Path]::Combine($item.Destination, [IO.Path]::GetFileName($download.File))
                # Passes the question on, and logs the answer. It copies ChoiceProvider because
                # Resolve-HaulConflict has a variable of that name, which this block would see.
                $answerWith = $ChoiceProvider
                $ask = {
                    param($name)
                    $answer = if ($answerWith) { & $answerWith $name } else { Read-HaulConflictChoice $name }
                    Write-HaulLog -Item $item -Message "File exists: $name. Choice: $answer."
                    $answer
                }
                $target = $null
                $reason = 'Skipped, because the file already exists.'
                try {
                    $target = Resolve-HaulConflict -Path $wanted -ChoiceProvider $ask
                } catch [Management.Automation.PipelineStoppedException] {
                    throw
                } catch {
                    # The download is fine, only its name is taken. As a failure, it could be retried.
                    $reason = $_.Exception.Message
                }
                $category = 'ok'
                if ($null -eq $target) {
                    $status = 'conflict'
                    $file = $download.File
                    $message = "$reason The download is in '$file'."
                } else {
                    Move-HaulFile -Source $download.File -Target $target
                    $status = 'done'
                    $file = $target
                    $message = "Saved to '$file'."
                }
            }
        }
    } catch [OperationCanceledException], [Management.Automation.PipelineStoppedException] {
        throw
    } catch {
        $status = 'failed'
        $category = 'fatal'
        $message = $_.Exception.Message
    } finally {
        if ($item) {
            Complete-HaulItem -Item $item -Status $status -Category $category -Message $message -File $file
        }
    }

    [pscustomobject]@{
        Status   = $status
        Category = $category
        File     = $file
        Message  = $message
        Note     = $note
        ItemId   = $item ? $item.Id : $null
        Aria2Log = $item ? $item.Aria2Log : $null
        HaulLog  = $item ? $item.HaulLog : $null
    }
}
