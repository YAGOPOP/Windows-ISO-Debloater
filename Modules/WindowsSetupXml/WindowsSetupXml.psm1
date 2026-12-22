# WindowsSetupXml.psm1
# Loads, updates, validates, and atomically exports Windows unattended setup XML.

Set-StrictMode -Version 2.0

$script:WIDUnattendNamespace = 'urn:schemas-microsoft-com:unattend'
$script:WIDWcmNamespace = 'http://schemas.microsoft.com/WMIConfig/2002/State'
$script:WIDCopilotRemovalCommandLine = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "$ErrorActionPreference=''Stop''; $names = @(Get-AppxPackage -AllUsers -Name ''Microsoft.Copilot'' | Select-Object -ExpandProperty PackageFullName -Unique); foreach ($name in $names) { Remove-AppxPackage -Package $name -AllUsers -ErrorAction Stop }"'

function New-WIDSetupXmlNamespaceManager {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Xml.XmlDocument]$XmlDocument
    )

    $namespaceManager = [System.Xml.XmlNamespaceManager]::new($XmlDocument.NameTable)
    $namespaceManager.AddNamespace('unattend', $script:WIDUnattendNamespace)
    $namespaceManager.AddNamespace('wcm', $script:WIDWcmNamespace)
    return ,$namespaceManager
}

function Import-WIDSetupXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Unattend XML file was not found: '$Path'."
    }

    $xmlDocument = New-Object System.Xml.XmlDocument
    $xmlDocument.PreserveWhitespace = $true
    $xmlDocument.XmlResolver = $null

    $readerSettings = New-Object System.Xml.XmlReaderSettings
    $readerSettings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $readerSettings.XmlResolver = $null
    $xmlReader = $null

    try {
        $xmlReader = [System.Xml.XmlReader]::Create($Path, $readerSettings)
        $xmlDocument.Load($xmlReader)
        return $xmlDocument
    }
    catch {
        throw "Failed to load unattend XML from '$Path': $($_.Exception.Message)"
    }
    finally {
        if ($null -ne $xmlReader) {
            $xmlReader.Dispose()
        }
    }
}

function Test-WIDUnattendXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNull()]
        [System.Xml.XmlDocument]$XmlDocument
    )

    $root = $XmlDocument.DocumentElement
    if ($null -eq $root -or
        $root.LocalName -ne 'unattend' -or
        $root.NamespaceURI -ne $script:WIDUnattendNamespace) {
        throw "Invalid unattend XML: the document root must be '{urn:schemas-microsoft-com:unattend}unattend'."
    }

    $namespaceManager = New-WIDSetupXmlNamespaceManager -XmlDocument $XmlDocument
    $settingsNodes = $XmlDocument.SelectNodes('/unattend:unattend/unattend:settings', $namespaceManager)
    if ($settingsNodes.Count -eq 0) {
        throw 'Invalid unattend XML: at least one settings element is required.'
    }

    foreach ($settingsNode in $settingsNodes) {
        if ([string]::IsNullOrWhiteSpace($settingsNode.GetAttribute('pass'))) {
            throw 'Invalid unattend XML: every settings element must have a pass attribute.'
        }

        $componentNodes = $settingsNode.SelectNodes('unattend:component', $namespaceManager)
        foreach ($componentNode in $componentNodes) {
            if ([string]::IsNullOrWhiteSpace($componentNode.GetAttribute('name'))) {
                throw 'Invalid unattend XML: every component element must have a name attribute.'
            }
        }
    }

    return $true
}

function Add-WIDUnattendFirstLogonCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNull()]
        [System.Xml.XmlDocument]$XmlDocument
    )

    $null = Test-WIDUnattendXml -XmlDocument $XmlDocument
    $namespaceManager = New-WIDSetupXmlNamespaceManager -XmlDocument $XmlDocument
    $root = $XmlDocument.DocumentElement

    $oobeSettingsNodes = $XmlDocument.SelectNodes(
        '/unattend:unattend/unattend:settings[@pass="oobeSystem"]',
        $namespaceManager
    )
    if ($oobeSettingsNodes.Count -gt 1) {
        throw 'Cannot add FirstLogonCommands: multiple oobeSystem settings elements were found.'
    }

    if ($oobeSettingsNodes.Count -eq 0) {
        $oobeSettings = $XmlDocument.CreateElement('settings', $script:WIDUnattendNamespace)
        $oobeSettings.SetAttribute('pass', 'oobeSystem')
        $null = $root.AppendChild($oobeSettings)
    }
    else {
        $oobeSettings = $oobeSettingsNodes.Item(0)
    }

    $shellSetupNodes = $oobeSettings.SelectNodes(
        'unattend:component[@name="Microsoft-Windows-Shell-Setup"]',
        $namespaceManager
    )
    if ($shellSetupNodes.Count -gt 1) {
        throw 'Cannot add FirstLogonCommands: multiple Microsoft-Windows-Shell-Setup components were found in oobeSystem.'
    }

    if ($shellSetupNodes.Count -eq 0) {
        $shellSetup = $XmlDocument.CreateElement('component', $script:WIDUnattendNamespace)
        $shellSetup.SetAttribute('name', 'Microsoft-Windows-Shell-Setup')

        # Reuse component identity metadata already present in the answer file.
        $metadataSource = $XmlDocument.SelectSingleNode(
            '/unattend:unattend/unattend:settings/unattend:component[1]',
            $namespaceManager
        )
        $metadataNames = @('processorArchitecture', 'publicKeyToken', 'language', 'versionScope')
        foreach ($metadataName in $metadataNames) {
            $metadataValue = if ($null -ne $metadataSource) { $metadataSource.GetAttribute($metadataName) } else { '' }
            if ([string]::IsNullOrWhiteSpace($metadataValue)) {
                switch ($metadataName) {
                    'processorArchitecture' { $metadataValue = 'amd64' }
                    'publicKeyToken' { $metadataValue = '31bf3856ad364e35' }
                    'language' { $metadataValue = 'neutral' }
                    'versionScope' { $metadataValue = 'nonSxS' }
                }
            }
            $shellSetup.SetAttribute($metadataName, $metadataValue)
        }

        $null = $oobeSettings.AppendChild($shellSetup)
    }
    else {
        $shellSetup = $shellSetupNodes.Item(0)
    }

    # Make the WCM prefix available where the wcm:action attribute is written.
    if ($shellSetup.GetNamespaceOfPrefix('wcm') -ne $script:WIDWcmNamespace) {
        $wcmDeclaration = $XmlDocument.CreateAttribute(
            'xmlns',
            'wcm',
            'http://www.w3.org/2000/xmlns/'
        )
        $wcmDeclaration.Value = $script:WIDWcmNamespace
        $null = $shellSetup.Attributes.SetNamedItem($wcmDeclaration)
    }

    $firstLogonCommands = $shellSetup.SelectSingleNode('unattend:FirstLogonCommands', $namespaceManager)
    if ($null -eq $firstLogonCommands) {
        $firstLogonCommands = $XmlDocument.CreateElement('FirstLogonCommands', $script:WIDUnattendNamespace)
        $null = $shellSetup.AppendChild($firstLogonCommands)
    }

    $description = 'WID: Remove Microsoft Copilot App'
    $commandLine = $script:WIDCopilotRemovalCommandLine
    $synchronousCommands = $firstLogonCommands.SelectNodes('unattend:SynchronousCommand', $namespaceManager)

    foreach ($existingCommand in $synchronousCommands) {
        $existingCommandLine = $existingCommand.SelectSingleNode('unattend:CommandLine', $namespaceManager)
        if ($null -ne $existingCommandLine -and $existingCommandLine.InnerText -ceq $commandLine) {
            return $false
        }
    }

    $usedOrders = @()
    foreach ($existingCommand in $synchronousCommands) {
        $orderNode = $existingCommand.SelectSingleNode('unattend:Order', $namespaceManager)
        if ($null -eq $orderNode) {
            continue
        }

        $parsedOrder = 0
        if ([int]::TryParse($orderNode.InnerText, [ref]$parsedOrder) -and
            $parsedOrder -ge 1 -and $parsedOrder -le 500) {
            $usedOrders += $parsedOrder
        }
    }

    $availableOrder = 0
    for ($candidateOrder = 1; $candidateOrder -le 500; $candidateOrder++) {
        if ($usedOrders -notcontains $candidateOrder) {
            $availableOrder = $candidateOrder
            break
        }
    }

    if ($availableOrder -eq 0) {
        throw 'Cannot add FirstLogonCommands: all Order values from 1 through 500 are already in use.'
    }

    $commandElement = $XmlDocument.CreateElement('SynchronousCommand', $script:WIDUnattendNamespace)
    $actionAttribute = $XmlDocument.CreateAttribute('wcm', 'action', $script:WIDWcmNamespace)
    $actionAttribute.Value = 'add'
    $null = $commandElement.Attributes.Append($actionAttribute)

    $orderElement = $XmlDocument.CreateElement('Order', $script:WIDUnattendNamespace)
    $orderElement.InnerText = [string]$availableOrder
    $null = $commandElement.AppendChild($orderElement)

    $descriptionElement = $XmlDocument.CreateElement('Description', $script:WIDUnattendNamespace)
    $descriptionElement.InnerText = $description
    $null = $commandElement.AppendChild($descriptionElement)

    $commandLineElement = $XmlDocument.CreateElement('CommandLine', $script:WIDUnattendNamespace)
    $commandLineElement.InnerText = $commandLine
    $null = $commandElement.AppendChild($commandLineElement)

    $null = $firstLogonCommands.AppendChild($commandElement)
    return $true
}

function Export-WIDSetupXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNull()]
        [System.Xml.XmlDocument]$XmlDocument,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    $null = Test-WIDUnattendXml -XmlDocument $XmlDocument
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $directoryPath = [System.IO.Path]::GetDirectoryName($fullPath)

    if (-not (Test-Path -LiteralPath $directoryPath -PathType Container)) {
        throw "Unattend XML destination directory does not exist: '$directoryPath'."
    }
    if (Test-Path -LiteralPath $fullPath -PathType Container) {
        throw "Unattend XML destination path is a directory: '$fullPath'."
    }

    $temporaryPath = Join-Path -Path $directoryPath -ChildPath ('.wid-setupxml-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    $writer = $null

    try {
        $writerSettings = New-Object System.Xml.XmlWriterSettings
        $writerSettings.Encoding = New-Object System.Text.UTF8Encoding($false)
        $writerSettings.Indent = $false
        $writerSettings.OmitXmlDeclaration = $false
        $writerSettings.CloseOutput = $true

        $writer = [System.Xml.XmlWriter]::Create($temporaryPath, $writerSettings)
        $XmlDocument.Save($writer)
        $writer.Flush()
        $writer.Dispose()
        $writer = $null

        # Parse and validate the temporary output before publishing it.
        $roundTripDocument = Import-WIDSetupXml -Path $temporaryPath
        $null = Test-WIDUnattendXml -XmlDocument $roundTripDocument

        if ([System.IO.File]::Exists($fullPath)) {
            [System.IO.File]::Replace($temporaryPath, $fullPath, $null)
        }
        else {
            [System.IO.File]::Move($temporaryPath, $fullPath)
        }

        return $fullPath
    }
    catch {
        throw "Failed to export unattend XML to '$fullPath': $($_.Exception.Message)"
    }
    finally {
        if ($null -ne $writer) {
            $writer.Dispose()
        }
        if ([System.IO.File]::Exists($temporaryPath)) {
            [System.IO.File]::Delete($temporaryPath)
        }
    }
}

Export-ModuleMember -Function Import-WIDSetupXml, Export-WIDSetupXml, Add-WIDUnattendFirstLogonCommand, Test-WIDUnattendXml
