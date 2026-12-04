# Runs yt-dlp once, for one link, in that item's own partial folder. Parallel to Aria2.ps1, whose
# process waiting and log reading it reuses.

function Find-YtDlp {
    <#
    .SYNOPSIS
    Returns the path of yt-dlp. Throws if it isn't installed.
    #>
    [CmdletBinding()]
    param()
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $command = Get-Command yt-dlp -CommandType Application -ErrorAction Ignore | Select-Object -First 1
    if (-not $command) {
        throw 'yt-dlp not found. Install it: winget install yt-dlp.yt-dlp'
    }
    $command.Source
}

function Get-YtDlpArguments {
    <#
    .SYNOPSIS
    Returns the arguments for one yt-dlp run, one array element per argument. The link is last.

    .DESCRIPTION
    The output name is relative, so yt-dlp has to run in the partial folder.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Options,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Number,
        [Parameter(Mandatory)][string]$LogFile
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    '--ignore-config'
    '--no-cache-dir'
    '--encoding'; 'utf-8'
    # yt-dlp must never run aria2.
    '--downloader'; 'native'
    '--no-playlist'
    # --no-playlist alone doesn't stop playlist links.
    '--match-filters'; '!playlist_id'
    # Otherwise the result depends on whether ffmpeg is installed.
    '--fixup'; 'never'
    '--retries'; '3'
    '--fragment-retries'; '3'
    # By default yt-dlp skips missing parts and still reports success, which leaves a hole.
    '--abort-on-unavailable-fragments'
    '--socket-timeout'; '60'
    '--format'; 'bestaudio/best'
    # The file name is a template too, so a % in the path has to be doubled.
    '--print-to-file'; 'after_move:haul-vcodec=%(vcodec)s'; $LogFile.Replace('%', '%%')
    # 150 bytes of title, so the path doesn't get too long.
    '--output'; "$Number - %(title).150B.%(ext)s"

    if ($Options.DisableIpv6) { '--force-ipv4' }
    if ($Options.UserAgent) { '--user-agent'; $Options.UserAgent }
    if ($Options.Referer) { '--add-headers'; "Referer:$($Options.Referer)" }
    foreach ($header in $Options.Headers) { '--add-headers'; $header }

    '--'
    $Url
}

function Get-YtDlpResult {
    <#
    .SYNOPSIS
    Maps how yt-dlp ended to a Category (ok, retry, fatal, expired? or stopped) and a Message.

    .DESCRIPTION
    yt-dlp exits with 1 for nearly every failure, so they're told apart by its ERROR lines.
    The message never repeats the link or yt-dlp's text: links can contain tokens.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$ExitCode,
        [AllowEmptyString()][AllowNull()][string]$ErrorText
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $errors = @(foreach ($line in $ErrorText -split '\r\n|\n|\r') {
        if ($line -cnotmatch '^ERROR:') { continue }
        # A link, a title or the ID that yt-dlp takes from the link mustn't decide the category.
        $line -creplace 'https?://\S+' -creplace '^(ERROR: \[[^\]]+\]) \S+: ', '$1 '
    }) -join "`n"

    $category, $message =
        if ($ExitCode -eq 0) {
            'ok', 'Downloaded.'
        } elseif ($errors -cmatch 'Interrupted by user') {
            'stopped', 'The download was stopped.'
        } elseif ($ExitCode -eq 2) {
            'fatal', "yt-dlp didn't accept Haul's options. Try updating it: winget upgrade yt-dlp.yt-dlp"
        } elseif ($errors -cmatch 'No space left on device') {
            'fatal', 'There is not enough disk space.'
        } elseif ($errors -cmatch 'Unsupported URL|is not a valid URL') {
            'fatal', "yt-dlp can't download from this link."
        } elseif ($errors -cmatch 'No video formats found') {
            'fatal', ('No audio was found at this link. It may have been removed. If other links fail ' +
                'too, update yt-dlp: winget upgrade yt-dlp.yt-dlp')
        } elseif ($errors -cmatch 'DRM') {
            'fatal', "This link is protected, so it can't be downloaded."
        } elseif ($errors -cmatch 'Unable to download webpage: HTTP Error (401|403|404|410)\b') {
            'expired?', "The page answered with HTTP $($Matches[1])."
        } else {
            'retry', "yt-dlp couldn't download this link."
        }
    if ($category -notin 'ok', 'stopped') {
        $message += " (yt-dlp exit code $ExitCode)"
    }
    [pscustomobject]@{ Category = $category; Message = $message }
}

# The files that are neither unfinished data nor yt-dlp's notes about it.
function Get-YtDlpFinishedFile {
    param([string]$PartialDir)

    foreach ($path in Get-PartialFile $PartialDir) {
        $name = [IO.Path]::GetFileName($path)
        if ($name -notmatch '\.(part|ytdl)\z|\.part-Frag') { $path }
    }
}

# Says so if the run that started at Offset saved video with sound instead of audio.
function Get-YtDlpNote {
    param([string]$LogFile, [long]$Offset, [string]$File)

    try {
        $text = Read-Aria2LogTail $LogFile $Offset
    } catch {
        Write-Warning "Couldn't read the log '$LogFile': $($_.Exception.Message)"
        return
    }
    $found = [regex]::Matches($text, '(?m)^haul-vcodec=([^\r\n]*)')
    if ($found.Count -eq 0) { return }
    $codec = $found[$found.Count - 1].Groups[1].Value
    if ($codec -ceq 'none') { return }
    # NA means yt-dlp doesn't know, so the extension has to tell.
    if ($codec -ceq 'NA' -and [IO.Path]::GetExtension($File) -notin '.mp4', '.webm', '.mkv', '.flv') { return }
    'Only video with sound was offered.'
}

function Invoke-YtDlpDownload {
    <#
    .SYNOPSIS
    Downloads one link into one partial folder with yt-dlp. Doesn't retry.

    .DESCRIPTION
    yt-dlp shows its progress in the console, and its errors are added to LogFile.
    Running again with the same partial folder resumes.
    yt-dlp is stopped if it writes nothing for StallSeconds, by default stallMinutes from the config.
    Returns ExitCode, Category, Message, File (only when Category is ok), Stalled and Note.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Options,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Number,
        [Parameter(Mandatory)][string]$PartialDir,
        [Parameter(Mandatory)][string]$LogFile,
        [ValidateRange(1, [double]::MaxValue)][double]$StallSeconds,
        # How often to look for progress. Only tests need another value.
        [ValidateRange(0.1, [double]::MaxValue)][double]$PollSeconds = 30
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $ytDlp = Find-YtDlp
    if (-not $PSBoundParameters.ContainsKey('StallSeconds')) {
        $StallSeconds = (Get-HaulConfig).stallMinutes * 60
    }
    $PartialDir = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($PartialDir)
    $LogFile = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($LogFile)
    $null = [IO.Directory]::CreateDirectory($PartialDir)

    # Only stderr is redirected, so yt-dlp writes its progress straight to the console.
    $info = [Diagnostics.ProcessStartInfo]::new($ytDlp)
    $info.UseShellExecute = $false
    # The output name is relative, because yt-dlp would expand a % in a folder path.
    $info.WorkingDirectory = $PartialDir
    $info.RedirectStandardError = $true
    $info.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $arguments = Get-YtDlpArguments -Options $Options -Url $Url -Number $Number -LogFile $LogFile
    foreach ($argument in $arguments) {
        $info.ArgumentList.Add($argument)
    }

    $logStart = [IO.File]::Exists($LogFile) ? [IO.FileInfo]::new($LogFile).Length : 0
    $previousEncoding = [Console]::OutputEncoding
    $process = $null
    $errorTask = $null
    $errorText = ''
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new()
        $process = [Diagnostics.Process]::Start($info)
        # Read from the start: a full pipe would block yt-dlp.
        $errorTask = $process.StandardError.ReadToEndAsync()
        $stalled = Wait-Aria2Process -Process $process -PartialDir $PartialDir `
            -StallSeconds $StallSeconds -PollSeconds $PollSeconds
        $exitCode = $process.ExitCode
    } finally {
        if ($process) {
            # Still running means Ctrl+C or an error. On Ctrl+C yt-dlp got it too, and needs
            # a moment to stop by itself.
            if (-not $process.HasExited -and -not $process.WaitForExit(15000)) {
                $process.Kill($true)
                $process.WaitForExit()
            }
            # In here, so the errors are kept even when the run is stopped.
            if ($errorTask) {
                try {
                    if ($errorTask.Wait(15000)) { $errorText = $errorTask.Result }
                    [IO.File]::AppendAllText($LogFile, $errorText, [Text.UTF8Encoding]::new($false))
                } catch {
                    # A log that can't be written mustn't turn a good download into a failed one.
                    Write-Warning "Couldn't write the log '$LogFile': $($_.Exception.Message)"
                }
            }
            $process.Dispose()
        }
        [Console]::OutputEncoding = $previousEncoding
    }

    # It may have finished just as it was being stopped. Then it isn't a stall.
    $stalled = $stalled -and $exitCode -ne 0
    $file = $null
    $note = $null
    if ($stalled) {
        $category = 'retry'
        $message = "The download stalled: nothing arrived for $StallSeconds seconds."
    } else {
        $result = Get-YtDlpResult -ExitCode $exitCode -ErrorText $errorText
        $category = $result.Category
        $message = $result.Message
    }
    if ($category -eq 'ok') {
        $files = @(Get-YtDlpFinishedFile $PartialDir)
        if ($files.Count -eq 1) {
            $file = $files[0]
            $note = Get-YtDlpNote $LogFile $logStart $file
        } elseif ($files.Count -eq 0) {
            $category = 'fatal'
            $message = 'The link gave no file. Haul needs one link per chapter, not a playlist.'
        } else {
            $category = 'fatal'
            $message = "yt-dlp succeeded, but the partial folder holds $($files.Count) files " +
                "instead of one: '$PartialDir'."
        }
    }

    [pscustomobject]@{
        ExitCode = $exitCode
        Category = $category
        Message  = $message
        File     = $file
        Stalled  = $stalled
        Note     = $note
    }
}
