# SPDX-License-Identifier: Apache-2.0

. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\WinGetManifestTestSetup.ps1')

BeforeDiscovery {
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\InstallerFamilyRegistry.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Authoring\Libraries\WinGet\WinGetManifestAuthoring.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.QtInstallerFramework\Libraries\Installers\QtInstallerFramework.psm1') -Force
}

BeforeAll {
  $Script:DumplingsModuleRoot = (Get-DumplingsTestLayout).ModuleRoot
}

Describe 'Unified installer inspection contract and ARP profile' -Tag Unit {
  It 'builds multi-hop MemberPath, SourceHint, and session-free deterministic cache keys' {
    $Hops = @(
      New-InstallerMemberHop -Kind ZipNestedEntry -Path 'App/Bundle.msixbundle'
      New-InstallerMemberHop -Kind BundlePackage -Path 'App_x64.msix' -Architecture x64
    )
    $SourceHint = New-InstallerSourceHint -Url 'https://example.test/releases/App.msixbundle' -FileName 'App.msixbundle' -ContentType 'application/msixbundle'
    $ReqA = New-InstallerInspectionRequest -Path 'C:\temp\blob-001' -DeclaredInstallerType 'zip' -Architecture 'x64' -Scope 'machine' -Locale 'en-US' -CommandLine '/S /exelang 1033' -MemberPath $Hops -SourceHint $SourceHint -Session ([pscustomobject]@{ Id = 'session-1' })
    $ReqB = New-InstallerInspectionRequest -Path 'C:\temp\blob-001' -DeclaredInstallerType 'zip' -Architecture 'x64' -Scope 'machine' -Locale 'en-US' -CommandLine '/S /exelang 1033' -MemberPath $Hops -SourceHint $SourceHint -Session ([pscustomobject]@{ Id = 'session-2' })
    $ReqDiffLocale = New-InstallerInspectionRequest -Path 'C:\temp\blob-001' -DeclaredInstallerType 'zip' -Architecture 'x64' -Scope 'machine' -Locale 'de-DE' -CommandLine '/S /exelang 1033' -MemberPath $Hops -SourceHint $SourceHint

    $ReqA.ContractVersion | Should -Be 1
    $ReqA.MemberPath.Count | Should -Be 2
    $ReqA.MemberPath[0].Kind | Should -Be 'ZipNestedEntry'
    $ReqA.MemberPath[1].Kind | Should -Be 'BundlePackage'
    $ReqA.SourceHint.FileName | Should -Be 'App.msixbundle'

    $KeyA = Get-InstallerInspectionCacheKey -Request $ReqA -ArtifactIdentity 'sha256:test-blob' -Backend 'Installer.MSIX'
    $KeyB = Get-InstallerInspectionCacheKey -Request $ReqB -ArtifactIdentity 'sha256:test-blob' -Backend 'Installer.MSIX'
    $KeyDiff = Get-InstallerInspectionCacheKey -Request $ReqDiffLocale -ArtifactIdentity 'sha256:test-blob' -Backend 'Installer.MSIX'
    $KeyA | Should -BeExactly $KeyB
    $KeyA | Should -Not -Match 'session-1'
    $KeyA | Should -Not -BeExactly $KeyDiff
  }

  It 'normalizes hex and MSI-prefixed SystemComponent DWORD values' {
    $HexHidden = Get-InstallerArpEvidence -RegistryWrite @(
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\HiddenApp'; Name = 'DisplayName'; Value = 'Hidden App' }
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\HiddenApp'; Name = 'UninstallString'; Value = 'uninstall.exe' }
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\HiddenApp'; Name = 'SystemComponent'; Value = '0x00000001' }
    )
    $HexHidden.WritesAppsAndFeaturesEntry | Should -BeFalse

    $MsiHidden = Get-InstallerArpEvidence -RegistryWrite @(
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\MsiHidden'; Name = 'DisplayName'; Value = 'Hidden MSI App' }
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\MsiHidden'; Name = 'UninstallString'; Value = 'uninstall.exe' }
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\MsiHidden'; Name = 'SystemComponent'; Value = '#1' }
    )
    $MsiHidden.WritesAppsAndFeaturesEntry | Should -BeFalse
  }

  It 'resolves field-relevant Information diagnostics as Info in ManifestUpdate' {
    $Diag = New-InstallerDiagnostic -Id 'WinGetArpPipeline.ProductCode.RandomRemoved' -Source 'QtIFW' -Message 'Random code removed.' -Kind Information -Areas Metadata -AffectedFields @('ProductCode')
    $Resolved = Resolve-InstallerDiagnostic -Diagnostic $Diag -Scenario ManifestUpdate -AffectedField @('ProductCode')
    $Resolved.Level | Should -Be 'Info'
    $Resolved.IsBlocking | Should -BeFalse
  }

  It 'excludes non-ARP installer types including internal msstore alias' {
    foreach ($Excluded in @('msix', 'appx', 'appxbundle', 'msixbundle', 'pwa', 'msstore', 'portable', 'font', 'MSIX', 'PWA')) {
      Test-WinGetArpExcludedInstallerType -InstallerType $Excluded | Should -BeTrue
    }
    foreach ($Included in @('msi', 'wix', 'burn', 'inno', 'nullsoft', 'exe', 'zip')) {
      Test-WinGetArpExcludedInstallerType -InstallerType $Included | Should -BeFalse
    }
  }
}

Describe 'Unified WinGet ARP projection pipeline' -Tag Unit {
  It 'rejects legacy flat parser objects without ContractVersion 1 ArpProfile and preserves existing ARP' {
    InModuleScope WinGetManifestUpdate {
      $InstallerPath = Join-Path $TestDrive 'legacy-mock.exe'
      [IO.File]::WriteAllBytes($InstallerPath, [byte[]](1, 2, 3, 4))
      $InstallerUrl = 'https://example.test/legacy.exe'
      $LogMessages = [Collections.Generic.List[object]]::new()
      $Logger = { param($Message, $Level) $LogMessages.Add([pscustomobject]@{ Message = $Message; Level = $Level }) }
      Mock Get-WinGetInstallerReleaseDate { return $null }
      Mock Get-NSISInfo {
        [pscustomobject]@{
          InstallerType              = 'Nullsoft'
          ProductCode                = 'Legacy.Flat.Code'
          WritesAppsAndFeaturesEntry = $true
        }
      }
      $Installer = [ordered]@{
        Architecture  = 'x64'
        InstallerType = 'nullsoft'
        InstallerUrl  = $InstallerUrl
        ProductCode   = 'Authored.Safe.Code'
      }
      $Result = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller ($Installer | Copy-Object) -InstallerEntry ([ordered]@{}) -InstallerFiles ([ordered]@{ $InstallerUrl = $InstallerPath }) -Logger $Logger
      $Result.ProductCode | Should -Be 'Authored.Safe.Code'
      ($LogMessages.Where({ $_.Level -eq 'Warning' }).Message -join "`n") | Should -Match 'WinGetArpPipeline\.ContractMissing'
    }
  }

  It 'preserves existing ARP when SelectedSlice.SelectionSucceeded is false' {
    $FailedSlice = New-InstallerSelectedSlice -SelectionSucceeded $false -Reason 'Ambiguous embedded MSI selection.'
    $Inspection = New-InstallerInspectionResult -Family 'AdvancedInstaller' -Confidence High -SelectedSlice $FailedSlice -ArpProfile (
      New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode 'Should.Not.Apply' -InstallerType 'msi'))
    )
    $Extracted = Get-WinGetArpProfileFromInspection -InputObject @($Inspection) -ParserName 'Advanced Installer'
    $Extracted.Status | Should -Be 'SelectionFailed'
    $Extracted.Profile | Should -BeNullOrEmpty
    $Extracted.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.SliceSelectionFailed'
  }

  It 'projects identical effective identity for hidden native MSI + custom EXE key across Update, Authoring, and Suggestion' {
    $ArpProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
      New-InstallerArpEntry -ProductCode 'MSI:Tower' -NativeProductCode '{4CA4189D-43E0-43C0-B1C5-6252F565CE71}' -UpgradeCode '{871FD9D0-41D3-52BE-AF69-12F8B08740C0}' -DisplayName 'Tower' -DisplayVersion '13.1.576' -Publisher 'saas.group' -InstallerType 'exe'
    )
    $LocaleIdentity = Get-WinGetLocalizationIdentitySet -DefaultLocalization ([ordered]@{ PackageName = 'Tower'; Publisher = 'saas.group' })

    $UpdateProj = Resolve-WinGetManifestArpProjection -ArpProfile $ArpProfile -EffectiveInstallerType 'wix' -Mode Update -PackageVersion '13.1.576' -LocalizationIdentity $LocaleIdentity -OldInstaller ([ordered]@{ ProductCode = '{OLD-GUID}'; InstallerType = 'wix' }) -ParserName 'Windows Installer'
    $AuthoringProj = Resolve-WinGetManifestArpProjection -ArpProfile $ArpProfile -EffectiveInstallerType 'wix' -Mode Authoring -PackageVersion '13.1.576' -LocalizationIdentity $LocaleIdentity -ParserName 'Windows Installer'
    $Suggestion = InModuleScope WinGetAnalysis -Parameters @{ ArpProfile = $ArpProfile } {
      Get-WinGetParserResultSuggestion -Result ([pscustomobject]@{
          Family        = 'Windows Installer'
          InstallerType = 'wix'
          ArpProfile    = $ArpProfile
        })
    }

    $UpdateProj.Outcome | Should -Be 'Replace'
    $UpdateProj.ProductCode | Should -Be 'MSI:Tower'
    $UpdateProj.AppsAndFeaturesEntries.Count | Should -Be 1
    $UpdateProj.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
    $UpdateProj.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
    $UpdateProj.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse

    $AuthoringProj.Outcome | Should -Be 'Replace'
    $AuthoringProj.ProductCode | Should -Be 'MSI:Tower'
    $AuthoringProj.AppsAndFeaturesEntries.Count | Should -Be 1
    $AuthoringProj.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
    $AuthoringProj.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'

    $Suggestion.ManifestFields.ProductCode | Should -Be 'MSI:Tower'
    $Suggestion.ManifestFields.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
    $Suggestion.ManifestFields.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
  }

  It 'survives two Optimize-WinGetManifest round trips when one sibling removes a RandomPerInstall code and another keeps a stable code' {
    $RandomProfile = New-InstallerArpProfile -State Present -IdentityMode RandomPerInstall -Entries @()
    $StableProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
      New-InstallerArpEntry -ProductCode 'Stable.Arm64.Code' -InstallerType 'exe'
    )

    $X64 = [ordered]@{
      Architecture    = 'x64'
      InstallerType   = 'exe'
      InstallerUrl    = 'https://example.test/x64.exe'
      InstallerSha256 = 'A' * 64
      ProductCode     = 'Inherited.Old.Code'
    }
    $Arm64 = [ordered]@{
      Architecture    = 'arm64'
      InstallerType   = 'exe'
      InstallerUrl    = 'https://example.test/arm64.exe'
      InstallerSha256 = 'B' * 64
      ProductCode     = 'Inherited.Old.Code'
    }

    $RandProj = Resolve-WinGetManifestArpProjection -ArpProfile $RandomProfile -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '2.0.0' -OldInstaller ($X64 | Copy-Object) -ParserName 'Qt Installer Framework'
    $RandProj.Outcome | Should -Be 'Replace'
    $RandProj.HasProductCode | Should -BeFalse
    $RandProj.AppsAndFeaturesEntries.Count | Should -Be 0
    $RandDiag = Resolve-InstallerDiagnostic -Diagnostic $RandProj.Diagnostics[0] -Scenario ManifestUpdate -AffectedField @('ProductCode')
    $RandDiag.Id | Should -Be 'WinGetArpPipeline.ProductCode.RandomRemoved'
    $RandDiag.Level | Should -Be 'Info'

    $StableProj = Resolve-WinGetManifestArpProjection -ArpProfile $StableProfile -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '2.0.0' -OldInstaller ($Arm64 | Copy-Object) -ParserName 'Qt Installer Framework'
    $StableProj.Outcome | Should -Be 'Replace'
    $StableProj.ProductCode | Should -Be 'Stable.Arm64.Code'

    $X64.Remove('ProductCode')
    $Arm64['ProductCode'] = $StableProj.ProductCode

    $Model = New-WinGetManifestModel -PackageIdentifier 'Contoso.MixedQt' -PackageVersion '2.0.0' -ManifestVersion '1.28.0' `
      -InstallerDefaults ([ordered]@{}) -Installers @($X64, $Arm64) `
      -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Contoso'; PackageName = 'MixedQt'; License = 'MIT'; ShortDescription = 'Test' })

    # Round trip 1
    $Opt1 = Optimize-WinGetManifest -Manifest $Model
    $Doc1 = (ConvertTo-WinGetManifestDocumentSet -Manifest $Opt1).Installer
    $Doc1.Contains('ProductCode') | Should -BeFalse
    $Doc1.Installers[0].Contains('ProductCode') | Should -BeFalse
    $Doc1.Installers[0].Contains('AppsAndFeaturesEntries') | Should -BeFalse
    $Doc1.Installers[1].ProductCode | Should -Be 'Stable.Arm64.Code'

    # Round trip 2 from re-instantiated model
    $Model2 = New-WinGetManifestModel -PackageIdentifier 'Contoso.MixedQt' -PackageVersion '2.0.0' -ManifestVersion '1.28.0' `
      -InstallerDefaults ([ordered]@{}) -Installers @($Opt1.Installers[0], $Opt1.Installers[1]) `
      -DefaultLocalization $Opt1.DefaultLocalization
    $Opt2 = Optimize-WinGetManifest -Manifest $Model2
    $Doc2 = (ConvertTo-WinGetManifestDocumentSet -Manifest $Opt2).Installer
    $Doc2.Contains('ProductCode') | Should -BeFalse
    $Doc2.Installers[0].Contains('ProductCode') | Should -BeFalse
    $Doc2.Installers[0].Contains('AppsAndFeaturesEntries') | Should -BeFalse
    $Doc2.Installers[1].ProductCode | Should -Be 'Stable.Arm64.Code'
  }

  It 'handles MultiVariant edge cases: 1, 2, 128, 129 codes, conflicts, missing code, and no-historical-code suppression' {
    $OldWithCode = [ordered]@{ ProductCode = '{OLD}'; InstallerType = 'exe' }

    # 1 distinct code (differing only in case) -> hoists to Installer.ProductCode
    $OneCodeProfile = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
      New-InstallerArpEntry -ProductCode '{AAAA}' -DisplayName 'App' -InstallerType 'msi' -VariantKey 'lcid:1033'
      New-InstallerArpEntry -ProductCode '{aaaa}' -DisplayName 'App' -InstallerType 'msi' -VariantKey 'lcid:1031'
    )
    $Res1 = Resolve-WinGetManifestArpProjection -ArpProfile $OneCodeProfile -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0' -OldInstaller $OldWithCode -ParserName 'Advanced Installer'
    $Res1.Outcome | Should -Be 'Replace'
    $Res1.ProductCode | Should -Be '{aaaa}'
    $Res1.AppsAndFeaturesEntries.Count | Should -Be 1
    $Res1.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
    $Res1.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'msi'

    # 2 distinct codes -> stays on AFE[], clears top-level ProductCode
    $TwoCodeProfile = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
      New-InstallerArpEntry -ProductCode '{EN-CODE}' -InstallerType 'msi' -VariantKey 'lcid:1033'
      New-InstallerArpEntry -ProductCode '{DE-CODE}' -InstallerType 'msi' -VariantKey 'lcid:1031'
    )
    $Res2 = Resolve-WinGetManifestArpProjection -ArpProfile $TwoCodeProfile -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0' -OldInstaller $OldWithCode -ParserName 'Advanced Installer'
    $Res2.Outcome | Should -Be 'Replace'
    $Res2.HasProductCode | Should -BeFalse
    $Res2.AppsAndFeaturesEntries.Count | Should -Be 2
    @($Res2.AppsAndFeaturesEntries | ForEach-Object { $_['ProductCode'] }) | Should -Be @('{DE-CODE}', '{EN-CODE}')

    # 128 distinct codes -> accepted; 129 -> atomic Preserve
    $Entries128 = for ($i = 1; $i -le 128; $i++) {
      New-InstallerArpEntry -ProductCode ("{CODE-$($i.ToString('000'))}") -InstallerType 'msi' -VariantKey ("v:$($i.ToString('000'))")
    }
    $Res128 = Resolve-WinGetManifestArpProjection -ArpProfile (New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries $Entries128) -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0' -OldInstaller $OldWithCode -ParserName 'Advanced Installer'
    $Res128.Outcome | Should -Be 'Replace'
    $Res128.AppsAndFeaturesEntries.Count | Should -Be 128

    $Entries129 = @($Entries128) + @(New-InstallerArpEntry -ProductCode '{CODE-129}' -InstallerType 'msi' -VariantKey 'v:129')
    $Res129 = Resolve-WinGetManifestArpProjection -ArpProfile (New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries $Entries129) -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0' -OldInstaller $OldWithCode -ParserName 'Advanced Installer'
    $Res129.Outcome | Should -Be 'Preserve'
    $Res129.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.MultiVariant.ExceedsMaxItems'

    # Conflicting metadata for same code -> Preserve
    $ConflictProfile = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
      New-InstallerArpEntry -ProductCode '{SAME}' -DisplayName 'Name A' -InstallerType 'msi' -VariantKey 'v:1'
      New-InstallerArpEntry -ProductCode '{SAME}' -DisplayName 'Name B' -InstallerType 'msi' -VariantKey 'v:2'
    )
    $ResConflict = Resolve-WinGetManifestArpProjection -ArpProfile $ConflictProfile -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0' -OldInstaller $OldWithCode -ParserName 'Advanced Installer'
    $ResConflict.Outcome | Should -Be 'Preserve'
    $ResConflict.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.MultiVariant.ConflictingMetadata'

    # Missing ProductCode in variant set -> Preserve
    $MissingCodeProfile = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
      New-InstallerArpEntry -ProductCode '{VALID}' -InstallerType 'msi' -VariantKey 'v:1'
      New-InstallerArpEntry -DisplayName 'Missing Code' -InstallerType 'msi' -VariantKey 'v:2'
    )
    $ResMissing = Resolve-WinGetManifestArpProjection -ArpProfile $MissingCodeProfile -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0' -OldInstaller $OldWithCode -ParserName 'Advanced Installer'
    $ResMissing.Outcome | Should -Be 'Preserve'
    $ResMissing.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.MultiVariant.MissingProductCode'

    # MultiVariant with NO historical ProductCode -> suppresses codes, dedupes identical rows, still emits DisplayVersion mismatch Warning
    $NoCodeOld = [ordered]@{ InstallerType = 'exe' }
    $NoCodeProfile = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
      New-InstallerArpEntry -ProductCode '{EN-CODE}' -DisplayVersion '2.0.1.9' -InstallerType 'msi' -VariantKey 'lcid:1033'
      New-InstallerArpEntry -ProductCode '{DE-CODE}' -DisplayVersion '2.0.1.9' -InstallerType 'msi' -VariantKey 'lcid:1031'
    )
    $ResNoCode = Resolve-WinGetManifestArpProjection -ArpProfile $NoCodeProfile -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '2.0.1' -OldInstaller $NoCodeOld -ParserName 'Advanced Installer'
    $ResNoCode.Outcome | Should -Be 'Replace'
    $ResNoCode.HasProductCode | Should -BeFalse
    $ResNoCode.AppsAndFeaturesEntries.Count | Should -Be 1
    $ResNoCode.AppsAndFeaturesEntries[0].Contains('ProductCode') | Should -BeFalse
    $ResNoCode.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '2.0.1.9'
    $ResNoCode.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'msi'
    $ResNoCode.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.DisplayVersion.Mismatch'

    # MultiVariant scalar-unresolved exemption: raw scalar UnresolvedFields=['ProductCode'] does not block MultiVariant ArpProfile
    $MultiRaw = [pscustomobject]@{
      ProductCode      = $null
      UnresolvedFields = @('ProductCode')
      ArpProfile       = $TwoCodeProfile
    }
    $ExtractedMulti = Get-WinGetArpProfileFromInspection -InputObject @($MultiRaw) -ParserName 'Advanced Installer'
    $ExtractedMulti.Status | Should -Be 'Valid'
    $ExtractedMulti.UnresolvedFields | Should -Not -Contain 'ProductCode'
  }

  It 'retains DisplayVersion AND warns on normalized mismatch when missing in old manifest, while omitting normalized-equal and PEFallback values' {
    $OldNoVer = [ordered]@{ ProductCode = '{OLD}'; InstallerType = 'wix' }

    # Concrete mismatch without authored DisplayVersion -> retain DisplayVersion AND emit visible Warning
    $MismatchProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
      New-InstallerArpEntry -ProductCode '{NEW}' -DisplayVersion '1.2.3.4' -DisplayVersionSource 'Arp' -InstallerType 'wix'
    )
    $MismatchRes = Resolve-WinGetManifestArpProjection -ArpProfile $MismatchProfile -EffectiveInstallerType 'wix' -Mode Update -PackageVersion '1.2.3' -OldInstaller $OldNoVer -ParserName 'Windows Installer'
    $MismatchRes.Outcome | Should -Be 'Replace'
    $MismatchRes.AppsAndFeaturesEntries.Count | Should -Be 1
    $MismatchRes.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '1.2.3.4'
    $MismatchRes.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.DisplayVersion.Mismatch'
    $ResolvedWarn = Resolve-InstallerDiagnostic -Diagnostic ($MismatchRes.Diagnostics | Where-Object Id -EQ 'WinGetArpPipeline.DisplayVersion.Mismatch') -Scenario ManifestUpdate -AffectedField @('AppsAndFeaturesEntries')
    $ResolvedWarn.Level | Should -Be 'Warning'

    # Normalized equal ('1.2.3.0' vs '1.2.3' and 'v1.2.3' vs '1.2.3') -> omit DisplayVersion, no warning
    foreach ($EqualVer in @('1.2.3.0', 'v1.2.3')) {
      $EqProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
        New-InstallerArpEntry -ProductCode '{NEW}' -DisplayVersion $EqualVer -DisplayVersionSource 'Arp' -InstallerType 'wix'
      )
      $EqRes = Resolve-WinGetManifestArpProjection -ArpProfile $EqProfile -EffectiveInstallerType 'wix' -Mode Update -PackageVersion '1.2.3' -OldInstaller $OldNoVer -ParserName 'Windows Installer'
      $EqRes.AppsAndFeaturesEntries.Count | Should -Be 0
      $EqRes.Diagnostics.Id | Should -Not -Contain 'WinGetArpPipeline.DisplayVersion.Mismatch'
    }

    # PEFallback source (Burn fallback) -> do NOT materialize or warn when old manifest had no DisplayVersion
    $FallbackProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
      New-InstallerArpEntry -ProductCode '{NEW}' -DisplayVersion '9.9.9.9' -DisplayVersionSource 'PEFallback' -InstallerType 'burn'
    )
    $FallbackRes = Resolve-WinGetManifestArpProjection -ArpProfile $FallbackProfile -EffectiveInstallerType 'burn' -Mode Update -PackageVersion '1.2.3' -OldInstaller $OldNoVer -ParserName 'Burn'
    $FallbackRes.AppsAndFeaturesEntries.Count | Should -Be 0
    $FallbackRes.Diagnostics.Id | Should -Not -Contain 'WinGetArpPipeline.DisplayVersion.Mismatch'

    # Sentinel PackageVersion ('Latest', 'Unknown', '< 1.2.3') -> no false warning
    foreach ($Sentinel in @('Latest', 'Unknown', '< 1.2.3')) {
      $SentRes = Resolve-WinGetManifestArpProjection -ArpProfile $MismatchProfile -EffectiveInstallerType 'wix' -Mode Update -PackageVersion $Sentinel -OldInstaller $OldNoVer -ParserName 'Windows Installer'
      $SentRes.AppsAndFeaturesEntries.Count | Should -Be 0
      $SentRes.Diagnostics.Id | Should -Not -Contain 'WinGetArpPipeline.DisplayVersion.Mismatch'
    }
  }

  It 'validates LocaleEntries scriptblock results via Test-YamlObject before deferred ARP locale reduction' {
    InModuleScope WinGetManifestUpdate {
      $InstallerPath = Join-Path $TestDrive 'locale-cb.msi'
      [IO.File]::WriteAllBytes($InstallerPath, [byte[]](1, 2, 3, 4))
      $InstallerUrl = 'https://example.test/locale-cb.msi'
      $LogMessages = [Collections.Generic.List[object]]::new()
      $Logger = { param($Message, $Level) $LogMessages.Add([pscustomobject]@{ Message = $Message; Level = $Level }) }
      Mock Get-WinGetInstallerReleaseDate { return $null }
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{22222222-2222-4222-8222-222222222222}'
          DisplayName                  = 'Acme Studio'
          DisplayVersion               = '2.0.0'
          Publisher                    = 'Acme'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          WritesAppsAndFeaturesEntry   = $true
          AppsAndFeaturesProductCode   = '{22222222-2222-4222-8222-222222222222}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{22222222-2222-4222-8222-222222222222}' -DisplayName 'Acme Studio' -DisplayVersion '2.0.0' -Publisher 'Acme' -InstallerType 'wix'
          )
        }
      }
      $BaseModel = New-WinGetManifestModel -PackageIdentifier 'Acme.Studio' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @(
        [ordered]@{
          Architecture    = 'x64'
          InstallerType   = 'wix'
          InstallerUrl    = $InstallerUrl
          InstallerSha256 = 'A' * 64
          ProductCode     = '{11111111-1111-4111-8111-111111111111}'
        }
      ) -DefaultLocalization ([ordered]@{
          PackageLocale    = 'en-US'
          Publisher        = 'Acme'
          PackageName      = 'Acme Studio'
          License          = 'MIT'
          ShortDescription = 'Acme Studio'
        })

      $Calls = @{ Count = 0 }
      $Updated = Update-WinGetManifest -Manifest $BaseModel -PackageVersion '2.0.0' -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $InstallerUrl }
      ) -LocaleEntries @(
        [ordered]@{
          Locale = 'en-US'
          Key    = 'PackageName'
          Value  = { $Calls.Count++; '' }
        }
      ) -InstallerFiles ([ordered]@{ $InstallerUrl = $InstallerPath }) -Logger $Logger

      $Calls.Count | Should -Be 1
      # Invalid empty PackageName from scriptblock must be discarded, keeping original 'Acme Studio'
      $Updated.DefaultLocalization.PackageName | Should -Be 'Acme Studio'
      # Deferred ARP reduction sees validated 'Acme Studio', so redundant DisplayName is eliminated
      $Updated.Installers[0].Contains('AppsAndFeaturesEntries') | Should -BeFalse
      ($LogMessages.Where({ $_.Level -eq 'Warning' }).Message -join "`n") | Should -Match 'PackageName.*invalid'
    }
  }

  It 'accepts neutral architecture in WinGet authoring' {
    InModuleScope WinGetManifestAuthoring {
      ConvertTo-WinGetAuthoringArchitecture -Architecture 'neutral' | Should -Be 'neutral'
      ConvertTo-WinGetAuthoringArchitecture -Architecture 'NEUTRAL' | Should -Be 'neutral'
    }
  }

  It 'parses /exelang command lines in Installer.AdvancedInstaller' {
    InModuleScope AdvancedInstaller {
      $Dec = Get-AdvancedInstallerCommandLineLanguageId -CommandLine 'setup.exe /exelang 1031 /qn'
      $Dec.Found | Should -BeTrue
      $Dec.Lcid | Should -Be 1031
      $Dec.Conflict | Should -BeFalse

      $Conflict = Get-AdvancedInstallerCommandLineLanguageId -CommandLine 'setup.exe /exelang 1031 /exelang 1033'
      $Conflict.Found | Should -BeTrue
      $Conflict.Conflict | Should -BeTrue

      $None = Get-AdvancedInstallerCommandLineLanguageId -CommandLine 'setup.exe /qn'
      $None.Found | Should -BeFalse
      $None.Lcid | Should -BeNullOrEmpty
    }
  }

  It 'prevents cache key aliasing, encodes structured extensions, and rejects live non-primitive handles' {
    $ReqConcat = New-InstallerInspectionRequest -Path 'C:\temp\a.exe' -InstallerSwitches ([ordered]@{ Custom = 'a&Silent=b' })
    $ReqSplit = New-InstallerInspectionRequest -Path 'C:\temp\a.exe' -InstallerSwitches ([ordered]@{ Custom = 'a'; Silent = 'b' })
    $KeyConcat = Get-InstallerInspectionCacheKey -Request $ReqConcat -ArtifactIdentity 'sha256:x' -Backend 'nsis'
    $KeySplit = Get-InstallerInspectionCacheKey -Request $ReqSplit -ArtifactIdentity 'sha256:x' -Backend 'nsis'
    $KeyConcat | Should -Not -BeExactly $KeySplit

    $ReqExtA = New-InstallerInspectionRequest -Path 'C:\temp\a.exe' -Extensions ([ordered]@{ Flags = @('a', 'b') })
    $ReqExtB = New-InstallerInspectionRequest -Path 'C:\temp\a.exe' -Extensions ([ordered]@{ Flags = @('a', 'c') })
    (Get-InstallerInspectionCacheKey -Request $ReqExtA -ArtifactIdentity 'sha256:x' -Backend 'nsis') | Should -Not -BeExactly (Get-InstallerInspectionCacheKey -Request $ReqExtB -ArtifactIdentity 'sha256:x' -Backend 'nsis')

    # Single-element array vs scalar string must NOT alias
    $ReqArr1 = New-InstallerInspectionRequest -Path 'C:\temp\a.exe' -Extensions ([ordered]@{ Flags = @('a') })
    $ReqStr1 = New-InstallerInspectionRequest -Path 'C:\temp\a.exe' -Extensions ([ordered]@{ Flags = 'a' })
    (Get-InstallerInspectionCacheKey -Request $ReqArr1 -ArtifactIdentity 'sha256:x' -Backend 'nsis') | Should -Not -BeExactly (Get-InstallerInspectionCacheKey -Request $ReqStr1 -ArtifactIdentity 'sha256:x' -Backend 'nsis')

    # MemberPath[].Extensions must contribute to cache key
    $ReqHopA = New-InstallerInspectionRequest -Path 'C:\temp\a.zip' -MemberPath @((New-InstallerMemberHop -Kind ZipNestedEntry -Path 'setup.exe' -Extensions ([ordered]@{ Tag = 'x' })))
    $ReqHopB = New-InstallerInspectionRequest -Path 'C:\temp\a.zip' -MemberPath @((New-InstallerMemberHop -Kind ZipNestedEntry -Path 'setup.exe' -Extensions ([ordered]@{ Tag = 'y' })))
    (Get-InstallerInspectionCacheKey -Request $ReqHopA -ArtifactIdentity 'sha256:x' -Backend 'zip') | Should -Not -BeExactly (Get-InstallerInspectionCacheKey -Request $ReqHopB -ArtifactIdentity 'sha256:x' -Backend 'zip')

    # Deeply nested Extensions beyond max depth must throw instead of silently truncating
    $Deep = [ordered]@{ Leaf = 'val' }
    for ($d = 0; $d -lt 10; $d++) { $Deep = [ordered]@{ Nested = $Deep } }
    $ReqDeep = New-InstallerInspectionRequest -Path 'C:\temp\a.exe' -Extensions $Deep
    { Get-InstallerInspectionCacheKey -Request $ReqDeep -ArtifactIdentity 'sha256:x' -Backend 'nsis' } | Should -Throw '*exceeds maximum nesting depth*'

    $ReqBadExt = New-InstallerInspectionRequest -Path 'C:\temp\a.exe' -Extensions ([ordered]@{ Handle = [IO.MemoryStream]::new() })
    try {
      { Get-InstallerInspectionCacheKey -Request $ReqBadExt -ArtifactIdentity 'sha256:x' -Backend 'nsis' } | Should -Throw '*Unsupported non-primitive cache key value*'
    } finally {
      $ReqBadExt.Extensions['Handle'].Dispose()
    }
  }

  It 'dispatches Invoke-InstallerInspection through a real family registry, forwards SourceHint, and blocks unsupported MemberPath' {
    $TempFile = Join-Path $TestDrive 'extensionless-blob'
    [IO.File]::WriteAllBytes($TempFile, [byte[]](0x50, 0x4B, 0x03, 0x04))
    $Script:CapturedDispatchOptions = $null
    $FakePlugin = [pscustomobject]@{
      PSTypeName       = 'Dumplings.Installer.FamilyPlugin'
      Id               = 'test-msix'
      Family           = 'TestMsix'
      Aliases          = @('test-appx')
      Priority         = 100
      Supports         = @('Inspect')
      Probe            = { param($File, $Options) [pscustomobject]@{ Applicability = 'match'; Role = 'outer'; Context = $null } }
      Operations       = @{
        Inspect = {
          param($File, $Options, $Context)
          $Script:CapturedDispatchOptions = $Options
          [pscustomobject]@{
            InstallerType    = [string]($Options['InstallerTypeHint'] ?? 'msix')
            ArpProfile       = New-InstallerArpProfile -State None -IdentityMode Unknown -OwnerKind Product -Source 'TestMsix'
            Diagnostics      = @()
            UnresolvedFields = @()
          }
        }
      }
    }
    $Registry = New-InstallerFamilyRegistry -Plugin @($FakePlugin)

    $Hint = New-InstallerSourceHint -Url 'https://example.test/download/pkg.appx' -FileName 'pkg.appx'
    $ReqOk = New-InstallerInspectionRequest -Path $TempFile -SourceHint $Hint -Architecture x64 -DeclaredInstallerType appx
    $EnvOk = Invoke-InstallerInspection -Request $ReqOk -Family 'test-msix' -Registry $Registry
    Test-InstallerInspectionResult -InputObject $EnvOk | Should -BeTrue
    $EnvOk.SelectedSlice.SelectionSucceeded | Should -BeTrue
    $EnvOk.InstallerType | Should -Be 'appx'
    $Script:CapturedDispatchOptions['InstallerTypeHint'] | Should -Be 'appx'

    $ReqNested = New-InstallerInspectionRequest -Path $TempFile -MemberPath @((New-InstallerMemberHop -Kind BundlePackage -Path 'inner_x64.msix' -Architecture x64))
    $EnvNested = Invoke-InstallerInspection -Request $ReqNested -Family 'test-msix' -Registry $Registry
    Test-InstallerInspectionResult -InputObject $EnvNested | Should -BeTrue
    $EnvNested.SelectedSlice.SelectionSucceeded | Should -BeFalse
    $EnvNested.SelectedSlice.Reason | Should -Match 'MemberPath'
  }

  It 'runs deferred locale reduction on fresh Update so matching DisplayName drops while differing Publisher survives' {
    InModuleScope WinGetManifestUpdate {
      $InstallerPath = Join-Path $TestDrive 'deferred-pub.msi'
      [IO.File]::WriteAllBytes($InstallerPath, [byte[]](1, 2, 3, 4))
      $InstallerUrl = 'https://example.test/deferred-pub.msi'
      $LogMessages = [Collections.Generic.List[object]]::new()
      $Logger = { param($Message, $Level) $LogMessages.Add([pscustomobject]@{ Message = $Message; Level = $Level }) }
      Mock Get-WinGetInstallerReleaseDate { return $null }
      Mock Get-MsiInstallerInfo {
        [pscustomobject]@{
          ProductCode                  = '{22222222-2222-4222-8222-222222222222}'
          DisplayName                  = 'Acme Studio'
          DisplayVersion               = '2.0.0'
          Publisher                    = 'Contoso Labs'
          AllUsers                     = '1'
          InstallerBuilder             = 'WiX'
          WritesAppsAndFeaturesEntry   = $true
          AppsAndFeaturesProductCode   = '{22222222-2222-4222-8222-222222222222}'
          AppsAndFeaturesInstallerType = 'wix'
          ArpProfile                   = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
            New-InstallerArpEntry -ProductCode '{22222222-2222-4222-8222-222222222222}' -DisplayName 'Acme Studio' -DisplayVersion '2.0.0' -Publisher 'Contoso Labs' -InstallerType 'wix'
          )
        }
      }
      $BaseModel = New-WinGetManifestModel -PackageIdentifier 'Acme.Studio' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @(
        [ordered]@{
          Architecture    = 'x64'
          InstallerType   = 'wix'
          InstallerUrl    = $InstallerUrl
          InstallerSha256 = 'A' * 64
          ProductCode     = '{11111111-1111-4111-8111-111111111111}'
        }
      ) -DefaultLocalization ([ordered]@{
          PackageLocale    = 'en-US'
          Publisher        = 'Acme'
          PackageName      = 'Acme Studio'
          License          = 'MIT'
          ShortDescription = 'Acme Studio'
        })

      $Updated = Update-WinGetManifest -Manifest $BaseModel -PackageVersion '2.0.0' -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $InstallerUrl }
      ) -InstallerFiles ([ordered]@{ $InstallerUrl = $InstallerPath }) -Logger $Logger

      $Updated.Installers[0].Contains('AppsAndFeaturesEntries') | Should -BeTrue
      $Updated.Installers[0].AppsAndFeaturesEntries.Count | Should -Be 1
      $Updated.Installers[0].AppsAndFeaturesEntries[0].Contains('DisplayName') | Should -BeFalse
      $Updated.Installers[0].AppsAndFeaturesEntries[0].Publisher | Should -Be 'Contoso Labs'
    }
  }

  It 'gates automatic ARP rebuild on high family confidence, outer SelectedSlice, and partial task overrides' {
    # Outer SelectedSlice failure blocks child profile even when child appears earlier in InputObject
    $ChildProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode '{CHILD}' -InstallerType 'msi'))
    $FailedOuter = New-InstallerInspectionResult -Family 'AdvancedInstaller' -Confidence 'high' -SelectedSlice (New-InstallerSelectedSlice -SelectionSucceeded $false -Reason 'Ambiguous MSI payload')
    $Lookup = Get-WinGetArpProfileFromInspection -InputObject @($ChildProfile, $FailedOuter) -ParserName 'Advanced Installer'
    $Lookup.Status | Should -Be 'SelectionFailed'

    # Medium confidence preserves existing ARP
    $MedProj = Resolve-WinGetManifestArpProjection -ArpProfile $ChildProfile -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0' -OldInstaller ([ordered]@{ ProductCode = 'Old.Code'; InstallerType = 'exe' }) -ParserName 'DeployMaster' -FamilyConfidence 'medium'
    $MedProj.Outcome | Should -Be 'Preserve'
    $MedProj.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.ConfidenceInsufficient'

    # Task overriding only ProductCode or only AppsAndFeaturesEntries preserves the pair from automatic rebuilding
    InModuleScope WinGetManifestUpdate {
      $MultiProfile = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
        New-InstallerArpEntry -ProductCode '{EN}' -InstallerType 'msi' -VariantKey 'en'
        New-InstallerArpEntry -ProductCode '{DE}' -InstallerType 'msi' -VariantKey 'de'
      )
      $Installer = [ordered]@{ Architecture = 'x64'; InstallerType = 'exe'; ProductCode = 'Task.Override.Code' }
      $OldInstaller = [ordered]@{ Architecture = 'x64'; InstallerType = 'exe'; ProductCode = 'Old.Code' }
      $Diags = [Collections.Generic.List[object]]::new()
      Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller $OldInstaller -InstallerEntry ([ordered]@{ ProductCode = 'Task.Override.Code' }) -Metadata ([ordered]@{ ArpProfile = $MultiProfile }) -ParserOutputs @([pscustomobject]@{ ArpProfile = $MultiProfile }) -ParserName 'Advanced Installer' -DiagnosticCollection $Diags
      $Installer.ProductCode | Should -Be 'Task.Override.Code'
      $Installer.Contains('AppsAndFeaturesEntries') | Should -BeFalse
    }
  }

  It 'catches 3-row MultiVariant metadata conflicts, unresolved UpgradeCode preservation, and synthetic missing-property profiles' {
    # 3-row MultiVariant: null, 'Pub A', 'Pub B' -> ConflictingMetadata Preserve
    $ThreeRow = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
      New-InstallerArpEntry -ProductCode '{SAME}' -InstallerType 'msi' -VariantKey 'v1'
      New-InstallerArpEntry -ProductCode '{SAME}' -Publisher 'Pub A' -InstallerType 'msi' -VariantKey 'v2'
      New-InstallerArpEntry -ProductCode '{SAME}' -Publisher 'Pub B' -InstallerType 'msi' -VariantKey 'v3'
    )
    $Res3 = Resolve-WinGetManifestArpProjection -ArpProfile $ThreeRow -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0' -OldInstaller ([ordered]@{ ProductCode = '{OLD}'; InstallerType = 'exe' }) -ParserName 'Advanced Installer'
    $Res3.Outcome | Should -Be 'Preserve'
    $Res3.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.MultiVariant.ConflictingMetadata'

    # Populated but explicitly unresolved UpgradeCode with 2 distinct old UpgradeCodes -> AmbiguousPreservation Preserve
    $UnresUpgrade = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
      New-InstallerArpEntry -ProductCode '{NEW}' -UpgradeCode '{GUESSED}' -InstallerType 'wix'
    ) -UnresolvedFields @('UpgradeCode')
    $OldTwoUpgrades = [ordered]@{
      ProductCode            = '{OLD}'
      InstallerType          = 'wix'
      AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{U1}' }, [ordered]@{ UpgradeCode = '{U2}' })
    }
    $ResU = Resolve-WinGetManifestArpProjection -ArpProfile $UnresUpgrade -EffectiveInstallerType 'wix' -Mode Update -PackageVersion '1.0' -OldInstaller $OldTwoUpgrades -ParserName 'Windows Installer'
    $ResU.Outcome | Should -Be 'Preserve'
    $ResU.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.UpgradeCode.AmbiguousPreservation'

    # Synthetic ContractVersion=1 object missing UnresolvedFields must fail Test-InstallerArpProfile cleanly
    $BadProfile = [pscustomobject]@{
      ContractVersion = 1
      State           = 'Present'
      IdentityMode    = 'Single'
      OwnerKind       = 'Product'
      Entries         = @([pscustomobject]@{ ProductCode = '{P}'; InstallerType = 'msi' })
    }
    Test-InstallerArpProfile -InputObject $BadProfile | Should -BeFalse

    # NonConcrete approximate DisplayVersion must not overwrite an existing concrete DisplayVersion
    $ApproxProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
      New-InstallerArpEntry -ProductCode '{NEW}' -DisplayVersion '< 2.0.0' -InstallerType 'wix'
    )
    $OldConcreteVer = [ordered]@{
      ProductCode            = '{OLD}'
      InstallerType          = 'wix'
      AppsAndFeaturesEntries = @([ordered]@{ DisplayVersion = '1.9.0' })
    }
    $ResApprox = Resolve-WinGetManifestArpProjection -ArpProfile $ApproxProfile -EffectiveInstallerType 'wix' -Mode Update -PackageVersion '2.0.0' -OldInstaller $OldConcreteVer -ParserName 'Windows Installer'
    $ResApprox.Outcome | Should -Be 'Replace'
    $ResApprox.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '1.9.0'
  }

  It 'preserves literal 1-item locale arrays, validates empty arrays, and refuses to drop required locale fields on null scriptblock output' {
    InModuleScope WinGetManifestUpdate {
      $LogMessages = [Collections.Generic.List[object]]::new()
      $Logger = { param($Message, $Level) $LogMessages.Add([pscustomobject]@{ Message = $Message; Level = $Level }) }
      $BaseLocale = [ordered]@{
        PackageIdentifier = 'Example.App'
        PackageVersion    = '1.0.0'
        PackageLocale     = 'en-US'
        Publisher         = 'Example'
        PackageName       = 'Example App'
        License           = 'MIT'
        ShortDescription  = 'Valid short description'
        Tags              = @('old-tag')
        ManifestType      = 'defaultLocale'
        ManifestVersion   = '1.28.0'
      }
      $Res1 = @(Update-WinGetLocaleManifest -OldLocaleManifests @((Copy-Object $BaseLocale)) -LocaleEntries @(
          [ordered]@{ Key = 'Tags'; Value = @('utilities') }
        ) -PackageVersion '1.0.1' -Logger $Logger)
      @($Res1[0].Tags) | Should -Be @('utilities')
      $LogMessages.Where({ $_.Level -eq 'Warning' }).Count | Should -Be 0

      $ResEmpty = @(Update-WinGetLocaleManifest -OldLocaleManifests @((Copy-Object $BaseLocale)) -LocaleEntries @(
          [ordered]@{ Key = 'Tags'; Value = @() }
        ) -PackageVersion '1.0.2' -Logger $Logger)
      $ResEmpty[0].Contains('Tags') | Should -BeTrue
      @($ResEmpty[0].Tags).Count | Should -Be 0

      $Res2 = @(Update-WinGetLocaleManifest -OldLocaleManifests @((Copy-Object $BaseLocale)) -LocaleEntries @(
          [ordered]@{ Key = 'Tags'; Value = @('') }
          [ordered]@{ Key = 'PackageName'; Value = { } }
        ) -PackageVersion '1.0.3' -Logger $Logger)
      @($Res2[0].Tags) | Should -Be @('old-tag')
      $Res2[0].PackageName | Should -Be 'Example App'
      $LogMessages.Where({ $_.Level -eq 'Warning' }).Count | Should -Be 2
    }
  }

  It 'keeps MSI custom-key DisplayVersion isolated from hidden MSI ProductVersion, separates 32-bit/64-bit views, and recognizes Burn DisableModify=button' {
    # MSI: hidden native MSI + visible custom key without DisplayVersion, plus 32-bit hidden row vs 64-bit visible row
    $StaticSnapshot = [pscustomobject]@{
      Properties  = @{ ProductCode = '{11111111-1111-4111-8111-111111111111}'; UpgradeCode = '{22222222-2222-4222-8222-222222222222}'; ProductName = 'Hidden MSI Name'; ProductVersion = '9.9.9'; Manufacturer = 'Vendor'; ALLUSERS = '1'; ARPSYSTEMCOMPONENT = '1' }
      Tables      = @('Property', 'Registry', 'Component')
      SummaryInfo = [pscustomobject]@{ CreatingApp = 'WiX'; Comments = ''; Template = 'x64;1033'; WordCount = 2 }
      ComponentRows = @(
        [pscustomobject]@{ Component = 'Comp32'; Directory = 'INSTALLDIR'; KeyPath = ''; Attributes = 0 }
        [pscustomobject]@{ Component = 'Comp64'; Directory = 'INSTALLDIR'; KeyPath = ''; Attributes = 256 }
      )
      RegistryRows = @(
        [pscustomobject]@{ Root = '2'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\CustomKey'; Name = 'DisplayName'; Value = 'Custom App'; Component = 'Comp32' }
        [pscustomobject]@{ Root = '2'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\CustomKey'; Name = 'UninstallString'; Value = 'uninst.exe'; Component = 'Comp32' }
        [pscustomobject]@{ Root = '2'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\CustomKey'; Name = 'SystemComponent'; Value = '#1'; Component = 'Comp32' }
        [pscustomobject]@{ Root = '2'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\CustomKey'; Name = 'DisplayName'; Value = 'Custom App'; Component = 'Comp64' }
        [pscustomobject]@{ Root = '2'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\CustomKey'; Name = 'UninstallString'; Value = 'uninst.exe'; Component = 'Comp64' }
      )
      CustomActionRows = @()
      DirectoryRows    = @()
      SequenceRows     = @()
      LaunchConditionRows = @()
      ExtensionRows    = @()
      ProgIdRows       = @()
      VerbRows         = @()
      MimeRows         = @()
      BinaryNames      = @()
      InstallShieldPrerequisiteRows = @()
      InstallShieldFeaturePrerequisiteRows = @()
    }
    $MsiRes = Get-MsiInspectionFromStaticSnapshot -StaticTableInfo $StaticSnapshot -InspectScript { $null } -InspectChromium { $null }
    $MsiRes.ArpProfile.State | Should -Be 'Present'
    $MsiRes.ArpProfile.Entries[0].ProductCode | Should -Be 'CustomKey'
    $MsiRes.ArpProfile.Entries[0].RegistryView | Should -Be '64-bit'
    $MsiRes.ArpProfile.Entries[0].DisplayVersion | Should -BeNullOrEmpty

    # Burn: DisableRemove="yes" + DisableModify="button" -> hidden ARP
    $BurnFile = Join-Path $TestDrive 'burn-hidden.exe'
    [IO.File]::WriteAllBytes($BurnFile, [byte[]](1, 2, 3, 4))
    InModuleScope Burn -Parameters @{ BurnFile = $BurnFile } {
      Mock Get-BurnEngineInfo { [pscustomobject]@{ BundleCode = [guid]::NewGuid() } }
      Mock Get-BurnManifest {
        [xml]'<BurnManifest><Registration Code="{BURN-HIDDEN}"><Arp DisplayName="Hidden Burn" DisplayVersion="1.0" Publisher="Vendor" DisableRemove="yes" DisableModify="button" /></Registration></BurnManifest>'
      }
      Mock Get-BurnScopeInfo { [pscustomobject]@{ DefaultScope = 'machine'; SupportedScopes = @('machine'); SupportsDualScope = $false } }
      $BurnInfo = Get-BurnInfo -Path $BurnFile
      $BurnInfo.WritesAppsAndFeaturesEntry | Should -BeFalse
      $BurnInfo.ArpProfile.State | Should -Be 'Hidden'
    }
  }

  It 'accepts explicit -Architecture neutral and projects multi-architecture Authoring slices independently' {
    $BinPath = Join-Path $TestDrive 'multi-arch.exe'
    [IO.File]::WriteAllBytes($BinPath, [byte[]](1, 2, 3, 4))
    Mock Get-WinGetInstallerAnalysis -ModuleName WinGetManifestAuthoring {
      param($Path, $Architecture)
      $Code = if ($Architecture) { "Code.$Architecture" } else { 'Code.Default' }
      [pscustomobject]@{
        DetectedFileType   = [pscustomobject]@{ Type = 'PE' }
        ParserResults      = @([pscustomobject]@{
            Name    = 'Advanced Installer'
            Success = $true
            Result  = [pscustomobject]@{
              Family        = 'Advanced Installer'
              InstallerType = 'exe'
              ArpProfile    = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
                New-InstallerArpEntry -ProductCode $Code -InstallerType 'msi'
              )
            }
          })
        DetectedFamilies   = @([pscustomobject]@{ Family = 'Advanced Installer'; Confidence = 'high'; ParserName = 'Advanced Installer' })
        RoutingHints       = @()
        RejectedCandidates = @()
        PortableEvidence   = $null
        Diagnostics        = @()
        SuggestedNextSteps = @()
      }
    }

    $NeutralSug = Get-WinGetInstallerManifestSuggestion -InstallerUrl 'https://example.test/neutral.exe' -InstallerPath $BinPath -Architecture neutral
    $NeutralSug.Installers[0]['Architecture'] | Should -Be 'neutral'
    $NeutralSug.Installers[0]['ProductCode'] | Should -Be 'Code.neutral'

    $MultiSug = Get-WinGetInstallerManifestSuggestion -InstallerUrl 'https://example.test/multi.exe' -InstallerPath $BinPath -Architecture @('x64', 'arm64')
    $MultiSug.Installers.Count | Should -Be 2
    $MultiSug.Installers[0]['ProductCode'] | Should -Be 'Code.x64'
    $MultiSug.Installers[1]['ProductCode'] | Should -Be 'Code.arm64'
  }

  It 'dispatches an extensionless AppX through the real installed Installer.MSIX descriptor and respects Unsupported probes and malformed SelectedSlice' {
    # Create minimal valid extensionless AppX archive in TestDrive
    $AppxBlob = Join-Path $TestDrive 'extensionless-appx-blob'
    $Zip = [IO.Compression.ZipFile]::Open($AppxBlob, [IO.Compression.ZipArchiveMode]::Create)
    try {
      foreach ($Part in @(
          @{ Name = '[Content_Types].xml'; Text = '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types" />' }
          @{ Name = 'AppxBlockMap.xml'; Text = '<BlockMap xmlns="http://schemas.microsoft.com/appx/2010/blockmap" />' }
          @{ Name = 'AppxSignature.p7x'; Text = 'synthetic-signature-bytes' }
          @{ Name = 'AppxManifest.xml'; Text = @'
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10">
  <Identity Name="Contoso.TestApp" Publisher="CN=Contoso" Version="1.0.0.0" ProcessorArchitecture="x64" />
  <Properties><DisplayName>Contoso Test</DisplayName><PublisherDisplayName>Contoso</PublisherDisplayName></Properties>
  <Dependencies><TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.19041.0" MaxVersionTested="10.0.22621.0" /></Dependencies>
</Package>
'@ }
        )) {
        $Entry = $Zip.CreateEntry($Part.Name)
        $Writer = [IO.StreamWriter]::new($Entry.Open(), [Text.UTF8Encoding]::new($false))
        try { $Writer.Write($Part.Text) } finally { $Writer.Dispose() }
      }
    } finally { $Zip.Dispose() }

    $MsixManifestPath = Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.MSIX\Installer.MSIX.psd1'
    $MsixPlugin = Import-InstallerFamilyPlugin -Path $MsixManifestPath
    $MsixRegistry = New-InstallerFamilyRegistry -Plugin @($MsixPlugin)

    $Hint = New-InstallerSourceHint -Url 'https://example.test/pkg.appx' -FileName 'pkg.appx'
    $Req = New-InstallerInspectionRequest -Path $AppxBlob -SourceHint $Hint -Architecture x64 -Scope user -DeclaredInstallerType appx
    $Env = Invoke-InstallerInspection -Request $Req -Family 'msix' -Registry $MsixRegistry
    Test-InstallerInspectionResult -InputObject $Env | Should -BeTrue
    $Env.SelectedSlice.SelectionSucceeded | Should -BeTrue
    $Env.InstallerType | Should -Be 'appx'
    $Env.Profiles['Arp'].State | Should -Be 'None'

    # Requesting mismatched architecture arm64 against an x64 AppX must fail slice selection instead of certifying arm64
    $ReqArm64 = New-InstallerInspectionRequest -Path $AppxBlob -SourceHint $Hint -Architecture arm64 -Scope user -DeclaredInstallerType appx
    $EnvArm64 = Invoke-InstallerInspection -Request $ReqArm64 -Family 'msix' -Registry $MsixRegistry
    $EnvArm64.SelectedSlice.SelectionSucceeded | Should -BeFalse
    $EnvArm64.SelectedSlice.Reason | Should -Match 'arm64'

    # Unsupported probe must NOT become SelectionSucceeded=$true even when its Context is already a valid v1 envelope
    $FakeValidEnv = New-InstallerInspectionResult -Family 'TestUnsup' -Confidence 'high' -SelectedSlice (New-InstallerSelectedSlice -SelectionSucceeded $true)
    $UnsupPlugin = [pscustomobject]@{
      PSTypeName = 'Dumplings.Installer.FamilyPlugin'
      Id         = 'test-unsup'
      Family     = 'TestUnsup'
      Aliases    = @('unsup')
      Priority   = 100
      Supports   = @('Inspect')
      Probe      = { param($File, $Options) [pscustomobject]@{ Applicability = 'match'; Role = 'outer'; Unsupported = $true; Context = $FakeValidEnv } }.GetNewClosure()
      Operations = @{ Inspect = { throw 'must not run' } }
    }
    $UnsupReg = New-InstallerFamilyRegistry -Plugin @($UnsupPlugin)
    $UnsupEnv = Invoke-InstallerInspection -Request (New-InstallerInspectionRequest -Path $AppxBlob) -Family 'test-unsup' -Registry $UnsupReg
    $UnsupEnv.SelectedSlice.SelectionSucceeded | Should -BeFalse
    $UnsupEnv.Confidence | Should -Be 'low'

    # Malformed SelectedSlice fails Test-InstallerInspectionResult AND blocks any child profile in Get-WinGetArpProfileFromInspection
    $BadSlice1 = [pscustomobject]@{ ContractVersion = 1; Family = 'X'; Confidence = 'high'; SelectedSlice = [pscustomobject]@{}; Profiles = [ordered]@{} }
    $BadSlice2 = [pscustomobject]@{ ContractVersion = 1; Family = 'X'; Confidence = 'high'; SelectedSlice = [pscustomobject]@{ SelectionSucceeded = 'false' }; Profiles = [ordered]@{} }
    Test-InstallerInspectionResult -InputObject $BadSlice1 | Should -BeFalse
    Test-InstallerInspectionResult -InputObject $BadSlice2 | Should -BeFalse
    $ChildProf = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode 'Child.Key' -InstallerType 'msi'))
    $BlockedByMalformed = Get-WinGetArpProfileFromInspection -InputObject @($ChildProf, $BadSlice2) -ParserName 'Wrapper'
    $BlockedByMalformed.Status | Should -Be 'SelectionFailed'
    $BlockedByMalformed.Profile | Should -BeNullOrEmpty

    # Untyped outer object with explicit null SelectedSlice/Profiles members must ALSO block child profile
    $NullMembersEnvelope = [pscustomobject]@{ ContractVersion = 1; SelectedSlice = $null; Profiles = $null }
    $BlockedByNullEnvelope = Get-WinGetArpProfileFromInspection -InputObject @($ChildProf, $NullMembersEnvelope) -ParserName 'Wrapper'
    $BlockedByNullEnvelope.Status | Should -Be 'SelectionFailed'
    $BlockedByNullEnvelope.Profile | Should -BeNullOrEmpty

    # Canonical envelope returning x64 slice OR flat result listing arm64 in UnsupportedArchitectures both fail arm64 selection
    $X64EnvPlugin = [pscustomobject]@{
      PSTypeName = 'Dumplings.Installer.FamilyPlugin'
      Id         = 'test-x64-env'
      Family     = 'TestX64Env'
      Aliases    = @('x64env')
      Priority   = 100
      Supports   = @('Inspect')
      Probe      = { param($File, $Options) [pscustomobject]@{ Applicability = 'match'; Role = 'outer' } }
      Operations = @{ Inspect = { param($File, $Options) New-InstallerInspectionResult -Family 'TestX64Env' -Confidence 'high' -SelectedSlice (New-InstallerSelectedSlice -SelectionSucceeded $true -Architecture 'x64') } }
    }
    $UnsupArchPlugin = [pscustomobject]@{
      PSTypeName = 'Dumplings.Installer.FamilyPlugin'
      Id         = 'test-unsup-arch'
      Family     = 'TestUnsupArch'
      Aliases    = @('unsuparch')
      Priority   = 100
      Supports   = @('Inspect')
      Probe      = { param($File, $Options) [pscustomobject]@{ Applicability = 'match'; Role = 'outer' } }
      Operations = @{ Inspect = { param($File, $Options) [pscustomobject]@{ InstallerType = 'inno'; UnsupportedArchitectures = @('arm64'); ArpProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode 'X' -InstallerType 'inno')) } } }
    }
    $RecVsListPlugin = [pscustomobject]@{
      PSTypeName = 'Dumplings.Installer.FamilyPlugin'
      Id         = 'test-rec-vs-list'
      Family     = 'TestRecVsList'
      Aliases    = @('recvslist')
      Priority   = 100
      Supports   = @('Inspect')
      Probe      = { param($File, $Options) [pscustomobject]@{ Applicability = 'match'; Role = 'outer' } }
      Operations = @{ Inspect = { param($File, $Options) [pscustomobject]@{ InstallerType = 'exe'; RecommendedWinGetArchitecture = 'arm64'; SupportedArchitectures = @('x64'); ArpProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode 'X' -InstallerType 'exe')) } } }
    }
    $MinimalEnvPlugin = [pscustomobject]@{
      PSTypeName = 'Dumplings.Installer.FamilyPlugin'
      Id         = 'test-min-env'
      Family     = 'TestMinEnv'
      Aliases    = @('minenv')
      Priority   = 100
      Supports   = @('Inspect')
      Probe      = { param($File, $Options) [pscustomobject]@{ Applicability = 'match'; Role = 'outer' } }
      Operations = @{ Inspect = { param($File, $Options) [pscustomobject]@{ ContractVersion = 1; Family = 'TestMinEnv'; Confidence = 'high'; SelectedSlice = @{ SelectionSucceeded = $true; Architecture = 'x64' }; Profiles = [ordered]@{} } } }
    }
    $ArchReg = New-InstallerFamilyRegistry -Plugin @($X64EnvPlugin, $UnsupArchPlugin, $RecVsListPlugin, $MinimalEnvPlugin)
    $ArmReq = New-InstallerInspectionRequest -Path $AppxBlob -Architecture arm64
    (Invoke-InstallerInspection -Request $ArmReq -Family 'test-x64-env' -Registry $ArchReg).SelectedSlice.SelectionSucceeded | Should -BeFalse
    (Invoke-InstallerInspection -Request $ArmReq -Family 'test-unsup-arch' -Registry $ArchReg).SelectedSlice.SelectionSucceeded | Should -BeFalse
    (Invoke-InstallerInspection -Request $ArmReq -Family 'test-rec-vs-list' -Registry $ArchReg).SelectedSlice.SelectionSucceeded | Should -BeFalse
    (Invoke-InstallerInspection -Request $ArmReq -Family 'test-min-env' -Registry $ArchReg).SelectedSlice.SelectionSucceeded | Should -BeFalse
  }

  It 'reconciles MultiVariant DisplayVersionSource provenance regardless of row order and gates Suggestion confidence + Inno variants' {
    $OldNoVer = [ordered]@{ ProductCode = '{OLD}'; InstallerType = 'exe' }

    # PEFallback first, Arp second -> Arp provenance wins -> retains DisplayVersion + emits Mismatch Warning
    $OrderA = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
      New-InstallerArpEntry -ProductCode '{SAME}' -DisplayVersion '2.0.0' -DisplayVersionSource 'PEFallback' -InstallerType 'msi' -VariantKey 'v1'
      New-InstallerArpEntry -ProductCode '{SAME}' -DisplayVersion '2.0.0' -DisplayVersionSource 'Arp' -InstallerType 'msi' -VariantKey 'v2'
    )
    $ResA = Resolve-WinGetManifestArpProjection -ArpProfile $OrderA -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0.0' -OldInstaller $OldNoVer -ParserName 'Advanced Installer'
    $ResA.Outcome | Should -Be 'Replace'
    $ResA.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '2.0.0'
    $ResA.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.DisplayVersion.Mismatch'

    # Arp first, PEFallback second -> Arp provenance still wins
    $OrderB = New-InstallerArpProfile -State Present -IdentityMode MultiVariant -Entries @(
      New-InstallerArpEntry -ProductCode '{SAME}' -DisplayVersion '2.0.0' -DisplayVersionSource 'Arp' -InstallerType 'msi' -VariantKey 'v1'
      New-InstallerArpEntry -ProductCode '{SAME}' -DisplayVersion '2.0.0' -DisplayVersionSource 'PEFallback' -InstallerType 'msi' -VariantKey 'v2'
    )
    $ResB = Resolve-WinGetManifestArpProjection -ArpProfile $OrderB -EffectiveInstallerType 'exe' -Mode Update -PackageVersion '1.0.0' -OldInstaller $OldNoVer -ParserName 'Advanced Installer'
    $ResB.AppsAndFeaturesEntries[0].DisplayVersion | Should -Be '2.0.0'
    $ResB.Diagnostics.Id | Should -Contain 'WinGetArpPipeline.DisplayVersion.Mismatch'

    # Get-WinGetParserResultSuggestion respects medium confidence and does not resurrect Inno ScopeProductCodes without valid ARP ownership
    InModuleScope WinGetAnalysis {
      $MedRes = [pscustomobject]@{
        Family        = 'DeployMaster'
        InstallerType = 'exe'
        Confidence    = 'medium'
        ArpProfile    = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @((New-InstallerArpEntry -ProductCode 'Should.Not.Emit' -InstallerType 'exe'))
      }
      $MedSug = Get-WinGetParserResultSuggestion -Result $MedRes
      $MedSug.ManifestFields.PSObject.Properties['ProductCode'] | Should -BeNullOrEmpty

      $InnoMissingContract = [pscustomobject]@{
        Family        = 'Inno Setup'
        InstallerType = 'inno'
        Metadata      = [pscustomobject]@{
          SupportsDualScope = $true
          SupportedScopes   = @('user', 'machine')
          ScopeProductCodes = [pscustomobject]@{ user = 'User_is1'; machine = 'Machine_is1' }
          InstallLocations  = [pscustomobject]@{ user = '%LocalAppData%\App'; machine = '%ProgramFiles%\App' }
        }
      }
      $InnoSug = Get-WinGetParserResultSuggestion -Result $InnoMissingContract
      foreach ($Var in @($InnoSug.ManifestVariants)) {
        $Var.ManifestFields.PSObject.Properties['ProductCode'] | Should -BeNullOrEmpty
      }
    }
  }

  It 'strips UpgradeCode for visible EXE ARP entries while retaining UpgradeCode updates for native MSI ARP' {
    # Custom EXE ARP from hidden MSI: even if the old manifest authored 1 or 2 UpgradeCodes, strip UpgradeCode cleanly without warnings
    $ExeArpProfile = New-InstallerArpProfile -State Present -IdentityMode Single -Entries @(
      New-InstallerArpEntry -ProductCode 'observIQ Distro for OpenTelemetry Collector' -NativeProductCode '{92D2A0A3-ECCE-4911-A777-DA6C50E7721A}' -DisplayName 'observIQ Distro for OpenTelemetry Collector' -DisplayVersion '1.115.0' -Publisher 'observIQ, Inc.' -InstallerType 'exe'
    )
    $OldTwoUpgrades = [ordered]@{
      InstallerType          = 'wix'
      ProductCode            = '{OLD-MSI}'
      AppsAndFeaturesEntries = @(
        [ordered]@{ UpgradeCode = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'; InstallerType = 'exe' }
        [ordered]@{ UpgradeCode = '{22222222-2222-4222-8222-222222222222}'; InstallerType = 'exe' }
      )
    }
    $ExeProj = Resolve-WinGetManifestArpProjection -ArpProfile $ExeArpProfile -EffectiveInstallerType 'wix' -Mode Update -PackageVersion 'v1.115.0' -OldInstaller $OldTwoUpgrades -ParserName 'Windows Installer'
    $ExeProj.Outcome | Should -Be 'Replace'
    $ExeProj.ProductCode | Should -Be 'observIQ Distro for OpenTelemetry Collector'
    $ExeProj.AppsAndFeaturesEntries.Count | Should -Be 1
    $ExeProj.AppsAndFeaturesEntries[0].InstallerType | Should -Be 'exe'
    $ExeProj.AppsAndFeaturesEntries[0].Contains('UpgradeCode') | Should -BeFalse
    @($ExeProj.Diagnostics | Where-Object { $_.Id -like '*UpgradeCode*' }) | Should -BeNullOrEmpty

    # MSIAnalysis emits ArpProfile.Entries[0].UpgradeCode = $null when hiding native MSI for a custom EXE ARP key
    $CustomExeSnap = [pscustomobject]@{
      Tables                               = @('Property', 'Registry', 'Component')
      Properties                           = [ordered]@{ ProductCode = '{11111111-1111-4111-8111-111111111111}'; UpgradeCode = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'; ProductName = 'Custom App'; ProductVersion = '1.0.0'; Manufacturer = 'Vendor'; ALLUSERS = '1'; ARPSYSTEMCOMPONENT = '1' }
      RegistryRows                         = @(
        [pscustomobject]@{ Root = '2'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Custom App'; Name = 'DisplayName'; Value = 'Custom App'; Component = 'C1' }
        [pscustomobject]@{ Root = '2'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Custom App'; Name = 'UninstallString'; Value = 'msiexec /x {11111111-1111-4111-8111-111111111111}'; Component = 'C1' }
      )
      ComponentRows                        = @([pscustomobject]@{ Component = 'C1'; Directory = 'INSTALLDIR'; KeyPath = ''; Condition = ''; Attributes = 256 })
      CustomActionRows                     = @()
      SequenceRows                         = @()
      DirectoryRows                        = @()
      LaunchConditionRows                  = @()
      ExtensionRows                        = @()
      ProgIdRows                           = @()
      VerbRows                             = @()
      MimeRows                             = @()
      BinaryNames                          = @()
      InstallShieldPrerequisiteRows        = @()
      InstallShieldFeaturePrerequisiteRows = @()
      SummaryInfo                          = [pscustomobject]@{ Template = 'x64;1033'; WordCount = 2; CreatingApp = 'WiX Toolset'; Comments = '' }
    }
    $CustomExeInfo = Get-MsiInspectionFromStaticSnapshot -StaticTableInfo $CustomExeSnap -InspectScript { $null } -InspectChromium { $null }
    $CustomExeInfo.UpgradeCode | Should -Be '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
    $CustomExeInfo.ArpProfile.Entries[0].InstallerType | Should -Be 'exe'
    $CustomExeInfo.ArpProfile.Entries[0].UpgradeCode | Should -BeNullOrEmpty

    # Native visible MSI ARP still populates ArpProfile.Entries[0].UpgradeCode
    $NativeMsiSnap = [pscustomobject]@{
      Tables                               = @('Property')
      Properties                           = [ordered]@{ ProductCode = '{11111111-1111-4111-8111-111111111111}'; UpgradeCode = '{D67CCA1A-6708-4096-8BDE-5069739FB861}'; ProductName = 'Native App'; ProductVersion = '1.0.0'; Manufacturer = 'Vendor'; ALLUSERS = '1' }
      RegistryRows                         = @()
      ComponentRows                        = @()
      CustomActionRows                     = @()
      SequenceRows                         = @()
      DirectoryRows                        = @()
      LaunchConditionRows                  = @()
      ExtensionRows                        = @()
      ProgIdRows                           = @()
      VerbRows                             = @()
      MimeRows                             = @()
      BinaryNames                          = @()
      InstallShieldPrerequisiteRows        = @()
      InstallShieldFeaturePrerequisiteRows = @()
      SummaryInfo                          = [pscustomobject]@{ Template = 'x64;1033'; WordCount = 2; CreatingApp = 'WiX Toolset'; Comments = '' }
    }
    $NativeMsiInfo = Get-MsiInspectionFromStaticSnapshot -StaticTableInfo $NativeMsiSnap -InspectScript { $null } -InspectChromium { $null }
    $NativeMsiInfo.ArpProfile.Entries[0].InstallerType | Should -Be 'wix'
    $NativeMsiInfo.ArpProfile.Entries[0].UpgradeCode | Should -Be '{D67CCA1A-6708-4096-8BDE-5069739FB861}'
  }
}
