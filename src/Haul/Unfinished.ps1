function Format-HaulPartialSize {
    param($Item)

    $size = [long]0
    if ([IO.Directory]::Exists($Item.PartialDir)) {
        foreach ($path in Get-PartialFile $Item.PartialDir) {
            $file = [IO.FileInfo]::new($path)
            if ($file.Exists) { $size += $file.Length }
        }
    }
    switch ($size) {
        { $_ -ge 1GB } { return '{0:0.0} GB' -f ($size / 1GB) }
        { $_ -ge 1MB } { return '{0:0.0} MB' -f ($size / 1MB) }
        { $_ -ge 1KB } { return '{0:0.0} KB' -f ($size / 1KB) }
        default { "$size B" }
    }
}

function Remove-HaulPartialDownload {
    param($Item, $InputProvider)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    Write-Host "$($Item.PartialDir) ($(Format-HaulPartialSize $Item))"
    Write-Host 'Delete partial data? [y/N]'
    if (([string]$InputProvider.ReadLine()).Trim() -ne 'y') { return }

    # State files are user-editable. Only delete the item's own folder under .haul.
    if ($Item.Id -cnotmatch '^\d{8}-\d{6}-[a-z0-9]{4}\z') {
        throw 'Invalid item ID. The partial folder was kept.'
    }
    $expected = Get-HaulPartialDir -Destination $Item.Destination -ItemId $Item.Id
    $actual = [IO.Path]::GetFullPath($Item.PartialDir)
    if ($actual -ne [IO.Path]::GetFullPath($expected)) {
        throw 'The state points outside the expected partial folder. The partial folder was kept.'
    }
    foreach ($path in [IO.Path]::GetDirectoryName($actual), $actual) {
        if ((Test-Path -LiteralPath $path) -and
            ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'The partial folder or its parent is a filesystem link. The partial folder was kept.'
        }
    }
    if ([IO.Directory]::Exists($actual)) { [IO.Directory]::Delete($actual, $true) }
    Remove-HaulItemState -Id $Item.Id
}

function Show-HaulUnfinishedMenu {
    param($InputProvider, [ref]$Continue)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    while ($true) {
        $items = @(Get-HaulUnfinishedItems)
        if ($items.Count -eq 0) {
            $Continue.Value = $true
            return
        }

        Write-Host 'Unfinished downloads:'
        for ($i = 0; $i -lt $items.Count; $i++) {
            $item = $items[$i]
            $name = Get-HaulDownloadName $item.Url $item.Options.Name
            $hint = if ($item.Status -eq 'conflict') { 'file ready, destination exists' }
                elseif ($item.LastCategory -eq 'expired?') { 'link may have expired' }
            Write-Host ('  {0}  {1,-8}  {2}   {3} partial   {4}' -f
                ($i + 1), $item.Status, $name, (Format-HaulPartialSize $item), $hint)
        }
        $select = if ($items.Count -gt 9) { '[1-9] or [Enter] Choose one' } else { '[1-9] Choose one' }
        Write-Host "[R] Resume all  $select  [S] Skip for now  [D] Discard..."
        $choice = $InputProvider.ReadKey()
        if ($choice.Key -eq 'S') {
            $Continue.Value = $true
            return
        }
        $stopped = $false
        if ($choice.Key -eq 'R') {
            Invoke-HaulQueue -Items $items -Stopped ([ref]$stopped)
            if (-not $stopped) {
                Write-Host 'Then continue with links from the clipboard? [Y/n]'
                $Continue.Value = ([string]$InputProvider.ReadLine()).Trim() -in '', 'y'
            }
            return
        }

        $number = [string]$choice.KeyChar
        if ($choice.Key -eq 'D' -or ($choice.Key -eq 'Enter' -and $items.Count -gt 9)) {
            Write-Host 'Choose an item number (Enter to go back):'
            $number = $InputProvider.ReadLine()
        }
        $index = 0
        if (-not [int]::TryParse($number, [ref]$index) -or $index -lt 1 -or $index -gt $items.Count) { continue }
        $item = $items[$index - 1]
        $action = $choice.Key
        if ($action -ne 'D') {
            Write-Host '[R] Resume  [N] New link  [D] Discard  [B] Back'
            $action = $InputProvider.ReadKey().Key
        }
        switch ($action) {
            'R' { Invoke-HaulQueue -Items $item -Stopped ([ref]$stopped) }
            'N' {
                Write-Host 'Get a fresh link the same way as before.'
                Write-Host 'New link (Enter to go back):'
                $url = ([string]$InputProvider.ReadLine()).Trim()
                if (-not $url) { continue }
                $uri = $null
                if ($url -notmatch '^https?://\S+\z' -or
                    -not [uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri)) {
                    Write-Host 'Enter a valid HTTP or HTTPS link.'
                    continue
                }
                Invoke-HaulQueue -Items $item -NewUrl $url -Stopped ([ref]$stopped)
            }
            'D' {
                try {
                    Remove-HaulPartialDownload -Item $item -InputProvider $InputProvider
                } catch {
                    Write-Host $_.Exception.Message
                }
            }
        }
        if ($stopped) { return }
    }
}
