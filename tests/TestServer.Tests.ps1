#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $noPython = -not (Find-TestPython)
    if ($noPython) {
        Write-Warning 'Skipping the test server tests: Python 3 was not found (tried "py -3" and "python").'
    }
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    # The one that ships with Windows. Another curl earlier on the PATH may behave differently.
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
}

Describe 'New-TestFile' {
    It 'writes a file of the asked size and returns its SHA-256' {
        $file = Join-Path $TestDrive 'random [1].bin'
        $hash = New-TestFile -Path $file -SizeMB 2
        (Get-Item -LiteralPath $file).Length | Should -Be 2MB
        $hash | Should -BeExactly (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    }

    It 'writes different bytes every time' {
        New-TestFile -Path 'TestDrive:\a.bin' -SizeMB 1 |
            Should -Not -Be (New-TestFile -Path 'TestDrive:\b.bin' -SizeMB 1)
    }
}

Describe 'range_server.py' -Skip:$noPython {
    BeforeAll {
        # A secret next to the served folder, which no request may reach.
        $root = Join-Path $TestDrive 'root folder'
        $null = New-Item -ItemType Directory -Path $root, (Join-Path $root 'sub')
        $secret = Join-Path $TestDrive 'secret.txt'
        Set-Content -LiteralPath $secret 'top secret'

        $hash = New-TestFile -Path (Join-Path $root 'file.bin') -SizeMB 1
        $bytes = [IO.File]::ReadAllBytes((Join-Path $root 'file.bin'))
        [IO.File]::WriteAllText((Join-Path $root 'sub\zażółć 日本.txt'), 'nested')
        [IO.File]::WriteAllBytes((Join-Path $root 'empty.bin'), [byte[]]::new(0))

        $logFile = Join-Path $TestDrive 'server.txt'
        $server = Start-TestServer -Root $root -LogFile $logFile

        # Runs curl and returns what came back. -q must be first: it ignores the user's .curlrc.
        function Invoke-Curl([string]$PathAndQuery, [string[]]$Extra = @()) {
            $body = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $headers = "$body.headers"
            $arguments = @('-q', '--silent', '--globoff', '--noproxy', '*', '--max-time', '20',
                '--output', $body, '--dump-header', $headers, '--write-out', '%{http_code}') +
                $Extra + @($server.BaseUrl + $PathAndQuery)
            $status = & $curl @arguments
            [pscustomobject]@{
                Status = [int]$status
                Exit = $LASTEXITCODE
                Body = (Test-Path -LiteralPath $body) ? [IO.File]::ReadAllBytes($body) : [byte[]]::new(0)
                Headers = (Test-Path -LiteralPath $headers) ? @(Get-Content -LiteralPath $headers) : @()
            }
        }

        function Get-Hex([byte[]]$Data) { [Convert]::ToHexString($Data) }

        # Starts a request that never finishes and returns once the server is serving it.
        function Start-StalledRequest([string]$PathAndQuery) {
            $info = [Diagnostics.ProcessStartInfo]::new($curl)
            foreach ($argument in '-q', '--silent', '--no-buffer', '--noproxy', '*', '--max-time', '30',
                ($server.BaseUrl + $PathAndQuery)) {
                $info.ArgumentList.Add($argument)
            }
            $info.RedirectStandardOutput = $true
            $process = [Diagnostics.Process]::Start($info)
            $first = [byte[]]::new(1)
            $read = $process.StandardOutput.BaseStream.ReadAsync($first, 0, 1)
            if (-not $read.Wait(10000) -or $read.Result -ne 1) {
                $process.Kill()
                throw 'The first request got no data.'
            }
            $process
        }
    }
    AfterAll {
        if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
    }

    Context 'starting and stopping' {
        It 'listens on 127.0.0.1 only' {
            $listening = @(Get-NetTCPConnection -LocalPort $server.Port -State Listen)
            $listening.LocalAddress | Should -Be '127.0.0.1'
        }

        It 'returns the port, the base URL and the process' {
            $server.Port | Should -BeGreaterThan 0
            $server.BaseUrl | Should -BeExactly "http://127.0.0.1:$($server.Port)"
            $server.Process.HasExited | Should -BeFalse
        }

        It 'leaves no process behind, and writes nothing to stdout after the port line' {
            $other = Start-TestServer -Root $root
            $ids = @($other.Process.Id) + @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $($other.Process.Id)" |
                    ForEach-Object ProcessId)
            $null = & $curl -q --silent --noproxy '*' --max-time 20 --output NUL "$($other.BaseUrl)/file.bin"
            $rest = $other.Process.StandardOutput.ReadToEndAsync()
            Stop-TestServer $other
            $rest.Wait(10000) | Should -BeTrue
            $rest.Result | Should -BeNullOrEmpty
            Get-Process -Id $ids -ErrorAction Ignore | Should -BeNullOrEmpty
            Get-NetTCPConnection -LocalPort $other.Port -State Listen -ErrorAction Ignore | Should -BeNullOrEmpty
        }

        It 'fails clearly when the root folder does not exist' {
            { Start-TestServer -Root (Join-Path $TestDrive 'missing') } |
                Should -Throw '*exited without reporting its port*'
        }
    }

    Context 'files' {
        It 'serves a whole file' {
            $got = Invoke-Curl '/file.bin'
            $got.Status | Should -Be 200
            $got.Headers | Should -Contain 'Accept-Ranges: bytes'
            [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($got.Body)) | Should -BeExactly $hash
        }

        It 'serves a nested file with a non-English name' {
            $got = Invoke-Curl "/sub/$([uri]::EscapeDataString('zażółć 日本.txt'))"
            $got.Status | Should -Be 200
            [Text.Encoding]::UTF8.GetString($got.Body) | Should -BeExactly 'nested'
        }

        It 'answers HEAD with the headers only' {
            $got = Invoke-Curl '/file.bin' '--head'
            $got.Status | Should -Be 200
            $got.Exit | Should -Be 0
            $got.Headers | Should -Contain "Content-Length: $(1MB)"
        }

        It 'gives 404 for <_>' -ForEach '/missing.bin', '/', '/sub', '/sub/' {
            (Invoke-Curl $_).Status | Should -Be 404
        }

        It 'never serves anything outside the root: <_>' -ForEach @(
            '/../secret.txt', '/sub/../../secret.txt', '/%2e%2e/secret.txt', '/..%2fsecret.txt',
            '/..%5csecret.txt', '/..%20/secret.txt', '/../root%20folder/file.bin', '/sub/../file.bin'
        ) {
            $got = Invoke-Curl $_ '--path-as-is'
            $got.Status | Should -Be 404
            $got.Body.Count | Should -Be 0
        }

        It 'rejects an absolute path, written <Form>' -ForEach @(
            @{ Form = 'as it is'; Make = { param($p) '/' + $p.Replace('\', '/') } }
            @{ Form = 'encoded'; Make = { param($p) '/' + [uri]::EscapeDataString($p) } }
            @{ Form = 'after two slashes'; Make = { param($p) '//' + $p.Replace('\', '/') } }
            @{ Form = 'without a drive'; Make = { param($p) '/%2F' + [uri]::EscapeDataString($p.Substring(3)) } }
        ) {
            $got = Invoke-Curl (& $Make $secret) '--path-as-is'
            $got.Status | Should -Be 404
            $got.Body.Count | Should -Be 0
        }
    }

    Context 'ranges' {
        It 'answers <Range> with 206 and the right bytes' -ForEach @(
            @{ Range = '100-199'; First = 100; Last = 199 }
            @{ Range = '0-0'; First = 0; Last = 0 }
            @{ Range = '1048000-'; First = 1048000; Last = 1048575 }
            @{ Range = '-500'; First = 1048076; Last = 1048575 }
            @{ Range = '1048500-9999999'; First = 1048500; Last = 1048575 }
            @{ Range = '-9999999'; First = 0; Last = 1048575 }
        ) {
            $got = Invoke-Curl '/file.bin' '--range', $Range
            $got.Status | Should -Be 206
            $got.Headers | Should -Contain "Content-Range: bytes $First-$Last/$(1MB)"
            $got.Headers | Should -Contain 'Accept-Ranges: bytes'
            Get-Hex $got.Body | Should -BeExactly (Get-Hex $bytes[$First..$Last])
        }

        It 'answers the invalid range "<_>" with 416' -ForEach @(
            'bytes=1048576-', 'bytes=5-4', 'bytes=-0', 'bytes=-', 'bytes=a-b', 'bytes=0-1,3-4', 'items=0-1'
        ) {
            $got = Invoke-Curl '/file.bin' '--header', "Range: $_"
            $got.Status | Should -Be 416
            $got.Headers | Should -Contain "Content-Range: bytes */$(1MB)"
        }

        It 'answers any range of an empty file with 416' {
            (Invoke-Curl '/empty.bin' '--range', '0-').Status | Should -Be 416
            (Invoke-Curl '/empty.bin').Status | Should -Be 200
        }

        It 'sends the whole file with 200 when norange=1' {
            $got = Invoke-Curl '/file.bin?norange=1' '--range', '100-199'
            $got.Status | Should -Be 200
            $got.Body.Count | Should -Be 1MB
            $got.Headers -match '^(Content-Range|Accept-Ranges):' | Should -BeNullOrEmpty
        }
    }

    Context 'query parameters' {
        It 'sends the name <Name> in Content-Disposition' -ForEach @(
            @{ Name = 'zażółć gęślą.bin'; Encoded = 'za%C5%BC%C3%B3%C5%82%C4%87%20g%C4%99%C5%9Bl%C4%85.bin' }
            @{ Name = '日本語のファイル.bin'
                Encoded = '%E6%97%A5%E6%9C%AC%E8%AA%9E%E3%81%AE%E3%83%95%E3%82%A1%E3%82%A4%E3%83%AB.bin' }
        ) {
            $got = Invoke-Curl "/file.bin?cd=$([uri]::EscapeDataString($Name))"
            $got.Status | Should -Be 200
            $got.Headers | Should -Contain "Content-Disposition: attachment; filename*=UTF-8''$Encoded"
        }

        It 'returns an HTML page when html=1' {
            $got = Invoke-Curl '/file.bin?html=1'
            $got.Status | Should -Be 200
            $got.Headers -match '^Content-Type: text/html' | Should -Not -BeNullOrEmpty
            [Text.Encoding]::UTF8.GetString($got.Body) | Should -BeLike '<!DOCTYPE html>*'
        }

        It 'returns status <_> with no body' -ForEach 403, 404, 429, 503 {
            $got = Invoke-Curl "/file.bin?status=$_"
            $got.Status | Should -Be $_
            $got.Headers | Should -Contain 'Content-Length: 0'
            $got.Body.Count | Should -Be 0
        }

        It 'answers the bad value "<_>" with 400' -ForEach 'rate=0', 'rate=fast', 'status=200', 'drop_after=-1',
            'fail_first=-1' {
            (Invoke-Curl "/file.bin?$_").Status | Should -Be 400
        }

        It 'gives 503 to the first n requests to a path with fail_first=n, whatever their query' {
            # A path of its own: the server counts every request, also those of other tests.
            Copy-Item -LiteralPath (Join-Path $root 'file.bin') -Destination (Join-Path $root 'flaky.bin')
            (Invoke-Curl '/flaky.bin?fail_first=2').Status | Should -Be 503
            (Invoke-Curl '/flaky.bin?fail_first=2&x=1').Status | Should -Be 503
            $got = Invoke-Curl '/flaky.bin?fail_first=2'
            $got.Status | Should -Be 200
            Get-Hex $got.Body | Should -BeExactly (Get-Hex $bytes)
            (Invoke-Curl '/flaky.bin?fail_first=3').Status | Should -Be 200
        }

        It 'throttles the body with rate' {
            $time = Measure-Command { $got = Invoke-Curl '/file.bin?rate=100000' '--range', '0-199999' }
            $time.TotalSeconds | Should -BeGreaterThan 1.8
            $time.TotalSeconds | Should -BeLessThan 10
            $got = Invoke-Curl '/file.bin?rate=100000' '--range', '0-49999'
            Get-Hex $got.Body | Should -BeExactly (Get-Hex $bytes[0..49999])
        }

        It 'gives a short download with drop_after' {
            $got = Invoke-Curl '/file.bin?drop_after=1000'
            # 18: the transfer ended before the promised length.
            $got.Exit | Should -Be 18
            $got.Headers | Should -Contain "Content-Length: $(1MB)"
            Get-Hex $got.Body | Should -BeExactly (Get-Hex $bytes[0..999])
        }

        It 'stops sending with stall_after until the client gives up' {
            $got = Invoke-Curl '/file.bin?stall_after=1000' '--max-time', '3'
            # 28: curl's own time limit, so the server kept the connection open.
            $got.Exit | Should -Be 28
            Get-Hex $got.Body | Should -BeExactly (Get-Hex $bytes[0..999])
        }

        It 'checks the Referer header with need_referer' {
            $referer = 'https://example.com/page?a=1&b=zz'
            $query = "/file.bin?need_referer=$([uri]::EscapeDataString($referer))"
            (Invoke-Curl $query).Status | Should -Be 403
            (Invoke-Curl $query '--referer', "$referer-other").Status | Should -Be 403
            (Invoke-Curl $query '--referer', $referer).Status | Should -Be 200
        }

        It 'checks the Cookie header with need_cookie' {
            $query = "/file.bin?need_cookie=$([uri]::EscapeDataString('session=abc'))"
            (Invoke-Curl $query).Status | Should -Be 403
            (Invoke-Curl $query '--header', 'Cookie: session=xyz').Status | Should -Be 403
            (Invoke-Curl $query '--header', 'Cookie: a=1; session=abc; b=2').Status | Should -Be 200
        }

        It 'combines parameters' {
            $got = Invoke-Curl '/file.bin?cd=x.bin&norange=1&drop_after=10' '--range', '5-9'
            $got.Status | Should -Be 200
            $got.Body.Count | Should -Be 10
            $got.Headers | Should -Contain "Content-Disposition: attachment; filename*=UTF-8''x.bin"
        }

        It 'gives 503 to the second of two parallel requests with max_conns=1' {
            $first = Start-StalledRequest '/file.bin?max_conns=1&stall_after=1'
            try {
                (Invoke-Curl '/file.bin?max_conns=1').Status | Should -Be 503
                (Invoke-Curl '/file.bin?max_conns=2').Status | Should -Be 200
                (Invoke-Curl '/empty.bin?max_conns=1').Status | Should -Be 200
            } finally {
                $first.Kill()
                $first.WaitForExit()
                $first.Dispose()
            }
            # The server notices the disconnect on another thread, so give it a moment.
            $deadline = [datetime]::Now.AddSeconds(5)
            do {
                $status = (Invoke-Curl '/file.bin?max_conns=1').Status
            } while ($status -eq 503 -and [datetime]::Now -lt $deadline)
            $status | Should -Be 200
        }

        It 'frees the slot as soon as a download is complete' {
            foreach ($attempt in 1..10) {
                (Invoke-Curl '/file.bin?max_conns=1').Status | Should -Be 200
            }
        }
    }

    Context 'the request log' {
        It 'has the method, the path without the query, the status and the range' {
            $null = Invoke-Curl '/logged.bin?need_cookie=hidden-value'
            $null = Invoke-Curl '/file.bin?cd=hidden-value' '--range', '7-9'
            $deadline = [datetime]::Now.AddSeconds(5)
            do {
                $log = @(Get-Content -LiteralPath $logFile)
            } while ($log -notcontains 'GET /file.bin 206 bytes=7-9' -and [datetime]::Now -lt $deadline)
            $log | Should -Contain 'GET /logged.bin 403 -'
            $log | Should -Contain 'GET /file.bin 206 bytes=7-9'
            $log -match 'hidden-value|\?' | Should -BeNullOrEmpty
        }
    }
}
