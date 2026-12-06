# SPDX-License-Identifier: Apache-2.0

Describe 'Electron Builder feed converters' -Tag Unit {
  BeforeAll {
    Import-Module -Name powershell-yaml -RequiredVersion 0.4.12 -Scope Local -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/Content.ElectronBuilderFeed/Libraries/Data/ElectronBuilderFeed.psm1') -Scope Local -ErrorAction Stop
  }

  It 'parses supplied YAML via <Command>' -ForEach @(
    @{ Command = 'ConvertFrom-ElectronBuilderUpdateFeed' }
    @{ Command = 'ConvertFrom-ElectronBuilderLatestYaml' }
  ) {
    $LatestYaml = @'
version: 1.2.3
files:
  - url: App-Setup-1.2.3.exe
    sha512: abcdef
    size: 123456
    blockMapSize: 2345
path: App-Setup-1.2.3.exe
sha512: abcdef
releaseDate: '2026-07-07T00:00:00.000Z'
stagingPercentage: 25
'@
    $Feed = $LatestYaml | & $Command

    $Feed.Version | Should -Be '1.2.3'
    $Feed.Path | Should -Be 'App-Setup-1.2.3.exe'
    $Feed.Sha512 | Should -Be 'abcdef'
    $Feed.ReleaseDate | Should -Be '2026-07-07T00:00:00.000Z'
    $Feed.StagingPercentage | Should -Be 25
    $Feed.Files | Should -HaveCount 1
    $Feed.Files[0].Url | Should -Be 'App-Setup-1.2.3.exe'
    $Feed.Files[0].Sha512 | Should -Be 'abcdef'
    $Feed.Files[0].Size | Should -Be 123456
    $Feed.Files[0].BlockMapSize | Should -Be 2345
  }
}
