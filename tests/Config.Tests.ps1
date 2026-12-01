#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force

    function Set-TestConfig([string]$Json) {
        [IO.File]::WriteAllText((Get-HaulPaths).ConfigFile, $Json)
    }

    # Asked through another API than the module uses.
    $downloadsFolder = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path
}

Describe 'Get-HaulConfig' {
    BeforeAll {
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
    }
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:APPDATA = Join-Path $root 'Roaming'
        $env:LOCALAPPDATA = Join-Path $root 'Local'
        $configFile = (Get-HaulPaths).ConfigFile
    }
    AfterEach {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
    }

    Context 'without a config file' {
        It 'writes exactly the defaults from the plan' {
            $null = Get-HaulConfig
            $expected = '{"downloadDir":null,"connections":16,"sound":true,"disableIpv6":true,"userAgent":null,' +
                '"retry":{"attempts":4,"waitSeconds":[15,60,180]},"stallMinutes":5,"extractor":null}'
            Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json | ConvertTo-Json -Depth 5 -Compress |
                Should -BeExactly $expected
        }

        It 'writes indented UTF-8 without a byte order mark' {
            $null = Get-HaulConfig
            [IO.File]::ReadAllBytes($configFile)[0] | Should -Be ([byte][char]'{')
            @(Get-Content -LiteralPath $configFile).Count | Should -BeGreaterThan 10
        }

        It 'returns the defaults' {
            $config = Get-HaulConfig
            $config.connections | Should -Be 16
            $config.sound | Should -BeTrue
            $config.disableIpv6 | Should -BeTrue
            $config.userAgent | Should -BeNullOrEmpty
            $config.retry.attempts | Should -Be 4
            $config.retry.waitSeconds | Should -Be 15, 60, 180
            $config.stallMinutes | Should -Be 5
            $config.extractor | Should -BeNullOrEmpty
            $config.downloadDir | Should -Be $downloadsFolder
        }
    }

    Context 'with a config file' {
        It 'adds missing keys, also nested ones, and leaves the file alone' {
            $json = '{ "connections": 4, "retry": { "attempts": 2 } }'
            Set-TestConfig $json
            $config = Get-HaulConfig -WarningVariable warnings
            $config.connections | Should -Be 4
            $config.retry.attempts | Should -Be 2
            $config.retry.waitSeconds | Should -Be 15, 60, 180
            $config.stallMinutes | Should -Be 5
            $config.downloadDir | Should -Be $downloadsFolder
            $warnings | Should -BeNullOrEmpty
            [IO.File]::ReadAllText($configFile) | Should -BeExactly $json
        }

        It 'keeps a downloadDir from the file, in any language' {
            Set-TestConfig (@{ downloadDir = 'C:\pobrane [zażółć] 日本' } | ConvertTo-Json)
            (Get-HaulConfig).downloadDir | Should -BeExactly 'C:\pobrane [zażółć] 日本'
        }

        It 'reads a file with a byte order mark' {
            [IO.File]::WriteAllText($configFile, '{ "connections": 3 }', [Text.UTF8Encoding]::new($true))
            (Get-HaulConfig).connections | Should -Be 3
        }

        It 'keeps a one-item waitSeconds list as a list' {
            Set-TestConfig '{ "retry": { "waitSeconds": [0.5] } }'
            $waits = (Get-HaulConfig).retry.waitSeconds
            $waits -is [array] | Should -BeTrue
            $waits | Should -Be 0.5
        }

        It 'accepts the limit <_>' -ForEach @(
            '{ "connections": 1 }'
            '{ "connections": 16 }'
            '{ "stallMinutes": 1 }'
            '{ "retry": { "attempts": 1 } }'
            '{ "retry": { "attempts": 20 } }'
        ) {
            Set-TestConfig $_
            { Get-HaulConfig } | Should -Not -Throw
        }

        It 'warns about the unknown key <Key>' -ForEach @(
            @{ Key = 'colour'; Json = '{ "colour": "red" }' }
            @{ Key = 'retry.forever'; Json = '{ "retry": { "forever": true } }' }
        ) {
            Set-TestConfig $Json
            $config = Get-HaulConfig -WarningVariable warnings -WarningAction SilentlyContinue
            $config.connections | Should -Be 16
            @($warnings).Count | Should -Be 1
            "$warnings" | Should -BeLike "*'$Key'*$configFile*"
        }

        It 'rejects <Json>' -ForEach @(
            @{ Key = 'connections'; Json = '{ "connections": 0 }' }
            @{ Key = 'connections'; Json = '{ "connections": 17 }' }
            @{ Key = 'connections'; Json = '{ "connections": 2.5 }' }
            @{ Key = 'connections'; Json = '{ "connections": "8" }' }
            @{ Key = 'connections'; Json = '{ "connections": null }' }
            @{ Key = 'stallMinutes'; Json = '{ "stallMinutes": 0 }' }
            @{ Key = 'stallMinutes'; Json = '{ "stallMinutes": true }' }
            @{ Key = 'retry'; Json = '{ "retry": 3 }' }
            @{ Key = 'retry'; Json = '{ "retry": null }' }
            @{ Key = 'retry.attempts'; Json = '{ "retry": { "attempts": 0 } }' }
            @{ Key = 'retry.attempts'; Json = '{ "retry": { "attempts": 21 } }' }
            @{ Key = 'retry.waitSeconds'; Json = '{ "retry": { "waitSeconds": [] } }' }
            @{ Key = 'retry.waitSeconds'; Json = '{ "retry": { "waitSeconds": 15 } }' }
            @{ Key = 'retry.waitSeconds'; Json = '{ "retry": { "waitSeconds": [15, 0] } }' }
            @{ Key = 'retry.waitSeconds'; Json = '{ "retry": { "waitSeconds": [-1] } }' }
            @{ Key = 'retry.waitSeconds'; Json = '{ "retry": { "waitSeconds": ["15"] } }' }
            @{ Key = 'retry.waitSeconds'; Json = '{ "retry": { "waitSeconds": [null] } }' }
            @{ Key = 'downloadDir'; Json = '{ "downloadDir": 5 }' }
            @{ Key = 'downloadDir'; Json = '{ "downloadDir": "" }' }
            @{ Key = 'sound'; Json = '{ "sound": "false" }' }
            @{ Key = 'disableIpv6'; Json = '{ "disableIpv6": 1 }' }
            @{ Key = 'userAgent'; Json = '{ "userAgent": false }' }
            @{ Key = 'extractor'; Json = '{ "extractor": [] }' }
        ) {
            Set-TestConfig $Json
            { Get-HaulConfig } | Should -Throw "*$configFile*'$Key' must be*"
        }

        It 'rejects invalid JSON and names the file and the key' {
            Set-TestConfig '{ "connections": oops }'
            { Get-HaulConfig } | Should -Throw "*$configFile*valid JSON*connections*"
        }

        It 'rejects a file that is not a JSON object: <_>' -ForEach '', '   ', 'null', '5', '[]', '[{}]' {
            Set-TestConfig $_
            { Get-HaulConfig } | Should -Throw "*$configFile*"
        }
    }
}
