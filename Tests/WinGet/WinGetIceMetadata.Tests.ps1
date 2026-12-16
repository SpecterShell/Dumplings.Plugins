# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  Import-Module powershell-yaml -RequiredVersion 0.4.12 -ErrorAction Stop
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin WinGet.Manifest
}

Describe 'Add-WinGetManifestTopLevelField schema-ordered splice' -Tag Unit, Offline {
  It 'inserts locale fields in schema order after preceding keys and preserves comments, quoting, CRLF, and emoji' {
    $Schema = Get-WinGetManifestSchema -ManifestType defaultLocale -ManifestVersion '1.12.0'
    $Raw = @(
      '# yaml-language-server: $schema=https://aka.ms/winget-manifest.defaultLocale.1.12.0.schema.json'
      'PackageIdentifier: Contoso.App'
      'PackageVersion: 1.0.0'
      'PackageLocale: en-US'
      'Publisher: Contoso'
      "PackageName: 'App'"
      'License: MIT'
      "ShortDescription: Hello `u{4e16}`u{754c} `u{1F680}"
      '# footer comment'
      'ManifestType: defaultLocale'
      'ManifestVersion: 1.12.0'
      ''
    ) -join "`r`n"

    # Deliberately pass ReleaseNotesUrl before ReleaseNotes to confirm schema order sorting.
    $Patched = Add-WinGetManifestTopLevelField -Content $Raw -Schema $Schema -Fields ([ordered]@{
        ReleaseNotesUrl = 'https://contoso.example/releases/1.0.0'
        ReleaseNotes    = "Line 1`nLine 2"
      })
    $Patched | Should -Not -BeNullOrEmpty
    $Patched.IndexOf('PackageIdentifier:') | Should -BeLessThan $Patched.IndexOf('ShortDescription:')
    $Patched.IndexOf('ShortDescription:') | Should -BeLessThan $Patched.IndexOf('ReleaseNotes:')
    $Patched.IndexOf('ReleaseNotes:') | Should -BeLessThan $Patched.IndexOf('ReleaseNotesUrl:')
    $Patched.IndexOf('ReleaseNotesUrl:') | Should -BeLessThan $Patched.IndexOf('ManifestType:')
    $Patched | Should -Match '# yaml-language-server:'
    $Patched | Should -Match "PackageName: 'App'"
    $Patched | Should -Match "Hello `u{4e16}`u{754c} `u{1F680}"
    $Patched | Should -Match "`r`n"
    $Patched.Replace("`r`n", '') | Should -Not -Match "`n"
  }

  It 'places ReleaseNotes before existing ReleaseNotesUrl and ReleaseNotesUrl after existing ReleaseNotes' {
    $Schema = Get-WinGetManifestSchema -ManifestType locale -ManifestVersion '1.12.0'
    $WithUrl = @(
      'PackageIdentifier: Contoso.App'
      'PackageVersion: 1.0.0'
      'PackageLocale: en-US'
      'ReleaseNotesUrl: https://contoso.example/notes'
      'ManifestType: locale'
      'ManifestVersion: 1.12.0'
      ''
    ) -join "`n"
    $AddedNotes = Add-WinGetManifestTopLevelField -Content $WithUrl -Schema $Schema -Fields ([ordered]@{ ReleaseNotes = 'Fixed crash' })
    $AddedNotes.IndexOf('PackageLocale:') | Should -BeLessThan $AddedNotes.IndexOf('ReleaseNotes:')
    $AddedNotes.IndexOf('ReleaseNotes:') | Should -BeLessThan $AddedNotes.IndexOf('ReleaseNotesUrl:')

    $WithNotes = @(
      'PackageIdentifier: Contoso.App'
      'PackageVersion: 1.0.0'
      'PackageLocale: en-US'
      'ReleaseNotes: Fixed crash'
      'ManifestType: locale'
      'ManifestVersion: 1.12.0'
      ''
    ) -join "`n"
    $AddedUrl = Add-WinGetManifestTopLevelField -Content $WithNotes -Schema $Schema -Fields ([ordered]@{ ReleaseNotesUrl = 'https://contoso.example/notes' })
    $AddedUrl.IndexOf('ReleaseNotes:') | Should -BeLessThan $AddedUrl.IndexOf('ReleaseNotesUrl:')
    $AddedUrl.IndexOf('ReleaseNotesUrl:') | Should -BeLessThan $AddedUrl.IndexOf('ManifestType:')
  }

  It 'inserts installer ReleaseDate after UpgradeBehavior and before Installers' {
    $Schema = Get-WinGetManifestSchema -ManifestType installer -ManifestVersion '1.12.0'
    $Raw = @(
      'PackageIdentifier: Contoso.App'
      'PackageVersion: 1.0.0'
      'UpgradeBehavior: install'
      'Installers:'
      '- Architecture: x64'
      '  InstallerUrl: https://contoso.example/app.exe'
      "  InstallerSha256: $('A' * 64)"
      'ManifestType: installer'
      'ManifestVersion: 1.12.0'
      ''
    ) -join "`n"
    $Patched = Add-WinGetManifestTopLevelField -Content $Raw -Schema $Schema -Fields ([ordered]@{ ReleaseDate = '2026-12-16' })
    $Patched | Should -Not -BeNullOrEmpty
    $Patched.IndexOf('UpgradeBehavior:') | Should -BeLessThan $Patched.IndexOf('ReleaseDate:')
    $Patched.IndexOf('ReleaseDate:') | Should -BeLessThan $Patched.IndexOf('Installers:')
  }

  It 'preserves a leading UTF-8 BOM without shifting offsets' {
    $Schema = Get-WinGetManifestSchema -ManifestType defaultLocale -ManifestVersion '1.12.0'
    $Raw = ([char]0xFEFF) + (@(
        '# header comment'
        'PackageIdentifier: Contoso.App'
        'PackageVersion: 1.0.0'
        'PackageLocale: en-US'
        'ManifestType: defaultLocale'
        'ManifestVersion: 1.12.0'
        ''
      ) -join "`r`n")
    $Patched = Add-WinGetManifestTopLevelField -Content $Raw -Schema $Schema -Fields ([ordered]@{ ReleaseNotes = 'BOM safe' })
    $Patched | Should -Not -BeNullOrEmpty
    $Patched[0] | Should -Be ([char]0xFEFF)
    $Patched.IndexOf('PackageLocale:') | Should -BeLessThan $Patched.IndexOf('ReleaseNotes:')
    $Patched.IndexOf('ReleaseNotes:') | Should -BeLessThan $Patched.IndexOf('ManifestType:')
  }

  It 'rejects tagged duplicate keys, cyclic aliases, trailing CRLF document-end markers, and unterminated block scalar appends' {
    $Schema = Get-WinGetManifestSchema -ManifestType defaultLocale -ManifestVersion '1.12.0'

    # Tagged key that YamlDotNet would accept alongside an untagged duplicate
    $Tagged = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`n!!str ReleaseNotes: old`nManifestType: defaultLocale`nManifestVersion: 1.12.0`n"
    Add-WinGetManifestTopLevelField -Content $Tagged -Schema $Schema -Fields ([ordered]@{ ReleaseNotes = 'new' }) | Should -BeNullOrEmpty

    # Cyclic YAML alias must fail closed without stack overflow
    $Cyclic = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nTags: &a [*a]`nManifestType: defaultLocale`nManifestVersion: 1.12.0`n"
    Add-WinGetManifestTopLevelField -Content $Cyclic -Schema $Schema -Fields ([ordered]@{ ReleaseNotes = 'new' }) | Should -BeNullOrEmpty

    # Trailing CRLF document-end marker when appending after last lower-ranked key
    $DocEnd = "ManifestType: defaultLocale`r`nManifestVersion: 1.12.0`r`nPackageIdentifier: Contoso.App`r`nPackageVersion: 1.0.0`r`n... # end`r`n"
    Add-WinGetManifestTopLevelField -Content $DocEnd -Schema $Schema -Fields ([ordered]@{ ReleaseNotes = 'new' }) | Should -BeNullOrEmpty

    # Unterminated block scalar at EOF whose value would gain a trailing newline if appended
    $Unterminated = "ManifestType: defaultLocale`nManifestVersion: 1.12.0`nPackageIdentifier: Contoso.App`nDescription: |+`n  hello"
    Add-WinGetManifestTopLevelField -Content $Unterminated -Schema $Schema -Fields ([ordered]@{ ReleaseNotes = 'new' }) | Should -BeNullOrEmpty
  }

  It 'ignores unknown trailing YAML keys when computing canonical schema insertion offset' {
    $Schema = Get-WinGetManifestSchema -ManifestType defaultLocale -ManifestVersion '1.10.0'
    $Raw = @(
      'PackageIdentifier: Example.App'
      'PackageVersion: 1.0.0'
      'PackageLocale: en-US'
      'Publisher: Example'
      'PackageName: Example'
      'License: MIT'
      'ShortDescription: Desc'
      'ReleaseNotesUrl: https://example.test/notes'
      'ManifestType: defaultLocale'
      'ManifestVersion: 1.10.0'
      'XCustomTrailing: keep-me'
      ''
    ) -join "`n"
    $Patched = Add-WinGetManifestTopLevelField -Content $Raw -Schema $Schema -Fields ([ordered]@{ ReleaseNotes = 'Inserted notes' })
    $Patched | Should -Not -BeNullOrEmpty
    $NotesPos = $Patched.IndexOf('ReleaseNotes:', [StringComparison]::Ordinal)
    $UrlPos = $Patched.IndexOf('ReleaseNotesUrl:', [StringComparison]::Ordinal)
    $VersionPos = $Patched.IndexOf('ManifestVersion:', [StringComparison]::Ordinal)
    $CustomPos = $Patched.IndexOf('XCustomTrailing:', [StringComparison]::Ordinal)
    $NotesPos | Should -BeGreaterThan 0
    $NotesPos | Should -BeLessThan $UrlPos
    $UrlPos | Should -BeLessThan $VersionPos
    $VersionPos | Should -BeLessThan $CustomPos
  }

  It 'rejects cyclic YAML aliases and alias-bomb expansion inside WinGetYamlFast without stack overflow' {
    $Cyclic = "&a`nPackageIdentifier: Example.App`nSelf: *a`n"
    { ConvertFrom-WinGetManifestDocumentContent -Content $Cyclic -FileName 'cyclic.yaml' } | Should -Throw '*Cyclic YAML alias*'

    $BombLines = [Collections.Generic.List[string]]::new()
    $BombLines.Add('a: &a [x, x, x, x, x, x, x, x, x, x]')
    $BombLines.Add('b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]')
    $BombLines.Add('c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]')
    $BombLines.Add('d: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]')
    $BombLines.Add('e: &e [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]')
    $BombLines.Add('f: [*e, *e]')
    { ConvertFrom-WinGetManifestDocumentContent -Content ($BombLines -join "`n") -FileName 'bomb.yaml' } | Should -Throw '*expanded node budget*'
  }
}
