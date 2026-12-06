#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '../Support/WinGetManifestTestSetup.ps1')

Describe 'Remote partial observation to acquired artifact binding' -Tag Unit {
  BeforeAll {
    $Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
    $Plugins = Join-Path $Root 'Plugins'
    Import-Module "$Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1" -ErrorAction Stop
    Import-Module "$Plugins/WinGet.Analysis.Partial/Libraries/WinGet/WinGetPartialAnalysis.psm1" -ErrorAction Stop
    Import-Module "$Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1" -ErrorAction Stop
    if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) {
      Add-Type -LiteralPath (Join-Path $Root 'Tests/Services/WinGetHttpRangeFixture.cs')
    }

    function New-BindingTestFamily {
      param (
        [string]$Id = 'msi',
        [string[]]$Fields = @('Properties'),
        [scriptblock]$Read
      )
      [pscustomobject]@{
        Id                = $Id
        Aliases           = @()
        Probe             = { throw 'A partial consumer must not probe.' }
        Operations        = @{ Inspect = { throw 'No full inspection.' } }
        PartialInspection = @{ Fields = $Fields; Invoke = $Read }
      }
    }
  }

  BeforeEach {
    $OldProduct = '{11111111-1111-1111-1111-111111111111}'
    $NewProduct = '{22222222-2222-2222-2222-222222222222}'
    $OldUpgrade = '{33333333-3333-3333-3333-333333333333}'
    $NewUpgrade = '{44444444-4444-4444-4444-444444444444}'
    $DriftedProduct = '{99999999-9999-9999-9999-999999999999}'

    $PayloadBytes = [byte[]]::new(4096)
    for ($i = 0; $i -lt $PayloadBytes.Length; $i++) { $PayloadBytes[$i] = [byte](($i * 13 + 7) % 251) }
    $PayloadBytes[0] = 0x4D # marker for content-sensitive synthetic reader
    $PayloadPath = Join-Path $TestDrive 'acquired-complete.msi'
    [IO.File]::WriteAllBytes($PayloadPath, $PayloadBytes)
    $PayloadSha256 = (Get-FileHash -LiteralPath $PayloadPath -Algorithm SHA256).Hash

    $WrongBytes = [byte[]]$PayloadBytes.Clone()
    $WrongBytes[10] = [byte](($WrongBytes[10] + 1) % 256)
    $WrongPath = Join-Path $TestDrive 'acquired-wrong.msi'
    [IO.File]::WriteAllBytes($WrongPath, $WrongBytes)

    $DriftedBytes = [byte[]]$PayloadBytes.Clone()
    $DriftedBytes[0] = 0x58
    $DriftedPath = Join-Path $TestDrive 'acquired-drifted.msi'
    [IO.File]::WriteAllBytes($DriftedPath, $DriftedBytes)
    $DriftedSha256 = (Get-FileHash -LiteralPath $DriftedPath -Algorithm SHA256).Hash

    $MsiRead = {
      param($Stream, $Options)
      $Stream.Position = 0
      $Header = [byte[]]::new(16)
      $null = $Stream.Read($Header, 0, $Header.Length)
      $Product = if ($Header[0] -eq 0x4D) { $NewProduct } else { $DriftedProduct }
      [pscustomobject]@{
        Status            = 'Complete'
        Reason            = $null
        Diagnostic        = $null
        EvidenceOnly      = $true
        WholeFileVerified = $false
        TransformsApplied = $false
        SourceRange       = [pscustomobject]@{ Offset = 0L; Length = [long]$Stream.Length }
        RequestedFields   = [string[]]@('Properties')
        ObtainedFields    = [string[]]@('Properties')
        UnavailableFields = [string[]]@()
        Metadata          = @{ Properties = @{ ProductCode = $Product; UpgradeCode = $NewUpgrade; ProductName = 'Synthetic Base MSI' } }
      }
    }.GetNewClosure()
    $MsiRegistry = New-InstallerFamilyRegistry -Plugin @(New-BindingTestFamily -Id msi -Fields Properties -Read $MsiRead)
  }

  It 'keeps loopback HTTP partial observations evidence-only until bound to a complete hash-verified file' {
    $FixtureServer = [Dumplings.Tests.HttpRangeFixture]::FromFile('Valid', $PayloadPath)
    try {
      $Installer = [ordered]@{
        Architecture    = 'x64'
        InstallerType   = 'wix'
        InstallerUrl    = $FixtureServer.Url
        InstallerSha256 = $PayloadSha256
      }
      $Factory = {
        param($Uri)
        New-WinGetHttpRangeStream -Uri $Uri -MaxBytes 1MB -MaxRequests 16 -TimeoutSec 15 -BlockSize 1024 -RecordRanges
      }
      $Service = New-WinGetPartialInstallerService -Registry $MsiRegistry -OpenStream $Factory

      # Remote partial read over HTTP 206 with strong ETag and matching declared hash stays evidence-only.
      $Remote = & $Service.InspectPartial -Installer $Installer
      $Remote.Status | Should -BeExactly 'Complete'
      $Remote.SourceKind | Should -BeExactly 'Remote'
      $Remote.EvidenceOnly | Should -BeTrue
      $Remote.WholeFileVerified | Should -BeFalse
      $Remote.Metadata.Count | Should -Be 0
      $Remote.AvailableFields | Should -BeNullOrEmpty
      $Remote.SourceIdentity | Should -Match '^[0-9A-F]{64}$'
      $Remote.MemberIdentity.Digest | Should -Match '^[0-9A-F]{64}$'
      $Remote.MemberIdentity.Scope | Should -BeExactly 'Direct'
      $Remote.Transport.Requests | Should -BeGreaterThan 0
      $Remote.Transport.ResponseBodyBytes | Should -BeGreaterThan 0
      $Remote.Transport.ResponseBodyBytes | Should -BeLessThan $PayloadBytes.Length
      $Remote.Transport.Ranges.Count | Should -Be $Remote.Transport.Requests
      ($Remote | ConvertTo-Json -Depth 12 -Compress) | Should -Not -Match 'fixture-secret|127\.0\.0\.1'

      $RequestsBeforeBind = $FixtureServer.Requests.Count

      # Explicit binding against the complete acquired file verifies whole-file SHA-256 and projects direct fields.
      $Bound = & $Service.BindArtifact -Observation $Remote -Installer $Installer -Path $PayloadPath -ExpectedSha256 $PayloadSha256
      $Bound.Status | Should -BeExactly 'Bound'
      $Bound.Bound | Should -BeTrue
      $Bound.WholeFileVerified | Should -BeTrue
      $Bound.EvidenceOnly | Should -BeFalse
      $Bound.ArtifactSha256 | Should -BeExactly $PayloadSha256
      $Bound.ArtifactLength | Should -Be $PayloadBytes.Length
      $Bound.SourceIdentity | Should -BeExactly $Remote.SourceIdentity
      $Bound.MemberIdentity.Digest | Should -BeExactly $Remote.MemberIdentity.Digest
      $Bound.Transport.Requests | Should -Be $Remote.Transport.Requests
      $Bound.Transport.ResponseBodyBytes | Should -Be $Remote.Transport.ResponseBodyBytes
      $Bound.Transport.Ranges.Count | Should -Be $Remote.Transport.Ranges.Count
      $Bound.Metadata.ProductCode | Should -BeExactly $NewProduct
      $Bound.Metadata.UpgradeCode | Should -BeExactly $NewUpgrade
      $Bound.AvailableFields | Should -BeExactly @('ProductCode', 'UpgradeCode')
      $FixtureServer.Requests.Count | Should -Be $RequestsBeforeBind
      ($Bound | ConvertTo-Json -Depth 12 -Compress) | Should -Not -Match 'fixture-secret|127\.0\.0\.1'

      # Original remote observation remains untouched and evidence-only.
      $Remote.WholeFileVerified | Should -BeFalse
      $Remote.Metadata.Count | Should -Be 0
    } finally { $FixtureServer.Dispose() }
  }

  It 'preserves source identity, member identity, and transport counters across acquisition retries without letting validators authenticate unread bytes' {
    $FixtureServer = [Dumplings.Tests.HttpRangeFixture]::FromFile('Valid', $PayloadPath)
    try {
      $Installer = [ordered]@{
        Architecture    = 'x64'
        InstallerType   = 'msi'
        InstallerUrl    = $FixtureServer.Url
        InstallerSha256 = $PayloadSha256
      }
      $Service = New-WinGetPartialInstallerService -Registry $MsiRegistry -OpenStream {
        param($Uri)
        New-WinGetHttpRangeStream -Uri $Uri -MaxBytes 1MB -MaxRequests 16 -TimeoutSec 15 -BlockSize 1024 -RecordRanges
      }
      $Remote = & $Service.InspectPartial -Installer $Installer

      # Attempt 1: Download failed (no file), even though InstallerSha256 and ETag/Last-Modified are supplied.
      $Attempt1 = & $Service.BindArtifact -Observation $Remote -Installer $Installer -ExpectedSha256 $PayloadSha256 -TransferEvidence @{
        Headers = @{ ETag = '"asset-a"'; 'Last-Modified' = 'Tue, 22 Sep 2026 10:00:00 GMT' }
        Sha256  = $PayloadSha256
      }
      $Attempt1.Status | Should -BeExactly 'Rejected'
      $Attempt1.Reason | Should -BeExactly 'ArtifactUnavailable'
      $Attempt1.Bound | Should -BeFalse
      $Attempt1.WholeFileVerified | Should -BeFalse
      $Attempt1.EvidenceOnly | Should -BeTrue
      $Attempt1.AttemptCount | Should -Be 1
      $Attempt1.Metadata.Count | Should -Be 0
      $Attempt1.SourceIdentity | Should -BeExactly $Remote.SourceIdentity
      $Attempt1.MemberIdentity.Digest | Should -BeExactly $Remote.MemberIdentity.Digest
      $Attempt1.Transport.Requests | Should -Be $Remote.Transport.Requests
      $Attempt1.Transport.ResponseBodyBytes | Should -Be $Remote.Transport.ResponseBodyBytes

      # Attempt 2: Retry returns HTTP 206 partial transfer with strong ETag and matching declared hash.
      $Attempt2 = & $Service.BindArtifact -Observation $Attempt1 -Installer $Installer -Path $PayloadPath -ExpectedSha256 $PayloadSha256 -TransferEvidence @{
        HttpStatusCode = 206
        Headers        = @{ ETag = '"asset-a"'; 'Content-Range' = "bytes 0-1023/$($PayloadBytes.Length)" }
        Sha256         = $PayloadSha256
      }
      $Attempt2.Status | Should -BeExactly 'Rejected'
      $Attempt2.Reason | Should -BeExactly 'IncompleteArtifact'
      $Attempt2.Bound | Should -BeFalse
      $Attempt2.WholeFileVerified | Should -BeFalse
      $Attempt2.AttemptCount | Should -Be 2
      $Attempt2.PriorFailures.Count | Should -Be 1
      $Attempt2.PriorFailures[0].Reason | Should -BeExactly 'ArtifactUnavailable'
      $Attempt2.SourceIdentity | Should -BeExactly $Remote.SourceIdentity
      $Attempt2.MemberIdentity.Digest | Should -BeExactly $Remote.MemberIdentity.Digest
      $Attempt2.Transport.ResponseBodyBytes | Should -Be $Remote.Transport.ResponseBodyBytes

      # Attempt 3: Retry downloads complete file with corrupted bytes (even if transfer claims matching Sha256).
      $Attempt3 = & $Service.BindArtifact -Observation $Attempt2 -Installer $Installer -Path $WrongPath -ExpectedSha256 $PayloadSha256 -TransferEvidence @{
        HttpStatusCode = 200
        Headers        = @{ 'Content-Length' = [string]$WrongBytes.Length; ETag = '"asset-a"' }
        Sha256         = $PayloadSha256
      }
      $Attempt3.Status | Should -BeExactly 'Rejected'
      $Attempt3.Reason | Should -BeExactly 'HashMismatch'
      $Attempt3.Bound | Should -BeFalse
      $Attempt3.WholeFileVerified | Should -BeFalse
      $Attempt3.AttemptCount | Should -Be 3
      $Attempt3.PriorFailures.Count | Should -Be 2
      $Attempt3.PriorFailures[1].Reason | Should -BeExactly 'IncompleteArtifact'
      $Attempt3.Transport.Ranges.Count | Should -Be $Remote.Transport.Ranges.Count

      # Attempt 4: Retry downloads complete matching artifact -> bound and verified.
      $Attempt4 = & $Service.BindArtifact -Observation $Attempt3 -Installer $Installer -Path $PayloadPath -ExpectedSha256 $PayloadSha256 -TransferEvidence @{
        HttpStatusCode = 200
        Headers        = @{ 'Content-Length' = [string]$PayloadBytes.Length; ETag = '"asset-a"' }
      }
      $Attempt4.Status | Should -BeExactly 'Bound'
      $Attempt4.Bound | Should -BeTrue
      $Attempt4.WholeFileVerified | Should -BeTrue
      $Attempt4.EvidenceOnly | Should -BeFalse
      $Attempt4.AttemptCount | Should -Be 4
      $Attempt4.PriorFailures.Count | Should -Be 3
      @($Attempt4.PriorFailures.Reason) | Should -BeExactly @('ArtifactUnavailable', 'IncompleteArtifact', 'HashMismatch')
      $Attempt4.ArtifactSha256 | Should -BeExactly $PayloadSha256
      $Attempt4.SourceIdentity | Should -BeExactly $Remote.SourceIdentity
      $Attempt4.MemberIdentity.Digest | Should -BeExactly $Remote.MemberIdentity.Digest
      $Attempt4.Transport.Requests | Should -Be $Remote.Transport.Requests
      $Attempt4.Transport.ResponseBodyBytes | Should -Be $Remote.Transport.ResponseBodyBytes
      $Attempt4.Transport.Ranges.Count | Should -Be $Remote.Transport.Ranges.Count
      $Attempt4.Metadata.ProductCode | Should -BeExactly $NewProduct
      $Attempt4.AvailableFields | Should -BeExactly @('ProductCode', 'UpgradeCode')
    } finally { $FixtureServer.Dispose() }
  }

  It 'rejects binding on <Case>' -ForEach @(
    @{ Case = 'mismatched source identity'; Reason = 'SourceIdentityMismatch' }
    @{ Case = 'mismatched member identity'; Reason = 'MemberIdentityMismatch' }
    @{ Case = 'incomplete source range'; Reason = 'IncompleteRange' }
    @{ Case = 'hash mismatch between file and expected digest'; Reason = 'HashMismatch' }
    @{ Case = 'missing expected SHA-256'; Reason = 'MissingExpectedHash' }
    @{ Case = 'TOCTOU content drift between remote observation and acquired file'; Reason = 'ObservationDrift' }
    @{ Case = 'incomplete remote observation'; Reason = 'IncompleteObservation' }
    @{ Case = 'tampered WholeFileVerified claim on observation'; Reason = 'InvalidObservation' }
  ) {
    $Installer = [ordered]@{
      Architecture    = 'x64'
      InstallerType   = 'msi'
      InstallerUrl    = 'https://example.test/release/app.msi?token=secret'
      InstallerSha256 = $PayloadSha256
    }
    $Remote = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $MsiRegistry -OpenStream {
      [IO.MemoryStream]::new($PayloadBytes, $false)
    }
    $BindArgs = @{
      Observation    = $Remote
      Installer      = $Installer
      Path           = $PayloadPath
      ExpectedSha256 = $PayloadSha256
      Registry       = $MsiRegistry
    }

    switch ($Case) {
      'mismatched source identity' {
        $OtherInstaller = Copy-Object $Installer
        $OtherInstaller.InstallerUrl = 'https://example.test/release/other.msi'
        $BindArgs.Installer = $OtherInstaller
      }
      'mismatched member identity' {
        $BindArgs.ExpectedMemberIdentity = @{ Family = 'msi'; Length = 1024L }
      }
      'incomplete source range' {
        $ShortFamily = New-BindingTestFamily -Id msi -Fields Properties -Read {
          param($Stream, $Options)
          [pscustomobject]@{
            Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false
            SourceRange = [pscustomobject]@{ Offset = 0L; Length = 2048L }
            RequestedFields = [string[]]@('Properties'); ObtainedFields = [string[]]@('Properties'); UnavailableFields = [string[]]@()
            Metadata = @{ Properties = @{ ProductCode = $NewProduct; UpgradeCode = $NewUpgrade } }
          }
        }.GetNewClosure()
        $ShortRegistry = New-InstallerFamilyRegistry -Plugin @($ShortFamily)
        $BindArgs.Observation = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $ShortRegistry -OpenStream {
          [IO.MemoryStream]::new($PayloadBytes, $false)
        }
        $BindArgs.Registry = $ShortRegistry
      }
      'hash mismatch between file and expected digest' {
        $BindArgs.Path = $WrongPath
      }
      'missing expected SHA-256' {
        $NoHashInstaller = Copy-Object $Installer
        $NoHashInstaller.Remove('InstallerSha256')
        $BindArgs.Installer = $NoHashInstaller
        $BindArgs.Remove('ExpectedSha256')
      }
      'TOCTOU content drift between remote observation and acquired file' {
        $DriftedInstaller = Copy-Object $Installer
        $DriftedInstaller.InstallerSha256 = $DriftedSha256
        $BindArgs.Installer = $DriftedInstaller
        $BindArgs.Path = $DriftedPath
        $BindArgs.ExpectedSha256 = $DriftedSha256
      }
      'incomplete remote observation' {
        $IncFamily = New-BindingTestFamily -Id msi -Fields Properties -Read {
          [pscustomobject]@{
            Status = 'Incomplete'; Reason = 'LimitExceeded'; EvidenceOnly = $true; WholeFileVerified = $false
            RequestedFields = [string[]]@('Properties'); ObtainedFields = [string[]]@(); UnavailableFields = [string[]]@('Properties'); Metadata = $null
          }
        }
        $IncRegistry = New-InstallerFamilyRegistry -Plugin @($IncFamily)
        $BindArgs.Observation = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $IncRegistry -OpenStream {
          [IO.MemoryStream]::new($PayloadBytes, $false)
        }
      }
      'tampered WholeFileVerified claim on observation' {
        $Tampered = $Remote.PSObject.Copy()
        $Tampered.WholeFileVerified = $true
        $BindArgs.Observation = $Tampered
      }
    }

    $Result = Resolve-WinGetPartialArtifactBinding @BindArgs
    $Result.Status | Should -BeExactly 'Rejected'
    $Result.Reason | Should -BeExactly $Reason
    $Result.Bound | Should -BeFalse
    $Result.WholeFileVerified | Should -BeFalse
    $Result.EvidenceOnly | Should -BeTrue
    $Result.Metadata.Count | Should -Be 0
    $Result.AvailableFields | Should -BeNullOrEmpty
  }

  It 'binds a wrapper observation to a verified outer file without ever promoting nested MSI codes' {
    $FixtureServer = [Dumplings.Tests.HttpRangeFixture]::FromFile('Valid', $PayloadPath)
    try {
      $BurnFamily = New-BindingTestFamily -Id burn -Fields Msi -Read {
        param($Stream, $Options)
        $Stream.Position = 0
        $Buf = [byte[]]::new(8)
        $null = $Stream.Read($Buf, 0, $Buf.Length)
        [pscustomobject]@{
          Status            = 'Complete'
          EvidenceOnly      = $true
          WholeFileVerified = $false
          RequestedFields   = [string[]]@('Msi')
          ObtainedFields    = [string[]]@('Msi')
          UnavailableFields = [string[]]@()
          Selection         = [pscustomobject]@{
            ContainerId   = $Options.ContainerId
            PayloadId     = $Options.PayloadId
            SourceName    = 'a0'
            FilePath      = 'core.msi'
            Acquisition   = 'DecodedCabinetMember'
            DecodedLength = 1024L
          }
          Metadata          = @{ Msi = (& $Options.ReadMsi) }
        }
      }
      $BurnRegistry = New-InstallerFamilyRegistry -Plugin @($BurnFamily)
      $Options = @{
        ContainerId = 'WixAttachedContainer'
        PayloadId   = 'core_AllUsers'
        ReadMsi     = {
          [pscustomobject]@{
            Status   = 'Complete'
            Metadata = @{ Properties = @{ ProductCode = $NewProduct; UpgradeCode = $NewUpgrade; ProductVersion = '2.0'; ProductName = 'Core'; Manufacturer = 'Test' } }
          }
        }.GetNewClosure()
      }
      $Service = New-WinGetPartialInstallerService -Registry $BurnRegistry -Family burn -Options $Options -OpenStream {
        param($Uri)
        New-WinGetHttpRangeStream -Uri $Uri -MaxBytes 1MB -MaxRequests 16 -TimeoutSec 15 -BlockSize 1024 -RecordRanges
      }
      $Installer = [ordered]@{
        Architecture    = 'x64'
        InstallerType   = 'burn'
        InstallerUrl    = $FixtureServer.Url
        InstallerSha256 = $PayloadSha256
      }

      $Remote = & $Service.InspectPartial -Installer $Installer
      $Remote.WholeFileVerified | Should -BeFalse
      $Remote.MemberIdentity.Scope | Should -BeExactly 'SelectedMember'
      $Remote.MemberIdentity.ContainerId | Should -BeExactly 'WixAttachedContainer'
      $Remote.MemberIdentity.PayloadId | Should -BeExactly 'core_AllUsers'
      $Remote.MemberIdentity.FilePath | Should -BeExactly 'core.msi'
      $Remote.AvailableFields | Should -BeNullOrEmpty

      # Binding rejects wrong selected member.
      $WrongMember = & $Service.BindArtifact -Observation $Remote -Installer $Installer -Path $PayloadPath -ExpectedSha256 $PayloadSha256 -ExpectedMemberIdentity @{ PayloadId = 'other_payload' }
      $WrongMember.Status | Should -BeExactly 'Rejected'
      $WrongMember.Reason | Should -BeExactly 'MemberIdentityMismatch'
      $WrongMember.WholeFileVerified | Should -BeFalse

      # Binding succeeds for the outer file hash, yet keeps nested MSI codes strictly evidence-only.
      $Bound = & $Service.BindArtifact -Observation $Remote -Installer $Installer -Path $PayloadPath -ExpectedSha256 $PayloadSha256
      $Bound.Status | Should -BeExactly 'Bound'
      $Bound.Bound | Should -BeTrue
      $Bound.WholeFileVerified | Should -BeTrue
      $Bound.EvidenceOnly | Should -BeTrue
      $Bound.IsWrapper | Should -BeTrue
      $Bound.ArtifactSha256 | Should -BeExactly $PayloadSha256
      $Bound.Metadata.Count | Should -Be 0
      $Bound.AvailableFields | Should -BeNullOrEmpty
      $Bound.Evidence.Metadata.Msi.Metadata.Properties.ProductCode | Should -BeExactly $NewProduct
      $Bound.Transport.Requests | Should -Be $Remote.Transport.Requests
      $Bound.Transport.ResponseBodyBytes | Should -Be $Remote.Transport.ResponseBodyBytes
    } finally { $FixtureServer.Dispose() }
  }

  It 'connects Phase 1 loopback remote observations to Phase 2 Full acquisition in Update-WinGetManifest across download retry and rejects mismatches' {
    $FixtureServer = [Dumplings.Tests.HttpRangeFixture]::FromFile('Valid', $PayloadPath)
    try {
      $Url = $FixtureServer.Url
      $Old = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'wix'
        InstallerUrl           = 'https://example.test/1.0/app.msi'
        InstallerSha256        = 'B' * 64
        ProductCode            = $OldProduct
        Scope                  = 'machine'
        AppsAndFeaturesEntries = @([ordered]@{ ProductCode = $OldProduct; UpgradeCode = $OldUpgrade; DisplayName = 'Custom ARP'; DisplayVersion = '1.0' })
      }
      $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.TwoPhaseBinding' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($Old) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Test'; Publisher = 'Test' })
      $Entry = [ordered]@{ InstallerUrl = $Url; InstallerSha256 = $PayloadSha256; ReleaseDate = '2026-12-06' }
      $Service = New-WinGetPartialInstallerService -Registry $MsiRegistry -OpenStream {
        param($Uri)
        New-WinGetHttpRangeStream -Uri $Uri -MaxBytes 1MB -MaxRequests 16 -TimeoutSec 15 -BlockSize 1024 -RecordRanges
      }

      Mock Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate {}
      Mock Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate { throw 'No full parser.' }

      # Phase 1: CachedOnly + Partial reads over loopback HTTP -> strictly evidence-only.
      $Phase1Evidence = [Collections.Generic.List[object]]::new()
      $Phase1Logs = [Collections.Generic.List[string]]::new()
      $Phase1 = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -Services @{ 'WinGet.Update.Partial' = $Service } `
        -InstallerAnalysisEvidence $Phase1Evidence `
        -Logger { param($Message, $Level) $Phase1Logs.Add($Message) }

      $Phase1.Installers[0].ProductCode | Should -BeExactly $OldProduct
      $Phase1.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
      $Phase1Evidence.Count | Should -Be 1
      $Phase1Evidence[0].ArtifactVerified | Should -BeFalse
      $Phase1Evidence[0].WholeFileVerified | Should -BeFalse
      $Phase1Evidence[0].QualifiedFields | Should -BeNullOrEmpty
      $Phase1Evidence[0].Transport.Requests | Should -BeGreaterThan 0
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly

      $LoopbackRequestsAfterPhase1 = $FixtureServer.Requests.Count

      # Phase 2a: Full acquisition fails on attempt 1 (download failure); state and observations stay clean.
      $DownloadTemp = Join-Path $TestDrive 'phase2-download.msi'
      Mock New-TempFile -ModuleName WinGetManifestUpdate { $DownloadTemp }
      $DownloadState = @{ Attempts = 0 }
      $Downloader = {
        param($Uri, $DestinationPath)
        $DownloadState.Attempts++
        if ($DownloadState.Attempts -eq 1) {
          [IO.File]::WriteAllBytes($DestinationPath, [byte[]]@(1, 2, 3))
          throw 'Transient network interruption.'
        }
        [IO.File]::Copy($PayloadPath, $DestinationPath, $true)
        [pscustomobject]@{ DestinationPath = $DestinationPath; HttpStatusCode = 200; BytesDownloaded = $PayloadBytes.Length; IsComplete = $true }
      }.GetNewClosure()

      {
        Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($Entry) `
          -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy Full `
          -Services @{ 'WinGet.Update.Partial' = $Service; 'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $Downloader } } `
          -PartialObservations $Phase1Evidence `
          -Logger {}
      } | Should -Throw '*Transient network interruption*'
      Test-Path -LiteralPath $DownloadTemp | Should -BeFalse
      $Manifest.Installers[0].ProductCode | Should -BeExactly $OldProduct
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly

      # Phase 2b: Retry succeeds, verifies SHA-256, binds Phase 1 observation, and preserves Transport counters.
      $Phase2Evidence = [Collections.Generic.List[object]]::new()
      $Phase2 = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy Full `
        -Services @{ 'WinGet.Update.Partial' = $Service; 'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $Downloader } } `
        -PartialObservations $Phase1Evidence `
        -InstallerAnalysisEvidence $Phase2Evidence `
        -Logger {}

      $Phase2.Installers[0].ProductCode | Should -BeExactly $NewProduct
      $Phase2.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $NewUpgrade
      $Phase2.Installers[0].AppsAndFeaturesEntries[0].DisplayName | Should -BeExactly 'Custom ARP'
      $Phase2.Installers[0].InstallerSha256 | Should -BeExactly $PayloadSha256
      $Phase2Evidence.Count | Should -Be 1
      $Phase2Evidence[0].ArtifactVerified | Should -BeTrue
      $Phase2Evidence[0].WholeFileVerified | Should -BeTrue
      $Phase2Evidence[0].Binding.Status | Should -BeExactly 'Bound'
      $Phase2Evidence[0].Binding.Bound | Should -BeTrue
      $Phase2Evidence[0].Binding.WholeFileVerified | Should -BeTrue
      $Phase2Evidence[0].SourceIdentity | Should -BeExactly $Phase1Evidence[0].SourceIdentity
      $Phase2Evidence[0].MemberIdentity.Digest | Should -BeExactly $Phase1Evidence[0].MemberIdentity.Digest
      $Phase2Evidence[0].Transport.Requests | Should -Be $Phase1Evidence[0].Transport.Requests
      $Phase2Evidence[0].Transport.ResponseBodyBytes | Should -Be $Phase1Evidence[0].Transport.ResponseBodyBytes
      $FixtureServer.Requests.Count | Should -Be $LoopbackRequestsAfterPhase1
      Test-Path -LiteralPath $DownloadTemp | Should -BeFalse
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly

      # Phase 2 rejection: supplying Phase 1's observation for a different source URL rejects binding and preserves old identity.
      $OtherEntry = [ordered]@{ InstallerUrl = 'https://example.test/2.0/different-source.msi'; InstallerSha256 = $PayloadSha256; ReleaseDate = '2026-12-06' }
      $RejectEvidence = [Collections.Generic.List[object]]::new()
      $RejectLogs = [Collections.Generic.List[string]]::new()
      $Rejected = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($OtherEntry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -InstallerFiles @{ $OtherEntry.InstallerUrl = $PayloadPath } `
        -Services @{ 'WinGet.Update.Partial' = $Service } `
        -PartialObservations $Phase1Evidence `
        -InstallerAnalysisEvidence $RejectEvidence `
        -Logger { param($Message, $Level) $RejectLogs.Add($Message) }

      $Rejected.Installers[0].ProductCode | Should -BeExactly $OldProduct
      $Rejected.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
      $RejectEvidence[0].ArtifactVerified | Should -BeFalse
      $RejectEvidence[0].WholeFileVerified | Should -BeFalse
      $RejectEvidence[0].Binding.Status | Should -BeExactly 'Rejected'
      $RejectEvidence[0].Binding.Reason | Should -BeExactly 'SourceIdentityMismatch'
      $RejectEvidence[0].QualifiedFields | Should -BeNullOrEmpty
      ($RejectLogs -join "`n") | Should -Match 'SourceIdentityMismatch'
    } finally { $FixtureServer.Dispose() }
  }

  It 'never promotes nested wrapper codes in two-phase Update-WinGetManifest binding' {
    $FixtureServer = [Dumplings.Tests.HttpRangeFixture]::FromFile('Valid', $PayloadPath)
    try {
      $Url = $FixtureServer.Url
      $OldArpProduct = '{55555555-5555-5555-5555-555555555555}'
      $Old = [ordered]@{
        Architecture           = 'x64'
        InstallerType          = 'burn'
        InstallerUrl           = 'https://example.test/1.0/bundle.exe'
        InstallerSha256        = 'B' * 64
        ProductCode            = $OldProduct
        AppsAndFeaturesEntries = @([ordered]@{ ProductCode = $OldArpProduct; UpgradeCode = $OldUpgrade })
      }
      $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.WrapperTwoPhase' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($Old) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Test'; Publisher = 'Test' })
      $Entry = [ordered]@{ InstallerUrl = $Url; InstallerSha256 = $PayloadSha256; ReleaseDate = '2026-12-06' }
      $BurnFamily = New-BindingTestFamily -Id burn -Fields Msi -Read {
        param($Stream, $Options)
        $Stream.Position = 0
        $Buf = [byte[]]::new(8)
        $null = $Stream.Read($Buf, 0, $Buf.Length)
        [pscustomobject]@{
          Status            = 'Complete'
          EvidenceOnly      = $true
          WholeFileVerified = $false
          RequestedFields   = [string[]]@('Msi')
          ObtainedFields    = [string[]]@('Msi')
          UnavailableFields = [string[]]@()
          Selection         = [pscustomobject]@{ ContainerId = 'WixAttachedContainer'; PayloadId = 'core_AllUsers'; SourceName = 'a0'; FilePath = 'core.msi'; Acquisition = 'DecodedCabinetMember'; DecodedLength = 1024L }
          Metadata          = @{ Msi = (& $Options.ReadMsi) }
        }
      }
      $BurnRegistry = New-InstallerFamilyRegistry -Plugin @($BurnFamily)
      $Service = New-WinGetPartialInstallerService -Registry $BurnRegistry -Family burn -Options @{
        ContainerId = 'WixAttachedContainer'
        PayloadId   = 'core_AllUsers'
        ReadMsi     = { [pscustomobject]@{ Status = 'Complete'; Metadata = @{ Properties = @{ ProductCode = $NewProduct; UpgradeCode = $NewUpgrade } } } }.GetNewClosure()
      } -OpenStream {
        param($Uri)
        New-WinGetHttpRangeStream -Uri $Uri -MaxBytes 1MB -MaxRequests 16 -TimeoutSec 15 -BlockSize 1024 -RecordRanges
      }

      Mock Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate {}
      Mock Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate { throw 'No full parser.' }

      $Phase1Evidence = [Collections.Generic.List[object]]::new()
      $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -Services @{ 'WinGet.Update.Partial' = $Service } -InstallerAnalysisEvidence $Phase1Evidence -Logger {}

      $Phase2Evidence = [Collections.Generic.List[object]]::new()
      $Phase2 = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -InstallerFiles @{ $Url = $PayloadPath } `
        -Services @{ 'WinGet.Update.Partial' = $Service } `
        -PartialObservations $Phase1Evidence -InstallerAnalysisEvidence $Phase2Evidence -Logger {}

      $Phase2.Installers[0].ProductCode | Should -BeExactly $OldProduct
      $Phase2.Installers[0].AppsAndFeaturesEntries[0].ProductCode | Should -BeExactly $OldArpProduct
      $Phase2.Installers[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly $OldUpgrade
      $Phase2Evidence[0].Binding.Status | Should -BeExactly 'Bound'
      $Phase2Evidence[0].Binding.Bound | Should -BeTrue
      $Phase2Evidence[0].Binding.WholeFileVerified | Should -BeTrue
      $Phase2Evidence[0].Binding.EvidenceOnly | Should -BeTrue
      $Phase2Evidence[0].QualifiedFields | Should -BeNullOrEmpty
      $Phase2Evidence[0].Transport.Requests | Should -Be $Phase1Evidence[0].Transport.Requests
    } finally { $FixtureServer.Dispose() }
  }

  It 'binds direct MSIX SignatureSha256 only after complete file verification and rejects unbound CachedOnly binding' {
    $FixtureServer = [Dumplings.Tests.HttpRangeFixture]::FromFile('Valid', $PayloadPath)
    try {
      $Url = $FixtureServer.Url
      $OldSig = 'B' * 64
      $NewSig = 'C' * 64
      $Old = [ordered]@{
        Architecture      = 'x64'
        InstallerType     = 'msix'
        InstallerUrl      = 'https://example.test/1.0/app.msix'
        InstallerSha256   = 'D' * 64
        SignatureSha256   = $OldSig
        PackageFamilyName = 'Contoso.App_1234567890abc'
      }
      $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.MsixTwoPhase' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($Old) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Test'; Publisher = 'Test' })
      $Entry = [ordered]@{ InstallerUrl = $Url; InstallerSha256 = $PayloadSha256; ReleaseDate = '2026-12-06' }
      $MsixFamily = New-BindingTestFamily -Id msix -Fields SignatureSha256 -Read {
        param($Stream, $Options)
        $Stream.Position = 0
        $Buf = [byte[]]::new(8)
        $null = $Stream.Read($Buf, 0, $Buf.Length)
        [pscustomobject]@{
          Status            = 'Complete'
          EvidenceOnly      = $true
          WholeFileVerified = $false
          SourceRange       = [pscustomobject]@{ Offset = 0L; Length = [long]$Stream.Length }
          RequestedFields   = [string[]]@('SignatureSha256')
          ObtainedFields    = [string[]]@('SignatureSha256')
          UnavailableFields = [string[]]@()
          Metadata          = @{ SignatureSha256 = $NewSig }
        }
      }.GetNewClosure()
      $MsixRegistry = New-InstallerFamilyRegistry -Plugin @($MsixFamily)
      $Service = New-WinGetPartialInstallerService -Registry $MsixRegistry -OpenStream {
        param($Uri)
        New-WinGetHttpRangeStream -Uri $Uri -MaxBytes 1MB -MaxRequests 16 -TimeoutSec 15 -BlockSize 1024 -RecordRanges
      }

      Mock Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate {}
      Mock Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate { throw 'No full parser.' }

      # Phase 1: Remote observation stays evidence-only.
      $Phase1Evidence = [Collections.Generic.List[object]]::new()
      $Phase1 = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -Services @{ 'WinGet.Update.Partial' = $Service } -InstallerAnalysisEvidence $Phase1Evidence -Logger {}
      $Phase1.Installers[0].SignatureSha256 | Should -BeExactly $OldSig
      $Phase1Evidence[0].WholeFileVerified | Should -BeFalse

      # Attempt without local artifact under CachedOnly rejects binding without extra HTTP calls.
      $RequestsBefore = $FixtureServer.Requests.Count
      $NoFileEvidence = [Collections.Generic.List[object]]::new()
      $NoFile = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -Services @{ 'WinGet.Update.Partial' = $Service } `
        -PartialObservations $Phase1Evidence -InstallerAnalysisEvidence $NoFileEvidence -Logger {}
      $NoFile.Installers[0].SignatureSha256 | Should -BeExactly $OldSig
      $NoFileEvidence[0].Binding.Status | Should -BeExactly 'Rejected'
      $NoFileEvidence[0].Binding.Reason | Should -BeExactly 'ArtifactUnavailable'
      $NoFileEvidence[0].WholeFileVerified | Should -BeFalse
      $FixtureServer.Requests.Count | Should -Be $RequestsBefore

      # Phase 2: Complete local file binds and updates SignatureSha256 while preserving PackageFamilyName.
      $BoundEvidence = [Collections.Generic.List[object]]::new()
      $Bound = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -InstallerFiles @{ $Url = $PayloadPath } `
        -Services @{ 'WinGet.Update.Partial' = $Service } `
        -PartialObservations $Phase1Evidence -InstallerAnalysisEvidence $BoundEvidence -Logger {}
      $Bound.Installers[0].SignatureSha256 | Should -BeExactly $NewSig
      $Bound.Installers[0].PackageFamilyName | Should -BeExactly 'Contoso.App_1234567890abc'
      $BoundEvidence[0].Binding.Status | Should -BeExactly 'Bound'
      $BoundEvidence[0].WholeFileVerified | Should -BeTrue
      $BoundEvidence[0].QualifiedFields | Should -BeExactly @('SignatureSha256')
      $FixtureServer.Requests.Count | Should -Be $RequestsBefore
    } finally { $FixtureServer.Dispose() }
  }
}
