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
        $version = (Import-PowerShellDataFile (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1')).ModuleVersion
        $output | Should -BeExactly "haul $version"
        "$env:APPDATA\Haul\config.json" | Should -Not -Exist
    }

    # The manifest is the only place the version is set; a release without notes is a mistake.
    It 'has a changelog entry for the manifest version' {
        $version = (Import-PowerShellDataFile (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1')).ModuleVersion
        $version | Should -Match '^\d+\.\d+\.\d+$'
        $changelog = Get-Content -Raw (Join-Path $PSScriptRoot '..\CHANGELOG.md')
        $changelog | Should -Match "(?m)^## \[$([regex]::Escape($version))\] - \d{4}-\d{2}-\d{2}$"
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
            '--disable-ipv6', '--enable-ipv6', '--allow-html', '--extract', '--audio', '--help',
                '--version') {
            @($output -match "^ +(-[a-z]+, +)?$flag(?![\w-])").Count | Should -Be 1 -Because "$flag has one line"
        }
        # The path lines are as long as the user's folders make them.
        $output | Where-Object { $_ -notlike "*$root*" -and $_.Length -ge 80 } | Should -BeNullOrEmpty
        @($output -like "  haul *https://example.com/*").Count | Should -Be 4
    }

    It 'shows help even when the config file is broken' {
        $null = New-Item -ItemType Directory "$env:APPDATA\Haul"
        Set-Content -LiteralPath "$env:APPDATA\Haul\config.json" 'oops'
        $output = & $pwsh -NoProfile -File $entry -h
        $LASTEXITCODE | Should -Be 0
        $output | Should -Contain 'Usage:'
    }

    It 'gives examples that are valid' {
        $examples = @(& $pwsh -NoProfile -File $entry -h | Where-Object { $_ -match '^  haul .*https:' })
        $examples.Count | Should -Be 4
        Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
        # Reads each example as PowerShell would, but checks it instead of downloading.
        function haul {
            $bound = ConvertFrom-HaulArguments -Arguments $args
            $config = [pscustomobject]@{ downloadDir = 'C:\data'; connections = 16; disableIpv6 = $true; userAgent = $null }
            Test-HaulOptions (New-HaulOptions -Config $config -Bound $bound)
        }
        foreach ($example in $examples) {
            { Invoke-Expression $example } | Should -Not -Throw
        }
    }

    It 'opens the menu and creates the config with no arguments' {
        $command = @"
function global:Get-Clipboard { param([switch]`$Raw) '' }
function global:Read-Host { '' }
& '$($entry.Replace("'", "''"))'
"@
        $output = & $pwsh -NoProfile -Command $command
        $LASTEXITCODE | Should -Be 0
        $output | Should -Contain 'Paste links, one per line. Empty line to finish:'
        $output | Should -Contain 'No links.'
        "$env:APPDATA\Haul\config.json" | Should -Exist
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
$null = & $Entry --version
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
