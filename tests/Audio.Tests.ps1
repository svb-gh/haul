#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $noYtDlp = -not (Get-Command yt-dlp -CommandType Application -ErrorAction Ignore)
    $noServer = $noYtDlp -or -not (Find-TestPython)
    if ($noServer) {
        Write-Warning 'Skipping yt-dlp integration tests: they need yt-dlp and Python 3.'
    }
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force

    function Get-TestOptions([hashtable]$Bound = @{}) {
        $config = [pscustomobject]@{ downloadDir = 'C:\data'; connections = 1; disableIpv6 = $false; userAgent = $null }
        New-HaulOptions -Config $config -Bound $Bound
    }

    function Get-TestArguments([hashtable]$Bound = @{}, [string]$LogFile = 'C:\data\yt-dlp.txt') {
        Get-YtDlpArguments -Options (Get-TestOptions $Bound) -Url 'https://example.com/ch1' -Number '01' `
            -LogFile $LogFile
    }

    # Random bytes that can't look like a web page to yt-dlp: it reads the start of an unknown file.
    function New-AudioFile([string]$Path, [int]$SizeMB = 1) {
        $null = New-TestFile -Path $Path -SizeMB $SizeMB
        $stream = [IO.File]::OpenWrite($Path)
        try { $stream.WriteByte(0) } finally { $stream.Dispose() }
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    }
}

Describe 'Find-YtDlp' {
    It 'says how to install yt-dlp when it is missing' {
        Mock -ModuleName Haul Get-Command { }
        { Find-YtDlp } | Should -Throw 'yt-dlp not found. Install it: winget install yt-dlp.yt-dlp'
    }
}

Describe 'Get-YtDlpArguments' {
    It 'returns exactly the fixed options and the link when nothing optional is set' {
        Get-TestArguments | Should -BeExactly @(
            '--ignore-config', '--no-cache-dir', '--encoding', 'utf-8', '--downloader', 'native'
            '--no-playlist', '--match-filters', '!playlist_id', '--fixup', 'never', '--retries', '3'
            '--fragment-retries', '3', '--abort-on-unavailable-fragments', '--socket-timeout', '60'
            '--format', 'bestaudio/best'
            '--print-to-file', 'after_move:haul-vcodec=%(vcodec)s', 'C:\data\yt-dlp.txt'
            '--output', '01 - %(title).150B.%(ext)s', '--', 'https://example.com/ch1'
        )
    }

    It 'adds <Name>' -ForEach @(
        @{ Name = 'IPv4 only'; Bound = @{ DisableIpv6 = $true }; Expected = , '--force-ipv4' }
        @{ Name = 'a user agent'; Bound = @{ UserAgent = 'test agent' }; Expected = '--user-agent', 'test agent' }
        @{
            Name = 'a referer'; Bound = @{ Referer = 'https://example.com/' }
            Expected = '--add-headers', 'Referer:https://example.com/'
        }
        @{
            Name = 'every header'; Bound = @{ Headers = [string[]]@('A: 1', 'Cookie: a=b') }
            Expected = '--add-headers', 'A: 1', '--add-headers', 'Cookie: a=b'
        }
    ) {
        $plain = @(Get-TestArguments)
        $arguments = @(Get-TestArguments $Bound)
        $arguments.Count | Should -Be ($plain.Count + @($Expected).Count)
        $start = [array]::IndexOf($arguments, @($Expected)[0])
        $arguments[$start..($start + @($Expected).Count - 1)] | Should -BeExactly $Expected
        $arguments[-2, -1] | Should -BeExactly '--', 'https://example.com/ch1'
    }

    It 'doubles every % in the log path' {
        $arguments = @(Get-TestArguments -LogFile 'C:\100% sure\%(id)s.txt')
        $arguments[[array]::IndexOf($arguments, '--print-to-file') + 2] |
            Should -BeExactly 'C:\100%% sure\%%(id)s.txt'
    }
}

Describe 'Get-YtDlpResult' {
    It 'gives <Category> for <Name>' -ForEach @(
        @{ Name = 'success'; Exit = 0; Text = 'ERROR: DRM'; Category = 'ok'; Message = 'Downloaded.' }
        @{
            Name = 'Ctrl+C'; Exit = 1; Text = "`nERROR: Interrupted by user"; Category = 'stopped'
            Message = 'The download was stopped.'
        }
        @{
            Name = 'a bad option'; Exit = 2; Text = 'yt-dlp: error: no such option'; Category = 'fatal'
            Message = "yt-dlp didn't accept Haul's options. Try updating it: winget upgrade yt-dlp.yt-dlp " +
                '(yt-dlp exit code 2)'
        }
        @{
            Name = 'a full disk'; Exit = 1; Text = 'ERROR: unable to write data: [Errno 28] No space left on device'
            Category = 'fatal'; Message = 'There is not enough disk space. (yt-dlp exit code 1)'
        }
        @{
            Name = 'an unsupported link'; Exit = 1; Text = 'ERROR: Unsupported URL: https://example.com/page'
            Category = 'fatal'; Message = "yt-dlp can't download from this link. (yt-dlp exit code 1)"
        }
        @{
            Name = 'an invalid link'; Exit = 1
            Text = "ERROR: [generic] 'https://example.com:x' is not a valid URL"
            Category = 'fatal'; Message = "yt-dlp can't download from this link. (yt-dlp exit code 1)"
        }
        @{
            Name = 'no audio'; Exit = 1; Text = 'ERROR: [site] abc: No video formats found!'; Category = 'fatal'
            Message = 'No audio was found at this link. It may have been removed. If other links fail too, ' +
                'update yt-dlp: winget upgrade yt-dlp.yt-dlp (yt-dlp exit code 1)'
        }
        @{
            Name = 'DRM'; Exit = 1; Text = 'ERROR: [site] abc: This video is DRM protected'; Category = 'fatal'
            Message = "This link is protected, so it can't be downloaded. (yt-dlp exit code 1)"
        }
        @{
            Name = 'HTTP 401'; Exit = 1; Text = 'ERROR: [generic] a: Unable to download webpage: HTTP Error 401: x'
            Category = 'expired?'; Message = 'The page answered with HTTP 401. (yt-dlp exit code 1)'
        }
        @{
            Name = 'HTTP 403'; Exit = 1; Text = 'ERROR: [generic] a: Unable to download webpage: HTTP Error 403: x'
            Category = 'expired?'; Message = 'The page answered with HTTP 403. (yt-dlp exit code 1)'
        }
        @{
            Name = 'HTTP 404'; Exit = 1; Text = 'ERROR: [generic] a: Unable to download webpage: HTTP Error 404: x'
            Category = 'expired?'; Message = 'The page answered with HTTP 404. (yt-dlp exit code 1)'
        }
        @{
            Name = 'HTTP 410'; Exit = 1; Text = 'ERROR: [generic] a: Unable to download webpage: HTTP Error 410: x'
            Category = 'expired?'; Message = 'The page answered with HTTP 410. (yt-dlp exit code 1)'
        }
        @{
            Name = 'HTTP 500'; Exit = 1; Text = 'ERROR: [generic] a: Unable to download webpage: HTTP Error 500: x'
            Category = 'retry'; Message = "yt-dlp couldn't download this link. (yt-dlp exit code 1)"
        }
        @{
            Name = 'words outside ERROR lines'; Exit = 1
            Text = "WARNING: DRM, Unsupported URL`nERROR: `n[download] Got error: No space left on device"
            Category = 'retry'; Message = "yt-dlp couldn't download this link. (yt-dlp exit code 1)"
        }
        @{
            Name = 'no output'; Exit = -1; Text = ''; Category = 'retry'
            Message = "yt-dlp couldn't download this link. (yt-dlp exit code -1)"
        }
    ) {
        $result = Get-YtDlpResult -ExitCode $Exit -ErrorText $Text
        $result.Category | Should -BeExactly $Category
        $result.Message | Should -BeExactly $Message
    }

    It 'checks from the top of the table: <Category> wins' -ForEach @(
        @{ Category = 'stopped'; Exit = 2; Text = "ERROR: No space left on device`r`nERROR: Interrupted by user" }
        @{ Category = 'fatal'; Exit = 1; Text = "ERROR: Unable to download webpage: HTTP Error 404`nERROR: DRM" }
    ) {
        (Get-YtDlpResult -ExitCode $Exit -ErrorText $Text).Category | Should -BeExactly $Category
    }

    It "doesn't let <Name> decide the category" -ForEach @(
        @{ Name = 'a link'; Text = 'ERROR: unable to download https://example.com/DRM?token=secret: timed out' }
        @{
            Name = 'an ID taken from the link'
            Text = 'ERROR: [generic] DRM: Unable to download webpage: HTTP Error 500: Internal Server Error'
        }
    ) {
        $result = Get-YtDlpResult -ExitCode 1 -ErrorText $Text
        $result.Category | Should -BeExactly 'retry'
        $result.Message | Should -Not -Match 'example\.com|secret|DRM'
    }

    It 'never repeats the link or the text from yt-dlp in a message' {
        $errors = 'Interrupted by user', 'No space left on device', 'Unsupported URL', 'No video formats found',
            'DRM', 'Unable to download webpage: HTTP Error 403', 'something else'
        foreach ($exit in 1, 2) {
            foreach ($text in $errors) {
                $result = Get-YtDlpResult -ExitCode $exit `
                    -ErrorText "ERROR: [site] title: $text private-title https://example.com/a?token=secret"
                $result.Message | Should -Not -Match 'example\.com|secret|private-title'
            }
        }
    }
}

Describe 'Get-YtDlpNote' {
    It 'says <Expected> for vcodec <Codec> and <File>' -ForEach @(
        @{ Codec = 'none'; File = 'a.mp4'; Expected = $false }
        @{ Codec = 'NA'; File = 'a.m4a'; Expected = $false }
        @{ Codec = 'NA'; File = 'a.mp4'; Expected = $true }
        @{ Codec = 'NA'; File = 'a.WEBM'; Expected = $true }
        @{ Codec = 'NA'; File = 'a.mkv'; Expected = $true }
        @{ Codec = 'NA'; File = 'a.flv'; Expected = $true }
        @{ Codec = 'avc1.4d401f'; File = 'a.m4a'; Expected = $true }
    ) {
        $log = Join-Path $TestDrive 'note.txt'
        [IO.File]::WriteAllText($log, "haul-vcodec=$Codec`r`nERROR: later text`r`n")
        $note = InModuleScope Haul -Parameters @{ Log = $log; File = $File } { Get-YtDlpNote $Log 0 $File }
        $note | Should -BeExactly ($Expected ? 'Only video with sound was offered.' : $null)
    }

    It "doesn't read a line from an earlier run" {
        $log = Join-Path $TestDrive 'earlier.txt'
        [IO.File]::WriteAllText($log, "haul-vcodec=h264`r`n")
        $offset = [IO.FileInfo]::new($log).Length
        InModuleScope Haul -Parameters @{ Log = $log; Offset = $offset } {
            Get-YtDlpNote $Log $Offset 'a.mp4' | Should -BeNullOrEmpty
        }
    }
}

Describe 'Invoke-YtDlpDownload' -Skip:$noServer {
    BeforeAll {
        $root = (New-Item -ItemType Directory (Join-Path $TestDrive 'served')).FullName
        $hashes = @{}
        foreach ($name in 'rozdział.m4a', 'video.mp4', 'big.m4a', 'new.m4a') {
            $hashes[$name] = New-AudioFile (Join-Path $root $name) -SizeMB ($name -eq 'big.m4a' ? 4 : 1)
        }
        $server = Start-TestServer -Root $root
        [IO.File]::WriteAllText((Join-Path $root 'feed.rss'), @"
<?xml version="1.0"?>
<rss version="2.0"><channel><title>Two chapters</title>
<item><title>one</title><link>$($server.BaseUrl)/rozdzia%C5%82.m4a</link></item>
<item><title>two</title><link>$($server.BaseUrl)/video.mp4</link></item>
</channel></rss>
"@)

        # A new partial folder and log for each use. The space, brackets, % and letters are deliberate.
        function New-Run {
            $id = [guid]::NewGuid().ToString('N')
            $base = Join-Path $TestDrive "100% [zażółć] %(id)s $id"
            $null = New-Item -ItemType Directory $base
            @{ PartialDir = Join-Path $base 'part'; LogFile = Join-Path $base 'log %(title)s.txt' }
        }

        function Invoke-TestDownload($Run, [string]$Path, [hashtable]$Extra = @{}) {
            if (-not $Extra.ContainsKey('StallSeconds')) { $Extra.StallSeconds = 60 }
            Invoke-YtDlpDownload -Options (Get-TestOptions) -Url ($server.BaseUrl + $Path) -Number '07' @Run @Extra
        }

        function Get-Sha([string]$File) { (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash }
    }

    AfterAll {
        if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
    }

    It 'saves the file under its number and title, without a note for audio' {
        $run = New-Run
        $result = Invoke-TestDownload $run '/rozdzia%C5%82.m4a'
        $result.Category | Should -BeExactly 'ok'
        $result.ExitCode | Should -Be 0
        $result.File | Should -BeExactly (Join-Path $run.PartialDir '07 - rozdział.m4a')
        Get-Sha $result.File | Should -BeExactly $hashes['rozdział.m4a']
        $result.Note | Should -BeNullOrEmpty
        Get-Content -LiteralPath $run.LogFile | Should -Contain 'haul-vcodec=NA'
    }

    It 'sends the referer, the headers and the user agent' {
        $run = New-Run
        $options = Get-TestOptions @{
            Referer = 'https://example.com/'; Headers = [string[]]'Cookie: a=b'; UserAgent = 'test agent'
        }
        $url = "$($server.BaseUrl)/video.mp4?need_referer=https%3A%2F%2Fexample.com%2F&need_cookie=a%3Db"
        $result = Invoke-YtDlpDownload -Options $options -Url $url -Number '01' @run -StallSeconds 60
        $result.Category | Should -BeExactly 'ok'
    }

    It 'notes a file that is video with sound' {
        $result = Invoke-TestDownload (New-Run) '/video.mp4'
        $result.Category | Should -BeExactly 'ok'
        $result.Note | Should -BeExactly 'Only video with sound was offered.'
    }

    It 'keeps a .part file after a dropped connection, and resumes it' {
        $run = New-Run
        # Small enough that yt-dlp's own retries don't finish the file.
        $first = Invoke-TestDownload $run '/big.m4a?drop_after=100000'
        $first.Category | Should -BeExactly 'retry'
        $first.File | Should -BeNullOrEmpty
        $part = Join-Path $run.PartialDir '07 - big.m4a.part'
        [IO.FileInfo]::new($part).Length | Should -BeGreaterThan 0
        Get-Content -LiteralPath $run.LogFile -Raw | Should -Match 'ERROR:'

        $second = Invoke-TestDownload $run '/big.m4a'
        $second.Category | Should -BeExactly 'ok'
        Get-Sha $second.File | Should -BeExactly $hashes['big.m4a']
    }

    It 'gives expired? for a 404' {
        $result = Invoke-TestDownload (New-Run) '/video.mp4?status=404'
        $result.Category | Should -BeExactly 'expired?'
        $result.Message | Should -BeExactly 'The page answered with HTTP 404. (yt-dlp exit code 1)'
    }

    It 'gives fatal for a web page' {
        $result = Invoke-TestDownload (New-Run) '/video.mp4?html=1'
        $result.Category | Should -BeExactly 'fatal'
        $result.Message | Should -BeExactly "yt-dlp can't download from this link. (yt-dlp exit code 1)"
    }

    It 'refuses a playlist' {
        $result = Invoke-TestDownload (New-Run) '/feed.rss'
        $result.ExitCode | Should -Be 0
        $result.Category | Should -BeExactly 'fatal'
        $result.Message | Should -BeExactly 'The link gave no file. Haul needs one link per chapter, not a playlist.'
    }

    It 'refuses a partial folder with more than one finished file' {
        $run = New-Run
        $null = New-Item -ItemType Directory $run.PartialDir
        [IO.File]::WriteAllText((Join-Path $run.PartialDir 'other.m4a'), 'x')
        $result = Invoke-TestDownload $run '/video.mp4'
        $result.Category | Should -BeExactly 'fatal'
        $result.Message | Should -BeLike 'yt-dlp succeeded, but the partial folder holds 2 files*'
    }

    It 'stops yt-dlp when nothing arrives anymore' {
        $run = New-Run
        $result = Invoke-TestDownload $run '/big.m4a?stall_after=200000' @{ StallSeconds = 8; PollSeconds = 1 }
        $result.Stalled | Should -BeTrue
        $result.Category | Should -BeExactly 'retry'
        $result.Message | Should -BeExactly 'The download stalled: nothing arrived for 8 seconds.'
    }
}
