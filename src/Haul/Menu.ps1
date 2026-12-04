function Read-HaulMenuLinks {
    param($InputProvider)

    Write-Host 'Paste links, one per line. Empty line to finish:'
    while ($true) {
        $line = ([string]$InputProvider.ReadLine()).Trim()
        if ($line.Length -eq 0) { return }
        $link = ConvertTo-HaulLink $line
        if ($link) {
            $link
        } else {
            Write-Host 'Ignored a line that is not an HTTP or HTTPS link.'
        }
    }
}

function Edit-HaulMenuHeaders {
    param([string[]]$Headers, $InputProvider)

    for ($i = 0; $i -lt $Headers.Count; $i++) {
        Write-Host "  $($i + 1)  $($Headers[$i])"
    }
    Write-Host '[+] Add header, number to remove, [-] Clear, Enter to keep'
    $choice = $InputProvider.ReadLine()
    if ($choice -eq '+') {
        Write-Host 'Header (Name: value)'
        $header = $InputProvider.ReadLine()
        $Headers
        if ($header) { $header }
    } elseif ($choice -and $choice -ne '-') {
        $index = 0
        if (-not [int]::TryParse($choice, [ref]$index) -or $index -lt 1 -or $index -gt $Headers.Count) {
            throw 'Choose a header number from the list.'
        }
        for ($i = 0; $i -lt $Headers.Count; $i++) {
            if ($i -ne $index - 1) { $Headers[$i] }
        }
    } elseif (-not $choice) {
        $Headers
    }
}

function Edit-HaulMenuOptions {
    param($Options, $InputProvider, [Collections.Generic.HashSet[string]]$ClipboardLinks)

    while ($true) {
        $fields = [ordered]@{
            '1' = @('Out', 'Destination')
            '2' = @('Name', 'File name')
            '3' = @('Referer', 'Referer')
            '4' = @('Headers', 'Headers')
            '5' = @('Connections', 'Connections')
            '6' = @('UserAgent', 'User-Agent')
            '7' = @('DisableIpv6', 'Disable IPv6')
            '8' = @('AllowHtml', 'Allow HTML')
            '9' = @('Extract', 'Extract to')
        }
        # Audio files are named after their titles.
        if ($Options.Urls.Count -ne 1 -or $Options.Audio) { $fields.Remove('2') }
        foreach ($number in $fields.Keys) {
            $key, $label = $fields[$number]
            $value = if ($key -eq 'Headers') { $Options.Headers.Count } else { $Options.$key }
            if ($null -eq $value) { $value = '(empty)' }
            Write-Host "  $number  ${label}: $value"
        }
        Write-Host '[D] Remove a link  [Enter] Back'

        $pressed = $InputProvider.ReadKey()
        switch ($pressed.Key) {
            { $_ -in 'Enter', 'Escape' } { return }
            'D' {
                for ($i = 0; $i -lt $Options.Urls.Count; $i++) {
                    Write-Host "  $($i + 1)  $($Options.Urls[$i])"
                }
                Write-Host 'Link number to remove (Enter to keep all)'
                $choice = $InputProvider.ReadLine()
                if (-not $choice) { continue }
                $index = 0
                if (-not [int]::TryParse($choice, [ref]$index) -or $index -lt 1 -or $index -gt $Options.Urls.Count) {
                    Write-Host 'Choose a link number from the list.'
                    continue
                }
                $removed = $Options.Urls[$index - 1]
                $null = $ClipboardLinks.Remove($removed)
                $Options.Urls = [string[]]@($Options.Urls | Where-Object { $_ -cne $removed })
                if ($Options.Urls.Count -eq 0) { $Options.Name = $null }
                continue
            }
        }
        $number = [string]$pressed.KeyChar
        if (-not $fields.Contains($number)) { continue }

        $key, $label = $fields[$number]
        try {
            if ($key -eq 'Headers') {
                $value = [string[]]@(Edit-HaulMenuHeaders -Headers $Options.Headers -InputProvider $InputProvider)
            } else {
                $current = $Options.$key
                if ($null -eq $current) { $current = '(empty)' }
                $hint = 'Enter to keep, - to reset'
                if ($key -eq 'Extract') { $hint = 'Enter to turn off' }
                if ($Options.$key -is [bool]) { $hint = "true/false, $hint" }
                Write-Host "$label [$current] ($hint)"
                $value = $InputProvider.ReadLine()
                if ($key -eq 'Extract' -and [string]::IsNullOrWhiteSpace($value)) {
                    $value = $null
                } elseif (-not $value) {
                    continue
                } elseif ($value -eq '-') {
                    $value = $Options.Defaults.$key
                } elseif ($key -eq 'Connections') {
                    $integer = 0
                    if (-not [int]::TryParse($value, [ref]$integer)) {
                        throw 'Connections must be a whole number from 1 to 16.'
                    }
                    $value = $integer
                } elseif ($Options.$key -is [bool]) {
                    $boolean = $false
                    if (-not [bool]::TryParse($value, [ref]$boolean)) {
                        throw "$label must be true or false."
                    }
                    $value = $boolean
                }
            }
            $candidate = $Options.PSObject.Copy()
            $candidate.$key = $value
            Test-HaulOptions -Options $candidate
            $Options.$key = $value
        } catch {
            Write-Host $_.Exception.Message
        }
    }
}

function Show-HaulMenu {
    param([Parameter(Mandatory)]$Options, $InputProvider)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    if ($null -eq $InputProvider) {
        $InputProvider = [pscustomobject]@{}
        $InputProvider | Add-Member ScriptMethod ReadKey { [Console]::ReadKey($true) }
        $InputProvider | Add-Member ScriptMethod ReadLine { Read-Host }
    }

    $continue = $false
    Show-HaulUnfinishedMenu -InputProvider $InputProvider -Continue ([ref]$continue)
    if (-not $continue) { return }

    $Options.Urls = (Get-HaulClipboardLinks).Links
    $clipboardLinks = [Collections.Generic.HashSet[string]]::new($Options.Urls, [StringComparer]::Ordinal)
    if ($Options.Urls.Count -eq 0) {
        $Options.Urls = [string[]]@(Read-HaulMenuLinks $InputProvider | Select-Object -Unique)
        if ($Options.Urls.Count -eq 0) {
            Write-Host 'No links.'
            return
        }
    }

    while ($true) {
        $clipboardCount = $clipboardLinks.Count
        if ($Options.Urls.Count -eq 0) {
            Write-Host 'No links.'
        } else {
            $source = if ($clipboardCount -eq 0) { 'typed' }
                elseif ($clipboardCount -eq $Options.Urls.Count) { 'from clipboard' } else { 'mixed' }
            Write-Host "Links ($source):"
            $width = try { [Console]::WindowWidth } catch { 0 }
            if ($width -le 0) { $width = 80 }
            for ($i = 0; $i -lt $Options.Urls.Count; $i++) {
                $prefix = "  $($i + 1)  "
                $available = [Math]::Max(1, $width - $prefix.Length)
                $link = $Options.Urls[$i]
                if ($link.Length -gt $available) {
                    $left = [int][Math]::Ceiling(($available - 1) / 2)
                    $right = $available - 1 - $left
                    $link = $link.Substring(0, $left) + '…' + $link.Substring($link.Length - $right)
                }
                Write-Host "$prefix$link"
            }
        }
        $extract = if ($Options.Extract) { $Options.Extract } else { 'off' }
        $audio = if ($Options.Audio) { 'on' } else { 'off' }
        Write-Host ("Destination: $($Options.Out)   Connections: $($Options.Connections)   " +
            "Extract: $extract   Audio: $audio")
        if ($Options.Urls.Count -gt 0) { Write-Host "Command: $(Format-HaulCommand -Options $Options)" }
        Write-Host ''
        Write-Host '[Enter] Start  [A] Add links  [E] Edit options  [U] Audio  [Q] Quit'

        switch ($InputProvider.ReadKey().Key) {
            'Enter' {
                if ($Options.Urls.Count -eq 0) { continue }
                try {
                    Test-HaulOptions -Options $Options
                } catch {
                    Write-Host $_.Exception.Message
                    continue
                }
                Invoke-HaulQueue -Options $Options
                return
            }
            'A' {
                $added = @(Read-HaulMenuLinks $InputProvider)
                $Options.Urls = [string[]]@(($Options.Urls + $added) | Select-Object -Unique)
                # A file name belongs to a run with exactly one link.
                if ($Options.Urls.Count -gt 1) { $Options.Name = $null }
            }
            'E' { Edit-HaulMenuOptions -Options $Options -InputProvider $InputProvider -ClipboardLinks $clipboardLinks }
            'U' {
                $Options.Audio = -not $Options.Audio
                if ($Options.Audio) { $Options.Name = $null }
            }
            { $_ -in 'Q', 'Escape' } { return }
        }
    }
}
