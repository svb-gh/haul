function Invoke-Haul {
    <#
    .SYNOPSIS
    Runs Haul with command line arguments. 'haul --help' lists them.
    #>
    # No parameter block: Haul reads the arguments itself (see Options.ps1).
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $previousEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new()

        $bound = ConvertFrom-HaulArguments -Arguments $args
        # Neither needs the config, so both work even when the config file is broken.
        if ($bound.ContainsKey('Help')) {
            Get-HaulHelp
            return
        }
        if ($bound.ContainsKey('Version')) {
            "haul $($MyInvocation.MyCommand.Module.Version)"
            return
        }

        # Loading the config creates it on the first run.
        $options = New-HaulOptions -Config (Get-HaulConfig) -Bound $bound
        if ($args.Count -eq 0) {
            Show-HaulMenu -Options $options
            return
        }
        $fromClipboard = $options.Urls.Count -eq 0
        if ($fromClipboard) {
            $clipboard = Get-HaulClipboardLinks
            if ($clipboard.Links.Count -eq 0 -or $clipboard.NonLinks -ne 0) {
                throw "No links given and the clipboard doesn't contain only links. Run haul without options to open the menu."
            }
            $options.Urls = $clipboard.Links
        }
        Test-HaulOptions -Options $options
        if ($fromClipboard) {
            "Using $($options.Urls.Count) link(s) from the clipboard:"
            $options.Urls
        }
        Invoke-HaulQueue -Options $options
    } finally {
        [Console]::OutputEncoding = $previousEncoding
    }
}
