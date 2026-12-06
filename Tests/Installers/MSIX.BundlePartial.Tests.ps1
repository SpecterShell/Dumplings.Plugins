#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Selected MSIX bundle application evidence' -Tag Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsixHttpRangeTestServer.ps1')
    foreach ($Name in 'Runtime', 'Binary', 'Archive', 'InstallerDiagnostics') {
      Import-Module (Resolve-DumplingsTestModulePath "Plugins/Installer.Toolkit/Libraries/Infrastructure/$Name.psm1") -ErrorAction Stop
    }
    Import-Module (Resolve-DumplingsTestModulePath 'Plugins/Installer.MSIX/Libraries/Installers/MSIX.psm1') -ErrorAction Stop
    Import-Module (Resolve-DumplingsTestModulePath 'Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1') -ErrorAction Stop

    function Write-BundleTestEntry ($Zip, [string]$Name, [byte[]]$Bytes, [IO.Compression.CompressionLevel]$Compression = 'NoCompression') {
      $Member = $Zip.CreateEntry($Name, $Compression).Open()
      try { $Member.Write($Bytes) } finally { $Member.Dispose() }
    }

    function New-BundleTestArchive ([string]$Case = 'valid') {
      $Name = $Case -eq 'wrong name' ? 'Fixture.Other' : 'Fixture.Bundle'
      $Publisher = $Case -eq 'wrong publisher' ? 'CN=Other' : 'CN=Example'
      $Architecture = $Case -eq 'wrong architecture' ? 'arm64' : 'x64'
      $Version = $Case -eq 'wrong version' ? '5.6.7.9' : '5.6.7.8'
      $ResourceId = $Case -eq 'wrong resource ID' ? 'other' : ''
      $InnerXml = "<Package xmlns='http://schemas.microsoft.com/appx/manifest/foundation/windows10'><Identity Name='$Name' Publisher='$Publisher' Version='$Version' ProcessorArchitecture='$Architecture' ResourceId='$ResourceId'/></Package>"
      $Buffer = [IO.MemoryStream]::new()
      try {
        $Zip = [IO.Compression.ZipArchive]::new($Buffer, 'Create', $true)
        try {
          Write-BundleTestEntry $Zip '[Content_Types].xml' ([byte[]](1))
          Write-BundleTestEntry $Zip 'AppxBlockMap.xml' ([byte[]](2))
          Write-BundleTestEntry $Zip 'AppxManifest.xml' ([Text.Encoding]::UTF8.GetBytes($InnerXml))
          if ($Case -eq 'duplicate nested manifest') { Write-BundleTestEntry $Zip 'appxmanifest.xml' ([Text.Encoding]::UTF8.GetBytes($InnerXml)) }
          if ($Case -ne 'no nested signature') {
            $Signature = $Case -eq 'large signature' ? [byte[]]::new(8KB) : [byte[]](5, 6, 7)
            Write-BundleTestEntry $Zip 'AppxSignature.p7x' $Signature
          }
          Write-BundleTestEntry $Zip 'application.bin' ([byte[]]::new(96KB))
        } finally { $Zip.Dispose() }
        $Inner = $Buffer.ToArray()
      } finally { $Buffer.Dispose() }

      $Buffer = [IO.MemoryStream]::new()
      $Selected = 'media/chosen.msix'
      try {
        $Zip = [IO.Compression.ZipArchive]::new($Buffer, 'Create', $true)
        try {
          Write-BundleTestEntry $Zip 'chosen.msix' ([byte[]]::new(96KB))
          Write-BundleTestEntry $Zip 'resources.msix' ([byte[]](2))
          $DataOffset = $Buffer.Position + 30 + [Text.Encoding]::UTF8.GetByteCount($Selected)
          $Codec = $Case -eq 'deflated' ? 'Fastest' : 'NoCompression'
          Write-BundleTestEntry $Zip $Selected $Inner $Codec
          if ($Case -eq 'duplicate ZIP member') { Write-BundleTestEntry $Zip 'MEDIA/CHOSEN.MSIX' $Inner }
          $AuthoredName = switch ($Case) {
            'wrong path' { 'other/chosen.msix' }
            'wrong path case' { 'MEDIA/chosen.msix' }
            'unsafe path' { '../chosen.msix' }
            default { $Selected }
          }
          $AuthoredArchitecture = $Case -eq 'neutral only' ? 'neutral' : 'x64'
          $AuthoredOffset = $DataOffset + [int]($Case -eq 'wrong offset')
          $AuthoredLength = $Inner.Length + [int]($Case -eq 'wrong length')
          $Row = "<Package Type='application' Architecture='$AuthoredArchitecture' Version='5.6.7.8' FileName='$AuthoredName' Offset='$AuthoredOffset' Size='$AuthoredLength'/>"
          if ($Case -eq 'duplicate application row') { $Row += $Row }
          $BundleXml = "<Bundle xmlns='http://schemas.microsoft.com/appx/2013/bundle'><Identity Name='Fixture.Bundle' Publisher='CN=Example' Version='90.0.0.0'/><Packages><Package Type='resource' Architecture='x64' FileName='resources.msix'/>$Row</Packages></Bundle>"
          Write-BundleTestEntry $Zip 'AppxMetadata/AppxBundleManifest.xml' ([Text.Encoding]::UTF8.GetBytes($BundleXml))
          if ($Case -eq 'duplicate outer manifest') { Write-BundleTestEntry $Zip 'AppxMetadata/AppxBundleManifest.xml' ([Text.Encoding]::UTF8.GetBytes($BundleXml)) }
          Write-BundleTestEntry $Zip '[Content_Types].xml' ([byte[]](3))
          Write-BundleTestEntry $Zip 'AppxBlockMap.xml' ([byte[]](4))
          Write-BundleTestEntry $Zip 'AppxSignature.p7x' ([byte[]](8, 9))
        } finally { $Zip.Dispose() }
        [pscustomobject]@{ Bytes = $Buffer.ToArray(); Offset = $DataOffset; Length = $Inner.Length }
      } finally { $Buffer.Dispose() }
    }
  }

  It 'uses the exact authored path in a borrowed subrange and keeps nested signature evidence separate' {
    $Fixture = New-BundleTestArchive
    $Prefix = 41
    $Bytes = [byte[]]::new($Prefix + $Fixture.Bytes.Length + 19)
    $Fixture.Bytes.CopyTo($Bytes, $Prefix)
    $Source = [IO.MemoryStream]::new($Bytes, $false)
    try {
      $Source.Position = 17
      $Result = Get-MSIXBundlePackagePartialInfo -Stream $Source -Architecture x64 -Offset $Prefix -Length $Fixture.Bytes.Length -IncludePackageSignature
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.EvidenceOnly | Should -BeTrue
      $Result.WholeFileVerified | Should -BeFalse
      $Result.Selection.FileName | Should -BeExactly 'media/chosen.msix'
      $Result.Selection.Offset | Should -Be ($Prefix + $Fixture.Offset)
      $Result.Selection.Length | Should -Be $Fixture.Length
      $Result.Metadata.BundleIdentity.Version | Should -BeExactly '90.0.0.0'
      $Result.Metadata.PackageManifest.Package.Identity.Version | Should -BeExactly '5.6.7.8'
      $Result.Metadata.PackageManifest.Package.Identity.ProcessorArchitecture | Should -BeExactly 'x64'
      $Result.Metadata.PackageSignaturePartSha256 | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]](5, 6, 7))))
      $Result.Metadata.PSObject.Properties.Name | Should -Not -Contain 'SignatureSha256'
      $Outer = Get-MSIXPartialInfo -Stream $Source -Offset $Prefix -Length $Fixture.Bytes.Length
      $Outer.Metadata.SignatureSha256 | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]](8, 9))))
      $Outer.Metadata.PSObject.Properties.Name | Should -Not -Contain 'PackageSignaturePartSha256'
      $Result.BytesRead | Should -BeGreaterThan $Result.PackageBytesRead
      $Source.Position | Should -Be 17
      $Source.CanRead | Should -BeTrue
    } finally { $Source.Dispose() }
  }

  It 'leaves nested signatures unrequested and uses null for a requested absent signature' {
    foreach ($Case in 'large signature', 'no nested signature') {
      $Fixture = New-BundleTestArchive $Case
      $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
      try {
        $Skipped = Get-MSIXBundlePackagePartialInfo -Stream $Source -Architecture x64 -MaximumMetadataEntryBytes 1KB
        $Skipped.Status | Should -BeExactly 'Complete' -Because $Skipped.Diagnostic
        $Skipped.Metadata.PSObject.Properties.Name | Should -Not -Contain 'PackageSignaturePartSha256'
        $Requested = Get-MSIXBundlePackagePartialInfo -Stream $Source -Architecture x64 -MaximumMetadataEntryBytes 1KB -IncludePackageSignature
        if ($Case -eq 'large signature') {
          $Requested.Reason | Should -BeExactly 'LimitExceeded' -Because $Requested.Diagnostic
          $Requested.Metadata | Should -BeNullOrEmpty
        } else {
          $Requested.Status | Should -BeExactly 'Complete' -Because $Requested.Diagnostic
          $Requested.ObtainedFields | Should -Contain 'PackageSignaturePartSha256'
          $Requested.Metadata.PackageSignaturePartSha256 | Should -BeNullOrEmpty
        }
      } finally { $Source.Dispose() }
    }
  }

  It 'returns no metadata for a <Case>' -ForEach @(
    @{ Case = 'neutral only'; Reason = 'Unsupported' }
    @{ Case = 'deflated'; Reason = 'Unsupported' }
    @{ Case = 'wrong path'; Reason = 'Malformed' }
    @{ Case = 'wrong path case'; Reason = 'Malformed' }
    @{ Case = 'unsafe path'; Reason = 'Malformed' }
    @{ Case = 'duplicate ZIP member'; Reason = 'Malformed' }
    @{ Case = 'duplicate application row'; Reason = 'Malformed' }
    @{ Case = 'duplicate outer manifest'; Reason = 'Malformed' }
    @{ Case = 'duplicate nested manifest'; Reason = 'Malformed' }
    @{ Case = 'wrong offset'; Reason = 'Malformed' }
    @{ Case = 'wrong length'; Reason = 'Malformed' }
    @{ Case = 'wrong architecture'; Reason = 'Malformed' }
    @{ Case = 'wrong publisher'; Reason = 'Malformed' }
    @{ Case = 'wrong name'; Reason = 'Malformed' }
    @{ Case = 'wrong resource ID'; Reason = 'Malformed' }
    @{ Case = 'wrong version'; Reason = 'Malformed' }
    @{ Case = 'outer budget'; Reason = 'LimitExceeded'; Options = @{ MaximumReadBytes = 16 } }
    @{ Case = 'nested budget'; Reason = 'LimitExceeded'; Options = @{ MaximumPackageReadBytes = 16 } }
  ) {
    $Fixture = New-BundleTestArchive $Case
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    try {
      $Source.Position = 17
      $ReadOptions = $Options ?? @{}
      $Result = Get-MSIXBundlePackagePartialInfo -Stream $Source -Architecture x64 @ReadOptions
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly $Reason -Because $Result.Diagnostic
      $Result.Metadata | Should -BeNullOrEmpty
      $Result.ObtainedFields | Should -BeNullOrEmpty
      $Source.Position | Should -Be 17
      $Source.CanRead | Should -BeTrue
    } finally { $Source.Dispose() }
  }

  It 'matches the pinned NanaZip <Architecture> package without reading the sibling interior' -Tag RealFixture -ForEach @(
    @{ Architecture = 'x64'; DataOffset = 6235645; DataLength = 6046804; SiblingStart = 66; SiblingLength = 6235491 }
    @{ Architecture = 'arm64'; DataOffset = 66; DataLength = 6235491; SiblingStart = 6235645; SiblingLength = 6046804 }
  ) {
    $Relative = 'Installers/MSIX/M2Team.NanaZip/7.0.1882.0/NanaZip_7.0.1882.0.msixbundle'
    $Path = Resolve-DumplingsTestFixturePath -RelativePath $Relative
    if (![IO.File]::Exists($Path)) {
      Set-ItResult -Skipped -Because "Pinned fixture is not cached: $Relative"
      return
    }
    Get-DumplingsTestFixtureHash -Path $Path | Should -BeExactly 'C32C33E5A59A0D02DB89F1E85889F942CD7B22AD81110289214187C20E2B6168'
    $Selected = "NanaZipPackage_7.0.1882.0_$Architecture.msix"
    $BundleZip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
      $Entry = $BundleZip.GetEntry($Selected)
      $Input = $Entry.Open()
      $Spool = $PackageZip = $Reader = $null
      try {
        $Spool = New-InstallerSeekableStream -SourceStream $Input -MaximumBytes $Entry.Length -MemoryThresholdBytes 1MB
        $PackageZip = [IO.Compression.ZipArchive]::new($Spool.Stream, 'Read', $true)
        $Reader = [IO.StreamReader]::new($PackageZip.GetEntry('AppxManifest.xml').Open())
        $Reference = [xml]$Reader.ReadToEnd()
      } finally {
        foreach ($Resource in $Reader, $PackageZip, $Spool, $Input) { if ($Resource) { $Resource.Dispose() } }
      }
    } finally { $BundleZip.Dispose() }

    $Local = Get-MSIXBundlePackagePartialInfo -Path $Path -Architecture $Architecture
    $Local.Status | Should -BeExactly 'Complete' -Because $Local.Diagnostic
    $Local.Selection.FileName | Should -BeExactly $Selected
    $Local.Selection.Offset | Should -Be $DataOffset
    $Local.Selection.Length | Should -Be $DataLength
    $Local.Selection.UsesZip64Footer | Should -BeTrue
    $Local.Metadata.PackageManifest.OuterXml | Should -BeExactly $Reference.OuterXml
    $Server = Start-MSIXHttpTestServer -Path $Path
    $Outer = $null
    $BlockSize = 4KB
    try {
      $Outer = New-WinGetHttpRangeStream -Uri $Server.Uri -BlockSize $BlockSize -MaxRequests 96 -MaxBytes 512KB
      $Outer.Position = 17
      $Remote = Get-MSIXBundlePackagePartialInfo -Stream $Outer -Architecture $Architecture
      $Remote.Status | Should -BeExactly 'Complete' -Because $Remote.Diagnostic
      $Remote.Metadata.PackageManifest.OuterXml | Should -BeExactly $Reference.OuterXml
      foreach ($Read in $Local, $Remote) {
        $Read.BytesRead | Should -BeLessThan 256KB
        $Read.PackageBytesRead | Should -BeLessThan 128KB
      }
      $Outer.Position | Should -Be 17
      $Outer.CanRead | Should -BeTrue
    } finally {
      if ($Outer) { $Outer.Dispose() }
      Stop-MSIXHttpTestServer $Server
    }
    $Gets = @($Server.Requests.ToArray() | Where-Object Request -Like 'GET *')
    $Gets.Count | Should -BeGreaterThan 0
    @($Gets | Where-Object Status -NE '206 Partial Content') | Should -HaveCount 0
    # The shared locator scans the maximum ZIP footer window at EOF. Transport
    # blocks may also straddle a member boundary, but must not enter its interior.
    $SiblingInteriorEnd = [Math]::Min($SiblingStart + $SiblingLength - $BlockSize, (Get-Item -LiteralPath $Path).Length - 65557 - $BlockSize)
    foreach ($Get in $Gets) {
      $Get.Range | Should -Match '\Abytes=\d+-\d+\z'
      $First, $Last = $Get.Range.Substring(6).Split('-')
      ([long]$First -lt $SiblingInteriorEnd -and [long]$Last -ge $SiblingStart + $BlockSize) | Should -BeFalse
    }
    $Received = ($Gets | Measure-Object BodyBytes -Sum).Sum
    $Received | Should -BeLessThan 512KB
    Write-Verbose "NanaZip ${Architecture}: $Received response bytes in $($Gets.Count) ranged GETs; $($Remote.PackageBytesRead) nested logical bytes." -Verbose:($env:DUMPLINGS_TEST_RANGE_METRICS -eq '1')
  }
}
