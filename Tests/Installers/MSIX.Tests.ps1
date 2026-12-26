. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  $Script:DumplingsTestRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
  $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsTestRoot '..'))
  $Script:DumplingsModulesRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModuleRoot '..'))
  $Script:DumplingsRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModulesRoot '..'))
  . (Join-Path $Script:DumplingsTestRoot 'Support\TestFixture.ps1')
  $Infrastructure = Join-Path $Script:DumplingsModuleRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure'
  foreach ($Support in 'Runtime', 'Binary', 'InstallerDiagnostics') {
    Import-Module (Join-Path $Infrastructure "$Support.psm1") -ErrorAction Stop
  }
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins/Installer.MSIX/Libraries/Installers/MSIX.psm1') -Force -ErrorAction Stop
}

Describe 'Bounded MSIX top-level metadata' {
  BeforeAll {
    function ConvertTo-TestMSIXMetadataArchive {
      param ([System.Collections.IDictionary]$Parts)

      $Buffer = [IO.MemoryStream]::new()
      $Archive = [IO.Compression.ZipArchive]::new($Buffer, 'Create', $true)
      try {
        foreach ($Part in $Parts.GetEnumerator()) {
          $Stream = $Archive.CreateEntry($Part.Key).Open()
          try { $Stream.Write([Text.Encoding]::UTF8.GetBytes($Part.Value)) }
          finally { $Stream.Dispose() }
        }
      } finally { $Archive.Dispose() }
      return $Buffer
    }

    $PackageXml = '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"><Identity Name="Example.App" Publisher="CN=Example" Version="1.2.3.4"/></Package>'
    $BundleXml = '<Bundle xmlns="http://schemas.microsoft.com/appx/2013/bundle"><Identity Name="Example.App" Publisher="CN=Example" Version="1.2.3.4"/><Packages><Package FileName="broken.msix"/></Packages></Bundle>'
    $Opc = @{ '[Content_Types].xml' = 'types'; 'AppxBlockMap.xml' = 'map' }
  }

  It 'Should read a direct package and preserve the caller stream and existing signature hash' {
    $Buffer = ConvertTo-TestMSIXMetadataArchive ($Opc + @{ 'AppxManifest.xml' = $PackageXml; 'AppxSignature.p7x' = 'signature part' })
    try {
      $Path = Join-Path $TestDrive 'metadata.msix'
      [IO.File]::WriteAllBytes($Path, $Buffer.ToArray())
      $Buffer.Position = 17
      $Meta = Get-MSIXTopLevelInfo -Stream $Buffer
      $Meta.PackageKind | Should -BeExactly 'Package'
      $Meta.ManifestPath | Should -BeExactly 'AppxManifest.xml'
      $Meta.Manifest.DocumentElement.Identity.Version | Should -BeExactly '1.2.3.4'
      $Meta.SignatureSha256 | Should -BeExactly (Get-MSIXSignatureHash -Path $Path)
      Test-MSIXInstaller -Path $Path | Should -BeTrue
      $Meta.ArchiveBytesRead | Should -BeGreaterThan 0
      $Buffer.Position | Should -Be 17
      $Buffer.CanRead | Should -BeTrue
    } finally { $Buffer.Dispose() }
  }

  It 'Should not open bundle payloads and should leave an absent signature unset' {
    $Buffer = ConvertTo-TestMSIXMetadataArchive ($Opc + @{ 'AppxMetadata/AppxBundleManifest.xml' = $BundleXml; 'broken.msix' = 'not a ZIP' })
    try {
      $Meta = Get-MSIXTopLevelInfo -Stream $Buffer
      $Meta.PackageKind | Should -BeExactly 'Bundle'
      $Meta.Manifest.DocumentElement.Identity.Name | Should -BeExactly 'Example.App'
      ($null -eq $Meta.SignatureSha256) | Should -BeTrue
    } finally { $Buffer.Dispose() }
  }

  It 'Should stop at the cumulative archive read budget and restore the original position' {
    $Buffer = ConvertTo-TestMSIXMetadataArchive ($Opc + @{ 'AppxManifest.xml' = $PackageXml })
    try {
      $Buffer.Position = 17
      { Get-MSIXTopLevelInfo -Stream $Buffer -MaximumArchiveReadBytes 32 } | Should -Throw
      $Buffer.Position | Should -Be 17
      $Buffer.CanRead | Should -BeTrue

      $View = [Dumplings.Msix.MetadataReadStream]::new($Buffer, 5)
      try {
        $View.Read([byte[]]::new(10), 0, 10) | Should -Be 5
        { $View.ReadByte() } | Should -Throw '*archive read budget*'
        $View.BytesRead | Should -Be 5
      } finally { $View.Dispose() }
    } finally { $Buffer.Dispose() }
  }

  It 'Should bound the expanded manifest and signature independently' {
    $Buffer = ConvertTo-TestMSIXMetadataArchive ($Opc + @{ 'AppxManifest.xml' = $PackageXml; 'AppxSignature.p7x' = 'x' * 2048 })
    try {
      { Get-MSIXTopLevelInfo -Stream $Buffer -MaximumMetadataEntryBytes 32 } | Should -Throw "*'AppxManifest.xml'*expanded limit*"
      { Get-MSIXTopLevelInfo -Stream $Buffer -MaximumMetadataEntryBytes 512 } | Should -Throw "*'AppxSignature.p7x'*expanded limit*"
    } finally { $Buffer.Dispose() }
  }

  It 'Should reject a metadata entry whose declared size understates its expanded bytes' {
    $Buffer = ConvertTo-TestMSIXMetadataArchive ([ordered]@{
        'AppxManifest.xml'    = $PackageXml
        '[Content_Types].xml' = 'types'
        'AppxBlockMap.xml'    = 'map'
      })
    try { $Bytes = $Buffer.ToArray() } finally { $Buffer.Dispose() }
    # The test archive has no ZIP comment. Its first central directory record is the manifest.
    $DirectoryOffset = [BitConverter]::ToUInt32($Bytes, $Bytes.Length - 22 + 16)
    [BitConverter]::GetBytes([uint32]1).CopyTo($Bytes, [int]$DirectoryOffset + 24)
    $ArchiveStream = [IO.MemoryStream]::new($Bytes, $false)
    try {
      $ArchiveStream.Position = 9
      { Get-MSIXTopLevelInfo -Stream $ArchiveStream } | Should -Throw
      $ArchiveStream.Position | Should -Be 9
    } finally { $ArchiveStream.Dispose() }
  }

  It 'Should reject invalid OPC and XML rather than present partial identity as valid' {
    foreach ($Parts in @(
        @{ 'AppxManifest.xml' = $PackageXml }
        ($Opc + @{ 'AppxManifest.xml' = $PackageXml; 'AppxMetadata/AppxBundleManifest.xml' = $BundleXml })
        ($Opc + @{ 'AppxManifest.xml' = $PackageXml.Replace('1.2.3.4', 'broken') })
        ($Opc + @{ 'AppxManifest.xml' = '<!DOCTYPE Package [<!ENTITY x "test">]>' + $PackageXml })
      )) {
      $Buffer = ConvertTo-TestMSIXMetadataArchive $Parts
      try {
        $Buffer.Position = 5
        { Get-MSIXTopLevelInfo -Stream $Buffer } | Should -Throw
        $Buffer.Position | Should -Be 5
      } finally { $Buffer.Dispose() }
    }
  }
}

Describe 'MSIX/AppX dependency filtering' {
  It 'Recognizes normalized OPC part names but rejects competing manifest identities' {
    $Path = Join-Path $TestDrive 'layout.zip'
    $Archive = [IO.Compression.ZipFile]::Open($Path, 'Create')
    try {
      foreach ($Part in '/appxmanifest.XML', '\[content_types].XML', '/appxBLOCKmap.xml', 'APPXSIGNATURE.P7X', 'payload/AppxMetadata/AppxBundleManifest.xml') {
        $null = $Archive.CreateEntry($Part)
      }
    } finally { $Archive.Dispose() }

    $Layout = Get-MSIXPackageLayout -Path $Path
    $Layout.PackageKind | Should -Be 'Package'
    $Layout.HasContentTypes | Should -BeTrue
    $Layout.HasBlockMap | Should -BeTrue
    $Layout.HasSignature | Should -BeTrue

    $Archive = [IO.Compression.ZipFile]::Open($Path, 'Update')
    try { $null = $Archive.CreateEntry('\AppxMetadata\AppxBundleManifest.xml') } finally { $Archive.Dispose() }
    { Get-MSIXPackageLayout -Path $Path } | Should -Throw '*both package and bundle manifests*'
  }

  It 'Should map package and bundle extensions to WinGet installer types' {
    Get-MSIXInstallerType -Path 'https://example.test/Product.appx?token=value' | Should -Be 'appx'
    Get-MSIXInstallerType -Path 'https://example.test/Product.appxbundle' | Should -Be 'appx'
    Get-MSIXInstallerType -Path 'https://example.test/Product.msix' | Should -Be 'msix'
    Get-MSIXInstallerType -Path 'https://example.test/Product.msixbundle' | Should -Be 'msix'
  }

  It 'Should map every item received from the pipeline' {
    $Types = 'Product.appx', 'Product.appxbundle', 'Product.msix', 'Product.msixbundle' | Get-MSIXInstallerType
    $Types | Should -Be @('appx', 'appx', 'msix', 'msix')
  }

  It 'Should use a known installer type for an extensionless cached package' {
    Get-MSIXInstallerType -Path (Join-Path $TestDrive 'cached-installer') -InstallerTypeHint appx | Should -Be 'appx'
    Get-MSIXInstallerType -Path (Join-Path $TestDrive 'cached-installer') -InstallerTypeHint msix | Should -Be 'msix'
  }

  It 'Should read package metadata from an extensionless cached package' {
    $PackageDirectory = New-Item -Path (Join-Path $TestDrive 'appx-content') -ItemType Directory
    Set-Content -LiteralPath (Join-Path $PackageDirectory.FullName 'AppxManifest.xml') -Value @'
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10">
  <Identity Name="Example.App" Publisher="CN=Example" Version="1.2.3.4" ProcessorArchitecture="x64" />
  <Properties>
    <DisplayName>Example App</DisplayName>
    <PublisherDisplayName>Example Publisher</PublisherDisplayName>
  </Properties>
  <Dependencies>
    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.19041.0" MaxVersionTested="10.0.26100.0" />
  </Dependencies>
</Package>
'@
    [System.IO.File]::WriteAllBytes((Join-Path $PackageDirectory.FullName 'AppxSignature.p7x'), [byte[]](1, 2, 3, 4))
    $PackagePath = Join-Path $TestDrive 'cached-installer'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($PackageDirectory.FullName, $PackagePath)

    Get-MSIXPackageKind -Path $PackagePath | Should -Be 'Package'
    $Info = Get-MSIXInfo -Path $PackagePath

    $Info.InstallerType | Should -Be 'msix'
    $Info.PackageKind | Should -Be 'Package'
    $Info.InstallerTypeEvidence | Should -Be 'WinGetCompatibleFallback'
    $Info.InstallerTypeAmbiguous | Should -BeTrue
    $Info.Diagnostics.Message | Should -Contain 'The archive is an AppX/MSIX package, but AppX and MSIX cannot be distinguished from package content alone. Using the WinGet-compatible msix fallback.'
    $Info.Name | Should -Be 'Example.App'
    $Info.Version | Should -Be '1.2.3.4'
    $Info.PackageFamilyName | Should -Be 'Example.App_s2ne61n4j7kre'
  }

  It 'Should emit only WinGet-supported target device families and their minimum version' {
    $PackageDirectory = New-Item -Path (Join-Path $TestDrive 'mixed-platform-content') -ItemType Directory
    Set-Content -LiteralPath (Join-Path $PackageDirectory.FullName 'AppxManifest.xml') -Value @'
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10">
  <Identity Name="Example.MixedPlatform" Publisher="CN=Example" Version="1.2.3.4" ProcessorArchitecture="x64" />
  <Properties>
    <DisplayName>Example Mixed Platform App</DisplayName>
    <PublisherDisplayName>Example Publisher</PublisherDisplayName>
  </Properties>
  <Dependencies>
    <TargetDeviceFamily Name="MSIXCore.Desktop" MinVersion="6.1.7601.0" MaxVersionTested="10.0.26100.0" />
    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.26100.0" />
  </Dependencies>
</Package>
'@
    [System.IO.File]::WriteAllBytes((Join-Path $PackageDirectory.FullName 'AppxSignature.p7x'), [byte[]](1, 2, 3, 4))
    $PackagePath = Join-Path $TestDrive 'mixed-platform.msix'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($PackageDirectory.FullName, $PackagePath)

    $Info = Get-MSIXInfo -Path $PackagePath

    $Info.Platform | Should -Be @('Windows.Desktop')
    $Info.MinimumOSVersion | Should -Be '10.0.17763.0'
    $Info.TargetDeviceFamilies.Name | Should -Be @('MSIXCore.Desktop', 'Windows.Desktop')
    $Info.UnsupportedTargetDeviceFamilies.Name | Should -Be @('MSIXCore.Desktop')
  }

  It 'Should resolve an extensionless bundle from embedded payload filenames' {
    $BundleDirectory = New-Item -Path (Join-Path $TestDrive 'bundle-content') -ItemType Directory
    $MetadataDirectory = New-Item -Path (Join-Path $BundleDirectory.FullName 'AppxMetadata') -ItemType Directory
    Set-Content -LiteralPath (Join-Path $MetadataDirectory.FullName 'AppxBundleManifest.xml') -Value @'
<Bundle xmlns="http://schemas.microsoft.com/appx/2013/bundle">
  <Identity Name="Example.Bundle" Publisher="CN=Example" Version="1.2.3.4" />
  <Packages><Package Type="application" Architecture="x64" FileName="Example.App.appx" /></Packages>
</Bundle>
'@
    Set-Content -LiteralPath (Join-Path $BundleDirectory.FullName 'Example.App.appx') -Value 'payload'
    $BundlePath = Join-Path $TestDrive 'cached-bundle'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($BundleDirectory.FullName, $BundlePath)

    $TypeInfo = Get-MSIXPackageTypeInfo -Path $BundlePath

    $TypeInfo.PackageKind | Should -Be 'Bundle'
    $TypeInfo.InstallerType | Should -Be 'appx'
    $TypeInfo.Evidence | Should -Be 'BundlePayloadFileName'
    $TypeInfo.IsAmbiguous | Should -BeFalse
  }

  It 'Should use HTTP content type when the URI has no package extension' {
    $TypeInfo = Get-MSIXPackageTypeInfo -Path 'https://example.test/download' -ContentType 'application/msixbundle; charset=binary'

    $TypeInfo.InstallerType | Should -Be 'msix'
    $TypeInfo.PackageKind | Should -Be 'Bundle'
    $TypeInfo.Evidence | Should -Be 'HttpContentType'

    Get-MSIXInstallerType -Path 'https://example.test/download' -ContentType 'application/vns.ms-appx' | Should -Be 'appx'
  }

  It 'Should read protocol and file association declarations from an AppX manifest' {
    [xml]$Manifest = @'
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10" xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10">
  <Applications>
    <Application Id="App" Executable="Example.exe" EntryPoint="Windows.FullTrustApplication">
      <Extensions>
        <uap:Extension Category="windows.protocol" Executable="Example.exe" EntryPoint="Windows.FullTrustApplication">
          <uap:Protocol Name="example" />
        </uap:Extension>
        <uap:Extension Category="windows.fileTypeAssociation" Executable="Example.exe" EntryPoint="Windows.FullTrustApplication">
          <uap:FileTypeAssociation Name="example.document">
            <uap:SupportedFileTypes><uap:FileType>.example</uap:FileType><uap:FileType>.exdoc</uap:FileType></uap:SupportedFileTypes>
          </uap:FileTypeAssociation>
        </uap:Extension>
      </Extensions>
    </Application>
  </Applications>
</Package>
'@

    $Info = ConvertTo-MSIXManifestAssociationInfo -Manifest @($Manifest)

    $Info.Protocols | Should -Be @('example')
    $Info.FileExtensions | Should -Be @('example', 'exdoc')
    $Info.ProtocolAssociations[0].Executable | Should -Be 'Example.exe'
    ($Info.FileExtensionAssociations | Where-Object FileExtension -EQ 'example').AssociationName | Should -Be 'example.document'
  }

  It 'Should include only approved framework dependencies and preserve minimum versions' {
    $Dependencies = @(
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.VCLibs.Desktop.14'; MinimumVersion = '14.0.33728.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.VCLibs.14'; MinimumVersion = '14.0.33519.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.WindowsAppRuntime.1.6'; MinimumVersion = '6000.0.0.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.WindowsAppRuntime.2'; MinimumVersion = '2000.0.0.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.UI.Xaml.2.8'; MinimumVersion = '8.2310.30001.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Contoso.CustomFramework'; MinimumVersion = '1.0.0.0'; Publisher = 'CN=Contoso' }
    )

    $Info = ConvertTo-MSIXManifestDependencyInfo -PackageDependencies $Dependencies

    $Info.Dependencies.PackageDependencies.PackageIdentifier | Should -Contain 'Microsoft.VCLibs.Desktop.14'
    $Info.Dependencies.PackageDependencies.PackageIdentifier | Should -Contain 'Microsoft.VCLibs.14'
    $Info.Dependencies.PackageDependencies.PackageIdentifier | Should -Contain 'Microsoft.WindowsAppRuntime.1.6'
    $Info.Dependencies.PackageDependencies.PackageIdentifier | Should -Contain 'Microsoft.WindowsAppRuntime.2.0'
    $Info.Dependencies.PackageDependencies.PackageIdentifier | Should -Contain 'Microsoft.UI.Xaml.2.8'
    $Info.Dependencies.PackageDependencies.PackageIdentifier | Should -Not -Contain 'Contoso.CustomFramework'
    ($Info.Dependencies.PackageDependencies | Where-Object PackageIdentifier -EQ 'Microsoft.WindowsAppRuntime.1.6').MinimumVersion | Should -Be '6000.0.0.0'
    $Info.UnknownPackageDependencies.PackageIdentifier | Should -Contain 'Contoso.CustomFramework'
    ($Info.Diagnostics | Where-Object Id -EQ 'MSIX.Dependency.UnknownPackage').Message | Should -BeLike '*Contoso.CustomFramework*not included*'
  }

  It 'Should keep the highest minimum version for duplicate allowed dependencies' {
    $Dependencies = @(
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.UI.Xaml.2.8'; MinimumVersion = '8.2200.0.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.UI.Xaml.2.8'; MinimumVersion = '8.2310.30001.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.WindowsAppRuntime.2'; MinimumVersion = '2000.0.0.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.WindowsAppRuntime.2.0'; MinimumVersion = '2000.1.0.0'; Publisher = 'CN=Microsoft Corporation' }
    )

    $Info = ConvertTo-MSIXManifestDependencyInfo -PackageDependencies $Dependencies

    $Info.Dependencies.PackageDependencies | Should -HaveCount 2
    ($Info.Dependencies.PackageDependencies | Where-Object PackageIdentifier -EQ 'Microsoft.UI.Xaml.2.8').MinimumVersion | Should -Be '8.2310.30001.0'
    ($Info.Dependencies.PackageDependencies | Where-Object PackageIdentifier -EQ 'Microsoft.WindowsAppRuntime.2.0').MinimumVersion | Should -Be '2000.1.0.0'
  }

  It 'Should map VCLibs framework identities to their WinGet dependency packages' {
    $Dependencies = @(
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.VCLibs.140.00.UWPDesktop'; MinimumVersion = '14.0.30704.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.VCLibs.Desktop.14'; MinimumVersion = '14.0.33728.0'; Publisher = 'CN=Microsoft Corporation' },
      [pscustomobject]@{ PackageIdentifier = 'Microsoft.VCLibs.140.00'; MinimumVersion = '14.0.30704.0'; Publisher = 'CN=Microsoft Corporation' }
    )

    $Info = ConvertTo-MSIXManifestDependencyInfo -PackageDependencies $Dependencies

    $Info.Dependencies.PackageDependencies | Should -HaveCount 2
    ($Info.Dependencies.PackageDependencies | Where-Object PackageIdentifier -EQ 'Microsoft.VCLibs.Desktop.14').MinimumVersion | Should -BeExactly '14.0.33728.0'
    ($Info.Dependencies.PackageDependencies | Where-Object PackageIdentifier -EQ 'Microsoft.VCLibs.14').MinimumVersion | Should -BeExactly '14.0.30704.0'
    $Info.UnknownPackageDependencies | Should -BeNullOrEmpty
    $Info.Diagnostics | Should -BeNullOrEmpty
  }

  It 'Should resolve every approved framework identity to its corresponding WinGet package' {
    Resolve-MSIXManifestDependencyPackageIdentifier 'Microsoft.VCLibs.140.00.UWPDesktop' | Should -BeExactly 'Microsoft.VCLibs.Desktop.14'
    Resolve-MSIXManifestDependencyPackageIdentifier 'Microsoft.VCLibs.140.00' | Should -BeExactly 'Microsoft.VCLibs.14'
    Resolve-MSIXManifestDependencyPackageIdentifier 'Microsoft.WindowsAppRuntime.1.7' | Should -BeExactly 'Microsoft.WindowsAppRuntime.1.7'
    Resolve-MSIXManifestDependencyPackageIdentifier 'Microsoft.WindowsAppRuntime.2' | Should -BeExactly 'Microsoft.WindowsAppRuntime.2.0'
    Resolve-MSIXManifestDependencyPackageIdentifier 'Microsoft.WindowsAppRuntime.2.0' | Should -BeExactly 'Microsoft.WindowsAppRuntime.2.0'
    Resolve-MSIXManifestDependencyPackageIdentifier 'Microsoft.UI.Xaml.2.8' | Should -BeExactly 'Microsoft.UI.Xaml.2.8'
  }

  It 'Should recognize only the supported dependency package patterns' {
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.VCLibs.Desktop.14' | Should -BeTrue
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.VCLibs.140.00.UWPDesktop' | Should -BeTrue
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.VCLibs.14' | Should -BeTrue
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.VCLibs.140.00' | Should -BeTrue
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.WindowsAppRuntime.1.7' | Should -BeTrue
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.WindowsAppRuntime.2' | Should -BeTrue
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.WindowsAppRuntime.2.0' | Should -BeTrue
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.UI.Xaml.2.8' | Should -BeTrue
    Test-MSIXAllowedDependencyPackage -PackageIdentifier 'Microsoft.NET.Native.Framework.2.2' | Should -BeFalse
  }

  It 'enforces 4 MiB and DTD limits on full-file MSIX manifest and layout readers and works in a fresh process' {
    function New-MsixZipFile {
      param([string]$FilePath, [hashtable]$Parts)
      $Zip = [IO.Compression.ZipFile]::Open($FilePath, 'Create')
      try {
        foreach ($Part in $Parts.GetEnumerator()) {
          $Entry = $Zip.CreateEntry($Part.Key)
          $Stream = $Entry.Open()
          try {
            $Raw = if ($Part.Value -is [byte[]]) { $Part.Value } else { [Text.Encoding]::UTF8.GetBytes([string]$Part.Value) }
            $Stream.Write($Raw, 0, $Raw.Length)
          } finally { $Stream.Dispose() }
        }
      } finally { $Zip.Dispose() }
    }

    $PkgXml = '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"><Identity Name="Example.Full" Publisher="CN=Example" Version="1.0.0.0"/></Package>'
    $Utf8BomXml = [byte[]]([byte[]](0xEF, 0xBB, 0xBF) + [Text.Encoding]::UTF8.GetBytes($PkgXml))
    $BomPath = Join-Path $TestDrive 'bom-full.msix'
    New-MsixZipFile -FilePath $BomPath -Parts @{ 'AppxManifest.xml' = $Utf8BomXml; '[Content_Types].xml' = 't'; 'AppxBlockMap.xml' = 'm' }

    $Arch = [IO.Compression.ZipFile]::OpenRead($BomPath)
    try {
      (Read-MSIXZipEntryText -Archive $Arch -Name 'AppxManifest.xml') | Should -BeExactly $PkgXml
      (Read-MSIXZipEntryText -Archive $Arch -Name 'Missing.xml') | Should -BeNullOrEmpty
    } finally { $Arch.Dispose() }

    # Fresh process full-file invocation ensures Import-InstallerInfrastructure is loaded before Read-MSIXBoundedEntry.
    $SelectScript = Join-Path $Script:DumplingsTestRoot 'Support/Import-TestPluginSelection.ps1'
    $FreshOut = & pwsh -NoProfile -Command "`$null = . '$SelectScript' -Plugin Installer.MSIX; @(Get-MSIXManifestXmlList -Path '$BomPath')[0].Package.Identity.Name"
    $LASTEXITCODE | Should -Be 0
    $FreshOut | Should -BeExactly 'Example.Full'

    # Oversized (>4 MiB) manifest rejected before XML loading.
    $BigPath = Join-Path $TestDrive 'big-full.msix'
    $BigXml = '<Package><!-- ' + ('A' * (4MB + 1024)) + ' --></Package>'
    New-MsixZipFile -FilePath $BigPath -Parts @{ 'AppxManifest.xml' = $BigXml; '[Content_Types].xml' = 't'; 'AppxBlockMap.xml' = 'm' }
    { Get-MSIXManifestXmlList -Path $BigPath } | Should -Throw '*expanded limit*'

    # DTD rejected on full-file manifest read; Get-MSIXPackageLayout keeps warning + fallback on DTD bundle XML.
    $DtdPath = Join-Path $TestDrive 'dtd-full.msix'
    New-MsixZipFile -FilePath $DtdPath -Parts @{ 'AppxManifest.xml' = '<!DOCTYPE Package [<!ENTITY x "a">]>' + $PkgXml; '[Content_Types].xml' = 't'; 'AppxBlockMap.xml' = 'm' }
    { Get-MSIXManifestXmlList -Path $DtdPath } | Should -Throw '*DTD*'

    $DtdBundlePath = Join-Path $TestDrive 'dtd-bundle.msixbundle'
    New-MsixZipFile -FilePath $DtdBundlePath -Parts @{
      'AppxMetadata/AppxBundleManifest.xml' = '<!DOCTYPE Bundle [<!ENTITY x "a">]><Bundle />'
      'app_x64.msix'                        = 'placeholder'
      '[Content_Types].xml'                 = 't'
      'AppxBlockMap.xml'                    = 'm'
    }
    $Layout = Get-MSIXPackageLayout -Path $DtdBundlePath
    $Layout.PackageKind | Should -BeExactly 'Bundle'
    $Layout.BundlePayloadTypes | Should -Contain 'msix'
    @($Layout.Diagnostics | Where-Object { $_.Message -like '*bundle manifest could not be parsed*' }).Count | Should -Be 1
  }

  It 'enforces bounded stream/path XML reading, encoding preservation, DTD prohibition, and single direct-child cardinality in Get-AppInstallerInfo' {
    $ValidUtf16 = @'
<?xml version="1.0" encoding="utf-16"?>
<AppInstaller Uri="https://example.invalid/app/test.appinstaller" Version="2.3.4.0" xmlns="http://schemas.microsoft.com/appx/appinstaller/2017/2">
  <MainPackage Name="Contoso.App" Publisher="CN=Contoso" Version="2.3.4.0" ProcessorArchitecture="x64" Uri="packages/app.msix" />
</AppInstaller>
'@
    $Utf16Bytes = [Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes($ValidUtf16)
    $AppInstallerPath = Join-Path $TestDrive 'sample.appinstaller'
    [IO.File]::WriteAllBytes($AppInstallerPath, $Utf16Bytes)

    $FromPath = Get-AppInstallerInfo -Path $AppInstallerPath
    $FromPath.Version | Should -BeExactly '2.3.4.0'
    $FromPath.MainKind | Should -BeExactly 'MainPackage'
    $FromPath.Name | Should -BeExactly 'Contoso.App'
    $FromPath.Architecture | Should -BeExactly 'x64'
    $FromPath.InstallerUrl | Should -Match 'packages/app\.msix$'

    Mock Invoke-WebRequest -ModuleName MSIX {
      [pscustomobject]@{
        RawContentStream = [IO.MemoryStream]::new($Utf16Bytes, $false)
        Content          = $Utf16Bytes
      }
    }
    $FromUri = Get-AppInstallerInfo -Uri 'https://example.invalid/app/test.appinstaller'
    $FromUri.InstallerUrl | Should -BeExactly 'https://example.invalid/app/packages/app.msix'
    $FromUri.MainKind | Should -BeExactly 'MainPackage'

    $DtdDoc = '<!DOCTYPE AppInstaller [<!ENTITY x "a">]><AppInstaller Version="1.0.0.0"><MainPackage Uri="https://example.invalid/a.msix" /></AppInstaller>'
    { Get-AppInstallerInfo -Content $DtdDoc } | Should -Throw '*DTD*'

    $MultipleMain = '<AppInstaller Version="1.0.0.0"><MainPackage Uri="https://example.invalid/a.msix" /><MainPackage Uri="https://example.invalid/b.msix" /></AppInstaller>'
    { Get-AppInstallerInfo -Content $MultipleMain } | Should -Throw '*exactly one MainPackage or MainBundle*'

    $MixedMain = '<AppInstaller Version="1.0.0.0"><MainPackage Uri="https://example.invalid/a.msix" /><MainBundle Uri="https://example.invalid/b.msixbundle" /></AppInstaller>'
    { Get-AppInstallerInfo -Content $MixedMain } | Should -Throw '*exactly one MainPackage or MainBundle*'

    $NestedMain = '<AppInstaller Version="1.0.0.0"><OptionalPackages><MainPackage Uri="https://example.invalid/nested.msix" /></OptionalPackages></AppInstaller>'
    { Get-AppInstallerInfo -Content $NestedMain } | Should -Throw '*does not contain MainPackage or MainBundle*'

    $ForeignNsDoc = '<AppInstaller Version="2.0.0.0" xmlns="http://schemas.microsoft.com/appx/appinstaller/2017/2" xmlns:ext="urn:example:ext"><ext:MainPackage Uri="https://example.invalid/spoof.msix" /><MainPackage Uri="https://example.invalid/real.msix" /></AppInstaller>'
    (Get-AppInstallerInfo -Content $ForeignNsDoc).InstallerUrl | Should -BeExactly 'https://example.invalid/real.msix'
  }
}
