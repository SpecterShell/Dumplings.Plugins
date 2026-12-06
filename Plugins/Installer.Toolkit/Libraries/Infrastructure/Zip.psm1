# SPDX-License-Identifier: Apache-2.0
Import-Module (Join-Path $PSScriptRoot 'Runtime.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Binary.psm1') -Scope Local -ErrorAction Stop

function Get-InstallerZipMemberRange {
  <#
  .SYNOPSIS
    Locate one exact stored ZIP file without opening its payload.
  .PARAMETER Stream
    Borrowed readable, seekable ZIP at offset zero. The position is restored and
    the stream remains open. To inspect a ZIP member, supply a bounded view.
  .PARAMETER RelativeFilePath
    Exact case-sensitive slash-separated file path. Case aliases are ambiguous.
  .PARAMETER MaximumReadBytes
    Cumulative logical bytes across footer, directory, local header and any
    data descriptor. Configure HTTP budgets separately. A caller can pass a
    shared bounded view to charge this lookup and subsequent payload reads.
  .OUTPUTS
    Detached name, source-relative Offset, Length, declared Crc32, UsesZip64Footer
    and BytesRead. The range excludes the data descriptor. Only a single-disk
    classic or fixed ZIP64 footer with ordinary member fields is supported.
    The selected file must be unencrypted and stored. The payload CRC and
    whole archive are not verified.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$RelativeFilePath,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = [long](Get-InstallerToolkitLimits).ZipMemberMaximumReadBytes
  )
  if (!$Stream.CanSeek -or !$Stream.CanRead) { throw [ArgumentException]::new('Expected a readable, seekable ZIP.', 'Stream') }
  $Source = Join-Path $PSScriptRoot '../../Source/Managed/InstallerInfrastructure/ZipStoredMember.cs'
  $null = Import-InstallerManagedSource -Path $Source -TypeName 'Dumplings.InstallerInfrastructure.ZipStoredMember'
  $Saved = $Stream.Position
  $View = $null
  $Complete = $false
  try {
    $View = New-BoundedReadStream -Stream $Stream -Offset 0 -Length $Stream.Length -LeaveOpen -MaximumReadBytes $MaximumReadBytes
    $Member = [Dumplings.InstallerInfrastructure.ZipStoredMember]::Find($View, $RelativeFilePath)
    $Result = [pscustomobject][ordered]@{
      Name = $Member.Name; Offset = $Member.Offset; Length = $Member.Length; Crc32 = $Member.Crc32
      UsesZip64Footer = $Member.UsesZip64Footer; BytesRead = $View.BytesRead
    }
    $Complete = $true
  } finally {
    ${View}?.Dispose()
    try { $Stream.Position = $Saved }
    catch { if ($Complete) { throw } }
  }
  $Result
}

Export-ModuleMember -Function Get-InstallerZipMemberRange

