# AdkResolver.psm1
# Discovers installed Windows ADK roots from the Windows Kits registry.
# Tool-specific modules use this shared inventory to locate ADK executables.

Set-StrictMode -Version 2.0

function Get-InstalledWindowsAdk {
    [CmdletBinding()]
    param()

    $registryViews = if ([Environment]::Is64BitOperatingSystem) {
        @(
            [Microsoft.Win32.RegistryView]::Registry64,
            [Microsoft.Win32.RegistryView]::Registry32
        )
    }
    else {
        @([Microsoft.Win32.RegistryView]::Registry32)
    }

    $adkInstallations = New-Object System.Collections.Generic.List[object]

    foreach ($registryView in $registryViews) {
        $baseKey = $null
        $installedRootsKey = $null

        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                [Microsoft.Win32.RegistryHive]::LocalMachine,
                $registryView
            )

            $installedRootsKey = $baseKey.OpenSubKey(
                'SOFTWARE\Microsoft\Windows Kits\Installed Roots'
            )

            if ($null -eq $installedRootsKey) {
                continue
            }

            $kitsRootValue = $installedRootsKey.GetValue(
                'KitsRoot10',
                $null,
                [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
            )

            if ([string]::IsNullOrWhiteSpace([string]$kitsRootValue)) {
                continue
            }

            $kitsRoot = [Environment]::ExpandEnvironmentVariables([string]$kitsRootValue)

            try {
                $kitsRoot = [System.IO.Path]::GetFullPath($kitsRoot)
            }
            catch {
                continue
            }

            $deploymentToolsPath = Join-Path -Path $kitsRoot -ChildPath 'Assessment and Deployment Kit\Deployment Tools'
            if (-not (Test-Path -LiteralPath $deploymentToolsPath -PathType Container)) {
                continue
            }

            $adkInstallations.Add([PSCustomObject]@{
                KitsRoot            = $kitsRoot
                DeploymentToolsPath = $deploymentToolsPath
                RegistryView        = $registryView.ToString()
                RegistryKey         = 'HKLM\SOFTWARE\Microsoft\Windows Kits\Installed Roots'
            })
        }
        catch {
            # ADK is optional. An inaccessible or malformed registry view is skipped.
            continue
        }
        finally {
            if ($installedRootsKey) {
                $installedRootsKey.Dispose()
            }
            if ($baseKey) {
                $baseKey.Dispose()
            }
        }
    }

    $uniqueInstallations = @{}
    foreach ($installation in $adkInstallations) {
        $key = $installation.DeploymentToolsPath.TrimEnd('\').ToUpperInvariant()
        if (-not $uniqueInstallations.ContainsKey($key)) {
            $uniqueInstallations[$key] = $installation
        }
    }

    foreach ($key in ($uniqueInstallations.Keys | Sort-Object)) {
        $uniqueInstallations[$key]
    }
}

function Get-AdkToolArchitectures {
    [CmdletBinding()]
    param()

    $architecture = $env:PROCESSOR_ARCHITEW6432
    if ([string]::IsNullOrWhiteSpace($architecture)) {
        $architecture = $env:PROCESSOR_ARCHITECTURE
    }

    switch -Regex ($architecture) {
        '^(?i:ARM64)$' { return @('arm64', 'amd64') }
        '^(?i:AMD64|x64)$' { return @('amd64') }
        default { return @('x86') }
    }
}

Export-ModuleMember -Function Get-InstalledWindowsAdk, Get-AdkToolArchitectures
