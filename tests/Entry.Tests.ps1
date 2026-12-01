#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $entry = Join-Path $PSScriptRoot '..\bin\haul.ps1'
    $pwsh = (Get-Process -Id $PID).Path
}

Describe 'bin/haul.ps1 argument passing' {
    BeforeAll {
        # A copy of the real script next to a stand-in module that returns what it received.
        $app = Join-Path $TestDrive 'app'
        $moduleDir = Join-Path $app 'src\Haul'
        $null = New-Item -ItemType Directory -Force $moduleDir, (Join-Path $app 'bin')
        Copy-Item -LiteralPath $entry -Destination (Join-Path $app 'bin')
        Set-Content (Join-Path $moduleDir 'Haul.psd1') `
            "@{ RootModule = 'Haul.psm1'; ModuleVersion = '0.0.1'; FunctionsToExport = 'Invoke-Haul' }"
        # Returns each argument as text. A comma list stays one array.
        Set-Content (Join-Path $moduleDir 'Haul.psm1') @'
function Invoke-Haul {
    foreach ($argument in $args) {
        if ($argument -is [array]) { , [string[]]$argument } else { [string]$argument }
    }
}
'@
        $probe = Join-Path $app 'bin\haul.ps1'
    }
    AfterAll {
        Remove-Module Haul -Force -ErrorAction SilentlyContinue
    }

    It 'passes links and flags on as typed, in order' {
        $got = & $probe 'https://example.com/a?x=1&y=%20!^' -o "C:\it's [1] zażółć 日本" -x 4 -ua 'c' -h -H `
            --name=it.zip --disable-ipv6
        $got | Should -BeExactly 'https://example.com/a?x=1&y=%20!^', '-o', "C:\it's [1] zażółć 日本",
            '-x', '4', '-ua', 'c', '-h', '-H', '--name=it.zip', '--disable-ipv6'
    }

    It 'passes a comma list as one argument' {
        $got = @(& $probe --header 'Cookie: a=b', 'X-Test: 1')
        $got.Count | Should -Be 2
        $got[1] | Should -BeExactly 'Cookie: a=b', 'X-Test: 1'
    }

    It 'passes nothing when nothing is given' {
        @(& $probe).Count | Should -Be 0
    }
}

Describe 'bin/haul.ps1 with the real module' {
    BeforeAll {
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
    }
    BeforeEach {
        # Child processes inherit these, so they can't touch the real folders.
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:APPDATA = Join-Path $root 'Roaming'
        $env:LOCALAPPDATA = Join-Path $root 'Local'
    }
    AfterEach {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
    }

    It 'prints the version, run from another folder, without creating the config' {
        Push-Location $TestDrive
        try {
            $output = & $pwsh -NoProfile -File $entry --version
        } finally {
            Pop-Location
        }
        $LASTEXITCODE | Should -Be 0
        $output | Should -BeExactly 'haul 0.1.0'
        "$env:APPDATA\Haul\config.json" | Should -Not -Exist
    }

    It 'shows help with the real paths, under 80 columns: haul <_>' -ForEach '-h', '--help' {
        $output = & $pwsh -NoProfile -File $entry $_
        $LASTEXITCODE | Should -Be 0
        $text = $output -join "`n"
        $text | Should -BeLike "*Quote links with single quotes in PowerShell.*"
        foreach ($path in "$env:APPDATA\Haul\config.json", "$env:LOCALAPPDATA\Haul\logs",
            "$env:LOCALAPPDATA\Haul\state") {
            $output | Should -Contain "  $path"
        }
        foreach ($flag in '--out', '--name', '--referer', '--header', '--connections', '--user-agent',
            '--disable-ipv6', '--allow-html', '--extract', '--help', '--version') {
            @($output -match "^ +(-[a-z]+, +)?$flag(?![\w-])").Count | Should -Be 1 -Because "$flag has one line"
        }
        # The path lines are as long as the user's folders make them.
        $output | Where-Object { $_ -notlike "*$root*" -and $_.Length -ge 80 } | Should -BeNullOrEmpty
        @($output -like "  haul *https://example.com/*").Count | Should -Be 3
    }

    It 'shows help even when the config file is broken' {
        $null = New-Item -ItemType Directory "$env:APPDATA\Haul"
        Set-Content -LiteralPath "$env:APPDATA\Haul\config.json" 'oops'
        $output = & $pwsh -NoProfile -File $entry -h
        $LASTEXITCODE | Should -Be 0
        $output | Should -Contain 'Usage:'
    }

    It 'gives examples that are valid' {
        $examples = & $pwsh -NoProfile -File $entry -h | Where-Object { $_ -match '^  haul .*https:' }
        foreach ($example in $examples) {
            $output = & $pwsh -NoProfile -Command "& '$($entry.Replace("'", "''"))' $($example.Trim().Substring(5))"
            $LASTEXITCODE | Should -Be 0
            $output[-1] | Should -BeExactly 'Downloading is not implemented yet'
        }
    }

    It 'says the menu is not implemented and creates the config' {
        $output = & $pwsh -NoProfile -File $entry
        $LASTEXITCODE | Should -Be 0
        $output | Should -BeExactly 'Menu not implemented yet'
        "$env:APPDATA\Haul\config.json" | Should -Exist
    }

    It 'prints a command that gives the same command when pasted back' {
        $run = "function haul { & '$($entry.Replace("'", "''"))' @args }; "
        $typed = "haul 'https://example.com/a?x=1&y=2' -x 4 -n 'it''s.zip'"
        $first = & $pwsh -NoProfile -Command ($run + $typed)
        $first | Should -BeExactly "haul 'https://example.com/a?x=1&y=2' -n 'it''s.zip' -x '4'",
            'Downloading is not implemented yet'
        $second = & $pwsh -NoProfile -Command ($run + $first[0])
        $second | Should -BeExactly $first
    }

    It 'fails with a clear message for --name with two links' {
        $command = "& '$($entry.Replace("'", "''"))' 'https://example.com/a' 'https://example.com/b' -n x.zip"
        $output = & $pwsh -NoProfile -Command $command 2>&1
        $LASTEXITCODE | Should -Be 1
        "$output" | Should -BeLike '*--name can only be used with exactly one link.*'
        "$output" | Should -Not -BeLike '*not implemented*'
    }

    It "leaves no variables, preferences or output encoding behind in the caller's session" {
        $script = Join-Path $TestDrive 'caller.ps1'
        Set-Content -LiteralPath $script @'
param($Entry)
[Console]::OutputEncoding = [Text.Encoding]::Latin1
$before = $null
$preference = $null
$before = (Get-Variable -Scope Global).Name
$preference = $global:ErrorActionPreference
$null = & $Entry
$added = (Get-Variable -Scope Global).Name | Where-Object { $_ -notin $before -and $_ -ne 'LASTEXITCODE' }
"added: $added"
"preference kept: $($global:ErrorActionPreference -eq $preference)"
"encoding: $([Console]::OutputEncoding.WebName)"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new()
'@
        # Dot-sourced from -Command, so the script's own scope is the global one.
        $command = ". '$($script.Replace("'", "''"))' -Entry '$($entry.Replace("'", "''"))'"
        $output = & $pwsh -NoProfile -Command $command
        $output | Should -Be 'added: ', 'preference kept: True', 'encoding: iso-8859-1'
    }
}
