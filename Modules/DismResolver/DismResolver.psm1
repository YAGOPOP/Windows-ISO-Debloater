# DismResolver.psm1
# Resolves the preferred native DISM executable using the shared ADK inventory.

Set-StrictMode -Version 2.0

$adkResolverPath = Join-Path -Path $PSScriptRoot -ChildPath '..\AdkResolver\AdkResolver.psm1'
if (-not (Test-Path -LiteralPath $adkResolverPath -PathType Leaf)) {
    throw "Required ADK resolver module was not found: '$adkResolverPath'."
}
Import-Module -Name $adkResolverPath -ErrorAction Stop

function ConvertTo-DismFileVersion {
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
        # An unreadable version makes this candidate ineligible.
    }

    return $null
}

function Resolve-PreferredDismPath {
    [CmdletBinding()]
    param()

    $systemDismDirectory = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        'Sysnative'
    }
    else {
        'System32'
    }

    $systemDism = Join-Path -Path $env:windir -ChildPath (Join-Path -Path $systemDismDirectory -ChildPath 'dism.exe')
    if (-not (Test-Path -LiteralPath $systemDism -PathType Leaf)) {
        throw "The inbox DISM executable was not found at '$systemDism'."
    }

    $systemVersion = ConvertTo-DismFileVersion -Path $systemDism
    if (-not $systemVersion) {
        throw "Unable to determine the inbox DISM file version: '$systemDism'."
    }

    $adkCandidates = foreach ($adk in (Get-InstalledWindowsAdk)) {
        foreach ($architecture in (Get-AdkToolArchitectures)) {
            $candidatePath = Join-Path -Path $adk.DeploymentToolsPath -ChildPath "$architecture\DISM\dism.exe"
            if (-not (Test-Path -LiteralPath $candidatePath -PathType Leaf)) {
                continue
            }

            $candidateVersion = ConvertTo-DismFileVersion -Path $candidatePath
            if (-not $candidateVersion) {
                continue
            }

            [PSCustomObject]@{
                Path         = $candidatePath
                Version      = $candidateVersion
                Source       = 'Windows ADK'
                Architecture = $architecture
                KitsRoot     = $adk.KitsRoot
                RegistryView = $adk.RegistryView
            }
        }
    }

    $adkCandidates = @($adkCandidates | Where-Object { $null -ne $_ })
    $newestAdk = $adkCandidates |
        Sort-Object -Property Version -Descending |
        Select-Object -First 1

    if ($newestAdk -and $newestAdk.Version -gt $systemVersion) {
        return [PSCustomObject]@{
            Path          = $newestAdk.Path
            Version       = $newestAdk.Version
            Source        = $newestAdk.Source
            SystemPath    = $systemDism
            SystemVersion = $systemVersion
            AdkCandidates = @($adkCandidates)
        }
    }

    return [PSCustomObject]@{
        Path          = $systemDism
        Version       = $systemVersion
        Source        = 'Windows inbox'
        SystemPath    = $systemDism
        SystemVersion = $systemVersion
        AdkCandidates = @($adkCandidates)
    }
}

Export-ModuleMember -Function Resolve-PreferredDismPath
