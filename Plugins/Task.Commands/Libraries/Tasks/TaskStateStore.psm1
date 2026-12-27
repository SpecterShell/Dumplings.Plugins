# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

$Script:TaskStateConvertFromYaml = $null
$Script:TaskStateConvertToYaml = $null
$Script:TaskStateYamlSerializer = $null

function Initialize-TaskStateYamlCommands {
  if ($null -eq $Script:TaskStateConvertFromYaml -or $null -eq $Script:TaskStateConvertToYaml) {
    $Module = Import-Module -Name powershell-yaml -RequiredVersion 0.4.12 -PassThru -Scope Local -ErrorAction Stop
    $Script:TaskStateConvertFromYaml = $Module.ExportedCommands['ConvertFrom-Yaml']
    $Script:TaskStateConvertToYaml = $Module.ExportedCommands['ConvertTo-Yaml']
    $Script:TaskStateYamlSerializer = & $Module { Get-Serializer ([SerializationOptions]0) }
  }
  $YamlStreamType = ([System.Management.Automation.PSTypeName]'YamlDotNet.RepresentationModel.YamlStream').Type
  if ($YamlStreamType) {
    if (-not ([System.Management.Automation.PSTypeName]'Dumplings.Tasks.TaskYamlFast').Type) {
      $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/Tasks/TaskYamlFast.cs') -ErrorAction Stop).FullName
      if (Get-Command -Name 'Import-DumplingsManagedAssembly' -CommandType Function, Alias -ErrorAction Ignore) {
        $null = Import-DumplingsManagedAssembly -Name 'Dumplings.TaskYamlFast' -Path @($SourcePath) -RequiredType @('Dumplings.Tasks.TaskYamlFast')
      } elseif (Get-Command -Name 'Import-InstallerManagedSource' -CommandType Function, Alias -ErrorAction Ignore) {
        $null = Import-InstallerManagedSource -Path @($SourcePath) -TypeName 'Dumplings.Tasks.TaskYamlFast'
      } else {
        $Mutex = [System.Threading.Mutex]::new($false, 'Local\Dumplings-TaskYamlFast-Loader')
        $Acquired = $false
        try {
          try { $Acquired = $Mutex.WaitOne([TimeSpan]::FromMinutes(2)) } catch [System.Threading.AbandonedMutexException] { $Acquired = $true }
          if ($Acquired -and -not ([System.Management.Automation.PSTypeName]'Dumplings.Tasks.TaskYamlFast').Type) {
            $CacheDir = $null
            $Override = $env:DUMPLINGS_ASSEMBLY_CACHE
            if (-not [string]::IsNullOrWhiteSpace($Override)) {
              $Trimmed = $Override.Trim()
              if ($Trimmed -notin '0', 'off', 'none', 'false') { $CacheDir = [IO.Path]::GetFullPath($Trimmed) }
            } elseif ($IsWindows) {
              $CacheDir = [IO.Path]::GetFullPath((Join-Path ($env:LOCALAPPDATA ?? [IO.Path]::GetTempPath()) 'Dumplings/AssemblyCache'))
            } else {
              $Base = if (-not [string]::IsNullOrWhiteSpace($env:XDG_CACHE_HOME)) { $env:XDG_CACHE_HOME } elseif (-not [string]::IsNullOrWhiteSpace($HOME)) { Join-Path $HOME '.cache' } else { [IO.Path]::GetTempPath() }
              $CacheDir = [IO.Path]::GetFullPath((Join-Path $Base 'dumplings/assemblies'))
            }
            $Loaded = $false
            if ($null -ne $CacheDir) {
              $Platform = if ($IsWindows) { 'Windows' } elseif ($IsLinux) { 'Linux' } elseif ($IsMacOS) { 'macOS' } else { 'Other' }
              $Utf8 = [Text.UTF8Encoding]::new($false)
              $Hasher = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
              try {
                foreach ($Pair in @(
                    @('schema', 'v1'), @('framework', [Runtime.InteropServices.RuntimeInformation]::FrameworkDescription),
                    @('runtime', [Environment]::Version.ToString()), @('platform', $Platform),
                    @('arch', [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()),
                    @('ps', $PSVersionTable.PSVersion.ToString()), @('src-name', [IO.Path]::GetFileName($SourcePath))
                  )) { $Hasher.AppendData($Utf8.GetBytes("$($Pair[0])=$($Pair[1])`0")) }
                $Hasher.AppendData($Utf8.GetBytes([IO.File]::ReadAllText($SourcePath).Replace("`r`n", "`n")))
                $Hasher.AppendData([byte[]]@(0))
                $Hash16 = [Convert]::ToHexString($Hasher.GetHashAndReset()).ToLowerInvariant().Substring(0, 16)
              } finally { $Hasher.Dispose() }
              $TargetDll = Join-Path $CacheDir "Dumplings.TaskYamlFast-${Hash16}.dll"
              if ([IO.File]::Exists($TargetDll)) {
                try {
                  $null = [Reflection.Assembly]::LoadFrom($TargetDll)
                  if (([Management.Automation.PSTypeName]'Dumplings.Tasks.TaskYamlFast').Type) { $Loaded = $true }
                  else { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
                } catch { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
              }
              if (-not $Loaded) {
                $TempDll = $null
                try {
                  $null = [IO.Directory]::CreateDirectory($CacheDir)
                  $TempDll = Join-Path $CacheDir "Dumplings.TaskYamlFast-${Hash16}.${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp.dll"
                  Add-Type -LiteralPath $SourcePath -OutputAssembly $TempDll -ErrorAction Stop
                  $Published = $TargetDll
                  try { [IO.File]::Move($TempDll, $TargetDll, $true) } catch {
                    if ([IO.File]::Exists($TargetDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ }; $Published = $TargetDll }
                    else { $Published = $TempDll }
                  }
                  $TempDll = $null
                  $null = [Reflection.Assembly]::LoadFrom($Published)
                  if (([Management.Automation.PSTypeName]'Dumplings.Tasks.TaskYamlFast').Type) { $Loaded = $true }
                } catch {
                  if ($TempDll -and [IO.File]::Exists($TempDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ } }
                }
              }
            }
            if (-not $Loaded) { Add-Type -LiteralPath $SourcePath -ErrorAction Stop }
          }
        } finally {
          if ($Acquired) { $Mutex.ReleaseMutex() }
          $Mutex.Dispose()
        }
      }
    }
    [Dumplings.Tasks.TaskYamlFast]::Initialize($YamlStreamType)
  }
}

function Read-TaskStateMapping {
  param ([string]$Path)

  Initialize-TaskStateYamlCommands
  $Content = [IO.File]::ReadAllText($Path)
  $Mapping = if (([System.Management.Automation.PSTypeName]'Dumplings.Tasks.TaskYamlFast').Type) {
    [Dumplings.Tasks.TaskYamlFast]::ParseOrdered($Content)
  } else {
    & $Script:TaskStateConvertFromYaml -Yaml $Content -Ordered -ErrorAction Stop
  }
  if ($Mapping -isnot [Collections.IDictionary]) { throw "Expected a YAML mapping in '${Path}'." }
  return $Mapping
}

function Write-TaskStateMapping {
  param ([string]$Path, [Collections.IDictionary]$Mapping, [switch]$Replace)

  Initialize-TaskStateYamlCommands
  # Publish complete YAML by rename. A numeric log is never a replacement target.
  $Temporary = Join-Path ([IO.Path]::GetDirectoryName($Path)) ([IO.Path]::GetRandomFileName())
  try {
    $Yaml = if ($null -ne $Script:TaskStateYamlSerializer -and ([System.Management.Automation.PSTypeName]'Dumplings.Tasks.TaskYamlFast').Type) {
      $Normalized = [Dumplings.Tasks.TaskYamlFast]::NormalizeForSerializer($Mapping)
      $Writer = [IO.StringWriter]::new()
      try {
        $Script:TaskStateYamlSerializer.Serialize($Writer, $Normalized)
        $Writer.ToString()
      } finally { $Writer.Dispose() }
    } else {
      & $Script:TaskStateConvertToYaml -Data $Mapping -ErrorAction Stop
    }
    [IO.File]::WriteAllText($Temporary, $Yaml)
    [IO.File]::Move($Temporary, $Path, $Replace.IsPresent)
  } finally { [IO.File]::Delete($Temporary) }
}

function Get-TaskStateField {
  param ($Target, [string]$Name)
  if ($null -eq $Target) { return $null }
  if ($Target -is [Collections.IDictionary]) {
    if (([Collections.IDictionary]$Target).Contains($Name)) { return , $Target[$Name] }
    return $null
  }
  $Prop = $Target.PSObject.Properties[$Name]
  if ($Prop) { return , $Prop.Value }
  return $null
}

function Test-TaskContextHasDiskState {
  param ($Context)
  if ($null -eq $Context) { return $false }
  $ScriptText = [string](Get-TaskStateField $Context 'ScriptText')
  if (-not [string]::IsNullOrWhiteSpace($ScriptText)) { return $false }
  $ScriptPath = [string](Get-TaskStateField $Context 'ScriptPath')
  if (-not [string]::IsNullOrWhiteSpace($ScriptPath)) { return $true }
  $Path = [string](Get-TaskStateField $Context 'Path')
  return -not [string]::IsNullOrWhiteSpace($Path)
}

function Set-TaskStateField {
  param ($Target, [string]$Name, $Value)
  if ($Target -is [Collections.IDictionary]) {
    $Target[$Name] = $Value
  } elseif ($Target.PSObject.Properties[$Name]) {
    $Target.$Name = $Value
  } else {
    $Target | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
  }
}

function Get-TaskStateDirectory {
  param ($Context)
  $ScriptPath = [string](Get-TaskStateField $Context 'ScriptPath')
  if (-not [string]::IsNullOrWhiteSpace($ScriptPath)) {
    return [IO.Path]::GetDirectoryName($ScriptPath)
  }
  $Path = [string](Get-TaskStateField $Context 'Path')
  if (-not [string]::IsNullOrWhiteSpace($Path)) {
    return $Path
  }
  throw 'Task context requires ScriptPath or Path for disk-backed state.'
}

function Get-TaskStateLog {
  param ($Context, [long]$AfterId = -1)

  $Dir = Get-TaskStateDirectory $Context
  $Numeric = [Collections.Generic.List[psobject]]::new()
  foreach ($FilePath in [IO.Directory]::EnumerateFiles($Dir, 'Log_*.yaml')) {
    $Base = [IO.Path]::GetFileNameWithoutExtension($FilePath)
    if ($Base.Length -gt 4 -and $Base.StartsWith('Log_', [StringComparison]::Ordinal)) {
      $Id = 0L
      if ([long]::TryParse($Base.Substring(4), [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$Id) -and $Id -gt $AfterId) {
        $Numeric.Add([pscustomobject]@{ Id = $Id; Path = $FilePath })
      }
    }
  }
  $Numeric.Sort([Comparison[psobject]] { param($a, $b) $b.Id.CompareTo($a.Id) })
  return $Numeric.ToArray()
}

function Read-TaskStateLog {
  param ($Log)

  $Snapshot = Read-TaskStateMapping $Log.Path
  if ($Snapshot.StateFormat -ne 2 -or $Snapshot.State -isnot [Collections.IDictionary]) {
    throw "Invalid task snapshot '$($Log.Path)'."
  }
  return $Snapshot
}

function Get-TaskStateHead {
  param ($Context)

  $Latest = Get-TaskStateLog $Context | Select-Object -First 1
  if ($Latest) {
    return @{ Id = $Latest.Id; Snapshot = (Read-TaskStateLog $Latest) }
  }
  $Path = Join-Path (Get-TaskStateDirectory $Context) 'State.yaml'
  if (Test-Path -LiteralPath $Path -PathType Leaf) {
    throw "Task checkpoint '${Path}' has no numeric release snapshots."
  }
}

function Get-TaskMetadataLookupIdentity {
  param ([Collections.IDictionary]$Lookup)

  $Identity = Copy-Object $Lookup
  $null = $Identity.Remove('currentVersion')
  return $Identity
}

function Add-TaskPendingMetadataItem {
  param ([Collections.IDictionary]$Data, [long]$Id, [Collections.IDictionary]$Ice, [Collections.IDictionary]$State)

  if ($Ice.Target -and $Ice.Lookup -is [Collections.IDictionary]) {
    $LookupIdentity = Get-TaskMetadataLookupIdentity $Ice.Lookup
    foreach ($Item in $Data.PendingMetadata) {
      if ($Item.Lookup -is [Collections.IDictionary] -and (Test-ObjectValueEqual $Item.Target $Ice.Target) -and
        (Test-ObjectValueEqual (Get-TaskMetadataLookupIdentity $Item.Lookup) $LookupIdentity)) {
        if ($Item.SnapshotId -lt $Id) {
          # A replay can supply new metadata without publishing the release again.
          if ($Item.Target.PublicationBindings.Count) { $Item.PublicationSnapshotId ??= $Item.SnapshotId }
          $Item.SnapshotId = $Id
          # Keep the original retry input and receipts; accepted values still need delivery confirmation.
          $Item.PendingFields = [string[]]@(foreach ($Field in $Item.PendingFields) {
              if ($Field -cin $Ice.Fields -and $Field -cnotin $Ice.MissingFields) {
                $Value = switch -CaseSensitive ($Field) {
                  ReleaseTime { $State.ReleaseTime }
                  { $_ -cin 'ReleaseNotes', 'ReleaseNotesUrl' } {
                    ($State.Locale | Where-Object { $_.Locale -ceq $Ice.Target.PackageLocale -and $_.Key -ceq $Field } | Select-Object -First 1).Value
                  }
                }
                if (($Value -is [string] -and ![string]::IsNullOrWhiteSpace($Value)) -or ($Field -ceq 'ReleaseTime' -and $Value -is [datetime])) {
                  if (!$Item['Values'].Contains($Field)) { $Item['Values'][$Field] = $Value }
                  continue
                }
              }
              $Field
            })
        }
        return
      }
    }
  }
  if (-not $Ice.MissingFields -or $Ice.RetryRuns -le 0) { return }
  $Item = [ordered]@{
    SnapshotId    = $Id
    Target        = Copy-Object $Ice.Target
    Lookup        = Copy-Object $Ice.Lookup
    PendingFields = @($Ice.MissingFields)
    RemainingRuns = [int]$Ice.RetryRuns
    Values        = [ordered]@{}
    LastRunId     = $null
  }
  if ($Ice.Target.PublicationBindings.Count) { $Item.PublicationSnapshotId = $Id }
  $Data.PendingMetadata = @($Data.PendingMetadata) + $Item
}

function Get-DumplingsTaskData {
  <#
  .SYNOPSIS
    Return the mutable, invocation-local data mapping for a StateFormat 2 package task.
  .PARAMETER Context
    Package task context. Pending metadata is recovered on first read. Keep
    completed and exhausted rows so a new snapshot of the same target and lookup
    cannot restart retries. The lookup's currentVersion is a cursor, not identity.
  .OUTPUTS
    The cached dictionary, with PendingMetadata initialized to an array.
  #>
  [CmdletBinding()]
  [OutputType([Collections.IDictionary])]
  param ([Parameter(Mandatory)]$Context)

  $ExistingTaskData = Get-TaskStateField $Context 'TaskData'
  if ($null -ne $ExistingTaskData) { return $ExistingTaskData }

  $Path = Join-Path (Get-TaskStateDirectory $Context) 'Data.yaml'
  $Stored = if (Test-Path -LiteralPath $Path -PathType Leaf) { Read-TaskStateMapping $Path } else { [ordered]@{} }
  $Data = Copy-Object $Stored
  if ($Data.Contains('PendingMetadata') -and ($Data.PendingMetadata -isnot [Collections.IList])) {
    throw "Expected a PendingMetadata sequence in '${Path}'."
  }
  $Data.PendingMetadata = @(foreach ($Item in $Data.PendingMetadata) { $Item })
  foreach ($Item in $Data.PendingMetadata) {
    if ($Item -isnot [Collections.IDictionary] -or $Item.SnapshotId -le 0) {
      throw "Invalid PendingMetadata entry in '${Path}'."
    }
    if ('PublicationSnapshotId' -in $Item.psbase.Keys) {
      $PublicationSnapshotId = 0L
      if (![long]::TryParse([string]$Item.PublicationSnapshotId, [ref]$PublicationSnapshotId) -or
        $PublicationSnapshotId -le 0 -or $PublicationSnapshotId -gt $Item.SnapshotId) {
        throw "Invalid PendingMetadata publication snapshot in '${Path}'."
      }
    }
  }
  $Scanned = [long]($Data.LastScannedSnapshotId ?? 0)
  foreach ($Log in (Get-TaskStateLog $Context -AfterId $Scanned | Sort-Object Id)) {
    $Snapshot = Read-TaskStateLog $Log
    foreach ($Ice in $Snapshot.IceSnapshot) { Add-TaskPendingMetadataItem -Data $Data -Id $Log.Id -Ice $Ice -State $Snapshot.State }
    $Data.LastScannedSnapshotId = $Log.Id
  }
  Set-TaskStateField -Target $Context -Name 'SavedTaskData' -Value $Stored
  Set-TaskStateField -Target $Context -Name 'TaskData' -Value $Data
  return $Data
}

function Save-DumplingsTaskData {
  <#
  .SYNOPSIS
    Save a changed task data mapping when EnableWrite is set and Dry is not.
  .PARAMETER Context
    StateFormat 2 package task context that owns the cached mapping.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Runner preferences govern task writes.')]
  [CmdletBinding()]
  param ([Parameter(Mandatory)]$Context)

  if (-not $Global:DumplingsPreference.EnableWrite -or $Global:DumplingsPreference['Dry']) { return }
  if (-not (Test-TaskContextHasDiskState $Context)) { return }
  $Data = Get-DumplingsTaskData -Context $Context
  $Saved = Copy-Object $Data
  $RawPriorSaved = Get-TaskStateField $Context 'SavedTaskData'
  $PriorSaved = if ($RawPriorSaved -is [Collections.IDictionary]) { $RawPriorSaved } else { [ordered]@{} }
  # An empty implicit queue doesn't require a new file or rewrite of provider data.
  if (-not $Saved.PendingMetadata.Count -and -not ([Collections.IDictionary]$PriorSaved).Contains('PendingMetadata')) {
    $null = $Saved.Remove('PendingMetadata')
  }
  foreach ($ObsoleteKey in @('Submissions', 'FullSubmissionAttempts')) {
    if (([Collections.IDictionary]$Saved).Contains($ObsoleteKey)) {
      $null = $Saved.Remove($ObsoleteKey)
    }
  }
  if (Test-ObjectValueEqual $Saved $PriorSaved) { return }
  Write-TaskStateMapping -Path (Join-Path (Get-TaskStateDirectory $Context) 'Data.yaml') -Mapping $Saved -Replace
  Set-TaskStateField -Target $Context -Name 'SavedTaskData' -Value $Saved
}

function Get-DumplingsTaskPreviousCursor {
  <#
  .SYNOPSIS
    Return the request cursor that yielded the latest accepted release.
  .PARAMETER Context
    StateFormat 2 package task context.
  .PARAMETER CursorField
    If no input was recorded, read the newest prior distinct value of this
    saved upstream cursor field. The default is Version, never RealVersion.
  .OUTPUTS
    The recorded cursor or prior source version (string). No output if neither exists.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ([Parameter(Mandatory)]$Context, [ValidateNotNullOrEmpty()][string]$CursorField = 'Version')

  $Head = Get-TaskStateHead $Context
  if (-not $Head) { return }
  if ($null -ne $Head.Snapshot.SourceInputCursor) { return [string]$Head.Snapshot.SourceInputCursor }
  $Current = [string]$Head.Snapshot.State[$CursorField]
  foreach ($Log in (Get-TaskStateLog $Context)) {
    if ($Log.Id -eq $Head.Id) { continue }
    $Cursor = [string](Read-TaskStateLog $Log).State[$CursorField]
    if ($Cursor -and $Cursor -cne $Current) { return $Cursor }
  }
}

function Initialize-DumplingsTaskState {
  <#
  .SYNOPSIS
    Load the accepted release and recover pending registrations for a package task context.
  .PARAMETER Context
    Newly constructed package task. This command never writes files.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)]$Context)

  $Head = Get-TaskStateHead $Context
  if ($Head) {
    $LastState = Get-TaskStateField $Context 'LastState'
    foreach ($Key in $Head.Snapshot.State.psbase.Keys) { $LastState[$Key] = $Head.Snapshot.State[$Key] }
    Set-TaskStateField $Context 'SnapshotId' $Head.Id
  } else {
    $Status = Get-TaskStateField $Context 'Status'
    if ($null -ne $Status) { $Status.Add('New') }
  }
  $Data = Get-DumplingsTaskData -Context $Context
  $SigBaseline = if ($Data -is [Collections.IDictionary] -and ([Collections.IDictionary]$Data).Contains('InstallerSignatures')) { Copy-Object $Data['InstallerSignatures'] } else { $null }
  Set-TaskStateField $Context 'InstallerSignatureBaseline' $SigBaseline
}

function Get-TaskStateComparison {
  param ($State)

  [ordered]@{
    Version           = $State.Version
    InstallerUrls     = @($State.Installer | ForEach-Object { [string]$_.InstallerUrl })
    InstallerTracking = $State.InstallerTracking
  }
}

function Remove-DeliveredHistoricalPendingMetadataEntry {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Data,
    [Parameter(Mandatory)][long]$AcceptedSnapshotId,
    [AllowNull()][string]$AcceptedVersion
  )
  if ([string]::IsNullOrWhiteSpace($AcceptedVersion)) { return }
  if (-not $Data.Contains('PendingMetadata') -or $Data['PendingMetadata'] -isnot [Collections.IList]) { return }
  $Retained = [Collections.Generic.List[object]]::new()
  foreach ($Item in @($Data['PendingMetadata'])) {
    $Prune = $false
    if ($Item -is [Collections.IDictionary]) {
      $ItemStatus = if ($Item.Contains('DeliveryStatus')) { [string]$Item['DeliveryStatus'] } else { '' }
      $ItemPending = @(if ($Item.Contains('PendingFields') -and $null -ne $Item['PendingFields']) { $Item['PendingFields'] })
      $ItemValuesCount = if ($Item.Contains('Values') -and $Item['Values'] -is [Collections.IDictionary]) { $Item['Values'].psbase.Count } else { 0 }
      $ItemSnap = 0L
      $HasItemSnap = $Item.Contains('SnapshotId') -and [long]::TryParse([string]$Item['SnapshotId'], [ref]$ItemSnap) -and $ItemSnap -gt 0
      $TargetObj = if ($Item.Contains('Target') -and $Item['Target'] -is [Collections.IDictionary]) { $Item['Target'] } else { $null }
      $ItemPkgVer = if ($null -ne $TargetObj -and $TargetObj.Contains('PackageVersion')) { [string]$TargetObj['PackageVersion'] } else { '' }
      $ItemSrcVer = if ($null -ne $TargetObj -and $TargetObj.Contains('SourceVersion')) { [string]$TargetObj['SourceVersion'] } else { '' }
      if ($ItemStatus -ceq 'Delivered' -and
        $ItemPending.Count -eq 0 -and
        $ItemValuesCount -eq 0 -and
        $HasItemSnap -and $ItemSnap -lt $AcceptedSnapshotId -and
        -not [string]::IsNullOrWhiteSpace($ItemPkgVer) -and
        $ItemPkgVer -cne $AcceptedVersion -and
        ([string]::IsNullOrWhiteSpace($ItemSrcVer) -or $ItemSrcVer -cne $AcceptedVersion)) {
        $Prune = $true
      }
    }
    if (-not $Prune) { $Retained.Add($Item) }
  }
  $Data['PendingMetadata'] = @($Retained.ToArray())
}

function Write-DumplingsTaskSnapshot {
  <#
  .SYNOPSIS
    Commit a prepared v2 release, then persist pending work and its comparison checkpoint.
  .PARAMETER Context
    StateFormat 2 package task with optional IceSnapshot and SourceInputCursor.
  .PARAMETER CurrentState
    Complete prepared release. Runtime signer history is persisted separately.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)]$Context, [Parameter(Mandatory)][Collections.IDictionary]$CurrentState)

  if (-not $Global:DumplingsPreference.EnableWrite -or $Global:DumplingsPreference['Dry']) { return }
  if (-not (Test-TaskContextHasDiskState $Context)) { return }
  $EffectiveState = $CurrentState
  $TaskVerifications = Get-TaskStateField $Context 'InstallerVerifications'
  $TaskConfig = Get-TaskStateField $Context 'Config'
  $TaskVerificationConfig = if ($TaskConfig -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskConfig).Contains('InstallerVerification')) { $TaskConfig['InstallerVerification'] } else { $null }
  $HasProtection = ($null -ne $TaskVerificationConfig) -or ($null -ne $TaskVerifications -and $TaskVerifications.Count -gt 0)
  if ($HasProtection) {
    $AcquisitionPolicy = if ($TaskConfig -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskConfig).Contains('WinGetInstallerAcquisitionPolicy')) {
      Resolve-InstallerAcquisitionPolicy -Policy $TaskConfig['WinGetInstallerAcquisitionPolicy']
    } else { 'Full' }
    $ExistingFilesValue = Get-TaskStateField $Context 'InstallerFiles'
    $ExistingFiles = if ($null -ne $ExistingFilesValue) { @($ExistingFilesValue) } else { @() }
    $ExistingEvidenceValue = Get-TaskStateField $Context 'InstallerFileEvidence'
    $ExistingEvidence = if ($null -ne $ExistingEvidenceValue) { $ExistingEvidenceValue } else { @{} }
    $TaskServices = Get-TaskStateField $Context 'Services'
    $TaskPathValue = Get-TaskStateField $Context 'Path'
    $TaskPath = if ($null -ne $TaskPathValue) { [string]$TaskPathValue } else { $null }
    $Verified = Invoke-PackageTaskInstallerVerification -CandidateState $CurrentState `
      -VerificationConfig $TaskVerificationConfig -Verifications $TaskVerifications -TaskRootPath $TaskPath `
      -AcquisitionPolicy $AcquisitionPolicy -ExistingFileMaps $ExistingFiles -ExistingFileEvidence $ExistingEvidence `
      -Services $TaskServices
    if ($Verified.Protected) {
      $EffectiveState = $Verified.CandidateState
      if ($Verified.StagedFiles.Count -gt 0 -and $ExistingFilesValue -is [Collections.IDictionary]) {
        foreach ($Pair in $Verified.StagedFiles.GetEnumerator()) { $ExistingFilesValue[$Pair.Key] = $Pair.Value }
      }
      if ($ExistingEvidenceValue -is [Collections.IDictionary]) {
        foreach ($EvPath in $Verified.FileEvidence.Keys) {
          Merge-InstallerFileEvidence -Destination $ExistingEvidenceValue -Path $EvPath -Entry $Verified.FileEvidence[$EvPath]
        }
      }
    }
  }
  $Data = Get-DumplingsTaskData -Context $Context
  $Head = Get-TaskStateHead $Context
  $State = Copy-Object $EffectiveState
  $null = $State.Remove('InstallerSignatures')
  $Snapshot = [ordered]@{ StateFormat = 2; State = $State }
  $SourceInputCursor = Get-TaskStateField $Context 'SourceInputCursor'
  if ($null -ne $SourceInputCursor) { $Snapshot.SourceInputCursor = [string]$SourceInputCursor }
  $IceSnapshotValue = Get-TaskStateField $Context 'IceSnapshot'
  if ($IceSnapshotValue) {
    $Registrations = @(foreach ($Ice in $IceSnapshotValue) {
        [ordered]@{ Target = $Ice.Target; Lookup = $Ice.Lookup; Fields = @($Ice.Fields); RetryRuns = [int]$Ice.RetryRuns; MissingFields = @($Ice.MissingFields) }
      })
    # Keep the existing mapping for single-locale tasks and read both shapes on restart.
    $Snapshot.IceSnapshot = $IceSnapshotValue -is [Collections.IDictionary] ? $Registrations[0] : $Registrations
  }

  $Directory = Get-TaskStateDirectory $Context
  if ($Head.Id -and (Test-ObjectValueEqual $State $Head.Snapshot.State) -and
    (-not $Snapshot.Contains('IceSnapshot') -or (Test-ObjectValueEqual $Snapshot.IceSnapshot $Head.Snapshot.IceSnapshot)) -and
    (-not $Snapshot.Contains('SourceInputCursor') -or (Test-ObjectValueEqual $Snapshot.SourceInputCursor $Head.Snapshot.SourceInputCursor))) {
    # Replaying the same accepted release does not create a fresh retry budget.
    Set-TaskStateField -Target $Context -Name 'SnapshotId' -Value $Head.Id
  } else {
    $Id = [long]($Head.Id ?? 0) + 1L
    $Path = Join-Path $Directory ('Log_{0}.yaml' -f $Id.ToString([Globalization.CultureInfo]::InvariantCulture))
    Write-TaskStateMapping -Path $Path -Mapping $Snapshot
    Set-TaskStateField -Target $Context -Name 'SnapshotId' -Value $Id
    if ($Context -is [Collections.IDictionary] -or $Context.PSObject.Properties['WrittenStatePath']) {
      Set-TaskStateField -Target $Context -Name 'WrittenStatePath' -Value $Path
    }
    foreach ($Ice in $Snapshot.IceSnapshot) { Add-TaskPendingMetadataItem -Data $Data -Id $Id -Ice $Ice -State $State }
    $Data.LastScannedSnapshotId = $Id
    $AcceptedVer = if ($State -is [Collections.IDictionary] -and $State.Contains('Version') -and -not [string]::IsNullOrWhiteSpace([string]$State['Version'])) {
      [string]$State['Version']
    } else {
      $null
    }
    Remove-DeliveredHistoricalPendingMetadataEntry -Data $Data -AcceptedSnapshotId $Id -AcceptedVersion $AcceptedVer
  }
  Save-DumplingsTaskData -Context $Context

  $WriteCheckpoint = if ($TaskConfig -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskConfig).Contains('WriteCheckpoint')) { $TaskConfig['WriteCheckpoint'] } else { $true }
  if ($false -eq $WriteCheckpoint) { return }
  $Path = Join-Path $Directory 'State.yaml'
  $Comparison = Get-TaskStateComparison $State
  $Checkpoint = if (Test-Path -LiteralPath $Path -PathType Leaf) { Read-TaskStateMapping $Path }
  $CurrentSnapshotId = Get-TaskStateField $Context 'SnapshotId'
  if ($Checkpoint.StateFormat -ne 2 -or -not (Test-ObjectValueEqual $Comparison $Checkpoint.Comparison)) {
    Write-TaskStateMapping -Path $Path -Mapping ([ordered]@{ StateFormat = 2; SnapshotId = $CurrentSnapshotId; Comparison = $Comparison }) -Replace
  }
}

Export-ModuleMember -Function Get-DumplingsTaskData, Save-DumplingsTaskData, Get-DumplingsTaskPreviousCursor, Initialize-DumplingsTaskState, Write-DumplingsTaskSnapshot
