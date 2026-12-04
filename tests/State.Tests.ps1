#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
    $savedAppData = $env:APPDATA
    $savedLocalAppData = $env:LOCALAPPDATA

    function Get-TestOptions([hashtable]$Bound = @{}) {
        $config = [pscustomobject]@{
            downloadDir = Join-Path $TestDrive 'files'; connections = 16; disableIpv6 = $true; userAgent = $null
        }
        New-HaulOptions -Config $config -Bound $Bound
    }

    function New-TestItem([string]$Url = 'https://example.com/file.bin', [hashtable]$Bound = @{}) {
        New-HaulItemState -Options (Get-TestOptions $Bound) -Url $Url
    }

    function Get-StateFile($Item) { Join-Path (Get-HaulPaths).StateDir "$($Item.Id).json" }
}

AfterAll {
    $env:APPDATA = $savedAppData
    $env:LOCALAPPDATA = $savedLocalAppData
}

Describe 'Item state' {
    BeforeEach {
        # A new profile for each test, with brackets and non-English letters in its path.
        $profileDir = Join-Path $TestDrive "it's [1] zażółć $([guid]::NewGuid().ToString('N'))"
        $env:APPDATA = Join-Path $profileDir 'Roaming'
        $env:LOCALAPPDATA = Join-Path $profileDir 'Local'
    }

    Context 'New-HaulItemState' {
        It 'describes a new item without saving or creating anything' {
            $item = New-TestItem
            $item.Id | Should -MatchExactly '^\d{8}-\d{6}-[a-z0-9]{4}$'
            $item.Status | Should -BeExactly 'queued'
            $item.Number | Should -BeNullOrEmpty
            $item.Attempts | Should -Be 0
            $item.Destination | Should -BeExactly (Join-Path $TestDrive 'files')
            $item.PartialDir | Should -BeExactly (Join-Path $item.Destination ".haul\$($item.Id)")
            $item.Aria2Log | Should -BeExactly (Join-Path $env:LOCALAPPDATA "Haul\logs\$($item.Id).log")
            $item.HaulLog | Should -BeExactly (Join-Path $env:LOCALAPPDATA "Haul\logs\$($item.Id).haul.log")
            $item.Created.Kind | Should -Be 'Utc'
            @($item.PSObject.Properties.Name) | Should -BeExactly @(
                'Id', 'Url', 'Number', 'Options', 'Destination', 'PartialDir', 'Status', 'Attempts', 'LastError',
                'LastCategory', 'Created', 'Updated', 'Aria2Log', 'HaulLog', 'File')
            Test-Path -LiteralPath (Get-StateFile $item) | Should -BeFalse
            Test-Path -LiteralPath $item.PartialDir | Should -BeFalse
        }

        It "keeps every option except the list of links" {
            $options = Get-TestOptions @{ Urls = [string[]]('https://example.com/a', 'https://example.com/b') }
            $item = New-HaulItemState -Options $options -Url 'https://example.com/a'
            @($item.Options.PSObject.Properties.Name) |
                Should -BeExactly @($options.PSObject.Properties.Name | Where-Object { $_ -ne 'Urls' })
            ($item | ConvertTo-Json -Depth 5) | Should -Not -BeLike '*example.com/b*'
        }

        It 'makes a relative destination absolute' {
            Push-Location -LiteralPath $TestDrive
            try {
                $item = New-TestItem -Bound @{ Out = '.\sub' }
            } finally {
                Pop-Location
            }
            $item.Destination | Should -BeExactly (Join-Path (Get-Item -LiteralPath $TestDrive).FullName 'sub')
        }
    }

    Context 'saving and loading' {
        It 'gives back every value, with its type' {
            $url = 'https://example.com/get?a=1&b=%20x&c=''q''&d="r"'
            $item = New-TestItem -Url $url -Bound @{
                Name = 'zażółć 日本 [1].bin'; Referer = 'https://example.com/page'
                Headers = [string[]]'Cookie: a=b'; Connections = 3; AllowHtml = $true
            }
            $item.Status = 'conflict'
            $item.Attempts = 2
            $item.LastError = "two`nlines"
            $item.LastCategory = 'ok'
            $item.File = Join-Path $item.PartialDir 'file.bin'
            Save-HaulItemState -Item $item

            $loaded = Get-HaulItemState -Id $item.Id
            ($loaded | ConvertTo-Json -Depth 5) | Should -BeExactly ($item | ConvertTo-Json -Depth 5)
            $loaded.Url | Should -BeExactly $url
            $loaded.Attempts | Should -BeOfType [int]
            $loaded.Options.Connections | Should -BeOfType [int]
            $loaded.Created | Should -BeOfType [datetime]
            $loaded.Created | Should -Be $item.Created
            $loaded.Created.Kind | Should -Be 'Utc'
            , $loaded.Options.Headers | Should -BeOfType [string[]]
            , $loaded.Options.Defaults.Headers | Should -BeOfType [string[]]
        }

        It 'gives options that build the same aria2 arguments, with <Count> headers' -ForEach @(
            @{ Count = 0; Headers = [string[]]@() }
            @{ Count = 1; Headers = [string[]]'A: 1' }
            @{ Count = 2; Headers = [string[]]('A: 1', 'B: 2') }
        ) {
            $item = New-TestItem -Bound @{ Headers = $Headers }
            Save-HaulItemState -Item $item
            $rest = @{ Url = $item.Url; PartialDir = 'C:\data\part'; LogFile = 'C:\data\aria2.txt' }
            $before = Get-Aria2Arguments -Options $item.Options @rest
            $loaded = (Get-HaulItemState -Id $item.Id).Options
            $loaded.Headers.Count | Should -Be $Count
            Get-Aria2Arguments -Options $loaded @rest | Should -BeExactly $before
        }

        It 'moves Updated forward and keeps Created' {
            $item = New-TestItem
            $created = $item.Created
            Start-Sleep -Milliseconds 20
            Save-HaulItemState -Item $item
            $item.Created | Should -Be $created
            $item.Updated | Should -BeGreaterThan $created
        }

        It 'replaces the old state and leaves no .tmp file' {
            $item = New-TestItem
            Save-HaulItemState -Item $item
            $item.Status = 'failed'
            Save-HaulItemState -Item $item
            (Get-HaulItemState -Id $item.Id).Status | Should -BeExactly 'failed'
            @([IO.Directory]::GetFiles((Get-HaulPaths).StateDir) | Split-Path -Leaf) |
                Should -BeExactly "$($item.Id).json"
        }

        It 'keeps the old state readable if it stops between writing and moving' {
            $item = New-TestItem
            $item.Status = 'failed'
            Save-HaulItemState -Item $item
            Mock -ModuleName Haul Move-HaulStateFile { throw 'crash' }
            $item.Status = 'stopped'
            { Save-HaulItemState -Item $item } | Should -Throw 'crash'

            Test-Path -LiteralPath "$(Get-StateFile $item).tmp" | Should -BeTrue
            (Get-HaulItemState -Id $item.Id).Status | Should -BeExactly 'failed'
            @(Get-HaulUnfinishedItems).Status | Should -BeExactly 'failed'
        }

        It 'returns nothing for an unknown ID' {
            Get-HaulItemState -Id '20260101-000000-abcd' | Should -BeNullOrEmpty
        }
    }

    Context 'Get-HaulUnfinishedItems' {
        BeforeAll {
            function Save-TestItem([string]$Status, [int]$Day) {
                $item = New-TestItem
                $item.Status = $Status
                $item.Created = [datetime]::new(2026, 1, $Day, 12, 0, 0, [DateTimeKind]::Utc)
                Save-HaulItemState -Item $item
                $item.Id
            }
        }

        It 'returns nothing when there are no state files' {
            @(Get-HaulUnfinishedItems).Count | Should -Be 0
        }

        It 'returns failed, stopped and conflict items, oldest first' {
            $third = Save-TestItem 'failed' 9
            $null = Save-TestItem 'queued' 1
            $first = Save-TestItem 'conflict' 2
            $null = Save-TestItem 'downloading' 3
            $second = Save-TestItem 'stopped' 5
            $null = Save-TestItem 'done' 4
            (Get-HaulUnfinishedItems).Id | Should -BeExactly $first, $second, $third
        }

        It 'warns about a damaged file, keeps it and returns the others' {
            $good = Save-TestItem 'failed' 1
            $damaged = Join-Path (Get-HaulPaths).StateDir 'damaged.json'
            Set-Content -LiteralPath $damaged '{ oops'
            $output = @(Get-HaulUnfinishedItems 3>&1)
            "$($output[0])" | Should -BeLike "*Couldn't read the state file*damaged.json*"
            $output[1].Id | Should -BeExactly $good
            $output.Count | Should -Be 2
            Test-Path -LiteralPath $damaged | Should -BeTrue
        }
    }

    Context 'Remove-HaulItemState' {
        It 'deletes the state file and a leftover .tmp, and nothing else' {
            $item = New-TestItem
            $other = New-TestItem
            Save-HaulItemState -Item $item
            Save-HaulItemState -Item $other
            Set-Content -LiteralPath "$(Get-StateFile $item).tmp" 'x'
            Write-HaulLog -Item $item -Message 'kept'
            Remove-HaulItemState -Id $item.Id
            @([IO.Directory]::GetFiles((Get-HaulPaths).StateDir) | Split-Path -Leaf) |
                Should -BeExactly "$($other.Id).json"
            Test-Path -LiteralPath $item.HaulLog | Should -BeTrue
        }

        It "doesn't fail when there is no state file" {
            { Remove-HaulItemState -Id '20260101-000000-abcd' } | Should -Not -Throw
        }
    }

    Context 'Write-HaulLog' {
        It 'adds UTF-8 lines with the time, one per message' {
            $item = New-TestItem
            Write-HaulLog -Item $item -Message 'zażółć 日本'
            Write-HaulLog -Item $item -Message "two`r`nlines"
            $lines = [IO.File]::ReadAllLines($item.HaulLog, [Text.UTF8Encoding]::new($false, $true))
            $lines.Count | Should -Be 2
            $time = '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}  '
            $lines[0] | Should -MatchExactly "${time}zażółć 日本$"
            $lines[1] | Should -MatchExactly "${time}two lines$"
        }

        It "warns, and doesn't throw, when the log can't be written" {
            $item = New-TestItem
            $item.HaulLog = Join-Path $TestDrive 'no such folder\x.haul.log'
            $output = Write-HaulLog -Item $item -Message 'x' 3>&1
            "$output" | Should -BeLike "Couldn't write the log*"
        }
    }
}
