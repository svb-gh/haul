#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
    $noServer = -not (Get-Command aria2c -CommandType Application -ErrorAction Ignore) -or -not (Find-TestPython)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force

    function Invoke-TestMenu {
        param([string[]]$Keys, [string[]]$Lines = @(), [string]$Destination = 'C:\Files')

        $inputProvider = [pscustomobject]@{
            Keys = [Collections.Generic.Queue[string]]::new($Keys)
            Lines = [Collections.Generic.Queue[string]]::new($Lines)
        }
        $inputProvider | Add-Member ScriptMethod ReadKey {
            $key = $this.Keys.Dequeue()
            $character = if ($key.Length -eq 1) { $key } else { '' }
            [pscustomobject]@{ Key = $key; KeyChar = $character }
        }
        $inputProvider | Add-Member ScriptMethod ReadLine { $this.Lines.Dequeue() }
        $config = [pscustomobject]@{
            downloadDir = $Destination; connections = 16; disableIpv6 = $true; userAgent = $null
        }
        $options = New-HaulOptions -Config $config
        InModuleScope Haul -Parameters @{ Options = $options; InputProvider = $inputProvider } {
            Show-HaulMenu -Options $Options -InputProvider $InputProvider 6>&1 | ForEach-Object { [string]$_ }
        }
    }
}

Describe 'Haul downloads from the test server through the menu' -Skip:$noServer {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'support\TestServer.psm1') -Force
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
        $env:APPDATA = Join-Path $TestDrive 'Roaming'
        $env:LOCALAPPDATA = Join-Path $TestDrive 'Local'
        $root = (New-Item -ItemType Directory (Join-Path $TestDrive 'served')).FullName
        $destination = Join-Path $TestDrive 'downloads'
        $firstHash = New-TestFile -Path (Join-Path $root 'first.bin') -SizeMB 1
        $secondHash = New-TestFile -Path (Join-Path $root 'second.bin') -SizeMB 1
        $server = Start-TestServer -Root $root
    }

    AfterAll {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
        if (Get-Variable server -ErrorAction Ignore) { Stop-TestServer $server }
    }

    It 'downloads both clipboard links on Enter' {
        Mock -ModuleName Haul Get-Clipboard {
            "$($server.BaseUrl)/first.bin", "$($server.BaseUrl)/second.bin" -join [Environment]::NewLine
        }
        Mock -ModuleName Haul Invoke-HaulSound {}
        $screen = Invoke-TestMenu -Keys Enter -Destination $destination
        $screen | Should -Contain 'done: 2, failed: 0, conflict: 0, stopped: 0'
        (Get-FileHash -LiteralPath (Join-Path $destination 'first.bin')).Hash | Should -BeExactly $firstHash
        (Get-FileHash -LiteralPath (Join-Path $destination 'second.bin')).Hash | Should -BeExactly $secondHash
    }
}

Describe 'Show-HaulMenu' {
    BeforeEach {
        Mock -ModuleName Haul Get-Clipboard { 'https://example.com/a', 'notes', 'https://example.com/b' -join [Environment]::NewLine }
        Mock -ModuleName Haul Invoke-HaulQueue {}
    }

    It 'switches audio with U, shows -a in the command and starts with it' {
        $screen = Invoke-TestMenu -Keys U, Enter
        $screen | Should -Contain '[Enter] Start  [A] Add links  [E] Edit options  [U] Audio  [Q] Quit'
        $screen | Should -Contain 'Destination: C:\Files   Connections: 16   Extract: off   Audio: off'
        $screen | Should -Contain 'Destination: C:\Files   Connections: 16   Extract: off   Audio: on'
        $screen | Should -Contain "Command: haul 'https://example.com/a' 'https://example.com/b' -a"
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter { $Options.Audio }

        $null = Invoke-TestMenu -Keys U, U, Enter
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter { -not $Options.Audio }
    }

    It 'clears the file name when audio is switched on, and hides that field' {
        Mock -ModuleName Haul Get-Clipboard { 'https://example.com/file' }
        $screen = Invoke-TestMenu -Keys E, '2', Enter, U, E, '2', Enter, Enter -Lines 'name.bin'
        $screen | Should -Contain "Command: haul 'https://example.com/file' -n 'name.bin'"
        ($screen -like 'Command: *' | Select-Object -Last 1) |
            Should -BeExactly "Command: haul 'https://example.com/file' -a"
        # Shown before audio was switched on, and after choosing it, but not once audio is on.
        @($screen -match '^  2  File name:').Count | Should -Be 2
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $Options.Audio -and $null -eq $Options.Name
        }
    }

    It 'sets the extraction folder in option 9 and clears it on a blank answer' {
        $screen = Invoke-TestMenu -Keys E, '9', Enter, Enter -Lines 'D:\Archives'
        $screen -join "`n" | Should -Match "Command: .* -e 'D:\\Archives'"
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $Options.Extract -eq 'D:\Archives'
        }

        $screen = Invoke-TestMenu -Keys E, '9', '9', Enter, Enter -Lines 'D:\Archives', ''
        $screen -join "`n" | Should -Not -Match 'Command: .* -e '
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $null -eq $Options.Extract
        }
    }

    It 'starts with links from a mixed clipboard when Enter is pressed' {
        Invoke-TestMenu -Keys Enter | Should -Contain 'Links (from clipboard):'
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            ($Options.Urls -join ',') -ceq 'https://example.com/a,https://example.com/b'
        }
    }

    It 'reads typed links until a blank line and warns about invalid input' {
        Mock -ModuleName Haul Get-Clipboard { '' }
        $screen = Invoke-TestMenu -Keys Enter -Lines 'notes', 'https://example.com/a', ''
        $screen | Should -Contain 'Links (typed):'
        $screen | Should -Contain 'Ignored a line that is not an HTTP or HTTPS link.'
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            ($Options.Urls -join ',') -ceq 'https://example.com/a'
        }
    }

    It 'completes a typed link without https://' {
        Mock -ModuleName Haul Get-Clipboard { '' }
        $null = Invoke-TestMenu -Keys Enter -Lines 'www.example.com/a', ''
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            ($Options.Urls -join ',') -ceq 'https://www.example.com/a'
        }
    }

    It 'adds links in order and removes duplicates while preserving case' {
        $screen = Invoke-TestMenu -Keys A, Enter -Lines 'https://example.com/b', 'https://example.com/B', ''
        $screen | Should -Contain 'Links (mixed):'
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            ($Options.Urls -join ',') -ceq 'https://example.com/a,https://example.com/b,https://example.com/B'
        }
    }

    It 'shortens the list entry and preserves the full link in the command' {
        $width = try { [Console]::WindowWidth } catch { 0 }
        $link = 'https://example.com/' + ('a' * ($width + 100)) + '.zip'
        Mock -ModuleName Haul Get-Clipboard { $link }
        $screen = Invoke-TestMenu -Keys Q
        @($screen -match '^  1  .*….*\.zip$').Count | Should -Be 1
        $screen | Should -Contain "Command: haul '$link'"
    }

    It 'passes edits to the queue and shows an equivalent command' {
        $screen = Invoke-TestMenu -Keys E, '5', '1', Enter, Enter -Lines '4', 'D:\Files'
        $command = @($screen -match "^Command: .* -o 'D:\\Files' -x '4'$") -replace '^Command: '
        $command | Should -HaveCount 1
        function haul { ConvertFrom-HaulArguments -Arguments $args }
        $bound = Invoke-Expression $command[0]
        $bound.Out | Should -BeExactly 'D:\Files'
        $bound.Connections | Should -Be 4
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $Options.Out -ceq 'D:\Files' -and $Options.Connections -eq 4
        }
    }

    It 'rejects invalid values in the editor and keeps the previous setting' {
        $screen = Invoke-TestMenu -Keys E, '5', Enter, Enter -Lines '17'
        $screen | Should -Contain '--connections must be a whole number from 1 to 16.'
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $Options.Connections -eq 16
        }
    }

    It 'shows File name only after the list is reduced to one link' {
        $screen = Invoke-TestMenu -Keys E, D, '2', Enter, Enter -Lines '1', 'file.zip'
        @($screen -match '^  2  File name:').Count | Should -Be 2
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $Options.Urls.Count -eq 1 -and $Options.Urls[0] -ceq 'https://example.com/b' -and
                $Options.Name -ceq 'file.zip'
        }
    }

    It 'adds and removes headers and resets edited settings' {
        $lines = '+', 'X-Test: first', '+', 'X-Test: second', '1', '4', '-'
        $null = Invoke-TestMenu -Keys E, '4', '4', '4', '5', '5', Enter, Enter -Lines $lines
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            ($Options.Headers -join ',') -ceq 'X-Test: second' -and $Options.Connections -eq 16
        }
    }

    It 'includes the current name, referer, header, user agent and HTML switch in the command' {
        Mock -ModuleName Haul Get-Clipboard { 'https://example.com/file' }
        $lines = "it's a file.html", 'https://example.com/index', '+', 'X-Test: value', 'test agent', 'true'
        $screen = Invoke-TestMenu -Keys E, '2', '3', '4', '6', '8', Enter, Enter -Lines $lines
        $command = ($screen -like 'Command: *' | Select-Object -Last 1) -replace '^Command: '
        function haul { ConvertFrom-HaulArguments -Arguments $args }
        $bound = Invoke-Expression $command
        $bound.Name | Should -BeExactly "it's a file.html"
        $bound.Referer | Should -BeExactly 'https://example.com/index'
        $bound.Headers | Should -BeExactly 'X-Test: value'
        $bound.UserAgent | Should -BeExactly 'test agent'
        $bound.AllowHtml | Should -BeTrue
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $Options.Name -ceq "it's a file.html" -and $Options.Referer -ceq 'https://example.com/index' -and
                ($Options.Headers -join ',') -ceq 'X-Test: value' -and $Options.UserAgent -ceq 'test agent' -and
                $Options.AllowHtml
        }
    }

    It 'quits without calling the queue on <_>' -ForEach 'Q', 'Escape' {
        $null = Invoke-TestMenu -Keys $_
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 0
    }

    It 'shows an equivalent command when IPv6 is enabled over the config default' {
        $screen = Invoke-TestMenu -Keys E, '7', Enter, Enter -Lines 'false'
        $command = ($screen -like 'Command: * --enable-ipv6') -replace '^Command: '
        $command | Should -HaveCount 1
        function haul { ConvertFrom-HaulArguments -Arguments $args }
        (Invoke-Expression $command[0]).DisableIpv6 | Should -BeFalse
        Should -Invoke -ModuleName Haul Invoke-HaulQueue -Exactly -Times 1 -ParameterFilter {
            $Options.DisableIpv6 -eq $false
        }
    }

    It 'preserves a file name that matches a flag in the displayed command' {
        Mock -ModuleName Haul Get-Clipboard { 'https://example.com/file' }
        $screen = Invoke-TestMenu -Keys E, '2', Enter, Enter -Lines '--help'
        $command = ($screen -like 'Command: *' | Select-Object -Last 1) -replace '^Command: '
        function haul { ConvertFrom-HaulArguments -Arguments $args }
        (Invoke-Expression $command).Name | Should -BeExactly '--help'
    }
}
