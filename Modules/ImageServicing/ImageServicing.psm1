# ImageServicing.psm1
# Safe DISM image mount lifecycle, state inspection, and WIM validation.

Set-StrictMode -Version 2.0

function ConvertTo-WIDNormalizedPath {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "A mount path cannot be empty."
    }

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $pathRoot = [System.IO.Path]::GetPathRoot($fullPath)
    if ($fullPath.Length -gt $pathRoot.Length) {
        $fullPath = $fullPath.TrimEnd([char[]]@('\', '/'))
    }

    return $fullPath
}

function Get-WIDRegisteredMounts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$DismPath
    )

    if (-not (Test-Path -LiteralPath $DismPath -PathType Leaf)) {
        throw "The selected DISM executable is unavailable: '$DismPath'."
    }

    $dismOutput = @(& $DismPath /Get-MountedImageInfo /English 2>&1)
    $dismExitCode = $LASTEXITCODE
    $dismText = $dismOutput | Out-String

    if ($dismExitCode -ne 0) {
        throw "Unable to query DISM mount state. Exit code: $dismExitCode. Manual inspection is required."
    }

    $mountMatches = [regex]::Matches(
        $dismText,
        '(?ms)^\s*Mount Dir\s*:\s*(?<MountDir>[^\r\n]+)(?<Details>.*?)(?=^\s*Mount Dir\s*:|\z)'
    )
    $mountRecords = New-Object System.Collections.Generic.List[object]

    foreach ($match in $mountMatches) {
        $rawMountPath = $match.Groups['MountDir'].Value.Trim()
        if ([string]::IsNullOrWhiteSpace($rawMountPath)) {
            throw "DISM returned an empty mount directory. Manual inspection is required."
        }

        $details = $match.Groups['Details'].Value
        $statusMatch = [regex]::Match($details, '(?im)^\s*Status\s*:\s*(?<Status>[^\r\n]+)')
        $imageMatch = [regex]::Match($details, '(?im)^\s*Image File\s*:\s*(?<ImageFile>[^\r\n]+)')
        $indexMatch = [regex]::Match($details, '(?im)^\s*Image Index\s*:\s*(?<ImageIndex>[^\r\n]+)')

        if (-not $statusMatch.Success) {
            throw "Unable to determine DISM mount status for '$rawMountPath'. Manual inspection is required."
        }

        try {
            $normalizedMountPath = ConvertTo-WIDNormalizedPath -Path $rawMountPath
        }
        catch {
            throw "Unable to normalize DISM mount path '$rawMountPath'. Manual inspection is required."
        }

        $mountRecords.Add([PSCustomObject]@{
            MountPath  = $normalizedMountPath
            RawPath    = $rawMountPath
            ImagePath  = if ($imageMatch.Success) { $imageMatch.Groups['ImageFile'].Value.Trim() } else { "Unknown" }
            ImageIndex = if ($indexMatch.Success) { $indexMatch.Groups['ImageIndex'].Value.Trim() } else { "Unknown" }
            Status     = $statusMatch.Groups['Status'].Value.Trim()
        })
    }

    if ($mountRecords.Count -eq 0 -and $dismText -notmatch '(?i)No mounted images') {
        throw "Unable to interpret DISM mounted image information. Manual inspection is required."
    }

    return $mountRecords.ToArray()
}

function Assert-WIDMountState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DismPath,
        [string]$MountPath,
        [switch]$NoRegisteredMounts,
        [switch]$MustBeMounted,
        [switch]$MustBeUnmounted
    )

    if ($MustBeMounted -and $MustBeUnmounted) {
        throw "MustBeMounted and MustBeUnmounted cannot be used together."
    }

    $mounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)

    if ($NoRegisteredMounts) {
        if ($mounts.Count -gt 0) {
            $details = ($mounts | ForEach-Object {
                "'$($_.MountPath)' (image '$($_.ImagePath)', index $($_.ImageIndex), status '$($_.Status)')"
            }) -join "; "
            throw "DISM already has registered image mount(s): $details. Resolve them manually before continuing."
        }
        return @()
    }

    if ($MustBeMounted -or $MustBeUnmounted) {
        if ([string]::IsNullOrWhiteSpace($MountPath)) {
            throw "MountPath is required when checking a specific mount state."
        }

        $normalizedPath = ConvertTo-WIDNormalizedPath -Path $MountPath
        $matchingMounts = @($mounts | Where-Object {
            $registeredPath = ConvertTo-WIDNormalizedPath -Path $_.MountPath
            $isExactMatch = $registeredPath.Equals($normalizedPath, [System.StringComparison]::OrdinalIgnoreCase)
            $isDescendant = $MustBeUnmounted -and $registeredPath.StartsWith("$normalizedPath\", [System.StringComparison]::OrdinalIgnoreCase)
            $isExactMatch -or $isDescendant
        })

        if ($MustBeMounted -and ($matchingMounts.Count -ne 1 -or $mounts.Count -ne 1 -or $matchingMounts[0].Status -notmatch '^(?i:Ok)$')) {
            throw "DISM does not report exactly one healthy mount at '$normalizedPath'. The mount directory must be preserved for manual inspection."
        }

        if ($MustBeUnmounted -and $matchingMounts.Count -gt 0) {
            throw "DISM still has an image mounted at '$normalizedPath'. The mount directory must be preserved."
        }

        return $matchingMounts
    }

    return $mounts
}

function Invoke-WIDImageOperation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][scriptblock]$PowerShellCommand,
        [Parameter(Mandatory = $true)][string]$DismPath,
        [Parameter(Mandatory = $true)][string[]]$DismArguments,
        [Parameter(Mandatory = $true)][scriptblock]$VerifyCompletion,
        [Parameter(Mandatory = $true)][scriptblock]$VerifySafeToRetry,
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Operation,
        [switch]$UseNativeDism,
        [switch]$AcceptCompletedPowerShellFailure
    )

    if (-not (Test-Path -LiteralPath $DismPath -PathType Leaf)) {
        throw "The selected DISM executable is unavailable: '$DismPath'."
    }

    $powerShellFailure = $null
    if (-not $UseNativeDism) {
        try {
            $null = @(& $PowerShellCommand 2>&1)
        }
        catch {
            $powerShellFailure = $_
        }

        try {
            $powerShellOperationCompleted = [bool](& $VerifyCompletion)
        }
        catch {
            throw "Unable to verify mount state after the PowerShell $Operation attempt. Native fallback was refused: $($_.Exception.Message)"
        }

        if ($powerShellOperationCompleted) {
            if ($null -ne $powerShellFailure -and -not $AcceptCompletedPowerShellFailure) {
                throw "PowerShell $Operation returned an error although DISM no longer reports the mount. The operation result cannot be confirmed; the script will not continue."
            }

            return $true
        }

        if ($null -eq $powerShellFailure) {
            throw "PowerShell $Operation returned without establishing the expected DISM mount state. Native fallback was refused."
        }

        try {
            $safeToRetry = [bool](& $VerifySafeToRetry)
        }
        catch {
            throw "Unable to prove that retrying $Operation is safe. Native fallback was refused: $($_.Exception.Message)"
        }

        if (-not $safeToRetry) {
            throw "PowerShell $Operation failed, and DISM state does not prove that retrying is safe. No native retry was attempted. Original error: $($powerShellFailure.Exception.Message)"
        }
    }

    $nativeOutput = @(& $DismPath @DismArguments 2>&1)
    $nativeExitCode = $LASTEXITCODE
    $nativeText = ($nativeOutput | Out-String).Trim()

    try {
        $operationCompleted = [bool](& $VerifyCompletion)
    }
    catch {
        throw "Native DISM $Operation returned, but its final mount state cannot be verified. Exit code: $nativeExitCode. Manual inspection is required. $($_.Exception.Message)"
    }

    if ($nativeExitCode -notin @(0, 3010)) {
        $outputDetails = if ($nativeText) { " Output: $nativeText" } else { "" }
        throw "Native DISM $Operation failed with exit code $nativeExitCode. Expected final mount state reached: $operationCompleted.$outputDetails"
    }

    if (-not $operationCompleted) {
        throw "Native DISM $Operation returned exit code $nativeExitCode but the expected mount state was not established."
    }

    return $true
}

function Mount-WIDImage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ImagePath,
        [Parameter(Mandatory = $true)][ValidateRange(1, 2147483647)][int]$Index,
        [Parameter(Mandatory = $true)][string]$MountPath,
        [Parameter(Mandatory = $true)][string]$DismPath,
        [bool]$Optimize = $true,
        [switch]$UseNativeDism
    )

    if (-not (Test-Path -LiteralPath $ImagePath -PathType Leaf)) {
        throw "The image file does not exist: '$ImagePath'."
    }

    $imageFile = Get-Item -LiteralPath $ImagePath -ErrorAction Stop
    if ($imageFile.Length -le 0) {
        throw "The image file is empty: '$ImagePath'."
    }

    if (-not (Test-Path -LiteralPath $MountPath -PathType Container)) {
        throw "The dedicated image mount directory does not exist: '$MountPath'."
    }

    $mountDirectory = Get-Item -LiteralPath $MountPath -Force -ErrorAction Stop
    if ($mountDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "'$MountPath' is a reparse point. Refusing to mount an image there."
    }

    if (@(Get-ChildItem -LiteralPath $MountPath -Force -ErrorAction Stop).Count -gt 0) {
        throw "'$MountPath' is not empty. Refusing to reuse a possibly stale mount directory."
    }

    Assert-WIDMountState -DismPath $DismPath -NoRegisteredMounts | Out-Null
    $normalizedMountPath = ConvertTo-WIDNormalizedPath -Path $MountPath
    $normalizedImagePath = ConvertTo-WIDNormalizedPath -Path $ImagePath

    $dismArguments = @('/Mount-Image', "/ImageFile:$ImagePath", "/Index:$Index", "/MountDir:$MountPath")
    if ($Optimize) { $dismArguments += '/Optimize' }

    $powerShellCommand = {
        if ($Optimize) {
            Mount-WindowsImage -ImagePath $ImagePath -Index $Index -Path $MountPath -Optimize -ErrorAction Stop | Out-Null
        }
        else {
            Mount-WindowsImage -ImagePath $ImagePath -Index $Index -Path $MountPath -ErrorAction Stop | Out-Null
        }
    }

    $verifyCompletion = {
        $currentMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
        if ($currentMounts.Count -ne 1) { return $false }
        $currentPath = ConvertTo-WIDNormalizedPath -Path $currentMounts[0].MountPath
        $currentImagePath = $null
        try {
            $currentImagePath = ConvertTo-WIDNormalizedPath -Path $currentMounts[0].ImagePath
        }
        catch {
            return $false
        }

        $reportedIndex = 0
        $hasValidIndex = [int]::TryParse([string]$currentMounts[0].ImageIndex, [ref]$reportedIndex)
        return (
            $currentPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase) -and
            $currentImagePath.Equals($normalizedImagePath, [System.StringComparison]::OrdinalIgnoreCase) -and
            $hasValidIndex -and
            $reportedIndex -eq $Index -and
            $currentMounts[0].Status -match '^(?i:Ok)
    }

    $verifySafeToRetry = {
        $currentMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
        if ($currentMounts.Count -ne 0) { return $false }
        if (-not (Test-Path -LiteralPath $MountPath -PathType Container)) { return $false }
        $currentDirectory = Get-Item -LiteralPath $MountPath -Force -ErrorAction Stop
        if ($currentDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
        return (@(Get-ChildItem -LiteralPath $MountPath -Force -ErrorAction Stop).Count -eq 0)
    }

    Invoke-WIDImageOperation -PowerShellCommand $powerShellCommand -DismPath $DismPath -DismArguments $dismArguments -VerifyCompletion $verifyCompletion -VerifySafeToRetry $verifySafeToRetry -Operation "mount of '$ImagePath' (index $Index)" -UseNativeDism:$UseNativeDism -AcceptCompletedPowerShellFailure | Out-Null
}

function Dismount-WIDImage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$MountPath,
        [Parameter(Mandatory = $true)][string]$DismPath,
        [Parameter(Mandatory = $true)][ValidateSet('Save', 'Discard')][string]$Mode,
        [switch]$UseNativeDism
    )

    $normalizedMountPath = ConvertTo-WIDNormalizedPath -Path $MountPath
    $initialMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
    $matchingMounts = @($initialMounts | Where-Object {
        $_.MountPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase)
    })

    if ($initialMounts.Count -eq 0) {
        if ($Mode -eq 'Discard') {
            # No registered mount is already the requested discard postcondition.
            return $true
        }

        throw "Cannot commit '$normalizedMountPath': DISM does not report the image as mounted. The script cannot confirm that changes were saved."
    }

    if ($initialMounts.Count -ne 1 -or $matchingMounts.Count -ne 1) {
        throw "Refusing to dismount '$normalizedMountPath': DISM reports an unexpected set of registered mounts."
    }

    if ($Mode -eq 'Save' -and $matchingMounts[0].Status -notmatch '^(?i:Ok)$') {
        throw "Refusing to commit '$normalizedMountPath' because DISM reports mount status '$($matchingMounts[0].Status)'. Manual inspection is required."
    }

    $powerShellCommand = {
        if ($Mode -eq 'Save') {
            Dismount-WindowsImage -Path $MountPath -Save -ErrorAction Stop | Out-Null
        }
        else {
            Dismount-WindowsImage -Path $MountPath -Discard -ErrorAction Stop | Out-Null
        }
    }

    $dismAction = if ($Mode -eq 'Save') { '/commit' } else { '/discard' }
    $dismArguments = @('/unmount-image', "/mountdir:$MountPath", $dismAction)

    $verifyCompletion = {
        $currentMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
        return ($currentMounts.Count -eq 0)
    }

    $verifySafeToRetry = {
        $currentMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
        if ($currentMounts.Count -ne 1) { return $false }
        $currentPath = ConvertTo-WIDNormalizedPath -Path $currentMounts[0].MountPath
        return (
            $currentPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase) -and
            $currentMounts[0].Status -match '^(?i:Ok)
    }

    $acceptCompletedPowerShellFailure = ($Mode -eq 'Discard')
    Invoke-WIDImageOperation -PowerShellCommand $powerShellCommand -DismPath $DismPath -DismArguments $dismArguments -VerifyCompletion $verifyCompletion -VerifySafeToRetry $verifySafeToRetry -Operation "$Mode dismount of '$normalizedMountPath'" -UseNativeDism:$UseNativeDism -AcceptCompletedPowerShellFailure:$acceptCompletedPowerShellFailure | Out-Null
}

function Test-WIDImage {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ImagePath)

    if (-not (Test-Path -LiteralPath $ImagePath -PathType Leaf)) {
        throw "WIM validation failed: image file not found at '$ImagePath'."
    }

    $imageFile = Get-Item -LiteralPath $ImagePath -ErrorAction Stop
    if ($imageFile.Length -le 0) {
        throw "WIM validation failed: image file is empty: '$ImagePath'."
    }

    try {
        $imageInfo = @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop)
    }
    catch {
        throw "WIM validation failed for '$ImagePath': $($_.Exception.Message)"
    }

    if ($imageInfo.Count -eq 0) {
        throw "WIM validation failed: Get-WindowsImage returned no images for '$ImagePath'."
    }

    $validatedImages = New-Object System.Collections.Generic.List[object]
    $seenIndexes = @{}
    foreach ($image in $imageInfo) {
        $indexProperty = $image.PSObject.Properties['ImageIndex']
        $nameProperty = $image.PSObject.Properties['ImageName']
        $parsedIndex = 0

        if ($null -eq $indexProperty -or
            -not [int]::TryParse([string]$indexProperty.Value, [ref]$parsedIndex) -or
            $parsedIndex -lt 1) {
            throw "WIM validation failed: invalid image index metadata in '$ImagePath'."
        }

        if ($null -eq $nameProperty -or [string]::IsNullOrWhiteSpace([string]$nameProperty.Value)) {
            throw "WIM validation failed: image $parsedIndex has no image name in '$ImagePath'."
        }

        if ($seenIndexes.ContainsKey([string]$parsedIndex)) {
            throw "WIM validation failed: duplicate image index $parsedIndex in '$ImagePath'."
        }

        $seenIndexes[[string]$parsedIndex] = $true
        $validatedImages.Add([PSCustomObject]@{
            Index = $parsedIndex
            ImageName = [string]$nameProperty.Value
        })
    }

    return $validatedImages.ToArray()
}

function Remove-WIDMountDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$MountPath,
        [Parameter(Mandatory = $true)][string]$DismPath
    )

    if (-not (Test-Path -LiteralPath $MountPath)) { return }

    $mountDirectory = Get-Item -LiteralPath $MountPath -Force -ErrorAction Stop
    if ($mountDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "'$MountPath' became a reparse point. The directory was preserved for manual inspection."
    }

    $normalizedMountPath = ConvertTo-WIDNormalizedPath -Path $MountPath
    $registeredMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)

    foreach ($mount in $registeredMounts) {
        $registeredPath = ConvertTo-WIDNormalizedPath -Path $mount.MountPath
        $isUnderMountRoot = (
            $registeredPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase) -or
            $registeredPath.StartsWith("$normalizedMountPath\", [System.StringComparison]::OrdinalIgnoreCase)
        )
        if ($isUnderMountRoot) {
            throw "A DISM image is still registered under '$normalizedMountPath' at '$registeredPath'. The directory was preserved for manual recovery."
        }
    }

    $remainingItems = @(Get-ChildItem -LiteralPath $MountPath -Force -ErrorAction Stop)
    if ($remainingItems.Count -gt 0) {
        throw "'$MountPath' is not empty after servicing. Its contents were preserved for manual inspection."
    }

    Remove-Item -LiteralPath $MountPath -Force -ErrorAction Stop
}

Export-ModuleMember -Function Get-WIDRegisteredMounts, Assert-WIDMountState, Invoke-WIDImageOperation, Mount-WIDImage, Dismount-WIDImage, Test-WIDImage, Remove-WIDMountDirectory

        )
    }

    $acceptCompletedPowerShellFailure = ($Mode -eq 'Discard')
    Invoke-WIDImageOperation -PowerShellCommand $powerShellCommand -DismPath $DismPath -DismArguments $dismArguments -VerifyCompletion $verifyCompletion -VerifySafeToRetry $verifySafeToRetry -Operation "$Mode dismount of '$normalizedMountPath'" -UseNativeDism:$UseNativeDism -AcceptCompletedPowerShellFailure:$acceptCompletedPowerShellFailure | Out-Null
}

function Test-WIDImage {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ImagePath)

    if (-not (Test-Path -LiteralPath $ImagePath -PathType Leaf)) {
        throw "WIM validation failed: image file not found at '$ImagePath'."
    }

    $imageFile = Get-Item -LiteralPath $ImagePath -ErrorAction Stop
    if ($imageFile.Length -le 0) {
        throw "WIM validation failed: image file is empty: '$ImagePath'."
    }

    try {
        $imageInfo = @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop)
    }
    catch {
        throw "WIM validation failed for '$ImagePath': $($_.Exception.Message)"
    }

    if ($imageInfo.Count -eq 0) {
        throw "WIM validation failed: Get-WindowsImage returned no images for '$ImagePath'."
    }

    $validatedImages = New-Object System.Collections.Generic.List[object]
    $seenIndexes = @{}
    foreach ($image in $imageInfo) {
        $indexProperty = $image.PSObject.Properties['ImageIndex']
        $nameProperty = $image.PSObject.Properties['ImageName']
        $parsedIndex = 0

        if ($null -eq $indexProperty -or
            -not [int]::TryParse([string]$indexProperty.Value, [ref]$parsedIndex) -or
            $parsedIndex -lt 1) {
            throw "WIM validation failed: invalid image index metadata in '$ImagePath'."
        }

        if ($null -eq $nameProperty -or [string]::IsNullOrWhiteSpace([string]$nameProperty.Value)) {
            throw "WIM validation failed: image $parsedIndex has no image name in '$ImagePath'."
        }

        if ($seenIndexes.ContainsKey([string]$parsedIndex)) {
            throw "WIM validation failed: duplicate image index $parsedIndex in '$ImagePath'."
        }

        $seenIndexes[[string]$parsedIndex] = $true
        $validatedImages.Add([PSCustomObject]@{
            Index = $parsedIndex
            ImageName = [string]$nameProperty.Value
        })
    }

    return $validatedImages.ToArray()
}

function Remove-WIDMountDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$MountPath,
        [Parameter(Mandatory = $true)][string]$DismPath
    )

    if (-not (Test-Path -LiteralPath $MountPath)) { return }

    $mountDirectory = Get-Item -LiteralPath $MountPath -Force -ErrorAction Stop
    if ($mountDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "'$MountPath' became a reparse point. The directory was preserved for manual inspection."
    }

    $normalizedMountPath = ConvertTo-WIDNormalizedPath -Path $MountPath
    $registeredMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)

    foreach ($mount in $registeredMounts) {
        $registeredPath = ConvertTo-WIDNormalizedPath -Path $mount.MountPath
        $isUnderMountRoot = (
            $registeredPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase) -or
            $registeredPath.StartsWith("$normalizedMountPath\", [System.StringComparison]::OrdinalIgnoreCase)
        )
        if ($isUnderMountRoot) {
            throw "A DISM image is still registered under '$normalizedMountPath' at '$registeredPath'. The directory was preserved for manual recovery."
        }
    }

    $remainingItems = @(Get-ChildItem -LiteralPath $MountPath -Force -ErrorAction Stop)
    if ($remainingItems.Count -gt 0) {
        throw "'$MountPath' is not empty after servicing. Its contents were preserved for manual inspection."
    }

    Remove-Item -LiteralPath $MountPath -Force -ErrorAction Stop
}

Export-ModuleMember -Function Get-WIDRegisteredMounts, Assert-WIDMountState, Invoke-WIDImageOperation, Mount-WIDImage, Dismount-WIDImage, Test-WIDImage, Remove-WIDMountDirectory

        )
    }

    $verifySafeToRetry = {
        $currentMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
        if ($currentMounts.Count -ne 0) { return $false }
        if (-not (Test-Path -LiteralPath $MountPath -PathType Container)) { return $false }
        $currentDirectory = Get-Item -LiteralPath $MountPath -Force -ErrorAction Stop
        if ($currentDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
        return (@(Get-ChildItem -LiteralPath $MountPath -Force -ErrorAction Stop).Count -eq 0)
    }

    Invoke-WIDImageOperation -PowerShellCommand $powerShellCommand -DismPath $DismPath -DismArguments $dismArguments -VerifyCompletion $verifyCompletion -VerifySafeToRetry $verifySafeToRetry -Operation "mount of '$ImagePath' (index $Index)" -UseNativeDism:$UseNativeDism -AcceptCompletedPowerShellFailure | Out-Null
}

function Dismount-WIDImage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$MountPath,
        [Parameter(Mandatory = $true)][string]$DismPath,
        [Parameter(Mandatory = $true)][ValidateSet('Save', 'Discard')][string]$Mode,
        [switch]$UseNativeDism
    )

    $normalizedMountPath = ConvertTo-WIDNormalizedPath -Path $MountPath
    $initialMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
    $matchingMounts = @($initialMounts | Where-Object {
        $_.MountPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase)
    })

    if ($initialMounts.Count -eq 0) {
        if ($Mode -eq 'Discard') {
            # No registered mount is already the requested discard postcondition.
            return $true
        }

        throw "Cannot commit '$normalizedMountPath': DISM does not report the image as mounted. The script cannot confirm that changes were saved."
    }

    if ($initialMounts.Count -ne 1 -or $matchingMounts.Count -ne 1) {
        throw "Refusing to dismount '$normalizedMountPath': DISM reports an unexpected set of registered mounts."
    }

    if ($Mode -eq 'Save' -and $matchingMounts[0].Status -notmatch '^(?i:Ok)$') {
        throw "Refusing to commit '$normalizedMountPath' because DISM reports mount status '$($matchingMounts[0].Status)'. Manual inspection is required."
    }

    $powerShellCommand = {
        if ($Mode -eq 'Save') {
            Dismount-WindowsImage -Path $MountPath -Save -ErrorAction Stop | Out-Null
        }
        else {
            Dismount-WindowsImage -Path $MountPath -Discard -ErrorAction Stop | Out-Null
        }
    }

    $dismAction = if ($Mode -eq 'Save') { '/commit' } else { '/discard' }
    $dismArguments = @('/unmount-image', "/mountdir:$MountPath", $dismAction)

    $verifyCompletion = {
        $currentMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
        return ($currentMounts.Count -eq 0)
    }

    $verifySafeToRetry = {
        $currentMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)
        if ($currentMounts.Count -ne 1) { return $false }
        $currentPath = ConvertTo-WIDNormalizedPath -Path $currentMounts[0].MountPath
        return (
            $currentPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase) -and
            $currentMounts[0].Status -match '^(?i:Ok)
    }

    $acceptCompletedPowerShellFailure = ($Mode -eq 'Discard')
    Invoke-WIDImageOperation -PowerShellCommand $powerShellCommand -DismPath $DismPath -DismArguments $dismArguments -VerifyCompletion $verifyCompletion -VerifySafeToRetry $verifySafeToRetry -Operation "$Mode dismount of '$normalizedMountPath'" -UseNativeDism:$UseNativeDism -AcceptCompletedPowerShellFailure:$acceptCompletedPowerShellFailure | Out-Null
}

function Test-WIDImage {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ImagePath)

    if (-not (Test-Path -LiteralPath $ImagePath -PathType Leaf)) {
        throw "WIM validation failed: image file not found at '$ImagePath'."
    }

    $imageFile = Get-Item -LiteralPath $ImagePath -ErrorAction Stop
    if ($imageFile.Length -le 0) {
        throw "WIM validation failed: image file is empty: '$ImagePath'."
    }

    try {
        $imageInfo = @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop)
    }
    catch {
        throw "WIM validation failed for '$ImagePath': $($_.Exception.Message)"
    }

    if ($imageInfo.Count -eq 0) {
        throw "WIM validation failed: Get-WindowsImage returned no images for '$ImagePath'."
    }

    $validatedImages = New-Object System.Collections.Generic.List[object]
    $seenIndexes = @{}
    foreach ($image in $imageInfo) {
        $indexProperty = $image.PSObject.Properties['ImageIndex']
        $nameProperty = $image.PSObject.Properties['ImageName']
        $parsedIndex = 0

        if ($null -eq $indexProperty -or
            -not [int]::TryParse([string]$indexProperty.Value, [ref]$parsedIndex) -or
            $parsedIndex -lt 1) {
            throw "WIM validation failed: invalid image index metadata in '$ImagePath'."
        }

        if ($null -eq $nameProperty -or [string]::IsNullOrWhiteSpace([string]$nameProperty.Value)) {
            throw "WIM validation failed: image $parsedIndex has no image name in '$ImagePath'."
        }

        if ($seenIndexes.ContainsKey([string]$parsedIndex)) {
            throw "WIM validation failed: duplicate image index $parsedIndex in '$ImagePath'."
        }

        $seenIndexes[[string]$parsedIndex] = $true
        $validatedImages.Add([PSCustomObject]@{
            Index = $parsedIndex
            ImageName = [string]$nameProperty.Value
        })
    }

    return $validatedImages.ToArray()
}

function Remove-WIDMountDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$MountPath,
        [Parameter(Mandatory = $true)][string]$DismPath
    )

    if (-not (Test-Path -LiteralPath $MountPath)) { return }

    $mountDirectory = Get-Item -LiteralPath $MountPath -Force -ErrorAction Stop
    if ($mountDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "'$MountPath' became a reparse point. The directory was preserved for manual inspection."
    }

    $normalizedMountPath = ConvertTo-WIDNormalizedPath -Path $MountPath
    $registeredMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)

    foreach ($mount in $registeredMounts) {
        $registeredPath = ConvertTo-WIDNormalizedPath -Path $mount.MountPath
        $isUnderMountRoot = (
            $registeredPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase) -or
            $registeredPath.StartsWith("$normalizedMountPath\", [System.StringComparison]::OrdinalIgnoreCase)
        )
        if ($isUnderMountRoot) {
            throw "A DISM image is still registered under '$normalizedMountPath' at '$registeredPath'. The directory was preserved for manual recovery."
        }
    }

    $remainingItems = @(Get-ChildItem -LiteralPath $MountPath -Force -ErrorAction Stop)
    if ($remainingItems.Count -gt 0) {
        throw "'$MountPath' is not empty after servicing. Its contents were preserved for manual inspection."
    }

    Remove-Item -LiteralPath $MountPath -Force -ErrorAction Stop
}

Export-ModuleMember -Function Get-WIDRegisteredMounts, Assert-WIDMountState, Invoke-WIDImageOperation, Mount-WIDImage, Dismount-WIDImage, Test-WIDImage, Remove-WIDMountDirectory

        )
    }

    $acceptCompletedPowerShellFailure = ($Mode -eq 'Discard')
    Invoke-WIDImageOperation -PowerShellCommand $powerShellCommand -DismPath $DismPath -DismArguments $dismArguments -VerifyCompletion $verifyCompletion -VerifySafeToRetry $verifySafeToRetry -Operation "$Mode dismount of '$normalizedMountPath'" -UseNativeDism:$UseNativeDism -AcceptCompletedPowerShellFailure:$acceptCompletedPowerShellFailure | Out-Null
}

function Test-WIDImage {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ImagePath)

    if (-not (Test-Path -LiteralPath $ImagePath -PathType Leaf)) {
        throw "WIM validation failed: image file not found at '$ImagePath'."
    }

    $imageFile = Get-Item -LiteralPath $ImagePath -ErrorAction Stop
    if ($imageFile.Length -le 0) {
        throw "WIM validation failed: image file is empty: '$ImagePath'."
    }

    try {
        $imageInfo = @(Get-WindowsImage -ImagePath $ImagePath -ErrorAction Stop)
    }
    catch {
        throw "WIM validation failed for '$ImagePath': $($_.Exception.Message)"
    }

    if ($imageInfo.Count -eq 0) {
        throw "WIM validation failed: Get-WindowsImage returned no images for '$ImagePath'."
    }

    $validatedImages = New-Object System.Collections.Generic.List[object]
    $seenIndexes = @{}
    foreach ($image in $imageInfo) {
        $indexProperty = $image.PSObject.Properties['ImageIndex']
        $nameProperty = $image.PSObject.Properties['ImageName']
        $parsedIndex = 0

        if ($null -eq $indexProperty -or
            -not [int]::TryParse([string]$indexProperty.Value, [ref]$parsedIndex) -or
            $parsedIndex -lt 1) {
            throw "WIM validation failed: invalid image index metadata in '$ImagePath'."
        }

        if ($null -eq $nameProperty -or [string]::IsNullOrWhiteSpace([string]$nameProperty.Value)) {
            throw "WIM validation failed: image $parsedIndex has no image name in '$ImagePath'."
        }

        if ($seenIndexes.ContainsKey([string]$parsedIndex)) {
            throw "WIM validation failed: duplicate image index $parsedIndex in '$ImagePath'."
        }

        $seenIndexes[[string]$parsedIndex] = $true
        $validatedImages.Add([PSCustomObject]@{
            Index = $parsedIndex
            ImageName = [string]$nameProperty.Value
        })
    }

    return $validatedImages.ToArray()
}

function Remove-WIDMountDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$MountPath,
        [Parameter(Mandatory = $true)][string]$DismPath
    )

    if (-not (Test-Path -LiteralPath $MountPath)) { return }

    $mountDirectory = Get-Item -LiteralPath $MountPath -Force -ErrorAction Stop
    if ($mountDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "'$MountPath' became a reparse point. The directory was preserved for manual inspection."
    }

    $normalizedMountPath = ConvertTo-WIDNormalizedPath -Path $MountPath
    $registeredMounts = @(Get-WIDRegisteredMounts -DismPath $DismPath)

    foreach ($mount in $registeredMounts) {
        $registeredPath = ConvertTo-WIDNormalizedPath -Path $mount.MountPath
        $isUnderMountRoot = (
            $registeredPath.Equals($normalizedMountPath, [System.StringComparison]::OrdinalIgnoreCase) -or
            $registeredPath.StartsWith("$normalizedMountPath\", [System.StringComparison]::OrdinalIgnoreCase)
        )
        if ($isUnderMountRoot) {
            throw "A DISM image is still registered under '$normalizedMountPath' at '$registeredPath'. The directory was preserved for manual recovery."
        }
    }

    $remainingItems = @(Get-ChildItem -LiteralPath $MountPath -Force -ErrorAction Stop)
    if ($remainingItems.Count -gt 0) {
        throw "'$MountPath' is not empty after servicing. Its contents were preserved for manual inspection."
    }

    Remove-Item -LiteralPath $MountPath -Force -ErrorAction Stop
}

Export-ModuleMember -Function Get-WIDRegisteredMounts, Assert-WIDMountState, Invoke-WIDImageOperation, Mount-WIDImage, Dismount-WIDImage, Test-WIDImage, Remove-WIDMountDirectory
