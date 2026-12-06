. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '../Support/WinGetManifestTestSetup.ps1')

Describe 'Opt-in partial manifest identity updates' -Tag Unit {
  BeforeAll {
    $Plugins = Join-Path $PSScriptRoot '../../Plugins'
    Import-Module "$Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1" -ErrorAction Stop
    Import-Module "$Plugins/WinGet.Analysis.Partial/Libraries/WinGet/WinGetPartialAnalysis.psm1" -ErrorAction Stop
  }

  BeforeEach {
    $OldProduct = '{11111111-1111-1111-1111-111111111111}'
    $NewProduct = '{22222222-2222-2222-2222-222222222222}'
    $OldUpgrade = '{33333333-3333-3333-3333-333333333333}'
    $NewUpgrade = '{44444444-4444-4444-4444-444444444444}'
    $Url = 'https://example.test/2.0/app.msi'
    $State = @{ Calls = 0; Paths = [Collections.Generic.List[string]]::new() }
    $Evidence = [Collections.Generic.List[object]]::new()
    $Logs = [Collections.Generic.List[string]]::new()
    $Old = [ordered]@{
      Architecture = 'x64'; InstallerType = 'wix'; InstallerUrl = 'https://example.test/1.0/app.msi'; InstallerSha256 = 'B' * 64
      ProductCode = $OldProduct; Scope = 'machine'; InstallationMetadata = @{ DefaultInstallLocation = '%ProgramFiles%\Custom' }
      AppsAndFeaturesEntries = @([ordered]@{ ProductCode = $OldProduct; UpgradeCode = $OldUpgrade; DisplayName = 'Custom ARP Name'; DisplayVersion = '1.2.3'; Publisher = 'Custom Publisher' })
    }
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.Partial' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($Old) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Test'; Publisher = 'Test' })
    $Path = Join-Path $TestDrive 'cached-complete.msi'
    [IO.File]::WriteAllBytes($Path, [byte[]]@(1, 2, 3))
    $ExpectedHash = (Get-FileHash -LiteralPath $Path).Hash
    $Entry = [ordered]@{ InstallerUrl = $Url; InstallerSha256 = $ExpectedHash; ReleaseDate = '2026-12-01' }
    $Read = {
      param($Installer, $Path)
      $State.Calls++
      $State.Paths.Add($Path)
      [pscustomobject]@{
        Status = 'Complete'; Reason = $null; EvidenceOnly = $true; WholeFileVerified = $false
        Metadata        = [ordered]@{ ProductCode = $NewProduct; UpgradeCode = $NewUpgrade }
        AvailableFields = [string[]]@('ProductCode', 'UpgradeCode')
        Evidence        = @{ ObtainedFields = @('Properties'); UnavailableFields = @(); BytesRead = 4096 }
        Transport       = @{ Requests = 2; ResponseBodyBytes = 8192; Ranges = @(@{ Offset = 0; Length = 8192 }) }
      }
    }
    $Arguments = @{
      Manifest = $Manifest; PackageVersion = '2.0'; InstallerEntries = @($Entry)
      InstallerAnalysisMode = 'Partial'; InstallerAcquisitionPolicy = 'CachedOnly'; InstallerAnalysisEvidence = $Evidence
      Services       = @{ 'WinGet.Update.Partial' = @{ InspectPartial = $Read } }
      InstallerFiles = @{ $Url = $Path }
      Logger         = { param($Message, $Level) $Logs.Add($Message) }
    }
    Mock Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate { throw 'No complete download.' }
    Mock Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate { throw 'No full parser.' }
    Mock Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate {}
  }

  It 'updates qualified identity fields after checking a complete cached artifact' {
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].ProductCode | Should -BeExactly $NewProduct
    $Result.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $NewUpgrade
    $Result.Installers[0].AppsAndFeaturesEntries[0].DisplayName | Should -BeExactly 'Custom ARP Name'
    $Result.Installers[0].AppsAndFeaturesEntries[0].DisplayVersion | Should -BeExactly '1.2.3'
    $Result.Installers[0].AppsAndFeaturesEntries[0].Publisher | Should -BeExactly 'Custom Publisher'
    $Result.Installers[0].Scope | Should -BeExactly 'machine'
    $Result.Installers[0].InstallationMetadata.DefaultInstallLocation | Should -BeExactly '%ProgramFiles%\Custom'
    $Result.Installers[0].InstallerSha256 | Should -BeExactly $ExpectedHash
    $State.Calls | Should -Be 1
    $State.Paths[0] | Should -BeExactly $Path
    $Evidence.Count | Should -Be 1
    $Evidence[0].InstallerIndex | Should -Be 1
    $Evidence[0].Result.Transport.ResponseBodyBytes | Should -Be 8192
    $Evidence[0].ArtifactVerified | Should -BeTrue
    $Logs | Should -Not -Match 'did not return a value'
    $Manifest.Installers[0].ProductCode | Should -BeExactly $OldProduct
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly
  }

  It 'retains unbound remote metadata as evidence without pairing it with the declared hash' {
    $Arguments.Remove('InstallerFiles')
    $Entry.InstallerSha256 = 'A' * 64
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].ProductCode | Should -BeExactly $OldProduct
    $Result.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
    $Result.Installers[0].InstallerSha256 | Should -BeExactly ('A' * 64)
    $Evidence[0].Result.Metadata.ProductCode | Should -BeExactly $NewProduct
    $Evidence[0].ArtifactVerified | Should -BeFalse
    $Evidence[0].QualifiedFields | Should -BeNullOrEmpty
    ($Logs -join "`n") | Should -Match 'not bound to complete installer bytes'
    Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }

  It 'supports replacing installer entries with the same partial policy' {
    $Arguments.ReplaceInstallers = $true
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].ProductCode | Should -BeExactly $NewProduct
    $Evidence[0].InstallerIndex | Should -Be 1
  }

  It 'retains wrapper ARP identity with <Mode> bytes' -ForEach @(@{ Mode = 'remote'; Cached = $false }, @{ Mode = 'hash-checked local'; Cached = $true }) {
    $Manifest.Installers[0].InstallerType = 'burn'
    $OldArpProduct = '{55555555-5555-5555-5555-555555555555}'
    $Manifest.Installers[0].AppsAndFeaturesEntries[0].ProductCode = $OldArpProduct
    $Family = [pscustomobject]@{
      Id = 'burn'; Probe = { throw 'No full probe.' }; Operations = @{}
      PartialInspection = @{
        Fields = @('Msi')
        Invoke = {
          param($Stream, $Options)
          [pscustomobject]@{
            Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false
            RequestedFields = @('Msi'); ObtainedFields = @('Msi'); UnavailableFields = @()
            Metadata = @{ Msi = (& $Options.ReadMsi) }
          }
        }
      }
    }
    $Reader = { [pscustomobject]@{ Metadata = @{ Properties = @{ ProductCode = $NewProduct; UpgradeCode = $NewUpgrade } } } }.GetNewClosure()
    $Registry = New-InstallerFamilyRegistry -Plugin @($Family)
    $Factory = {
      param($Uri)
      $State.Calls++
      [IO.MemoryStream]::new([byte[]]@(1, 2, 3), $false)
    }.GetNewClosure()
    if (!$Cached) { $Arguments.Remove('InstallerFiles') }
    $Arguments.Services['WinGet.Update.Partial'] = New-WinGetPartialInstallerService -Registry $Registry -Family burn -Options @{ ReadMsi = $Reader } -OpenStream $Factory
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].ProductCode | Should -BeExactly $OldProduct
    $Result.Installers[0].AppsAndFeaturesEntries[0].ProductCode | Should -BeExactly $OldArpProduct
    $Result.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
    $Evidence.Count | Should -Be 1
    $Evidence[0].Result.Evidence.Metadata.Msi.Metadata.Properties.ProductCode | Should -BeExactly $NewProduct
    $Evidence[0].ArtifactVerified | Should -Be $Cached
    $Evidence[0].QualifiedFields | Should -BeNullOrEmpty
    $State.Calls | Should -Be ($Cached ? 0 : 1)
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }

  It 'honors the direct service field guard for <Source>' -ForEach @(
    @{ Source = 'a hash-checked whole file'; Range = @{ Offset = 0L; Length = 3L }; Cached = $true; Qualified = $true }
    @{ Source = 'a hash-checked file with a short member'; Range = @{ Offset = 0L; Length = 2L }; Cached = $true; Qualified = $false }
    @{ Source = 'a hash-checked file with a nonzero member offset and trailing bytes'; Range = @{ Offset = 1L; Length = 1L }; Cached = $true; Qualified = $false }
    @{ Source = 'an unbound remote source with a matching declared hash'; Range = @{ Offset = 0L; Length = 3L }; Cached = $false; Qualified = $false }
  ) {
    $Envelope = [pscustomobject]@{
      Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false
      SourceRange = [pscustomobject]$Range
      RequestedFields = @('Properties'); ObtainedFields = @('Properties'); UnavailableFields = @()
      Metadata    = @{ Properties = @{ ProductCode = $NewProduct; UpgradeCode = $NewUpgrade } }
    }
    $Family = [pscustomobject]@{
      Id = 'msi'; Probe = { throw 'No full probe.' }; Operations = @{}
      PartialInspection = @{ Fields = @('Properties'); Invoke = { $Envelope }.GetNewClosure() }
    }
    $Registry = New-InstallerFamilyRegistry -Plugin @($Family)
    if (!$Cached) { $Arguments.Remove('InstallerFiles') }
    $Arguments.Services['WinGet.Update.Partial'] = New-WinGetPartialInstallerService -Registry $Registry -OpenStream {
      param($Uri)
      [IO.MemoryStream]::new([byte[]]@(1, 2, 3), $false)
    }
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].ProductCode | Should -BeExactly ($Qualified ? $NewProduct : $OldProduct)
    $Result.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly ($Qualified ? $NewUpgrade : $OldUpgrade)
    $Evidence[0].ArtifactVerified | Should -Be $Cached
    $Evidence[0].Result.Evidence.Metadata.Properties.ProductCode | Should -BeExactly $NewProduct
    if (!$Qualified) {
      $Evidence[0].Result.AvailableFields | Should -BeNullOrEmpty
      $Evidence[0].QualifiedFields | Should -BeNullOrEmpty
    }
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }

  It 'retains explicit task identity overrides' {
    $Entry.ProductCode = '{55555555-5555-5555-5555-555555555555}'
    (Update-WinGetManifest @Arguments).Installers[0].ProductCode | Should -BeExactly $Entry.ProductCode
  }

  It 'does not rewrite a custom or ambiguous ARP identity' {
    $Manifest.Installers[0].AppsAndFeaturesEntries[0].InstallerType = 'exe'
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].ProductCode | Should -BeExactly $OldProduct
    $Result.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
    $Result.Installers[0].AppsAndFeaturesEntries[0].DisplayName | Should -BeExactly 'Custom ARP Name'
  }

  It 'does not infer ownership from a sole entry with another ProductCode' {
    $Manifest.Installers[0].AppsAndFeaturesEntries[0].ProductCode = '{99999999-9999-9999-9999-999999999999}'
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
    $Result.Installers[0].AppsAndFeaturesEntries[0].ProductCode | Should -BeExactly '{99999999-9999-9999-9999-999999999999}'
    $Evidence[0].QualifiedFields | Should -BeNullOrEmpty
  }

  It 'retains identity when manifest transforms are not applied by the partial reader' {
    $Manifest.Installers[0].InstallerSwitches = @{ Custom = 'TRANSFORMS="enterprise.mst"' }
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].ProductCode | Should -BeExactly $OldProduct
    $Result.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
    ($Logs -join "`n") | Should -Match 'does not qualify manifest transforms'
    $Evidence.Count | Should -Be 1
  }

  It 'preserves authored fields on an incomplete partial read' {
    $Arguments.Services['WinGet.Update.Partial'].InspectPartial = {
      param($Installer, $Path)
      [pscustomobject]@{ Status = 'Incomplete'; Reason = 'LimitExceeded'; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = $null; AvailableFields = [string[]]@(); Evidence = @{ UnavailableFields = @('Properties') } }
    }
    (Update-WinGetManifest @Arguments).Installers[0].ProductCode | Should -BeExactly $OldProduct
    $Evidence[0].Result.Evidence.UnavailableFields | Should -BeExactly @('Properties')
    ($Logs -join "`n") | Should -Match 'LimitExceeded'
  }

  It 'rejects a coercible non-Boolean service <Field> flag (<Value>)' -ForEach @(
    @{ Field = 'EvidenceOnly'; Value = 'True' }, @{ Field = 'EvidenceOnly'; Value = 1 }
    @{ Field = 'WholeFileVerified'; Value = 'False' }, @{ Field = 'WholeFileVerified'; Value = 0 }
  ) {
    $Payload = & $Read -Installer $Manifest.Installers[0] -Path $Path
    $Payload.$Field = $Value
    $Arguments.Services['WinGet.Update.Partial'].InspectPartial = { param($Installer, $Path) $Payload }.GetNewClosure()
    { Update-WinGetManifest @Arguments } | Should -Throw '*invalid metadata-only result*'
    $Manifest.Installers[0].ProductCode | Should -BeExactly $OldProduct
    $Manifest.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
    $Evidence.Count | Should -Be 0
  }

  It 'requires an explicit service and never falls back to ambient acquisition' {
    $Arguments.Remove('Services')
    { Update-WinGetManifest @Arguments } | Should -Throw '*explicitly bound*'
  }

  It 'rejects <Mode> without a service before Full acquisition' -ForEach @(@{ Mode = 'Partial' }, @{ Mode = 'partial' }, @{ Mode = 'PARTIAL' }) {
    $Arguments.InstallerAnalysisMode = $Mode
    $Arguments.InstallerAcquisitionPolicy = 'Full'
    $Arguments.Remove('InstallerFiles')
    $Arguments.Remove('Services')
    { Update-WinGetManifest @Arguments } | Should -Throw '*explicitly bound*'
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }

  It 'lets SkipInstallerAnalysis suppress the partial service' {
    $Arguments.SkipInstallerAnalysis = $true
    $Arguments.Remove('Services')
    (Update-WinGetManifest @Arguments).Installers[0].ProductCode | Should -BeExactly $OldProduct
    $Evidence.Count | Should -Be 0
    $State.Calls | Should -Be 0
  }

  It 'checks a borrowed complete file hash before calling the partial service' {
    $Path = Join-Path $TestDrive 'complete.msi'
    [IO.File]::WriteAllBytes($Path, [byte[]]@(1, 2, 3))
    $Arguments.InstallerFiles = @{ $Url = $Path }
    $Entry.InstallerSha256 = 'A' * 64
    { Update-WinGetManifest @Arguments } | Should -Throw '*InstallerSha256 mismatch*'
    $State.Calls | Should -Be 0
    $Evidence.Count | Should -Be 0
    Test-Path -LiteralPath $Path | Should -BeTrue
  }

  It 'uses a matching complete file and still records its signer before partial parsing' {
    $Path = Join-Path $TestDrive 'complete.msi'
    [IO.File]::WriteAllBytes($Path, [byte[]]@(1, 2, 3))
    $Entry.InstallerSha256 = (Get-FileHash -LiteralPath $Path).Hash
    $Arguments.InstallerFiles = @{ $Url = $Path }
    $Result = Update-WinGetManifest @Arguments
    $State.Paths[0] | Should -BeExactly $Path
    $Result.Installers[0].ProductCode | Should -BeExactly $NewProduct
    Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly
    Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    Test-Path -LiteralPath $Path | Should -BeTrue
  }

  It 'acquires complete bytes under Full policy even when a hash and partial reader are supplied' {
    $Downloaded = Join-Path $TestDrive 'downloaded.msi'
    $Entry.InstallerSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]]@(1, 2, 3)))
    $Arguments.InstallerAcquisitionPolicy = 'Full'
    $Arguments.Remove('InstallerFiles')
    Mock New-TempFile -ModuleName WinGetManifestUpdate { $Downloaded }
    Mock Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate {
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]]@(1, 2, 3))
      [pscustomobject]@{ DestinationPath = $DestinationPath; IsComplete = $true }
    }
    (Update-WinGetManifest @Arguments).Installers[0].ProductCode | Should -BeExactly $NewProduct
    $State.Paths[0] | Should -BeExactly $Downloaded
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
    Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly
    Test-Path -LiteralPath $Downloaded | Should -BeFalse
    $Evidence[0].Result.WholeFileVerified | Should -BeFalse
  }

  It 'does not use a partial file as a complete cached artifact' {
    $Path = Join-Path $TestDrive 'partial.msi'
    [IO.File]::WriteAllBytes($Path, [byte[]]@(1, 2, 3))
    $Arguments.InstallerFiles = @{ $Url = $Path }
    $Arguments.InstallerFileEvidence = @{ $Path = @{ IsPartial = $true } }
    (Update-WinGetManifest @Arguments).Installers[0].ProductCode | Should -BeExactly $OldProduct
    $State.Paths[0] | Should -BeNullOrEmpty
    Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    Test-Path -LiteralPath $Path | Should -BeTrue
  }

  It 'does not replace a symbolic MSI custom-registration key with a base ProductCode' {
    $Manifest.Installers[0].ProductCode = 'CustomRegistration'
    (Update-WinGetManifest @Arguments).Installers[0].ProductCode | Should -BeExactly 'CustomRegistration'
    $Evidence[0].QualifiedFields | Should -Not -Contain 'ProductCode'
  }

  It 'updates only the signature-part hash for an MSIX entry' {
    $Manifest.Installers[0].InstallerType = 'msix'
    $Manifest.Installers[0].SignatureSha256 = 'B' * 64
    $Manifest.Installers[0].PackageFamilyName = 'Contoso.App_1234567890abc'
    $Arguments.Services['WinGet.Update.Partial'].InspectPartial = {
      param($Installer, $Path)
      [pscustomobject]@{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = @{ SignatureSha256 = 'C' * 64 }; AvailableFields = [string[]]@('SignatureSha256') }
    }
    $Result = Update-WinGetManifest @Arguments
    $Result.Installers[0].SignatureSha256 | Should -BeExactly ('C' * 64)
    $Result.Installers[0].PackageFamilyName | Should -BeExactly 'Contoso.App_1234567890abc'
    $Result.Installers[0].ProductCode | Should -BeExactly $OldProduct
    $Evidence[0].QualifiedFields | Should -BeExactly @('SignatureSha256')
  }

  It 'rejects unqualified metadata before it can change the model' {
    $Arguments.Services['WinGet.Update.Partial'].InspectPartial = {
      param($Installer, $Path)
      [pscustomobject]@{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = @{ Scope = 'user' }; AvailableFields = [string[]]@('Scope') }
    }
    { Update-WinGetManifest @Arguments } | Should -Throw '*unqualified identity field*'
    $Manifest.Installers[0].Scope | Should -BeExactly 'machine'
  }

  It 'accepts typed dictionary metadata while ignoring facts outside its qualified fields' {
    $Arguments.Services['WinGet.Update.Partial'].InspectPartial = {
      param($Installer, $Path)
      $Metadata = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
      $Metadata.Add('ProductCode', $NewProduct)
      $Metadata.Add('WritesAppsAndFeaturesEntry', $false)
      [pscustomobject]@{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = $Metadata; AvailableFields = [string[]]@('ProductCode') }
    }
    (Update-WinGetManifest @Arguments).Installers[0].ProductCode | Should -BeExactly $NewProduct
    $Logs | Should -Not -Match 'does not write a visible'
  }

  It 'normalizes case-insensitive PowerShell analysis-mode arguments' {
    $Arguments.InstallerAnalysisMode = 'partial'
    (Update-WinGetManifest @Arguments).Installers[0].ProductCode | Should -BeExactly $NewProduct
    $State.Calls | Should -Be 1
    Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }

  It 'does not use ambient header transport in partial-only mode' {
    $Entry.Remove('ReleaseDate')
    $Arguments.Remove('InstallerFiles')
    Mock Get-WebResponseHeader -ModuleName WinGetManifestUpdate { throw 'Ambient HTTP was called.' }
    $null = Update-WinGetManifest @Arguments
    Should -Invoke Get-WebResponseHeader -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }
}
