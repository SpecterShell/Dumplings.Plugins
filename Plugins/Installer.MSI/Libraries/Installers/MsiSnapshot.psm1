#Requires -Version 7.6
# SPDX-License-Identifier: MIT

function Get-MsiSnapshotTableSpecification {
  <#
  .SYNOPSIS
    Return the table and field mapping shared by native and managed MSI readers.
  .OUTPUTS
    Mapping records. Table is the database name, Columns are physical names and Fields are snapshot names.
  #>
  [CmdletBinding()]
  param()

  $specification = [ordered]@{
    Property                    = @('Properties'; 'Property,Value'; 'Property,Value')
    Directory                   = @('DirectoryRows'; 'Directory,Directory_Parent,DefaultDir'; 'Directory,DirectoryParent,DefaultDir')
    Component                   = @('ComponentRows'; 'Component,Directory_,KeyPath,Attributes'; 'Component,Directory,KeyPath,Attributes')
    Binary                      = @('BinaryNames'; 'Name'; 'Name')
    CustomAction                = @('CustomActionRows'; 'Action,Type,Source,Target'; 'Action,Type,Source,Target')
    InstallExecuteSequence      = @('SequenceRows'; 'Action,Condition,Sequence'; 'Action,Condition,Sequence')
    InstallUISequence           = @('SequenceRows'; 'Action,Condition,Sequence'; 'Action,Condition,Sequence')
    AdminExecuteSequence        = @('SequenceRows'; 'Action,Condition,Sequence'; 'Action,Condition,Sequence')
    AdminUISequence             = @('SequenceRows'; 'Action,Condition,Sequence'; 'Action,Condition,Sequence')
    AdvtExecuteSequence         = @('SequenceRows'; 'Action,Condition,Sequence'; 'Action,Condition,Sequence')
    LaunchCondition             = @('LaunchConditionRows'; 'Condition,Description'; 'Condition,Description')
    Registry                    = @('RegistryRows'; 'Registry,Root,Key,Name,Value,Component_'; 'Registry,Root,Key,Name,Value,Component')
    Extension                   = @('ExtensionRows'; 'Extension,Component_,ProgId_,MIME_,Feature_'; 'Extension,Component,ProgId,Mime,Feature')
    ProgId                      = @('ProgIdRows'; 'ProgId,ProgId_Parent,Class_,Description,Icon_,IconIndex'; 'ProgId,ParentProgId,Class,Description,Icon,IconIndex')
    Verb                        = @('VerbRows'; 'Extension_,Verb,Sequence,Command,Argument'; 'Extension,Verb,Sequence,Command,Argument')
    MIME                        = @('MimeRows'; 'ContentType,Extension_,CLSID'; 'ContentType,Extension,ClassId')
    ISSetupPrerequisites        = @('InstallShieldPrerequisiteRows'; 'ISSetupPrerequisites,ISBuildSourcePath,Order,ISSetupLocation,ISReleaseFlags'; 'Name,BuildSourcePath,Order,SetupLocation,ReleaseFlags')
    ISFeatureSetupPrerequisites = @('InstallShieldFeaturePrerequisiteRows'; 'Feature_,ISSetupPrerequisites_'; 'Feature,Name')
  }
  foreach ($table in $specification.Keys) {
    $entry = $specification[$table]
    [pscustomobject]@{ Table = $table; Output = $entry[0]; Columns = $entry[1].Split(','); Fields = $entry[2].Split(',') }
  }
}

function Expand-MsiFormattedPropertyValue {
  <#
  .SYNOPSIS
    Substitute known Property values in registry evidence, leaving other MSI formatting intact.
  .PARAMETER Value
    Authored MSI formatted string.
  .PARAMETER Properties
    Snapshot Property map. Its comparison semantics match the existing native projection.
  #>
  param([AllowNull()][string]$Value, [Parameter(Mandatory)][hashtable]$Properties)

  if ($null -eq $Value) { return $null }
  if ($Value.IndexOf('[') -lt 0 -or $Properties.Count -eq 0) { return $Value }
  if (([System.Management.Automation.PSTypeName]'Dumplings.WindowsInstaller.Partial.MsiSnapshotProjector').Type) {
    return [Dumplings.WindowsInstaller.Partial.MsiSnapshotProjector]::ExpandFormattedPropertyValue($Value, $Properties)
  }
  $resolvedProperties = $Properties
  [regex]::Replace($Value, '\[([^\]]+)\]', {
      param($match)
      if ($resolvedProperties.ContainsKey($match.Groups[1].Value)) { $resolvedProperties[$match.Groups[1].Value] } else { $match.Value }
    })
}

function ConvertTo-MsiStaticSnapshot {
  <#
  .SYNOPSIS
    Project reader-owned row sets into the classifier's backend-independent snapshot.
  .PARAMETER Rows
    Table-keyed row arrays whose fields have already been mapped using the shared specification.
    Values use DTF GetString semantics: numeric strings and empty strings for null cells.
  .PARAMETER Tables
    Complete persistent table name catalog, including tables not selected for analysis.
  .PARAMETER SummaryInfo
    Detached summary values used by classification: Template, CreatingApp, Comments and WordCount.
  .OUTPUTS
    Snapshot with properties, named row sets and a detached summary. Does not mutate input rows.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][Collections.IDictionary]$Rows,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Tables,
    [Parameter(Mandatory)]$SummaryInfo
  )

  $properties = @{}
  foreach ($row in $Rows['Property']) { $properties[$row.Property] = $row.Value }
  $snapshot = [ordered]@{ Properties = $properties; Tables = $Tables }
  $sequences = [Collections.Generic.List[object]]::new()
  foreach ($spec in Get-MsiSnapshotTableSpecification) {
    if ($spec.Table -ceq 'Property') { continue }
    $values = @($Rows[$spec.Table] | Where-Object { $null -ne $_ })
    if ($spec.Output -ceq 'SequenceRows') {
      foreach ($row in $values) {
        $sequences.Add([pscustomobject][ordered]@{ Table = $spec.Table; Action = $row.Action; Condition = $row.Condition; Sequence = $row.Sequence })
      }
    } elseif ($spec.Table -ceq 'Binary') {
      $snapshot.BinaryNames = [string[]]@($values | ForEach-Object Name)
    } elseif ($spec.Table -ceq 'Registry') {
      $snapshot.RegistryRows = @(foreach ($row in $values) {
          [pscustomobject]@{
            Registry = $row.Registry; Root = $row.Root
            Key   = Expand-MsiFormattedPropertyValue -Value $row.Key -Properties $properties
            Name  = $row.Name
            Value = Expand-MsiFormattedPropertyValue -Value $row.Value -Properties $properties
            Component = $row.Component; OriginalKey = $row.Key; OriginalValue = $row.Value
          }
        })
    } else { $snapshot[$spec.Output] = $values }
  }
  $snapshot.SequenceRows = $sequences.ToArray()
  $snapshot.SummaryInfo = [pscustomobject]@{
    Template = $SummaryInfo.Template; CreatingApp = $SummaryInfo.CreatingApp
    Comments = $SummaryInfo.Comments; WordCount = $SummaryInfo.WordCount
  }
  [pscustomobject]$snapshot
}

Export-ModuleMember -Function Get-MsiSnapshotTableSpecification, Expand-MsiFormattedPropertyValue, ConvertTo-MsiStaticSnapshot
