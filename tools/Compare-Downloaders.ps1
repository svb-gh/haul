<#
.SYNOPSIS
Compares curl and aria2 on one link without saving the link anywhere.

.DESCRIPTION
Asks for a link, an optional referer and optional extra headers, then:

1. Probes the link with a one-byte range request.
2. Runs curl once, and aria2 once for each connection count. Every run is time-boxed.
3. Checks whether curl and aria2 can resume a stopped download.
4. Prints a markdown table and saves it as result-<label>.md in the output folder.

The link is read with Read-Host, so it doesn't end up in PowerShell's history. It is never
accepted as a parameter, printed or written to a file by this script. The table leaves out
the link, the referer, header values and the server's file name, and error lines are
redacted. User config files of curl and aria2 are ignored, so they can't add logging.

While a run is active, the link is part of that program's command line, so other programs
on this PC can see it in the process list.

Each speed is reported twice: as the tool measured it, and as the bytes received by the
network adapter divided by the run time. The adapter number includes all other traffic on
that adapter, so keep the PC otherwise idle. It stays near zero for a server on this PC.

.PARAMETER Label
The only identifier in the output, for example 'Host A'. Letters, digits, spaces, hyphens
and underscores only, so a domain name can't be used by accident.

.PARAMETER Seconds
How long each speed run lasts. The resume check always uses two runs of 15 seconds.

.PARAMETER Connections
The connection counts to try with aria2, each from 1 to 16.

.PARAMETER OutDir
Where the result file and the temporary downloads go. It must be outside the repository.
The default is a new folder under %TEMP%\haul-compare.

.PARAMETER Keep
Keeps the downloaded data. Without this switch it is deleted.

.EXAMPLE
./tools/Compare-Downloaders.ps1 -Label 'Host A'

Runs curl and aria2 (1, 4 and 16 connections) for 45 seconds each, then the resume check.

.EXAMPLE
./tools/Compare-Downloaders.ps1 -Label 'Host B' -Seconds 20 -Connections 1,8

A shorter comparison with two aria2 connection counts.
#>
#Requires -Version 7.0
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9 _-]{0,39}$')]
    [string]$Label,

    [ValidateRange(5, 3600)]
    [int]$Seconds = 45,

    # Strings, because "pwsh -File" passes 1,4 as one string, which [int[]] would read as 14.
    [ValidatePattern('^\s*([1-9]|1[0-6])(\s*,\s*([1-9]|1[0-6]))*\s*$')]
    [string[]]$Connections = @('1', '4', '16'),

    [string]$OutDir = (Join-Path ([IO.Path]::GetTempPath()) "haul-compare\$(Get-Date -Format 'yyyyMMdd-HHmmss')"),

    [switch]$Keep
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# A failed run is a result to record, not a reason to stop.
$PSNativeCommandUseErrorActionPreference = $false

$ResumeSeconds = 15
$ProbeSeconds = 30
# Strings that must never reach the output. Filled in as the script learns them.
$secrets = [Collections.Generic.List[string]]::new()

function Resolve-RealPath {
    param([string]$Path)
    # Follows junctions and symlinks, which could otherwise lead back into the repository.
    $full = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
    $current = [IO.Path]::GetPathRoot($full)
    foreach ($part in $full.Substring($current.Length).Split('\', [StringSplitOptions]::RemoveEmptyEntries)) {
        $current = Join-Path $current $part
        if (Test-Path -LiteralPath $current) {
            $target = (Get-Item -LiteralPath $current -Force).ResolveLinkTarget($true)
            if ($target) { $current = $target.FullName }
        }
    }
    $current.TrimEnd('\')
}

function Protect-Text {
    # Tools quote links, redirect hosts and file paths in their errors. Redirect targets are
    # unknown in advance, so anything shaped like an address or a name is removed too.
    param([string]$Text)
    $clean = $Text -replace '^\s*(->\s*)?', '' -replace '^\d\d/\d\d \d\d:\d\d:\d\d ', ''
    $clean = $clean -replace '\[\w+\.cc:\d+\]\s*', '' -replace 'CUID#\d+( - )?', ''
    $clean = $clean -replace '[A-Za-z][A-Za-z0-9+.-]*://\S+', '<url>'
    foreach ($secret in ($secrets | Sort-Object Length -Descending)) {
        $clean = $clean -replace [regex]::Escape($secret), '<redacted>'
    }
    $clean = $clean -replace '(?<![A-Za-z])[A-Za-z]:[\\/].*', '<path>'
    $clean = $clean -replace '(?i)(Name resolution for|resolve host:|resolve proxy:|connect to|connection to)\s+[^\s:]+', '$1 <host>'
    $clean = $clean -replace '\S*[\p{L}\p{N}_-]\.[\p{L}\p{N}_-]\S*', '<redacted>'
    $clean = $clean -replace '\S*(?:[0-9A-Fa-f]{0,4}:){3,}\S*', '<redacted>'
    $clean = $clean -replace '[A-Za-z0-9+/=_%-]{32,}', '<redacted>'
    $clean = $clean.Trim()
    if ($clean.Length -gt 160) { $clean = $clean.Substring(0, 160) + '...' }
    $clean
}

function ConvertTo-ByteCount {
    param([string]$Number, [string]$Unit)
    $power = @{ '' = 0; 'Ki' = 1; 'Mi' = 2; 'Gi' = 3; 'Ti' = 4 }[$Unit]
    [double]::Parse($Number, [cultureinfo]::InvariantCulture) * [math]::Pow(1024, $power)
}

function Format-Speed {
    param($BytesPerSecond)
    if ($null -eq $BytesPerSecond) { return 'n/a' }
    [string]::Format([cultureinfo]::InvariantCulture, '{0:0.00} MiB/s', $BytesPerSecond / 1MB)
}

function Get-ReceivedByteCount {
    param([string]$Adapter)
    if (-not $Adapter) { return $null }
    try { (Get-NetAdapterStatistics -Name $Adapter).ReceivedBytes } catch { $null }
}

function Get-ActiveAdapterName {
    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0', '::/0' -ErrorAction SilentlyContinue |
            Sort-Object { $_.RouteMetric + $_.InterfaceMetric } |
            Select-Object -First 1
        if ($route) { (Get-NetAdapter -InterfaceIndex $route.InterfaceIndex).Name }
    }
    catch { $null }
}

function Invoke-Measured {
    # Output is captured in memory only, because it contains the link.
    param([string]$Program, [string[]]$Arguments)
    $before = Get-ReceivedByteCount $adapter
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $output = @(& $Program @Arguments 2>&1)
    $exitCode = $LASTEXITCODE
    $elapsed = $timer.Elapsed.TotalSeconds
    $after = Get-ReceivedByteCount $adapter

    $adapterSpeed = $null
    if ($null -ne $before -and $null -ne $after -and $elapsed -gt 0) {
        $adapterSpeed = ($after - $before) / $elapsed
    }
    [pscustomobject]@{
        ExitCode     = $exitCode
        AdapterSpeed = $adapterSpeed
        Lines        = @($output | ForEach-Object { "$_" -split '\r?\n|\r' })
    }
}

function Invoke-CurlRun {
    param([string]$File, [int]$TimeLimit, [switch]$Resume)
    $arguments = @(
        '-q', '-g', '-sS', '-L', '--fail', '--max-time', "$TimeLimit", '-o', $File
        '-w', '\nHAULSTATS %{speed_download} %{size_download} %{http_code}\n'
    )
    if ($Resume) { $arguments += '-C', '-' }
    $arguments += $curlExtra
    $arguments += $link
    $run = Invoke-Measured -Program 'curl.exe' -Arguments $arguments

    $speed = $null
    $size = 0
    $status = 0
    foreach ($line in $run.Lines) {
        if ($line -match '^HAULSTATS ([\d.]+) (\d+) (\d+)') {
            $speed = [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture)
            $size = [long]$Matches[2]
            $status = [int]$Matches[3]
        }
    }
    $errorLine = $run.Lines | Where-Object { $_ -match '^curl: ' } | Select-Object -First 1
    [pscustomobject]@{
        ExitCode     = $run.ExitCode
        Speed        = $speed
        AdapterSpeed = $run.AdapterSpeed
        Downloaded   = $size
        Status       = $status
        Error        = if ($errorLine) { Protect-Text $errorLine } else { '' }
    }
}

function Invoke-AriaRun {
    param([string]$Directory, [int]$Count, [int]$TimeLimit, [switch]$Resume)
    $arguments = @(
        '--no-conf=true', "--dir=$Directory", '--file-allocation=none', '--auto-file-renaming=false'
        '--follow-torrent=false', '--follow-metalink=false', '-x', "$Count", '-s', "$Count"
        "--stop=$TimeLimit", '--summary-interval=0', '--console-log-level=warn', '--enable-color=false'
    )
    if ($Resume) { $arguments += '-c' }
    $arguments += $ariaExtra
    $arguments += $link
    $run = Invoke-Measured -Program $aria2c -Arguments $arguments

    $speed = $null
    # Completed byte counts from the progress lines that aria2 prints about once a second.
    $progress = [Collections.Generic.List[double]]::new()
    foreach ($line in $run.Lines) {
        if ($line -match '^\[#[0-9a-f]+ ([\d.]+)([KMGT]i)?B/([\d.]+)([KMGT]i)?B') {
            # Until the response headers arrive, aria2 prints 0B/0B, even when it is resuming.
            # Only a line with a known total says how much is really there.
            if ((ConvertTo-ByteCount $Matches[3] "$($Matches[4])") -gt 0) {
                $progress.Add((ConvertTo-ByteCount $Matches[1] "$($Matches[2])"))
            }
        }
        elseif ($line -match '^[0-9a-f]{6}\|[^|]*\|\s*([\d.]+)([KMGT]i)?B/s\|') {
            $speed = ConvertTo-ByteCount $Matches[1] "$($Matches[2])"
        }
    }
    # The "->" line names the cause. The lines above it mostly repeat the link.
    $errorLine = $run.Lines | Where-Object { $_ -match '^\s*->.*errorCode=' } | Select-Object -First 1
    if (-not $errorLine) {
        $errorLine = $run.Lines | Where-Object { $_ -match '\[ERROR\]|errorCode=|^Exception' } | Select-Object -First 1
    }
    [pscustomobject]@{
        ExitCode     = $run.ExitCode
        Speed        = $speed
        AdapterSpeed = $run.AdapterSpeed
        Progress     = $progress
        Error        = if ($errorLine) { Protect-Text $errorLine } else { '' }
    }
}

function Invoke-InDataFolder {
    # Only folders created here are ever deleted, so -OutDir may hold other files.
    param([string]$Name, [scriptblock]$Action)
    $folder = Join-Path $OutDir $Name
    if (Test-Path -LiteralPath $folder) {
        throw "The output folder already contains '$Name'. Use an empty -OutDir."
    }
    $null = New-Item -ItemType Directory -Path $folder
    try { & $Action $folder }
    finally {
        if (-not $Keep) {
            try { Remove-Item -LiteralPath $folder -Recurse -Force }
            catch { Write-Warning "Downloaded data could not be deleted. Delete the '$Name' folder in the output folder." }
        }
    }
}

function New-Row {
    param([string]$Tool, $Count, $Run, [string]$ErrorText, [string]$Resume = '')
    [pscustomobject]@{
        Tool         = $Tool
        Connections  = $Count
        Speed        = if ($Run) { Format-Speed $Run.Speed } else { 'n/a' }
        AdapterSpeed = if ($Run) { Format-Speed $Run.AdapterSpeed } else { 'n/a' }
        ExitCode     = if ($Run) { "$($Run.ExitCode)" } else { 'n/a' }
        Error        = $ErrorText
        Resume       = $Resume
    }
}

function Test-CurlResume {
    param([string]$Folder)
    $file = Join-Path $Folder 'download.bin'
    $first = Invoke-CurlRun -File $file -TimeLimit $ResumeSeconds
    if ($first.ExitCode -eq 0) {
        return New-Row 'curl resume' 1 $first 'first run finished the whole file, so there was nothing to resume' 'resume=failed'
    }
    # 28 is curl's code for reaching --max-time. Anything else is a real failure.
    $sizeBefore = if (Test-Path -LiteralPath $file) { (Get-Item -LiteralPath $file).Length } else { 0 }
    if ($first.ExitCode -ne 28 -or $sizeBefore -eq 0) {
        return New-Row 'curl resume' 1 $first "first run left nothing to resume: $($first.Error)" 'resume=failed'
    }

    $second = Invoke-CurlRun -File $file -TimeLimit $ResumeSeconds -Resume
    $sizeAfter = if (Test-Path -LiteralPath $file) { (Get-Item -LiteralPath $file).Length } else { 0 }
    $grew = $sizeAfter -gt $sizeBefore -and $sizeAfter -eq $sizeBefore + $second.Downloaded
    if ($second.ExitCode -in 0, 28 -and $second.Status -eq 206 -and $grew) {
        return New-Row 'curl resume' 1 $second '' 'resume=ok'
    }
    $verdict = if ($second.Status -eq 200 -and $second.Downloaded -gt 0) { 'resume=restarted' } else { 'resume=failed' }
    New-Row 'curl resume' 1 $second "second run: HTTP $($second.Status). $($second.Error)" $verdict
}

function Test-AriaResume {
    param([string]$Folder, [int]$Count)
    $first = Invoke-AriaRun -Directory $Folder -Count $Count -TimeLimit $ResumeSeconds
    if ($first.ExitCode -eq 0) {
        return New-Row 'aria2 resume' $Count $first 'first run finished the whole file, so there was nothing to resume' 'resume=failed'
    }
    # 7 means aria2 stopped with the download unfinished, which --stop causes.
    $done = if ($first.Progress.Count) { $first.Progress[$first.Progress.Count - 1] } else { 0 }
    if ($first.ExitCode -ne 7 -or $done -le 0) {
        return New-Row 'aria2 resume' $Count $first "first run left nothing to resume: $($first.Error)" 'resume=failed'
    }
    if (-not (Get-ChildItem -LiteralPath $Folder -Filter '*.aria2' -Force)) {
        return New-Row 'aria2 resume' $Count $first 'no .aria2 control file after the first run' 'resume=failed'
    }

    $second = Invoke-AriaRun -Directory $Folder -Count $Count -TimeLimit $ResumeSeconds -Resume
    if ($second.ExitCode -notin 0, 7) {
        return New-Row 'aria2 resume' $Count $second "second run: $($second.Error)" 'resume=failed'
    }
    if (-not $second.Progress.Count) {
        return New-Row 'aria2 resume' $Count $second 'second run ended before its progress could be read' 'resume=failed'
    }
    # A resumed run starts at the old amount. A restarted one has only about a second of data
    # in its first progress line with a known total. The margin covers aria2's rounding.
    if ($second.Progress[0] -ge 0.9 * $done) {
        return New-Row 'aria2 resume' $Count $second '' 'resume=ok'
    }
    New-Row 'aria2 resume' $Count $second 'second run started again from the beginning' 'resume=restarted'
}

$repository = Resolve-RealPath (Split-Path $PSScriptRoot -Parent)
$OutDir = Resolve-RealPath $OutDir
if ("$OutDir\".StartsWith("$repository\", [StringComparison]::OrdinalIgnoreCase)) {
    throw '-OutDir must be outside the repository, so that results and downloads cannot be committed.'
}

$aria2c = Get-Command aria2c -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1 -ExpandProperty Source
if (-not $aria2c) {
    $aria2c = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\aria2c.exe'
    if (-not (Test-Path -LiteralPath $aria2c)) {
        throw 'aria2c was not found. Install aria2, or open a new terminal if you just installed it.'
    }
}
if (-not (Get-Command curl.exe -CommandType Application -ErrorAction SilentlyContinue)) {
    throw 'curl.exe was not found.'
}

$link = "$(Read-Host 'Link')".Trim()
$uri = $null
if (-not [uri]::TryCreate($link, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -notin 'http', 'https' -or
    $link -notmatch '^https?://') {
    throw 'That is not an http or https link.'
}
$referer = "$(Read-Host 'Referer (optional, Enter to skip)')".Trim()
$headers = [Collections.Generic.List[string]]::new()
while ($true) {
    $header = "$(Read-Host 'Extra header, for example Name: value (empty line to finish)')".Trim()
    if (-not $header) { break }
    # Also stops curl from reading a value that starts with @ as a file name.
    if ($header -notmatch '^[A-Za-z0-9_-]+:') {
        Write-Warning 'Ignored a line that is not in the form "Name: value".'
        continue
    }
    $headers.Add($header)
}

foreach ($value in @($link, $uri.Host, $uri.IdnHost, $referer) + $headers + @($headers | ForEach-Object { ($_ -split ':', 2)[1].Trim() })) {
    if ($value.Length -ge 3) { $secrets.Add($value) }
}

$curlExtra = @()
$ariaExtra = @()
if ($referer) {
    $curlExtra += '-e', $referer
    $ariaExtra += "--referer=$referer"
}
foreach ($header in $headers) {
    $curlExtra += '-H', $header
    $ariaExtra += "--header=$header"
}

$null = New-Item -ItemType Directory -Path $OutDir -Force
$adapter = Get-ActiveAdapterName
if (-not $adapter) { Write-Warning 'No active network adapter was found, so adapter speeds are not measured.' }
[int[]]$counts = $Connections -split ',' | ForEach-Object { [int]$_ } | Select-Object -Unique

try {
    Write-Host 'Probing...'
    $headersFile = Join-Path $OutDir "probe-$([guid]::NewGuid().ToString('N')).tmp"
    try {
        # --max-time matters: a server that ignores the range would send the whole file.
        $probe = Invoke-Measured -Program 'curl.exe' -Arguments (@(
                '-q', '-g', '-sS', '-L', '--max-time', "$ProbeSeconds", '-r', '0-0'
                '-D', $headersFile, '-o', 'NUL', '-w', '\nHAULSTATS %{http_code} %{num_redirects}\n'
            ) + $curlExtra + $link)
        $headerLines = @(if (Test-Path -LiteralPath $headersFile) { Get-Content -LiteralPath $headersFile })
    }
    finally {
        # Location headers can repeat the link.
        if (Test-Path -LiteralPath $headersFile) { Remove-Item -LiteralPath $headersFile -Force }
    }

    # With redirects there is one header block per response. Only the last one counts.
    $final = @{}
    foreach ($line in $headerLines) {
        if ($line -match '^HTTP/') { $final = @{} }
        elseif ($line -match '^([^:]+):\s*(.*)$') { $final[$Matches[1].ToLowerInvariant()] = $Matches[2].Trim() }
    }

    $status = 'n/a'
    $redirects = 'n/a'
    foreach ($line in $probe.Lines) {
        if ($line -match '^HAULSTATS (\d+) (\d+)') {
            $status = $Matches[1]
            $redirects = $Matches[2]
        }
    }

    # Header values come from the server, so only values of the expected shape are shown.
    $acceptRanges = 'missing'
    if ($final['accept-ranges'] -match '^(bytes|none)$') { $acceptRanges = $Matches[1] }
    $totalSize = 'unknown'
    if ($final['content-range'] -match '/(\d+)$') { $totalSize = "$($Matches[1]) bytes" }
    $contentType = 'missing'
    if ($final['content-type'] -match '^\s*([A-Za-z0-9+-]+/[A-Za-z0-9.+-]+)') { $contentType = $Matches[1].ToLowerInvariant() }
    # Only whether a name was sent is reported. The name itself is also kept out of errors.
    $namePresent = $false
    if ($final['content-disposition'] -match 'filename\*?\s*=\s*(?:[\w-]+''[\w-]*'')?"?([^";]+)') {
        $namePresent = $true
        $serverName = $Matches[1].Trim()
        if ($serverName.Length -ge 3) { $secrets.Add($serverName) }
    }
    $probeErrorLine = $probe.Lines | Where-Object { $_ -match '^curl: ' } | Select-Object -First 1

    $rows = [Collections.Generic.List[object]]::new()

    Write-Host "curl, $Seconds s..."
    Invoke-InDataFolder 'curl' {
        param($folder)
        $run = Invoke-CurlRun -File (Join-Path $folder 'download.bin') -TimeLimit $Seconds
        $rows.Add((New-Row 'curl' 1 $run $run.Error))
    }

    $bestCount = 0
    foreach ($count in $counts) {
        Write-Host "aria2 with $count connection(s), $Seconds s..."
        Invoke-InDataFolder "aria2-x$count" {
            param($folder)
            $run = Invoke-AriaRun -Directory $folder -Count $count -TimeLimit $Seconds
            $rows.Add((New-Row 'aria2' $count $run $run.Error))
            if ($run.ExitCode -in 0, 7 -and $run.Speed -gt 0 -and $count -gt $script:bestCount) {
                $script:bestCount = $count
            }
        }
    }

    Write-Host "curl resume check, 2 x $ResumeSeconds s..."
    Invoke-InDataFolder 'resume-curl' {
        param($folder)
        $rows.Add((Test-CurlResume -Folder $folder))
    }

    if ($bestCount) {
        Write-Host "aria2 resume check with $bestCount connection(s), 2 x $ResumeSeconds s..."
        Invoke-InDataFolder 'resume-aria2' {
            param($folder)
            $rows.Add((Test-AriaResume -Folder $folder -Count $bestCount))
        }
    }
    else {
        $rows.Add((New-Row 'aria2 resume' 'n/a' $null 'no aria2 run worked' 'resume=failed'))
    }

    $report = @(
        "## $Label"
        ''
        '| tool | connections | speed (tool) | speed (adapter) | exit code | error | resume |'
        '|---|---|---|---|---|---|---|'
        foreach ($row in $rows) {
            $cells = $row.Tool, $row.Connections, $row.Speed, $row.AdapterSpeed, $row.ExitCode, $row.Error, $row.Resume
            '| ' + (($cells | ForEach-Object { "$_".Replace('|', '\|') }) -join ' | ') + ' |'
        }
        ''
        "Run time: $Seconds s per speed run, 2 x $ResumeSeconds s per resume check."
        ''
        'Probe:'
        ''
        "- final status: $status"
        "- redirects: $redirects"
        "- Accept-Ranges: $acceptRanges"
        "- total size (Content-Range): $totalSize"
        "- Content-Type: $contentType"
        "- html=$(if ($contentType -eq 'text/html') { 'yes' } else { 'no' })"
        "- name: $(if ($namePresent) { 'present' } else { 'missing' })"
        "- probe exit code: $($probe.ExitCode)"
        if ($probeErrorLine) { "- probe error: $(Protect-Text $probeErrorLine)" }
    )
    $resultFile = Join-Path $OutDir "result-$Label.md"
    Set-Content -LiteralPath $resultFile -Value $report -Encoding utf8
    $report
    Write-Host "`nSaved to $resultFile"
}
catch {
    # An unexpected error could quote a command line, so only a redacted message gets out.
    throw "Compare-Downloaders failed at line $($_.InvocationInfo.ScriptLineNumber): $(Protect-Text $_.Exception.Message)"
}
