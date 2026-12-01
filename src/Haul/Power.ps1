# Keeps the PC awake during downloads.

# Calls the Windows API. Separate, so tests can replace it. Returns 0 if Windows refused.
function Set-HaulExecutionState {
    param([uint32]$Flags)

    if (-not ('Haul.Power' -as [type])) {
        Add-Type -Namespace Haul -Name Power -MemberDefinition @'
[DllImport("kernel32.dll")]
public static extern uint SetThreadExecutionState(uint esFlags);
'@
    }
    [Haul.Power]::SetThreadExecutionState($Flags)
}

function Use-HaulKeepAwake {
    <#
    .SYNOPSIS
    Runs a script block while Windows is asked not to sleep. The screen may still turn off.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][scriptblock]$ScriptBlock)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    # The "u" matters: without it, PowerShell reads 0x80000000 as a negative number.
    $continuous = 0x80000000u
    $systemRequired = 0x00000001u
    # The request belongs to the calling thread, so the block runs here and not in a job.
    if ((Set-HaulExecutionState ($continuous -bor $systemRequired)) -eq 0) {
        Write-Warning "Windows didn't accept the request to stay awake. The PC may go to sleep."
    }
    try {
        & $ScriptBlock
    } finally {
        $null = Set-HaulExecutionState $continuous
    }
}
