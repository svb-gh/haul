# The sound at the end of a run.

# Separate, so tests can replace it and stay quiet.
function Start-HaulSystemSound {
    param([ValidateSet('Asterisk', 'Hand')][string]$Name)

    [System.Media.SystemSounds]::$Name.Play()
}

function Invoke-HaulSound {
    <#
    .SYNOPSIS
    Plays the success or failure sound, unless 'sound' is false in the config. Never throws.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][bool]$Success)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    try {
        if ((Get-HaulConfig).sound) {
            Start-HaulSystemSound ($Success ? 'Asterisk' : 'Hand')
        }
    } catch {
        # A missing sound must never change how a run ends.
        Write-Verbose "Couldn't play the sound: $($_.Exception.Message)"
    }
}
