# SPDX-License-Identifier: Apache-2.0

Describe 'Partial MSIX outer metadata' -Tag Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestFixture.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsixHttpRangeTestServer.ps1')
    foreach ($Name in 'Runtime', 'Binary', 'InstallerDiagnostics') {
      Import-Module (Resolve-DumplingsTestModulePath "Plugins/Installer.Toolkit/Libraries/Infrastructure/$Name.psm1") -DisableNameChecking -ErrorAction Stop
    }
    Import-Module (Resolve-DumplingsTestModulePath 'Plugins/Installer.MSIX/Libraries/Installers/MSIX.psm1') -DisableNameChecking -ErrorAction Stop
    Import-Module (Resolve-DumplingsTestModulePath 'Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1') -DisableNameChecking -ErrorAction Stop

    function New-PartialMSIXFixture {
      param ([string]$Path, [switch]$Bundle, [byte[]]$Signature, [switch]$BadXml, [switch]$MissingBlockMap)
      $ManifestPath = $Bundle ? 'AppxMetadata/AppxBundleManifest.xml' : 'AppxManifest.xml'
      $Root = $Bundle ? 'Bundle' : 'Package'
      $Namespace = $Bundle ? 'http://schemas.microsoft.com/appx/2013/bundle' : 'http://schemas.microsoft.com/appx/manifest/foundation/windows10'
      $Manifest = $BadXml ? '<not-finished' : "<$Root xmlns='$Namespace'><Identity Name='Example.App' Publisher='CN=Example' Version='1.2.3.4'/></$Root>"
      $Parts = [ordered]@{
        '[Content_Types].xml' = [Text.Encoding]::UTF8.GetBytes('types')
        'AppxBlockMap.xml'    = [Text.Encoding]::UTF8.GetBytes('map')
        $ManifestPath         = [Text.Encoding]::UTF8.GetBytes($Manifest)
      }
      if ($MissingBlockMap) { $Parts.Remove('AppxBlockMap.xml') }
      if ($null -ne $Signature) { $Parts['AppxSignature.p7x'] = $Signature }
      $Parts[$(if ($Bundle) { 'nested.msix' } else { 'payload.bin' })] = [byte[]]::new(384KB)
      $Zip = [IO.Compression.ZipFile]::Open($Path, 'Create')
      try {
        foreach ($Part in $Parts.GetEnumerator()) {
          $Entry = $Zip.CreateEntry($Part.Key, 'NoCompression').Open()
          try { $Entry.Write($Part.Value) } finally { $Entry.Dispose() }
        }
      } finally { $Zip.Dispose() }
    }

    function Assert-PartialFailure ($Result, [string]$Reason) {
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly $Reason
      $Result.Diagnostic | Should -Not -BeNullOrEmpty
      $Result.Metadata | Should -BeNullOrEmpty
      $Result.ObtainedFields | Should -BeNullOrEmpty
      $Result.UnavailableFields | Should -Be $Result.RequestedFields
      $Result.EvidenceOnly | Should -BeTrue
      $Result.WholeFileVerified | Should -BeFalse
    }
  }

  It 'matches local and loopback <Kind> evidence without acquiring its payload' -ForEach @(
    @{ Kind = 'Package'; Bundle = $false }
    @{ Kind = 'Bundle'; Bundle = $true }
  ) {
    $Path = Join-Path $TestDrive "$Kind.msix"
    $Signature = [Text.Encoding]::ASCII.GetBytes('synthetic signature part, not a verified signature')
    New-PartialMSIXFixture -Path $Path -Bundle:$Bundle -Signature $Signature
    $Local = Get-MSIXPartialInfo -Path $Path -MaximumReadBytes 64KB
    $Local.Status | Should -BeExactly 'Complete'
    $Local.EvidenceScope | Should -BeExactly 'MSIXOuterMetadata'
    $Local.EvidenceOnly | Should -BeTrue
    $Local.WholeFileVerified | Should -BeFalse
    $Local.RequestedFields | Should -Be @('Manifest', 'PackageKind', 'SignatureSha256')
    $Local.ObtainedFields | Should -Be $Local.RequestedFields
    $Local.UnavailableFields | Should -BeNullOrEmpty
    $Local.Metadata.PackageKind | Should -BeExactly $Kind
    $Local.Metadata.SignatureSha256 | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Signature)))

    $File = [IO.File]::Open($Path, 'Open', 'Read', 'None')
    try {
      $Top = Get-MSIXTopLevelInfo -Stream $File
      $Local.Metadata.Manifest.OuterXml | Should -BeExactly $Top.Manifest.OuterXml
      $Local.Metadata.SignatureSha256 | Should -BeExactly $Top.SignatureSha256
      $Local.SourceRange.Length | Should -Be $File.Length
    } finally { $File.Dispose() }

    $Server = Start-MSIXHttpTestServer -Path $Path
    try {
      $Remote = New-WinGetHttpRangeStream -Uri $Server.Uri -BlockSize 4KB -MaxRequests 32 -MaxBytes 64KB -RecordRanges
      try {
        $Remote.Position = 11
        $Actual = Get-MSIXPartialInfo -Stream $Remote -MaximumReadBytes 64KB
        $Actual.Status | Should -BeExactly 'Complete' -Because $Actual.Diagnostic
        $Actual.Metadata.Manifest.OuterXml | Should -BeExactly $Local.Metadata.Manifest.OuterXml
        $Actual.Metadata.PackageKind | Should -BeExactly $Kind
        $Actual.Metadata.SignatureSha256 | Should -BeExactly $Local.Metadata.SignatureSha256
        $Actual.BytesRead | Should -Be $Local.BytesRead
        $Remote.Position | Should -Be 11
        $Remote.CanRead | Should -BeTrue
        $Remote.CompletedRanges.Count | Should -BeGreaterThan 0
        $Remote.ResponseBytesRead | Should -BeLessThan $Remote.Length
      } finally { $Remote.Dispose() }
    } finally { Stop-MSIXHttpTestServer $Server }
    $Server.Requests.ToArray().Status | Should -Not -Contain '200 OK'
  }

  It 'uses the declared member range and returns a null hash for an absent signature' {
    $Path = Join-Path $TestDrive 'unsigned.msix'
    New-PartialMSIXFixture -Path $Path
    $Archive = [IO.File]::ReadAllBytes($Path)
    $Bytes = [byte[]]::new($Archive.Length + 65KB)
    $Archive.CopyTo($Bytes, 37)
    $Source = [IO.MemoryStream]::new($Bytes, $false)
    try {
      $Source.Position = 5
      $Result = Get-MSIXPartialInfo -Stream $Source -Offset 37 -Length $Archive.Length
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Metadata.PackageKind | Should -BeExactly 'Package'
      $Result.Metadata.Manifest.Package.Identity.Name | Should -BeExactly 'Example.App'
      $Result.Metadata.PSObject.Properties.Name | Should -Contain 'SignatureSha256'
      $Result.Metadata.SignatureSha256 | Should -BeNullOrEmpty
      $Result.ObtainedFields | Should -Contain 'SignatureSha256'
      $Result.SourceRange.Offset | Should -Be 37
      $Result.SourceRange.Length | Should -Be $Archive.Length
      $Source.Position | Should -Be 5
      $Source.CanRead | Should -BeTrue
    } finally { $Source.Dispose() }
  }

  It 'skips an unrequested signature but fails atomically if that part is over its cap' {
    $Path = Join-Path $TestDrive 'large-signature.msix'
    New-PartialMSIXFixture -Path $Path -Signature ([byte[]]::new(4KB))
    $Selected = Get-MSIXPartialInfo -Path $Path -Field PackageKind -MaximumMetadataEntryBytes 512
    $Selected.Status | Should -BeExactly 'Complete'
    $Selected.Metadata.PSObject.Properties.Name | Should -BeExactly 'PackageKind'
    $Selected.ObtainedFields | Should -BeExactly 'PackageKind'
    $Full = Get-MSIXPartialInfo -Path $Path -MaximumMetadataEntryBytes 512
    Assert-PartialFailure $Full 'LimitExceeded'
    $Full.BytesRead | Should -BeGreaterThan 0
  }

  It 'preserves stream ownership and reports a typed logical-budget failure' {
    $Path = Join-Path $TestDrive 'logical-budget.msix'
    New-PartialMSIXFixture -Path $Path
    $Source = [IO.File]::OpenRead($Path)
    try {
      $Source.Position = 13
      $Full = Get-MSIXPartialInfo -Stream $Source
      $Full.Status | Should -BeExactly 'Complete'
      $Result = Get-MSIXPartialInfo -Stream $Source -MaximumReadBytes ($Full.BytesRead - 1)
      Assert-PartialFailure $Result 'LimitExceeded'
      $Result.BytesRead | Should -BeGreaterThan 0
      $Result.BytesRead | Should -BeLessThan $Full.BytesRead
      $Source.Position | Should -Be 13
      $Source.CanRead | Should -BeTrue
    } finally { $Source.Dispose() }
  }

  It 'reports malformed <Case> without returning metadata' -ForEach @(
    @{ Case = 'manifest XML'; FixtureOptions = @{ BadXml = $true } }
    @{ Case = 'OPC parts'; FixtureOptions = @{ MissingBlockMap = $true } }
  ) {
    $Path = Join-Path $TestDrive "invalid $Case.msix"
    New-PartialMSIXFixture -Path $Path @FixtureOptions
    Assert-PartialFailure (Get-MSIXPartialInfo -Path $Path) 'Malformed'
  }

  It 'does not turn a rejected loopback read into malformed archive evidence or a fallback download' {
    $Path = Join-Path $TestDrive 'transport-budget.msix'
    New-PartialMSIXFixture -Path $Path
    $Server = Start-MSIXHttpTestServer -Path $Path
    try {
      $Remote = New-WinGetHttpRangeStream -Uri $Server.Uri -MaxRequests 1
      try {
        $Remote.Position = 3
        Assert-PartialFailure (Get-MSIXPartialInfo -Stream $Remote) 'ReadError'
        $Remote.Position | Should -Be 3
        $Remote.CanRead | Should -BeTrue
        $Remote.RequestsUsed | Should -Be 1
      } finally { $Remote.Dispose() }
    } finally { Stop-MSIXHttpTestServer $Server }
    $Server.Requests.Count | Should -Be 1
    $Server.Requests.ToArray()[0].Status | Should -BeExactly '206 Partial Content'
  }
}
