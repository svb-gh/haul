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
        # The stand-in declares the script's own parameter block, so every parameter is covered.
        $ast = [Management.Automation.Language.Parser]::ParseFile($entry, [ref]$null, [ref]$null)
        Set-Content (Join-Path $moduleDir 'Haul.psm1') @"
function Invoke-Haul {
    [CmdletBinding()]
    $($ast.ParamBlock.Extent.Text)
    `$PSBoundParameters
}
"@
        $probe = Join-Path $app 'bin\haul.ps1'
    }
    AfterAll {
        Remove-Module Haul -Force -ErrorAction SilentlyContinue
    }

    It 'passes several positional values in order' {
        $links = 'https://example.com/a?x=1&y=%20!^', 'https://example.com/b', 'https://example.com/c'
        $got = & $probe $links[0] $links[1] $links[2]
        $got.Url | Should -BeExactly $links
        $got.Keys | Should -Be 'Url'
    }

    It 'passes named parameters, aliases, lists and switches' {
        $got = & $probe 'https://example.com/a' -Out "C:\it's [1] zażółć 日本" -x 4 `
            -Header 'Cookie: a=b', 'X-Test: 1' -DisableIpv6 -AllowHtml
        $got.Url | Should -BeExactly 'https://example.com/a'
        $got.Out | Should -BeExactly "C:\it's [1] zażółć 日本"
        $got.Connections | Should -Be 4
        $got.Header | Should -BeExactly 'Cookie: a=b', 'X-Test: 1'
        $got.DisableIpv6.IsPresent | Should -BeTrue
        $got.AllowHtml.IsPresent | Should -BeTrue
    }

    It 'passes every short alias' {
        $got = & $probe -o 'a' -n 'b' -r 'https://example.com/r' -x 2 -ua 'c' -e 'd' -h
        $got.Keys | Sort-Object | Should -Be 'Connections', 'Extract', 'Help', 'Name', 'Out', 'Referer', 'UserAgent'
        $got.Help.IsPresent | Should -BeTrue
    }

    # With @args, this arrived as a switch that was on, plus a second link "False".
    It 'passes a switch that is explicitly off' {
        $got = & $probe 'https://example.com/a' -DisableIpv6:$false -AllowHtml:$true
        $got.Url | Should -BeExactly 'https://example.com/a'
        $got.DisableIpv6.IsPresent | Should -BeFalse
        $got.AllowHtml.IsPresent | Should -BeTrue
    }

    It 'passes only what was given' {
        $got = & $probe
        $got.Count | Should -Be 0
    }

    It 'passes named parameters given before the links' {
        $got = & $probe -o 'C:\data' 'https://example.com/a' 'https://example.com/b'
        $got.Out | Should -BeExactly 'C:\data'
        $got.Url | Should -BeExactly 'https://example.com/a', 'https://example.com/b'
    }

    It 'keeps a quoted value that starts with a dash as a value' {
        $got = & $probe -Name '-DisableIpv6'
        $got.Name | Should -BeExactly '-DisableIpv6'
        $got.ContainsKey('DisableIpv6') | Should -BeFalse
    }
}

Describe 'bin/haul.ps1 parameters' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force

        # Name, type, aliases and position of every parameter, common ones included.
        function Get-ParameterSummary([Management.Automation.CommandInfo]$Command) {
            $Command.Parameters.Values | Sort-Object Name | ForEach-Object {
                $positions = $_.ParameterSets.Values.Position -join ','
                "$($_.Name) [$($_.ParameterType.Name)] aliases=$($_.Aliases -join ',') position=$positions " +
                    "rest=$($_.ParameterSets.Values.ValueFromRemainingArguments -join ',')"
            }
        }
    }

    It 'are the same as those of Invoke-Haul' {
        Get-ParameterSummary (Get-Command $entry) |
            Should -BeExactly (Get-ParameterSummary (Get-Command Invoke-Haul))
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

    It 'prints the version, run from another folder' {
        Push-Location $TestDrive
        try {
            $output = & $pwsh -NoProfile -File $entry -Version
        } finally {
            Pop-Location
        }
        $LASTEXITCODE | Should -Be 0
        $output | Should -BeExactly 'haul 0.1.0'
    }

    It 'says anything else is not implemented and creates the config: haul <_>' -ForEach @(
        ''
        '-Help'
        "'https://example.com/a' 'https://example.com/b' -o 'C:\data' -DisableIpv6"
    ) {
        $output = & $pwsh -NoProfile -Command "& '$($entry.Replace("'", "''"))' $_"
        $LASTEXITCODE | Should -Be 0
        $output | Should -Be 'Not implemented yet', "Config: $env:APPDATA\Haul\config.json"
        "$env:APPDATA\Haul\config.json" | Should -Exist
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
