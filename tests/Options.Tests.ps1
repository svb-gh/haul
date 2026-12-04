#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force

    # Stands in for the real command, so a command line is split into arguments by PowerShell itself.
    function haul { ConvertFrom-HaulArguments -Arguments $args }

    function Get-TestConfig {
        [pscustomobject]@{
            downloadDir = 'C:\data'
            connections = 16
            disableIpv6 = $true
            userAgent   = $null
        }
    }

    function Get-TestOptions([hashtable]$Bound = @{}, $Config = (Get-TestConfig)) {
        New-HaulOptions -Config $Config -Bound $Bound
    }

    # Everything except Defaults, as text, so two option objects can be compared.
    function ConvertTo-Comparable($Options) {
        $Options | Select-Object * -ExcludeProperty Defaults | ConvertTo-Json -Compress
    }
}

Describe 'ConvertFrom-HaulArguments' {
    It 'returns nothing for no arguments' {
        (haul).Count | Should -Be 0
    }

    It 'reads <Flag> and its full or short spelling as <Key>' -ForEach @(
        @{ Flag = '-o'; Key = 'Out' }, @{ Flag = '--out'; Key = 'Out' }
        @{ Flag = '-n'; Key = 'Name' }, @{ Flag = '--name'; Key = 'Name' }
        @{ Flag = '-r'; Key = 'Referer' }, @{ Flag = '--referer'; Key = 'Referer' }
        @{ Flag = '-ua'; Key = 'UserAgent' }, @{ Flag = '--user-agent'; Key = 'UserAgent' }
        @{ Flag = '-e'; Key = 'Extract' }, @{ Flag = '--extract'; Key = 'Extract' }
    ) {
        $bound = Invoke-Expression "haul $Flag 'some value'"
        $bound.Keys | Should -Be $Key
        $bound[$Key] | Should -BeExactly 'some value'
    }

    It 'reads the switch <Flag> as <Key>' -ForEach @(
        @{ Flag = '--disable-ipv6'; Key = 'DisableIpv6' }
        @{ Flag = '--allow-html'; Key = 'AllowHtml' }
        @{ Flag = '-a'; Key = 'Audio' }
        @{ Flag = '--audio'; Key = 'Audio' }
        @{ Flag = '-h'; Key = 'Help' }
        @{ Flag = '--help'; Key = 'Help' }
        @{ Flag = '--version'; Key = 'Version' }
    ) {
        $bound = Invoke-Expression "haul $Flag"
        $bound.Keys | Should -Be $Key
        $bound[$Key] | Should -BeTrue
    }

    It 'reads <_> as a number' -ForEach '-x 4', "-x '4'", '--connections 4' {
        $bound = Invoke-Expression "haul $_"
        $bound.Connections | Should -Be 4
        $bound.Connections | Should -BeOfType [int]
    }

    It 'allows IPv6 even when the config disables it' {
        $bound = haul --enable-ipv6
        $bound.Keys | Should -Be 'DisableIpv6'
        $bound.DisableIpv6 | Should -BeFalse
        (Get-TestOptions $bound).DisableIpv6 | Should -BeFalse
    }

    It 'rejects conflicting IPv6 flags: haul <_>' -ForEach @(
        '--enable-ipv6 --disable-ipv6', '--disable-ipv6 --enable-ipv6'
    ) {
        { Invoke-Expression "haul $_" } | Should -Throw '--enable-ipv6 and --disable-ipv6 cannot be used together.'
    }

    It 'takes several links, before, between and after flags' {
        $bound = haul 'https://example.com/a' -x 4 'https://example.com/b' --allow-html 'https://example.com/c'
        $bound.Urls | Should -BeExactly 'https://example.com/a', 'https://example.com/b', 'https://example.com/c'
        $bound.Connections | Should -Be 4
        $bound.AllowHtml | Should -BeTrue
    }

    It 'takes links given as a comma list' {
        $bound = haul 'https://example.com/a', 'https://example.com/b'
        $bound.Urls | Should -BeExactly 'https://example.com/a', 'https://example.com/b'
    }

    It 'collects repeated and comma-separated headers in order' {
        $bound = haul --header 'A: 1' --header 'B: 2', 'C: 3' --header 'D: x, y'
        $bound.Headers | Should -BeExactly 'A: 1', 'B: 2', 'C: 3', 'D: x, y'
    }

    It 'keeps a single header as a list' {
        $bound = haul --header 'A: 1'
        $bound.Headers -is [array] | Should -BeTrue
    }

    It 'keeps an unquoted number as it was typed' {
        $bound = haul -n 007 -o 1.50
        $bound.Name | Should -BeExactly '007'
        $bound.Out | Should -BeExactly '1.50'
    }

    It 'takes a value that starts with a dash and is not a flag' {
        (haul -n '-draft.txt').Name | Should -BeExactly '-draft.txt'
    }

    It 'rejects the unknown flag <_>' -ForEach '-H', '-X', '-Out', '--Out', '-DisableIpv6', '--nope', '-n:', '-?' {
        { ConvertFrom-HaulArguments -Arguments $_, 'value' } |
            Should -Throw "Unknown flag '$_'. Run 'haul --help'*"
    }

    It "explains that a value can't be joined with '='" {
        { haul --name=it.zip } | Should -Throw "Put a space, not '=', between --name and its value."
    }

    It "doesn't repeat the value of a mistyped flag" {
        $message = try { haul '--headr=Cookie: secret' } catch { "$_" }
        $message | Should -BeLike "Unknown flag '--headr'*"
        $message | Should -Not -BeLike '*secret*'
    }

    It 'says that a value is missing: haul <_>' -ForEach @(
        '-o', '--header', '-x', '-n --allow-html', '-o -x 4', '-r $null'
    ) {
        { Invoke-Expression "haul $_" } | Should -Throw '* needs a value.'
    }

    It 'rejects a list for a flag that takes one value' {
        { haul -o 'a', 'b' } | Should -Throw '-o takes one value*'
    }

    It 'rejects a flag given twice, in any spelling: haul <_>' -ForEach @(
        "-o 'a' --out 'b'", '-x 1 -x 2', '--allow-html --allow-html'
    ) {
        { Invoke-Expression "haul $_" } | Should -Throw '* is given more than once.'
    }

    It 'rejects connections that are not a whole number: <_>' -ForEach 'four', '2.5', '', '99999999999' {
        { ConvertFrom-HaulArguments -Arguments '-x', $_ } |
            Should -Throw '--connections must be a whole number from 1 to 16.'
    }
}

Describe 'Links without https://' {
    It 'adds it to <_>' -ForEach @(
        'www.example.com', 'www.example.com/video/1a', 'WWW.Example.com?id=1', 'example.com/a'
        'sub.example.com:8080/a?b=%20c', 'zażółć.example.com/plik'
    ) {
        InModuleScope Haul -Parameters @{ Text = $_ } {
            ConvertTo-HaulLink $Text | Should -BeExactly ('https://' + $Text)
        }
    }

    It "doesn't take <_> for a link" -ForEach @(
        '', 'notes', 'notes.txt', 'example.com', 'folder/file.zip', '.\file.zip', 'C:\data\file.zip'
        'someone@example.com/a', 'www.', 'example.com/a b', 'ftp://example.com/a'
    ) {
        InModuleScope Haul -Parameters @{ Text = $_ } { ConvertTo-HaulLink $Text | Should -BeNullOrEmpty }
    }

    It 'completes links on the command line' {
        (haul 'www.example.com/a' 'https://example.com/b').Urls |
            Should -BeExactly 'https://www.example.com/a', 'https://example.com/b'
    }
}

Describe 'New-HaulOptions' {
    It 'takes the values from the config when there are no flags' {
        $config = [pscustomobject]@{ downloadDir = 'D:\x'; connections = 3; disableIpv6 = $false; userAgent = 'agent' }
        $options = Get-TestOptions -Config $config
        $options.Out | Should -Be 'D:\x'
        $options.Connections | Should -Be 3
        $options.DisableIpv6 | Should -BeFalse
        $options.UserAgent | Should -Be 'agent'
        @($options.Urls).Count | Should -Be 0
        @($options.Headers).Count | Should -Be 0
        $options.AllowHtml | Should -BeFalse
        $options.Audio | Should -BeFalse
        $options.Name | Should -BeNullOrEmpty
        $options.Referer | Should -BeNullOrEmpty
        $options.Extract | Should -BeNullOrEmpty
    }

    It 'lets flags override the config, and keeps the config values in Defaults' {
        $config = [pscustomobject]@{ downloadDir = 'D:\x'; connections = 3; disableIpv6 = $false; userAgent = 'agent' }
        $bound = haul -o 'E:\y' -x 5 --disable-ipv6 -ua 'other'
        $options = Get-TestOptions $bound $config
        $options.Out, $options.Connections, $options.DisableIpv6, $options.UserAgent |
            Should -Be 'E:\y', 5, $true, 'other'
        $options.Defaults.Out, $options.Defaults.Connections, $options.Defaults.DisableIpv6, $options.Defaults.UserAgent |
            Should -Be 'D:\x', 3, $false, 'agent'
    }
}

Describe 'Test-HaulOptions' {
    It 'accepts valid options' {
        $bound = haul 'http://127.0.0.1:8000/a' -n 'zażółć 日本 [1].zip' -x 1 --header 'Cookie: a=b' `
            --header 'X-Empty:v' -r 'https://example.com/' -ua 'agent' -o 'D:\not there\yet' -e 'relative\folder'
        { Test-HaulOptions (Get-TestOptions $bound) } | Should -Not -Throw
    }

    It 'accepts the folder <_>' -ForEach 'C:\', 'C:\data\', '.', '..\x', '\\server\share\x', '\\?\C:\long', 'Temp:\x' {
        { Test-HaulOptions (Get-TestOptions @{ Out = $_ }) } | Should -Not -Throw
    }

    It 'rejects the link <_>' -ForEach 'example.com/a', 'ftp://example.com/a', 'https://', '', '4' {
        { Test-HaulOptions (Get-TestOptions @{ Urls = @('https://example.com/ok', $_) }) } |
            Should -Throw "Not a link: '$_'*"
    }

    It '--name is rejected with <Count> links' -ForEach @(
        @{ Count = 0; Urls = @() }
        @{ Count = 2; Urls = @('https://example.com/a', 'https://example.com/b') }
    ) {
        { Test-HaulOptions (Get-TestOptions @{ Urls = $Urls; Name = 'x.zip' }) } |
            Should -Throw '--name can only be used with exactly one link.'
    }

    It '--name is rejected with --audio' {
        { Test-HaulOptions (Get-TestOptions @{ Urls = @('https://example.com/a'); Name = 'x.m4a'; Audio = $true }) } |
            Should -Throw "--name can't be used with --audio. The files are named after their titles."
    }

    It 'rejects an empty name: <_>' -ForEach '', '   ', '.', '..' {
        { Test-HaulOptions (Get-TestOptions @{ Urls = @('https://example.com/a'); Name = $_ }) } |
            Should -Throw '--name needs a file name.'
    }

    It 'rejects the character <_> in a name' -ForEach '\', '/', ':', '*', '?', '"', '<', '>', '|', "`t" {
        { Test-HaulOptions (Get-TestOptions @{ Urls = @('https://example.com/a'); Name = "a$($_)b" }) } |
            Should -Throw "--name can't contain*"
    }

    It 'rejects the header <_> without repeating it' -ForEach @(
        'secret', 'secret:', ': secret', 'Bad Name: secret', "A: secret`r`nB: 2", "A:`nsecret", "A: secret`n"
    ) {
        $options = Get-TestOptions @{ Headers = @('Good: 1', $_) }
        $message = try { Test-HaulOptions $options } catch { "$_" }
        $message | Should -BeExactly "Each --header must look like 'Name: value', on one line."
    }

    It 'rejects <_> connections' -ForEach 0, 17, -1 {
        { Test-HaulOptions (Get-TestOptions @{ Connections = $_ }) } |
            Should -Throw '--connections must be a whole number from 1 to 16.'
    }

    It 'rejects an empty or multi-line <Flag>' -ForEach @(
        @{ Flag = '--referer'; Key = 'Referer' }
        @{ Flag = '--user-agent'; Key = 'UserAgent' }
    ) {
        foreach ($value in '', ' ', "a`nb") {
            { Test-HaulOptions (Get-TestOptions @{ $Key = $value }) } | Should -Throw "$Flag needs a value*"
        }
    }

    It 'rejects the folder <_> for <Flag>' -ForEach @(
        foreach ($path in '', '  ', 'C:\a|b', 'C:\a?b', 'C:\a*', 'C:\a:b', 'a<b>', "a`nb") {
            @{ Flag = '--out'; Key = 'Out'; Path = $path }
            @{ Flag = '--extract'; Key = 'Extract'; Path = $path }
        }
    ) {
        { Test-HaulOptions (Get-TestOptions @{ $Key = $Path }) } | Should -Throw "$Flag isn't a valid folder path*"
    }
}

Describe 'ConvertTo-HaulQuoted' {
    It 'wraps a value in single quotes and doubles each one inside' {
        ConvertTo-HaulQuoted "it's 'x'" | Should -BeExactly "'it''s ''x'''"
        ConvertTo-HaulQuoted '' | Should -BeExactly "''"
    }

    It 'is read back unchanged by PowerShell: <_>' -ForEach @(
        "it's.zip"
        "''"
        'price $5 $(Get-Date) `n "q"'
        'two  words'
        'Zażółć gęślą jaźń.zip'
        '日本語のファイル.zip'
        'https://example.com/a?x=1&y=%20%PATH%!^;(1)'
        # PowerShell treats these curly quotes as single quotes.
        "a$([char]0x2018)b$([char]0x2019)c$([char]0x201A)d$([char]0x201B)e"
    ) {
        Invoke-Expression (ConvertTo-HaulQuoted $_) | Should -BeExactly $_
    }
}

Describe 'Format-HaulCommand' {
    It 'shows audio as -a, and reads it back' {
        $command = Format-HaulCommand (Get-TestOptions @{ Urls = [string[]]'https://example.com/ch1'; Audio = $true })
        $command | Should -BeExactly "haul 'https://example.com/ch1' -a"
        (Invoke-Expression $command).Audio | Should -BeTrue
    }

    It 'is just haul and the links when everything is default' {
        $options = Get-TestOptions @{ Urls = @('https://example.com/a', 'https://example.com/b') }
        Format-HaulCommand $options | Should -BeExactly "haul 'https://example.com/a' 'https://example.com/b'"
    }

    It 'leaves out flags that repeat the default' {
        $bound = haul 'https://example.com/a' -o 'C:\data' -x 16 --disable-ipv6
        Format-HaulCommand (Get-TestOptions $bound) | Should -BeExactly "haul 'https://example.com/a'"
    }

    It 'writes every changed value in a fixed order' {
        $config = Get-TestConfig
        $config.disableIpv6 = $false
        # Given in reverse order.
        $bound = haul -e 'E:\out' --allow-html --disable-ipv6 -ua 'agent' -x 4 --header 'B: 2' --header 'A: 1' `
            -r 'https://example.com/r' -n "it's.zip" -o 'D:\x' 'https://example.com/a'
        Format-HaulCommand (Get-TestOptions $bound $config) | Should -BeExactly (
            "haul 'https://example.com/a' -o 'D:\x' -n 'it''s.zip' -r 'https://example.com/r' " +
            "--header 'B: 2' --header 'A: 1' -x '4' -ua 'agent' --disable-ipv6 --allow-html -e 'E:\out'")
    }

    It 'writes a value that differs only in case' {
        Format-HaulCommand (Get-TestOptions @{ Out = 'C:\DATA' }) | Should -BeExactly "haul -o 'C:\DATA'"
    }

    It 'gives the same options when pasted back into PowerShell' {
        $bound = @{
            Urls        = @('https://example.com/a?x=1&y=%20''$(1)', 'https://example.com/zażółć/日本')
            Out         = "D:\it's [1] `$HOME zażółć 日本"
            Referer     = 'https://example.com/r?a=1&b=2'
            Headers     = @("Cookie: a=b; c='d'", 'X-List: 1, 2')
            Connections = 4
            UserAgent   = '-agent "quoted" %TEMP%'
            AllowHtml   = $true
            Extract     = "E:\it$([char]0x2019)s"
        }
        $options = Get-TestOptions $bound
        $pasted = Get-TestOptions (Invoke-Expression (Format-HaulCommand $options))
        ConvertTo-Comparable $pasted | Should -BeExactly (ConvertTo-Comparable $options)
    }
}
