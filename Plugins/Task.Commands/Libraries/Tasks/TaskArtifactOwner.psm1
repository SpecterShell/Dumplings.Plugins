# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

function New-DumplingsTaskArtifactOwner {
  <#
  .SYNOPSIS
    Create a disposable owner for a task's cached installer paths.
  .DESCRIPTION
    Register manual downloads in InstallerFiles using URL keys. Values are
    resolved literally in the caller's PowerShell filesystem location at registration.
    Dispose the owner when the task is done; borrowed paths are never deleted.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Allocates an in-memory owner.')]
  [CmdletBinding()]
  [OutputType([IDisposable])]
  param ()

  if (-not ([Management.Automation.PSTypeName]'Dumplings.Tasks.TaskArtifactOwner').Type) {
    $Source = Join-Path $PSScriptRoot '../../Source/Managed/Tasks/TaskArtifactOwner.cs'
    $null = Import-InstallerManagedSource -Path $Source -TypeName 'Dumplings.Tasks.TaskArtifactOwner'
  }
  $Resolve = [Func[object, string]] {
    param($Path)
    if ($Path -isnot [string] -or [string]::IsNullOrWhiteSpace($Path)) { throw 'Expected a nonempty artifact path string.' }
    $Provider = $Drive = $null
    $Resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$Provider, [ref]$Drive)
    if ($Provider.Name -ne 'FileSystem') { throw "Expected a filesystem artifact path: $Path" }
    [IO.Path]::GetFullPath($Resolved)
  }
  [Dumplings.Tasks.TaskArtifactOwner]::new($Resolve)
}

Export-ModuleMember -Function New-DumplingsTaskArtifactOwner
