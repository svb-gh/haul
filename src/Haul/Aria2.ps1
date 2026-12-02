# Runs aria2 once, for one link, in that item's own partial folder.

function Find-Aria2 {
    <#
    .SYNOPSIS
    Returns the path of aria2c. Throws if it isn't installed.
    #>
    [CmdletBinding()]
    param()
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $command = Get-Command aria2c -CommandType Application -ErrorAction Ignore | Select-Object -First 1
    if (-not $command) {
        throw 'aria2 not found. Install it: winget install aria2.aria2'
    }
    $command.Source
}

function Get-Aria2Arguments {
    <#
    .SYNOPSIS
    Returns the arguments for one aria2 run, one array element per argument. The link is last.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Options,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$PartialDir,
        [Parameter(Mandatory)][string]$LogFile
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    "--dir=$PartialDir"
    '--continue=true'
    '--auto-file-renaming=false'
    '--allow-overwrite=false'
    # Preallocating a large file takes long, and the size of a preallocated file never changes.
    '--file-allocation=none'
    # A downloaded .torrent or .metalink file is the result, not a list of more things to fetch.
    '--follow-torrent=false'
    '--follow-metalink=false'
    '--enable-rpc=false'
    "--max-connection-per-server=$($Options.Connections)"
    "--split=$($Options.Connections)"
    # These retries cover short hiccups. Retrying a whole failed run is a separate layer.
    '--max-tries=3'
    '--retry-wait=5'
    '--connect-timeout=30'
    '--timeout=60'
    '--content-disposition-default-utf8=true'
    "--log=$LogFile"
    '--log-level=notice'
    '--console-log-level=warn'

    if ($Options.Referer) { "--referer=$($Options.Referer)" }
    foreach ($header in $Options.Headers) { "--header=$header" }
    if ($Options.UserAgent) { "--user-agent=$($Options.UserAgent)" }
    if ($Options.DisableIpv6) { '--disable-ipv6=true' }
    if ($Options.Name) { "--out=$($Options.Name)" }

    $Url
}

function Get-Aria2Category {
    <#
    .SYNOPSIS
    Maps an aria2 exit code to ok, retry, fatal, expired? or stopped.

    .DESCRIPTION
    HttpStatus only matters for exit code 22, which aria2 uses for most HTTP error statuses.
    #>
    # Checked against "EXIT STATUS" in the aria2c manual:
    # https://aria2.github.io/manual/en/html/aria2c.html#exit-status
    # "Seen" marks what aria2 1.37.0 returned against the test server.
    #
    #   ok        0 all downloads succeeded (seen)
    #   stopped   7 unfinished downloads when aria2 was told to quit
    #   retry     1 unknown error (seen: dropped or refused connection)
    #             2 timeout
    #             5 speed too low
    #             6 network problem
    #            19 name resolution failed
    #            22 bad or unexpected response header (seen: 416, 429, 500)
    #            23 too many redirects
    #            29 server temporarily unable to handle the request (seen: 502, 503, 504)
    #   expired?  3 resource not found (seen: 404)
    #            24 authorization failed (seen: 401)
    #            22 with HTTP 401, 403, 404 or 410 (seen: 403, 410)
    #   fatal     8 no resume support, 9 disk full, 10 piece length differs from the control file,
    #            13 file exists, 14 renaming failed, 15 can't open file, 16 can't create file,
    #            17 file I/O error, 18 can't create folder, 28 bad option, 32 checksum failed,
    #            and every other code
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$ExitCode,
        [int]$HttpStatus
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    if ($ExitCode -eq 22 -and $HttpStatus -in 401, 403, 404, 410) {
        return 'expired?'
    }
    switch ($ExitCode) {
        0 { 'ok' }
        7 { 'stopped' }
        { $_ -in 1, 2, 5, 6, 19, 22, 23, 29 } { 'retry' }
        { $_ -in 3, 24 } { 'expired?' }
        default { 'fatal' }
    }
}

# What went wrong, in words. It never repeats the link, which may contain a token.
function Get-Aria2Message {
    param([int]$ExitCode, [int]$HttpStatus)

    $text = switch ($ExitCode) {
        0 { 'Downloaded.' }
        1 { 'aria2 reported an unknown error.' }
        2 { 'The connection timed out.' }
        3 { 'The file was not found on the server.' }
        5 { 'The download was too slow.' }
        6 { 'There was a network problem.' }
        7 { 'The download was stopped.' }
        8 { "The server can't resume this download." }
        9 { 'There is not enough disk space.' }
        10 { "The piece length doesn't match the partial download." }
        13 { 'The file already exists in the partial folder.' }
        { $_ -in 14, 15, 16, 17, 18 } { "aria2 couldn't write to disk." }
        19 { "The server's name couldn't be resolved." }
        22 { $HttpStatus ? "The server answered with HTTP $HttpStatus." : "The server's response was not valid." }
        23 { 'There were too many redirects.' }
        24 { 'The server refused authorization.' }
        29 { 'The server is temporarily unavailable.' }
        default { 'The download failed.' }
    }
    if ($ExitCode -eq 0) { $text } else { "$text (aria2 exit code $ExitCode)" }
}

# The log is shared by all runs of an item, so reading starts where the run started.
function Read-Aria2LogTail {
    param([string]$LogFile, [long]$Offset)

    if (-not [IO.File]::Exists($LogFile)) { return '' }
    $stream = [IO.FileStream]::new($LogFile, 'Open', 'Read', 'ReadWrite')
    try {
        $null = $stream.Seek($Offset, 'Begin')
        [IO.StreamReader]::new($stream).ReadToEnd()
    } finally {
        $stream.Dispose()
    }
}

# The last HTTP error status that this run added to the log, or 0.
function Get-Aria2HttpStatus {
    param([string]$LogFile, [long]$Offset)

    $text = Read-Aria2LogTail $LogFile $Offset
    # The whole phrase, because a link in the log may itself contain "status=".
    $found = [regex]::Matches($text, 'The response status is not successful\. status=([0-9]{3})')
    if ($found.Count -eq 0) { return 0 }
    [int]$found[$found.Count - 1].Groups[1].Value
}

# The downloaded data: every file in the partial folder except aria2's control files.
function Get-PartialFile {
    param([string]$PartialDir)

    foreach ($path in [IO.Directory]::GetFiles($PartialDir)) {
        if (-not $path.EndsWith('.aria2', [StringComparison]::OrdinalIgnoreCase)) { $path }
    }
}

# Changes whenever aria2 writes data. The size alone isn't enough: with several connections, it
# stops changing once the end of the file is written, while earlier parts are still arriving.
function Get-PartialSignature {
    param([string]$PartialDir)

    $size = [long]0
    $written = [long]0
    foreach ($path in Get-PartialFile $PartialDir) {
        # Asked for by path: a folder listing is out of date while a file is still open.
        $file = [IO.FileInfo]::new($path)
        if (-not $file.Exists) { continue }
        $size += $file.Length
        $written = [Math]::Max($written, $file.LastWriteTimeUtc.Ticks)
    }
    "$size/$written"
}

# Waits for aria2 to exit. Returns $true if it had to be stopped because nothing was written.
function Wait-Aria2Process {
    param(
        [Diagnostics.Process]$Process,
        [string]$PartialDir,
        [double]$StallSeconds,
        [double]$PollSeconds
    )

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $signature = Get-PartialSignature $PartialDir
    $changedAt = 0.0
    $pollAt = $PollSeconds
    # Short waits, because PowerShell can't act on Ctrl+C while a .NET call is blocking.
    while (-not $Process.WaitForExit(200)) {
        $now = $clock.Elapsed.TotalSeconds
        # Also looks when the stall time is up, so a long poll interval doesn't delay it.
        if ($now -lt [Math]::Min($pollAt, $changedAt + $StallSeconds)) { continue }
        $pollAt = $now + $PollSeconds
        $current = Get-PartialSignature $PartialDir
        if ($current -cne $signature) {
            $signature = $current
            $changedAt = $now
        } elseif ($now - $changedAt -ge $StallSeconds) {
            $Process.Kill($true)
            $Process.WaitForExit()
            return $true
        }
    }
    $false
}

function Invoke-Aria2Download {
    <#
    .SYNOPSIS
    Downloads one link into one partial folder with aria2. Doesn't retry.

    .DESCRIPTION
    aria2 shows its progress in the console. Running again with the same partial folder resumes.
    aria2 is stopped if it writes nothing for StallSeconds, by default stallMinutes from the config.
    Returns ExitCode, Category, Message, File (only when Category is ok) and Stalled.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Options,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$PartialDir,
        [Parameter(Mandatory)][string]$LogFile,
        [ValidateRange(1, [double]::MaxValue)][double]$StallSeconds,
        # How often to look for progress. Only tests need another value.
        [ValidateRange(0.1, [double]::MaxValue)][double]$PollSeconds = 30
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $aria2 = Find-Aria2
    if (-not $PSBoundParameters.ContainsKey('StallSeconds')) {
        $StallSeconds = (Get-HaulConfig).stallMinutes * 60
    }
    # aria2 would resolve a relative path against another folder than PowerShell's current one.
    $PartialDir = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($PartialDir)
    $LogFile = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($LogFile)
    $null = [IO.Directory]::CreateDirectory($PartialDir)

    # No redirection, so aria2 writes its progress straight to the console.
    $info = [Diagnostics.ProcessStartInfo]::new($aria2)
    $info.UseShellExecute = $false
    $arguments = Get-Aria2Arguments -Options $Options -Url $Url -PartialDir $PartialDir -LogFile $LogFile
    foreach ($argument in $arguments) {
        $info.ArgumentList.Add($argument)
    }

    $logStart = [IO.File]::Exists($LogFile) ? [IO.FileInfo]::new($LogFile).Length : 0
    $previousEncoding = [Console]::OutputEncoding
    $process = $null
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new()
        $process = [Diagnostics.Process]::Start($info)
        $stalled = Wait-Aria2Process -Process $process -PartialDir $PartialDir `
            -StallSeconds $StallSeconds -PollSeconds $PollSeconds
        $exitCode = $process.ExitCode
    } finally {
        if ($process) {
            # Still running means Ctrl+C or an error. On Ctrl+C aria2 got it too, and needs
            # a moment to save its control file.
            if (-not $process.HasExited -and -not $process.WaitForExit(15000)) {
                $process.Kill($true)
                $process.WaitForExit()
            }
            $process.Dispose()
        }
        [Console]::OutputEncoding = $previousEncoding
    }

    # It may have finished just as it was being stopped. Then it isn't a stall.
    $stalled = $stalled -and $exitCode -ne 0
    $file = $null
    if ($stalled) {
        $category = 'retry'
        $message = "The download stalled: nothing arrived for $StallSeconds seconds."
    } else {
        $status = $exitCode -eq 22 ? (Get-Aria2HttpStatus $LogFile $logStart) : 0
        $category = Get-Aria2Category -ExitCode $exitCode -HttpStatus $status
        $message = Get-Aria2Message -ExitCode $exitCode -HttpStatus $status
        # aria2 1.37.0 exits with a generic code when the control file's total length differs.
        if ($exitCode -eq 1 -and (Read-Aria2LogTail $LogFile $logStart) -cmatch
            '(?m)^\s*-> \[DefaultBtProgressInfoFile\.cc:\d+\] errorCode=1 total length mismatch\. expected: \d+, actual: \d+\r?$') {
            $category = 'fatal'
            $message = 'The new link points to a different file (size differs). The partial download was kept.'
        }
    }
    if ($category -eq 'ok') {
        $files = @(Get-PartialFile $PartialDir)
        if ($files.Count -eq 1) {
            $file = $files[0]
        } else {
            $category = 'fatal'
            $message = "aria2 succeeded, but the partial folder holds $($files.Count) files " +
                "instead of one: '$PartialDir'."
        }
    }

    [pscustomobject]@{
        ExitCode = $exitCode
        Category = $category
        Message  = $message
        File     = $file
        Stalled  = $stalled
    }
}
