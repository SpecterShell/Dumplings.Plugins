# SPDX-License-Identifier: Apache-2.0
# Pinned external NuGet assemblies dynamically downloadable and cached under
# $env:DUMPLINGS_NUGET_CACHE (outside Git), with SHA-256 verification on both
# the .nupkg archive and the extracted assembly. Local bundled copies under
# Plugins/*/Assets/Assemblies serve as offline fallbacks.
#
# Custom-patched, source-shipped, native, or non-NuGet binaries remain local
# and are NOT managed here:
#   - SabreTools.Serialization.dll 3.2.0 (rebuilt without Console.WriteLine)
#   - IFPSLib.dll 1.0.0 (not published on NuGet)
#   - SharpFloat.dll 1.0.4 (newer than NuGet 1.0.1)
#   - Microsoft.Deployment.* 3.14.1.8722 (WiX 3 DTF MS-RL; WiX v5+ renamed namespace)
#   - SharpCompress.Gentee.dll 0.39.0-gentee.1 (source-shipped LGPL companion)
#   - AdvancedInstaller7z.dll (native x86/x64/arm64 binaries)
#   - Patchright (managed by Browser.Playwright/Assets/Data/PlaywrightRuntime.psd1)
@{
  SchemaVersion = 1
  Packages      = @{
    'ZstdSharp.dll'          = @{
      PackageId            = 'ZstdSharp.Port'
      Version              = '0.9.1'
      TargetFramework      = 'net8.0'
      RelativeAssemblyPath = 'lib/net8.0/ZstdSharp.dll'
      FileName             = 'ZstdSharp.dll'
      PackageUri           = 'https://api.nuget.org/v3-flatcontainer/zstdsharp.port/0.9.1/zstdsharp.port.0.9.1.nupkg'
      PackageSha256        = '41620B6EF74E5E474CB73799081636324C668AB58FD126986A769A3B5E1479F6'
      AssemblySha256       = '6AEA01B0CFE6A661A8E5244A7468A496B474A8CA3BAC2F39A77B0DFFB02FA424'
      OwnerPlugin          = 'Installer.Toolkit'
      License              = 'MIT AND (BSD-3-Clause OR GPL-2.0-only)'
    }
    'SharpCompress.dll'      = @{
      PackageId            = 'SharpCompress'
      Version              = '0.42.1'
      TargetFramework      = 'net8.0'
      RelativeAssemblyPath = 'lib/net8.0/SharpCompress.dll'
      FileName             = 'SharpCompress.dll'
      PackageUri           = 'https://api.nuget.org/v3-flatcontainer/sharpcompress/0.42.1/sharpcompress.0.42.1.nupkg'
      PackageSha256        = '70740CFC028E66D1F47605906A83652D0A1BAB8FF57FFF8CA570002871EE3B15'
      AssemblySha256       = '2BD639901DF915706C5E48D5C3C0BD1FBFDE6E0111A1C694E2BC480EB213CA6F'
      OwnerPlugin          = 'Installer.Toolkit'
      License              = 'MIT'
    }
    'NativeMemoryArray.dll'  = @{
      PackageId            = 'NativeMemoryArray'
      Version              = '1.2.2'
      TargetFramework      = 'net6.0'
      RelativeAssemblyPath = 'lib/net6.0/NativeMemoryArray.dll'
      FileName             = 'NativeMemoryArray.dll'
      PackageUri           = 'https://api.nuget.org/v3-flatcontainer/nativememoryarray/1.2.2/nativememoryarray.1.2.2.nupkg'
      PackageSha256        = '64E8CD3AA73EF2644A688C21CCEDA5CEAC7EE13EEDC99E5A9261336B62951EB9'
      AssemblySha256       = '1EC9C8DA7BA8C401EA0C6110A59227ED09F57B2431B0724E1F7EA5D922BC9916'
      OwnerPlugin          = 'Installer.Inno'
      License              = 'MIT'
    }
    'Selenium.WebDriver.dll' = @{
      PackageId            = 'Selenium.WebDriver'
      Version              = '4.54.0'
      TargetFramework      = 'net8.0'
      RelativeAssemblyPath = 'lib/net8.0/Selenium.WebDriver.dll'
      FileName             = 'Selenium.WebDriver.dll'
      LegacyFileNames      = @('WebDriver.dll')
      PackageUri           = 'https://api.nuget.org/v3-flatcontainer/selenium.webdriver/4.54.0/selenium.webdriver.4.54.0.nupkg'
      PackageSha256        = '7AA2E132102F22638BA0D7DECC0610E54F49224AE2A31CB1B8250B81159A8225'
      AssemblySha256       = 'AC2871D7801A4D767DCBFDD68BEE83E25F1285E2666D248CF8BB3A9F304F5B64'
      OwnerPlugin          = 'Browser.WebDriver'
      License              = 'Apache-2.0'
    }
    'SabreTools.IO.dll'      = @{
      PackageId            = 'SabreTools.IO'
      Version              = '2.3.0'
      TargetFramework      = 'net8.0'
      RelativeAssemblyPath = 'lib/net8.0/SabreTools.IO.dll'
      FileName             = 'SabreTools.IO.dll'
      PackageUri           = 'https://api.nuget.org/v3-flatcontainer/sabretools.io/2.3.0/sabretools.io.2.3.0.nupkg'
      PackageSha256        = '597875EF8451527F349F68E479CAF96BE7006BC792D45B9A960644CB5B47EEBE'
      AssemblySha256       = 'E99F7006FCC01B4CC459B16B09C9DBFF8E9F8D3CCF6532BD097A92FD770ED077'
      OwnerPlugin          = 'Installer.Wise'
      License              = 'MIT'
    }
    'BouncyCastle.Cryptography.dll' = @{
      PackageId            = 'BouncyCastle.Cryptography'
      Version              = '2.7.0'
      TargetFramework      = 'net6.0'
      RelativeAssemblyPath = 'lib/net6.0/BouncyCastle.Cryptography.dll'
      FileName             = 'BouncyCastle.Cryptography.dll'
      PackageUri           = 'https://api.nuget.org/v3-flatcontainer/bouncycastle.cryptography/2.7.0/bouncycastle.cryptography.2.7.0.nupkg'
      PackageSha256        = 'F091FFCCAB4D03993E660BACE277659A79DEE0972F54D7F1F4BD46D680966241'
      AssemblySha256       = 'EF92FC661E8D7BA8EC4D39A7CDFCDBA41F14CB327F0D24FE79D0B5BB428899B5'
      OwnerPlugin          = 'Network.InstallerTracking'
      License              = 'MIT'
    }
  }
}
