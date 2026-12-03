# OscdimgResolver.psm1
# Resolves oscdimg.exe from installed Windows ADK Deployment Tools.

Set-StrictMode -Version 2.0

$adkResolverPath = Join-Path -Path $PSScriptRoot -ChildPath '..\AdkResolver\AdkResolver.psm1'
if (-not (Test-Path -LiteralPath $adkResolverPath -PathType Leaf)) {
    throw "Required ADK resolver module was not found: '$adkResolverPath'."
}
Import-Module -Name $adkResolverPath -ErrorAction Stop

function Get-OscdimgFileVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    try {
        $fileVersion = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($Path).FileVersion
        $match = [regex]::Match($fileVersion, '\d+(?:\.\d+){1,3}')
        if ($match.Success) {
            return [version]$match.Value
        }
    }
    catch {
        # Version information is optional for locating Oscdimg.
    }

    return $null
}

function Resolve-PreferredOscdimgPath {
    <#
    .SYNOPSIS
        Finds oscdimg.exe in installed Windows ADK Deployment Tools.

    .DESCRIPTION
        Returns the newest discoverable ADK oscdimg.exe, or $null when no
        installed ADK contains the executable. Callers may then use another
        source, such as a previously downloaded copy.
    #>
    [CmdletBinding()]
    param()

    $candidates = foreach ($adk in (Get-InstalledWindowsAdk)) {
        foreach ($architecture in (Get-AdkToolArchitectures)) {
            $candidatePath = Join-Path -Path $adk.DeploymentToolsPath -ChildPath "$architecture\Oscdimg\oscdimg.exe"

            if (-not (Test-Path -LiteralPath $candidatePath -PathType Leaf)) {
                continue
            }

            [PSCustomObject]@{
                Path         = $candidatePath
                Version      = Get-OscdimgFileVersion -Path $candidatePath
                Source       = 'Windows ADK'
                Architecture = $architecture
                KitsRoot     = $adk.KitsRoot
                RegistryView = $adk.RegistryView
            }
        }
    }

    $candidates = @($candidates | Where-Object { $null -ne $_ })
    if ($candidates.Count -eq 0) {
        return $null
    }

    $selected = $candidates |
        Sort-Object -Property @{ Expression = { [bool]$_.Version }; Descending = $true },
                              @{ Expression = { if ($_.Version) { $_.Version } else { [version]'0.0' } }; Descending = $true } |
        Select-Object -First 1

    return [PSCustomObject]@{
        Path        = $selected.Path
        Version     = $selected.Version
        Source      = $selected.Source
        Architecture = $selected.Architecture
        KitsRoot    = $selected.KitsRoot
        Candidates  = $candidates
    }
}

Export-ModuleMember -Function Resolve-PreferredOscdimgPath
