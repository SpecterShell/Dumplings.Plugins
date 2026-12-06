# SPDX-License-Identifier: Apache-2.0

Import-Module -Name (Join-Path $PSScriptRoot 'IExpress.psm1') -Scope Local -ErrorAction Stop

function Test-IExpressStructure {
  <#
  .SYNOPSIS
    Recognize IExpress identity and a bounded embedded CAB header without unpacking it.
  .PARAMETER Path
    The candidate PE.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)][string]$Path)

  try {
    $file = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
    $stream = [IO.File]::OpenRead($file)
    try {
      $resources = @(Get-PEResourceInfo -Stream $stream)
      $originalName = [Diagnostics.FileVersionInfo]::GetVersionInfo($file).OriginalFilename
      if ($originalName -notmatch '^(?i)wextract(?:\.exe)?$' -and
        ('CABINET' -notin $resources.Name -or 'RUNPROGRAM' -notin $resources.Name)) { return $false }

      foreach ($resource in $resources) {
        if ($resource.Name -notlike 'CABINET*' -or $resource.Size -lt 36) { continue }
        $header = Read-BinaryBytes -Stream $stream -Offset $resource.Offset -Count 12
        if ([Text.Encoding]::ASCII.GetString($header, 0, 4) -cne 'MSCF') { continue }
        $size = [BitConverter]::ToUInt32($header, 8)
        if ($size -ge 36 -and $size -le $resource.Size) { return $true }
      }
      return $false
    } finally {
      $stream.Dispose()
    }
  } catch {
    return $false
  }
}

Export-ModuleMember -Function Test-IExpressStructure, Get-IExpressInfo, Expand-IExpressInstaller
