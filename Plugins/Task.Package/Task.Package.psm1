# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

function New-DumplingsPackageTaskContext {
  <#
  .SYNOPSIS
    Create a package task context with independent release state and installer ownership.
  .PARAMETER Properties
    Task Name, Path, and optional Config dictionary.
  .OUTPUTS
    A data context. The runner owns its ArtifactOwner; standalone callers must
    dispose that owner themselves.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Allocates task state and an empty artifact owner.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param([Parameter(Mandatory)][ValidateNotNull()][Collections.IDictionary]$Properties)

  $context = New-DumplingsTaskContextData -Properties $Properties
  $lastState = [ordered]@{ Version = $null; Installer = @(); Locale = @() }
  $status = [Collections.Generic.List[string]]::new()
  $logs = [Collections.Generic.List[string]]::new()
  if ($context.Config.StateFormat -ne 2) {
    $statePath = Join-Path (Split-Path -Parent $context.ScriptPath) 'State.yaml'
    if (Test-Path -LiteralPath $statePath) {
      $stored = Read-DumplingsTaskDictionary -Path $statePath
      if ($stored) {
        foreach ($key in $stored.psbase.Keys) { $lastState[$key] = $stored[$key] }
      }
    } else {
      $status.Add('New')
    }
  }
  if ('Notes' -in $context.Config.psbase.Keys) { $logs.Add([string]$context.Config['Notes']) }

  $owner = New-DumplingsTaskArtifactOwner
  $task = [pscustomobject]($context + [ordered]@{
      Type                       = 'PackageTask'
      LastState                  = $lastState
      CurrentState               = [ordered]@{ Version = $null; Installer = @(); Locale = @() }
      Status                     = $status
      Logs                       = $logs
      ArtifactOwner              = $owner
      InstallerFiles             = $owner.InstallerFiles
      InstallerFileEvidence      = [ordered]@{}
      InstallerSignatureRecords  = [ordered]@{}
      InstallerSignatureFiles    = [ordered]@{}
      InstallerSignatureSources  = [ordered]@{}
      InstallerSignatureBaseline = $null
      WrittenStatePath           = $null
      TaskData                   = $null
      SavedTaskData              = $null
      IceSnapshot                = $null
      SourceInputCursor          = $null
      SnapshotId                 = $null
      PendingTaskUpdate          = $null
      PublicationResults         = [Collections.Generic.List[object]]::new()
      MessageEnabled             = $false
      MessageSession             = [Collections.Generic.List[Tuple[string, long]]]::new()
      MessageSessionGeneration   = 0L
      LastQueuedMessage          = $null
      LastQueuedSessionKey       = $null
      LastQueuedTicket           = $null
    })
  try {
    if ($task.Config.StateFormat -eq 2) { Initialize-DumplingsTaskState -Context $task }
    return $task
  } catch {
    $owner.Dispose()
    throw
  }
}

Export-ModuleMember -Function New-DumplingsPackageTaskContext
