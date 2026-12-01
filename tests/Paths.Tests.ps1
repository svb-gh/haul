#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\Haul\Haul.psd1') -Force
}

Describe 'Get-HaulPaths' {
    BeforeAll {
        $savedAppData = $env:APPDATA
        $savedLocalAppData = $env:LOCALAPPDATA
    }
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:APPDATA = Join-Path $root 'Roaming'
        $env:LOCALAPPDATA = Join-Path $root 'Local'
    }
    AfterEach {
        $env:APPDATA = $savedAppData
        $env:LOCALAPPDATA = $savedLocalAppData
    }

    It 'returns the paths from the plan' {
        $paths = Get-HaulPaths
        $paths.ConfigFile | Should -Be "$env:APPDATA\Haul\config.json"
        $paths.StateDir | Should -Be "$env:LOCALAPPDATA\Haul\state"
        $paths.LogDir | Should -Be "$env:LOCALAPPDATA\Haul\logs"
    }

    It 'creates the folders, but not the config file' {
        $paths = Get-HaulPaths
        Split-Path $paths.ConfigFile | Should -Exist
        $paths.StateDir | Should -Exist
        $paths.LogDir | Should -Exist
        $paths.ConfigFile | Should -Not -Exist
    }

    It 'fails when <_> is empty' -ForEach 'APPDATA', 'LOCALAPPDATA' {
        Set-Item "Env:$_" ''
        { Get-HaulPaths } | Should -Throw "*$_ is not set*"
    }
}

Describe 'Get-HaulPartialDir' {
    It 'is .haul\<id> inside the destination' {
        Get-HaulPartialDir -Destination 'C:\data' -ItemId 'abc' | Should -Be 'C:\data\.haul\abc'
    }

    It 'handles a trailing backslash, a drive root and unusual characters' {
        Get-HaulPartialDir -Destination 'C:\data\' -ItemId 'abc' | Should -Be 'C:\data\.haul\abc'
        Get-HaulPartialDir -Destination 'C:\' -ItemId 'abc' | Should -Be 'C:\.haul\abc'
        Get-HaulPartialDir -Destination "C:\it's [1] zażółć 日本" -ItemId 'abc' |
            Should -Be "C:\it's [1] zażółć 日本\.haul\abc"
    }

    It "doesn't need the destination or its drive to exist" {
        $letter = [char[]](68..90) | Where-Object { -not (Test-Path "${_}:\") } | Select-Object -First 1
        Get-HaulPartialDir -Destination "${letter}:\missing" -ItemId 'abc' |
            Should -Be "${letter}:\missing\.haul\abc"
    }
}

Describe 'New-HaulItemId' {
    It 'is a timestamp and 4 random lowercase letters or digits' {
        $before = Get-Date
        $id = New-HaulItemId
        $id | Should -MatchExactly '^\d{8}-\d{6}-[a-z0-9]{4}$'
        $time = [datetime]::ParseExact($id.Substring(0, 15), 'yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
        $time | Should -BeGreaterOrEqual $before.AddSeconds(-1)
        $time | Should -BeLessOrEqual (Get-Date).AddSeconds(1)
    }

    It 'differs between calls' {
        $ids = 1..20 | ForEach-Object { New-HaulItemId }
        @($ids | Sort-Object -Unique).Count | Should -Be 20
    }

    It 'uses the Gregorian year in every culture' {
        $saved = [cultureinfo]::CurrentCulture
        try {
            [cultureinfo]::CurrentCulture = [cultureinfo]'th-TH'
            (New-HaulItemId).Substring(0, 4) |
                Should -Be ([datetime]::Now.Year.ToString([cultureinfo]::InvariantCulture))
        } finally {
            [cultureinfo]::CurrentCulture = $saved
        }
    }
}
