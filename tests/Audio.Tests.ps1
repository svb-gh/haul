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

Describe 'Audio items and the queue' {
    BeforeEach {
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
        $data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:APPDATA = Join-Path $data 'Roaming'
        $env:LOCALAPPDATA = Join-Path $data 'Local'
        $destination = Join-Path $data 'files'
        Mock -ModuleName Haul Use-HaulKeepAwake { & $ScriptBlock }
        Mock -ModuleName Haul Invoke-HaulSound { }
        Mock -ModuleName Haul Invoke-Aria2Download { throw 'Unexpected aria2 call' }
        Mock -ModuleName Haul Invoke-YtDlpDownload { throw 'Unexpected yt-dlp call' }

        function New-AudioOptions([string[]]$Urls) {
            $options = New-HaulOptions -Config (Get-HaulConfig) -Bound @{ Out = $destination; Audio = $true }
            $options.Urls = $Urls
            $options
        }

        # A stopped chapter with partial data, as an earlier run would leave it.
        function New-StoppedChapter([string]$Number = '03') {
            $item = New-HaulItemState -Options (New-AudioOptions) -Url 'https://example.com/old' -Number $Number
            $item.Status = 'stopped'
            $null = [IO.Directory]::CreateDirectory($item.PartialDir)
            [IO.File]::WriteAllText((Join-Path $item.PartialDir "$Number - title.m4a.part"), 'old data')
            Save-HaulItemState $item
            $item
        }

        # Stands in for a successful yt-dlp run.
        function Set-YtDlpSuccess([string]$Note) {
            # The mock body reads script variables of this file, not this function's parameter.
            $script:ytDlpNote = $Note
            Mock -ModuleName Haul Invoke-YtDlpDownload {
                $file = Join-Path $PartialDir "$Number - title.m4a"
                [IO.File]::WriteAllText($file, 'audio')
                [pscustomobject]@{
                    ExitCode = 0; Category = 'ok'; Message = 'Downloaded.'; File = $file; Stalled = $false
                    Note = $script:ytDlpNote
                }
            }
        }
    }

    AfterEach {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
    }

    It 'loads and resumes a state file from 1.0.0, which has no audio properties' {
        $options = New-HaulOptions -Config (Get-HaulConfig) -Bound @{ Out = $destination }
        $item = New-HaulItemState -Options $options -Url 'https://example.com/file.bin'
        $item.Status = 'stopped'
        $item.PSObject.Properties.Remove('Number')
        $item.Options.PSObject.Properties.Remove('Audio')
        $item.Options.Defaults = $item.Options.Defaults | Select-Object * -ExcludeProperty Audio
        Save-HaulItemState $item
        $null = [IO.Directory]::CreateDirectory($item.PartialDir)

        $loaded = Get-HaulUnfinishedItems
        $loaded.Number | Should -BeNullOrEmpty
        $loaded.Options.Audio | Should -BeFalse
        $loaded.Options.Defaults.Audio | Should -BeFalse

        Mock -ModuleName Haul Invoke-Aria2Download {
            $file = Join-Path $PartialDir 'file.bin'
            [IO.File]::WriteAllText($file, 'data')
            [pscustomobject]@{ ExitCode = 0; Category = 'ok'; Message = 'Downloaded.'; File = $file; Stalled = $false }
        }
        $output = @(Invoke-HaulQueue -Items $loaded 6>&1 | ForEach-Object { [string]$_ })
        $output | Should -Contain '[1/1] file.bin'
        $output | Should -Contain 'done: 1, failed: 0, conflict: 0, stopped: 0'
        Join-Path $destination 'file.bin' | Should -Exist
    }

    It 'numbers <Count> links from <First> to <Last>' -ForEach @(
        @{ Count = 1; First = '01'; Last = '01' }
        @{ Count = 99; First = '01'; Last = '99' }
        @{ Count = 100; First = '001'; Last = '100' }
    ) {
        $numbers = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Haul Invoke-HaulItem {
            $numbers.Add($Number)
            [pscustomobject]@{ Status = 'done'; File = $null; Message = '' }
        }
        $urls = 1..$Count | ForEach-Object { "https://example.com/ch$_" }
        $output = @(Invoke-HaulQueue -Options (New-AudioOptions $urls) 6>&1 | ForEach-Object { [string]$_ })
        $numbers.Count | Should -Be $Count
        $numbers[0] | Should -BeExactly $First
        $numbers[-1] | Should -BeExactly $Last
        $output | Should -Contain "[1/$Count] $First - ch1"
    }

    It 'keeps the number when only the third chapter is resumed' {
        $item = New-StoppedChapter
        Set-YtDlpSuccess
        $output = @(Invoke-HaulQueue -Items (Get-HaulUnfinishedItems) 6>&1 | ForEach-Object { [string]$_ })
        $output | Should -Contain '[1/1] 03 - old'
        Join-Path $destination '03 - title.m4a' | Should -Exist
        Should -Invoke -ModuleName Haul Invoke-YtDlpDownload -Exactly -Times 1 -ParameterFilter {
            $Number -ceq '03' -and $null -eq $Options.Name -and $Url -ceq $item.Url
        }
    }

    It 'saves the chapters after a stopped one, and finishes them under their numbers' {
        Set-YtDlpSuccess
        Mock -ModuleName Haul Invoke-YtDlpDownload -ParameterFilter { $Url -like '*/ch2' } {
            [pscustomobject]@{
                ExitCode = 1; Category = 'stopped'; Message = 'Stopped.'; File = $null; Stalled = $false; Note = $null
            }
        }
        $urls = 1..4 | ForEach-Object { "https://example.com/ch$_" }
        $output = @(Invoke-HaulQueue -Options (New-AudioOptions $urls))
        $output | Should -Contain 'done: 1, failed: 0, conflict: 0, stopped: 1'
        $output | Should -Contain 'Not started, but saved with their numbers: 2'

        $items = @(Get-HaulUnfinishedItems)
        $items.Number | Should -BeExactly '02', '03', '04'
        $items.Url | Should -BeExactly $urls[1..3]
        $items.Status | Should -BeExactly 'stopped', 'stopped', 'stopped'

        Mock -ModuleName Haul Write-Warning { }
        Mock -ModuleName Haul Invoke-YtDlpDownload -ParameterFilter { $Url -like '*/ch2' } {
            $file = Join-Path $PartialDir "$Number - title.m4a"
            [IO.File]::WriteAllText($file, 'audio')
            [pscustomobject]@{
                ExitCode = 0; Category = 'ok'; Message = 'Downloaded.'; File = $file; Stalled = $false; Note = $null
            }
        }
        $output = @(Invoke-HaulQueue -Items $items)
        $output | Should -Contain 'done: 3, failed: 0, conflict: 0, stopped: 0'
        Should -Invoke -ModuleName Haul Write-Warning -Exactly -Times 0
        Join-Path $destination '02 - title.m4a' | Should -Exist
        Join-Path $destination '03 - title.m4a' | Should -Exist
        Join-Path $destination '04 - title.m4a' | Should -Exist
        @(Get-HaulUnfinishedItems).Count | Should -Be 0
    }

    It "doesn't save links that weren't started without audio" {
        Mock -ModuleName Haul Invoke-HaulItem { throw [OperationCanceledException]::new('Interrupted.') }
        $options = New-AudioOptions 'https://example.com/a', 'https://example.com/b'
        $options.Audio = $false
        $output = @(Invoke-HaulQueue -Options $options)
        $output -join "`n" | Should -Not -Match 'Not started'
        @(Get-HaulUnfinishedItems).Count | Should -Be 0
    }

    It 'shows the note as the message of a finished chapter' {
        Set-YtDlpSuccess -Note 'Only video with sound was offered.'
        $output = @(Invoke-HaulQueue -Options (New-AudioOptions 'https://example.com/ch1'))
        $output -join "`n" | Should -Match '01 - title\.m4a\s+done\s+.*Only video with sound was offered\.'
    }

    It 'names yt-dlp in the logs of a failed chapter' {
        Mock -ModuleName Haul Invoke-YtDlpDownload {
            [pscustomobject]@{
                ExitCode = 1; Category = 'fatal'; Message = 'No luck.'; File = $null; Stalled = $false; Note = $null
            }
        }
        $output = @(Invoke-HaulQueue -Options (New-AudioOptions 'https://example.com/ch1'))
        $output -join "`n" | Should -Match '01 - ch1\s+failed\s+.*No luck\.'
        $log = @($output -like '  `[1`] yt-dlp log: *')
        $log.Count | Should -Be 1
        $item = Get-HaulUnfinishedItems
        $item.Number | Should -BeExactly '01'
        Get-Content -LiteralPath $item.HaulLog -Raw | Should -Match 'yt-dlp exit code 1\. No luck\.'
    }

    It 'keeps the partial data when resumed with the same link' {
        $item = New-StoppedChapter
        Mock -ModuleName Haul Invoke-YtDlpDownload {
            [IO.Directory]::GetFiles($PartialDir).Count | Should -Be 1
            [pscustomobject]@{
                ExitCode = 1; Category = 'fatal'; Message = 'No luck.'; File = $null; Stalled = $false; Note = $null
            }
        }
        (Invoke-HaulItem -ExistingItem $item).Message | Should -BeExactly 'No luck.'
    }

    It 'starts the chapter over with a new link' {
        $item = New-StoppedChapter
        [IO.File]::WriteAllText((Join-Path $item.PartialDir '03 - title.m4a.ytdl'), 'state')
        Mock -ModuleName Haul Invoke-YtDlpDownload {
            [IO.Directory]::GetFiles($PartialDir).Count | Should -Be 0
            [pscustomobject]@{
                ExitCode = 1; Category = 'fatal'; Message = 'No luck.'; File = $null; Stalled = $false; Note = $null
            }
        }
        (Invoke-HaulItem -ExistingItem $item -NewUrl 'https://example.com/new').Message | Should -BeExactly 'No luck.'
        (Get-HaulItemState $item.Id).Url | Should -BeExactly 'https://example.com/new'
    }

    It 'keeps a finished file, even with a new link' {
        $item = New-StoppedChapter
        $item.File = Join-Path $item.PartialDir '03 - title.m4a'
        [IO.File]::WriteAllText($item.File, 'finished')
        $result = Invoke-HaulItem -ExistingItem $item -NewUrl 'https://example.com/new'
        $result.Status | Should -BeExactly 'done'
        $result.Note | Should -BeNullOrEmpty
        Get-Content -LiteralPath (Join-Path $destination '03 - title.m4a') | Should -BeExactly 'finished'
    }

    It "doesn't delete outside the item's own folder" {
        $item = New-StoppedChapter
        $elsewhere = (New-Item -ItemType Directory (Join-Path $data 'elsewhere')).FullName
        [IO.File]::WriteAllText((Join-Path $elsewhere 'precious.txt'), 'x')
        $item.PartialDir = $elsewhere
        $result = Invoke-HaulItem -ExistingItem $item -NewUrl 'https://example.com/new'
        $result.Status | Should -BeExactly 'failed'
        $result.Message | Should -BeLike '*outside the expected partial folder*'
        Join-Path $elsewhere 'precious.txt' | Should -Exist
        (Get-HaulItemState $item.Id).Url | Should -BeExactly 'https://example.com/old'
    }
}

Describe 'haul --audio with the test server' -Skip:$noServer {
    BeforeAll {
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
        $env:APPDATA = Join-Path $TestDrive 'Roaming'
        $env:LOCALAPPDATA = Join-Path $TestDrive 'Local'
        # One attempt, so a failure doesn't wait for a retry.
        $null = New-Item -ItemType Directory (Join-Path $env:APPDATA 'Haul')
        Set-Content -LiteralPath (Join-Path $env:APPDATA 'Haul\config.json') '{ "retry": { "attempts": 1 } }'

        $root = (New-Item -ItemType Directory (Join-Path $TestDrive 'served')).FullName
        $null = New-Item -ItemType Directory (Join-Path $root 'new')
        $firstHash = New-AudioFile (Join-Path $root 'First chapter.m4a')
        $secondHash = New-AudioFile (Join-Path $root 'Drugi rozdział.m4a')
        $null = New-AudioFile (Join-Path $root 'big.m4a') -SizeMB 4
        # The same title as the old file, so only starting over gives the right content.
        $newHash = New-AudioFile (Join-Path $root 'new\big.m4a') -SizeMB 4
        $server = Start-TestServer -Root $root
    }

    AfterAll {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
        if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
    }

    BeforeEach {
        Mock -ModuleName Haul Invoke-HaulSound { }
        $destination = Join-Path $TestDrive "100% [zażółć] %(id)s $([guid]::NewGuid().ToString('N'))"
    }

    It 'saves two links as numbered files with the right content' {
        $output = Invoke-Haul "$($server.BaseUrl)/First%20chapter.m4a" `
            "$($server.BaseUrl)/Drugi%20rozdzia%C5%82.m4a" --audio -o $destination
        $output | Should -Contain 'done: 2, failed: 0, conflict: 0, stopped: 0'
        $first = Join-Path $destination '01 - First chapter.m4a'
        $second = Join-Path $destination '02 - Drugi rozdział.m4a'
        (Get-FileHash -LiteralPath $first).Hash | Should -BeExactly $firstHash
        (Get-FileHash -LiteralPath $second).Hash | Should -BeExactly $secondHash
        # The partial folders are gone.
        @(Get-ChildItem -LiteralPath (Join-Path $destination '.haul') -Force).Count | Should -Be 0
    }

    It 'replaces the partial data when a chapter gets a new link' {
        $output = Invoke-Haul "$($server.BaseUrl)/big.m4a?drop_after=100000" -a -o $destination
        $output | Should -Contain 'done: 0, failed: 1, conflict: 0, stopped: 0'
        $item = Get-HaulUnfinishedItems | Where-Object Destination -CEQ $destination
        Test-Path -LiteralPath (Join-Path $item.PartialDir '01 - big.m4a.part') | Should -BeTrue

        $result = Invoke-HaulItem -ExistingItem $item -NewUrl "$($server.BaseUrl)/new/big.m4a"
        $result.Status | Should -BeExactly 'done'
        (Get-FileHash -LiteralPath (Join-Path $destination '01 - big.m4a')).Hash | Should -BeExactly $newHash
        Test-Path -LiteralPath $item.PartialDir | Should -BeFalse
    }
}
