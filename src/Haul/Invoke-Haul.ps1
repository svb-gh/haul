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
        if ($options.Urls.Count -eq 0) {
            'Menu not implemented yet'
            return
        }
        Test-HaulOptions -Options $options
        if ($options.Urls.Count -gt 1) {
            Write-Warning 'Only the first link is downloaded for now.'
        }

        $result = Use-HaulKeepAwake { Invoke-HaulItem -Options $options -Url $options.Urls[0] }
        switch ($result.Status) {
            'done' { "Done. $($result.Message)" }
            'conflict' { $result.Message }
            'stopped' { "Stopped. $($result.Message)" }
            default { "Failed. $($result.Message)" }
        }
        Invoke-HaulSound -Success ($result.Status -eq 'done')
    } finally {
        [Console]::OutputEncoding = $previousEncoding
    }
}
