#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Standalone family archive' -Tag Unit {
  BeforeAll {
    $script:root = (Get-Item (Join-Path $PSScriptRoot '../..')).FullName
    $script:export = Join-Path $root 'Utilities/Export-InstallerPluginArchive.ps1'
    $script:id = 'Installer.AdvancedInstaller'
  }

  It 'exports the owner dependency closure byte for byte and reproduces the same archive' {
    $one = & $export $id (Join-Path $TestDrive one.zip)
    $two = & $export $id (Join-Path $TestDrive two.zip)
    (Get-FileHash $one).Hash | Should -BeExactly (Get-FileHash $two).Hash
    $zip = [IO.Compression.ZipFile]::OpenRead($one)
    try {
      foreach ($entry in $zip.Entries) {
        if (!$entry.Name) { continue }
        if (!$entry.FullName.StartsWith('Plugins/')) { continue }
        $source = Join-Path $root $entry.FullName
        Test-Path -LiteralPath $source -PathType Leaf | Should -BeTrue
        $inputStream = $entry.Open()
        try {
          (Get-FileHash -InputStream $inputStream).Hash | Should -BeExactly (Get-FileHash -LiteralPath $source).Hash
        } finally { $inputStream.Dispose() }
      }
      # The shared owner ships its complete tree. The Advanced Installer decoder
      # remains independent of those separate compression assemblies.
      $zip.Entries.FullName | Should -Contain 'Plugins/Installer.Toolkit/Assets/Assemblies/SharpCompress.dll'
      $zip.Entries.FullName | Should -Not -Contain "Plugins/$id/Assets/Assemblies/SharpCompress.dll"
      $zip.Entries.FullName | Should -Contain 'Plugins/Installer.Toolkit/Assets/Licenses/WiX-DTF-MS-RL.txt'
      $source = $zip.GetEntry('Plugins/Installer.Toolkit/Source/ThirdParty/WiX-3.14.1-source.zip')
      $source | Should -Not -BeNullOrEmpty
      $sourceStream = $source.Open()
      try { (Get-FileHash -InputStream $sourceStream).Hash | Should -BeExactly '3CC4BDACA8070042A182675B047882211D042F35139EFCB0EEAC35EEB81BF9D3' }
      finally { $sourceStream.Dispose() }
      $zip.Entries.Name | Should -Contain 'LICENSE.GPL2'
      $zip.Entries.Name | Should -Contain 'LZMA-SDK.txt'
      $zip.Entries.Name | Should -Not -Contain 'Export.psd1'
      $zip.Entries.Name | Should -Not -Contain 'Plugins.psd1'
      $zip.Entries.FullName | Should -Contain "Plugins/$id/Plugin.psd1"
      $zip.Entries.FullName | Should -Contain 'Plugins/Installer.Toolkit/Plugin.psd1'
    } finally { $zip.Dispose() }
    { & $export $id $one.FullName } | Should -Throw '*already exists*'
    (Get-FileHash $one).Hash | Should -BeExactly (Get-FileHash $two).Hash
  }
}
