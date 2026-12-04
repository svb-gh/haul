#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $noServer = -not (Get-Command aria2c -CommandType Application -ErrorAction Ignore) -or -not (Find-TestPython)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
}

Describe 'Get-HaulClipboardLinks' {
    It 'counts nonblank lines and keeps unique single-token links in order' {
        $clipboard = Get-HaulClipboardLinks -ReadClipboard {
            "  https://example.com/B  `r`n`r`n notes`r`nhttp://example.com/a`r`n" +
                "https://example.com/B`r`nhttps://example.com/b`r`nhttps://example.com/c extra`r`n"
        }
        $clipboard.Links | Should -BeExactly 'https://example.com/B', 'http://example.com/a', 'https://example.com/b'
        $clipboard.AllLines | Should -Be 6
        $clipboard.NonLinks | Should -Be 2
    }

    It 'completes links without https:// before removing duplicates' {
        $clipboard = Get-HaulClipboardLinks -ReadClipboard {
            "www.example.com/a`nhttps://www.example.com/a`nexample.com/b"
        }
        $clipboard.Links | Should -BeExactly 'https://www.example.com/a', 'https://example.com/b'
        $clipboard.NonLinks | Should -Be 0
    }

    It 'returns empty counts and links for empty or non-text clipboard data' {
        foreach ($reader in { }, { " `r`n" }, { 42 }) {
            $clipboard = Get-HaulClipboardLinks -ReadClipboard $reader
            $clipboard.Links.Count | Should -Be 0
            $clipboard.AllLines | Should -Be 0
            $clipboard.NonLinks | Should -Be 0
        }
    }
}

Describe 'Invoke-Haul clipboard flag mode' {
    BeforeEach {
        Mock -ModuleName Haul Get-HaulConfig {
            [pscustomobject]@{
                downloadDir = 'C:\Files'; connections = 16; disableIpv6 = $true; userAgent = $null
            }
        }
        Mock -ModuleName Haul Invoke-HaulQueue { 'Queue started.' }
    }

    It 'echoes clipboard links before starting the queue with the requested flags' {
        Mock -ModuleName Haul Get-Clipboard { "https://example.com/a`nhttps://example.com/b" }
        @(Invoke-Haul -x 4) | Should -BeExactly 'Using 2 link(s) from the clipboard:', 'https://example.com/a',
            'https://example.com/b', 'Queue started.'
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $Options.Connections -eq 4 -and ($Options.Urls -join ',') -ceq 'https://example.com/a,https://example.com/b'
        }
    }

    It 'refuses a mixed clipboard' {
        Mock -ModuleName Haul Get-Clipboard { "https://example.com/a`nnotes" }
        { Invoke-Haul -x 4 } | Should -Throw "*No links given and the clipboard doesn't contain only links.*"
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 0
    }
}

Describe 'Invoke-HaulQueue' {
    BeforeEach {
        Mock -ModuleName Haul Use-HaulKeepAwake { & $ScriptBlock }
        Mock -ModuleName Haul Invoke-HaulSound { }
        Mock -ModuleName Haul Invoke-HaulItem {
            [pscustomobject]@{ Status = 'done'; File = $null; Message = '' }
        }
        $options = [pscustomobject]@{
            Urls = @('https://example.com/first.bin?x=1', 'https://example.com/second.bin', 'https://example.com/third.bin')
            Name = $null
        }
    }

    It 'runs the queue in order and plays one success sound' {
        $output = @(Invoke-HaulQueue -Options $options 6>&1 | ForEach-Object { [string]$_ })
        @($output -match '^\[\d/3\]') | Should -BeExactly '[1/3] first.bin', '[2/3] second.bin', '[3/3] third.bin'
        $output | Should -Contain 'done: 3, failed: 0, conflict: 0, stopped: 0'
        Should -Invoke -ModuleName Haul Invoke-HaulItem -Exactly -Times 3
        Should -Invoke -ModuleName Haul Use-HaulKeepAwake -Exactly -Times 1
        Should -Invoke -ModuleName Haul Invoke-HaulSound -Exactly -Times 1 -ParameterFilter { $Success }
        Should -Invoke -ModuleName Haul Invoke-HaulSound -Exactly -Times 1
    }

    It 'continues after a <Status> result and plays one failure sound' -ForEach @(
        @{ Status = 'failed' }
        @{ Status = 'conflict' }
    ) {
        Mock -ModuleName Haul Invoke-HaulItem -ParameterFilter { $Url -like '*/second.bin' } {
            [pscustomobject]@{
                Status = $Status; File = $null; Message = 'Something went wrong.'; Category = 'fatal'; ItemId = $null
            }
        }
        $output = @(Invoke-HaulQueue -Options $options)
        $output -join "`n" | Should -Match "second\.bin\s+$Status\s+.*Something went wrong\."
        $output -join "`n" | Should -Match 'third\.bin\s+done'
        $output | Should -Contain 'Run haul to resume, replace links, or discard unfinished items.'
        Should -Invoke -ModuleName Haul Invoke-HaulSound -Exactly -Times 1 -ParameterFilter { -not $Success }
        Should -Invoke -ModuleName Haul Invoke-HaulSound -Exactly -Times 1
    }

    It 'summarizes the attempted items and stops after cancellation' {
        Mock -ModuleName Haul Invoke-HaulItem -ParameterFilter { $Url -like '*/second.bin' } {
            throw [OperationCanceledException]::new('Interrupted.')
        }
        $output = @(Invoke-HaulQueue -Options $options)
        $output -join "`n" | Should -Match 'second\.bin\s+stopped\s+.*Interrupted\.'
        $output | Should -Contain 'done: 1, failed: 0, conflict: 0, stopped: 1'
        Should -Invoke -ModuleName Haul Invoke-HaulItem -Exactly -Times 2
        Should -Invoke -ModuleName Haul Invoke-HaulItem -Exactly -Times 0 -ParameterFilter { $Url -like '*/third.bin' }
        Should -Invoke -ModuleName Haul Invoke-HaulSound -Exactly -Times 1 -ParameterFilter { -not $Success }
        Should -Invoke -ModuleName Haul Invoke-HaulSound -Exactly -Times 1
    }

    It 'extracts a completed archive before the next download and keeps its done status on failure' {
        $options | Add-Member NoteProperty Extract $TestDrive
        $options.Urls = @('https://example.com/first.zip', 'https://example.com/second.bin')
        $steps = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Haul Invoke-HaulItem {
            $steps.Add($Url)
            [pscustomobject]@{ Status = 'done'; File = Join-Path $TestDrive ([uri]$Url).Segments[-1]; Message = '' }
        }
        Mock -ModuleName Haul Expand-HaulArchive {}
        Mock -ModuleName Haul Expand-HaulArchive -ParameterFilter { $Archive -like '*.zip' } {
            $steps.Add('extract')
            @{ Status = 'damaged'; Message = 'Unexpected end of archive' }
        }

        $output = @(Invoke-HaulQueue -Options $options)
        $steps.ToArray() | Should -BeExactly $options.Urls[0], 'extract', $options.Urls[1]
        $output -join "`n" | Should -Match 'first\.zip\s+done\s+.*damaged\s+Unexpected end of archive'
        $output | Should -Contain 'done: 2, failed: 0, conflict: 0, stopped: 0'
        Should -Invoke -ModuleName Haul Invoke-HaulSound -Exactly -Times 1 -ParameterFilter { -not $Success }
    }
}

Describe 'Haul downloads from the test server as a queue' -Skip:$noServer {
    BeforeAll {
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
        $env:APPDATA = Join-Path $TestDrive 'Roaming'
        $env:LOCALAPPDATA = Join-Path $TestDrive 'Local'
        $root = (New-Item -ItemType Directory (Join-Path $TestDrive 'served')).FullName
        $hash = New-TestFile -Path (Join-Path $root 'file.bin') -SizeMB 1
        $server = Start-TestServer -Root $root
    }

    AfterAll {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
        if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
    }

    It 'reports the successful download and the 404 in order and keeps the downloaded file' {
        Mock -ModuleName Haul Invoke-HaulSound { }
        $destination = Join-Path $TestDrive 'downloads'
        $output = Invoke-Haul "$($server.BaseUrl)/file.bin" "$($server.BaseUrl)/missing.bin" -o $destination -x 1
        $results = @($output -match '^\s+[12]\s+')
        $results.Count | Should -Be 2
        $results[0] | Should -Match 'file\.bin\s+done\s+1048576'
        $results[1] | Should -Match 'missing\.bin\s+failed'
        $output | Should -Contain 'done: 1, failed: 1, conflict: 0, stopped: 0'
        (Get-FileHash -LiteralPath (Join-Path $destination 'file.bin')).Hash | Should -BeExactly $hash
    }
}
