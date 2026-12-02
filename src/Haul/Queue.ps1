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
        $link = $line.Trim()
        if ($link.Length -eq 0) { continue }
        $result.AllLines++
        if ($link -notmatch '^https?://\S+\z') {
            $result.NonLinks++
        } elseif ($seen.Add($link)) {
            $links.Add($link)
        }
    }
    $result.Links = $links.ToArray()
    $result
}

function Invoke-HaulQueue {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Options)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $rows = [Collections.Generic.List[object]]::new()
    $failureLogs = [Collections.Generic.List[string]]::new()
    $finished = $false
    try {
        Use-HaulKeepAwake {
            foreach ($url in $Options.Urls) {
                $number = $rows.Count + 1
                $name = $Options.Name
                if (-not $name) {
                    $uri = $null
                    if ([uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri)) {
                        $name = [uri]::UnescapeDataString(($uri.AbsolutePath.TrimEnd('/') -split '/')[-1])
                        if (-not $name) { $name = $uri.Host }
                    }
                    if (-not $name) { $name = ($url -split '[?#]', 2)[0] }
                }
                Write-Host "[$number/$($Options.Urls.Count)] $name"
                $row = [pscustomobject]@{
                    '#' = $number; File = $name; Status = 'stopped'; 'Bytes' = '-'
                    Duration = ''; Message = 'The download was stopped.'
                }
                $rows.Add($row)

                $clock = [Diagnostics.Stopwatch]::StartNew()
                try {
                    $result = Invoke-HaulItem -Options $Options -Url $url
                    $row.Status = $result.Status
                    $row.Message = if ($result.Status -eq 'done') { '' } else { $result.Message }
                    if ($result.Status -eq 'failed') {
                        $row.Message = "($($result.Category)) $($result.Message)"
                        if ($result.ItemId) {
                            $failureLogs.Add("  [$number] aria2 log: $($result.Aria2Log)")
                            $failureLogs.Add("  [$number] Haul log:  $($result.HaulLog)")
                        }
                    }
                    if ($result.File) {
                        $row.File = [IO.Path]::GetFileName($result.File)
                        $file = [IO.FileInfo]::new($result.File)
                        if ($file.Exists) { $row.Bytes = $file.Length }
                    }
                } catch [OperationCanceledException] {
                    $row.Message = $_.Exception.Message
                } finally {
                    $row.Duration = $clock.Elapsed.ToString('c') -replace '\.\d+$', ''
                }
                if ($row.Status -eq 'stopped') { break }
            }
        }
        $finished = $true
    } finally {
        $counts = [ordered]@{ done = 0; failed = 0; conflict = 0; stopped = 0 }
        $fileWidth = 4
        $durationWidth = 8
        foreach ($row in $rows) {
            $counts[$row.Status]++
            $fileWidth = [Math]::Max($fileWidth, $row.File.Length)
            $durationWidth = [Math]::Max($durationWidth, $row.Duration.Length)
        }
        $success = $finished -and $counts.done -eq $Options.Urls.Count
        # Build the table without a formatting pipeline, which Ctrl+C may have stopped.
        $layout = "{0,4}  {1,-$fileWidth}  {2,-8}  {3,12}  {4,-$durationWidth}  {5}"
        $summary = [Collections.Generic.List[string]]::new()
        $summary.Add(($layout -f '#', 'File', 'Status', 'Bytes', 'Duration', 'Message'))
        foreach ($row in $rows) {
            $summary.Add(($layout -f $row.'#', $row.File, $row.Status, $row.Bytes, $row.Duration, $row.Message).TrimEnd())
        }
        $summary.Add("done: $($counts.done), failed: $($counts.failed), conflict: $($counts.conflict), stopped: $($counts.stopped)")
        $summary.AddRange($failureLogs)
        if (-not $success) {
            $summary.Add('Run haul to resume, replace links, or discard unfinished items.')
        }
        if ($finished) {
            $summary
        } else {
            # PowerShell can stop the pipeline itself on Ctrl+C. The host can still display the summary.
            foreach ($line in $summary) { $Host.UI.WriteLine($line) }
        }
        Invoke-HaulSound -Success $success
    }
}
