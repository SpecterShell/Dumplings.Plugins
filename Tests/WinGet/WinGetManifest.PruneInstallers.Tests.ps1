# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '../Support/WinGetManifestTestSetup.ps1')

Describe 'Opt-in unmatched baseline installer pruning' -Tag Unit, Offline {
  BeforeAll {
    $Plugins = Join-Path $PSScriptRoot '../../Plugins'
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin WinGet.Manifest
    Import-Module "$Plugins/WinGet.Publication/Libraries/WinGetPublicationManifest.psm1" -Force -ErrorAction Stop
  }

  BeforeEach {
    $Script:ExePath = Join-Path $TestDrive 'installer.exe'
    [IO.File]::WriteAllBytes($Script:ExePath, [byte[]](1, 2, 3, 4))
    $Script:ExeSha = (Get-FileHash -LiteralPath $Script:ExePath -Algorithm SHA256).Hash
    $Script:MsiPath = Join-Path $TestDrive 'installer.msi'
    [IO.File]::WriteAllBytes($Script:MsiPath, [byte[]](5, 6, 7, 8))
    $Script:MsiSha = (Get-FileHash -LiteralPath $Script:MsiPath -Algorithm SHA256).Hash

    $Script:ExeUrl = 'https://example.test/releases/app-x64.exe'
    $Script:MsiX64Url = 'https://example.test/releases/app-x64.msi'
    $Script:MsiX86Url = 'https://example.test/releases/app-ia32.msi'
    $Script:InstallerFiles = @{
      $Script:ExeUrl    = $Script:ExePath
      $Script:MsiX64Url = $Script:MsiPath
    }
    $Script:Logs = [Collections.Generic.List[object]]::new()
    $Script:Logger = { param($Message, $Level) $Script:Logs.Add([pscustomobject]@{ Message = $Message; Level = $Level }) }
    $Script:DownloadCalls = [Collections.Generic.List[string]]::new()
    $Script:Downloader = {
      param($Uri, $DestinationPath)
      $Script:DownloadCalls.Add([string]$Uri)
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]](9, 9, 9))
      [pscustomobject]@{ DestinationPath = $DestinationPath; HttpStatusCode = 200; IsComplete = $true }
    }
    $Script:NoHeaderServices = @{
      'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $Script:Downloader }
      'Network.Web'     = @{ 'Get-WebResponseHeader' = { param($Uri) $null } }
    }
  }

  It 'keeps default update mode fail-closed when an old installer has no matching candidate' {
    $OldInstallers = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'user'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64 }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/old.msi'; InstallerSha256 = 'B' * 64 }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Contoso.DefaultFail' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers $OldInstallers -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Contoso'; Publisher = 'Contoso'; License = 'MIT'; ShortDescription = 'Test' })
    $Entries = @([ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = $Script:ExeUrl; InstallerSha256 = $Script:ExeSha; ReleaseDate = '2026-12-21' })

    { Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $Entries -InstallerFiles $Script:InstallerFiles -SkipInstallerAnalysis -Services $Script:NoHeaderServices -Logger $Script:Logger } | Should -Throw '*No matching installer entry for `[, x64, wix, , machine`]*'
  }

  It 'prunes dropped x86 wix installer in Serverdata-shaped manifest while preserving all 4 nullsoft entries and x64 wix' {
    $OldInstallers = @(
      [ordered]@{ Architecture = 'x86'; InstallerType = 'nullsoft'; Scope = 'user'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64; InstallerSwitches = [ordered]@{ Upgrade = '--updated'; Custom = '/currentuser' }; ProductCode = 'pc-exe' }
      [ordered]@{ Architecture = 'x86'; InstallerType = 'nullsoft'; Scope = 'machine'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64; InstallerSwitches = [ordered]@{ Upgrade = '--updated'; Custom = '/allusers' }; ProductCode = 'pc-exe' }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'user'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64; InstallerSwitches = [ordered]@{ Upgrade = '--updated'; Custom = '/currentuser' }; ProductCode = 'pc-exe' }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'machine'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64; InstallerSwitches = [ordered]@{ Upgrade = '--updated'; Custom = '/allusers' }; ProductCode = 'pc-exe' }
      [ordered]@{ Architecture = 'x86'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = $Script:MsiX86Url; InstallerSha256 = 'B' * 64; InstallerSwitches = [ordered]@{ InstallLocation = 'APPLICATIONFOLDER="<INSTALLPATH>"' }; ProductCode = '{11111111-1111-1111-1111-111111111111}'; AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{8093CACB-1F7C-41E2-8BCE-45F01EB98EC5}' }) }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/old-x64.msi'; InstallerSha256 = 'C' * 64; InstallerSwitches = [ordered]@{ InstallLocation = 'APPLICATIONFOLDER="<INSTALLPATH>"' }; ProductCode = '{22222222-2222-2222-2222-222222222222}'; AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{8093CACB-1F7C-41E2-8BCE-45F01EB98EC5}' }) }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Serverdata.ElevateTeamsDesktopPlugin' -PackageVersion '1.0.401' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers $OldInstallers -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Elevate'; Publisher = 'Serverdata'; License = 'Proprietary'; ShortDescription = 'Plugin' })
    $Entries = @(
      [ordered]@{ InstallerType = 'nullsoft'; InstallerUrl = $Script:ExeUrl; InstallerSha256 = $Script:ExeSha; ReleaseDate = '2026-12-21' }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $Script:MsiX64Url; InstallerSha256 = $Script:MsiSha; ReleaseDate = '2026-12-21' }
    )

    $Updated = Update-WinGetManifest -Manifest $Manifest -PackageVersion '1.1.8' -InstallerEntries $Entries -InstallerFiles $Script:InstallerFiles -PruneUnmatchedInstallers -SkipInstallerAnalysis -Services $Script:NoHeaderServices -Logger $Script:Logger

    $Updated.Installers.Count | Should -Be 5
    @($Updated.Installers | Where-Object { $_.Architecture -ceq 'x86' -and $_.InstallerType -ceq 'wix' }).Count | Should -Be 0
    $Nullsoft = @($Updated.Installers | Where-Object { $_.InstallerType -ceq 'nullsoft' })
    $Nullsoft.Count | Should -Be 4
    ($Nullsoft | Where-Object { $_.Architecture -ceq 'x86' -and $_.Scope -ceq 'user' }).InstallerSwitches.Custom | Should -BeExactly '/currentuser'
    ($Nullsoft | Where-Object { $_.Architecture -ceq 'x64' -and $_.Scope -ceq 'machine' }).InstallerSwitches.Custom | Should -BeExactly '/allusers'
    $Wix64 = @($Updated.Installers | Where-Object { $_.InstallerType -ceq 'wix' })
    $Wix64.Count | Should -Be 1
    $Wix64[0].Architecture | Should -BeExactly 'x64'
    $Wix64[0].InstallerSwitches.InstallLocation | Should -BeExactly 'APPLICATIONFOLDER="<INSTALLPATH>"'
    $Wix64[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly '{8093CACB-1F7C-41E2-8BCE-45F01EB98EC5}'

    $Warnings = @($Script:Logs | Where-Object { $_.Level -ceq 'Warning' })
    $Warnings.Count | Should -Be 1
    $Warnings[0].Message | Should -BeLike '*Removing unmatched old installer `[, x86, wix, , machine`]*'
    $VerboseLogs = @($Script:Logs | Where-Object { $_.Level -ceq 'Verbose' -and $_.Message -like '*Updating installer*' })
    $VerboseLogs.Count | Should -Be 5
    $VerboseLogs[0].Message | Should -Match '^\[Installer #1/5\] '
    $VerboseLogs[4].Message | Should -Match '^\[Installer #5/5\] '
  }

  It 'prunes dropped x64 wix in Emdash-shaped manifest and preserves post-optimization switches, ElevationRequirement, and DefaultInstallLocation' {
    $OldInstallers = @(
      [ordered]@{
        Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'user'
        InstallerUrl = 'https://example.test/old-emdash.exe'; InstallerSha256 = 'A' * 64
        InstallerSwitches = [ordered]@{ Custom = '/currentuser' }
        ProductCode = '08411f99-9cb4-5850-8e23-4ddce9cac7dd'
        InstallationMetadata = [ordered]@{ DefaultInstallLocation = '%LocalAppData%\Programs\Emdash' }
      }
      [ordered]@{
        Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'machine'
        InstallerUrl = 'https://example.test/old-emdash.exe'; InstallerSha256 = 'A' * 64
        InstallerSwitches = [ordered]@{ Custom = '/allusers' }
        ProductCode = '08411f99-9cb4-5850-8e23-4ddce9cac7dd'
        ElevationRequirement = 'elevatesSelf'
        InstallationMetadata = [ordered]@{ DefaultInstallLocation = '%ProgramFiles%\Emdash' }
      }
      [ordered]@{
        Architecture = 'x64'; InstallerType = 'wix'; Scope = 'machine'
        InstallerUrl = 'https://example.test/old-emdash.msi'; InstallerSha256 = 'B' * 64
        InstallerSwitches = [ordered]@{ InstallLocation = 'APPLICATIONFOLDER="<INSTALLPATH>"' }
        ProductCode = '{948653CD-DBA9-4224-9190-C8C05A8A214B}'
        AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{451DC545-2793-59BD-9D0E-EE5BF5D4CA4C}' })
      }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'GeneralAction.Emdash' -PackageVersion '1.2.20' -ManifestVersion '1.12.0' -InstallerDefaults ([ordered]@{}) -Installers $OldInstallers -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Emdash'; Publisher = 'GeneralAction'; License = 'MIT'; ShortDescription = 'Emdash' })
    $Entries = @([ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = $Script:ExeUrl; InstallerSha256 = $Script:ExeSha; ReleaseDate = '2026-12-21' })

    $Updated = Update-WinGetManifest -Manifest $Manifest -PackageVersion '1.2.21' -ManifestVersion '1.12.0' -InstallerEntries $Entries -InstallerFiles $Script:InstallerFiles -PruneUnmatchedInstallers -SkipInstallerAnalysis -Services $Script:NoHeaderServices -Logger $Script:Logger

    $Updated.Installers.Count | Should -Be 2
    $UserEntry = $Updated.Installers | Where-Object { $_.Scope -ceq 'user' }
    $MachineEntry = $Updated.Installers | Where-Object { $_.Scope -ceq 'machine' }
    $UserEntry.InstallerSwitches.Custom | Should -BeExactly '/currentuser'
    $UserEntry.InstallationMetadata.DefaultInstallLocation | Should -BeExactly '%LocalAppData%\Programs\Emdash'
    $UserEntry.Contains('ElevationRequirement') | Should -BeFalse
    $MachineEntry.InstallerSwitches.Custom | Should -BeExactly '/allusers'
    $MachineEntry.ElevationRequirement | Should -BeExactly 'elevatesSelf'
    $MachineEntry.InstallationMetadata.DefaultInstallLocation | Should -BeExactly '%ProgramFiles%\Emdash'
    $Validation = Get-WinGetManifestValidationResult -Manifest $Updated
    $Validation.IsValid | Should -BeTrue -Because ($Validation.Errors.Message -join '; ')
  }

  It 'enforces Guardrails 1 and 2 before downloading any installer' {
    $OldInstallers = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'user'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64 }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/old.msi'; InstallerSha256 = 'B' * 64 }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Contoso.Guards' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers $OldInstallers -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Guards'; Publisher = 'Contoso'; License = 'MIT'; ShortDescription = 'Test' })

    # Guardrail 1: zero old installers matched -> throw with 0 downloads
    $ZeroEntries = @([ordered]@{ Architecture = 'arm64'; InstallerType = 'inno'; InstallerUrl = 'https://example.test/new-arm64.exe' })
    { Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $ZeroEntries -PruneUnmatchedInstallers -SkipInstallerAnalysis -Services $Script:NoHeaderServices -Logger $Script:Logger } | Should -Throw '*refusing to produce an empty installer set*'
    $Script:DownloadCalls.Count | Should -Be 0

    # Guardrail 2: typo candidate ('msi' instead of 'wix') matches 0 old installers -> throw with 0 downloads
    $TypoEntries = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = 'https://example.test/new-x64.exe' }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'msi'; InstallerUrl = 'https://example.test/new-x64.msi' }
    )
    { Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $TypoEntries -PruneUnmatchedInstallers -SkipInstallerAnalysis -Services $Script:NoHeaderServices -Logger $Script:Logger } | Should -Throw '*Candidate installer entry #2*did not match any existing installer*'
    $Script:DownloadCalls.Count | Should -Be 0

    # Guardrail 2: re-added wix when baseline only has nullsoft -> throw with 0 downloads
    $NullsoftOnlyManifest = New-WinGetManifestModel -PackageIdentifier 'Contoso.Guards' -PackageVersion '1.2.21' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($OldInstallers[0]) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Guards'; Publisher = 'Contoso'; License = 'MIT'; ShortDescription = 'Test' })
    $ReaddedEntries = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = 'https://example.test/new-x64.exe' }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = 'https://example.test/new-x64.msi' }
    )
    { Update-WinGetManifest -Manifest $NullsoftOnlyManifest -PackageVersion '1.2.22' -InstallerEntries $ReaddedEntries -PruneUnmatchedInstallers -SkipInstallerAnalysis -Services $Script:NoHeaderServices -Logger $Script:Logger } | Should -Throw '*Candidate installer entry #2*did not match any existing installer*'
    $Script:DownloadCalls.Count | Should -Be 0
  }

  It 'allows fallback + specific override candidate entries and evaluates scriptblock Query once per old installer' {
    $Script:QueryCalls = 0
    $OldInstallers = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'user'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64 }
      [ordered]@{ Architecture = 'x86'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/old.msi'; InstallerSha256 = 'B' * 64 }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Contoso.Layered' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers $OldInstallers -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Layered'; Publisher = 'Contoso'; License = 'MIT'; ShortDescription = 'Test' })
    $Entries = @(
      [ordered]@{ InstallerType = 'nullsoft'; InstallerUrl = 'https://example.test/fallback.exe'; InstallerSha256 = $Script:ExeSha; ReleaseDate = '2026-12-21' }
      [ordered]@{ Query = { $Script:QueryCalls++; $Old = @($input)[0]; $Old.Architecture -ceq 'x64' -and $Old.InstallerType -ceq 'nullsoft' }; InstallerUrl = $Script:ExeUrl; InstallerSha256 = $Script:ExeSha; ReleaseDate = '2026-12-21' }
    )

    $Updated = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $Entries -InstallerFiles $Script:InstallerFiles -PruneUnmatchedInstallers -SkipInstallerAnalysis -Services $Script:NoHeaderServices -Logger $Script:Logger
    $Updated.Installers.Count | Should -Be 1
    $Updated.Installers[0].InstallerUrl | Should -BeExactly $Script:ExeUrl
    $Script:QueryCalls | Should -Be 2
  }

  It 'separates baseline prior-observation index from compact output index when middle installer is pruned' {
    $Url1 = 'https://example.test/v2/first.msi'
    $Url3 = 'https://example.test/v2/third.msi'
    $Path1 = Join-Path $TestDrive 'first.msi'
    $Path3 = Join-Path $TestDrive 'third.msi'
    [IO.File]::WriteAllBytes($Path1, [byte[]](10, 11, 12))
    [IO.File]::WriteAllBytes($Path3, [byte[]](30, 31, 32))
    $Sha1 = (Get-FileHash -LiteralPath $Path1 -Algorithm SHA256).Hash
    $Sha3 = (Get-FileHash -LiteralPath $Path3 -Algorithm SHA256).Hash

    $OldInstallers = @(
      [ordered]@{ Architecture = 'x86'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/v1/first.msi'; InstallerSha256 = '1' * 64; ProductCode = '{11111111-1111-1111-1111-111111111111}' }
      [ordered]@{ Architecture = 'arm64'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/v1/second.msi'; InstallerSha256 = '2' * 64; ProductCode = '{22222222-2222-2222-2222-222222222222}' }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/v1/third.msi'; InstallerSha256 = '3' * 64; ProductCode = '{33333333-3333-3333-3333-333333333333}' }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Contoso.PartialPrune' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers $OldInstallers -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'PartialPrune'; Publisher = 'Contoso'; License = 'MIT'; ShortDescription = 'Test' })
    $Entries = @(
      [ordered]@{ Architecture = 'x86'; InstallerType = 'wix'; InstallerUrl = $Url1; InstallerSha256 = $Sha1; ReleaseDate = '2026-12-21' }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = $Url3; InstallerSha256 = $Sha3; ReleaseDate = '2026-12-21' }
    )

    $Obs1 = [pscustomobject]@{ InstallerIndex = 1; Tag = 'obs-1'; Status = 'Complete'; Reason = $null; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = [ordered]@{ ProductCode = '{AAAAAAAA-1111-1111-1111-111111111111}' }; AvailableFields = [string[]]@('ProductCode') }
    $Obs2 = [pscustomobject]@{ InstallerIndex = 2; Tag = 'obs-2-pruned'; Status = 'Complete'; Reason = $null; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = [ordered]@{ ProductCode = '{BBBBBBBB-2222-2222-2222-222222222222}' }; AvailableFields = [string[]]@('ProductCode') }
    $Obs3 = [pscustomobject]@{ InstallerIndex = 3; Tag = 'obs-3'; Status = 'Complete'; Reason = $null; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = [ordered]@{ ProductCode = '{CCCCCCCC-3333-3333-3333-333333333333}' }; AvailableFields = [string[]]@('ProductCode') }

    $BoundTags = [Collections.Generic.List[string]]::new()
    $Evidence = [Collections.Generic.List[object]]::new()
    $PartialSvc = @{
      InspectPartial = { throw 'Should bind prior observation rather than re-inspecting.' }
      BindArtifact   = {
        param($Observation, $Installer, $Path, $ExpectedSha256, $TransferEvidence)
        $BoundTags.Add([string]$Observation.Tag)
        [pscustomobject]@{
          Status            = 'Bound'
          Bound             = $true
          EvidenceOnly      = $false
          WholeFileVerified = $true
          ArtifactSha256    = $ExpectedSha256
          AvailableFields   = $Observation.AvailableFields
          Metadata          = $Observation.Metadata
          Reason            = $null
          Observation       = $Observation
        }
      }.GetNewClosure()
    }
    $Services = @{
      'WinGet.Update.Partial' = $PartialSvc
      'Network.Web'           = @{ 'Get-WebResponseHeader' = { param($Uri) $null } }
    }
    Mock Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate {}

    $Updated = Update-WinGetManifest `
      -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $Entries `
      -InstallerFiles @{ $Url1 = $Path1; $Url3 = $Path3 } `
      -InstallerAcquisitionPolicy 'CachedOnly' -InstallerAnalysisMode 'Partial' `
      -PartialObservations @($Obs1, $Obs2, $Obs3) -InstallerAnalysisEvidence $Evidence `
      -PruneUnmatchedInstallers -Services $Services -Logger $Script:Logger

    $Updated.Installers.Count | Should -Be 2
    $BoundTags | Should -Be @('obs-1', 'obs-3')
    $Updated.Installers[0].ProductCode | Should -BeExactly '{AAAAAAAA-1111-1111-1111-111111111111}'
    $Updated.Installers[1].ProductCode | Should -BeExactly '{CCCCCCCC-3333-3333-3333-333333333333}'
    $Evidence.Count | Should -Be 2
    $Evidence[0].InstallerIndex | Should -Be 1
    $Evidence[1].InstallerIndex | Should -Be 2
  }

  It 'still throws when an enforced installer verification URL belongs only to a superseded or unconsumed entry' {
    $OldInstallers = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'user'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64 }
      [ordered]@{ Architecture = 'x86'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/old.msi'; InstallerSha256 = 'B' * 64 }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Contoso.VerPrune' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers $OldInstallers -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'VerPrune'; Publisher = 'Contoso'; License = 'MIT'; ShortDescription = 'Test' })
    $Entries = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = $Script:ExeUrl; InstallerSha256 = $Script:ExeSha; ReleaseDate = '2026-12-21' }
    )
    $Verifications = [ordered]@{
      $Script:ExeUrl    = [ordered]@{ ExpectedHash = $Script:ExeSha; Mode = 'Enforce' }
      $Script:MsiX86Url = [ordered]@{ ExpectedHash = $Script:MsiSha; Mode = 'Enforce' }
    }

    { Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $Entries -InstallerFiles $Script:InstallerFiles -InstallerVerifications $Verifications -PruneUnmatchedInstallers -SkipInstallerAnalysis -Services $Script:NoHeaderServices -Logger $Script:Logger } | Should -Throw '*Enforced installer verification registration*was never verified*'
  }

  It 'enforces mutual exclusion and strict boolean validation across Update-WinGetManifest and New-WinGetPublicationManifest' {
    $OldInstallers = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; Scope = 'user'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64 }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'wix'; Scope = 'machine'; InstallerUrl = 'https://example.test/old.msi'; InstallerSha256 = 'B' * 64 }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Contoso.PubPrune' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers $OldInstallers -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'PubPrune'; Publisher = 'Contoso'; License = 'MIT'; ShortDescription = 'Test' })
    $Entries = @([ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = $Script:ExeUrl; InstallerSha256 = $Script:ExeSha; ReleaseDate = '2026-12-21' })

    { Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $Entries -ReplaceInstallers -PruneUnmatchedInstallers -SkipInstallerAnalysis } | Should -Throw '*ReplaceInstallers and PruneUnmatchedInstallers cannot both be enabled*'

    $BadBoolTask = [pscustomobject]@{
      Name = 'Contoso.PubPrune'; Config = [ordered]@{ WinGetIdentifier = 'Contoso.PubPrune'; WinGetPruneUnmatchedInstallers = 'true'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      CurrentState = [ordered]@{ Version = '2.0.0'; Installer = $Entries; Locale = @() }; InstallerFiles = $Script:InstallerFiles; Services = $Script:NoHeaderServices
    }
    { New-WinGetPublicationManifest -Task $BadBoolTask -Manifest $Manifest -SkipInstallerAnalysis } | Should -Throw '*WinGetPruneUnmatchedInstallers must be a boolean*'

    $ConflictTask = [pscustomobject]@{
      Name = 'Contoso.PubPrune'; Config = [ordered]@{ WinGetIdentifier = 'Contoso.PubPrune'; WinGetReplaceMode = $true; WinGetPruneUnmatchedInstallers = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      CurrentState = [ordered]@{ Version = '2.0.0'; Installer = $Entries; Locale = @() }; InstallerFiles = $Script:InstallerFiles; Services = $Script:NoHeaderServices
    }
    { New-WinGetPublicationManifest -Task $ConflictTask -Manifest $Manifest -SkipInstallerAnalysis } | Should -Throw '*WinGetReplaceMode and WinGetPruneUnmatchedInstallers cannot both be enabled*'

    $GoodTask = [pscustomobject]@{
      Name = 'Contoso.PubPrune'; Config = [ordered]@{ WinGetIdentifier = 'Contoso.PubPrune'; WinGetPruneUnmatchedInstallers = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      CurrentState = [ordered]@{ Version = '2.0.0'; Installer = $Entries; Locale = @() }; InstallerFiles = $Script:InstallerFiles; Services = $Script:NoHeaderServices
    }
    $Projected = New-WinGetPublicationManifest -Task $GoodTask -Manifest $Manifest -SkipInstallerAnalysis -Logger $Script:Logger
    $Projected.Installers.Count | Should -Be 1
    $Projected.Installers[0].InstallerType | Should -BeExactly 'nullsoft'
  }
}
