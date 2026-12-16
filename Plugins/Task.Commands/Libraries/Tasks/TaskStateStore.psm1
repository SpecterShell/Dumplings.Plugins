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
      if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
        $null = Import-DumplingsManagedAssembly -Name 'Dumplings.TaskYamlFast' -Path @($SourcePath) -RequiredType @('Dumplings.Tasks.TaskYamlFast')
      } elseif (Get-Command -Name 'Import-InstallerManagedSource' -ErrorAction Ignore) {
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

function Get-TaskStateLog {
  param ($Context, [switch]$Legacy, [long]$AfterId = -1)

  $Dir = [IO.Path]::GetDirectoryName($Context.ScriptPath)
  if ($Legacy) {
    $LegacyMatches = [Collections.Generic.List[IO.FileInfo]]::new()
    foreach ($FilePath in [IO.Directory]::EnumerateFiles($Dir, 'Log_*.yaml')) {
      $Name = [IO.Path]::GetFileName($FilePath)
      if ($Name -match '^Log_\d{8}T\d{6}Z(?:_.+)?\.yaml$') {
        $LegacyMatches.Add([IO.FileInfo]::new($FilePath))
      }
    }
    $LegacyMatches.Sort([Comparison[IO.FileInfo]] { param($a, $b) [string]::Compare($b.Name, $a.Name, [StringComparison]::OrdinalIgnoreCase) })
    return $LegacyMatches.ToArray()
  }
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
  $Path = Join-Path (Split-Path -Parent $Context.ScriptPath) 'State.yaml'
  if (Test-Path -LiteralPath $Path -PathType Leaf) {
    $State = Read-TaskStateMapping $Path
    if ($State.StateFormat -eq 2) { throw "Task checkpoint '${Path}' has no numeric release snapshots." }
    return @{ Snapshot = @{ State = $State } }
  }
  $Latest = Get-TaskStateLog $Context -Legacy | Select-Object -First 1
  if ($Latest) { return @{ Snapshot = @{ State = (Read-TaskStateMapping $Latest.FullName) } } }
}

function Get-TaskMetadataLookupIdentity {
  param ([Collections.IDictionary]$Lookup)

  $Identity = Copy-Object $Lookup
  $Identity.Remove('currentVersion')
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

  if ($Context.Config.StateFormat -ne 2) { throw 'Task data requires Config.StateFormat: 2.' }
  if ($null -ne $Context.TaskData) { return $Context.TaskData }

  $Path = Join-Path (Split-Path -Parent $Context.ScriptPath) 'Data.yaml'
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
  $Context.SavedTaskData = $Stored
  $Context.TaskData = $Data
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
  $Data = Get-DumplingsTaskData -Context $Context
  $Saved = Copy-Object $Data
  # An empty implicit queue doesn't require a new file or rewrite of provider data.
  if (-not $Saved.PendingMetadata.Count -and -not $Context.SavedTaskData.Contains('PendingMetadata')) {
    $Saved.Remove('PendingMetadata')
  }
  if (Test-ObjectValueEqual $Saved $Context.SavedTaskData) { return }
  Write-TaskStateMapping -Path (Join-Path (Split-Path -Parent $Context.ScriptPath) 'Data.yaml') -Mapping $Saved -Replace
  $Context.SavedTaskData = $Saved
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

  if ($Context.Config.StateFormat -ne 2) { throw 'Task history requires Config.StateFormat: 2.' }
  $Head = Get-TaskStateHead $Context
  if (-not $Head) { return }
  if ($null -ne $Head.Snapshot.SourceInputCursor) { return [string]$Head.Snapshot.SourceInputCursor }
  $Current = [string]$Head.Snapshot.State[$CursorField]
  foreach ($Log in (Get-TaskStateLog $Context)) {
    if ($Log.Id -eq $Head.Id) { continue }
    $Cursor = [string](Read-TaskStateLog $Log).State[$CursorField]
    if ($Cursor -and $Cursor -cne $Current) { return $Cursor }
  }
  foreach ($Log in (Get-TaskStateLog $Context -Legacy)) {
    $Cursor = [string](Read-TaskStateMapping $Log.FullName)[$CursorField]
    if ($Cursor -and $Cursor -cne $Current) { return $Cursor }
  }
}

function Initialize-DumplingsTaskState {
  <#
  .SYNOPSIS
    Load the accepted release and recover pending registrations for a v2 context.
  .PARAMETER Context
    Newly constructed StateFormat 2 package task. This command never writes files.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)]$Context)

  $Head = Get-TaskStateHead $Context
  if ($Head) {
    foreach ($Key in $Head.Snapshot.State.psbase.Keys) { $Context.LastState[$Key] = $Head.Snapshot.State[$Key] }
    $Context.SnapshotId = $Head.Id
  } else { $Context.Status.Add('New') }
  $Data = Get-DumplingsTaskData -Context $Context
  $Context.InstallerSignatureBaseline = Copy-Object ($Data.InstallerSignatures ?? $Context.LastState.InstallerSignatures)
}

function Get-TaskStateComparison {
  param ($State)

  [ordered]@{
    Version           = $State.Version
    InstallerUrls     = @($State.Installer | ForEach-Object { [string]$_.InstallerUrl })
    InstallerTracking = $State.InstallerTracking
  }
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
  $EffectiveState = $CurrentState
  $TaskVerifications = if ($Context -is [Collections.IDictionary] -and $Context.Contains('InstallerVerifications')) {
    $Context['InstallerVerifications']
  } elseif ($Context.PSObject.Properties['InstallerVerifications']) {
    $Context.InstallerVerifications
  } else { $null }
  $TaskConfig = if ($Context -is [Collections.IDictionary]) { $Context['Config'] } else { $Context.Config }
  $TaskVerificationConfig = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('InstallerVerification')) { $TaskConfig['InstallerVerification'] } else { $null }
  $HasProtection = ($null -ne $TaskVerificationConfig) -or ($null -ne $TaskVerifications -and $TaskVerifications.Count -gt 0)
  if ($HasProtection) {
    $RawAcquisitionPolicy = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('WinGetInstallerAcquisitionPolicy')) {
      [string]$TaskConfig['WinGetInstallerAcquisitionPolicy']
    } else { '' }
    $AcquisitionPolicy = Resolve-InstallerAcquisitionPolicy -Policy $RawAcquisitionPolicy
    $ExistingFiles = if ($Context.PSObject.Properties['InstallerFiles'] -and $null -ne $Context.InstallerFiles) { @($Context.InstallerFiles) } else { @() }
    $ExistingEvidence = if ($Context.PSObject.Properties['InstallerFileEvidence'] -and $null -ne $Context.InstallerFileEvidence) { $Context.InstallerFileEvidence } else { @{} }
    $TaskServices = if ($Context.PSObject.Properties['Services']) { $Context.Services } else { $null }
    $TaskPath = if ($Context.PSObject.Properties['Path']) { [string]$Context.Path } else { $null }
    $Verified = Invoke-PackageTaskInstallerVerification -CandidateState $CurrentState `
      -VerificationConfig $TaskVerificationConfig -Verifications $TaskVerifications -TaskRootPath $TaskPath `
      -AcquisitionPolicy $AcquisitionPolicy -ExistingFileMaps $ExistingFiles -ExistingFileEvidence $ExistingEvidence `
      -Services $TaskServices
    if ($Verified.Protected) {
      $EffectiveState = $Verified.CandidateState
      if ($Verified.StagedFiles.Count -gt 0 -and $Context.PSObject.Properties['InstallerFiles'] -and $Context.InstallerFiles -is [Collections.IDictionary]) {
        foreach ($Pair in $Verified.StagedFiles.GetEnumerator()) { $Context.InstallerFiles[$Pair.Key] = $Pair.Value }
      }
      if ($Context.PSObject.Properties['InstallerFileEvidence'] -and $Context.InstallerFileEvidence -is [Collections.IDictionary]) {
        foreach ($EvPath in $Verified.FileEvidence.Keys) {
          Merge-InstallerFileEvidence -Destination $Context.InstallerFileEvidence -Path $EvPath -Entry $Verified.FileEvidence[$EvPath]
        }
      }
    }
  }
  $Data = Get-DumplingsTaskData -Context $Context
  $Head = Get-TaskStateHead $Context
  $State = Copy-Object $EffectiveState
  $State.Remove('InstallerSignatures')
  $Snapshot = [ordered]@{ StateFormat = 2; State = $State }
  if ($null -ne $Context.SourceInputCursor) { $Snapshot.SourceInputCursor = [string]$Context.SourceInputCursor }
  if ($Context.IceSnapshot) {
    $Registrations = @(foreach ($Ice in $Context.IceSnapshot) {
        [ordered]@{ Target = $Ice.Target; Lookup = $Ice.Lookup; Fields = @($Ice.Fields); RetryRuns = [int]$Ice.RetryRuns; MissingFields = @($Ice.MissingFields) }
      })
    # Keep the existing mapping for single-locale tasks and read both shapes on restart.
    $Snapshot.IceSnapshot = $Context.IceSnapshot -is [Collections.IDictionary] ? $Registrations[0] : $Registrations
  }

  $Directory = Split-Path -Parent $Context.ScriptPath
  if ($Head.Id -and (Test-ObjectValueEqual $State $Head.Snapshot.State) -and
    (-not $Snapshot.Contains('IceSnapshot') -or (Test-ObjectValueEqual $Snapshot.IceSnapshot $Head.Snapshot.IceSnapshot)) -and
    (-not $Snapshot.Contains('SourceInputCursor') -or (Test-ObjectValueEqual $Snapshot.SourceInputCursor $Head.Snapshot.SourceInputCursor))) {
    # Replaying the same accepted release does not create a fresh retry budget.
    $Context.SnapshotId = $Head.Id
  } else {
    $Id = [long]($Head.Id ?? 0) + 1L
    $Path = Join-Path $Directory ('Log_{0}.yaml' -f $Id.ToString([Globalization.CultureInfo]::InvariantCulture))
    Write-TaskStateMapping -Path $Path -Mapping $Snapshot
    $Context.SnapshotId = $Id
    foreach ($Ice in $Snapshot.IceSnapshot) { Add-TaskPendingMetadataItem -Data $Data -Id $Id -Ice $Ice -State $State }
    $Data.LastScannedSnapshotId = $Id
  }
  Save-DumplingsTaskData -Context $Context

  if ($false -eq ($Context.Config.WriteCheckpoint ?? $true)) { return }
  $Path = Join-Path $Directory 'State.yaml'
  $Comparison = Get-TaskStateComparison $State
  $Checkpoint = if (Test-Path -LiteralPath $Path -PathType Leaf) { Read-TaskStateMapping $Path }
  if ($Checkpoint.StateFormat -ne 2 -or -not (Test-ObjectValueEqual $Comparison $Checkpoint.Comparison)) {
    Write-TaskStateMapping -Path $Path -Mapping ([ordered]@{ StateFormat = 2; SnapshotId = $Context.SnapshotId; Comparison = $Comparison }) -Replace
  }
}

Export-ModuleMember -Function Get-DumplingsTaskData, Save-DumplingsTaskData, Get-DumplingsTaskPreviousCursor, Initialize-DumplingsTaskState, Write-DumplingsTaskSnapshot
