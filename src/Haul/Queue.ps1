function Get-HaulClipboardLinks {
    [CmdletBinding()]
    param([scriptblock]$ReadClipboard = { Get-Clipboard -Raw })
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $result = @{ Links = [string[]]@(); AllLines = 0; NonLinks = 0 }
    $clipboard = & $ReadClipboard
    if ($clipboard -isnot [string]) {
        return $result
    }

    # URL paths and query strings can differ by case.
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $links = [Collections.Generic.List[string]]::new()
    foreach ($line in ($clipboard -split '\r\n|\n|\r')) {
        $text = $line.Trim()
        if ($text.Length -eq 0) { continue }
        $result.AllLines++
        $link = ConvertTo-HaulLink $text
        if (-not $link) {
            $result.NonLinks++
        } elseif ($seen.Add($link)) {
            $links.Add($link)
        }
    }
    $result.Links = $links.ToArray()
    $result
}

function Get-HaulDownloadName {
    param([string]$Url, [string]$Name)

    if ($Name) { return $Name }
    $uri = $null
    if ([uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) {
        $leaf = [uri]::UnescapeDataString(($uri.AbsolutePath.TrimEnd('/') -split '/')[-1])
        if ($leaf) { return $leaf }
        return $uri.Host
    }
    ($Url -split '[?#]', 2)[0]
}

# Saves the audio links that a stopped run never reached, and returns how many. Each chapter's
# number comes from its place in the run, so it would be lost with the list of links.
function Save-HaulUnstartedChapters {
    param($Options, [string[]]$Urls, [int]$Started, [string]$NumberFormat)

    $saved = 0
    try {
        for ($i = $Started; $i -lt $Urls.Count; $i++) {
            $item = New-HaulItemState -Options $Options -Url $Urls[$i] -Number ($i + 1).ToString($NumberFormat)
            $item.Status = 'stopped'
            $item.LastCategory = 'stopped'
            $item.LastError = 'The download was not started.'
            Save-HaulItemState -Item $item
            $saved++
        }
    } catch {
        # The summary must still be shown.
        Write-Warning "Couldn't save all chapters that weren't started: $($_.Exception.Message)"
    }
    $saved
}

function Invoke-HaulQueue {
    [CmdletBinding(DefaultParameterSetName = 'New')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'New')]$Options,
        [Parameter(Mandatory, ParameterSetName = 'Resume')][object[]]$Items,
        [Parameter(ParameterSetName = 'Resume')][string]$NewUrl,
        [Parameter(ParameterSetName = 'Resume')][ref]$Stopped
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $rows = [Collections.Generic.List[object]]::new()
    $failureLogs = [Collections.Generic.List[string]]::new()
    $finished = $false
    $extractionInterrupted = $false
    $resuming = $PSCmdlet.ParameterSetName -eq 'Resume'
    $entries = if ($resuming) { $Items } else { $Options.Urls }
    $entries = @($entries)
    $numberFormat = "D$([Math]::Max(2, "$($entries.Count)".Length))"
    try {
        Use-HaulKeepAwake {
            foreach ($entry in $entries) {
                $number = $rows.Count + 1
                if ($resuming) {
                    $name = Get-HaulDownloadName $entry.Url $entry.Options.Name
                    $arguments = @{ ExistingItem = $entry }
                    $itemOptions = $entry.Options
                    # Its own number, not its place in this list.
                    $chapter = $entry.PSObject.Properties['Number'] ? $entry.Number : $null
                    if ($NewUrl) { $arguments.NewUrl = $NewUrl }
                } else {
                    $name = Get-HaulDownloadName $entry $Options.Name
                    $arguments = @{ Options = $Options; Url = $entry }
                    $itemOptions = $Options
                    $chapter = $null
                }
                $audio = $itemOptions.PSObject.Properties['Audio'] -and $itemOptions.Audio
                if ($audio -and -not $resuming) {
                    $chapter = $number.ToString($numberFormat)
                    $arguments.Number = $chapter
                }
                if ($chapter) { $name = "$chapter - $name" }
                Write-Host "[$number/$($entries.Count)] $name"
                $row = [pscustomobject]@{
                    '#' = $number; File = $name; Status = 'stopped'; 'Bytes' = '-'
                    Duration = ''; Extract = '-'; Message = 'The download was stopped.'
                }
                $rows.Add($row)

                $clock = [Diagnostics.Stopwatch]::StartNew()
                try {
                    $result = Invoke-HaulItem @arguments
                    $row.Status = $result.Status
                    $row.Message = if ($result.Status -ne 'done') {
                        $result.Message
                    } elseif ($result.PSObject.Properties['Note']) {
                        "$($result.Note)"
                    } else {
                        ''
                    }
                    if ($result.Status -eq 'failed') {
                        $row.Message = "($($result.Category)) $($result.Message)"
                        if ($result.ItemId) {
                            $tool = $audio ? 'yt-dlp' : 'aria2'
                            # Padded, so that the two paths line up.
                            $haulLabel = 'Haul log:'.PadRight("$tool log:".Length)
                            $failureLogs.Add("  [$number] $tool log: $($result.Aria2Log)")
                            $failureLogs.Add("  [$number] $haulLabel $($result.HaulLog)")
                        }
                    }
                    if ($result.File) {
                        $row.File = [IO.Path]::GetFileName($result.File)
                        $file = [IO.FileInfo]::new($result.File)
                        if ($file.Exists) { $row.Bytes = $file.Length }
                    }
                    if ($row.Status -eq 'done' -and $result.File -and
                        $itemOptions.PSObject.Properties['Extract'] -and $itemOptions.Extract) {
                        $extraction = Expand-HaulArchive -Archive $result.File -To $itemOptions.Extract -Item $result
                        if ($extraction) {
                            $row.Extract = $extraction.Status
                            $row.Message = $extraction.Message
                        }
                    }
                } catch [OperationCanceledException] {
                    $row.Message = $_.Exception.Message
                    if ($row.Status -eq 'done') {
                        $row.Extract = 'extract-failed'
                        $extractionInterrupted = $true
                    }
                } finally {
                    $row.Duration = $clock.Elapsed.ToString('c') -replace '\.\d+$', ''
                }
                if ($row.Status -eq 'stopped' -or $extractionInterrupted) { break }
            }
        }
        $finished = $true
    } finally {
        $unstarted = 0
        if (-not $resuming -and $rows.Count -lt $entries.Count -and
            $Options.PSObject.Properties['Audio'] -and $Options.Audio) {
            $unstarted = Save-HaulUnstartedChapters $Options $entries $rows.Count $numberFormat
        }
        $counts = [ordered]@{ done = 0; failed = 0; conflict = 0; stopped = 0 }
        $fileWidth = 4
        $durationWidth = 8
        $extractWidth = 7
        $extractionFailed = $false
        foreach ($row in $rows) {
            $counts[$row.Status]++
            $fileWidth = [Math]::Max($fileWidth, $row.File.Length)
            $durationWidth = [Math]::Max($durationWidth, $row.Duration.Length)
            $extractWidth = [Math]::Max($extractWidth, $row.Extract.Length)
            if ($row.Extract -notin '-', 'extracted') { $extractionFailed = $true }
        }
        if ($Stopped) { $Stopped.Value = $counts.stopped -gt 0 -or $extractionInterrupted }
        $downloadsSucceeded = $finished -and $counts.done -eq $entries.Count
        # Build the table without a formatting pipeline, which Ctrl+C may have stopped.
        $layout = "{0,4}  {1,-$fileWidth}  {2,-8}  {3,12}  {4,-$durationWidth}  {5,-$extractWidth}  {6}"
        $summary = [Collections.Generic.List[string]]::new()
        $summary.Add(($layout -f '#', 'File', 'Status', 'Bytes', 'Duration', 'Extract', 'Message'))
        foreach ($row in $rows) {
            $summary.Add(($layout -f $row.'#', $row.File, $row.Status, $row.Bytes, $row.Duration, $row.Extract, $row.Message).TrimEnd())
        }
        $summary.Add("done: $($counts.done), failed: $($counts.failed), conflict: $($counts.conflict), stopped: $($counts.stopped)")
        if ($unstarted -gt 0) { $summary.Add("Not started, but saved with their numbers: $unstarted") }
        $summary.AddRange($failureLogs)
        if (-not $downloadsSucceeded -and -not $extractionInterrupted) {
            $summary.Add('Run haul to resume, replace links, or discard unfinished items.')
        }
        if ($finished) {
            $summary
        } else {
            # PowerShell can stop the pipeline itself on Ctrl+C. The host can still display the summary.
            foreach ($line in $summary) { $Host.UI.WriteLine($line) }
        }
        Invoke-HaulSound -Success ($downloadsSucceeded -and -not $extractionFailed)
    }
}
