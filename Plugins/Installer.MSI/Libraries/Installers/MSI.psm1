# SPDX-License-Identifier: MIT

function Invoke-MsiOptionalCommand {
  param ([Parameter(Mandatory)][string]$Name, [Collections.IDictionary]$Arguments = @{} )
  $Cmd = Get-Command -Name $Name -ErrorAction Stop | Select-Object -First 1
  & $Cmd @Arguments
}

# Format sources: https://github.com/wixtoolset/wix
# MSI Word Count elevation bit: https://learn.microsoft.com/windows/win32/msi/word-count-summary
# MSI runtime elevation properties: https://learn.microsoft.com/windows/win32/msi/msirunningelevated-
# MSI condition grammar: https://learn.microsoft.com/windows/win32/msi/conditional-statement-syntax
# InstallShield ISSetAllUsers behavior: https://docs.revenera.com/installshield27helplib/helplibrary/IHelpISSetAllUsers.htm
# Chromium enterprise MSI product tag: https://chromium.googlesource.com/chromium/src/+/main/chrome/updater/win/signing/enterprise_standalone_installer.wxs.xml
# Binary structure consumed here; MSI/MSP/MST are CFB containers:
#
#   D0 CF 11 E0 A1 B1 1A E1 header -> FAT/DIFAT/mini-FAT
#     -> directory/root CLSID -> _StringPool/_StringData/table streams
#
# Root CLSID 000C1084 identifies an installer database, 000C1086 a patch, and
# 000C1082 a transform. This module uses Windows Installer/DTF to read logical
# tables after storage validation; WiX/Advanced Installer/InstallShield are
# authoring classifications over the same database structure.

# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

function Import-Assembly {
  <#
  .SYNOPSIS
    Load the Microsoft.Deployment.WindowsInstaller.Package.dll assembly
  #>

  # Another parser may have loaded the shared runtime first. Resolve DTF from
  # this family's assets rather than the active runtime module's assets.
  $AssetRoot = Join-Path $PSScriptRoot '../../Assets'
  Import-CabinetDependency
  $null = Import-InstallerManagedAssembly -Name 'Microsoft.Deployment.WindowsInstaller.dll' -TypeName 'Microsoft.Deployment.WindowsInstaller.Database' -AssetRoot $AssetRoot
  $null = Import-InstallerManagedAssembly -Name 'Microsoft.Deployment.WindowsInstaller.Package.dll' -TypeName 'Microsoft.Deployment.WindowsInstaller.Package.InstallPackage' -AssetRoot $AssetRoot
}

Import-Assembly

# MSI conditions are parsed by an independent bounded grammar. Do not translate
# database-authored text into PowerShell scriptblocks: the grammars differ and
# PowerShell redirection operators can create files while evaluating malformed
# or only partially translated input.
Import-Module (Join-Path $PSScriptRoot 'MSIAnalysis.psm1') -Scope Local -ErrorAction Stop

# Family-specific MSI interpretation (InstallShield, ChromiumSetup) is loaded through Cordis Dependencies.

# Keep InstallShield authoring-system interpretation separate from generic MSI mechanics.

function Export-MsiBinaryTableStream {
  <#
  .SYNOPSIS
    Export one named MSI Binary-table stream through an already-open database.
  .PARAMETER Database
    Caller-owned DTF database. This helper closes only its view, records, and
    stream; it never closes the database.
  .PARAMETER Name
    Exact Binary.Name primary key selected with a parameterized MSI query.
  .PARAMETER DestinationPath
    Resolved output path for the bounded binary stream.
  .PARAMETER MaximumBytes
    Hard maximum accepted stream size. Copying stops with an error above it.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][Microsoft.Deployment.WindowsInstaller.Database]$Database,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$DestinationPath,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumBytes = 128MB
  )

  $ResolvedDestination = [IO.Path]::GetFullPath($DestinationPath)
  $View = $ParameterRecord = $DataRecord = $InputStream = $OutputStream = $null
  try {
    $View = $Database.OpenView('SELECT `Data` FROM `Binary` WHERE `Name` = ?')
    $ParameterRecord = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
    $ParameterRecord.SetString(1, $Name)
    $View.Execute($ParameterRecord)
    $DataRecord = $View.Fetch()
    if (-not $DataRecord) { throw "MSI Binary table stream '$Name' was not found." }

    # DTF exposes the structured-storage stream without materializing it as a
    # PowerShell byte array. The shared bounded copier rejects oversized data.
    $InputStream = $DataRecord.GetStream(1)
    $OutputStream = [IO.File]::Open($ResolvedDestination, 'CreateNew', 'Write', 'None')
    $null = Copy-BoundedStream -Source $InputStream -Destination $OutputStream -MaximumBytes $MaximumBytes
    return $ResolvedDestination
  } finally {
    if ($OutputStream) { $OutputStream.Dispose() }
    if ($InputStream) { $InputStream.Dispose() }
    if ($DataRecord) { $DataRecord.Close() }
    if ($ParameterRecord) { $ParameterRecord.Close() }
    if ($View) { $View.Close() }
  }
}

function Expand-Msp {
  <#
  .SYNOPSIS
    Extract Transforms from the MSP file
  .PARAMETER Path
    The path to the MSP file
  .PARAMETER Database
    The patch package database object
  .PARAMETER DestinationPath
    Optional output directory. Temporary files are used when omitted.
  .PARAMETER Name
    Optional wildcard selecting transform names. All transforms are extracted when omitted.
  .PARAMETER CollisionAction
    Behavior when a destination transform path already exists.
  .PARAMETER MaximumExpandedBytes
    Maximum aggregate transform bytes allowed to be extracted from the MSP file.
  #>
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSP file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The patch package database object')]
    [Microsoft.Deployment.WindowsInstaller.Package.PatchPackage]$Database,

    [string]$DestinationPath,

    [string]$Name = '*',

    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')]
    [string]$CollisionAction = 'Prompt',

    [ValidateRange(1, [long]::MaxValue)]
    [long]$MaximumExpandedBytes = [long](Get-InstallerToolkitLimits).ArchiveMaximumExpandedBytes
  )

  process {
    $Database = switch ($PSCmdlet.ParameterSetName) {
      'Path' { [Microsoft.Deployment.WindowsInstaller.Package.PatchPackage]::new((Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf)) }
      'Database' { $Database }
      default { throw 'Invalid parameter set.' }
    }

    try {
      $Transforms = @($Database.GetTransforms())
      $OutputRoot = if ([string]::IsNullOrWhiteSpace($DestinationPath)) { $null } else {
        Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
      }
      if ($OutputRoot) { $null = New-Item -Path $OutputRoot -ItemType Directory -Force }
      $TemporaryOutputRoot = if ($OutputRoot) { $null } else { New-TempFolder }
      $StagingRoot = New-TempFolder
      $ReservedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      [long]$TotalWritten = 0
      $Index = 0
      try {
        foreach ($Transform in $Transforms) {
          $Index++
          if (-not (Test-ExtractionPattern -Path ([string]$Transform) -Pattern $Name)) { continue }
          if ($OutputRoot) {
            $LeafName = [IO.Path]::GetFileName([string]$Transform)
            if ([string]::IsNullOrWhiteSpace($LeafName)) { $LeafName = "Transform$Index.mst" }
            if ([IO.Path]::GetExtension($LeafName) -ine '.mst') { $LeafName += '.mst' }
            $Target = Resolve-InstallerExtractionTarget -DestinationPath $OutputRoot -RelativePath $LeafName `
              -CollisionAction $CollisionAction -ReservedPath $ReservedPaths
            if (-not $Target.ShouldWrite) { continue }
            $File = $Target.Path
          } else {
            $File = Join-Path $TemporaryOutputRoot "Transform$Index.mst"
          }
          if ($TotalWritten -ge $MaximumExpandedBytes) {
            throw [System.IO.InvalidDataException]::new("MSP transform extraction exceeds the maximum expanded byte limit ($MaximumExpandedBytes).")
          }
          # Stage extraction to a scratch file before publishing to $File so Overwrite
          # never destroys an existing destination file if the transform exceeds the budget.
          $StagedFile = Join-Path $StagingRoot "StagedTransform$Index.mst"
          $Database.ExtractTransform($Transform, $StagedFile)
          $ExtractedFile = Get-Item -LiteralPath $StagedFile -Force
          if ([long]$ExtractedFile.Length -gt ($MaximumExpandedBytes - $TotalWritten)) {
            Remove-Item -LiteralPath $StagedFile -Force -ErrorAction SilentlyContinue
            throw [System.IO.InvalidDataException]::new("MSP transform extraction exceeds the maximum expanded byte limit ($MaximumExpandedBytes).")
          }
          Move-Item -LiteralPath $StagedFile -Destination $File -Force -ErrorAction Stop
          $TotalWritten += [long]$ExtractedFile.Length
          Write-Output -InputObject (Resolve-InstallerFileSystemPath -Path $File -PathType Leaf)
        }
      } finally {
        Remove-Item -LiteralPath $StagingRoot -Recurse -Force -ErrorAction SilentlyContinue
      }
    } finally {
      switch ($PSCmdlet.ParameterSetName) {
        'Path' { $Database.Close() }
        'Database' { } # Do not close user-provided stream
        default { throw 'Invalid parameter set.' }
      }
    }
  }
}

function Read-MsiProperty {
  <#
  .SYNOPSIS
    Query a value from the MSI file using SQL-like query
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER PatchFile
    Indicate the file is a patch file
  .PARAMETER Database
    The database object
  .PARAMETER TransformPath
    The path to the transform files to be applied
  .PARAMETER PatchPath
    The path to the patch files to be applied
  .PARAMETER Query
    The SQL-like query
  .PARAMETER Field
    The name or number of the field to extract
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Path', HelpMessage = 'Indicate the file is a patch file')]
    [switch]$PatchFile,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [AllowNull()]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath,

    [Parameter(Mandatory, HelpMessage = 'The SQL-like query')]
    [string]$Query,

    [Parameter(HelpMessage = 'The name or number of the field to extract')]
    $Field = 1
  )

  process {
    $View = $null
    $Record = $null
    $Database = switch ($PSCmdlet.ParameterSetName) {
      'Path' {
        $Path = Convert-Path -Path $Path
        $PatchFile ? [Microsoft.Deployment.WindowsInstaller.Package.PatchPackage]::new($Path) : [Microsoft.Deployment.WindowsInstaller.Package.InstallPackage]::new($Path, 'ReadOnly')
      }
      'Database' { $Database }
      default { throw 'Invalid parameter set.' }
    }

    # Apply authored transforms and patch transforms to the in-memory database view before querying;
    # the original package remains opened read-only.
    # Apply the transform if specified
    if ($TransformPath) {
      $TransformPath = Convert-Path -Path $TransformPath
      $Database.ApplyTransform($TransformPath)
    }

    # Apply the patch if specified
    if ($PatchPath) {
      $PatchPath = Convert-Path -Path $PatchPath
      $TransformPaths = Expand-Msp -Path $PatchPath -CollisionAction Rename
      foreach ($TransformPath in $TransformPaths) {
        $Database.ApplyTransform($TransformPath)
        Remove-Item -Path $TransformPath -Force -ErrorAction SilentlyContinue
      }
    }

    try {
      $View = $Database.OpenView($Query)
      $View.Execute()
      $Record = $View.Fetch()
      if (-not $Record) { throw "The Windows Installer query returned no rows: $Query" }
      $Record.GetString($Field)
    } finally {
      if ($Record) { $Record.Close() }
      if ($View) { $View.Close() }
      switch ($PSCmdlet.ParameterSetName) {
        'Path' { $Database.Close() }
        'Database' { } # Do not close user-provided stream
        default { throw 'Invalid parameter set.' }
      }
    }
  }
}

function Get-MsiQueryRow {
  <#
  .SYNOPSIS
    Materialize rows from one read-only MSI SQL query.
  .PARAMETER Database
    Open caller-owned Windows Installer database. This function closes its view/records, not the database.
  .PARAMETER Query
    SQL query over MSI logical tables.
  .PARAMETER FieldNames
    Output property names corresponding positionally to one-based query fields.
  #>
  param (
    [Parameter(Mandatory)]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(Mandatory)]
    [string]$Query,

    [Parameter(Mandatory)]
    [string[]]$FieldNames
  )

  $Rows = [System.Collections.Generic.List[object]]::new()
  $View = $null
  $Record = $null
  try {
    $View = $Database.OpenView($Query)
    $View.Execute()
    while ($Record = $View.Fetch()) {
      try {
        $Row = [ordered]@{}
        for ($Index = 0; $Index -lt $FieldNames.Count; $Index++) {
          $Row[$FieldNames[$Index]] = $Record.GetString($Index + 1)
        }
        $Rows.Add([PSCustomObject]$Row)
      } finally {
        $Record.Close()
        $Record = $null
      }
    }
  } catch {
    $null = $_
    # Optional MSI tables are absent in valid packages; callers treat that as no rows.
  } finally {
    if ($Record) { $Record.Close() }
    if ($View) { $View.Close() }
  }

  return $Rows.ToArray()
}

Import-Module (Join-Path $PSScriptRoot 'MsiSnapshot.psm1') -Scope Local -ErrorAction Stop

function Get-MsiStaticTableInfo {
  <#
  .SYNOPSIS
    Read native database rows and project them with the shared managed-reader snapshot contract.
  .PARAMETER Database
    Caller-owned Windows Installer database. This helper closes query views, not the database.
  #>
  param([Parameter(Mandatory)][Microsoft.Deployment.WindowsInstaller.Database]$Database)

  $tables = @((Get-MsiQueryRow -Database $Database -Query 'SELECT `Name` FROM `_Tables`' -FieldNames @('Name')).Name)
  $rows = @{}
  foreach ($spec in Get-MsiSnapshotTableSpecification) {
    $columns = ($spec.Columns | ForEach-Object { '`' + $_ + '`' }) -join ', '
    $query = 'SELECT ' + $columns + ' FROM `' + $spec.Table + '`'
    $rows[$spec.Table] = @(Get-MsiQueryRow -Database $Database -Query $query -FieldNames $spec.Fields)
  }
  # Detach consumed summary values from DTF before the caller disposes its database.
  $summary = $Database.SummaryInfo
  try {
    $summaryValues = [pscustomobject]@{
      Template = $summary.Template; CreatingApp = $summary.CreatingApp
      Comments = $summary.Comments; WordCount = $summary.WordCount
    }
  } finally { $summary.Dispose() }
  ConvertTo-MsiStaticSnapshot -Rows $rows -Tables $tables -SummaryInfo $summaryValues
}

function Get-MsiAppsAndFeaturesInfo {
  <#
  .SYNOPSIS
    Read static Apps & Features detection metadata from the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([PSCustomObject])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    $Database = switch ($PSCmdlet.ParameterSetName) {
      'Path' {
        $Path = Convert-Path -Path $Path
        [Microsoft.Deployment.WindowsInstaller.Package.InstallPackage]::new($Path, 'ReadOnly')
      }
      'Database' { $Database }
      default { throw 'Invalid parameter set.' }
    }

    try {
      if ($TransformPath) {
        $TransformPath = Convert-Path -Path $TransformPath
        $Database.ApplyTransform($TransformPath)
      }

      if ($PatchPath) {
        $PatchPath = Convert-Path -Path $PatchPath
        $TransformPaths = Expand-Msp -Path $PatchPath -CollisionAction Rename
        foreach ($ExtractedTransformPath in $TransformPaths) {
          $Database.ApplyTransform($ExtractedTransformPath)
          Remove-Item -Path $ExtractedTransformPath -Force -ErrorAction SilentlyContinue
        }
      }

      Get-MsiAppsAndFeaturesInfoFromStaticTableInfo -StaticTableInfo (Get-MsiStaticTableInfo -Database $Database)
    } finally {
      switch ($PSCmdlet.ParameterSetName) {
        'Path' { $Database.Close() }
        'Database' { } # Do not close user-provided stream
        default { throw 'Invalid parameter set.' }
      }
    }
  }
}

function Read-AppsAndFeaturesProductCodeFromMsi {
  <#
  .SYNOPSIS
    Read the ProductCode used by Apps & Features from the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    (Get-MsiAppsAndFeaturesInfo @PSBoundParameters).AppsAndFeaturesProductCode
  }
}

function Read-AppsAndFeaturesInstallerTypeFromMsi {
  <#
  .SYNOPSIS
    Read whether the MSI writes a visible MSI or EXE Apps & Features entry
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    (Get-MsiAppsAndFeaturesInfo @PSBoundParameters).AppsAndFeaturesInstallerType
  }
}

function Test-MsiMsqAppsAndFeaturesEntry {
  <#
  .SYNOPSIS
    Test whether the MSI file writes an extra Apps & Features ProductCode ending with .msq
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([bool])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    (Get-MsiAppsAndFeaturesInfo @PSBoundParameters).HasMsqAppsAndFeaturesEntry
  }
}

function Get-MsiInstallerInfo {
  <#
  .SYNOPSIS
    Read static installer metadata from the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([PSCustomObject])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    $Database = switch ($PSCmdlet.ParameterSetName) {
      'Path' {
        $Path = Convert-Path -Path $Path
        [Microsoft.Deployment.WindowsInstaller.Package.InstallPackage]::new($Path, 'ReadOnly')
      }
      'Database' { $Database }
      default { throw 'Invalid parameter set.' }
    }

    try {
      if ($TransformPath) {
        $TransformPath = Convert-Path -Path $TransformPath
        $Database.ApplyTransform($TransformPath)
      }

      if ($PatchPath) {
        $PatchPath = Convert-Path -Path $PatchPath
        $TransformPaths = Expand-Msp -Path $PatchPath -CollisionAction Rename
        foreach ($ExtractedTransformPath in $TransformPaths) {
          $Database.ApplyTransform($ExtractedTransformPath)
          Remove-Item -Path $ExtractedTransformPath -Force -ErrorAction SilentlyContinue
        }
      }

      # Read all dependent evidence from one logical table projection; this keeps fields mutually
      # consistent and avoids repeated DTF queries.
      $StaticTableInfo = Get-MsiStaticTableInfo -Database $Database
      $nativeDatabase = $Database
      $scriptReader = {
        param($snapshot, $actions)
        if (Get-Command -Name Get-MsiInstallShieldEmbeddedScriptInfo -ErrorAction Ignore) {
          Invoke-MsiOptionalCommand -Name 'Get-MsiInstallShieldEmbeddedScriptInfo' -Arguments @{
            Database        = $nativeDatabase
            StaticTableInfo = $snapshot
            ScriptActions   = $actions
          }
        }
      }.GetNewClosure()
      $chromiumReader = {
        param($snapshot)
        $Enricher = if (Get-Command -Name Get-InstallerMsiEnricher -ErrorAction Ignore) {
          Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise'
        } else { $null }
        if ($null -ne $Enricher) {
          & $Enricher @{
            StaticTableInfo = $snapshot
            Database        = $nativeDatabase
          }
        } elseif (Get-Command -Name Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -ErrorAction Ignore) {
          Invoke-MsiOptionalCommand -Name 'Get-MsiChromiumEnterpriseInfoFromStaticTableInfo' -Arguments @{
            StaticTableInfo = $snapshot
            Database        = $nativeDatabase
          }
        }
      }.GetNewClosure()
      $sourcePath = if ($PSCmdlet.ParameterSetName -ceq 'Path') { $Path }
      Get-MsiInspectionFromStaticSnapshot -StaticTableInfo $StaticTableInfo -InspectScript $scriptReader -InspectChromium $chromiumReader -Path $sourcePath
    } finally {
      switch ($PSCmdlet.ParameterSetName) {
        'Path' { $Database.Close() }
        'Database' { } # Do not close user-provided stream
        default { throw 'Invalid parameter set.' }
      }
    }
  }
}

function Read-ElevationRequirementFromMsi {
  <#
  .SYNOPSIS
    Read an explicit or source-backed WinGet elevation requirement from an MSI.
  .PARAMETER Path
    Path to the MSI database. The path is resolved before Windows Installer
    opens the database.
  .OUTPUTS
    `elevationRequired` when the MSI contains supported elevation behavior;
    otherwise no value. Use Get-MsiInstallerInfo when other metadata is needed.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, Position = 0, ValueFromPipeline)]
    [string]$Path
  )

  process {
    (Get-MsiInstallerInfo -Path $Path).ElevationRequirement
  }
}

function Get-MsiAssociationInfo {
  <#
  .SYNOPSIS
    Read static protocol and file-extension association evidence from an MSI
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory)][string]$Path,
    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory)][Microsoft.Deployment.WindowsInstaller.Database]$Database,
    [string]$TransformPath,
    [AllowNull()][string]$PatchPath
  )
  process { (Get-MsiInstallerInfo @PSBoundParameters).RegistryAssociationInfo }
}

function Read-ProtocolsFromMsi {
  <#
  .SYNOPSIS
    Read literal URL protocol names registered by an MSI
  .PARAMETER Path
    Path to the installer or format artifact read by this function.
  #>
  [OutputType([string[]])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path)
  process { (Get-MsiAssociationInfo -Path $Path).Protocols }
}

function Read-FileExtensionsFromMsi {
  <#
  .SYNOPSIS
    Read literal file extensions registered by an MSI
  .PARAMETER Path
    Path to the installer or format artifact read by this function.
  #>
  [OutputType([string[]])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path)
  process { (Get-MsiAssociationInfo -Path $Path).FileExtensions }
}

function Read-InstallLocationPropertyFromMsi {
  <#
  .SYNOPSIS
    Read the public property used to override the MSI install location
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    (Get-MsiInstallerInfo @PSBoundParameters).InstallLocationProperty
  }
}

function Read-InstallLocationSwitchFromMsi {
  <#
  .SYNOPSIS
    Read the WinGet InstallLocation switch for the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    (Get-MsiInstallerInfo @PSBoundParameters).InstallLocationSwitch
  }
}

function Read-InstallerBuilderFromMsi {
  <#
  .SYNOPSIS
    Read the likely MSI authoring tool from static MSI markers
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    (Get-MsiInstallerInfo @PSBoundParameters).InstallerBuilder
  }
}

function Read-UnsupportedArchitecturesFromMsi {
  <#
  .SYNOPSIS
    Read Windows architectures that the MSI installer does not support
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string[]])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    (Get-MsiInstallerInfo @PSBoundParameters).UnsupportedArchitectures
  }
}

function Test-MsiUnsupportedArchitecture {
  <#
  .SYNOPSIS
    Test whether the MSI installer does not support a Windows architecture
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER Architecture
    The Windows architecture to test
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch file to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([bool])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(Mandatory, HelpMessage = 'The Windows architecture to test')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    $Arguments = @{} + $PSBoundParameters
    $Arguments.Remove('Architecture')
    (Get-MsiInstallerInfo @Arguments).UnsupportedArchitectures -contains $Architecture
  }
}

function Read-ProductVersionFromMsi {
  <#
  .SYNOPSIS
    Read the ProductVersion property value from the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch files to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    Read-MsiProperty @PSBoundParameters -Query "SELECT Value FROM Property WHERE Property='ProductVersion'"
  }
}

function Read-ProductCodeFromMsi {
  <#
  .SYNOPSIS
    Read the ProductCode property value from the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform files to be applied
  .PARAMETER PatchPath
    The path to the patch files to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    Read-MsiProperty @PSBoundParameters -Query "SELECT Value FROM Property WHERE Property='ProductCode'"
  }
}

function Read-UpgradeCodeFromMsi {
  <#
  .SYNOPSIS
    Read the UpgradeCode property value from the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform files to be applied
  .PARAMETER PatchPath
    The path to the patch files to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    Read-MsiProperty @PSBoundParameters -Query "SELECT Value FROM Property WHERE Property='UpgradeCode'"
  }
}

function Read-ProductNameFromMsi {
  <#
  .SYNOPSIS
    Read the ProductName property value from the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform files to be applied
  .PARAMETER PatchPath
    The path to the patch files to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    Read-MsiProperty @PSBoundParameters -Query "SELECT Value FROM Property WHERE Property='ProductName'"
  }
}

function Read-MsiSummaryInfo {
  <#
  .SYNOPSIS
    Read the summary table of the MSI file
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER PatchFile
    Indicate the file is a patch file
  .PARAMETER Database
    The database object
  #>
  [OutputType([Microsoft.Deployment.WindowsInstaller.SummaryInfo])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Path', HelpMessage = 'Indicate the file is a patch file')]
    [switch]$PatchFile,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database
  )

  process {
    $Database = switch ($PSCmdlet.ParameterSetName) {
      'Path' {
        $Path = Convert-Path -Path $Path
        $PatchFile ? [Microsoft.Deployment.WindowsInstaller.Package.PatchPackage]::new($Path) : [Microsoft.Deployment.WindowsInstaller.Package.InstallPackage]::new($Path, 'ReadOnly')
      }
      'Database' { $Database }
      default { throw 'Invalid parameter set.' }
    }

    $Database.SummaryInfo

    switch ($PSCmdlet.ParameterSetName) {
      'Path' { $Database.Close() }
      'Database' { } # Do not close user-provided stream
      default { throw 'Invalid parameter set.' }
    }
  }
}

function Test-WiXInstaller {
  <#
  .SYNOPSIS
    Test whether the MSI file contains WiX authoring markers
  .PARAMETER Path
    The path to the MSI file
  .PARAMETER TransformPath
    The path to the transform file to be applied
  .PARAMETER PatchPath
    The path to the patch files to be applied
  .PARAMETER Database
    The database object
  #>
  [OutputType([bool])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSI file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Database', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The database object')]
    [Microsoft.Deployment.WindowsInstaller.Database]$Database,

    [Parameter(HelpMessage = 'The path to the transform file to be applied')]
    [string]$TransformPath,

    [Parameter(HelpMessage = 'The path to the patch file to be applied')]
    [AllowNull()]
    [string]$PatchPath
  )

  process {
    $Database = switch ($PSCmdlet.ParameterSetName) {
      'Path' {
        $Path = Convert-Path -Path $Path
        [Microsoft.Deployment.WindowsInstaller.Package.InstallPackage]::new($Path, 'ReadOnly')
      }
      'Database' { $Database }
      default { throw 'Invalid parameter set.' }
    }

    # Keep this local to avoid changing Read-MsiProperty's strict scalar behavior.
    function Test-QueryStringMatch {
      <#
      .SYNOPSIS
        Test whether any string field from an optional MSI query satisfies a predicate.
      .PARAMETER Database
        Open caller-owned Windows Installer database.
      .PARAMETER Query
        SQL query whose first field is converted to string.
      .PARAMETER Predicate
        Script block receiving each string. A truthy result stops enumeration.
      #>
      param (
        [Microsoft.Deployment.WindowsInstaller.Database]$Database,
        [string]$Query,
        [scriptblock]$Predicate
      )

      $View = $null
      $Record = $null
      try {
        $View = $Database.OpenView($Query)
        $View.Execute()
        while ($Record = $View.Fetch()) {
          try {
            if (& $Predicate $Record) { return $true }
          } finally {
            $Record.Close()
            $Record = $null
          }
        }
      } catch {
        return $false
      } finally {
        if ($Record) { $Record.Close() }
        if ($View) { $View.Close() }
      }

      return $false
    }

    try {
      if ($TransformPath) {
        $TransformPath = Convert-Path -Path $TransformPath
        $Database.ApplyTransform($TransformPath)
      }

      if ($PatchPath) {
        $PatchPath = Convert-Path -Path $PatchPath
        $TransformPaths = Expand-Msp -Path $PatchPath -CollisionAction Rename
        foreach ($TransformPath in $TransformPaths) {
          $Database.ApplyTransform($TransformPath)
          Remove-Item -Path $TransformPath -Force -ErrorAction SilentlyContinue
        }
      }

      $SummaryInfo = $Database.SummaryInfo
      if ($SummaryInfo) {
        foreach ($Property in $SummaryInfo.GetType().GetProperties()) {
          if (-not $Property.CanRead -or $Property.GetIndexParameters().Count -gt 0) { continue }
          try {
            $Value = [string]$Property.GetValue($SummaryInfo)
            if ($Value -match '(?i)\b(wix|windows installer xml)\b') { return $true }
          } catch {
            continue
          }
        }
      }

      if (Test-QueryStringMatch -Database $Database -Query 'SELECT `Name` FROM `_Tables`' -Predicate {
          param($Record)
          $TableName = $Record.GetString(1)
          $TableName -match '(?i)^Wix'
        }) {
        return $true
      }

      if (Test-QueryStringMatch -Database $Database -Query 'SELECT `Property`, `Value` FROM `Property`' -Predicate {
          param($Record)
          $PropertyName = $Record.GetString(1)
          $PropertyValue = $Record.GetString(2)
          $PropertyName -match '(?i)\bWix' -or $PropertyValue -match '(?i)\b(wix|windows installer xml)\b'
        }) {
        return $true
      }

      # MajorUpgrade output can be the only retained WiX signature. Require both compiler-owned
      # Upgrade action properties and the generated downgrade guard rather than accepting one
      # product-authored string that merely starts with WIX_.
      $HasWiXUpgradeDetection = Test-QueryStringMatch -Database $Database -Query 'SELECT `ActionProperty` FROM `Upgrade`' -Predicate {
        param($Record)
        $Record.GetString(1) -ceq 'WIX_UPGRADE_DETECTED'
      }
      $HasWiXDowngradeDetection = Test-QueryStringMatch -Database $Database -Query 'SELECT `ActionProperty` FROM `Upgrade`' -Predicate {
        param($Record)
        $Record.GetString(1) -ceq 'WIX_DOWNGRADE_DETECTED'
      }
      $HasWiXDowngradeCondition = Test-QueryStringMatch -Database $Database -Query 'SELECT `Condition` FROM `LaunchCondition`' -Predicate {
        param($Record)
        $Record.GetString(1) -match '(?i)^\s*\(?\s*NOT\s+WIX_DOWNGRADE_DETECTED\s*\)?\s*$'
      }
      if ($HasWiXUpgradeDetection -and $HasWiXDowngradeDetection -and $HasWiXDowngradeCondition) {
        return $true
      }

      return $false
    } finally {
      switch ($PSCmdlet.ParameterSetName) {
        'Path' { $Database.Close() }
        'Database' { } # Do not close user-provided stream
        default { throw 'Invalid parameter set.' }
      }
    }
  }
}
