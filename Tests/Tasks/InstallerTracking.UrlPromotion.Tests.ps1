# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares setup variables across test blocks.')]
param()

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package, WinGet.Manifest
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Global -Force -ErrorAction Stop

  function Script:Get-BytesSha256 {
    param ([Parameter(Mandatory)][byte[]]$Bytes)
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
  }

  function Script:New-PromotionTask {
    param (
      [string]$Name = 'Contoso.Promote',
      [hashtable]$LastState = $null,
      [object[]]$Installers = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://cdn.example.test/latest/app.msi' }),
      [hashtable]$Config = @{},
      [hashtable]$Services = $null
    )
    $Dir = Join-Path $TestDrive ("promo-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    [IO.File]::WriteAllText((Join-Path $Dir 'Script.ps1'), 'param($Context)')
    $Cfg = [ordered]@{ Type = 'PackageTask'; StateFormat = 2; WinGetIdentifier = $Name }
    foreach ($K in $Config.Keys) { $Cfg[$K] = $Config[$K] }
    $Props = @{
      Name   = $Name
      Path   = $Dir
      Config = $Cfg
    }
    if ($null -ne $Services) { $Props['Services'] = $Services }
    $Ctx = New-DumplingsPackageTaskContext -Properties $Props
    if ($null -ne $LastState) {
      $Ctx.LastState = Copy-Object $LastState
      $Ctx.Status.Clear()
    }
    $Ctx.CurrentState = [ordered]@{
      Version   = $null
      Installer = @($Installers | ForEach-Object { Copy-Object $_ })
      Locale    = @()
    }
    return $Ctx
  }

  function Script:New-MinimalWinGetManifest {
    param (
      [string]$Id = 'Contoso.Promote',
      [string]$Version = '1.0.0',
      [string[]]$Urls = @('https://cdn.example.test/releases/1.0.0/app.msi')
    )
    $Rows = [Collections.IDictionary[]]@(foreach ($u in $Urls) {
        [ordered]@{ Architecture = 'x64'; InstallerType = 'msi'; InstallerUrl = $u; InstallerSha256 = ('A' * 64) }
      })
    New-WinGetManifestModel -PackageIdentifier $Id -PackageVersion $Version -ManifestVersion '1.10.0' `
      -InstallerDefaults ([ordered]@{}) -Installers $Rows `
      -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Contoso'; PackageName = 'Promote'; License = 'MIT'; ShortDescription = 'Test' }) `
      -Localizations @() -SourceFormat Memory
  }

  function Script:New-MockNetHandlers {
    $Probe = {
      param($Uri, $Opts)
      $Key = [string]$Uri
      $Global:PromoProbeCalls.Add($Key)
      $Hdrs = if ($Global:PromoProbeHeaders.ContainsKey($Key)) { $Global:PromoProbeHeaders[$Key] } else { @{} }
      @{ StatusCode = 200; Headers = $Hdrs; RequestUri = $Key }
    }
    $Download = {
      param($Uri, $Dest, $Opts)
      $Key = [string]$Uri
      $Global:PromoDownloadCalls.Add($Key)
      $Global:PromoDownloadHeaders[$Key] = if ($null -ne $Opts -and $Opts.Contains('Headers') -and $null -ne $Opts.Headers) {
        Copy-Object $Opts.Headers
      } else {
        @{}
      }
      if (-not $Global:PromoPayloads.ContainsKey($Key)) { throw "Unexpected download URL: $Key" }
      [IO.File]::WriteAllBytes($Dest, $Global:PromoPayloads[$Key])
      $Hdrs = if ($Global:PromoGetHeaders.ContainsKey($Key)) { $Global:PromoGetHeaders[$Key] } else { @{} }
      @{
        Path     = $Dest
        OwnsFile = $true
        Response = @{ StatusCode = 200; Headers = $Hdrs; RequestUri = $Key }
      }
    }
    return @{ Probe = $Probe; Download = $Download }
  }
}

Describe 'Stage 2B URL Promotion (ResolveInstallerUrl), Verification Lifecycle, and CheckedTracking' -Tag Unit, Offline {
  BeforeEach {
    $Script:SavedPref = $Global:DumplingsPreference
    $Global:DumplingsPreference = [ordered]@{
      EnableWrite           = $true
      EnableMessage         = $true
      EnableSubmit          = $false
      Force                 = $false
      Dry                   = $false
      SkipInstallerAnalysis = $true
    }
    $Global:PromoPayloads = @{}
    $Global:PromoProbeHeaders = @{}
    $Global:PromoGetHeaders = @{}
    $Global:PromoProbeCalls = [Collections.Generic.List[string]]::new()
    $Global:PromoDownloadCalls = [Collections.Generic.List[string]]::new()
    $Global:PromoDownloadHeaders = @{}
    $Global:PromoResolveCalls = [Collections.Generic.List[string]]::new()
    $Global:PromoReadVersionCalls = [Collections.Generic.List[string]]::new()
    $Global:PromoMessageCalls = 0
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { $Global:PromoMessageCalls++; [pscustomobject]@{ Id = "mock-$($Global:PromoMessageCalls)"; Pending = $false } }
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication { [pscustomobject]@{ Submitted = $true } }
  }

  AfterEach {
    $Global:DumplingsPreference = $Script:SavedPref
  }

  Context 'Authoritative verification lifecycle and downstream consumers' {
    It 'completes state write, message, and Update-WinGetManifest with promoted probe + destination registrations without obsolete probe errors' {
      $ProbeUrl = 'https://cdn.example.test/latest/jdk.msi'
      $DestUrl = 'https://cdn.example.test/archive/25.0.5/jdk-25.0.5.msi'
      $BytesV2 = [Text.Encoding]::UTF8.GetBytes('oracle-jdk-25.0.5')
      $ShaV2 = Get-BytesSha256 $BytesV2
      $Global:PromoPayloads[$ProbeUrl] = $BytesV2
      $Global:PromoPayloads[$DestUrl] = $BytesV2
      $Net = New-MockNetHandlers

      $LastState = [ordered]@{
        Version   = '25.0.4'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://cdn.example.test/archive/25.0.4/jdk-25.0.4.msi'; InstallerSha256 = ('B' * 64) })
        Locale    = @()
      }
      $Task = New-PromotionTask -Name 'Oracle.JDK.Test' -LastState $LastState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        # Task-level enforced probe verification (simulating Oracle latest.msi.sha256).
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $ProbeUrl -ExpectedHash $ShaV2 -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'

        $Opts = @{
          Validator           = 'Value'
          ValidatorValue      = $ShaV2
          Download            = $Net.Download
          RequestKey          = 'oracle-v1'
          ReadVersion         = { param($Path, $Inst) '25.0.5' }
          ResolveInstallerUrl = {
            param($Version, $RealVersion, $Installer, $Path)
            $Global:PromoResolveCalls.Add("$Version|$($null -ne $Path)")
            @{
              InstallerUrl                           = "https://cdn.example.test/archive/$Version/jdk-$Version.msi"
              Verification                           = @{ ExpectedHash = $ShaV2; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
              ReuseProbeOnMatchingDestinationChecksum = $true
            }
          }.GetNewClosure()
        }

        $Update = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Opts
        $Update.Outcome | Should -BeExactly 'Updated'
        $Update.ShouldWrite | Should -BeTrue
        $Update.ShouldMessage | Should -BeTrue
        $Update.ShouldSubmit | Should -BeTrue
        $Update.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
        $Update.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $ShaV2
        $Global:PromoDownloadCalls.Count | Should -Be 1 # Path A zero-redownload

        # Actual Complete-DumplingsTaskUpdate -> writes state & queues message cleanly!
        Complete-DumplingsTaskUpdate -Context $Task -Update $Update
        $Task.SnapshotId | Should -Not -BeNullOrEmpty
        $Global:PromoMessageCalls | Should -Be 1
        # Authoritative registry replacement: probe URL removed, ONLY destination URL remains!
        $Task.InstallerVerifications.Keys | Should -Be @($DestUrl)
        $Task.CurrentState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl

        # Actual Update-WinGetManifest consumer runs cleanly against authoritative verifications & cached file!
        $BaseManifest = New-MinimalWinGetManifest -Id 'Oracle.JDK.Test' -Version '25.0.4' -Urls @('https://cdn.example.test/archive/25.0.4/jdk-25.0.4.msi')
        $UpdatedManifest = Update-WinGetManifest -Manifest $BaseManifest -PackageVersion $Task.CurrentState.Version `
          -InstallerEntries $Task.CurrentState.Installer -InstallerFiles $Task.InstallerFiles `
          -InstallerFileEvidence $Task.InstallerFileEvidence -InstallerVerifications $Task.InstallerVerifications `
          -TaskRootPath $Task.Path -SkipInstallerAnalysis
        $UpdatedManifest.PackageVersion | Should -BeExactly '25.0.5'
        $UpdatedManifest.Installers[0].InstallerUrl | Should -BeExactly $DestUrl
        $UpdatedManifest.Installers[0].InstallerSha256 | Should -BeExactly $ShaV2
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'clears Context.InstallerVerifications to empty when probe verification is satisfied and destination is unprotected' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/app-2.0.0.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('unprotected-dest-payload')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Net = New-MockNetHandlers

      $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $ProbeUrl -ExpectedHash $Sha -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'
        $Update = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator           = 'Value'
          ValidatorValue      = $Sha
          Download            = $Net.Download
          RequestKey          = 'rk'
          ReadVersion         = { '2.0.0' }
          ResolveInstallerUrl = { param($v) "https://cdn.example.test/archive/$v/app-$v.msi" }
        }
        Complete-DumplingsTaskUpdate -Context $Task -Update $Update
        $Task.InstallerVerifications.Count | Should -Be 0
        $Task.CurrentState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'rejects post-check mutated or newly added probe registration in Complete-DumplingsTaskUpdate' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/app-2.0.0.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('tamper-probe-reg')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Net = New-MockNetHandlers

      $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $ProbeUrl -ExpectedHash $Sha -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'
        $Update = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator           = 'Value'
          ValidatorValue      = $Sha
          Download            = $Net.Download
          RequestKey          = 'rk'
          ReadVersion         = { '2.0.0' }
          ResolveInstallerUrl = { param($v) "https://cdn.example.test/archive/$v/app-$v.msi" }
        }
        # Mutate the probe registration after Get-DumplingsTaskUpdate!
        $Task.InstallerVerifications[$ProbeUrl] = [ordered]@{ ExpectedHash = ('F' * 64); ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
        { Complete-DumplingsTaskUpdate -Context $Task -Update $Update } | Should -Throw '*modified or downgraded after the check*'
      } finally { $Task.ArtifactOwner.Dispose() }
    }
  }

  Context 'Fast-match policy reconstruction, mixed multi-row releases, and -ForceSubmit guard' {
    It 'reconstructs destination policy and excludes satisfied fast-matched probe registration in a mixed 2-row release' {
      $ProbeA = 'https://cdn.example.test/latest/a.msi'
      $DestA = 'https://cdn.example.test/archive/2.0.0/a.msi'
      $ProbeB = 'https://cdn.example.test/latest/b.msi'
      $BytesA = [Text.Encoding]::UTF8.GetBytes('row-a-v2')
      $ShaA = Get-BytesSha256 $BytesA
      $BytesB1 = [Text.Encoding]::UTF8.GetBytes('row-b-v2-old')
      $BytesB2 = [Text.Encoding]::UTF8.GetBytes('row-b-v2-new')

      $Global:PromoPayloads[$ProbeA] = $BytesA
      $Global:PromoPayloads[$DestA] = $BytesA
      $Global:PromoPayloads[$ProbeB] = $BytesB1
      $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"a-1"') }
      $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"a-1"') }
      $Global:PromoProbeHeaders[$ProbeB] = @{ ETag = @('"b-1"') }
      $Global:PromoGetHeaders[$ProbeB] = @{ ETag = @('"b-1"') }
      $Net = New-MockNetHandlers

      $Installers = @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $ProbeB }
      )
      $ResolveA = {
        param($Version, $RealVersion, $Installer, $Path)
        $Global:PromoResolveCalls.Add("A:$Version|$($null -ne $Path)")
        @{
          InstallerUrl                           = "https://cdn.example.test/archive/$Version/a.msi"
          Verification                           = @{ ExpectedHash = $ShaA; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
          ReuseProbeOnMatchingDestinationChecksum = $true
        }
      }.GetNewClosure()

      $Task1 = New-PromotionTask -Installers $Installers
      try {
        Register-DumplingsInstallerVerification -Context $Task1 -InstallerUrl $ProbeA -ExpectedHash $ShaA -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'
        $Opts = @{
          Validator   = 'ETag'
          Probe       = $Net.Probe
          Download    = $Net.Download
          RequestKey  = 'mixed-rk'
          ReadVersion = { '2.0.0' }
          Installers  = @(
            @{ InstallerIndex = 0; ResolveInstallerUrl = $ResolveA }
            @{ InstallerIndex = 1 }
          )
        }
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        $U1.Outcome | Should -BeExactly 'New'
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # Poll 2: row A fast-matches (ETag unchanged, promoted with DestinationVerificationPolicyDigest),
        # while row B changes bytes -> decision has effects (Rebuilt)!
        $Global:PromoPayloads[$ProbeB] = $BytesB2
        $Global:PromoProbeHeaders[$ProbeB] = @{ ETag = @('"b-2"') }
        $Global:PromoGetHeaders[$ProbeB] = @{ ETag = @('"b-2"') }
        $Global:PromoDownloadCalls.Clear()
        $Global:PromoResolveCalls.Clear()

        $Task2 = New-PromotionTask -LastState $Task1.CurrentState -Installers $Installers
        try {
          Register-DumplingsInstallerVerification -Context $Task2 -InstallerUrl $ProbeA -ExpectedHash $ShaA -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'Rebuilt'
          $U2.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestA
          $U2.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $ShaA
          $U2.ResolvedVerifications.Keys | Should -Be @($DestA)
          $U2.SatisfiedProbeVerifications.Keys | Should -Be @($ProbeA)
          # Row A did NOT re-download ProbeA; it downloaded only ProbeB and reconstructed & verified DestA!
          $Global:PromoDownloadCalls | Should -Not -Contain $ProbeA
          $Global:PromoDownloadCalls | Should -Contain $ProbeB
          $Global:PromoDownloadCalls | Should -Contain $DestA
          $Global:PromoResolveCalls.Count | Should -Be 1

          Complete-DumplingsTaskUpdate -Context $Task2 -Update $U2
          $Task2.InstallerVerifications.Keys | Should -Be @($DestA)
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'reconstructs destination policy on single-row protected EvidenceChanged and rejects silent drop or downgrade to Warn' {
      $ProbeUrl = 'https://cdn.example.test/latest/jdk.msi'
      $DestUrl = 'https://cdn.example.test/archive/25.0.5/jdk.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('jdk-protected-ev')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Net = New-MockNetHandlers

      $Global:DestPolicyMode = 'Enforce'
      $Global:IncludeDestVer = $true
      $Opts = @{
        Validator           = 'ETag'
        Probe               = $Net.Probe
        Download            = $Net.Download
        RequestKey          = 'ev-rk'
        ReadVersion         = { '25.0.5' }
        ResolveInstallerUrl = {
          param($v)
          $Global:PromoResolveCalls.Add("resolve:$v")
          if (-not $Global:IncludeDestVer) { return "https://cdn.example.test/archive/$v/jdk.msi" }
          @{
            InstallerUrl                           = "https://cdn.example.test/archive/$v/jdk.msi"
            Verification                           = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = $Global:DestPolicyMode }
            ReuseProbeOnMatchingDestinationChecksum = ($Global:DestPolicyMode -ceq 'Enforce')
          }
        }.GetNewClosure()
      }

      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # Poll 2: ETag rotates with identical bytes -> EvidenceChanged (ShouldWrite = $true), must reconstruct destination policy!
        $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e2"') }
        $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e2"') }
        $Global:PromoResolveCalls.Clear()

        $Task2 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'EvidenceChanged'
          $U2.ResolvedVerifications.Keys | Should -Be @($DestUrl)
          $Global:PromoResolveCalls.Count | Should -Be 1
          Complete-DumplingsTaskUpdate -Context $Task2 -Update $U2
        } finally { $Task2.ArtifactOwner.Dispose() }

        # Silent drop (resolver returns URL without Verification) must fail closed!
        $Global:IncludeDestVer = $false
        $TaskDrop = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskDrop -InstallerTracking $Opts } | Should -Throw '*previously enforced destination verification*'
        } finally { $TaskDrop.ArtifactOwner.Dispose() }

        # Downgrade to Mode = 'Warn' must also fail closed!
        $Global:IncludeDestVer = $true
        $Global:DestPolicyMode = 'Warn'
        $TaskWarn = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskWarn -InstallerTracking $Opts } | Should -Throw '*previously enforced destination verification*'
        } finally { $TaskWarn.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'fails closed on -ForceSubmit against an Unchanged promoted fast-matched release unless matching Enforce destination spec is present' {
      $ProbeUrl = 'https://cdn.example.test/latest/jdk.msi'
      $DestUrl = 'https://cdn.example.test/archive/25.0.5/jdk.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('jdk-forcesubmit')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Net = New-MockNetHandlers

      $Opts = @{
        Validator           = 'ETag'
        Probe               = $Net.Probe
        Download            = $Net.Download
        RequestKey          = 'fs-rk'
        ReadVersion         = { '25.0.5' }
        ResolveInstallerUrl = {
          param($v)
          @{
            InstallerUrl                           = "https://cdn.example.test/archive/$v/jdk.msi"
            Verification                           = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
            ReuseProbeOnMatchingDestinationChecksum = $true
          }
        }.GetNewClosure()
      }

      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # Poll 2: Unchanged fast-match (0 downloads, 0 resolver calls) -> -ForceSubmit without destination spec must fail closed!
        $Global:PromoDownloadCalls.Clear()
        $Global:PromoResolveCalls.Clear()
        $Task2 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'Unchanged'
          $Global:PromoDownloadCalls.Count | Should -Be 0
          { Complete-DumplingsTaskUpdate -Context $Task2 -Update $U2 -ForceSubmit } | Should -Throw '*Cannot -ForceSubmit a promoted fast-matched release*'

          # Downgraded to Mode = 'Warn' must STILL fail closed!
          Register-DumplingsInstallerVerification -Context $Task2 -InstallerUrl $DestUrl -ExpectedHash $Sha -ChecksumAlgorithm 'SHA256' -Mode 'Warn'
          { Complete-DumplingsTaskUpdate -Context $Task2 -Update $U2 -ForceSubmit } | Should -Throw '*Cannot -ForceSubmit a promoted fast-matched release*'

          # Wrong PolicyDigest (different ExpectedHash) must STILL fail closed!
          $Task2.InstallerVerifications.Clear()
          Register-DumplingsInstallerVerification -Context $Task2 -InstallerUrl $DestUrl -ExpectedHash ('C' * 64) -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'
          { Complete-DumplingsTaskUpdate -Context $Task2 -Update $U2 -ForceSubmit } | Should -Throw '*Cannot -ForceSubmit a promoted fast-matched release*'
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }
  }

  Context 'Unpromoted fast-match delayed promotion, NotifyOnChanged, and OlderLastModified retry' {
    It 'retries ResolveInstallerUrl on unpromoted ETag fast-match, promotes silently with NotifyOnChanged=$false, and validates strict boolean' {
      $ProbeUrl = 'https://cdn.example.test/latest/ec2.msi'
      $DestUrl = 'https://cdn.example.test/2.6.0/ec2.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('ec2-launch-2.6.0')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"ec2-1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"ec2-1"') }
      $Net = New-MockNetHandlers

      # Strict boolean validation on NotifyOnChanged.
      $TaskBad = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskBad -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '2.6.0' }; NotifyOnChanged = 'false' } } | Should -Throw '*must be a boolean*'
        { Get-DumplingsTaskUpdate -Context $TaskBad -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '2.6.0' }; NotifyOnChanged = $null } } | Should -Throw '*must be a boolean*'
        { Get-DumplingsTaskUpdate -Context $TaskBad -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '2.6.0' }; Installers = @(@{ InstallerIndex = 0; NotifyOnChanged = $false }) } } | Should -Throw '*Unknown per-installer tracking option*'
      } finally { $TaskBad.ArtifactOwner.Dispose() }

      $Global:ArchiveReady = $false
      $Opts = @{
        Validator           = 'ETag'
        NotifyOnChanged     = $false
        Probe               = $Net.Probe
        Download            = $Net.Download
        RequestKey          = 'ec2-rk'
        ReadVersion         = { '2.6.0' }
        ResolveInstallerUrl = {
          param($v, $rv, $inst, $path)
          $Global:PromoResolveCalls.Add("$v|$($null -ne $path)")
          if ($Global:ArchiveReady) { return "https://cdn.example.test/$v/ec2.msi" }
          return $null
        }
      }

      # Poll 1: archive not ready -> stays unpromoted at /latest/.
      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        $U1.Outcome | Should -BeExactly 'New'
        $U1.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $ProbeUrl
        @($U1.CandidateState.InstallerTracking.Artifacts.Values)[0].Promoted | Should -BeFalse
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # Poll 2: ETag unchanged, archive still 404 -> 0 probe downloads, Unchanged!
        $Global:PromoDownloadCalls.Clear()
        $Task2 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'Unchanged'
          $Global:PromoDownloadCalls.Count | Should -Be 0
        } finally { $Task2.ArtifactOwner.Dispose() }

        # Poll 3: ETag unchanged, archive appears -> 0 probe downloads, Path B downloads archive, promotes with NotifyOnChanged = $false!
        $Global:ArchiveReady = $true
        $Global:PromoDownloadCalls.Clear()
        $Global:PromoMessageCalls = 0
        $Task3 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $U3 = Get-DumplingsTaskUpdate -Context $Task3 -InstallerTracking $Opts
          $U3.Outcome | Should -BeExactly 'Changed'
          $U3.ShouldWrite | Should -BeTrue
          $U3.ShouldMessage | Should -BeFalse
          $U3.ShouldSubmit | Should -BeFalse
          $U3.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
          $U3.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Sha
          @($U3.CandidateState.InstallerTracking.Artifacts.Values)[0].Promoted | Should -BeTrue
          $Global:PromoDownloadCalls | Should -Be @($DestUrl)
          Complete-DumplingsTaskUpdate -Context $Task3 -Update $U3
          $Global:PromoMessageCalls | Should -Be 0

          # Poll 4: Now promoted and ETag unchanged -> 0 downloads AND 0 resolver calls!
          $Global:PromoDownloadCalls.Clear()
          $Global:PromoResolveCalls.Clear()
          $Task4 = New-PromotionTask -LastState $Task3.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
          try {
            $U4 = Get-DumplingsTaskUpdate -Context $Task4 -InstallerTracking $Opts
            $U4.Outcome | Should -BeExactly 'Unchanged'
            $Global:PromoDownloadCalls.Count | Should -Be 0
            $Global:PromoResolveCalls.Count | Should -Be 0
          } finally { $Task4.ArtifactOwner.Dispose() }
        } finally { $Task3.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'retries unpromoted LastModified fast-match to promote when archive becomes available' {
      $ProbeUrl = 'https://cdn.example.test/latest/freedom.exe'
      $DestUrl = 'https://cdn.example.test/archive/2.10.0/freedom.exe'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('freedom-2.10.0')
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @('Tue, 22 Sep 2026 10:00:00 GMT') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ 'Last-Modified' = @('Tue, 22 Sep 2026 10:00:00 GMT') }
      $Net = New-MockNetHandlers

      $Global:ArchiveReady = $false
      $Opts = @{
        Validator             = 'LastModified'
        SkipOlderLastModified = $true
        NotifyOnChanged       = $false
        Probe                 = $Net.Probe
        Download              = $Net.Download
        RequestKey            = 'lm-rk'
        ReadVersion           = { '2.10.0' }
        ResolveInstallerUrl   = { param($v) if ($Global:ArchiveReady) { "https://cdn.example.test/archive/$v/freedom.exe" } else { $null } }
      }
      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        $Global:ArchiveReady = $true
        $Global:PromoDownloadCalls.Clear()
        $Task2 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'Changed'
          $U2.ShouldMessage | Should -BeFalse
          $U2.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
          $Global:PromoDownloadCalls | Should -Be @($DestUrl)
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'handles 360.NamiAI legacy unpromoted OlderLastModified retry preserving timestamp watermark, tracked retry, promoted veto, and multi-row veto' {
      $ProbeUrl = 'https://cdn.example.test/latest/namiai.exe'
      $DestUrl = 'https://cdn.example.test/archive/3.1.0/namiai.exe'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('namiai-3.1.0')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $PriorTs = 'Fri, 12 Jun 2026 07:55:43 GMT'
      $RegressedTs = 'Fri, 12 Jun 2026 07:55:25 GMT'
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
      $Net = New-MockNetHandlers

      # Legacy snapshot matching 360.NamiAI (Mode = false, LastModified = PriorTs, top-level InstallerSha256).
      $LegacyLast = [ordered]@{
        Version         = '3.1.0'
        Installer       = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        Locale          = @()
        Mode            = $false
        LastModified    = $PriorTs
        InstallerSha256 = $Sha
      }

      # 1. Legacy unpromoted OlderLastModified when archive is still 404 -> OlderLastModified, 0 downloads.
      $Global:ArchiveReady = $false
      $OptsLegacy = @{
        Validator             = 'LastModified'
        SkipOlderLastModified = $true
        NotifyOnChanged       = $false
        Probe                 = $Net.Probe
        Download              = $Net.Download
        RequestKey            = 'nami-rk'
        ReadVersion           = { '3.1.0' }
        LegacyBaseline        = @(@{ Architecture = 'x64'; Validator = 'LastModified'; Values = @($PriorTs); Sha256 = $Sha; Promoted = $false })
        ResolveInstallerUrl   = { param($v) if ($Global:ArchiveReady) { "https://cdn.example.test/archive/$v/namiai.exe" } else { $null } }
      }
      $TaskL1 = New-PromotionTask -Name '360.NamiAI' -LastState $LegacyLast -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $UL1 = Get-DumplingsTaskUpdate -Context $TaskL1 -InstallerTracking $OptsLegacy
        $UL1.Outcome | Should -BeExactly 'OlderLastModified'
        $UL1.Accepted | Should -BeFalse
        $Global:PromoDownloadCalls.Count | Should -Be 0
      } finally { $TaskL1.ArtifactOwner.Dispose() }

      # 2. Legacy unpromoted OlderLastModified when archive appears -> promotes via Path B & preserves PRIOR timestamp watermark!
      $Global:ArchiveReady = $true
      $Global:PromoDownloadCalls.Clear()
      $TaskL2 = New-PromotionTask -Name '360.NamiAI' -LastState $LegacyLast -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $UL2 = Get-DumplingsTaskUpdate -Context $TaskL2 -InstallerTracking $OptsLegacy
        $UL2.Outcome | Should -BeExactly 'Changed'
        $UL2.ShouldWrite | Should -BeTrue
        $UL2.ShouldMessage | Should -BeFalse
        $UL2.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
        $RecL2 = @($UL2.CandidateState.InstallerTracking.Artifacts.Values)[0]
        $RecL2.Promoted | Should -BeTrue
        $RecL2.LastAcceptedLastModified | Should -BeExactly '2026-06-12T07:55:43.0000000+00:00'
        $RecL2.AcceptedValues | Should -Contain '2026-06-12T07:55:43.0000000+00:00'
        $RecL2.AcceptedValues | Should -Not -Contain '2026-06-12T07:55:25.0000000+00:00'
        $Global:PromoDownloadCalls | Should -Be @($DestUrl)
        Complete-DumplingsTaskUpdate -Context $TaskL2 -Update $UL2

        # 3. Already-promoted single-row OlderLastModified -> immediate veto (0 downloads, 0 resolver calls, no demotion!).
        $Global:PromoDownloadCalls.Clear()
        $Global:PromoResolveCalls.Clear()
        $OptsTrackedPromoted = @{
          Validator             = 'LastModified'
          SkipOlderLastModified = $true
          NotifyOnChanged       = $false
          Probe                 = $Net.Probe
          Download              = $Net.Download
          RequestKey            = 'nami-rk'
          ReadVersion           = { '3.1.0' }
          ResolveInstallerUrl   = { param($v) $Global:PromoResolveCalls.Add($v); "https://cdn.example.test/archive/$v/namiai.exe" }
        }
        $TaskPromotedVeto = New-PromotionTask -Name '360.NamiAI' -LastState $TaskL2.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $UVeto = Get-DumplingsTaskUpdate -Context $TaskPromotedVeto -InstallerTracking $OptsTrackedPromoted
          $UVeto.Outcome | Should -BeExactly 'OlderLastModified'
          $Global:PromoDownloadCalls.Count | Should -Be 0
          $Global:PromoResolveCalls.Count | Should -Be 0
        } finally { $TaskPromotedVeto.ArtifactOwner.Dispose() }
      } finally { $TaskL2.ArtifactOwner.Dispose() }

      # 4. Tracked unpromoted OlderLastModified retry -> promotes while preserving prior timestamp watermark!
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:ArchiveReady = $false
      $OptsTracked = @{
        Validator             = 'LastModified'
        SkipOlderLastModified = $true
        NotifyOnChanged       = $false
        Probe                 = $Net.Probe
        Download              = $Net.Download
        RequestKey            = 'tracked-nami'
        ReadVersion           = { '3.1.0' }
        ResolveInstallerUrl   = { param($v) if ($Global:ArchiveReady) { "https://cdn.example.test/archive/$v/namiai.exe" } else { $null } }
      }
      $TaskT1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $UT1 = Get-DumplingsTaskUpdate -Context $TaskT1 -InstallerTracking $OptsTracked
        Complete-DumplingsTaskUpdate -Context $TaskT1 -Update $UT1

        $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
        $Global:ArchiveReady = $true
        $Global:PromoDownloadCalls.Clear()
        $TaskT2 = New-PromotionTask -LastState $TaskT1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $UT2 = Get-DumplingsTaskUpdate -Context $TaskT2 -InstallerTracking $OptsTracked
          $UT2.Outcome | Should -BeExactly 'Changed'
          $RecT2 = @($UT2.CandidateState.InstallerTracking.Artifacts.Values)[0]
          $RecT2.Promoted | Should -BeTrue
          $RecT2.LastAcceptedLastModified | Should -BeExactly '2026-06-12T07:55:43.0000000+00:00'
          $RecT2.AcceptedValues | Should -Not -Contain '2026-06-12T07:55:25.0000000+00:00'
        } finally { $TaskT2.ArtifactOwner.Dispose() }
      } finally { $TaskT1.ArtifactOwner.Dispose() }

      # 5. Multi-row release with OlderLastModified -> release-wide veto unconditionally (0 resolver calls)!
      $ProbeB = 'https://cdn.example.test/latest/namiai-arm64.exe'
      $Global:PromoPayloads[$ProbeB] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:PromoProbeHeaders[$ProbeB] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:PromoGetHeaders[$ProbeB] = @{ 'Last-Modified' = @($PriorTs) }
      $MultiInst = @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $ProbeB }
      )
      $Global:ArchiveReady = $false
      $TaskM1 = New-PromotionTask -Installers $MultiInst
      try {
        $UM1 = Get-DumplingsTaskUpdate -Context $TaskM1 -InstallerTracking $OptsTracked
        Complete-DumplingsTaskUpdate -Context $TaskM1 -Update $UM1

        $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
        $Global:ArchiveReady = $true
        $Global:PromoResolveCalls.Clear()
        $OptsMultiVeto = Copy-Object $OptsTracked
        $OptsMultiVeto.ResolveInstallerUrl = { param($v) $Global:PromoResolveCalls.Add($v); "https://cdn.example.test/archive/$v/namiai.exe" }
        $TaskM2 = New-PromotionTask -LastState $TaskM1.CurrentState -Installers $MultiInst
        try {
          $UM2 = Get-DumplingsTaskUpdate -Context $TaskM2 -InstallerTracking $OptsMultiVeto
          $UM2.Outcome | Should -BeExactly 'OlderLastModified'
          $Global:PromoResolveCalls.Count | Should -Be 0
        } finally { $TaskM2.ArtifactOwner.Dispose() }
      } finally { $TaskM1.ArtifactOwner.Dispose() }
    }
  }

  Context 'Path A vs Path B, Oracle 404 fallback, N/N-1 mismatch, CachedOnly, and cross-origin header hygiene' {
    It 'supports Path A with omitted ChecksumAlgorithm and non-expiring Poll 2 Unchanged, and rejects invalid Path A requests' {
      $ProbeUrl = 'https://cdn.example.test/latest/jdk27.msi'
      $DestUrl = 'https://cdn.example.test/archive/27.0.1/jdk27.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('oracle-jdk-27')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Net = New-MockNetHandlers

      # Omitted ChecksumAlgorithm with 64-hex SHA256 ExpectedHash is valid for Path A!
      $Opts = @{
        Validator           = 'Value'
        ValidatorValue      = $Sha
        Download            = $Net.Download
        RequestKey          = 'jdk27-rk'
        ReadVersion         = { '27.0.1' }
        ResolveInstallerUrl = {
          param($v)
          @{
            InstallerUrl                           = "https://cdn.example.test/archive/$v/jdk27.msi"
            Verification                           = @{ ExpectedHash = $Sha; Mode = 'Enforce' }
            ReuseProbeOnMatchingDestinationChecksum = $true
          }
        }.GetNewClosure()
      }
      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        $U1.Outcome | Should -BeExactly 'New'
        $Global:PromoDownloadCalls | Should -Be @($ProbeUrl)
        $Rec1 = @($U1.CandidateState.InstallerTracking.Artifacts.Values)[0]
        $Rec1.DestinationVerificationPolicyDigest | Should -Not -BeNullOrEmpty
        $Rec1.DestinationVerificationExpiresAtUtc | Should -BeNullOrEmpty
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # Poll 2: absent DestinationVerificationExpiresAtUtc is non-expiring -> 0 downloads, Unchanged!
        $Global:PromoDownloadCalls.Clear()
        $Task2 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'Unchanged'
          $Global:PromoDownloadCalls.Count | Should -Be 0
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }

      # Path A rejection cases: missing ExpectedHash, non-SHA256 algorithm, mismatched hash, or Warn mode.
      foreach ($BadCase in @(
          @{ Name = 'no Verification'; Spec = @{ InstallerUrl = $DestUrl; ReuseProbeOnMatchingDestinationChecksum = $true } }
          @{ Name = 'Warn mode'; Spec = @{ InstallerUrl = $DestUrl; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Warn' }; ReuseProbeOnMatchingDestinationChecksum = $true } }
          @{ Name = 'SHA512'; Spec = @{ InstallerUrl = $DestUrl; Verification = @{ ExpectedHash = ('A' * 128); ChecksumAlgorithm = 'SHA512'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true } }
          @{ Name = 'mismatched SHA256'; Spec = @{ InstallerUrl = $DestUrl; Verification = @{ ExpectedHash = ('D' * 64); ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true } }
        )) {
        $TaskBad = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        $SpecCopy = $BadCase.Spec
        $BadOpts = @{
          Validator = 'Value'; ValidatorValue = $Sha; Download = $Net.Download; RequestKey = 'bad'
          ReadVersion = { '27.0.1' }; ResolveInstallerUrl = { $SpecCopy }.GetNewClosure()
        }
        try {
          { Get-DumplingsTaskUpdate -Context $TaskBad -InstallerTracking $BadOpts } | Should -Throw -Because "Path A must reject $($BadCase.Name)"
        } finally { $TaskBad.ArtifactOwner.Dispose() }
      }
    }

    It 'falls back to Path B when Oracle archive .sha256 sidecar returns 404 on a new release' {
      $ProbeUrl = 'https://cdn.example.test/latest/jdk25.msi'
      $DestUrl = 'https://cdn.example.test/archive/25.0.6/jdk25.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('oracle-jdk-25.0.6')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Net = New-MockNetHandlers

      $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        # Resolver simulates 404 on ${ArchiveUrl}.sha256 -> returns @{ InstallerUrl = $DestUrl } (Path B).
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator           = 'Value'
          ValidatorValue      = $Sha
          Download            = $Net.Download
          RequestKey          = 'oracle-404'
          ReadVersion         = { '25.0.6' }
          ResolveInstallerUrl = { param($v) @{ InstallerUrl = "https://cdn.example.test/archive/$v/jdk25.msi" } }
        }
        $U.Outcome | Should -BeExactly 'New'
        $U.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
        $U.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Sha
        $Global:PromoDownloadCalls | Should -Be @($ProbeUrl, $DestUrl)
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'throws fail-closed on N/N-1 destination byte mismatch (0 effects) and blocks probe-only Rebuilt against unchanged archive' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/app.msi'
      $BytesN = [Text.Encoding]::UTF8.GetBytes('release-N')
      $BytesNMinus1 = [Text.Encoding]::UTF8.GetBytes('release-N-1')
      $Global:PromoPayloads[$ProbeUrl] = $BytesN
      $Global:PromoPayloads[$DestUrl] = $BytesNMinus1
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"n"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"n"') }
      $Net = New-MockNetHandlers

      $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
            Validator           = 'ETag'
            Probe               = $Net.Probe
            Download            = $Net.Download
            RequestKey          = 'mismatch'
            ReadVersion         = { '2.0.0' }
            ResolveInstallerUrl = { param($v) "https://cdn.example.test/archive/$v/app.msi" }
          } } | Should -Throw '*does not match probe SHA-256*'
        Test-Path -LiteralPath (Join-Path $Task.Path 'Log_1.yaml') | Should -BeFalse
        $Global:PromoMessageCalls | Should -Be 0
      } finally { $Task.ArtifactOwner.Dispose() }

      # Probe-only byte change against unchanged archive must also throw (never emit bogus Rebuilt)!
      $Global:PromoPayloads[$ProbeUrl] = $BytesNMinus1
      $Global:PromoPayloads[$DestUrl] = $BytesNMinus1
      $Task2 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $Opts2 = @{
          Validator           = 'ETag'
          Probe               = $Net.Probe
          Download            = $Net.Download
          RequestKey          = 'probe-only'
          ReadVersion         = { '2.0.0' }
          ResolveInstallerUrl = { param($v) "https://cdn.example.test/archive/$v/app.msi" }
        }
        $U1 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts2
        Complete-DumplingsTaskUpdate -Context $Task2 -Update $U1

        $Global:PromoPayloads[$ProbeUrl] = $BytesN # Probe changed, archive stayed BytesNMinus1!
        $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"n-rebuilt"') }
        $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"n-rebuilt"') }
        $Task3 = New-PromotionTask -LastState $Task2.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $Task3 -InstallerTracking $Opts2 } | Should -Throw '*does not match probe SHA-256*'
        } finally { $Task3.ArtifactOwner.Dispose() }
      } finally { $Task2.ArtifactOwner.Dispose() }
    }

    It 'strips Authorization, Proxy-Authorization, and Cookie on cross-origin Path B downloads while keeping them same-origin' {
      $ProbeUrl = 'https://origin-a.example.test/latest/app.msi'
      $CrossUrl = 'https://origin-b.example.test/archive/2.0.0/app.msi'
      $SameUrl = 'https://origin-a.example.test/archive/2.0.0/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('hdr-hygiene')
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$CrossUrl] = $Bytes
      $Global:PromoPayloads[$SameUrl] = $Bytes
      $Net = New-MockNetHandlers

      $Hdrs = [ordered]@{
        Authorization         = 'Bearer secret'
        'Proxy-Authorization' = 'Basic proxy'
        Cookie                = 'sid=123'
        'X-Client'            = 'dumplings'
      }

      # Cross-origin strips credential headers!
      $TaskCross = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $null = Get-DumplingsTaskUpdate -Context $TaskCross -InstallerTracking @{
          Validator           = 'Hash'
          Headers             = $Hdrs
          Probe               = $Net.Probe
          Download            = $Net.Download
          RequestKey          = 'cross'
          ReadVersion         = { '2.0.0' }
          ResolveInstallerUrl = { $CrossUrl }.GetNewClosure()
        }
        $CrossSent = $Global:PromoDownloadHeaders[$CrossUrl]
        $CrossSent.Contains('Authorization') | Should -BeFalse
        $CrossSent.Contains('Proxy-Authorization') | Should -BeFalse
        $CrossSent.Contains('Cookie') | Should -BeFalse
        $CrossSent['X-Client'] | Should -BeExactly 'dumplings'
      } finally { $TaskCross.ArtifactOwner.Dispose() }

      # Same-origin keeps credential headers!
      $Global:PromoDownloadHeaders.Clear()
      $TaskSame = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $null = Get-DumplingsTaskUpdate -Context $TaskSame -InstallerTracking @{
          Validator           = 'Hash'
          Headers             = $Hdrs
          Probe               = $Net.Probe
          Download            = $Net.Download
          RequestKey          = 'same'
          ReadVersion         = { '2.0.0' }
          ResolveInstallerUrl = { $SameUrl }.GetNewClosure()
        }
        $SameSent = $Global:PromoDownloadHeaders[$SameUrl]
        $SameSent['Authorization'] | Should -BeExactly 'Bearer secret'
        $SameSent['Cookie'] | Should -BeExactly 'sid=123'
        $SameSent['X-Client'] | Should -BeExactly 'dumplings'
      } finally { $TaskSame.ArtifactOwner.Dispose() }
    }

    It 'enforces CachedOnly on Path B destination download when destination is absent from cache' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('cached-only-test')
      $CachedProbe = Join-Path $TestDrive 'cached-probe.msi'
      [IO.File]::WriteAllBytes($CachedProbe, $Bytes)

      $CachedOpts = @{
        Validator           = 'Hash'
        ReadVersion         = { '2.0.0' }
        ResolveInstallerUrl = { $DestUrl }.GetNewClosure()
      }
      $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl }) -Config @{ WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      try {
        $Task.InstallerFiles[$ProbeUrl] = $CachedProbe
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $CachedOpts } | Should -Throw '*CachedOnly*'
        # Borrowed cached probe file must NEVER be deleted on failure!
        Test-Path -LiteralPath $CachedProbe | Should -BeTrue
      } finally { $Task.ArtifactOwner.Dispose() }
    }
  }

  Context 'Bandicut dynamic probe URL, resolver removal, ResolveUrlKey, archive disappearance, and malformed promotion state' {
    It 'classifies Bandicut dynamic probe URL rotation with identical archive URL/bytes as EvidenceChanged, and resolver removal as Changed' {
      $Probe1 = 'https://dl.bandicam.com/bandicut/setup-a1.exe'
      $Probe2 = 'https://dl.bandicam.com/bandicut/setup-b2.exe'
      $DestUrl = 'https://dl.bandicam.com/bandicut/archive/27.0.6.2670/bandicut.exe'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('bandicut-27.0.6.2670')
      $Global:PromoPayloads[$Probe1] = $Bytes
      $Global:PromoPayloads[$Probe2] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoProbeHeaders[$Probe1] = @{ ETag = @('"b1"') }
      $Global:PromoGetHeaders[$Probe1] = @{ ETag = @('"b1"') }
      $Global:PromoProbeHeaders[$Probe2] = @{ ETag = @('"b2"') }
      $Global:PromoGetHeaders[$Probe2] = @{ ETag = @('"b2"') }
      $Net = New-MockNetHandlers

      $Opts = @{
        Validator           = 'ETag'
        NotifyOnChanged     = $false
        Probe               = $Net.Probe
        Download            = $Net.Download
        RequestKey          = 'bandi-rk'
        ReadVersion         = { '27.0.6.2670' }
        ResolveInstallerUrl = { param($v) "https://dl.bandicam.com/bandicut/archive/$v/bandicut.exe" }
      }
      $Task1 = New-PromotionTask -Name 'BandicamCompany.Bandicut' -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Probe1 })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        $U1.Outcome | Should -BeExactly 'New'
        $U1.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # Poll 2: dynamic probe URL rotates from Probe1 -> Probe2, bytes & archive URL stay identical -> EvidenceChanged!
        $Task2 = New-PromotionTask -Name 'BandicamCompany.Bandicut' -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Probe2 })
        try {
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'EvidenceChanged'
          $U2.ShouldWrite | Should -BeTrue
          $U2.ShouldMessage | Should -BeFalse
          $U2.ShouldSubmit | Should -BeFalse
          $U2.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
          Complete-DumplingsTaskUpdate -Context $Task2 -Update $U2

          # Poll 3: ResolveInstallerUrl removed later -> SubmittedUrl reverts to Probe2 -> Outcome == Changed!
          $OptsRemoved = @{
            Validator   = 'ETag'
            Probe       = $Net.Probe
            Download    = $Net.Download
            RequestKey  = 'bandi-rk'
            ReadVersion = { '27.0.6.2670' }
          }
          $Task3 = New-PromotionTask -Name 'BandicamCompany.Bandicut' -LastState $Task2.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Probe2 })
          try {
            $U3 = Get-DumplingsTaskUpdate -Context $Task3 -InstallerTracking $OptsRemoved
            $U3.Outcome | Should -BeExactly 'Changed'
            $U3.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $Probe2
          } finally { $Task3.ArtifactOwner.Dispose() }
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'invalidates fast-match on ResolveUrlKey change and throws fail-closed (no silent demotion) on archive disappearance' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $DestUrl1 = 'https://cdn.example.test/archive-v1/2.0.0/app.msi'
      $DestUrl2 = 'https://cdn.example.test/archive-v2/2.0.0/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('key-change-bytes')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl1] = $Bytes
      $Global:PromoPayloads[$DestUrl2] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Net = New-MockNetHandlers

      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking @{
          Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'rk'; ReadVersion = { '2.0.0' }
          ResolveUrlKey = 'rev-1'; ResolveInstallerUrl = { $DestUrl1 }.GetNewClosure()
        }
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # ResolveUrlKey changes to rev-2 with new archive URL -> re-resolves and updates to DestUrl2 (Changed).
        $Task2 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking @{
            Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'rk'; ReadVersion = { '2.0.0' }
            ResolveUrlKey = 'rev-2'; ResolveInstallerUrl = { $DestUrl2 }.GetNewClosure()
          }
          $U2.Outcome | Should -BeExactly 'Changed'
          $U2.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl2
        } finally { $Task2.ArtifactOwner.Dispose() }

        # Archive disappears ($null) when ResolveUrlKey changes on an already-promoted release -> MUST throw fail-closed!
        $TaskDemote = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskDemote -InstallerTracking @{
              Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'rk'; ReadVersion = { '2.0.0' }
              ResolveUrlKey = 'rev-3'; ResolveInstallerUrl = { $null }
            } } | Should -Throw '*refusing to silently demote*'
        } finally { $TaskDemote.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }

      # Legacy bootstrap with already-promoted LastRow.InstallerUrl != ProbeUrl must throw fail-closed if archive disappears!
      $LegacyPromoted = [ordered]@{
        Version         = '2.0.0'
        Installer       = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $DestUrl1 })
        Locale          = @()
        Mode            = $true
        ETag            = '"e1"'
        InstallerSha256 = $Sha
      }
      $TaskLeg = New-PromotionTask -LastState $LegacyPromoted -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskLeg -InstallerTracking @{
            Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'rk'; ReadVersion = { '2.0.0' }
            LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'ETag'; Values = @('"e1"'); Sha256 = $Sha; Promoted = $true })
            ResolveInstallerUrl = { $null }
          } } | Should -Throw '*refusing to silently demote*'
      } finally { $TaskLeg.ArtifactOwner.Dispose() }
    }

    It 'rejects malformed persisted promotion state and treats pre-2B records lacking promotion fields as unpromoted' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('state-validation')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Net = New-MockNetHandlers

      $Opts = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'rk'; ReadVersion = { '2.0.0' }
        ResolveInstallerUrl = { $DestUrl }.GetNewClosure()
      }
      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        $BaseState = $Task1.CurrentState
        $ArtKey = @($BaseState.InstallerTracking.Artifacts.Keys)[0]

        $MalformedCases = @(
          @{ Name = 'non-bool Promoted'; Mutate = { param($r) $r.Promoted = 'true' } }
          @{ Name = 'Promoted=true with empty SubmittedUrl'; Mutate = { param($r) $r.SubmittedUrl = '' } }
          @{ Name = 'SubmittedSha256 != Sha256 on promoted'; Mutate = { param($r) $r.SubmittedSha256 = ('0' * 64) } }
          @{ Name = 'SubmittedSha256 != Sha256 on unpromoted'; Mutate = { param($r) $r.Promoted = $false; $r.SubmittedUrl = $ProbeUrl; $r.SubmittedSourceIdentity = $r.SourceIdentity; $r.SubmittedSha256 = ('0' * 64) } }
          @{ Name = 'Promoted=false with mismatched SubmittedSourceIdentity'; Mutate = { param($r) $r.Promoted = $false; $r.SubmittedUrl = $DestUrl } }
          @{ Name = 'credentialed SubmittedUrl'; Mutate = { param($r) $r.SubmittedUrl = 'https://user:pass@cdn.example.test/app.msi' } }
        )

        foreach ($Case in $MalformedCases) {
          $Corrupt = Copy-Object $BaseState
          & $Case.Mutate $Corrupt.InstallerTracking.Artifacts[$ArtKey]
          $TaskBad = New-PromotionTask -LastState $Corrupt -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
          try {
            { Get-DumplingsTaskUpdate -Context $TaskBad -InstallerTracking $Opts } | Should -Throw -Because "Malformed persisted state ($($Case.Name)) must throw"
          } finally { $TaskBad.ArtifactOwner.Dispose() }
        }

        # Pre-2B record lacking all promotion fields works cleanly as unpromoted and retries promotion!
        $Pre2B = Copy-Object $BaseState
        $Pre2B.Installer[0].InstallerUrl = $ProbeUrl
        $Rec = $Pre2B.InstallerTracking.Artifacts[$ArtKey]
        foreach ($F in @('ResolveUrlIdentity', 'Promoted', 'SubmittedUrl', 'SubmittedSourceIdentity', 'SubmittedSha256', 'DestinationVerificationPolicyDigest', 'DestinationVerificationExpiresAtUtc')) {
          $Rec.Remove($F)
        }
        $TaskPre = New-PromotionTask -LastState $Pre2B -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $UPre = Get-DumplingsTaskUpdate -Context $TaskPre -InstallerTracking $Opts
          $UPre.Outcome | Should -BeExactly 'Changed'
          $UPre.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
        } finally { $TaskPre.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }
  }

  Context 'Shared final-URL collision and borrowed probe file ownership' {
    It 'rejects destination-to-probe shared URL collision with conflicting verification policies and propagates obligations order-independently' {
      $ProbeA = 'https://cdn.example.test/latest/a.msi'
      $SharedUrl = 'https://cdn.example.test/archive/2.0.0/shared.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('shared-final-url')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeA] = $Bytes
      $Global:PromoPayloads[$SharedUrl] = $Bytes
      $Net = New-MockNetHandlers

      # Row 0 resolves to SharedUrl with Enforce verification; Row 1 probes SharedUrl directly with conflicting Warn verification -> throw!
      $TaskConflict = New-PromotionTask -Installers @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $SharedUrl }
      )
      $ConflictOpts = @{
        Validator   = 'Hash'
        Probe       = $Net.Probe
        Download    = $Net.Download
        RequestKey  = 'shared-rk'
        ReadVersion = { '2.0.0' }
        Installers  = @(
          @{
            InstallerIndex      = 0
            ResolveInstallerUrl = {
              @{ InstallerUrl = $SharedUrl; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } }
            }.GetNewClosure()
          }
          @{
            InstallerIndex = 1
            Verification   = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Warn' }
          }
        )
      }
      try {
        { Get-DumplingsTaskUpdate -Context $TaskConflict -InstallerTracking $ConflictOpts } | Should -Throw '*conflicting*verification*'
      } finally { $TaskConflict.ArtifactOwner.Dispose() }

      # Order-independent propagation: Row 0 has no verification on SharedUrl, Row 1 promotes to SharedUrl WITH Enforce verification -> succeeds & propagates!
      $TaskProp = New-PromotionTask -Installers @(
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $SharedUrl }
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }
      )
      try {
        $UProp = Get-DumplingsTaskUpdate -Context $TaskProp -InstallerTracking @{
          Validator   = 'Hash'
          Probe       = $Net.Probe
          Download    = $Net.Download
          RequestKey  = 'prop-rk'
          ReadVersion = { '2.0.0' }
          Installers  = @(
            @{ InstallerIndex = 0 }
            @{
              InstallerIndex      = 1
              ResolveInstallerUrl = {
                @{ InstallerUrl = $SharedUrl; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } }
              }.GetNewClosure()
            }
          )
        }
        $UProp.Outcome | Should -BeExactly 'New'
        $UProp.ResolvedVerifications.Keys | Should -Be @($SharedUrl)
      } finally { $TaskProp.ArtifactOwner.Dispose() }
    }

    It 'preserves borrowed OwnsFile=$false probe files on Path B promotion and prunes obsolete decision-local FileEvidence cleanly' {
      $ProbeUrl = 'https://cdn.example.test/latest/borrowed.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/borrowed.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('borrowed-probe-bytes')
      $Sha = Get-BytesSha256 $Bytes
      $BorrowedPath = Join-Path $TestDrive 'borrowed-probe.msi'
      [IO.File]::WriteAllBytes($BorrowedPath, $Bytes)

      $DownloadCb = {
        param($Uri, $Dest, $Opts)
        if ([string]$Uri -ceq $ProbeUrl) {
          return @{ Path = $BorrowedPath; OwnsFile = $false; Response = @{ StatusCode = 200; Headers = @{}; RequestUri = $ProbeUrl } }
        }
        [IO.File]::WriteAllBytes($Dest, $Bytes)
        return @{ Path = $Dest; OwnsFile = $true; Response = @{ StatusCode = 200; Headers = @{}; RequestUri = [string]$Uri } }
      }.GetNewClosure()

      $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator           = 'Hash'
          Download            = $DownloadCb
          RequestKey          = 'borrow-rk'
          ReadVersion         = { '2.0.0' }
          Verification        = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
          ResolveInstallerUrl = { $DestUrl }.GetNewClosure()
        }
        # Borrowed probe file MUST still exist on disk!
        Test-Path -LiteralPath $BorrowedPath | Should -BeTrue
        # Destination file is retained, probe file is NOT in Files or FileEvidence!
        $U.Files.Keys | Should -Be @($DestUrl)
        $U.FileEvidence.Contains($BorrowedPath) | Should -BeFalse
      } finally { $Task.ArtifactOwner.Dispose() }
    }
  }

  Context 'CheckedTracking strict immutability and LegacyBaseline.Sha256' {
    It 'enforces CheckedTracking HasHash/Hashes and tracked HasRealVersion/RealVersion immutability while allowing non-tracked RealVersion enrichment' {
      $Url = 'https://cdn.example.test/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('checked-tracking')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$Url] = $Bytes
      $Net = New-MockNetHandlers

      # 1. Tracked hash mutations (blanking, removal, mutation) must throw!
      foreach ($Case in @(
          @{ Name = 'blanking hash'; Mutate = { param($s) $s.Installer[0]['InstallerSha256'] = '' } }
          @{ Name = 'removing hash'; Mutate = { param($s) $s.Installer[0].Remove('InstallerSha256') } }
          @{ Name = 'mutating hash'; Mutate = { param($s) $s.Installer[0]['InstallerSha256'] = ('0' * 64) } }
          @{ Name = 'adding absent->empty RealVersion'; Mutate = { param($s) $s['RealVersion'] = '' } }
          @{ Name = 'adding absent->value RealVersion'; Mutate = { param($s) $s['RealVersion'] = '2.0.0.1' } }
        )) {
        $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
        try {
          $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
            Validator = 'Hash'; Download = $Net.Download; RequestKey = 'ct-rk'; ReadVersion = { '2.0.0' }
          }
          & $Case.Mutate $U.CandidateState
          { Complete-DumplingsTaskUpdate -Context $Task -Update $U } | Should -Throw -Because "Tracked $($Case.Name) must be rejected"
        } finally { $Task.ArtifactOwner.Dispose() }
      }

      # 2. Tracked RealVersion removal or mutation must throw!
      $TaskRv = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $URv = Get-DumplingsTaskUpdate -Context $TaskRv -InstallerTracking @{
          Validator = 'Hash'; Download = $Net.Download; RequestKey = 'ct-rv'
          ReadVersion = { @{ Version = '2.0'; RealVersion = '2.0.0.1' } }
        }
        $URv.CandidateState['RealVersion'] = '2.0.0.2'
        { Complete-DumplingsTaskUpdate -Context $TaskRv -Update $URv } | Should -Throw '*RealVersion*'
      } finally { $TaskRv.ArtifactOwner.Dispose() }

      # 3. Non-tracked RealVersion enrichment in NeedsMetadata (Corel.MindManager.26 pattern) MUST still succeed!
      $TaskNonTracked = New-PromotionTask -Name 'Corel.MindManager.Test' -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $TaskNonTracked.CurrentState.Version = '26.0.100'
        $UNon = Get-DumplingsTaskUpdate -Context $TaskNonTracked
        $UNon.CandidateState['RealVersion'] = '26.0.100.5'
        Complete-DumplingsTaskUpdate -Context $TaskNonTracked -Update $UNon
        $TaskNonTracked.CurrentState['RealVersion'] | Should -BeExactly '26.0.100.5'
      } finally { $TaskNonTracked.ArtifactOwner.Dispose() }
    }

    It 'supports LegacyBaseline.Sha256 on ordinary multi-arch rows (SQLiteExpert pattern) and throws on LastState contradiction' {
      $UrlX86 = 'https://www.sqliteexpert.com/SQLiteExpertPersSetup32.exe'
      $UrlX64 = 'https://www.sqliteexpert.com/SQLiteExpertPersSetup64.exe'
      $Bytes86 = [Text.Encoding]::UTF8.GetBytes('sqlite-x86-6.2.20.754')
      $Bytes64 = [Text.Encoding]::UTF8.GetBytes('sqlite-x64-6.2.20.754')
      $Sha86 = Get-BytesSha256 $Bytes86
      $Sha64 = Get-BytesSha256 $Bytes64
      $Global:PromoPayloads[$UrlX86] = $Bytes86
      $Global:PromoPayloads[$UrlX64] = $Bytes64

      $OldTs = 'Tue, 22 Sep 2026 10:00:00 GMT'
      $NewTs = 'Wed, 23 Sep 2026 10:00:00 GMT'
      $Global:PromoProbeHeaders[$UrlX86] = @{ 'Last-Modified' = @($OldTs) }
      $Global:PromoGetHeaders[$UrlX86] = @{ 'Last-Modified' = @($OldTs) }
      # x64 timestamp rotated on CDN even though bytes match historical manifest SHA-256!
      $Global:PromoProbeHeaders[$UrlX64] = @{ 'Last-Modified' = @($NewTs) }
      $Global:PromoGetHeaders[$UrlX64] = @{ 'Last-Modified' = @($NewTs) }
      $Net = New-MockNetHandlers

      $LastState = [ordered]@{
        Version         = '6.2.20.754'
        Installer       = @(
          [ordered]@{ Architecture = 'x86'; InstallerUrl = $UrlX86 }
          [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlX64 }
        )
        Locale          = @()
        LastModified    = $OldTs
        LastModifiedX64 = $OldTs
      }
      $Inst = @(
        [ordered]@{ Architecture = 'x86'; InstallerUrl = $UrlX86 }
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlX64 }
      )
      $Task = New-PromotionTask -Name 'CoralCreek.SQLiteExpert.Personal' -LastState $LastState -Installers $Inst
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          Probe                      = $Net.Probe
          Download                   = $Net.Download
          RequestKey                 = 'sqlite-rk'
          ReadVersion                = { '6.2.20.754' }
          LegacyBaseline             = @(
            @{ Architecture = 'x86'; Validator = 'LastModified'; Values = @($OldTs) }
            @{ Architecture = 'x64'; Validator = 'LastModified'; Values = @($OldTs); Sha256 = $Sha64 }
          )
        }
        $U.Outcome | Should -BeExactly 'EvidenceChanged'
        $U.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Sha86
        $U.CandidateState.Installer[1].InstallerSha256 | Should -BeExactly $Sha64
      } finally { $Task.ArtifactOwner.Dispose() }

      # Contradiction with matched LastState.Installer[1].InstallerSha256 MUST throw!
      $LastConflict = Copy-Object $LastState
      $LastConflict.Installer[1]['InstallerSha256'] = ('F' * 64)
      $TaskConflict = New-PromotionTask -Name 'CoralCreek.SQLiteExpert.Personal' -LastState $LastConflict -Installers $Inst
      try {
        { Get-DumplingsTaskUpdate -Context $TaskConflict -InstallerTracking @{
            Validator      = 'LastModified'
            Probe          = $Net.Probe
            Download       = $Net.Download
            RequestKey     = 'sqlite-rk'
            ReadVersion    = { '6.2.20.754' }
            LegacyBaseline = @(
              @{ Architecture = 'x86'; Validator = 'LastModified'; Values = @($OldTs) }
              @{ Architecture = 'x64'; Validator = 'LastModified'; Values = @($OldTs); Sha256 = $Sha64 }
            )
          } } | Should -Throw '*contradicts matched LastState InstallerSha256*'
      } finally { $TaskConflict.ArtifactOwner.Dispose() }
    }
  }

  Context 'Codex P0/P1/P2 adversarial regression guards' {
    It 'P0-1: blocks -Force policy drop, -Force archive disappearance, and same-archive rebuild verification drop' {
      $ProbeUrl = 'https://cdn.example.test/latest/jdk.msi'
      $DestUrl = 'https://cdn.example.test/archive/25.0.5/jdk.msi'
      $Bytes1 = [Text.Encoding]::UTF8.GetBytes('jdk-v1')
      $Bytes2 = [Text.Encoding]::UTF8.GetBytes('jdk-v1-rebuilt')
      $Sha1 = Get-BytesSha256 $Bytes1
      $Global:PromoPayloads[$ProbeUrl] = $Bytes1
      $Global:PromoPayloads[$DestUrl] = $Bytes1
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Net = New-MockNetHandlers

      $Opts1 = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p01-rk'; ReadVersion = { '25.0.5' }
        ResolveInstallerUrl = {
          @{ InstallerUrl = $DestUrl; Verification = @{ ExpectedHash = $Sha1; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
        }.GetNewClosure()
      }
      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts1
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # 1a. -Force with resolver dropping Verification must throw!
        $OptsDrop = @{ Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p01-rk'; ReadVersion = { '25.0.5' }; ResolveInstallerUrl = { $DestUrl }.GetNewClosure() }
        $TaskDrop = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskDrop -InstallerTracking $OptsDrop -Force } | Should -Throw '*previously enforced destination verification*'
        } finally { $TaskDrop.ArtifactOwner.Dispose() }

        # 1b. -Force with archive disappearing ($null) must throw (no forced demotion)!
        $OptsDisappear = @{ Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p01-rk'; ReadVersion = { '25.0.5' }; ResolveInstallerUrl = { $null } }
        $TaskDis = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskDis -InstallerTracking $OptsDisappear -Force } | Should -Throw '*refusing to silently demote*'
        } finally { $TaskDis.ArtifactOwner.Dispose() }

        # 1c. Changed bytes on same archive with Verification dropped must throw!
        $Global:PromoPayloads[$ProbeUrl] = $Bytes2
        $Global:PromoPayloads[$DestUrl] = $Bytes2
        $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e2"') }
        $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e2"') }
        $TaskReb = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskReb -InstallerTracking $OptsDrop } | Should -Throw '*previously enforced destination verification*'
        } finally { $TaskReb.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'P0-2: explicitly rejects same-URL resolver result attaching Verification' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('same-url-ver')
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Net = New-MockNetHandlers

      $Opts = @{
        Validator = 'Hash'; Download = $Net.Download; RequestKey = 'p02-rk'; ReadVersion = { '2.0.0' }
        ResolveInstallerUrl = { @{ InstallerUrl = $ProbeUrl; Verification = @{ ExpectedHash = ('0' * 64); ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } } }.GetNewClosure()
      }
      $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Opts } | Should -Throw '*cannot attach Verification when returning the probe URL unchanged*'
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'P0-3: blocks OlderLastModified unpromoted retry when enforced probe verification is unsatisfied (legacy and tracked)' {
      $ProbeUrl = 'https://cdn.example.test/latest/nami.exe'
      $DestUrl = 'https://cdn.example.test/archive/3.1.0/nami.exe'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('nami-v3')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $PriorTs = 'Fri, 12 Jun 2026 07:55:43 GMT'
      $RegressedTs = 'Fri, 12 Jun 2026 07:55:25 GMT'
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
      $Net = New-MockNetHandlers

      $LegacyLast = [ordered]@{
        Version = '3.1.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl }); Locale = @()
        Mode = $false; LastModified = $PriorTs; InstallerSha256 = $Sha
      }
      $OptsLeg = @{
        Validator = 'LastModified'; SkipOlderLastModified = $true; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p03-l'; ReadVersion = { '3.1.0' }
        Verification = @{ ExpectedHash = ('F' * 64); ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
        LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'LastModified'; Values = @($PriorTs); Sha256 = $Sha; Promoted = $false })
        ResolveInstallerUrl = { $DestUrl }.GetNewClosure()
      }
      $TaskLeg = New-PromotionTask -LastState $LegacyLast -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskLeg -InstallerTracking $OptsLeg -SubmitOnChanged } | Should -Throw '*enforced probe verification*'
      } finally { $TaskLeg.ArtifactOwner.Dispose() }

      # Tracked retry when enforced probe verification changed since baseline must also throw!
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($PriorTs) }
      $TaskT1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $TaskT1 -InstallerTracking @{
          Validator = 'LastModified'; SkipOlderLastModified = $true; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p03-t'; ReadVersion = { '3.1.0' }
          ResolveInstallerUrl = { $null }
        }
        Complete-DumplingsTaskUpdate -Context $TaskT1 -Update $U1

        $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
        $OptsChangedVer = @{
          Validator = 'LastModified'; SkipOlderLastModified = $true; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p03-t'; ReadVersion = { '3.1.0' }
          Verification = @{ ExpectedHash = ('F' * 64); ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
          ResolveInstallerUrl = { $DestUrl }.GetNewClosure()
        }
        $TaskT2 = New-PromotionTask -LastState $TaskT1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskT2 -InstallerTracking $OptsChangedVer } | Should -Throw '*enforced probe verification*'
        } finally { $TaskT2.ArtifactOwner.Dispose() }
      } finally { $TaskT1.ArtifactOwner.Dispose() }
    }

    It 'P0-4 & P2-2: blocks post-check Update registry tampering, Warn downgrade of satisfied probe, and unmatched registration on Unchanged' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('p04-payload')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Net = New-MockNetHandlers

      $Opts = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p04-rk'; ReadVersion = { '2.0.0' }
        ResolveInstallerUrl = {
          @{ InstallerUrl = $DestUrl; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
        }.GetNewClosure()
      }

      # 4a. Clearing Update.ResolvedVerifications fails closed!
      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        $U1.ResolvedVerifications.Clear()
        { Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1 } | Should -Throw '*ResolvedVerifications were modified*'
      } finally { $Task1.ArtifactOwner.Dispose() }

      # 4b. Forging Update.SatisfiedProbeVerifications fails closed!
      $Task2 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
        $U2.SatisfiedProbeVerifications[$ProbeUrl] = ('A' * 64)
        { Complete-DumplingsTaskUpdate -Context $Task2 -Update $U2 } | Should -Throw '*SatisfiedProbeVerifications were modified*'
      } finally { $Task2.ArtifactOwner.Dispose() }

      # 4c. Downgrading a satisfied probe registration to Mode = 'Warn' post-check fails closed!
      $Task3 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        Register-DumplingsInstallerVerification -Context $Task3 -InstallerUrl $ProbeUrl -ExpectedHash $Sha -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'
        $U3 = Get-DumplingsTaskUpdate -Context $Task3 -InstallerTracking $Opts
        $Task3.InstallerVerifications[$ProbeUrl] = [ordered]@{ ExpectedHash = ('0' * 64); ChecksumAlgorithm = 'SHA256'; Mode = 'Warn' }
        { Complete-DumplingsTaskUpdate -Context $Task3 -Update $U3 } | Should -Throw '*modified or downgraded after the check*'
      } finally { $Task3.ArtifactOwner.Dispose() }

      # 4d. Adding an unmatched enforced registration to an Unchanged decision fails closed!
      $Task4 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U4a = Get-DumplingsTaskUpdate -Context $Task4 -InstallerTracking $Opts
        Complete-DumplingsTaskUpdate -Context $Task4 -Update $U4a

        $Task4b = New-PromotionTask -LastState $Task4.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $U4b = Get-DumplingsTaskUpdate -Context $Task4b -InstallerTracking $Opts
          $U4b.Outcome | Should -BeExactly 'Unchanged'
          Register-DumplingsInstallerVerification -Context $Task4b -InstallerUrl 'https://cdn.example.test/unrelated.msi' -ExpectedHash $Sha -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'
          { Complete-DumplingsTaskUpdate -Context $Task4b -Update $U4b } | Should -Throw '*did not match any installer*'
        } finally { $Task4b.ArtifactOwner.Dispose() }
      } finally { $Task4.ArtifactOwner.Dispose() }
    }

    It 'P1-1 & P1-2: vetoes regressed timestamps on legacy already-promoted tasks and confirms legacy archive identity on unchanged bytes' {
      $ProbeUrl = 'https://cdn.example.test/latest/freedom.exe'
      $ArchiveOld = 'https://cdn.example.test/archive/2.10.0/freedom.exe'
      $ArchiveOther = 'https://cdn.example.test/archive-other/2.10.0/freedom.exe'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('freedom-promoted')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$ArchiveOld] = $Bytes
      $Global:PromoPayloads[$ArchiveOther] = $Bytes
      $PriorTs = 'Fri, 12 Jun 2026 07:55:43 GMT'
      $RegressedTs = 'Fri, 12 Jun 2026 07:55:25 GMT'
      $Net = New-MockNetHandlers

      $LegacyPromoted = [ordered]@{
        Version = '2.10.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ArchiveOld }); Locale = @()
        Mode = $true; LastModified = $PriorTs; InstallerSha256 = $Sha
      }

      # P1-1: Default SameUrl MUST veto regressed probe timestamp even though LastRow.InstallerUrl is the archive URL!
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($RegressedTs) }
      $TaskVeto = New-PromotionTask -LastState $LegacyPromoted -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $UV = Get-DumplingsTaskUpdate -Context $TaskVeto -InstallerTracking @{
          Validator = 'LastModified'; SkipOlderLastModified = $true; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p11-rk'; ReadVersion = { '2.10.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'LastModified'; Values = @($PriorTs); Sha256 = $Sha; Promoted = $true })
          ResolveInstallerUrl = { $ArchiveOld }.GetNewClosure()
        }
        $UV.Outcome | Should -BeExactly 'OlderLastModified'
        $Global:PromoDownloadCalls.Count | Should -Be 0
      } finally { $TaskVeto.ArtifactOwner.Dispose() }

      # P1-2: Unchanged bytes on legacy already-promoted row must throw if resolver returns a different archive URL!
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ 'Last-Modified' = @($PriorTs) }
      $OptsMismatch = @{
        Validator = 'LastModified'; SkipOlderLastModified = $true; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p12-rk'; ReadVersion = { '2.10.0' }
        LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'LastModified'; Values = @($PriorTs); Sha256 = $Sha; Promoted = $true })
        ResolveInstallerUrl = { $ArchiveOther }.GetNewClosure()
      }
      $TaskMis = New-PromotionTask -LastState $LegacyPromoted -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskMis -InstallerTracking $OptsMismatch } | Should -Throw '*Legacy promoted archive URL mismatch*'
      } finally { $TaskMis.ArtifactOwner.Dispose() }
    }

    It 'P1-3: enforces static Required verification BEFORE ReadVersion even when ResolveInstallerUrl is configured' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('p13-bytes')
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Net = New-MockNetHandlers
      $Global:P13ReadCalled = $false

      $Task = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl }) -Config @{
        InstallerVerification = [ordered]@{ Required = $true; Mode = 'Enforce' }
      }
      try {
        $Opts = @{
          Validator = 'Hash'; Download = $Net.Download; RequestKey = 'p13-rk'
          ReadVersion = { $Global:P13ReadCalled = $true; '2.0.0' }
          ResolveInstallerUrl = { 'https://cdn.example.test/archive/2.0.0/app.msi' }
        }
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Opts } | Should -Throw '*no verification specification was registered*'
        $Global:P13ReadCalled | Should -BeFalse
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'P1-4, P1-5, P1-6: supports shared destinations across Poll 1/Poll 2/Path A, catches sibling declared-hash conflict, and prevents chained A->B/B->C file-map corruption' {
      $ProbeA = 'https://cdn.example.test/latest/a.msi'
      $ProbeB = 'https://cdn.example.test/latest/b.msi'
      $SharedDest = 'https://cdn.example.test/archive/2.0.0/shared.msi'
      $FinalC = 'https://cdn.example.test/archive/2.0.0/c.msi'
      $Bytes1 = [Text.Encoding]::UTF8.GetBytes('shared-bytes-1')
      $Sha1 = Get-BytesSha256 $Bytes1
      $Bytes2 = [Text.Encoding]::UTF8.GetBytes('chained-bytes-2')
      $Sha2 = Get-BytesSha256 $Bytes2

      $Global:PromoPayloads[$ProbeA] = $Bytes1
      $Global:PromoPayloads[$ProbeB] = $Bytes1
      $Global:PromoPayloads[$SharedDest] = $Bytes1
      $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"a1"') }
      $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"a1"') }
      $Global:PromoProbeHeaders[$ProbeB] = @{ ETag = @('"b1"') }
      $Global:PromoGetHeaders[$ProbeB] = @{ ETag = @('"b1"') }
      $Net = New-MockNetHandlers

      # P1-4: Two rows with different probes promoting to SharedDest via Path A succeed on Poll 1 AND Poll 2 (no false request conflict)!
      $InstShared = @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $ProbeB }
      )
      $OptsShared = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p14-rk'; ReadVersion = { '2.0.0' }
        ResolveInstallerUrl = {
          @{ InstallerUrl = $SharedDest; Verification = @{ ExpectedHash = $Sha1; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
        }.GetNewClosure()
      }
      $TaskS1 = New-PromotionTask -Installers $InstShared
      try {
        $US1 = Get-DumplingsTaskUpdate -Context $TaskS1 -InstallerTracking $OptsShared
        $US1.Outcome | Should -BeExactly 'New'
        Complete-DumplingsTaskUpdate -Context $TaskS1 -Update $US1

        $TaskS2 = New-PromotionTask -LastState $TaskS1.CurrentState -Installers $InstShared
        try {
          $US2 = Get-DumplingsTaskUpdate -Context $TaskS2 -InstallerTracking $OptsShared
          $US2.Outcome | Should -BeExactly 'Unchanged'
        } finally { $TaskS2.ArtifactOwner.Dispose() }
      } finally { $TaskS1.ArtifactOwner.Dispose() }

      # P1-5: Sibling with wrong declared InstallerSha256 sharing final URL with a verified sibling MUST throw!
      $TaskBadDecl = New-PromotionTask -Installers @(
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $SharedDest; InstallerSha256 = ('0' * 64) }
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }
      )
      try {
        $OptsBadDecl = @{
          Validator = 'Hash'; Download = $Net.Download; RequestKey = 'p15-rk'; ReadVersion = { '2.0.0' }
          Installers = @(
            @{ InstallerIndex = 0 }
            @{ InstallerIndex = 1; ResolveInstallerUrl = { @{ InstallerUrl = $SharedDest; Verification = @{ ExpectedHash = $Sha1; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } } }.GetNewClosure() }
          )
        }
        { Get-DumplingsTaskUpdate -Context $TaskBadDecl -InstallerTracking $OptsBadDecl } | Should -Throw '*InstallerSha256 mismatch*'
      } finally { $TaskBadDecl.ArtifactOwner.Dispose() }

      # P1-6: Chained promotion A->B (Bytes1) and B(variant)->C (Bytes2) keeps Files[B] = Bytes1 and Files[C] = Bytes2 without corruption!
      $UrlB = 'https://cdn.example.test/chain/b.msi'
      $ChainDownload = {
        param($Uri, $Dest, $Opts)
        $u = [string]$Uri
        $isRow1 = ($Opts -and $Opts.Contains('Headers') -and $Opts.Headers -and $Opts.Headers['X-Row'] -eq '1')
        $data = if ($u -ceq $FinalC -or ($u -ceq $UrlB -and $isRow1)) { $Bytes2 } else { $Bytes1 }
        [IO.File]::WriteAllBytes($Dest, $data)
        @{ Path = $Dest; OwnsFile = $true; Response = @{ StatusCode = 200; Headers = @{}; RequestUri = $u } }
      }.GetNewClosure()
      $TaskChain = New-PromotionTask -Installers @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $UrlB }
      )
      try {
        $UChain = Get-DumplingsTaskUpdate -Context $TaskChain -InstallerTracking @{
          Validator = 'Hash'; Download = $ChainDownload; RequestKey = 'chain-rk'; ReadVersion = { '2.0.0' }
          Installers = @(
            @{ InstallerIndex = 0; ResolveInstallerUrl = { $UrlB }.GetNewClosure() }
            @{ InstallerIndex = 1; Headers = @{ 'X-Row' = '1' }; ResolveInstallerUrl = { $FinalC }.GetNewClosure() }
          )
        }
        $UChain.Files.Keys | Sort-Object | Should -Be @($FinalC, $UrlB)
        (Get-FileHash -LiteralPath $UChain.Files[$UrlB] -Algorithm SHA256).Hash | Should -BeExactly $Sha1
        (Get-FileHash -LiteralPath $UChain.Files[$FinalC] -Algorithm SHA256).Hash | Should -BeExactly $Sha2
      } finally { $TaskChain.ArtifactOwner.Dispose() }
    }

    It 'P1-7, P1-8, P1-9, P1-10, P1-11, P2-1/3/5: enforces strict state/PathA/PathB/selector/null/credential hygiene' {
      $ProbeUrl = 'https://cdn.example.test/latest/app.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/app.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('hygiene-bytes')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e1"') }
      $Net = New-MockNetHandlers

      # P1-10: Path A rejects GNU checksum line naming another file!
      $TaskGnu = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $OptsGnu = @{
          Validator = 'Value'; ValidatorValue = $Sha; Download = $Net.Download; RequestKey = 'gnu'; ReadVersion = { '2.0.0' }
          ResolveInstallerUrl = {
            @{ InstallerUrl = $DestUrl; Verification = @{ ExpectedHash = "$Sha  other.exe"; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
          }.GetNewClosure()
        }
        { Get-DumplingsTaskUpdate -Context $TaskGnu -InstallerTracking $OptsGnu } | Should -Throw '*exact 64-character hexadecimal SHA-256*'
      } finally { $TaskGnu.ArtifactOwner.Dispose() }

      # P2-5: Rejected credentialed URL must NOT leak credentials in exception message!
      $TaskCred = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $OptsCred = @{
          Validator = 'Hash'; Download = $Net.Download; RequestKey = 'cred'; ReadVersion = { '2.0.0' }
          ResolveInstallerUrl = { 'https://alice:supersecret@cdn.example.test/archive/app.msi' }
        }
        $ThrownMsg = $null
        try { $null = Get-DumplingsTaskUpdate -Context $TaskCred -InstallerTracking $OptsCred } catch { $ThrownMsg = $_.Exception.Message }
        $ThrownMsg | Should -Match 'embedded credentials'
        $ThrownMsg | Should -Not -Match 'supersecret'
      } finally { $TaskCred.ArtifactOwner.Dispose() }

      # P2-1: Retry callback receives genuine $null (not '') for $Path!
      $Global:P21SeenPath = 'UNSET'
      $TaskNull1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $TaskNull1 -InstallerTracking @{
          Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p21'; ReadVersion = { '2.0.0' }
          ResolveInstallerUrl = { $null }
        }
        Complete-DumplingsTaskUpdate -Context $TaskNull1 -Update $U1

        $TaskNull2 = New-PromotionTask -LastState $TaskNull1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $null = Get-DumplingsTaskUpdate -Context $TaskNull2 -InstallerTracking @{
            Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p21'; ReadVersion = { '2.0.0' }
            ResolveInstallerUrl = { param($v, $rv, $inst, $p) $Global:P21SeenPath = $p; $null }
          }
          ($null -eq $Global:P21SeenPath) | Should -BeTrue
        } finally { $TaskNull2.ArtifactOwner.Dispose() }
      } finally { $TaskNull1.ArtifactOwner.Dispose() }

      # P1-9: Policy reconstruction preserves installer selectors (e.g. Architecture = 'x64')!
      $Global:P19SeenArch = $null
      $OptsArch = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p19'; ReadVersion = { '2.0.0' }
        ResolveInstallerUrl = {
          param($v, $rv, $inst, $p)
          $Global:P19SeenArch = $inst['Architecture']
          @{ InstallerUrl = $DestUrl; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
        }.GetNewClosure()
      }
      $TaskArch1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $UA1 = Get-DumplingsTaskUpdate -Context $TaskArch1 -InstallerTracking $OptsArch
        Complete-DumplingsTaskUpdate -Context $TaskArch1 -Update $UA1
        $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"e2"') }
        $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"e2"') }
        $Global:P19SeenArch = $null
        $TaskArch2 = New-PromotionTask -LastState $TaskArch1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $null = Get-DumplingsTaskUpdate -Context $TaskArch2 -InstallerTracking $OptsArch
          $Global:P19SeenArch | Should -BeExactly 'x64'
        } finally { $TaskArch2.ArtifactOwner.Dispose() }

        # P1-7: Non-string DestinationVerificationPolicyDigest = 42 must throw (never silently erased)!
        $CorruptDigest = Copy-Object $TaskArch1.CurrentState
        $ArtK = @($CorruptDigest.InstallerTracking.Artifacts.Keys)[0]
        $CorruptDigest.InstallerTracking.Artifacts[$ArtK]['DestinationVerificationPolicyDigest'] = 42
        $TaskP17 = New-PromotionTask -LastState $CorruptDigest -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskP17 -InstallerTracking $OptsArch } | Should -Throw '*DestinationVerificationPolicyDigest*'
        } finally { $TaskP17.ArtifactOwner.Dispose() }

        # P1-8: Probe URL changing directly to previously promoted archive URL transitions cleanly and Poll 3 succeeds!
        $Global:PromoProbeHeaders[$DestUrl] = @{ ETag = @('"d1"') }
        $Global:PromoGetHeaders[$DestUrl] = @{ ETag = @('"d1"') }
        $OptsMoved = @{
          Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p19'; ReadVersion = { '2.0.0' }
          Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
          ResolveInstallerUrl = { $DestUrl }.GetNewClosure()
        }
        $TaskP18 = New-PromotionTask -LastState $TaskArch1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $DestUrl })
        try {
          $UP18 = Get-DumplingsTaskUpdate -Context $TaskP18 -InstallerTracking $OptsMoved
          Complete-DumplingsTaskUpdate -Context $TaskP18 -Update $UP18
          $TaskP18Next = New-PromotionTask -LastState $TaskP18.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $DestUrl })
          try {
            $UP18Next = Get-DumplingsTaskUpdate -Context $TaskP18Next -InstallerTracking $OptsMoved
            $UP18Next.Outcome | Should -BeExactly 'Unchanged'
          } finally { $TaskP18Next.ArtifactOwner.Dispose() }
        } finally { $TaskP18.ArtifactOwner.Dispose() }
      } finally { $TaskArch1.ArtifactOwner.Dispose() }

      # P2-3: Explicit null LegacyBaseline.Sha256/Promoted and malformed LastState InstallerSha256 throw!
      $TaskNullBl = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskNullBl -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '2.0.0' }; LegacyBaseline = @(@{ Architecture = 'x64'; Sha256 = $null }) } } | Should -Throw '*LegacyBaseline Sha256*'
        { Get-DumplingsTaskUpdate -Context $TaskNullBl -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '2.0.0' }; LegacyBaseline = @(@{ Architecture = 'x64'; Promoted = $null }) } } | Should -Throw '*LegacyBaseline Promoted*'
      } finally { $TaskNullBl.ArtifactOwner.Dispose() }

      $MalformedLegacy = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl; InstallerSha256 = 'NOT-A-HASH' }); Locale = @() }
      $TaskMalSha = New-PromotionTask -LastState $MalformedLegacy -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskMalSha -InstallerTracking @{
            Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'mal'; ReadVersion = { '2.0.0' }
            LegacyBaseline = @(@{ Architecture = 'x64'; Sha256 = $Sha })
          } } | Should -Throw '*Malformed LastState InstallerSha256*'
      } finally { $TaskMalSha.ArtifactOwner.Dispose() }

      # P1-11: Native Path B rejects incomplete HTTP 206 result with forged transport Sha256!
      $Global:P11ProbeUrl = $ProbeUrl
      $Global:P11Bytes = $Bytes
      $Global:P11Sha = $Sha
      Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
        param($Uri, $DestinationPath)
        if ([string]$Uri -ceq $Global:P11ProbeUrl) {
          [IO.File]::WriteAllBytes($DestinationPath, $Global:P11Bytes)
          return [pscustomobject]@{ DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 200; ResponseHeaders = "HTTP/1.1 200 OK`r`n"; Completed = $true; Success = $true; BytesDownloaded = $Global:P11Bytes.Length; ContentLength = $Global:P11Bytes.Length; Sha256 = $Global:P11Sha }
        }
        [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2))
        return [pscustomobject]@{ DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 206; ResponseHeaders = "HTTP/1.1 206 Partial Content`r`nContent-Length: 2`r`n"; Completed = $false; Success = $true; BytesDownloaded = 2; ContentLength = 10; Sha256 = $Global:P11Sha }
      }
      $TaskNat = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $OptsNat = @{ Validator = 'Hash'; ReadVersion = { '2.0.0' }; ResolveInstallerUrl = { $DestUrl }.GetNewClosure() }
        { Get-DumplingsTaskUpdate -Context $TaskNat -InstallerTracking $OptsNat } | Should -Throw '*complete file*'
      } finally { $TaskNat.ArtifactOwner.Dispose() }

      # Successful CachedOnly Path B acquisition when destination file IS cached!
      $CachedP = Join-Path $TestDrive 'co-ok-probe.msi'
      $CachedD = Join-Path $TestDrive 'co-ok-dest.msi'
      [IO.File]::WriteAllBytes($CachedP, $Bytes)
      [IO.File]::WriteAllBytes($CachedD, $Bytes)
      $TaskCoOk = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl }) -Config @{ WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      try {
        $TaskCoOk.InstallerFiles[$ProbeUrl] = $CachedP
        $TaskCoOk.InstallerFiles[$DestUrl] = $CachedD
        $UCoOk = Get-DumplingsTaskUpdate -Context $TaskCoOk -InstallerTracking @{ Validator = 'Hash'; ReadVersion = { '2.0.0' }; ResolveInstallerUrl = { $DestUrl }.GetNewClosure() }
        $UCoOk.Outcome | Should -BeExactly 'New'
        $UCoOk.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $DestUrl
        $UCoOk.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Sha
      } finally { $TaskCoOk.ArtifactOwner.Dispose() }
    }

    It 'Round-2 P0-1, P0-2, P1-3, P2-2: enforces canonical destination protection, private CheckedUpdateBaselines, raw-key conflict detection, and Warn pruning' {
      $ProbeUrl = 'https://cdn.example.test/latest/r2.msi'
      $DestUrl = 'https://cdn.example.test/archive/2.0.0/r2.msi'
      $DestUrlAltCase = 'https://CDN.EXAMPLE.TEST:443/archive/2.0.0/r2.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('round2-p0-bytes')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeUrl] = $Bytes
      $Global:PromoPayloads[$DestUrl] = $Bytes
      $Global:PromoPayloads[$DestUrlAltCase] = $Bytes
      $Global:PromoProbeHeaders[$ProbeUrl] = @{ ETag = @('"r2-1"') }
      $Global:PromoGetHeaders[$ProbeUrl] = @{ ETag = @('"r2-1"') }
      $Global:PromoProbeHeaders[$DestUrl] = @{ ETag = @('"r2-d1"') }
      $Global:PromoGetHeaders[$DestUrl] = @{ ETag = @('"r2-d1"') }
      $Net = New-MockNetHandlers

      $Opts1 = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'r2-rk'; ReadVersion = { '2.0.0' }
        ResolveInstallerUrl = {
          @{ InstallerUrl = $DestUrl; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
        }.GetNewClosure()
      }
      $Task1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts1
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # P0-1a: Canonical spelling variant https://CDN.EXAMPLE.TEST:443/... without verification under -Force MUST throw!
        $OptsAltDrop = @{ Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'r2-rk'; ReadVersion = { '2.0.0' }; ResolveInstallerUrl = { $DestUrlAltCase }.GetNewClosure() }
        $TaskAlt = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskAlt -InstallerTracking $OptsAltDrop -Force } | Should -Throw '*previously enforced destination verification*'
        } finally { $TaskAlt.ArtifactOwner.Dispose() }

        # P0-1b: Moving probe to previously protected archive AND removing ResolveInstallerUrl completely without probe verification MUST throw!
        $OptsNoResolver = @{ Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'r2-rk'; ReadVersion = { '2.0.0' } }
        $TaskNoRes = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $DestUrl })
        try {
          { Get-DumplingsTaskUpdate -Context $TaskNoRes -InstallerTracking $OptsNoResolver } | Should -Throw '*previously enforced destination verification*'
        } finally { $TaskNoRes.ArtifactOwner.Dispose() }

        # P0-2: Mutating $Update.CheckedTracking = $null or clearing RequiredDestinationPolicies CANNOT bypass -ForceSubmit guard!
        $TaskMut1 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $UM1 = Get-DumplingsTaskUpdate -Context $TaskMut1 -InstallerTracking $Opts1
          $UM1.Outcome | Should -BeExactly 'Unchanged'
          $UM1.CheckedTracking = $null
          { Complete-DumplingsTaskUpdate -Context $TaskMut1 -Update $UM1 -ForceSubmit } | Should -Throw '*Cannot -ForceSubmit*'
        } finally { $TaskMut1.ArtifactOwner.Dispose() }

        $TaskMut2 = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $UM2 = Get-DumplingsTaskUpdate -Context $TaskMut2 -InstallerTracking $Opts1
          $UM2.CheckedTracking.RequiredDestinationPolicies = @()
          { Complete-DumplingsTaskUpdate -Context $TaskMut2 -Update $UM2 -ForceSubmit } | Should -Throw '*Cannot -ForceSubmit*'
        } finally { $TaskMut2.ArtifactOwner.Dispose() }

        # P1-3: Two raw registration keys canonicalizing to the same URL with conflicting policies MUST throw!
        $TaskConf = New-PromotionTask -LastState $Task1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $UC = Get-DumplingsTaskUpdate -Context $TaskConf -InstallerTracking $Opts1
          $TaskConf.InstallerVerifications[$DestUrl] = [ordered]@{ ExpectedHash = ('0' * 64); ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
          $TaskConf.InstallerVerifications[$DestUrlAltCase] = [ordered]@{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Warn' }
          { Complete-DumplingsTaskUpdate -Context $TaskConf -Update $UC -ForceSubmit } | Should -Throw '*Conflicting installer verification specifications*'
        } finally { $TaskConf.ArtifactOwner.Dispose() }

        # P2-2: Unmatched Warn registration does NOT survive authoritative replacement!
        $TaskWarn = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeUrl })
        try {
          $UW = Get-DumplingsTaskUpdate -Context $TaskWarn -InstallerTracking $Opts1
          $TaskWarn.InstallerVerifications['https://cdn.example.test/unrelated-warn.msi'] = [ordered]@{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Warn' }
          Complete-DumplingsTaskUpdate -Context $TaskWarn -Update $UW
          $TaskWarn.InstallerVerifications.Keys | Should -Be @($DestUrl)
        } finally { $TaskWarn.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'Round-2 P1-1, P1-2, P1-4, P1-5, P1-6, P1-7, P2-1, P2-3: covers legacy forced demotion, shared inheritance on effects, DO 206, incomplete probe, contradictory LastState, null digest, and Path A shared artifacts' {
      $ProbeA = 'https://cdn.example.test/latest/inh-a.msi'
      $ProbeB = 'https://cdn.example.test/latest/inh-b.msi'
      $SharedDest = 'https://cdn.example.test/archive/2.0.0/inh-shared.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('r2-shared-bytes')
      $Sha = Get-BytesSha256 $Bytes
      $BytesReb = [Text.Encoding]::UTF8.GetBytes('r2-rebuilt-bytes')
      $Global:PromoPayloads[$ProbeA] = $Bytes
      $Global:PromoPayloads[$ProbeB] = $Bytes
      $Global:PromoPayloads[$SharedDest] = $Bytes
      $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"a1"') }
      $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"a1"') }
      $Global:PromoProbeHeaders[$ProbeB] = @{ ETag = @('"b1"') }
      $Global:PromoGetHeaders[$ProbeB] = @{ ETag = @('"b1"') }
      $Net = New-MockNetHandlers

      # P1-1: Legacy already-promoted snapshot must NOT silently demote under -Force OR same-version rebuild!
      $LegacyPromo = [ordered]@{
        Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $SharedDest }); Locale = @()
        Mode = $true; ETag = '"a1"'; InstallerSha256 = $Sha
      }
      $OptsLegDisappear = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p11-leg'; ReadVersion = { '2.0.0' }
        LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'ETag'; Values = @('"a1"'); Sha256 = $Sha; Promoted = $true })
        ResolveInstallerUrl = { $null }
      }
      $TaskLF = New-PromotionTask -LastState $LegacyPromo -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskLF -InstallerTracking $OptsLegDisappear -Force } | Should -Throw '*refusing to silently demote*'
      } finally { $TaskLF.ArtifactOwner.Dispose() }

      $Global:PromoPayloads[$ProbeA] = $BytesReb
      $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"a2"') }
      $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"a2"') }
      $TaskLR = New-PromotionTask -LastState $LegacyPromo -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskLR -InstallerTracking $OptsLegDisappear } | Should -Throw '*refusing to silently demote*'
      } finally { $TaskLR.ArtifactOwner.Dispose() }

      # Reset payload for P1-2 & P2-3!
      $Global:PromoPayloads[$ProbeA] = $Bytes
      $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"a1"') }
      $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"a1"') }

      # P1-2 & P2-3: Shared destination where ONLY Row 0 supplies Verification succeeds on Poll 1, Poll 2 Unchanged, Poll 3 EvidenceChanged, Poll 4 -Force,
      # AND both Path A artifact paths point to an existing retained file!
      $InstInh = @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $ProbeB }
      )
      $OptsInh = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'inh-rk'; ReadVersion = { '2.0.0' }
        Installers = @(
          @{
            InstallerIndex = 0
            ResolveInstallerUrl = {
              @{ InstallerUrl = $SharedDest; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
            }.GetNewClosure()
          }
          @{ InstallerIndex = 1; ResolveInstallerUrl = { $SharedDest }.GetNewClosure() }
        )
      }
      $TaskInh1 = New-PromotionTask -Installers $InstInh
      try {
        $UI1 = Get-DumplingsTaskUpdate -Context $TaskInh1 -InstallerTracking $OptsInh
        $UI1.Outcome | Should -BeExactly 'New'
        # P2-3: BOTH sibling artifacts point to the single retained file on disk!
        $UI1.Artifacts[0].Path | Should -BeExactly $UI1.Artifacts[1].Path
        Test-Path -LiteralPath $UI1.Artifacts[1].Path | Should -BeTrue
        Complete-DumplingsTaskUpdate -Context $TaskInh1 -Update $UI1

        # Poll 3: ETag rotates on ProbeA -> EvidenceChanged with inherited destination policy!
        $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"a2"') }
        $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"a2"') }
        $TaskInh3 = New-PromotionTask -LastState $TaskInh1.CurrentState -Installers $InstInh
        try {
          $UI3 = Get-DumplingsTaskUpdate -Context $TaskInh3 -InstallerTracking $OptsInh
          $UI3.Outcome | Should -BeExactly 'EvidenceChanged'
          $UI3.ResolvedVerifications.Keys | Should -Be @($SharedDest)
          Complete-DumplingsTaskUpdate -Context $TaskInh3 -Update $UI3
        } finally { $TaskInh3.ArtifactOwner.Dispose() }

        # Poll 4: -Force on inherited shared destination succeeds cleanly!
        $TaskInh4 = New-PromotionTask -LastState $TaskInh1.CurrentState -Installers $InstInh
        try {
          $UI4 = Get-DumplingsTaskUpdate -Context $TaskInh4 -InstallerTracking $OptsInh -Force
          $UI4.Outcome | Should -BeExactly 'Forced'
          $UI4.ResolvedVerifications.Keys | Should -Be @($SharedDest)
        } finally { $TaskInh4.ArtifactOwner.Dispose() }

        # P1-6: Contradictory persisted LastState.Installer URL/SHA-256 on Unchanged MUST throw!
        $CorruptInst = Copy-Object $TaskInh1.CurrentState
        $CorruptInst.Installer[0]['InstallerSha256'] = ('F' * 64)
        $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"a1"') }
        $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"a1"') }
        $TaskP16 = New-PromotionTask -LastState $CorruptInst -Installers $InstInh
        try {
          { Get-DumplingsTaskUpdate -Context $TaskP16 -InstallerTracking $OptsInh } | Should -Throw '*contradicts InstallerTracking*'
        } finally { $TaskP16.ArtifactOwner.Dispose() }

        # P1-7: Explicit $null DestinationVerificationPolicyDigest and missing SourceIdentity MUST throw!
        $NullDigest = Copy-Object $TaskInh1.CurrentState
        $ArtK0 = @($NullDigest.InstallerTracking.Artifacts.Keys)[0]
        $NullDigest.InstallerTracking.Artifacts[$ArtK0]['DestinationVerificationPolicyDigest'] = $null
        $TaskND = New-PromotionTask -LastState $NullDigest -Installers $InstInh
        try {
          { Get-DumplingsTaskUpdate -Context $TaskND -InstallerTracking $OptsInh } | Should -Throw '*DestinationVerificationPolicyDigest*'
        } finally { $TaskND.ArtifactOwner.Dispose() }

        $MissingSrc = Copy-Object $TaskInh1.CurrentState
        $MissingSrc.InstallerTracking.Artifacts[$ArtK0].Remove('SourceIdentity')
        $TaskMS = New-PromotionTask -LastState $MissingSrc -Installers $InstInh
        try {
          { Get-DumplingsTaskUpdate -Context $TaskMS -InstallerTracking $OptsInh } | Should -Throw '*SourceIdentity*'
        } finally { $TaskMS.ArtifactOwner.Dispose() }

        # Divergent DestinationVerificationPolicyDigest across sibling rows sharing the same promoted destination MUST throw!
        $DivState = Copy-Object $TaskInh1.CurrentState
        $ArtKeys = @($DivState.InstallerTracking.Artifacts.Keys)
        $DivState.InstallerTracking.Artifacts[$ArtKeys[1]].Remove('DestinationVerificationPolicyDigest')
        $TaskDiv = New-PromotionTask -LastState $DivState -Installers $InstInh
        try {
          { Get-DumplingsTaskUpdate -Context $TaskDiv -InstallerTracking $OptsInh } | Should -Throw '*divergent DestinationVerificationPolicyDigest*'
        } finally { $TaskDiv.ArtifactOwner.Dispose() }
      } finally { $TaskInh1.ArtifactOwner.Dispose() }

      # P2-1: Malformed credentialed port & FTP credentialed URL must NOT leak secrets in exception!
      foreach ($BadCredUrl in @('https://u:leakedpass@cdn.example.test:99999/a.msi', 'ftp://u:leakedpass@cdn.example.test/a.msi')) {
        $BadCopy = $BadCredUrl
        $OptsBadC = @{ Validator = 'Hash'; Download = $Net.Download; RequestKey = 'cred2'; ReadVersion = { '2.0.0' }; ResolveInstallerUrl = { $BadCopy }.GetNewClosure() }
        $TaskC = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
        try {
          $Err = $null
          try { $null = Get-DumplingsTaskUpdate -Context $TaskC -InstallerTracking $OptsBadC } catch { $Err = $_.Exception.Message }
          $Err | Should -Not -BeNullOrEmpty
          $Err | Should -Not -Match 'leakedpass'
        } finally { $TaskC.ArtifactOwner.Dispose() }
      }

      # P1-4: Incomplete native HTTP 206 probe with forged transport Sha256 MUST throw!
      $Global:R2ProbeUrl = $ProbeA
      $Global:R2DestUrl = $SharedDest
      $Global:R2Bytes = $Bytes
      $Global:R2Sha = $Sha
      Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
        param($Uri, $DestinationPath)
        [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2))
        return [pscustomobject]@{ DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 206; ResponseHeaders = "HTTP/1.1 206 Partial Content`r`nContent-Length: 2`r`n"; Completed = $false; Success = $true; BytesDownloaded = 2; ContentLength = 10; Sha256 = $Global:R2Sha }
      }
      $TaskIncProbe = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        { Get-DumplingsTaskUpdate -Context $TaskIncProbe -InstallerTracking @{ Validator = 'Hash'; ReadVersion = { '2.0.0' }; ResolveInstallerUrl = { $SharedDest }.GetNewClosure() } } | Should -Throw '*complete file*'
      } finally { $TaskIncProbe.ArtifactOwner.Dispose() }

      # P1-5: Valid assembled Delivery Optimization HTTP 206 destination download MUST SUCCEED!
      Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
        param($Uri, $DestinationPath)
        [IO.File]::WriteAllBytes($DestinationPath, $Global:R2Bytes)
        return [Dumplings.WinGetDownload.DownloadResult]@{
          DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 206
          ResponseHeaders = "HTTP/1.1 206 Partial Content`r`nContent-Range: bytes 0-$($Global:R2Bytes.Length - 1)/$($Global:R2Bytes.Length)`r`n"
          Method = 'DeliveryOptimization'; Completed = $true; Success = $true; ContentLength = $Global:R2Bytes.Length; BytesDownloaded = $Global:R2Bytes.Length; Sha256 = $Global:R2Sha
        }
      }
      $TaskDo206 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        $UDo = Get-DumplingsTaskUpdate -Context $TaskDo206 -InstallerTracking @{ Validator = 'Hash'; ReadVersion = { '2.0.0' }; ResolveInstallerUrl = { $SharedDest }.GetNewClosure() }
        $UDo.Outcome | Should -BeExactly 'New'
        $UDo.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $SharedDest
        $UDo.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Sha
      } finally { $TaskDo206.ArtifactOwner.Dispose() }
    }

    It 'Round-3 P0-1, P0-2, P1-3..8, P2-1..3: covers ordinary-update probe-exemption rejection, 3-poll direct transition protection, shared direct+promoted Poll 2, Full Path B acquisition, AnyUrl retry Poll 3, explicit-key/duplicate-selector matching, unprotected declared-hash conflict, forced legacy archive mismatch, and P2 strictness' {
      $ProbeA = 'https://cdn.example.test/latest/r3-a.msi'
      $ProbeB = 'https://cdn.example.test/latest/r3-b.msi'
      $Archive1 = 'https://cdn.example.test/archive/2.0.0/r3.msi'
      $Archive2 = 'https://cdn.example.test/archive/2.0.0/r3-other.msi'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('round3-payload-bytes')
      $Sha = Get-BytesSha256 $Bytes
      $Global:PromoPayloads[$ProbeA] = $Bytes
      $Global:PromoPayloads[$ProbeB] = $Bytes
      $Global:PromoPayloads[$Archive1] = $Bytes
      $Global:PromoPayloads[$Archive2] = $Bytes
      $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"r3a"') }
      $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"r3a"') }
      $Global:PromoProbeHeaders[$Archive1] = @{ ETag = @('"r3d"') }
      $Global:PromoGetHeaders[$Archive1] = @{ ETag = @('"r3d"') }
      $Net = New-MockNetHandlers

      # P0-1: Ordinary non-tracked update CANNOT forge SatisfiedProbeVerifications on $Update!
      $OrdFile = Join-Path $TestDrive 'ord-p01.msi'
      [IO.File]::WriteAllBytes($OrdFile, $Bytes)
      $TaskOrd = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Archive1 })
      try {
        $TaskOrd.CurrentState.Version = '2.0.0'
        $TaskOrd.InstallerFiles[$Archive1] = $OrdFile
        Register-DumplingsInstallerVerification -Context $TaskOrd -InstallerUrl $Archive1 -ExpectedHash ('0' * 64) -ChecksumAlgorithm 'SHA256' -Mode 'Enforce'
        $UOrd = Get-DumplingsTaskUpdate -Context $TaskOrd
        $ForgedDigest = $TaskOrd.InstallerVerifications[$Archive1].PolicyDigest
        $UOrd | Add-Member -NotePropertyName SatisfiedProbeVerifications -NotePropertyValue @{ $Archive1 = $ForgedDigest } -Force
        { Complete-DumplingsTaskUpdate -Context $TaskOrd -Update $UOrd } | Should -Throw '*checksum mismatch*'
      } finally { $TaskOrd.ArtifactOwner.Dispose() }

      # P0-2: 3-poll protection persistence after transitioning from promoted archive -> direct URL without resolver!
      $OptsP02_1 = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p02-3p'; ReadVersion = { '2.0.0' }
        ResolveInstallerUrl = {
          @{ InstallerUrl = $Archive1; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
        }.GetNewClosure()
      }
      $Task3P1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        $U3P1 = Get-DumplingsTaskUpdate -Context $Task3P1 -InstallerTracking $OptsP02_1
        Complete-DumplingsTaskUpdate -Context $Task3P1 -Update $U3P1

        # Poll 2: move probe directly to Archive1, remove resolver, retain Verification -> EvidenceChanged (protected).
        $Task3P2 = New-PromotionTask -LastState $Task3P1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Archive1 })
        try {
          $U3P2 = Get-DumplingsTaskUpdate -Context $Task3P2 -InstallerTracking @{
            Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p02-3p'; ReadVersion = { '2.0.0' }
            Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
          }
          Complete-DumplingsTaskUpdate -Context $Task3P2 -Update $U3P2

          # Poll 3a: remove Verification and perform normal check -> MUST throw immediately!
          $Task3P3Norm = New-PromotionTask -LastState $Task3P2.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Archive1 })
          try {
            { Get-DumplingsTaskUpdate -Context $Task3P3Norm -InstallerTracking @{
                Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p02-3p'; ReadVersion = { '2.0.0' }
              } } | Should -Throw '*previously enforced destination verification*'
          } finally { $Task3P3Norm.ArtifactOwner.Dispose() }

          # Poll 3b: remove Verification and run -Force -> MUST throw (protection survived Poll 2)!
          $Task3P3 = New-PromotionTask -LastState $Task3P2.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Archive1 })
          try {
            { Get-DumplingsTaskUpdate -Context $Task3P3 -InstallerTracking @{
                Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p02-3p'; ReadVersion = { '2.0.0' }
              } -Force } | Should -Throw '*previously enforced destination verification*'
          } finally { $Task3P3.ArtifactOwner.Dispose() }

          # Poll 3c (P0-2 retry): rotate probe to ProbeB with older LastModified under AnyUrl, remove Verification, resolve back to Archive1 -> MUST throw!
          $RetryPriorTs = 'Fri, 12 Jun 2026 07:55:43 GMT'
          $RetryOlderTs = 'Fri, 12 Jun 2026 07:55:25 GMT'
          $LmState = Copy-Object $Task3P2.CurrentState
          $LmArtKey = @($LmState.InstallerTracking.Artifacts.Keys)[0]
          $LmState.InstallerTracking.Artifacts[$LmArtKey]['ValidatorKind'] = 'LastModified'
          $LmState.InstallerTracking.Artifacts[$LmArtKey]['ValidatorName'] = 'Last-Modified'
          $LmState.InstallerTracking.Artifacts[$LmArtKey]['AcceptedValues'] = @('2026-06-12T07:55:43.0000000+00:00')
          $LmState.InstallerTracking.Artifacts[$LmArtKey]['LastAcceptedLastModified'] = '2026-06-12T07:55:43.0000000+00:00'
          $Global:PromoProbeHeaders[$ProbeB] = @{ 'Last-Modified' = @($RetryOlderTs) }
          $Opts3P3Retry = @{
            Validator = 'LastModified'; SkipOlderLastModified = $true; SkipOlderLastModifiedScope = 'AnyUrl'
            Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p02-3p'; ReadVersion = { '2.0.0' }
            ResolveInstallerUrl = { $Archive1 }.GetNewClosure()
          }
          $Task3P3Retry = New-PromotionTask -LastState $LmState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeB })
          try {
            { Get-DumplingsTaskUpdate -Context $Task3P3Retry -InstallerTracking $Opts3P3Retry -SubmitOnChanged } | Should -Throw '*previously enforced destination verification*'
          } finally { $Task3P3Retry.ArtifactOwner.Dispose() }
        } finally { $Task3P2.ArtifactOwner.Dispose() }
      } finally { $Task3P1.ArtifactOwner.Dispose() }

      # P1-3: Shared destination-to-probe (Row 0 direct Archive1 without own spec, Row 1 ProbeA -> Archive1 with Enforce)
      # succeeds on BOTH Poll 1 (New) AND Poll 2 (Unchanged, 0 downloads)!
      $InstMixShare = @(
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $Archive1 }
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }
      )
      $OptsMixShare = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p13-ms'; ReadVersion = { '2.0.0' }
        Installers = @(
          @{ InstallerIndex = 0 }
          @{ InstallerIndex = 1; ResolveInstallerUrl = { @{ InstallerUrl = $Archive1; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true } }.GetNewClosure() }
        )
      }
      $TaskMS1 = New-PromotionTask -Installers $InstMixShare
      try {
        $UMS1 = Get-DumplingsTaskUpdate -Context $TaskMS1 -InstallerTracking $OptsMixShare
        $UMS1.Outcome | Should -BeExactly 'New'
        Complete-DumplingsTaskUpdate -Context $TaskMS1 -Update $UMS1

        $Global:PromoDownloadCalls.Clear()
        $TaskMS2 = New-PromotionTask -LastState $TaskMS1.CurrentState -Installers $InstMixShare
        try {
          $UMS2 = Get-DumplingsTaskUpdate -Context $TaskMS2 -InstallerTracking $OptsMixShare
          $UMS2.Outcome | Should -BeExactly 'Unchanged'
          $Global:PromoDownloadCalls.Count | Should -Be 0
        } finally { $TaskMS2.ArtifactOwner.Dispose() }
      } finally { $TaskMS1.ArtifactOwner.Dispose() }

      # P1-4: Path B under Full ALWAYS acquires destination directly (does NOT skip via pre-existing InstallerFiles cache)!
      $PreCachedDest = Join-Path $TestDrive 'full-precached-dest.msi'
      [IO.File]::WriteAllBytes($PreCachedDest, $Bytes)
      $Global:PromoDownloadCalls.Clear()
      $TaskFullB = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        $TaskFullB.InstallerFiles[$Archive1] = $PreCachedDest
        $UFB = Get-DumplingsTaskUpdate -Context $TaskFullB -InstallerTracking @{
          Validator = 'Hash'; Download = $Net.Download; RequestKey = 'p14-full'; ReadVersion = { '2.0.0' }
          ResolveInstallerUrl = { $Archive1 }.GetNewClosure()
        }
        $UFB.Outcome | Should -BeExactly 'New'
        $Global:PromoDownloadCalls | Should -Contain $Archive1
      } finally { $TaskFullB.ArtifactOwner.Dispose() }

      # P1-5: AnyUrl OlderLastModified retry moving ProbeA -> ProbeB and resolving back to ProbeA produces valid state for Poll 3!
      # Uses the IDENTICAL ReadVersion scriptblock across all 3 polls so VersionReaderIdentity stays identical.
      $PriorTs = 'Fri, 12 Jun 2026 07:55:43 GMT'
      $OlderTs = 'Fri, 12 Jun 2026 07:55:25 GMT'
      $Global:AnyUrlVer = '2.0.0'
      $SharedAnyReader = { $Global:AnyUrlVer }
      $Global:PromoProbeHeaders[$ProbeA] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:PromoGetHeaders[$ProbeA] = @{ 'Last-Modified' = @($PriorTs) }
      $Global:PromoProbeHeaders[$ProbeB] = @{ 'Last-Modified' = @($OlderTs) }
      $Global:PromoGetHeaders[$ProbeB] = @{ 'Last-Modified' = @($OlderTs) }
      $TaskAny1 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        $UA1 = Get-DumplingsTaskUpdate -Context $TaskAny1 -InstallerTracking @{
          Validator = 'LastModified'; SkipOlderLastModified = $true; SkipOlderLastModifiedScope = 'AnyUrl'
          Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p15-any'; ReadVersion = $SharedAnyReader
          ResolveInstallerUrl = { $null }
        }
        Complete-DumplingsTaskUpdate -Context $TaskAny1 -Update $UA1

        $TaskAny2 = New-PromotionTask -LastState $TaskAny1.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeB })
        try {
          $UA2 = Get-DumplingsTaskUpdate -Context $TaskAny2 -InstallerTracking @{
            Validator = 'LastModified'; SkipOlderLastModified = $true; SkipOlderLastModifiedScope = 'AnyUrl'
            Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p15-any'; ReadVersion = $SharedAnyReader
            ResolveInstallerUrl = { $ProbeA }.GetNewClosure()
          }
          $UA2.Outcome | Should -BeExactly 'Changed'
          Complete-DumplingsTaskUpdate -Context $TaskAny2 -Update $UA2

          # Poll 3: ProbeB returns PriorTs with NEW bytes (v3.0.0) under the SAME ReadVersion -> MUST NOT false-fast-match!
          $BytesV3 = [Text.Encoding]::UTF8.GetBytes('round3-payload-v3-new')
          $Global:AnyUrlVer = '3.0.0'
          $Global:PromoPayloads[$ProbeB] = $BytesV3
          $Global:PromoPayloads[$Archive2] = $BytesV3
          $Global:PromoProbeHeaders[$ProbeB] = @{ 'Last-Modified' = @($PriorTs) }
          $Global:PromoGetHeaders[$ProbeB] = @{ 'Last-Modified' = @($PriorTs) }
          $TaskAny3 = New-PromotionTask -LastState $TaskAny2.CurrentState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeB })
          try {
            $UA3 = Get-DumplingsTaskUpdate -Context $TaskAny3 -InstallerTracking @{
              Validator = 'LastModified'; SkipOlderLastModified = $true; SkipOlderLastModifiedScope = 'AnyUrl'
              Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p15-any'; ReadVersion = $SharedAnyReader
              ResolveInstallerUrl = { $Archive2 }.GetNewClosure()
            }
            $UA3.Outcome | Should -BeExactly 'Updated'
            $UA3.CandidateState.Version | Should -BeExactly '3.0.0'
            $UA3.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $Archive2
          } finally { $TaskAny3.ArtifactOwner.Dispose() }
          # Restore ProbeB payload for subsequent checks
          $Global:PromoPayloads[$ProbeB] = $Bytes
        } finally { $TaskAny2.ArtifactOwner.Dispose() }
      } finally { $TaskAny1.ArtifactOwner.Dispose() }

      # P1-6: Explicitly keyed query-based rows succeed on Poll 2 & reordered Poll 2, while duplicate LastState selector throws!
      $QueryA = 'https://cdn.example.test/dl?id=1'
      $QueryB = 'https://cdn.example.test/dl?id=2'
      $Global:PromoPayloads[$QueryA] = $Bytes
      $Global:PromoPayloads[$QueryB] = $Bytes
      $Global:PromoProbeHeaders[$QueryA] = @{ ETag = @('"qa"') }
      $Global:PromoGetHeaders[$QueryA] = @{ ETag = @('"qa"') }
      $Global:PromoProbeHeaders[$QueryB] = @{ ETag = @('"qb"') }
      $Global:PromoGetHeaders[$QueryB] = @{ ETag = @('"qb"') }
      $TaskQ1 = New-PromotionTask -Installers @(
        [ordered]@{ InstallerUrl = $QueryA }
        [ordered]@{ InstallerUrl = $QueryB }
      )
      try {
        $UQ1 = Get-DumplingsTaskUpdate -Context $TaskQ1 -InstallerTracking @{
          Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p16-q'; ReadVersion = { '2.0.0' }
          Installers = @(@{ InstallerIndex = 0; Key = 'q-a' }, @{ InstallerIndex = 1; Key = 'q-b' })
        }
        Complete-DumplingsTaskUpdate -Context $TaskQ1 -Update $UQ1

        # Reordered explicitly keyed rows succeed cleanly!
        $TaskQ2 = New-PromotionTask -LastState $TaskQ1.CurrentState -Installers @(
          [ordered]@{ InstallerUrl = $QueryB }
          [ordered]@{ InstallerUrl = $QueryA }
        )
        try {
          $UQ2 = Get-DumplingsTaskUpdate -Context $TaskQ2 -InstallerTracking @{
            Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p16-q'; ReadVersion = { '2.0.0' }
            Installers = @(@{ InstallerIndex = 0; Key = 'q-b' }, @{ InstallerIndex = 1; Key = 'q-a' })
          }
          $UQ2.Outcome | Should -BeExactly 'Unchanged'
        } finally { $TaskQ2.ArtifactOwner.Dispose() }
      } finally { $TaskQ1.ArtifactOwner.Dispose() }

      # Duplicate selector in LastState.Installer (replacing arm64 with second x64) MUST throw!
      $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"r3a"') }
      $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"r3a"') }
      $DupState = Copy-Object $TaskMS1.CurrentState
      $DupState.Installer[0]['Architecture'] = 'x64'
      $TaskDup = New-PromotionTask -LastState $DupState -Installers $InstMixShare
      try {
        { Get-DumplingsTaskUpdate -Context $TaskDup -InstallerTracking $OptsMixShare } | Should -Throw '*contradict InstallerTracking*'
      } finally { $TaskDup.ArtifactOwner.Dispose() }

      # Duplicate dictionary Query selector in LastState.Installer on shared-URL explicitly keyed rows MUST throw!
      $TaskDictQ1 = New-PromotionTask -Installers @(
        [ordered]@{ InstallerUrl = $Archive1; Query = [ordered]@{ Arch = 'x64' } }
        [ordered]@{ InstallerUrl = $Archive1; Query = [ordered]@{ Arch = 'arm64' } }
      )
      try {
        $OptsDictQ = @{
          Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p16-dq'; ReadVersion = { '2.0.0' }
          Installers = @(@{ InstallerIndex = 0; Key = 'dq-x64' }, @{ InstallerIndex = 1; Key = 'dq-arm64' })
        }
        $UDQ1 = Get-DumplingsTaskUpdate -Context $TaskDictQ1 -InstallerTracking $OptsDictQ
        Complete-DumplingsTaskUpdate -Context $TaskDictQ1 -Update $UDQ1

        $DupDictQ = Copy-Object $TaskDictQ1.CurrentState
        $DupDictQ.Installer[1]['Query'] = [ordered]@{ Arch = 'x64' }
        $TaskDictQ2 = New-PromotionTask -LastState $DupDictQ -Installers @(
          [ordered]@{ InstallerUrl = $Archive1; Query = [ordered]@{ Arch = 'x64' } }
          [ordered]@{ InstallerUrl = $Archive1; Query = [ordered]@{ Arch = 'arm64' } }
        )
        try {
          { Get-DumplingsTaskUpdate -Context $TaskDictQ2 -InstallerTracking $OptsDictQ } | Should -Throw '*contradict InstallerTracking*'
        } finally { $TaskDictQ2.ArtifactOwner.Dispose() }
      } finally { $TaskDictQ1.ArtifactOwner.Dispose() }

      # P1-7: Conflicting declared InstallerSha256 on unprotected shared destination MUST throw!
      $TaskUnpConf = New-PromotionTask -Installers @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA; InstallerSha256 = ('1' * 64) }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $ProbeB; InstallerSha256 = ('2' * 64) }
      )
      try {
        $OptsUnpConf = @{
          Validator = 'Hash'; Download = $Net.Download; RequestKey = 'p17-u'; ReadVersion = { '2.0.0' }
          ResolveInstallerUrl = { $Archive1 }.GetNewClosure()
        }
        { Get-DumplingsTaskUpdate -Context $TaskUnpConf -InstallerTracking $OptsUnpConf } | Should -Throw '*Conflicting declared InstallerSha256*'
      } finally { $TaskUnpConf.ArtifactOwner.Dispose() }

      # P1-8: Forced legacy bootstrap with unchanged bytes returning a different archive MUST throw!
      $LegacyArchState = [ordered]@{
        Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Archive1 }); Locale = @()
        Mode = $true; ETag = '"r3a"'; InstallerSha256 = $Sha
      }
      $TaskLegForce = New-PromotionTask -LastState $LegacyArchState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        $OptsLegForce = @{
          Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p18-f'; ReadVersion = { '2.0.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'ETag'; Values = @('"r3a"'); Sha256 = $Sha; Promoted = $true })
          ResolveInstallerUrl = { $Archive2 }.GetNewClosure()
        }
        { Get-DumplingsTaskUpdate -Context $TaskLegForce -InstallerTracking $OptsLegForce -Force } | Should -Throw '*Legacy promoted archive URL mismatch*'
      } finally { $TaskLegForce.ArtifactOwner.Dispose() }

      # P2-1: Explicit null DestinationVerificationExpiresAtUtc, VerificationExpiresAtUtc, and BOTH -> strict Unchanged with 0 resolver calls & 0 downloads (even under CachedOnly)!
      $Global:NullExpResolveCount = 0
      $OptsNullExpInst = @{
        Validator = 'ETag'; Probe = $Net.Probe; Download = $Net.Download; RequestKey = 'p21-exp'; ReadVersion = { '2.0.0' }
        Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
        ResolveInstallerUrl = {
          $Global:NullExpResolveCount++
          @{ InstallerUrl = $Archive1; Verification = @{ ExpectedHash = $Sha; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true }
        }.GetNewClosure()
      }
      $Global:PromoProbeHeaders[$ProbeA] = @{ ETag = @('"r3a"') }
      $Global:PromoGetHeaders[$ProbeA] = @{ ETag = @('"r3a"') }
      $TaskExpBase = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        $UEB = Get-DumplingsTaskUpdate -Context $TaskExpBase -InstallerTracking $OptsNullExpInst
        Complete-DumplingsTaskUpdate -Context $TaskExpBase -Update $UEB

        foreach ($ExpCase in @(
            @{ Name = 'dest null'; DestNull = $true; ProbeNull = $false }
            @{ Name = 'probe null'; DestNull = $false; ProbeNull = $true }
            @{ Name = 'both null'; DestNull = $true; ProbeNull = $true }
          )) {
          $NullExpState = Copy-Object $TaskExpBase.CurrentState
          $ArtK = @($NullExpState.InstallerTracking.Artifacts.Keys)[0]
          if ($ExpCase.DestNull) { $NullExpState.InstallerTracking.Artifacts[$ArtK]['DestinationVerificationExpiresAtUtc'] = $null }
          if ($ExpCase.ProbeNull) { $NullExpState.InstallerTracking.Artifacts[$ArtK]['VerificationExpiresAtUtc'] = $null }
          $Global:PromoDownloadCalls.Clear()
          $Global:NullExpResolveCount = 0
          $TaskNullExp = New-PromotionTask -LastState $NullExpState -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA }) -Config @{ WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
          try {
            $UNullExp = Get-DumplingsTaskUpdate -Context $TaskNullExp -InstallerTracking $OptsNullExpInst
            $UNullExp.Outcome | Should -BeExactly 'Unchanged' -Because "Null expiry case ($($ExpCase.Name)) must fast-match Unchanged"
            $Global:NullExpResolveCount | Should -Be 0 -Because "Null expiry case ($($ExpCase.Name)) must make 0 resolver calls"
            $Global:PromoDownloadCalls.Count | Should -Be 0 -Because "Null expiry case ($($ExpCase.Name)) must make 0 downloads"
          } finally { $TaskNullExp.ArtifactOwner.Dispose() }
        }
      } finally { $TaskExpBase.ArtifactOwner.Dispose() }

      $TaskP2 = New-PromotionTask -Installers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ProbeA })
      try {
        $OptsNullReuse = @{
          Validator = 'Value'; ValidatorValue = $Sha; Download = $Net.Download; RequestKey = 'p22'; ReadVersion = { '2.0.0' }
          ResolveInstallerUrl = { @{ InstallerUrl = $Archive1; ReuseProbeOnMatchingDestinationChecksum = $null } }.GetNewClosure()
        }
        { Get-DumplingsTaskUpdate -Context $TaskP2 -InstallerTracking $OptsNullReuse } | Should -Throw '*must be a boolean*'

        $OptsNewlineSha = @{
          Validator = 'Value'; ValidatorValue = $Sha; Download = $Net.Download; RequestKey = 'p23'; ReadVersion = { '2.0.0' }
          ResolveInstallerUrl = { @{ InstallerUrl = $Archive1; Verification = @{ ExpectedHash = "$Sha`n"; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }; ReuseProbeOnMatchingDestinationChecksum = $true } }.GetNewClosure()
        }
        { Get-DumplingsTaskUpdate -Context $TaskP2 -InstallerTracking $OptsNewlineSha } | Should -Throw '*exact 64-character hexadecimal SHA-256*'
      } finally { $TaskP2.ArtifactOwner.Dispose() }
    }
  }
}
