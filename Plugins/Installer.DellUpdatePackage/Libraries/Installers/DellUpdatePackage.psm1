# SPDX-License-Identifier: Apache-2.0
# Dell Update Package (DUP) static wrapper analysis, independently derived from
# Command Update 4.1/5.7 and catalog-derived DUPFramework media. CLI reference:
# https://www.dell.com/support/manuals/en-us/dell-update-packages
#
# PE sections (.rsrc: DUPFramework identity and elevation manifest)
# +-- overlay: ZIP (older media) or 7z (current media)
# |   +-- Mup.xml: selected executable, commands, parameters, inventory
# |   +-- package.xml: SoftwareComponent applicability/release metadata
# |   `-- configured executable and support files
# `-- padding/trailer and optional WIN_CERTIFICATE (outside archive)
#
# 7z signature header, archive-relative offsets, little-endian integers:
# 0x00/6: 37 7A BC AF 27 1C; 0x06/2: version; 0x08/4: start-header CRC;
# 0x0C/8: next-header offset; 0x14/8: next-header size; 0x1C/4: header CRC.
# ZIP local-header magic: 50 4B 03 04. Older DUP central-directory offsets
# can be file-absolute and include the PE stub. Shared archive readers resolve
# these ranges. MUP packagingtype describes the vendor package, not the outer
# container. MUP inventory identities do not necessarily describe visible ARP.

function Read-DellUpdatePackageXml {
  <#
  .SYNOPSIS
    Parse bounded XML without DTDs or external resource resolution.
  .PARAMETER Bytes
    Caller-owned XML bytes, including an optional encoding declaration.
  #>
  param ([Parameter(Mandatory)][byte[]]$Bytes)
  if ($Bytes.Length -gt 4194304) { throw 'Dell package XML exceeds the 4 MiB limit.' }
  return , (Read-InstallerXmlDocument -Bytes $Bytes -MaximumBytes 4194304 -MaximumCharacters 4194304)
}

function Get-DellUpdatePackageChildElement {
  param ([AllowNull()][Xml.XmlNode]$Node, [Parameter(Mandatory)][string]$LocalName)
  if ($null -eq $Node) { return $null }
  foreach ($Child in $Node.ChildNodes) {
    if ($Child.NodeType -eq [Xml.XmlNodeType]::Element -and $Child.LocalName -ceq $LocalName) { return $Child }
  }
  return $null
}

function Get-DellUpdatePackageXmlText {
  <#
  .SYNOPSIS
    Read an optional child without StrictMode-sensitive XML adapters.
  .PARAMETER Node
    Configuration element to inspect.
  .PARAMETER LocalName
    Direct child element local name.
  #>
  param ([AllowNull()][Xml.XmlNode]$Node, [Parameter(Mandatory)][string]$LocalName)
  $Child = Get-DellUpdatePackageChildElement -Node $Node -LocalName $LocalName
  if ($Child) { return $Child.InnerText.Trim() }
}

function ConvertTo-DellUpdatePackageArgument {
  <#
  .SYNOPSIS
    Render literal MUP vendor options while preserving container quoting.
  .PARAMETER Node
    vendoroption, container, optionvalue, or containervalue XML node.
  .PARAMETER Depth
    Internal recursion bound for nested containers.
  #>
  param ([Parameter(Mandatory)][Xml.XmlNode]$Node, [int]$Depth = 0)
  if ($Depth -gt 8) { throw 'Dell MUP option nesting exceeds the limit.' }
  if ($Node.LocalName -cnotin @('optionvalue', 'containervalue', 'container', 'vendoroption', 'parametermapping')) { throw "Unsupported Dell MUP command element '$($Node.LocalName)'." }
  if ($Node.LocalName -cin @('optionvalue', 'containervalue')) {
    $Token = $Node.GetAttribute('switch') + $Node.InnerText.Trim()
    if ($Node.GetAttribute('requiresvalue') -ieq 'true') {
      $Quote = $Node.GetAttribute('enclose')
      $Token += $Node.GetAttribute('valuedelimiter') + $Quote + '<VALUE>' + $Quote
    }
    return $Token
  }
  if ($Node.LocalName -ceq 'container') {
    $Prefix = $null
    $Children = [Collections.Generic.List[string]]::new()
    foreach ($Child in $Node.ChildNodes) {
      if ($Child.NodeType -ne [Xml.XmlNodeType]::Element) { continue }
      if ($null -eq $Prefix -and $Child.LocalName -ceq 'containervalue') { $Prefix = $Child; continue }
      if ($Child.LocalName -cne 'containervalue') { $Children.Add((ConvertTo-DellUpdatePackageArgument -Node $Child -Depth ($Depth + 1))) }
    }
    if (-not $Prefix) { throw 'Dell MUP option container has no containervalue.' }
    $Quote = $Prefix.GetAttribute('enclose')
    return $Prefix.GetAttribute('switch') + $Prefix.InnerText.Trim() + $Prefix.GetAttribute('valuedelimiter') + $Quote + ($Children -join ' ') + $Quote
  }
  $Parts = [Collections.Generic.List[string]]::new()
  foreach ($Child in $Node.ChildNodes) {
    if ($Child.NodeType -eq [Xml.XmlNodeType]::Element) { $Parts.Add((ConvertTo-DellUpdatePackageArgument -Node $Child -Depth ($Depth + 1))) }
  }
  return ($Parts -join ' ')
}

function ConvertFrom-DellUpdatePackageConfiguration {
  <#
  .SYNOPSIS
    Decode Mup.xml selection, commands, inventory, and vendor return mappings.
  .PARAMETER Content
    Bounded MUP XML text. Referenced files are never fetched or executed.
  .OUTPUTS
    Configuration facts. VendorReturnCodes belong to the nested executable,
    not the outer DUP process. Inventory remains separate from visible ARP.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)][string]$Content)
  if ($Content.Length -gt 4194304) { throw 'Dell MUP text exceeds the limit.' }
  # A text caller has already decoded the document; normalize its declaration
  # before the secure byte reader so UTF-16 declarations do not corrupt UTF-8.
  $Content = $Content.TrimStart([char]0xFEFF) -replace '^\s*<\?xml[^?]*\?>', ''
  ConvertFrom-DellUpdatePackageXml -Document (Read-DellUpdatePackageXml -Bytes ([Text.Encoding]::UTF8.GetBytes($Content)))
}

function ConvertFrom-DellUpdatePackageXml {
  <#
  .SYNOPSIS
    Project a parsed MUP document without reparsing its bytes.
  .PARAMETER Document
    Validated, bounded XML document.
  #>
  param ([Parameter(Mandatory)][Xml.XmlDocument]$Document)
  $Root = $Document.DocumentElement
  if ($Root.LocalName -cne 'MUPDefinition' -or $Root.NamespaceURI -cne 'http://schemas.dell.com/openmanage/cm/2/0/mupdefinition.xsd') { throw 'The XML is not a supported Dell MUPDefinition.' }
  $Package = $null
  $Executable = $null
  $ExecutableCount = 0
  $BehaviorsNode = $null
  $ParametersNode = $null
  $ReturnCodesNode = $null
  $InventoryNode = $null
  foreach ($Child in $Root.ChildNodes) {
    if ($Child.NodeType -ne [Xml.XmlNodeType]::Element) { continue }
    switch -CaseSensitive ($Child.LocalName) {
      'packageinformation' { if ($null -eq $Package) { $Package = $Child } }
      'executable' { $ExecutableCount++; if ($null -eq $Executable) { $Executable = $Child } }
      'behaviors' { if ($null -eq $BehaviorsNode) { $BehaviorsNode = $Child } }
      'parameters' { if ($null -eq $ParametersNode) { $ParametersNode = $Child } }
      'returncodes' { if ($null -eq $ReturnCodesNode) { $ReturnCodesNode = $Child } }
      'inventorymetadata' { if ($null -eq $InventoryNode) { $InventoryNode = $Child } }
    }
  }
  $ExecutableNameCount = 0
  $ExecutableName = $null
  if ($Executable) {
    foreach ($Child in $Executable.ChildNodes) {
      if ($Child.NodeType -eq [Xml.XmlNodeType]::Element -and $Child.LocalName -ceq 'executablename') {
        $ExecutableNameCount++
        if ($null -eq $ExecutableName) { $ExecutableName = $Child.InnerText.Trim() }
      }
    }
  }
  if ($ExecutableCount -ne 1 -or $ExecutableNameCount -ne 1) { throw 'Dell MUP has no unique configured execution route.' }
  if (-not $Package -or [string]::IsNullOrWhiteSpace($ExecutableName)) { throw 'Dell MUP lacks packageinformation or a configured executable.' }
  $null = Resolve-SafeExtractionPath -DestinationPath ([IO.Path]::GetTempPath()) -RelativePath $ExecutableName

  $Behaviors = [Collections.Generic.List[object]]::new()
  if ($BehaviorsNode) {
    foreach ($Node in $BehaviorsNode.ChildNodes) {
      if ($Node.NodeType -ne [Xml.XmlNodeType]::Element -or $Node.LocalName -cne 'behavior') { continue }
      $Arguments = $null
      $UnresolvedReason = $null
      try {
        $ArgParts = [Collections.Generic.List[string]]::new()
        foreach ($ArgChild in $Node.ChildNodes) {
          if ($ArgChild.NodeType -eq [Xml.XmlNodeType]::Element) { $ArgParts.Add((ConvertTo-DellUpdatePackageArgument -Node $ArgChild)) }
        }
        $Arguments = $ArgParts -join ' '
      } catch { $UnresolvedReason = $_.Exception.Message }
      $Behaviors.Add([pscustomobject]@{ Name = $Node.GetAttribute('name'); Arguments = $Arguments; UnresolvedReason = $UnresolvedReason; Xml = $Node.OuterXml })
    }
  }
  $Unattended = @($Behaviors | Where-Object Name -CEQ 'unattended')

  $SupportedOS = [Collections.Generic.List[object]]::new()
  $OsNode = Get-DellUpdatePackageChildElement -Node $Package -LocalName 'supportedoperatingsystems'
  if ($OsNode) {
    foreach ($Child in $OsNode.ChildNodes) {
      if ($Child.NodeType -eq [Xml.XmlNodeType]::Element) {
        $SupportedOS.Add([pscustomobject]@{ Name = $Child.GetAttribute('name'); Architecture = $Child.GetAttribute('architecture') })
      }
    }
  }

  $Parameters = [Collections.Generic.List[object]]::new()
  if ($ParametersNode) {
    foreach ($Child in $ParametersNode.ChildNodes) {
      if ($Child.NodeType -ne [Xml.XmlNodeType]::Element) { continue }
      $Arguments = $null
      $UnresolvedReason = $null
      try { $Arguments = ConvertTo-DellUpdatePackageArgument -Node $Child } catch { $UnresolvedReason = $_.Exception.Message }
      $Parameters.Add([pscustomobject]@{ Name = $Child.GetAttribute('name'); Arguments = $Arguments; UnresolvedReason = $UnresolvedReason; Xml = $Child.OuterXml })
    }
  }

  $VendorReturnCodes = [Collections.Generic.List[object]]::new()
  if ($ReturnCodesNode) {
    foreach ($Child in $ReturnCodesNode.ChildNodes) {
      if ($Child.NodeType -ne [Xml.XmlNodeType]::Element) { continue }
      $Values = [Collections.Generic.List[string]]::new()
      foreach ($ValNode in $Child.ChildNodes) {
        if ($ValNode.NodeType -eq [Xml.XmlNodeType]::Element -and $ValNode.LocalName -ceq 'vendorreturncode') { $Values.Add($ValNode.InnerText) }
      }
      $VendorReturnCodes.Add([pscustomobject]@{ Name = $Child.GetAttribute('name'); Values = $Values.ToArray() })
    }
  }

  $Inventory = [Collections.Generic.List[string]]::new()
  $UpgradeCodes = [Collections.Generic.List[string]]::new()
  if ($InventoryNode) {
    foreach ($Child in $InventoryNode.ChildNodes) {
      if ($Child.NodeType -eq [Xml.XmlNodeType]::Element) { $Inventory.Add($Child.OuterXml) }
    }
    foreach ($UpgradeNode in $InventoryNode.SelectNodes(".//*[local-name()='upgradecode']")) {
      $UpgradeCodes.Add($UpgradeNode.InnerText)
    }
  }

  $Content = [Collections.Generic.List[string]]::new()
  $ContentNode = Get-DellUpdatePackageChildElement -Node $Package -LocalName 'content'
  if ($ContentNode) {
    foreach ($Child in $ContentNode.ChildNodes) {
      if ($Child.NodeType -eq [Xml.XmlNodeType]::Element) { $Content.Add($Child.OuterXml) }
    }
  }

  [pscustomobject][ordered]@{
    ProductName                = Get-DellUpdatePackageXmlText -Node $Package -LocalName 'name'
    ProductVersion             = Get-DellUpdatePackageXmlText -Node $Package -LocalName 'version'
    SpecificationVersion       = Get-DellUpdatePackageXmlText -Node $Package -LocalName 'mupspecificationversion'
    InstallerTechnology        = Get-DellUpdatePackageXmlText -Node $Package -LocalName 'installertype'
    PackagingType              = Get-DellUpdatePackageXmlText -Node $Package -LocalName 'packagingtype'
    ReleaseType                = Get-DellUpdatePackageXmlText -Node $Package -LocalName 'releasetype'
    ExecutableName             = $ExecutableName
    ExecutableArchitecture     = $Executable.GetAttribute('architecture')
    ExecutableXml              = $Executable.OuterXml
    SupportedOperatingSystems  = $SupportedOS.ToArray()
    Behaviors                  = $Behaviors.ToArray()
    Parameters                 = $Parameters.ToArray()
    VendorReturnCodes          = $VendorReturnCodes.ToArray()
    Inventory                  = $Inventory.ToArray()
    InventoryUpgradeCodes      = $UpgradeCodes.ToArray()
    Content                    = $Content.ToArray()
    SupportsSilentInstallation = [bool]($Unattended.Count -eq 1 -and $Unattended[0].Arguments -and $Unattended[0].Arguments -notmatch '<VALUE>')
  }
}

function Open-DellUpdatePackage {
  <#
  .SYNOPSIS
    Validate the framework, physical archive, and MUP selection.
  .PARAMETER Path
    Source executable. Returned context owns archive and source streams.
  .PARAMETER MaximumEntries
    Maximum catalog size, including configuration and support files.
  .PARAMETER MaximumExpandedBytes
    Maximum declared aggregate archive output in bytes.
  .OUTPUTS
    Context; release ArchiveContext with Close-InstallerArchiveRange.
  #>
  param ([Parameter(Mandatory)][string]$Path, [int]$MaximumEntries = 16384, [long]$MaximumExpandedBytes = 4294967296, [scriptblock]$EnsureStageDirectory)
  $Path = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
  $Stream = [IO.File]::OpenRead($Path)
  try {
    $Layout = Get-PELayout -Stream $Stream
    if (-not $Layout) { throw 'The Dell package is not a valid PE image.' }
    $Version = Get-PEVersionStringTable -Stream $Stream -Layout $Layout
    $Identity = $Version.PSObject.Properties['OriginalFilename']?.Value
    if ([string]$Identity -notmatch '^DUPFramework\.exe[\s\x00]*$') { throw 'The PE does not identify the Dell DUP framework.' }
    $OverlayOffset = 0L
    foreach ($Section in $Layout.Sections) { $OverlayOffset = [Math]::Max($OverlayOffset, [long]$Section.RawOffset + [long]$Section.RawSize) }
    $LogicalEnd = $Stream.Length
    $Certificate = $Layout.DataDirectories.Certificate
    if ($Certificate.Size -gt 0 -and ($Certificate.Offset -lt 0 -or $Certificate.Offset -gt $Stream.Length -or $Certificate.Size -gt $Stream.Length - $Certificate.Offset)) { throw 'The Dell certificate table is outside the file.' }
    if ($Certificate.Size -gt 0 -and $Certificate.Offset -ge $OverlayOffset) { $LogicalEnd = [long]$Certificate.Offset }
    if ($LogicalEnd - $OverlayOffset -lt 32) { throw 'The Dell package has no bounded payload overlay.' }
    $Prefix = Read-BinaryBytes -Stream $Stream -Offset $OverlayOffset -Count 6
  } finally { $Stream.Dispose() }
  if ([Convert]::ToHexString($Prefix) -ceq '377ABCAF271C') {
    $Route = 'SevenZip'
    $Ranges = @(Get-EmbeddedSevenZipArchiveRange -Path $Path -StartOffset $OverlayOffset -MaximumArchives 1)
  } elseif ([Convert]::ToHexString($Prefix).StartsWith('504B0304')) {
    $Route = 'Zip'
    $Ranges = @(Get-EmbeddedZipArchiveRange -Path $Path -MaximumArchives 1)
  } else { throw 'The Dell package overlay is neither a supported ZIP nor a 7z archive.' }
  if ($Ranges.Count -ne 1 -or $Ranges[0].Offset + $Ranges[0].Length -gt $LogicalEnd) { throw 'The Dell archive range is invalid or overlaps the certificate table.' }
  if ($Route -ceq 'SevenZip' -and $Ranges[0].Offset -ne $OverlayOffset) { throw 'The Dell 7z archive does not start at the PE overlay boundary.' }
  $Context = Open-InstallerArchiveRange -Path $Path -Range $Ranges[0]
  try {
    $TempRoot = [IO.Path]::GetTempPath()
    $Entries = [Collections.Generic.List[object]]::new()
    $Names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $MupEntries = [Collections.Generic.List[object]]::new()
    $PackageEntries = [Collections.Generic.List[object]]::new()
    $Total = 0L
    foreach ($Entry in Get-InstallerArchiveEntry -Archive $Context.Archive) {
      if ($Entries.Count -ge $MaximumEntries) { throw 'Dell package catalog exceeds the entry limit.' }
      $SafePath = Resolve-SafeExtractionPath -DestinationPath $TempRoot -RelativePath $Entry.FullName
      if (-not $Names.Add($SafePath)) { throw 'Dell package catalog contains duplicate paths.' }
      if ($Entry.LinkTarget -or $Entry.IsEncrypted) { throw 'Dell package links or encrypted entries are unsupported.' }
      if ($Entry.Length -lt 0 -or $Entry.Length -gt $MaximumExpandedBytes - $Total) { throw 'Dell package catalog exceeds the expanded-byte limit.' }
      $Total += $Entry.Length
      $Entries.Add($Entry)
      if ($Entry.FullName -ieq 'mup.xml') { $MupEntries.Add($Entry) }
      elseif ($Entry.FullName -ieq 'package.xml') { $PackageEntries.Add($Entry) }
    }
    if ($MupEntries.Count -ne 1) { throw 'Dell package requires exactly one root Mup.xml.' }

    $Mup = $null
    $Configuration = $null
    $Selected = @()
    $Package = $null
    $Diagnostics = @()
    $StagedPayloadPath = $null
    $StagedExpandedBytes = 0L

    # On solid 7z archives, reading mup.xml, package.xml, and an MSI payload in one
    # sequential ExtractAllEntries() pass avoids re-decompressing the solid stream up to 3x.
    $IsSolidSevenZip = $Route -ceq 'SevenZip' -and $Context.Archive.IsSolid
    if ($IsSolidSevenZip -and ($PackageEntries.Count -eq 1 -or $null -ne $EnsureStageDirectory)) {
      $NeedPackage = $PackageEntries.Count -eq 1
      $GotPackage = -not $NeedPackage
      $TargetMsiNormalized = $null
      $StageRoot = $null
      $Reader = $Context.Archive.ExtractAllEntries()
      try {
        while ($Reader.MoveToNextEntry()) {
          $Cur = $Reader.Entry
          if ($Cur.IsDirectory -or [string]::IsNullOrWhiteSpace($Cur.Key)) { continue }
          $Key = [string]$Cur.Key
          if ($null -eq $Mup -and $Key -ieq 'mup.xml') {
            $EntryStream = $Reader.OpenEntryStream()
            try { $MupBytes = [Dumplings.InstallerInfrastructure.BinaryIO]::ReadBounded($EntryStream, 4194304, [long]$Cur.Size) }
            finally { $EntryStream.Dispose() }
            $Mup = Read-DellUpdatePackageXml -Bytes $MupBytes
            $Configuration = ConvertFrom-DellUpdatePackageXml -Document $Mup
            $Selected = @($Entries | Where-Object { $_.FullName.Replace('/', '\') -ieq $Configuration.ExecutableName.Replace('/', '\') })
            if ($null -ne $EnsureStageDirectory -and $Selected.Count -eq 1 -and [IO.Path]::GetExtension($Selected[0].FullName) -ieq '.msi') {
              $TargetMsiNormalized = $Selected[0].FullName.Replace('/', '\')
            }
          } elseif ($NeedPackage -and -not $GotPackage -and $Key -ieq 'package.xml') {
            $GotPackage = $true
            $EntryStream = $Reader.OpenEntryStream()
            try {
              $PkgBytes = [Dumplings.InstallerInfrastructure.BinaryIO]::ReadBounded($EntryStream, 4194304, [long]$Cur.Size)
              $Package = Read-DellUpdatePackageXml -Bytes $PkgBytes
              if ($Package.DocumentElement.LocalName -cne 'SoftwareComponent') { throw 'Dell package.xml has an unsupported document root.' }
            } catch {
              $Package = $null
              $Diagnostics = @(New-InstallerDiagnostic -Id 'DellUpdatePackage.PackageMetadata.Invalid' -Source 'Dell Update Package' -Kind Incomplete -Areas Metadata -AffectedFields PackageMetadata, ReleaseNotes -Message "Optional package.xml could not be read: $($_.Exception.Message)")
            } finally {
              $EntryStream.Dispose()
            }
          } elseif ($null -ne $TargetMsiNormalized -and $null -eq $StagedPayloadPath -and $Key.Replace('/', '\') -ieq $TargetMsiNormalized) {
            if ($null -eq $StageRoot) { $StageRoot = & $EnsureStageDirectory }
            $NestedPath = Resolve-SafeExtractionPath -DestinationPath $StageRoot -RelativePath $Selected[0].FullName
            $EntryStream = $Reader.OpenEntryStream()
            try {
              $Exported = Export-InstallerArchiveEntry -Entry $Selected[0] -DestinationPath $NestedPath -CollisionAction Error -MaximumBytes $MaximumExpandedBytes -EntryStream $EntryStream
              $StagedPayloadPath = $Exported.FullName
              $StagedExpandedBytes = $Exported.Length
            } finally {
              $EntryStream.Dispose()
            }
          }
          if ($null -ne $Mup -and $GotPackage -and ($null -eq $TargetMsiNormalized -or $null -ne $StagedPayloadPath)) { break }
        }
      } finally {
        $Reader.Dispose()
      }
      if ($null -eq $Mup) { throw 'Dell package requires exactly one root Mup.xml.' }
    } else {
      $Mup = Read-DellUpdatePackageXml -Bytes (Read-InstallerArchiveEntryBytes -Entry $MupEntries[0] -MaximumBytes 4194304)
      $Configuration = ConvertFrom-DellUpdatePackageXml -Document $Mup
      $Selected = @($Entries | Where-Object { $_.FullName.Replace('/', '\') -ieq $Configuration.ExecutableName.Replace('/', '\') })
      # Optional release metadata does not define the executable's family. Keep
      # validated MUP/container evidence if this separate document is damaged.
      if ($PackageEntries.Count -eq 1) {
        try {
          $Package = Read-DellUpdatePackageXml -Bytes (Read-InstallerArchiveEntryBytes -Entry $PackageEntries[0] -MaximumBytes 4194304)
          if ($Package.DocumentElement.LocalName -cne 'SoftwareComponent') { throw 'Dell package.xml has an unsupported document root.' }
        } catch {
          $Package = $null
          $Diagnostics = @(New-InstallerDiagnostic -Id 'DellUpdatePackage.PackageMetadata.Invalid' -Source 'Dell Update Package' -Kind Incomplete -Areas Metadata -AffectedFields PackageMetadata, ReleaseNotes -Message "Optional package.xml could not be read: $($_.Exception.Message)")
        }
      }
    }
    return [pscustomobject]@{
      Path = $Path; Route = $Route; ArchiveContext = $Context; Entries = $Entries; ExpandedBytes = $Total
      Selected = $Selected; Configuration = $Configuration; Package = $Package; Diagnostics = $Diagnostics
      FrameworkVersion = $Version.PSObject.Properties['FileVersion']?.Value; OuterArchitecture = $Layout.MachineName
      StagedPayloadPath = $StagedPayloadPath; StagedExpandedBytes = $StagedExpandedBytes
    }
  } catch { Close-InstallerArchiveRange -Context $Context; throw }
}

function Test-DellUpdatePackage {
  <#
  .SYNOPSIS
    Test structural DUP identity without extracting or executing payloads.
  .PARAMETER Path
    Executable to inspect; marker strings or branding alone do not qualify.
  .PARAMETER PassThru
    Return a validated, caller-owned context instead of a Boolean. A rejected
    file produces no output. Release Context.ArchiveContext with
    Close-InstallerArchiveRange after all analysis using the context finishes.
  .OUTPUTS
    Boolean by default, or an owned disposable archive context with PassThru.
  #>
  [OutputType([bool], [pscustomobject])]
  param ([Parameter(Mandatory, Position = 0)][string]$Path, [switch]$PassThru)
  $Context = $null
  try {
    $Context = Open-DellUpdatePackage -Path $Path
    if ($PassThru) {
      $Result = $Context
      # Only PassThru transfers ownership; ordinary Boolean probes dispose here.
      $Context = $null
      return $Result
    }
    return $true
  } catch {
    if (-not $PassThru) { return $false }
  } finally { if ($Context) { Close-InstallerArchiveRange -Context $Context.ArchiveContext } }
}

function Get-DellUpdatePackageNestedInfo {
  <#
  .SYNOPSIS
    Follow selected MSI, EXE, and configured 7z SFX routes with bounded staging.
  .PARAMETER Path
    Resolved selected payload path. No payload executes.
  .PARAMETER WorkPath
    Owned temporary analysis directory.
  .PARAMETER Budget
    Shared remaining expanded-byte budget across all wrapper layers.
  .PARAMETER Diagnostics
    Caller-owned diagnostic collection.
  .PARAMETER Depth
    Maximum three additional configured 7z wrapper layers.
  .PARAMETER Arguments
    MUP unattended arguments forwarded to static command-line simulation.
  .OUTPUTS
    Family and detached metadata; temporary paths are not valid after analysis.
  #>
  param ([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$WorkPath, [Parameter(Mandatory)]$Budget, [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[object]]$Diagnostics, [int]$Depth = 0, [AllowEmptyString()][string]$Arguments = '')
  if ($Depth -gt 3) { throw 'Dell nested wrapper depth exceeds the limit.' }
  if ([IO.Path]::GetExtension($Path) -ieq '.msi') { return [pscustomobject]@{ Family = 'MSI'; Info = Get-MsiInstallerInfo -Path $Path } }
  if (Test-DellUpdatePackage -Path $Path) { throw 'Nested Dell packages require separate applicability analysis.' }
  $Analysis = Invoke-InstallerNestedAnalysis -Mode Generic -Arguments @{
    Path               = $Path
    ExtractEmbeddedMsi = $true
    CommandLine        = ('"' + $Path + '" ' + $Arguments)
  }
  $Successful = @($Analysis.ParserResults | Where-Object Success)
  if ($Successful.Count -ne 1) { throw 'The selected Dell payload has no unique supported nested installer parser.' }
  $Result = $Successful[0].Result
  $Metadata = $Result.PSObject.Properties['Metadata']?.Value
  # The analyzer already detached Setup.ini-selected MSI metadata before
  # cleaning its extraction tree. Advanced UI and InstallScript instead retain
  # their own ARP in Metadata; selecting a suite's first MSI loses that identity.
  $Info = $Result.PSObject.Properties['MsiInfo']?.Value ?? $Metadata
  if ($Metadata) { foreach ($Diagnostic in $Metadata.Diagnostics) { $Diagnostics.Add($Diagnostic) } }
  if ($Result.Family -ceq '7z SFX' -and $Info) {
    if ($Depth -ge 3) { throw 'Dell nested 7z wrapper depth exceeds the three-layer limit.' }
    if (@($Info.ExecutedPayloads).Count -ne 1 -or -not $Info.ExecutedPayload) { throw 'The nested 7z wrapper has no unique configured execution route.' }
    if ($Budget.Remaining -le 0) { throw 'Dell nested extraction exceeds the aggregate byte limit.' }
    $Ranges = @(Get-EmbeddedSevenZipArchiveRange -Path $Path -StartOffset $Info.ArchiveOffset -MaximumArchives 1)
    if ($Ranges.Count -ne 1 -or $Ranges[0].Offset -ne $Info.ArchiveOffset) { throw 'The configured nested 7z archive range is invalid.' }
    $Context = Open-InstallerArchiveRange -Path $Path -Range $Ranges[0]
    $Destination = Join-Path $WorkPath "_sfx$Depth"
    try {
      $Selection = Export-InstallerArchiveSelection -Archive $Context.Archive -DestinationPath $Destination -CollisionAction Error -MaximumExpandedBytes $Budget.Remaining -MaximumEntries 16384
      $Budget.Remaining -= $Selection.ExpandedBytes
    } finally { Close-InstallerArchiveRange -Context $Context }
    # Windows launch names are case-insensitive, but staging may live in a
    # case-sensitive directory. Open the actual catalog spelling, not the
    # configured spelling, and never substitute an unconfigured executable.
    $ConfiguredPath = Resolve-SafeExtractionPath -DestinationPath $Destination -RelativePath $Info.ExecutedPayload
    $SelectedFiles = @($Selection.Files | Where-Object { $_.FullName -ieq $ConfiguredPath })
    if ($SelectedFiles.Count -ne 1) { throw 'The configured nested 7z payload has no unique extracted file.' }
    $NextPath = $SelectedFiles[0].FullName
    # The SFX command precedes forwarded caller arguments. Preserve both, and
    # keep every configured wrapper as evidence rather than losing its route.
    $NextArguments = (@($Info.PayloadArguments, $Arguments) | Where-Object { $_ }) -join ' '
    $Step = [pscustomobject]@{ Family = '7z SFX'; Executable = [IO.Path]::GetFileName($Path); SelectedPayload = $Info.ExecutedPayload; Arguments = $NextArguments }
    try {
      $Nested = Get-DellUpdatePackageNestedInfo -Path $NextPath -WorkPath $WorkPath -Budget $Budget -Diagnostics $Diagnostics -Depth ($Depth + 1) -Arguments $NextArguments
    } catch {
      $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Nested.Incomplete' -Source 'Dell Update Package' -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Message "The configured SFX child could not be analyzed: $($_.Exception.Message)"))
      return [pscustomobject]@{ Family = '7z SFX'; Info = $null; WrapperInfo = $Info; ExecutionChain = @($Step) }
    }
    $Chain = @($Step) + @($Nested.PSObject.Properties['ExecutionChain']?.Value | Where-Object { $_ })
    $Nested | Add-Member -NotePropertyName ExecutionChain -NotePropertyValue $Chain -Force
    return $Nested
  }
  return [pscustomobject]@{ Family = $Result.Family; Info = $Info; WrapperInfo = $Result.PSObject.Properties['MsiInfo']?.Value ? $Metadata : $null; ExecutionChain = @() }
}

function Get-DellUpdatePackageCommandAffectedField {
  <#
  .SYNOPSIS
    Identify runtime overrides that a nested metadata reader cannot simulate.
  .PARAMETER Arguments
    Literal configured unattended arguments, never executed.
  .PARAMETER Family
    Selected nested family. NSIS already consumes the virtual command line.
  .PARAMETER NestedInfo
    Selected payload metadata supplying its actual MSI directory property.
  .OUTPUTS
    Canonical fields to preserve as unresolved instead of publishing defaults.
  #>
  param ([AllowEmptyString()][string]$Arguments, [AllowNull()][string]$Family, [AllowNull()]$NestedInfo)
  if ($Family -ceq 'NSIS/Nullsoft') { return }
  # A changed directory also changes path-bearing ARP values and association
  # commands. Do not publish the unmodified database's paths or registrations.
  $PathFields = @('DefaultInstallLocation', 'UninstallString', 'QuietUninstallString', 'DisplayIcon', 'Protocols', 'FileExtensions', 'RegistryAssociationInfo')
  $ScopeFields = @('Scope', 'RegistryView') + $PathFields
  $PropertyFields = [ordered]@{
    ProductCode        = @('ProductCode', 'AppsAndFeaturesProductCode', 'AppsAndFeaturesEntries', 'UninstallString', 'QuietUninstallString')
    ProductName        = @('DisplayName', 'AppsAndFeaturesEntries')
    ProductVersion     = @('DisplayVersion', 'AppsAndFeaturesEntries')
    Manufacturer       = @('Publisher', 'AppsAndFeaturesEntries')
    ARPSYSTEMCOMPONENT = @('WritesAppsAndFeaturesEntry', 'ProductCode', 'AppsAndFeaturesProductCode', 'AppsAndFeaturesEntries', 'DisplayName', 'DisplayVersion', 'Publisher', 'SystemComponent')
    ALLUSERS           = $ScopeFields
    MSIINSTALLPERUSER  = $ScopeFields
    INSTALLDIR         = $PathFields
    INSTALLLOCATION    = $PathFields
    TARGETDIR          = $PathFields
    ARPHELPLINK        = @('HelpLink')
    ARPURLINFOABOUT    = @('URLInfoAbout')
    ARPPRODUCTICON     = @('DisplayIcon')
    TRANSFORMS         = @('ProductCode', 'UpgradeCode', 'AppsAndFeaturesProductCode', 'AppsAndFeaturesInstallerType', 'AppsAndFeaturesEntries', 'DisplayName', 'DisplayVersion', 'Publisher', 'WritesAppsAndFeaturesEntry', 'SystemComponent', 'URLInfoAbout', 'HelpLink') + $ScopeFields
  }
  # MSI already identifies the directory used by this package. Accept its
  # property or switch evidence instead of assuming only INSTALLDIR/TARGETDIR.
  $LocationProperty = ''
  if ($NestedInfo) {
    $LocationProperty = [string]$NestedInfo.PSObject.Properties['InstallLocationProperty']?.Value
    if (-not $LocationProperty -and [string]$NestedInfo.PSObject.Properties['InstallLocationSwitch']?.Value -match '^([A-Za-z_][A-Za-z0-9_]*)=') { $LocationProperty = $Matches[1] }
  }
  if ($LocationProperty -match '^[A-Za-z_][A-Za-z0-9_]*$') { $PropertyFields[$LocationProperty] = ($PropertyFields.Contains($LocationProperty) ? $PropertyFields[$LocationProperty] : @()) + $PathFields }
  $Fields = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Property in $PropertyFields.Keys) {
    if ($Arguments -match "(?i)(?<![A-Za-z0-9_])$Property\s*=") { foreach ($Field in $PropertyFields[$Property]) { $null = $Fields.Add($Field) } }
  }
  if ($Arguments -match '(?i)(?:^|\s)/(?:ALLUSERS|CURRENTUSER)(?:\s|$)') { foreach ($Field in $ScopeFields) { $null = $Fields.Add($Field) } }
  if ($Arguments -match '(?i)(?:^|\s)(?:/D=|/DIR=|--installto(?:\s|=))') { foreach ($Field in $PathFields) { $null = $Fields.Add($Field) } }
  $Fields | Sort-Object -CaseSensitive
}

function Resolve-DellUpdatePackageCommand {
  <#
  .SYNOPSIS
    Select default MUP arguments or the verbatim /passthrough argument tail.
  .PARAMETER Configuration
    Parsed MUP configuration, retained unchanged as the default command witness.
  .PARAMETER CommandLine
    Virtual outer command line; no executable is launched.
  .OUTPUTS
    Command source, vendor arguments and incompatible outer options. Token
    extents preserve nested quoting instead of reconstructing argv as text.
  #>
  param ([Parameter(Mandatory)]$Configuration, [AllowEmptyString()][string]$CommandLine = '')
  $Unattended = @($Configuration.Behaviors | Where-Object Name -CEQ 'unattended')
  $DefaultArguments = $Unattended.Count -eq 1 ? [string]$Unattended[0].Arguments : ''
  $Tokens = @(Split-BootstrapperCommandLine -CommandLine $CommandLine -IncludeExtent)
  for ($Index = 0; $Index -lt $Tokens.Count; $Index++) {
    if ($Tokens[$Index].Value -ine '/passthrough') { continue }
    # Dell forwards everything after this option. Later /s, /l, or additional
    # /passthrough tokens belong to the vendor; do not parse them as DUP options.
    $Arguments = $CommandLine.Substring($Tokens[$Index].Start + $Tokens[$Index].Length).TrimStart()
    $Conflicts = @(for ($Before = 0; $Before -lt $Index; $Before++) { if ($Tokens[$Before].Value -match '(?i)^/(?:l=|f$|capabilities$)') { $Tokens[$Before].Value } })
    return [pscustomobject]@{ Source = 'Passthrough'; UsesPassthrough = $true; VendorArguments = $Arguments; DefaultVendorArguments = $DefaultArguments; OptionConflicts = $Conflicts }
  }
  [pscustomobject]@{ Source = 'MupUnattended'; UsesPassthrough = $false; VendorArguments = $DefaultArguments; DefaultVendorArguments = $DefaultArguments; OptionConflicts = @() }
}

function Get-DellUpdatePackageInfo {
  <#
  .SYNOPSIS
    Analyze a Dell wrapper and its configured nested installer statically.
  .PARAMETER Path
    DUP executable; neither it nor its payload executes.
  .PARAMETER SkipNestedAnalysis
    Read wrapper configuration/catalog only; ARP remains unresolved.
  .PARAMETER MaximumExpandedBytes
    Aggregate catalog and temporary staging limit in bytes.
  .PARAMETER CommandLine
    Virtual outer command line including the executable. /passthrough replaces
    MUP's default vendor arguments; the remaining text is preserved verbatim.
  .PARAMETER AnalysisContext
    Optional validated context from Test-DellUpdatePackage -PassThru. It must
    belong to Path and remain open. The caller retains ownership on success or
    failure; this function neither caches it nor releases its source streams.
  .OUTPUTS
    Standard parser envelope plus Configuration, PackageMetadata, PayloadFiles,
    CommandBehavior, ExecutedPayloads, NestedInstallerInfo, NestedWrapperInfo,
    and ExecutionChain. CommandBehavior separates effective vendor arguments
    from MUP defaults and records incompatible outer options.
    PackageArchitecture is OS applicability; NestedPackageArchitecture is the
    selected installer platform. ProductCode and ARP fields come only from the
    selected parser, with unsimulated command overrides reported as unresolved.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory, Position = 0, ValueFromPipeline)][string]$Path, [switch]$SkipNestedAnalysis, [ValidateRange(1, [long]::MaxValue)][long]$MaximumExpandedBytes = 4294967296, [AllowEmptyString()][string]$CommandLine = '', [psobject]$AnalysisContext)
  process {
    $OwnsContext = $null -eq $AnalysisContext
    $StageBox = @{ Path = $null }
    try {
      $Context = if ($OwnsContext) {
        if ($SkipNestedAnalysis) {
          Open-DellUpdatePackage -Path $Path -MaximumExpandedBytes $MaximumExpandedBytes
        } else {
          $EnsureStage = {
            if ($null -eq $StageBox.Path) { $StageBox.Path = New-TempFolder }
            $StageBox.Path
          }.GetNewClosure()
          Open-DellUpdatePackage -Path $Path -MaximumExpandedBytes $MaximumExpandedBytes -EnsureStageDirectory $EnsureStage
        }
      } else {
        $ResolvedPath = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
        if ($AnalysisContext.Path -ine $ResolvedPath) { throw 'The Dell analysis context belongs to a different source file.' }
        if (-not $AnalysisContext.ArchiveContext.SourceStream.CanRead) { throw 'The Dell analysis context is closed.' }
        # A reused probe must still enforce a caller's smaller output budget.
        if ($AnalysisContext.ExpandedBytes -gt $MaximumExpandedBytes) { throw 'Dell package catalog exceeds the expanded-byte limit.' }
        $AnalysisContext
      }
    } catch {
      if ($StageBox.Path) { Remove-Item -LiteralPath $StageBox.Path -Recurse -Force -ErrorAction SilentlyContinue }
      throw
    }
    $TemporaryPath = $StageBox.Path
    try {
      $Configuration = $Context.Configuration
      $Diagnostics = [Collections.Generic.List[object]]::new()
      $Unresolved = [Collections.Generic.List[string]]::new()
      foreach ($Diagnostic in $Context.Diagnostics) {
        $Diagnostics.Add($Diagnostic)
        foreach ($Field in $Diagnostic.AffectedFields) { if (-not $Unresolved.Contains($Field)) { $Unresolved.Add($Field) } }
      }
      $NestedInfo = $null
      $NestedFamily = $null
      $NestedWrapperInfo = $null
      $ExecutionChain = @()
      $Command = Resolve-DellUpdatePackageCommand -Configuration $Configuration -CommandLine $CommandLine
      $Arguments = $Command.VendorArguments
      $PackageMetadata = $Context.Package?.DocumentElement
      if ($Context.Selected.Count -ne 1) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Payload.Missing' -Source 'Dell Update Package' -Kind Incomplete -Areas Extraction, Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Message 'Mup.xml selects an absent executable; no alternative executable is guessed.' -Evidence $Configuration.ExecutableName))
      } elseif (-not $SkipNestedAnalysis) {
        if (-not $TemporaryPath) { $TemporaryPath = New-TempFolder }
        try {
          # An MSI database is self-contained for static metadata reading. Use
          # its exact entry: wildcard selectors also match same-named sidecars.
          # EXE launchers still need support files such as InstallShield media.
          $SelectedPayload = $Context.Selected[0]
          $StagedPath = $Context.PSObject.Properties['StagedPayloadPath']?.Value
          if ($StagedPath -and (Test-Path -LiteralPath $StagedPath -PathType Leaf)) {
            $NestedPath = $StagedPath
            $ExpandedBytes = [long]$Context.StagedExpandedBytes
          } else {
            $NestedPath = Resolve-SafeExtractionPath -DestinationPath $TemporaryPath -RelativePath $SelectedPayload.FullName
            $ExpandedBytes = if ([IO.Path]::GetExtension($SelectedPayload.FullName) -ieq '.msi') {
              (Export-InstallerArchiveEntry -Entry $SelectedPayload -DestinationPath $NestedPath -CollisionAction Error -MaximumBytes $MaximumExpandedBytes).Length
            } else {
              (Export-InstallerArchiveSelection -Archive $Context.ArchiveContext.Archive -DestinationPath $TemporaryPath -CollisionAction Error -MaximumExpandedBytes $MaximumExpandedBytes -MaximumEntries 16384).ExpandedBytes
            }
          }
          $Budget = [pscustomobject]@{ Remaining = $MaximumExpandedBytes - $ExpandedBytes }
          $Nested = Get-DellUpdatePackageNestedInfo -Path $NestedPath -WorkPath $TemporaryPath -Budget $Budget -Diagnostics $Diagnostics -Arguments $Arguments
          $NestedInfo = $Nested.Info
          $NestedFamily = $Nested.Family
          $NestedWrapperInfo = $Nested.PSObject.Properties['WrapperInfo']?.Value
          $ExecutionChain = @($Nested.PSObject.Properties['ExecutionChain']?.Value | Where-Object { $_ })
          if ($NestedInfo) { foreach ($Diagnostic in $NestedInfo.Diagnostics) { $Diagnostics.Add($Diagnostic) } }
        } catch {
          $NestedInfo = $null
          $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Nested.Incomplete' -Source 'Dell Update Package' -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries, DefaultInstallLocation -Message "The configured nested installer could not be analyzed: $($_.Exception.Message)"))
        }
      }
      if (-not $NestedInfo -or ($null -eq $NestedInfo.PSObject.Properties['WritesAppsAndFeaturesEntry']?.Value -and -not $NestedInfo.PSObject.Properties['ProductCode']?.Value)) {
        $Unresolved.Add('AppsAndFeaturesEntries')
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.ARP.Unresolved' -Source 'Dell Update Package' -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Message 'Wrapper inventory is not visible ARP evidence. Analyze the configured installer or validate installed state before assigning ProductCode.' -Evidence $Configuration.Inventory))
      }
      $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Applicability' -Source 'Dell Update Package' -Kind ManualValidation -Areas Installability -Message 'Validate the exact command on a suitable test system; platform, operating-system, device and prerequisite checks can affect installation.' -Evidence $Configuration.SupportedOperatingSystems))
      if ($Command.UsesPassthrough) {
        $Unresolved.Add('SupportsSilentInstallation')
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Passthrough.UnattendedUnproven' -Source 'Dell Update Package' -Kind ManualValidation -Areas Installability -AffectedFields InstallerSwitches, InstallModes -Message '/passthrough suppresses the wrapper UI but replaces MUP vendor arguments; validate that the supplied vendor command installs unattended.' -Evidence $Command))
        if ($Command.OptionConflicts.Count) {
          $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Passthrough.OptionConflict' -Source 'Dell Update Package' -Kind Invalid -Areas Installability -AffectedFields InstallerSwitches -Message 'The outer /l, /f and /capabilities options cannot be combined with /passthrough; vendor logging must follow /passthrough using vendor syntax.' -Evidence $Command.OptionConflicts))
        }
      } elseif (-not $Configuration.SupportsSilentInstallation) {
        $Unresolved.Add('SupportsSilentInstallation')
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Silent.Unresolved' -Source 'Dell Update Package' -Kind Incomplete -Areas Installability -AffectedFields InstallerSwitches -Message 'Mup.xml does not prove an unattended vendor command; outer /s alone does not prove unattended nested installation.'))
      }
      # Replaced MUP commands remain raw configuration evidence, not limitations
      # of the caller's independent passthrough command.
      if (-not $Command.UsesPassthrough) {
        foreach ($Behavior in $Configuration.Behaviors) {
          if ($Behavior.UnresolvedReason) { $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Command.Unsupported' -Source 'Dell Update Package' -Kind Unsupported -Areas Installability -AffectedFields InstallerSwitches -Message $Behavior.UnresolvedReason -Evidence $Behavior.Name)) }
        }
      }
      $Architectures = @($Configuration.SupportedOperatingSystems | ForEach-Object Architecture | Where-Object { $_ -cin @('x86', 'x64', 'arm64') } | Sort-Object -Unique)
      $Fields = [ordered]@{
        Path = $Context.Path; InstallerType = 'exe'; ProductCode = $null; UpgradeCode = $null
        DisplayName = $null; DisplayVersion = $null; Publisher = $null
        Scope = $null; DefaultInstallLocation = $null; WritesAppsAndFeaturesEntry = $null
        AppsAndFeaturesProductCode = $null; AppsAndFeaturesInstallerType = $null
        AppsAndFeaturesEntries = @(); Protocols = @(); FileExtensions = @(); RegistryAssociationInfo = $null
        UninstallString = $null; QuietUninstallString = $null; DisplayIcon = $null
        URLInfoAbout = $null; HelpLink = $null; RegistryView = $null; SystemComponent = $null
      }
      if ($NestedInfo) {
        foreach ($Field in @($NestedInfo.PSObject.Properties['UnresolvedFields']?.Value)) { if ($Field -and -not $Unresolved.Contains($Field)) { $Unresolved.Add($Field) } }
        foreach ($Name in @('ProductCode', 'UpgradeCode', 'DisplayName', 'DisplayVersion', 'Publisher', 'Scope', 'DefaultInstallLocation', 'WritesAppsAndFeaturesEntry', 'AppsAndFeaturesProductCode', 'AppsAndFeaturesInstallerType', 'AppsAndFeaturesEntries', 'Protocols', 'FileExtensions', 'RegistryAssociationInfo', 'UninstallString', 'QuietUninstallString', 'DisplayIcon', 'URLInfoAbout', 'HelpLink', 'RegistryView', 'SystemComponent')) {
          $Property = $NestedInfo.PSObject.Properties[$Name]
          if ($Property -and $null -ne $Property.Value) { $Fields[$Name] = $Property.Value }
        }
        if ($Fields.WritesAppsAndFeaturesEntry -eq $true -and @($Fields.AppsAndFeaturesEntries).Count -eq 0) {
          $Row = [ordered]@{}
          foreach ($Name in @('DisplayName', 'DisplayVersion', 'Publisher', 'ProductCode', 'UpgradeCode')) { if ($Fields[$Name]) { $Row[$Name] = $Fields[$Name] } }
          if ($Fields.AppsAndFeaturesInstallerType) { $Row['InstallerType'] = $Fields.AppsAndFeaturesInstallerType }
          $Fields.AppsAndFeaturesEntries = @($Row)
        }
      }
      # DLL/custom-action effects remain the nested parser's responsibility.
      # Do not let command-line overrides silently reuse its default ARP tuple.
      $EffectiveArguments = $ExecutionChain.Count -gt 0 ? $ExecutionChain[-1].Arguments : $Arguments
      $CommandAffectedFields = @(Get-DellUpdatePackageCommandAffectedField -Arguments $EffectiveArguments -Family $NestedFamily -NestedInfo $NestedInfo)
      if ($NestedInfo -and $CommandAffectedFields.Count) {
        foreach ($Field in $CommandAffectedFields) {
          if (-not $Unresolved.Contains($Field)) { $Unresolved.Add($Field) }
          if ($Fields.Contains($Field)) { $Fields[$Field] = $Field -cin @('AppsAndFeaturesEntries', 'Protocols', 'FileExtensions') ? @() : $null }
        }
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'DellUpdatePackage.Nested.CommandOverrides' -Source 'Dell Update Package' -Kind ManualValidation -Areas Metadata -AffectedFields $CommandAffectedFields -Message 'Configured vendor arguments can change installed-state fields that this nested parser does not simulate; unmodified payload defaults are retained only as nested evidence.' -Evidence $CommandAffectedFields))
      }
      $Fields['ProductName'] = $Configuration.ProductName
      $Fields['ProductVersion'] = $Configuration.ProductVersion
      $Fields['Family'] = 'Dell Update Package'
      $Fields['ContainerRoute'] = $Context.Route
      $Fields['FrameworkVersion'] = $Context.FrameworkVersion
      $Fields['Configuration'] = $Configuration
      $Fields['CommandBehavior'] = $Command
      $Fields['PackageMetadata'] = ${PackageMetadata}?.OuterXml
      $Fields['ReleaseNotes'] = @(if ($PackageMetadata) { $PackageMetadata.SelectNodes("*[local-name()='RevisionHistory']/*") | ForEach-Object { [pscustomobject]@{ Language = $_.GetAttribute('lang'); Text = $_.InnerText } } })
      $Fields['PayloadFiles'] = @($Context.Entries | ForEach-Object { [pscustomobject]@{ Path = $_.FullName; Length = $_.Length; CompressedSize = $_.CompressedSize } })
      $Fields['ExtractedFiles'] = @()
      $Fields['ExecutedPayloads'] = @([pscustomobject]@{ RelativePath = $Configuration.ExecutableName; Behaviors = $Configuration.Behaviors; Arguments = $Arguments; Architecture = $Configuration.ExecutableArchitecture })
      $Fields['NestedInstallerInfo'] = $NestedInfo
      $Fields['NestedWrapperInfo'] = $NestedWrapperInfo
      $Fields['ExecutionChain'] = $ExecutionChain
      $Fields['NestedFamily'] = $NestedFamily
      $Fields['OuterArchitecture'] = $Context.OuterArchitecture
      $Fields['SupportedArchitectures'] = $Architectures
      $Fields['PackageArchitecture'] = $Architectures.Count -eq 1 ? $Architectures[0] : $null
      # OS applicability and the selected MSI platform are independent: an
      # x64-only DUP can carry an x86 application installer.
      $Fields['NestedPackageArchitecture'] = if ($NestedInfo) { $NestedInfo.PSObject.Properties['PackageArchitecture']?.Value } else { $null }
      $Fields['SupportedScopes'] = @($Fields.Scope | Where-Object { $_ })
      $Fields['CanExpand'] = $true
      $Fields['SupportsSilentInstallation'] = -not $Command.UsesPassthrough -and $Configuration.SupportsSilentInstallation ? $true : $null
      $Fields['InstallModes'] = if ($Command.UsesPassthrough) { @() } elseif ($Configuration.SupportsSilentInstallation) { @('interactive', 'silent') } else { @('interactive') }
      $Fields['InstallerSwitches'] = -not $Command.UsesPassthrough -and $Configuration.SupportsSilentInstallation ? [ordered]@{ Silent = '/s'; SilentWithProgress = '/s'; Log = '/l="<LOGPATH>"' } : [ordered]@{}
      $Fields['RequestedExecutionLevel'] = Get-PERequestedExecutionLevel -Path $Context.Path
      $Fields['ElevationRequirement'] = $Fields.RequestedExecutionLevel -ceq 'requireAdministrator' ? 'elevationRequired' : $null
      $Fields['DocumentedReturnCodes'] = @(
        [pscustomobject]@{ Code = 0; Name = 'SUCCESS' }; [pscustomobject]@{ Code = 1; Name = 'UNSUCCESSFUL' }
        [pscustomobject]@{ Code = 2; Name = 'REBOOT_REQUIRED' }; [pscustomobject]@{ Code = 3; Name = 'DEP_SOFT_ERROR' }
        [pscustomobject]@{ Code = 4; Name = 'DEP_HARD_ERROR' }; [pscustomobject]@{ Code = 5; Name = 'QUAL_HARD_ERROR' }
        [pscustomobject]@{ Code = 6; Name = 'REBOOTING_SYSTEM' }
      )
      $Fields['Diagnostics'] = @(Merge-InstallerDiagnostics -Diagnostic $Diagnostics.ToArray())
      $Fields['UnresolvedFields'] = $Unresolved.ToArray()
      $Fields['ArpProfile'] = if ($NestedInfo -and $CommandAffectedFields.Count -eq 0 -and $NestedInfo.PSObject.Properties['ArpProfile'] -and (Test-InstallerArpProfile -InputObject $NestedInfo.ArpProfile)) {
        $NestedInfo.ArpProfile
      } elseif ($Fields.WritesAppsAndFeaturesEntry -eq $true -and $CommandAffectedFields.Count -eq 0 -and ($Fields.AppsAndFeaturesProductCode -or $Fields.ProductCode)) {
        $DellArpType = $Fields.AppsAndFeaturesInstallerType ?? 'exe'
        $DellUpgradeCode = ($DellArpType -in @('msi', 'wix')) ? $Fields.UpgradeCode : $null
        New-InstallerArpProfile -State 'Present' -IdentityMode 'Single' -OwnerKind 'Product' -Source 'DellUpdatePackage' -Entries @((New-InstallerArpEntry -ProductCode ($Fields.AppsAndFeaturesProductCode ?? $Fields.ProductCode) -NativeProductCode $Fields.ProductCode -UpgradeCode $DellUpgradeCode -DisplayName $Fields.DisplayName -DisplayVersion $Fields.DisplayVersion -Publisher $Fields.Publisher -InstallerType $DellArpType -Scope $Fields.Scope)) -UnresolvedFields ($Unresolved.ToArray())
      } elseif ($Fields.WritesAppsAndFeaturesEntry -eq $false) {
        New-InstallerArpProfile -State 'Hidden' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'DellUpdatePackage' -UnresolvedFields ($Unresolved.ToArray())
      } else {
        New-InstallerArpProfile -State 'Unknown' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'DellUpdatePackage' -UnresolvedFields ($Unresolved.ToArray())
      }
      [pscustomobject]$Fields
    } finally {
      if ($OwnsContext) { Close-InstallerArchiveRange -Context $Context.ArchiveContext }
      if ($TemporaryPath) { Remove-Item -LiteralPath $TemporaryPath -Recurse -Force -ErrorAction SilentlyContinue }
    }
  }
}

function Expand-DellUpdatePackage {
  <#
  .SYNOPSIS
    Extract Dell wrapper contents without executing its /e command.
  .PARAMETER Path
    Source Dell executable, resolved before managed file access.
  .PARAMETER DestinationPath
    Output directory; archive paths must stay beneath it.
  .PARAMETER Name
    Optional pattern. Omission expands every physical package file.
  .PARAMETER CollisionAction
    Prompt on collision, or Error, Skip, Overwrite, or Rename. Internal analysis
    uses Error in a newly created temporary directory.
  .PARAMETER MaximumExpandedBytes
    Aggregate output byte limit, enforced during catalog and extraction.
  .PARAMETER MaximumEntries
    Catalog and extraction entry-count limit.
  .OUTPUTS
    FileInfo objects; the nested installer is not itself expanded.
  #>
  [CmdletBinding()]
  [OutputType([IO.FileInfo[]])]
  param (
    [Parameter(Mandatory, Position = 0)][string]$Path,
    [Parameter(Mandatory)][string]$DestinationPath,
    [string]$Name = '*',
    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')][string]$CollisionAction = 'Prompt',
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumExpandedBytes = 4294967296,
    [ValidateRange(1, 16384)][int]$MaximumEntries = 16384
  )
  $Context = Open-DellUpdatePackage -Path $Path -MaximumEntries $MaximumEntries -MaximumExpandedBytes $MaximumExpandedBytes
  try {
    (Export-InstallerArchiveSelection -Archive $Context.ArchiveContext.Archive -DestinationPath $DestinationPath -Name $Name -CollisionAction $CollisionAction -MaximumExpandedBytes $MaximumExpandedBytes -MaximumEntries $MaximumEntries).Files
  } finally { Close-InstallerArchiveRange -Context $Context.ArchiveContext }
}

Export-ModuleMember -Function Get-DellUpdatePackageInfo, Test-DellUpdatePackage, Expand-DellUpdatePackage, ConvertFrom-DellUpdatePackageConfiguration
