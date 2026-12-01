#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $noAria2 = -not (Get-Command aria2c -CommandType Application -ErrorAction Ignore)
    $noServer = $noAria2 -or -not (Find-TestPython)
    if ($noServer) {
        Write-Warning 'Skipping aria2 integration tests: they need aria2c and Python 3.'
    }
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force

    function Get-TestOptions([hashtable]$Bound = @{}) {
        $config = [pscustomobject]@{ downloadDir = 'C:\data'; connections = 1; disableIpv6 = $false; userAgent = $null }
        New-HaulOptions -Config $config -Bound $Bound
    }

    function Get-TestArguments([hashtable]$Bound = @{}, [string]$Url = 'https://example.com/file.bin') {
        Get-Aria2Arguments -Options (Get-TestOptions $Bound) -Url $Url -PartialDir 'C:\data\part' `
            -LogFile 'C:\data\aria2.txt'
    }
}

Describe 'Find-Aria2' {
    It 'says how to install aria2 when it is missing' {
        Mock -ModuleName Haul Get-Command { }
        { Find-Aria2 } | Should -Throw 'aria2 not found. Install it: winget install aria2.aria2'
    }
}

Describe 'Get-Aria2Arguments' {
    It 'returns exactly the fixed options and the link when nothing optional is set' {
        Get-TestArguments | Should -BeExactly @(
            '--dir=C:\data\part', '--continue=true', '--auto-file-renaming=false', '--allow-overwrite=false'
            '--file-allocation=none', '--follow-torrent=false', '--follow-metalink=false', '--enable-rpc=false'
            '--max-connection-per-server=1', '--split=1', '--max-tries=3', '--retry-wait=5'
            '--connect-timeout=30', '--timeout=60', '--content-disposition-default-utf8=true'
            '--log=C:\data\aria2.txt', '--log-level=notice', '--console-log-level=warn'
            'https://example.com/file.bin'
        )
    }

    It 'uses Connections for both connection options' {
        $arguments = Get-TestArguments @{ Connections = 7 }
        $arguments | Should -Contain '--max-connection-per-server=7'
        $arguments | Should -Contain '--split=7'
    }

    It 'adds <Expected> only when <Key> is set' -ForEach @(
        @{ Key = 'Referer'; Value = 'https://example.com/page'; Expected = '--referer=https://example.com/page' }
        @{ Key = 'UserAgent'; Value = 'Some Agent/1.0'; Expected = '--user-agent=Some Agent/1.0' }
        @{ Key = 'DisableIpv6'; Value = $true; Expected = '--disable-ipv6=true' }
        @{ Key = 'Name'; Value = 'my file.bin'; Expected = '--out=my file.bin' }
        @{ Key = 'Headers'; Value = [string[]]'Cookie: a=b'; Expected = '--header=Cookie: a=b' }
    ) {
        $option = ($Expected -split '=')[0] + '=*'
        @(Get-TestArguments) -like $option | Should -BeNullOrEmpty
        $arguments = Get-TestArguments @{ $Key = $Value }
        @($arguments -like $option) | Should -BeExactly $Expected
        $arguments[-1] | Should -BeExactly 'https://example.com/file.bin'
    }

    It 'gives every header its own element, in order' {
        $arguments = Get-TestArguments @{ Headers = [string[]]('Cookie: a=b; c=d', 'X-Two: x, "y"') }
        @($arguments -like '--header=*') |
            Should -BeExactly '--header=Cookie: a=b; c=d', '--header=X-Two: x, "y"'
    }

    It 'passes a link with &, %, quotes and spaces as one unchanged element, last' {
        $url = 'https://example.com/get?a=1&b=%20x%&c=''q''&d="r s"&e=$(f)!^'
        $arguments = Get-TestArguments -Url $url
        $arguments[-1] | Should -BeExactly $url
        @($arguments -like '*example.com/get*').Count | Should -Be 1
    }

    It 'uses only option names that the installed aria2 knows' -Skip:$noAria2 {
        $help = (& (Find-Aria2) '--help=#all') -join "`n"
        $all = Get-TestArguments @{
            Referer = 'r'; UserAgent = 'u'; DisableIpv6 = $true; Name = 'n'; Headers = [string[]]'A: b'
        }
        foreach ($name in @($all -like '--*' | ForEach-Object { ($_ -split '=')[0] })) {
            $help | Should -Match "(?m)^ (-\w, )?$name(?![\w-])"
        }
    }
}

Describe 'Get-Aria2Category' {
    It 'maps exit code <Code> to <Expected>' -ForEach @(
        @(
            @{ Expected = 'ok'; Codes = @(0) }
            @{ Expected = 'stopped'; Codes = @(7) }
            @{ Expected = 'retry'; Codes = 1, 2, 5, 6, 19, 22, 23, 29 }
            @{ Expected = 'expired?'; Codes = 3, 24 }
            @{ Expected = 'fatal'; Codes = 8, 9, 10, 13, 14, 15, 16, 17, 18, 28, 32, 4, 11, 99, -1 }
        ) | ForEach-Object { foreach ($code in $_.Codes) { @{ Code = $code; Expected = $_.Expected } } }
    ) {
        Get-Aria2Category $Code | Should -BeExactly $Expected
    }

    It 'treats exit code 22 with HTTP <_> as an expired link' -ForEach 401, 403, 404, 410 {
        Get-Aria2Category 22 -HttpStatus $_ | Should -BeExactly 'expired?'
    }

    It 'retries exit code 22 with HTTP <_>' -ForEach 0, 400, 416, 429, 500 {
        Get-Aria2Category 22 -HttpStatus $_ | Should -BeExactly 'retry'
    }

    It 'ignores the HTTP status for other exit codes' {
        Get-Aria2Category 8 -HttpStatus 403 | Should -BeExactly 'fatal'
    }
}

Describe 'Get-Aria2HttpStatus' {
    BeforeAll {
        $line = 'errorCode=22 The response status is not successful. status='
    }

    It 'reads only what was added after the offset, and takes the last status' {
        $log = Join-Path $TestDrive 'status.txt'
        [IO.File]::WriteAllText($log, "${line}403`n")
        $offset = [IO.FileInfo]::new($log).Length
        InModuleScope Haul -Parameters @{ Log = $log; Offset = $offset } {
            Get-Aria2HttpStatus $Log $Offset | Should -Be 0
        }
        [IO.File]::AppendAllText($log, "${line}500`n${line}429`n")
        InModuleScope Haul -Parameters @{ Log = $log; Offset = $offset } {
            Get-Aria2HttpStatus $Log $Offset | Should -Be 429
        }
    }

    It "doesn't take a status from a link" {
        $log = Join-Path $TestDrive 'link.txt'
        [IO.File]::WriteAllText($log, "URI=https://example.com/a?status=403`n")
        InModuleScope Haul -Parameters @{ Log = $log } { Get-Aria2HttpStatus $Log 0 | Should -Be 0 }
    }
}

Describe 'Get-PartialSignature' {
    It 'changes on a write that leaves the size unchanged, and not otherwise' {
        $dir = Join-Path $TestDrive 'signature'
        $null = New-Item -ItemType Directory $dir
        $stream = [IO.FileStream]::new((Join-Path $dir 'file.bin'), 'Create', 'Write', 'ReadWrite', 1)
        try {
            # As when the end of the file is written while earlier parts are still arriving.
            $stream.SetLength(1MB)
            $first = InModuleScope Haul -Parameters @{ Dir = $dir } { Get-PartialSignature $Dir }
            Start-Sleep -Milliseconds 100
            InModuleScope Haul -Parameters @{ Dir = $dir } { Get-PartialSignature $Dir } |
                Should -BeExactly $first
            $stream.Position = 100
            $stream.WriteByte(1)
            InModuleScope Haul -Parameters @{ Dir = $dir } { Get-PartialSignature $Dir } |
                Should -Not -BeExactly $first
        } finally {
            $stream.Dispose()
        }
    }

    It "ignores aria2's control files" {
        $dir = Join-Path $TestDrive 'control'
        $null = New-Item -ItemType Directory $dir
        InModuleScope Haul -Parameters @{ Dir = $dir } {
            $first = Get-PartialSignature $Dir
            Set-Content -LiteralPath (Join-Path $Dir 'file.bin.aria2') 'progress'
            Get-PartialSignature $Dir | Should -BeExactly $first
        }
    }
}

Describe 'Invoke-Aria2Download' -Skip:$noServer {
    BeforeAll {
        $root = Join-Path $TestDrive 'served'
        $null = New-Item -ItemType Directory $root
        $hashes = @{}
        # aria2 only splits a file into several parts from 40 MB up.
        foreach ($size in 1, 4, 8, 64) {
            $hashes[$size] = New-TestFile -Path (Join-Path $root "$size.bin") -SizeMB $size
        }
        $serverLog = Join-Path $TestDrive 'server.txt'
        $server = Start-TestServer -Root $root -LogFile $serverLog

        # A new partial folder and log for each use. The space and brackets are deliberate.
        function New-Run {
            $id = [guid]::NewGuid().ToString('N')
            @{ PartialDir = Join-Path $TestDrive "part [$id]"; LogFile = Join-Path $TestDrive "$id.txt" }
        }

        function Invoke-TestDownload($Run, [string]$Path, [hashtable]$Bound = @{}, [hashtable]$Extra = @{}) {
            if (-not $Extra.ContainsKey('StallSeconds')) { $Extra.StallSeconds = 30 }
            Invoke-Aria2Download -Options (Get-TestOptions $Bound) -Url ($server.BaseUrl + $Path) @Run @Extra
        }

        function Get-Sha([string]$File) { (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash }

        function Get-ServerLog { @(Get-Content -LiteralPath $serverLog) }

        # Starts aria2, waits for the file to reach MinLength and kills it. aria2 saves progress
        # only every 60 s by default, so this run saves every second to leave real progress behind.
        function Stop-Halfway($Run, [string]$Path, [int]$Connections, [long]$MinLength) {
            $null = New-Item -ItemType Directory $Run.PartialDir
            $arguments = @(Get-Aria2Arguments -Options (Get-TestOptions @{ Connections = $Connections }) `
                    -Url ($server.BaseUrl + $Path) @Run)
            $info = [Diagnostics.ProcessStartInfo]::new((Find-Aria2))
            foreach ($argument in @('--auto-save-interval=1') + $arguments) { $info.ArgumentList.Add($argument) }
            $info.UseShellExecute = $false
            $info.RedirectStandardOutput = $true
            $process = [Diagnostics.Process]::Start($info)
            try {
                $null = $process.StandardOutput.ReadToEndAsync()
                $file = Join-Path $Run.PartialDir ($Path -replace '^/|\?.*$')
                $clock = [Diagnostics.Stopwatch]::StartNew()
                while (-not [IO.File]::Exists($file) -or [IO.FileInfo]::new($file).Length -lt $MinLength) {
                    if ($process.HasExited -or $clock.Elapsed.TotalSeconds -gt 30) {
                        throw 'aria2 did not get halfway.'
                    }
                    Start-Sleep -Milliseconds 100
                }
                Start-Sleep -Milliseconds 1500
                if ($process.HasExited) { throw 'aria2 finished before it could be killed.' }
            } finally {
                if (-not $process.HasExited) { $process.Kill($true) }
                $process.WaitForExit()
                $process.Dispose()
            }
            $file
        }
    }

    AfterAll {
        if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
    }

    It 'downloads a file with matching bytes, from a relative partial folder' {
        $run = New-Run
        Push-Location -LiteralPath $TestDrive
        try {
            $relative = @{ PartialDir = '.\relative part'; LogFile = '.\relative.txt' }
            $result = Invoke-TestDownload $relative '/1.bin?x=a%20b&y=''q'''
        } finally {
            Pop-Location
        }
        $result.ExitCode | Should -Be 0
        $result.Category | Should -BeExactly 'ok'
        $result.Stalled | Should -BeFalse
        $result.File | Should -Be (Join-Path (Get-Item -LiteralPath $TestDrive).FullName 'relative part\1.bin')
        Get-Sha $result.File | Should -BeExactly $hashes[1]
    }

    It 'saves the name from Content-Disposition: <_>' -ForEach 'zażółć gęślą jaźń.bin', '日本語のファイル.bin' {
        $result = Invoke-TestDownload (New-Run) "/1.bin?cd=$([uri]::EscapeDataString($_))"
        $result.Category | Should -BeExactly 'ok'
        Split-Path $result.File -Leaf | Should -BeExactly $_
        Get-Sha $result.File | Should -BeExactly $hashes[1]
    }

    It 'saves under --name' {
        $result = Invoke-TestDownload (New-Run) '/1.bin' @{ Name = 'it''s [1] & 100%.bin' }
        Split-Path $result.File -Leaf | Should -BeExactly 'it''s [1] & 100%.bin'
    }

    It 'resumes a killed download with 1 connection instead of starting over' {
        $run = New-Run
        $null = Stop-Halfway $run '/8.bin?rate=2000000' 1 4MB
        $before = (Get-ServerLog).Count
        $result = Invoke-TestDownload $run '/8.bin'
        $result.Category | Should -BeExactly 'ok'
        Get-Sha $result.File | Should -BeExactly $hashes[8]
        # aria2's log doesn't mention resuming, so the server's request log is the evidence.
        $starts = @(Get-ServerLog | Select-Object -Skip $before |
                ForEach-Object { if ($_ -match ' 206 bytes=([0-9]+)-') { [long]$Matches[1] } })
        $starts.Count | Should -BeGreaterThan 0
        ($starts | Measure-Object -Minimum).Minimum | Should -BeGreaterThan 1MB
    }

    It 'resumes a killed download with 3 connections and gets matching bytes' {
        $run = New-Run
        $file = Stop-Halfway $run '/64.bin?rate=4000000' 3 50MB
        Test-Path -LiteralPath "$file.aria2" | Should -BeTrue
        $result = Invoke-TestDownload $run '/64.bin' @{ Connections = 3 }
        $result.Category | Should -BeExactly 'ok'
        Get-Sha $result.File | Should -BeExactly $hashes[64]
        Test-Path -LiteralPath "$file.aria2" | Should -BeFalse
    }

    It 'fails without touching the data when the server stops supporting resume' {
        $run = New-Run
        $file = Stop-Halfway $run '/8.bin?rate=2000000' 1 4MB
        $partial = Get-Sha $file
        $result = Invoke-TestDownload $run '/8.bin?norange=1'
        $result.ExitCode | Should -Be 8
        $result.Category | Should -BeExactly 'fatal'
        $result.File | Should -BeNullOrEmpty
        Get-Sha $file | Should -BeExactly $partial
        Test-Path -LiteralPath "$file.aria2" | Should -BeTrue
    }

    It 'reports <Name> as <Category> (exit code <Code>)' -ForEach @(
        @{ Name = 'a 404'; Path = '/missing.bin'; Code = 3; Category = 'expired?' }
        @{ Name = 'a 403 for a missing referer'; Path = '/1.bin?need_referer=x'; Code = 22; Category = 'expired?' }
        @{ Name = 'a 503'; Path = '/1.bin?status=503'; Code = 29; Category = 'retry' }
        @{ Name = 'a 429'; Path = '/1.bin?status=429'; Code = 22; Category = 'retry' }
    ) {
        $result = Invoke-TestDownload (New-Run) $Path
        $result.ExitCode | Should -Be $Code
        $result.Category | Should -BeExactly $Category
        $result.File | Should -BeNullOrEmpty
        $result.Message | Should -Not -BeLike '*127.0.0.1*'
    }

    It "doesn't take an earlier run's HTTP status from the shared log" {
        $run = New-Run
        (Invoke-TestDownload $run '/1.bin?status=403').Category | Should -BeExactly 'expired?'
        $result = Invoke-TestDownload $run '/1.bin?status=429'
        $result.Category | Should -BeExactly 'retry'
        $result.Message | Should -BeLike '*HTTP 429*'
    }

    It 'passes the referer' {
        $referer = 'https://example.com/page'
        $path = "/1.bin?need_referer=$([uri]::EscapeDataString($referer))"
        $result = Invoke-TestDownload (New-Run) $path @{ Referer = $referer }
        $result.Category | Should -BeExactly 'ok'
    }

    It 'passes a Cookie header' {
        $result = Invoke-TestDownload (New-Run) '/1.bin?need_cookie=token%3Dabc' `
            @{ Headers = [string[]]('X-Other: 1', 'Cookie: a=b; token=abc') }
        $result.Category | Should -BeExactly 'ok'
    }

    It 'succeeds with fewer connections when the server allows only one' {
        $before = (Get-ServerLog).Count
        $result = Invoke-TestDownload (New-Run) '/64.bin?max_conns=1&rate=30000000' @{ Connections = 4 }
        $result.Category | Should -BeExactly 'ok'
        Get-Sha $result.File | Should -BeExactly $hashes[64]
        @(Get-ServerLog | Select-Object -Skip $before) -match ' 503 ' | Should -Not -BeNullOrEmpty
    }

    It 'stops a stalled download within StallSeconds + 10 seconds' {
        $run = New-Run
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $result = Invoke-TestDownload $run '/4.bin?stall_after=2000000' -Extra @{ StallSeconds = 5; PollSeconds = 5 }
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 15
        $result.Stalled | Should -BeTrue
        $result.Category | Should -BeExactly 'retry'
        $result.File | Should -BeNullOrEmpty
        $result.Message | Should -BeLike '*stalled*'
        Test-Path -LiteralPath (Join-Path $run.PartialDir '4.bin.aria2') | Should -BeTrue
    }

    It "doesn't stop a slow download that keeps growing" {
        # aria2 writes each 1 MiB piece when it's complete: here about every 3 s.
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $result = Invoke-TestDownload (New-Run) '/4.bin?rate=400000' -Extra @{ StallSeconds = 6; PollSeconds = 1 }
        $clock.Elapsed.TotalSeconds | Should -BeGreaterThan 8
        $result.Stalled | Should -BeFalse
        $result.Category | Should -BeExactly 'ok'
        Get-Sha $result.File | Should -BeExactly $hashes[4]
    }

    It 'takes the stall time from the config by default' {
        Mock -ModuleName Haul Get-HaulConfig { [pscustomobject]@{ stallMinutes = 0.05 } }
        $run = New-Run
        $result = Invoke-Aria2Download -Options (Get-TestOptions) -PollSeconds 1 `
            -Url "$($server.BaseUrl)/4.bin?stall_after=0" @run
        $result.Stalled | Should -BeTrue
        Should -Invoke -ModuleName Haul Get-HaulConfig -Times 1 -Exactly
    }

    It 'is fatal when the partial folder holds more than one file' {
        $run = New-Run
        $null = New-Item -ItemType Directory $run.PartialDir
        Set-Content -LiteralPath (Join-Path $run.PartialDir 'leftover.txt') 'x'
        $result = Invoke-TestDownload $run '/1.bin'
        $result.ExitCode | Should -Be 0
        $result.Category | Should -BeExactly 'fatal'
        $result.File | Should -BeNullOrEmpty
        $result.Message | Should -BeLike '*holds 2 files*'
    }

    It 'is fatal when aria2 succeeds but there is no file' {
        Mock -ModuleName Haul Get-PartialFile { }
        $result = Invoke-TestDownload (New-Run) '/1.bin'
        $result.Category | Should -BeExactly 'fatal'
        $result.Message | Should -BeLike '*holds 0 files*'
    }
}
