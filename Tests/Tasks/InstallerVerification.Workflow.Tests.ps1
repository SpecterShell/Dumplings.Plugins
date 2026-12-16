# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares setup variables across test blocks.')]
param()

Describe 'Installer verification workflow integration' -Tag Unit, Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package, WinGet.Manifest
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Global -Force -ErrorAction Stop

    function New-WorkflowTestKeyPair {
      $Ec = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
      [pscustomobject]@{
        Key = $Ec
        Pem = $Ec.ExportSubjectPublicKeyInfoPem()
      }
    }

    function Get-EcdsaBase64Signature {
      param ([Parameter(Mandatory)]$KeyPair, [Parameter(Mandatory)][byte[]]$Bytes)
      [Convert]::ToBase64String($KeyPair.Key.SignData($Bytes, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence))
    }

    function New-TestTaskDir {
      param ([Parameter(Mandatory)][string]$Name, [Collections.IDictionary]$Config = @{})
      $Dir = Join-Path $TestDrive ($Name + '-' + [guid]::NewGuid().ToString('N'))
      New-Item -ItemType Directory -Path $Dir -Force | Out-Null
      [IO.File]::WriteAllText((Join-Path $Dir 'Script.ps1'), 'param($Context)')
      $Dir
    }

    function New-MinimalManifest {
      param ([string]$Id = 'Contoso.App', [string]$Version = '1.0.0', [string[]]$Urls = @('https://example.test/app-1.0.0.exe'))
      $Installers = [Collections.IDictionary[]]@(foreach ($u in $Urls) {
          [ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = $u; InstallerSha256 = ('A' * 64) }
        })
      New-WinGetManifestModel -PackageIdentifier $Id -PackageVersion $Version -ManifestVersion '1.10.0' `
        -InstallerDefaults ([ordered]@{}) -Installers $Installers `
        -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Contoso'; PackageName = 'App'; License = 'MIT'; ShortDescription = 'Test' }) `
        -Localizations @() -SourceFormat Memory
    }

    $Script:Kp1 = New-WorkflowTestKeyPair
    $Script:Kp2 = New-WorkflowTestKeyPair
  }

  AfterAll {
    if ($Script:Kp1) { $Script:Kp1.Key.Dispose() }
    if ($Script:Kp2) { $Script:Kp2.Key.Dispose() }
  }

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
  }

  AfterEach {
    $Global:DumplingsPreference = $Script:SavedPref
  }

  Context 'Pre-acceptance enforcement and zero-effect guarantee' {
    It 'rejects an ordinary release BEFORE state write, notification, or manifest submission even with EnableSubmit=false' {
      $Dir = New-TestTaskDir -Name 'preaccept-fail'
      $Payload = [Text.Encoding]::UTF8.GetBytes('good-payload-v2')
      $BadSig = Get-EcdsaBase64Signature -KeyPair $Script:Kp2 -Bytes $Payload
      $Url = 'https://example.test/releases/app-2.0.0.exe'

      $Services = @{
        'WinGet.Download' = @{
          'Invoke-WinGetInstallerDownload' = {
            param($Uri, $DestinationPath)
            [IO.File]::WriteAllBytes($DestinationPath, $Payload)
            [pscustomobject]@{ DestinationPath = $DestinationPath; Completed = $true }
          }.GetNewClosure()
        }
        'Network.InstallerTracking.SidecarFetcher' = @{
          Fetch = { param($u, $h, $m) $BadSig }.GetNewClosure()
        }
      }
      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.App'
        Path     = $Dir
        Services = $Services
        Config   = [ordered]@{
          StateFormat           = 2
          WinGetIdentifier      = 'Contoso.App'
          InstallerVerification = [ordered]@{
            Required         = $true
            Mode             = 'Enforce'
            RequireSignature = $true
            TrustRoots       = [ordered]@{
              release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' }
            }
          }
        }
      }
      try {
        Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { throw 'Should never queue message on failed verification' }
        $Task.LastState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/releases/app-1.0.0.exe' }); Locale = @() }
        $Task.Status.Clear()
        $Task.CurrentState.Version = '2.0.0'
        $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = $Url }
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $Url -SignatureUrl "${Url}.sig"

        $Update = Get-DumplingsTaskUpdate -Context $Task
        { Complete-DumplingsTaskUpdate -Context $Task -Update $Update } | Should -Throw '*verification failed*'

        # Zero acceptance effects: no state file, no SnapshotId, no message, LastState preserved!
        Test-Path -LiteralPath (Join-Path $Dir 'State.yaml') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $Dir 'Log_1.yaml') | Should -BeFalse
        $Task.SnapshotId | Should -BeNullOrEmpty
        $Task.LastState.Version | Should -BeExactly '1.0.0'
        $Task.MessageEnabled | Should -BeFalse
        Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'fails closed on an empty static InstallerVerification: {} mapping and honors case-insensitive cachedonly policy' {
      $Dir = New-TestTaskDir -Name 'empty-static-policy'
      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name   = 'Contoso.EmptyPolicy'
        Path   = $Dir
        Config = [ordered]@{
          StateFormat                      = 2
          WinGetInstallerAcquisitionPolicy = 'cachedonly'
          InstallerVerification            = [ordered]@{}
        }
      }
      try {
        $Task.CurrentState.Version = '2.0.0'
        $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.0.0.exe' }
        $Update = Get-DumplingsTaskUpdate -Context $Task
        { Complete-DumplingsTaskUpdate -Context $Task -Update $Update } | Should -Throw '*no verification specification was registered*'

        # Even with a valid registration, lowercase 'cachedonly' still refuses to download on cache miss!
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl 'https://example.test/app-2.0.0.exe' -ExpectedHash ('A' * 64)
        $Update2 = Get-DumplingsTaskUpdate -Context $Task
        { Complete-DumplingsTaskUpdate -Context $Task -Update $Update2 } | Should -Throw '*CachedOnly*'
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'rejects an ordinary candidate with a valid publisher signature but mistaken declared InstallerSha256 before adopting state' {
      $Dir = New-TestTaskDir -Name 'declared-sha-mismatch'
      $Payload = [Text.Encoding]::UTF8.GetBytes('valid-signed-bytes')
      $GoodSig = Get-EcdsaBase64Signature -KeyPair $Script:Kp1 -Bytes $Payload
      $Url = 'https://example.test/releases/app-2.0.0.exe'

      $Services = @{
        'WinGet.Download' = @{
          'Invoke-WinGetInstallerDownload' = {
            param($Uri, $DestinationPath)
            [IO.File]::WriteAllBytes($DestinationPath, $Payload)
            [pscustomobject]@{ DestinationPath = $DestinationPath; Completed = $true }
          }.GetNewClosure()
        }
        'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = { param($u, $h, $m) $GoodSig }.GetNewClosure() }
      }
      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.App'
        Path     = $Dir
        Services = $Services
        Config   = [ordered]@{
          StateFormat           = 2
          WinGetIdentifier      = 'Contoso.App'
          InstallerVerification = [ordered]@{
            Required   = $true
            TrustRoots = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' } }
          }
        }
      }
      try {
        $Task.CurrentState.Version = '2.0.0'
        $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = ('0' * 64) }
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $Url -SignatureUrl "${Url}.sig"

        $Update = Get-DumplingsTaskUpdate -Context $Task
        { Complete-DumplingsTaskUpdate -Context $Task -Update $Update } | Should -Throw '*InstallerSha256 mismatch*'
        Test-Path -LiteralPath (Join-Path $Dir 'Log_1.yaml') | Should -BeFalse
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'enforces CachedOnly with zero downloader calls on Complete-DumplingsTaskUpdate, Write-DumplingsTaskState, and Write-DumplingsTaskSnapshot' {
      $Dir = New-TestTaskDir -Name 'cachedonly-guard'
      $Url = 'https://example.test/releases/app-2.0.0.exe'
      $DownloadCalls = [ref]0
      $Services = @{
        'WinGet.Download' = @{
          'Invoke-WinGetInstallerDownload' = {
            param($Uri, $DestinationPath)
            $DownloadCalls.Value++
            throw 'Downloader must not be called under CachedOnly'
          }.GetNewClosure()
        }
        'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = { param($u, $h, $m) 'unused' } }
      }
      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.App'
        Path     = $Dir
        Services = $Services
        Config   = [ordered]@{
          StateFormat                     = 2
          WinGetIdentifier                = 'Contoso.App'
          WinGetInstallerAcquisitionPolicy = 'CachedOnly'
          InstallerVerification           = [ordered]@{
            Required   = $true
            TrustRoots = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' } }
          }
        }
      }
      try {
        $Task.CurrentState.Version = '2.0.0'
        $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = $Url }
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $Url -SignatureUrl "${Url}.sig"

        $Update = Get-DumplingsTaskUpdate -Context $Task
        { Complete-DumplingsTaskUpdate -Context $Task -Update $Update } | Should -Throw '*CachedOnly*'
        { Write-DumplingsTaskState -Context $Task } | Should -Throw '*CachedOnly*'
        { Write-DumplingsTaskSnapshot -Context $Task -CurrentState $Task.CurrentState } | Should -Throw '*CachedOnly*'
        { Send-DumplingsTaskMessage -Context $Task -CurrentState $Task.CurrentState } | Should -Throw '*InstallerSha256*'

        $DownloadCalls.Value | Should -Be 0
        Test-Path -LiteralPath (Join-Path $Dir 'Log_1.yaml') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $Dir 'State.yaml') | Should -BeFalse
        $Task.SnapshotId | Should -BeNullOrEmpty
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'enforces static policy floor precedence (forbids Warn downgrade or unauthorized trust root)' {
      $Dir = New-TestTaskDir -Name 'floor-precedence'
      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name   = 'Contoso.App'
        Path   = $Dir
        Config = [ordered]@{
          InstallerVerification = [ordered]@{
            Required           = $true
            Mode               = 'Enforce'
            RequireSignature   = $true
            SignatureTrustRoot = 'release'
            TrustRoots         = [ordered]@{
              release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' }
              other   = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp2.Pem; Profile = 'EcdsaP256Sha256DerBase64' }
            }
          }
        }
      }
      try {
        { Register-DumplingsInstallerVerification -Context $Task -InstallerUrl 'https://example.test/a.exe' -SignatureUrl 'https://example.test/a.exe.sig' -Mode Warn } | Should -Throw '*downgrade*'
        { Register-DumplingsInstallerVerification -Context $Task -InstallerUrl 'https://example.test/a.exe' -SignatureUrl 'https://example.test/a.exe.sig' -SignatureTrustRoot 'other' } | Should -Throw '*override*'
        { Register-DumplingsInstallerVerification -Context $Task -InstallerUrl 'https://example.test/a.exe' -ExpectedHash ('A' * 64) } | Should -Throw '*RequireSignature*'
      } finally { $Task.ArtifactOwner.Dispose() }
    }
  }

  Context 'InstallerTracking CachedOnly, declared hash, receipt merge, and FastMatch invalidation' {
    It 'enforces CachedOnly miss (0 downloads, 0 ReadVersion) and CachedOnly hit (0 downloads), plus declared hash mismatch on both download and FastMatch' {
      $Dir = New-TestTaskDir -Name 'tracking-tests'
      $Payload = [Text.Encoding]::UTF8.GetBytes('2.0.0')
      $PayloadSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload))
      $GoodSig = Get-EcdsaBase64Signature -KeyPair $Script:Kp1 -Bytes $Payload
      $Url = 'https://example.test/tracked.exe'

      $DlCount = [ref]0
      $RvCount = [ref]0
      $TrackOpts = @{
        Validator   = 'Value'
        ValidatorValue = 'v2'
        RequestKey  = 'trk'
        Download    = {
          param($u, $dest)
          $DlCount.Value++
          [IO.File]::WriteAllBytes($dest, $Payload)
          @{ Path = $dest; OwnsFile = $true }
        }.GetNewClosure()
        ReadVersion = {
          param($p)
          $RvCount.Value++
          [IO.File]::ReadAllText($p)
        }.GetNewClosure()
      }

      # 1. CachedOnly miss -> 0 downloads, 0 ReadVersion
      $TaskMiss = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.Tracked'
        Path     = $Dir
        Services = @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = { param($u, $h, $m) $GoodSig }.GetNewClosure() } }
        Config   = [ordered]@{
          WinGetInstallerAcquisitionPolicy = 'CachedOnly'
          InstallerVerification            = [ordered]@{
            Required   = $true
            TrustRoots = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' } }
          }
        }
      }
      try {
        $TaskMiss.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = $Url }
        Register-DumplingsInstallerVerification -Context $TaskMiss -InstallerUrl $Url -SignatureUrl "${Url}.sig"
        { Get-DumplingsTaskUpdate -Context $TaskMiss -InstallerTracking $TrackOpts } | Should -Throw '*CachedOnly*'
        $DlCount.Value | Should -Be 0
        $RvCount.Value | Should -Be 0

        # 2. CachedOnly hit -> 0 downloads, succeeds (ReadVersion runs once to read version)
        $CachedPath = Join-Path $Dir 'cached-tracked.exe'
        [IO.File]::WriteAllBytes($CachedPath, $Payload)
        $TaskMiss.InstallerFiles[$Url] = $CachedPath
        $Hit = Get-DumplingsTaskUpdate -Context $TaskMiss -InstallerTracking $TrackOpts
        $Hit.Accepted | Should -BeTrue
        $DlCount.Value | Should -Be 0
        $RvCount.Value | Should -Be 1
      } finally { $TaskMiss.ArtifactOwner.Dispose() }

      # 3. Tampered signature rejects BEFORE ReadVersion
      $RvCount.Value = 0
      $BadSig = Get-EcdsaBase64Signature -KeyPair $Script:Kp2 -Bytes $Payload
      $TaskTamper = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.Tracked'
        Path     = $Dir
        Services = @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = { param($u, $h, $m) $BadSig }.GetNewClosure() } }
        Config   = [ordered]@{
          InstallerVerification = [ordered]@{
            Required   = $true
            TrustRoots = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' } }
          }
        }
      }
      try {
        $TaskTamper.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = $Url }
        Register-DumplingsInstallerVerification -Context $TaskTamper -InstallerUrl $Url -SignatureUrl "${Url}.sig"
        { Get-DumplingsTaskUpdate -Context $TaskTamper -InstallerTracking $TrackOpts } | Should -Throw '*verification failed*'
        $RvCount.Value | Should -Be 0
      } finally { $TaskTamper.ArtifactOwner.Dispose() }

      # 4. Mistaken declared InstallerSha256 rejected on BOTH download branch AND FastMatch branch
      $TaskSha = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.Tracked'
        Path     = $Dir
        Services = @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = { param($u, $h, $m) $GoodSig }.GetNewClosure() } }
        Config   = [ordered]@{
          InstallerVerification = [ordered]@{
            Required   = $true
            TrustRoots = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' } }
          }
        }
      }
      try {
        $RvCount.Value = 0
        $TaskSha.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = ('0' * 64) })
        Register-DumplingsInstallerVerification -Context $TaskSha -InstallerUrl $Url -SignatureUrl "${Url}.sig"
        { Get-DumplingsTaskUpdate -Context $TaskSha -InstallerTracking $TrackOpts } | Should -Throw '*InstallerSha256 mismatch*'
        $RvCount.Value | Should -Be 0

        # Succeed with matching hash, then test FastMatch with mistaken declared hash
        $TaskSha.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = $PayloadSha })
        $OkUpdate = Get-DumplingsTaskUpdate -Context $TaskSha -InstallerTracking $TrackOpts
        $OkUpdate.Accepted | Should -BeTrue
        $SavedLast = Copy-Object $OkUpdate.CandidateState

        # FastMatch with bad declared hash fails closed!
        $BadFastState = [ordered]@{ Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = ('F' * 64) }); Locale = @() }
        { Get-DumplingsTaskUpdate -Context $TaskSha -CurrentState $BadFastState -LastState $SavedLast -InstallerTracking $TrackOpts } | Should -Throw '*InstallerSha256 mismatch*'

        # Rotating key file at same path OR changing ExpectedVersion/ChecksumSig invalidates FastMatch!
        $TaskSha.InstallerVerifications.Clear()
        Register-DumplingsInstallerVerification -Context $TaskSha -InstallerUrl $Url -SignatureUrl "${Url}.sig" -ExpectedVersion '2.0.1'
        $DlBefore = $DlCount.Value
        $InvUpdate = Get-DumplingsTaskUpdate -Context $TaskSha -CurrentState ([ordered]@{ Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url }); Locale = @() }) -LastState $SavedLast -InstallerTracking $TrackOpts
        $DlCount.Value | Should -BeGreaterThan $DlBefore
        $InvUpdate.Artifacts[0].Downloaded | Should -BeTrue
      } finally { $TaskSha.ArtifactOwner.Dispose() }
    }

    It 'invalidates FastMatch on key-file rotation or checksum-signature change, merges shared-bytes FileEvidence, and never caches Warn failures' {
      $Dir = New-TestTaskDir -Name 'rotation-and-merge'
      New-Item -ItemType Directory -Path (Join-Path $Dir 'keys') -Force | Out-Null
      $KeyFile = Join-Path $Dir 'keys\release.pub'
      [IO.File]::WriteAllText($KeyFile, $Script:Kp1.Pem)

      $Payload = [Text.Encoding]::UTF8.GetBytes('3.0.0')
      $PayloadSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload))
      $SumsText = "${PayloadSha}  shared.exe`n"
      $SumsSig1 = Get-EcdsaBase64Signature -KeyPair $Script:Kp1 -Bytes ([Text.Encoding]::UTF8.GetBytes($SumsText))
      $SumsSig2 = Get-EcdsaBase64Signature -KeyPair $Script:Kp2 -Bytes ([Text.Encoding]::UTF8.GetBytes($SumsText))
      $Url = 'https://example.test/shared.exe'

      $DlCount = [ref]0
      $SharedFile = Join-Path $Dir 'shared-dl.exe'
      [IO.File]::WriteAllBytes($SharedFile, $Payload)
      $TrackOpts = @{
        Validator      = 'Value'
        ValidatorValue = 'v3'
        RequestKey     = 'rot'
        Download       = { param($u, $dest) $DlCount.Value++; @{ Path = $SharedFile } }.GetNewClosure()
        ReadVersion    = { param($p) [IO.File]::ReadAllText($p) }
      }
      $ActiveSig = [ref]$SumsSig1
      $Fetcher = {
        param($u, $h, $m)
        if ($u -like '*.sig*') { $ActiveSig.Value } else { $SumsText }
      }.GetNewClosure()

      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.Rotate'
        Path     = $Dir
        Services = @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $Fetcher } }
        Config   = [ordered]@{
          InstallerVerification = [ordered]@{
            Required   = $true
            TrustRoots = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKeyFile = 'keys/release.pub'; Profile = 'EcdsaP256Sha256DerBase64' } }
          }
        }
      }
      try {
        # Two distinct URLs sharing the SAME physical file path with TWO DISTINCT verification policies must merge both receipts!
        $UrlUser = 'https://example.test/shared-user.exe'
        $UrlMachine = 'https://example.test/shared-machine.exe'
        $SumsUser = "${PayloadSha}  shared-user.exe`n"
        $SumsMachine = "${PayloadSha}  shared-machine.exe`n"
        $SigUser = Get-EcdsaBase64Signature -KeyPair $Script:Kp1 -Bytes ([Text.Encoding]::UTF8.GetBytes($SumsUser))
        $SigMachine = Get-EcdsaBase64Signature -KeyPair $Script:Kp1 -Bytes ([Text.Encoding]::UTF8.GetBytes($SumsMachine))
        $MultiFetcher = {
          param($u, $h, $m)
          switch -Wildcard ($u) {
            '*user.sums.sig' { $SigUser }
            '*user.sums' { $SumsUser }
            '*machine.sums.sig' { $SigMachine }
            '*machine.sums' { $SumsMachine }
            default { $ActiveSig.Value }
          }
        }.GetNewClosure()
        $MultiTask = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'Contoso.MultiMerge'
          Path     = $Dir
          Services = @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $MultiFetcher } }
          Config   = Copy-Object $Task.Config
        }
        try {
          $DualDistinct = [ordered]@{
            Installer = @(
              [ordered]@{ Architecture = 'x64'; Scope = 'user'; InstallerUrl = $UrlUser }
              [ordered]@{ Architecture = 'x64'; Scope = 'machine'; InstallerUrl = $UrlMachine }
            )
            Locale = @()
          }
          Register-DumplingsInstallerVerification -Context $MultiTask -InstallerUrl $UrlUser -ChecksumUrl 'https://example.test/user.sums' -ChecksumSignatureUrl 'https://example.test/user.sums.sig'
          Register-DumplingsInstallerVerification -Context $MultiTask -InstallerUrl $UrlMachine -ChecksumUrl 'https://example.test/machine.sums' -ChecksumSignatureUrl 'https://example.test/machine.sums.sig'
          $MergedRes = Get-DumplingsTaskUpdate -Context $MultiTask -CurrentState $DualDistinct -InstallerTracking $TrackOpts
          $MergedRes.Accepted | Should -BeTrue
          # BOTH distinct PolicyDigest receipts must survive on the shared file path!
          $MergedRes.FileEvidence[$SharedFile].Verifications.Count | Should -Be 2

          # Row 2 failure must prevent Row 1 ReadVersion from EVER running!
          $RowRvCount = [ref]0
          $TwoPassOpts = @{
            Validator      = 'Value'; ValidatorValue = 'v3'; RequestKey = 'twopass'
            Download       = { param($u, $dest) @{ Path = $SharedFile } }.GetNewClosure()
            ReadVersion    = { param($p) $RowRvCount.Value++; '3.0.0' }.GetNewClosure()
          }
          $FailRow2Fetcher = {
            param($u, $h, $m)
            if ($u -like '*machine.sums.sig') { $SumsSig2 }
            elseif ($u -like '*machine.sums') { $SumsMachine }
            elseif ($u -like '*user.sums.sig') { $SigUser }
            else { $SumsUser }
          }.GetNewClosure()
          $TwoPassTask = New-DumplingsPackageTaskContext -Properties @{
            Name     = 'Contoso.TwoPass'
            Path     = $Dir
            Services = @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $FailRow2Fetcher } }
            Config   = Copy-Object $Task.Config
          }
          try {
            Register-DumplingsInstallerVerification -Context $TwoPassTask -InstallerUrl $UrlUser -ChecksumUrl 'https://example.test/user.sums' -ChecksumSignatureUrl 'https://example.test/user.sums.sig'
            Register-DumplingsInstallerVerification -Context $TwoPassTask -InstallerUrl $UrlMachine -ChecksumUrl 'https://example.test/machine.sums' -ChecksumSignatureUrl 'https://example.test/machine.sums.sig'
            { Get-DumplingsTaskUpdate -Context $TwoPassTask -CurrentState $DualDistinct -InstallerTracking $TwoPassOpts } | Should -Throw '*verification failed*'
            $RowRvCount.Value | Should -Be 0
          } finally { $TwoPassTask.ArtifactOwner.Dispose() }

          # Conflicting tracking Verification option vs registered task verification must throw!
          $ConflictOpts = Copy-Object $TrackOpts
          $ConflictOpts['Verification'] = @{ ExpectedHash = $PayloadSha }
          { Get-DumplingsTaskUpdate -Context $MultiTask -CurrentState ([ordered]@{ Installer = @([ordered]@{ Architecture = 'x64'; Scope = 'user'; InstallerUrl = $UrlUser }); Locale = @() }) -InstallerTracking $ConflictOpts } | Should -Throw '*Conflicting installer verification*'
        } finally { $MultiTask.ArtifactOwner.Dispose() }

        $TwoEntries = [ordered]@{
          Installer = @(
            [ordered]@{ Architecture = 'x64'; Scope = 'user'; InstallerUrl = $Url }
            [ordered]@{ Architecture = 'x64'; Scope = 'machine'; InstallerUrl = $Url }
          )
          Locale = @()
        }
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $Url -ChecksumUrl 'https://example.test/SHA256SUMS' -ChecksumSignatureUrl 'https://example.test/SHA256SUMS.sig'
        $First = Get-DumplingsTaskUpdate -Context $Task -CurrentState $TwoEntries -InstallerTracking $TrackOpts
        $First.Accepted | Should -BeTrue
        $First.FileEvidence[$SharedFile].Verifications.Count | Should -Be 1
        $Saved = Copy-Object $First.CandidateState

        # Changing ONLY ChecksumSignatureUrl invalidates FastMatch!
        $Task.InstallerVerifications.Clear()
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $Url -ChecksumUrl 'https://example.test/SHA256SUMS' -ChecksumSignatureUrl 'https://example.test/SHA256SUMS.sig2'
        $Before = $DlCount.Value
        $ChangedSig = Get-DumplingsTaskUpdate -Context $Task -CurrentState $TwoEntries -LastState $Saved -InstallerTracking $TrackOpts
        $DlCount.Value | Should -BeGreaterThan $Before
        $Saved2 = Copy-Object $ChangedSig.CandidateState

        # Rotating key file at the SAME path invalidates FastMatch (fails against old sig1, passes with sig2 AND completes cleanly!)
        [IO.File]::WriteAllText($KeyFile, $Script:Kp2.Pem)
        { Get-DumplingsTaskUpdate -Context $Task -CurrentState $TwoEntries -LastState $Saved2 -InstallerTracking $TrackOpts } | Should -Throw '*verification failed*'
        $ActiveSig.Value = $SumsSig2
        $Before2 = $DlCount.Value
        $Rotated = Get-DumplingsTaskUpdate -Context $Task -CurrentState $TwoEntries -LastState $Saved2 -InstallerTracking $TrackOpts
        $DlCount.Value | Should -BeGreaterThan $Before2
        $Rotated.Accepted | Should -BeTrue
        $Global:DumplingsPreference.EnableMessage = $false
        $Global:DumplingsPreference.EnableWrite = $false
        Complete-DumplingsTaskUpdate -Context $Task -Update $Rotated
        $Task.CurrentState.Version | Should -BeExactly '3.0.0'

        # Two-row regression: row 2 download mutates row 1's shared borrowed path -> 0 ReadVersion calls!
        $MutatedShared = Join-Path $Dir 'mutated-shared.exe'
        $MutRvCount = [ref]0
        $MutCall = [ref]0
        $MutOpts = @{
          Validator = 'Hash'; RequestKey = 'mut'
          Download  = {
            param($u, $dest)
            $MutCall.Value++
            if ($MutCall.Value -eq 1) {
              [IO.File]::WriteAllBytes($MutatedShared, [Text.Encoding]::UTF8.GetBytes('row1-bytes'))
            } else {
              [IO.File]::WriteAllBytes($MutatedShared, [Text.Encoding]::UTF8.GetBytes('row2-mutated-longer-bytes'))
            }
            @{ Path = $MutatedShared }
          }.GetNewClosure()
          ReadVersion = { param($p) $MutRvCount.Value++; '1.0.0' }.GetNewClosure()
        }
        $MutTask = New-DumplingsPackageTaskContext -Properties @{ Name = 'Contoso.Mutate'; Path = $Dir }
        try {
          $MutState = [ordered]@{
            Installer = @(
              [ordered]@{ Architecture = 'x64'; Scope = 'user'; InstallerUrl = 'https://example.test/mut-1.exe' }
              [ordered]@{ Architecture = 'x64'; Scope = 'machine'; InstallerUrl = 'https://example.test/mut-2.exe' }
            )
            Locale = @()
          }
          { Get-DumplingsTaskUpdate -Context $MutTask -CurrentState $MutState -InstallerTracking $MutOpts } | Should -Throw '*changed after verification*'
          $MutRvCount.Value | Should -Be 0
        } finally { $MutTask.ArtifactOwner.Dispose() }

        # Shared-URL tracking: optional verification on ONLY one row still checks conflicting declared hash on sibling row in BOTH orders!
        $OptTask = New-DumplingsPackageTaskContext -Properties @{ Name = 'Contoso.OptShared'; Path = $Dir }
        try {
          $SharedA = [ordered]@{
            Installer = @(
              [ordered]@{ Architecture = 'x64'; Scope = 'user'; InstallerUrl = $Url; InstallerSha256 = $PayloadSha }
              [ordered]@{ Architecture = 'x64'; Scope = 'machine'; InstallerUrl = $Url; InstallerSha256 = ('0' * 64) }
            )
            Locale = @()
          }
          $SharedB = [ordered]@{
            Installer = @(
              [ordered]@{ Architecture = 'x64'; Scope = 'user'; InstallerUrl = $Url; InstallerSha256 = ('0' * 64) }
              [ordered]@{ Architecture = 'x64'; Scope = 'machine'; InstallerUrl = $Url; InstallerSha256 = $PayloadSha }
            )
            Locale = @()
          }
          $OptOrder1 = Copy-Object $TrackOpts
          $OptOrder1['Installers'] = @(@{ InstallerIndex = 0; Verification = @{ ExpectedHash = $PayloadSha } })
          $OptOrder2 = Copy-Object $TrackOpts
          $OptOrder2['Installers'] = @(@{ InstallerIndex = 1; Verification = @{ ExpectedHash = $PayloadSha } })
          { Get-DumplingsTaskUpdate -Context $OptTask -CurrentState $SharedA -InstallerTracking $OptOrder1 } | Should -Throw '*InstallerSha256 mismatch*'
          { Get-DumplingsTaskUpdate -Context $OptTask -CurrentState $SharedB -InstallerTracking $OptOrder2 } | Should -Throw '*InstallerSha256 mismatch*'
        } finally { $OptTask.ArtifactOwner.Dispose() }

        # Shared-URL tracking under Required: true works when ONLY one row supplies Options.Verification (both orders)!
        $ReqSharedTask = New-DumplingsPackageTaskContext -Properties @{
          Name   = 'Contoso.ReqShared'
          Path   = $Dir
          Config = [ordered]@{ InstallerVerification = [ordered]@{ Required = $true; RequireChecksum = $true } }
        }
        try {
          $ValidShared = [ordered]@{
            Installer = @(
              [ordered]@{ Architecture = 'x64'; Scope = 'user'; InstallerUrl = $Url }
              [ordered]@{ Architecture = 'x64'; Scope = 'machine'; InstallerUrl = $Url }
            )
            Locale = @()
          }
          $ReqOrder1 = Copy-Object $TrackOpts; $ReqOrder1['Installers'] = @(@{ InstallerIndex = 0; Verification = @{ ExpectedHash = $PayloadSha } })
          $ReqOrder2 = Copy-Object $TrackOpts; $ReqOrder2['Installers'] = @(@{ InstallerIndex = 1; Verification = @{ ExpectedHash = $PayloadSha } })
          (Get-DumplingsTaskUpdate -Context $ReqSharedTask -CurrentState $ValidShared -InstallerTracking $ReqOrder1).Accepted | Should -BeTrue
          (Get-DumplingsTaskUpdate -Context $ReqSharedTask -CurrentState $ValidShared -InstallerTracking $ReqOrder2).Accepted | Should -BeTrue
        } finally { $ReqSharedTask.ArtifactOwner.Dispose() }

        # Warn failure NEVER writes VerificationPolicyDigest or creates a satisfied receipt!
        $WarnTask = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'Contoso.Warn'
          Path     = $Dir
          Services = @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = { param($u, $h, $m) $SumsSig1 }.GetNewClosure() } }
          Config   = [ordered]@{
            InstallerVerification = [ordered]@{
              Required   = $true
              Mode       = 'Warn'
              TrustRoots = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp2.Pem; Profile = 'EcdsaP256Sha256DerBase64' } }
            }
          }
        }
        try {
          Register-DumplingsInstallerVerification -Context $WarnTask -InstallerUrl $Url -SignatureUrl "${Url}.sig" -Mode Warn
          $WarnRes = Get-DumplingsTaskUpdate -Context $WarnTask -CurrentState ([ordered]@{ Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url }); Locale = @() }) -InstallerTracking $TrackOpts
          $WarnRes.Accepted | Should -BeTrue
          $ArtState = @($WarnRes.CandidateState.InstallerTracking.Artifacts.Values)[0]
          $ArtState.Contains('VerificationPolicyDigest') | Should -BeFalse
          $WarnTaskEv = $WarnRes.FileEvidence[$SharedFile]
          ($WarnTaskEv.Contains('Verifications')) | Should -BeFalse
        } finally { $WarnTask.ArtifactOwner.Dispose() }
      } finally { $Task.ArtifactOwner.Dispose() }
    }
  }

  Context 'Ordinal URL keys, WinGet.Update manifest modes, WinGet.Publication offline fetcher, and fresh-process Resume' {
    It 'keeps case-distinct URLs (/a vs /A) separate, triggers Changed on case-only URL change, and checks shared URL in both normal and ReplaceInstallers modes' {
      $Dir = New-TestTaskDir -Name 'ordinal-manifest'
      $BytesA = [Text.Encoding]::UTF8.GetBytes('payload-lower-a')
      $BytesUpperA = [Text.Encoding]::UTF8.GetBytes('payload-upper-A')
      $ShaA = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($BytesA))
      $ShaUpperA = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($BytesUpperA))
      $UrlLower = 'https://example.test/files/app a.exe'
      $UrlLowerEsc = 'https://example.test/files/app%20a.exe'
      $UrlUpper = 'https://example.test/files/app%20A.exe'

      # Same-version case-only URL change triggers Changed
      $TaskCmp = New-DumplingsPackageTaskContext -Properties @{ Name = 'Contoso.Case'; Path = $Dir }
      try {
        $LastS = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ InstallerUrl = $UrlLowerEsc }); Locale = @() }
        $CurrS = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ InstallerUrl = $UrlUpper }); Locale = @() }
        $U = Get-DumplingsTaskUpdate -Context $TaskCmp -CurrentState $CurrS -LastState $LastS
        $U.ShouldWrite | Should -BeTrue
        $U.StatusFlags | Should -Contain 'Changed'
      } finally { $TaskCmp.ArtifactOwner.Dispose() }

      # Shared SHA256SUMS + SHA256SUMS.sig fetched only ONCE across both /a and /A entries!
      $SumsText = "${ShaA}  app a.exe`n${ShaUpperA}  app A.exe`n"
      $SumsSig = Get-EcdsaBase64Signature -KeyPair $Script:Kp1 -Bytes ([Text.Encoding]::UTF8.GetBytes($SumsText))
      $FetchCount = [ref]0
      $Fetcher = {
        param($u, $h, $m)
        $FetchCount.Value++
        if ($u -like '*.sig') { $SumsSig } else { $SumsText }
      }.GetNewClosure()

      $FileLower = Join-Path $Dir 'lower.exe'
      $FileUpper = Join-Path $Dir 'upper.exe'
      [IO.File]::WriteAllBytes($FileLower, $BytesA)
      [IO.File]::WriteAllBytes($FileUpper, $BytesUpperA)

      $Manifest = New-MinimalManifest -Urls @($UrlLowerEsc, $UrlUpper)
      $Manifest.Installers[0]['Scope'] = 'user'
      $Manifest.Installers[1]['Scope'] = 'machine'
      $VerConfig = [ordered]@{
        Required         = $true
        RequireChecksum  = $true
        RequireSignature = $true
        TrustRoots       = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' } }
      }
      $VerMap = New-InstallerOrdinalDictionary
      $VerMap[$UrlLower] = @{ ChecksumUrl = 'https://example.test/files/SHA256SUMS'; ChecksumSignatureUrl = 'https://example.test/files/SHA256SUMS.sig' }
      $VerMap[$UrlUpper] = @{ ChecksumUrl = 'https://example.test/files/SHA256SUMS'; ChecksumSignatureUrl = 'https://example.test/files/SHA256SUMS.sig' }

      $DlMap = New-InstallerOrdinalDictionary
      $DlMap[$UrlLowerEsc] = $FileLower
      $DlMap[$UrlUpper] = $FileUpper

      $Entries = @(
        [ordered]@{ Scope = 'user'; InstallerUrl = $UrlLower }
        [ordered]@{ Scope = 'machine'; InstallerUrl = $UrlUpper }
      )
      $Updated = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $Entries `
        -InstallerFiles $DlMap -InstallerVerifications $VerMap -InstallerVerificationConfig $VerConfig -TaskRootPath $Dir `
        -SkipInstallerAnalysis -Services @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $Fetcher } }

      # Only 2 fetches total (1 SHA256SUMS + 1 SHA256SUMS.sig), NOT 4!
      $FetchCount.Value | Should -Be 2
      $Updated.Installers[0].InstallerSha256 | Should -BeExactly $ShaA
      $Updated.Installers[1].InstallerSha256 | Should -BeExactly $ShaUpperA
      # Zero verification fields leaked into manifest YAML!
      $Yaml = ConvertTo-WinGetManifestYaml -Manifest $Updated
      $Yaml.Installer | Should -Not -Match 'Verification|PolicyDigest|TrustRoot'

      # Shared URL with conflicting second InstallerSha256 fails closed in BOTH normal and ReplaceInstallers modes!
      $ManifestShared = New-MinimalManifest -Urls @($UrlLowerEsc, $UrlLowerEsc)
      $ManifestShared.Installers[0]['Scope'] = 'user'
      $ManifestShared.Installers[1]['Scope'] = 'machine'
      $VerShared = New-InstallerOrdinalDictionary
      $VerShared[$UrlLowerEsc] = @{ ChecksumUrl = 'https://example.test/files/SHA256SUMS'; ChecksumSignatureUrl = 'https://example.test/files/SHA256SUMS.sig' }
      $BadEntries = @(
        [ordered]@{ Scope = 'user'; InstallerUrl = $UrlLowerEsc; InstallerSha256 = $ShaA }
        [ordered]@{ Scope = 'machine'; InstallerUrl = $UrlLowerEsc; InstallerSha256 = ('0' * 64) }
      )
      { Update-WinGetManifest -Manifest $ManifestShared -PackageVersion '2.0.0' -InstallerEntries $BadEntries -InstallerFiles $DlMap -InstallerVerifications $VerShared -InstallerVerificationConfig $VerConfig -TaskRootPath $Dir -SkipInstallerAnalysis -Services @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $Fetcher } } } | Should -Throw '*InstallerSha256 mismatch*'
      { Update-WinGetManifest -Manifest $ManifestShared -PackageVersion '2.0.0' -InstallerEntries $BadEntries -InstallerFiles $DlMap -InstallerVerifications $VerShared -InstallerVerificationConfig $VerConfig -TaskRootPath $Dir -ReplaceInstallers -SkipInstallerAnalysis -Services @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $Fetcher } } } | Should -Throw '*InstallerSha256 mismatch*'

      # Invalid candidate InstallerUrl under protection throws terminating error instead of silently falling back to baseline URL!
      $InvalidUrlEntries = @(
        [ordered]@{ Scope = 'user'; InstallerUrl = 'not-a-valid-url' }
        [ordered]@{ Scope = 'machine'; InstallerUrl = $UrlUpper }
      )
      { Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $InvalidUrlEntries -InstallerFiles $DlMap -InstallerVerifications $VerMap -InstallerVerificationConfig $VerConfig -TaskRootPath $Dir -SkipInstallerAnalysis -Services @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $Fetcher } } } | Should -Throw '*invalid InstallerUrl*'

      # Malformed declared InstallerSha256 under protection throws terminating error in BOTH normal and ReplaceInstallers modes!
      $MalformedShaEntries = @(
        [ordered]@{ Scope = 'user'; InstallerUrl = $UrlLower; InstallerSha256 = 'not-a-valid-sha256' }
        [ordered]@{ Scope = 'machine'; InstallerUrl = $UrlUpper }
      )
      { Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $MalformedShaEntries -InstallerFiles $DlMap -InstallerVerifications $VerMap -InstallerVerificationConfig $VerConfig -TaskRootPath $Dir -SkipInstallerAnalysis -Services @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $Fetcher } } } | Should -Throw '*invalid InstallerSha256*'
      { Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries $MalformedShaEntries -InstallerFiles $DlMap -InstallerVerifications $VerMap -InstallerVerificationConfig $VerConfig -TaskRootPath $Dir -ReplaceInstallers -SkipInstallerAnalysis -Services @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = $Fetcher } } } | Should -Throw '*invalid InstallerSha256*'
    }

    It 'enforces verification through WinGet.Publication Invoke-WinGetManifestPublication and fails closed on fresh-process Resume-DumplingsTaskSubmission without registrations' {
      $Dir = New-TestTaskDir -Name 'pub-and-resume'
      $Payload = [Text.Encoding]::UTF8.GetBytes('published-binary-v2')
      $PayloadSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload))
      $GoodSig = Get-EcdsaBase64Signature -KeyPair $Script:Kp1 -Bytes $Payload
      $Url = 'https://example.test/pub/app-2.0.0.exe'
      $BaselineManifest = New-MinimalManifest -Id 'Contoso.Pub' -Version '1.0.0' -Urls @('https://example.test/pub/app-1.0.0.exe')
      $BaselineDocs = ConvertTo-WinGetManifestYaml -Manifest $BaselineManifest

      $Reader = [pscustomobject]@{}
      $Reader | Add-Member -MemberType ScriptMethod -Name GetVersions -Value { param($id) @{ Status = 'Found'; Versions = @('1.0.0') } }
      $Reader | Add-Member -MemberType ScriptMethod -Name ReadManifests -Value { param($id, $v) @{ Status = 'Found'; Documents = $BaselineDocs; Provenance = @{ Kind = 'Memory' } } }.GetNewClosure()
      $Writer = [pscustomobject]@{}
      $Writer | Add-Member -MemberType ScriptMethod -Name GetIdentity -Value { @{ Kind = 'GitHub'; RepositoryId = 1; Owner = 'o'; Repository = 'r'; ManifestPath = 'manifests' } }

      $Pub = [pscustomobject]@{
        Id = 'test-pub'; Config = [ordered]@{ Mode = 'Commit'; Branch = 'main'; RemoveLastVersion = $false }
        Reader = $Reader; Writer = $Writer; PullRequest = $null
      }

      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.Pub'
        Path     = $Dir
        Services = @{
          'WinGet.Download' = @{
            'Invoke-WinGetInstallerDownload' = {
              param($Uri, $DestinationPath)
              [IO.File]::WriteAllBytes($DestinationPath, $Payload)
              [pscustomobject]@{ DestinationPath = $DestinationPath; Completed = $true; StatusCode = 200; ResponseHeaders = @{} }
            }.GetNewClosure()
          }
          'Network.Web' = @{
            'Get-WebResponseHeader' = { param($Uri) [pscustomobject]@{ StatusCode = 200; Headers = @{} } }
          }
          'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = { param($u, $h, $m) $GoodSig }.GetNewClosure() }
        }
        Config   = [ordered]@{
          StateFormat           = 2
          WinGetIdentifier      = 'Contoso.Pub'
          InstallerVerification = [ordered]@{
            Required         = $true
            RequireSignature = $true
            TrustRoots       = [ordered]@{ release = [ordered]@{ Scheme = 'PublicKey'; PublicKey = $Script:Kp1.Pem; Profile = 'EcdsaP256Sha256DerBase64' } }
          }
        }
      }
      try {
        $Task.CurrentState.Version = '2.0.0'
        $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = $Url }
        Register-DumplingsInstallerVerification -Context $Task -InstallerUrl $Url -SignatureUrl "${Url}.sig"

        # Dry publication succeeds end-to-end through WinGet.Publication using injected SidecarFetcher + Downloader!
        $Receipt = Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -Dry -SkipInstallerAnalysis
        $Receipt.Status | Should -BeExactly 'Planned'
        $Receipt.Content.Installer | Should -Match $PayloadSha

        # Fresh-process Resume-DumplingsTaskSubmission without registrations FAILS CLOSED!
        $Global:DumplingsPreference.EnableSubmit = $true
        $ResumeTask = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'Contoso.Pub'
          Path     = $Dir
          Services = @{ publish = @($Pub) } + $Task.Services
          Config   = Copy-Object $Task.Config
        }
        try {
          $PubBinding = [ordered]@{
            Mode        = 'Commit'
            Writer      = $Pub.Writer.GetIdentity()
            Destination = $Pub.Writer.GetIdentity()
            BaseRef     = 'main'
          }
          Mock Get-DumplingsTaskDeliveryProvider -ModuleName TaskEffects -ParameterFilter { $Kind -eq 'Publication' } {
            @{
              GetIceBinding     = { param($Publication) [ordered]@{ Mode = 'Commit'; Writer = $Publication.Writer.GetIdentity(); Destination = $Publication.Writer.GetIdentity(); BaseRef = 'main' } }
              InvokePublication = {
                param($Publication, $Task, [bool]$Dry, [string]$OutputPath, [bool]$SkipInstallerAnalysis, $Logger)
                $ReadDocs = $Publication.Reader.ReadManifests('Contoso.Pub', '1.0.0').Documents
                $BaseModel = ConvertFrom-WinGetManifestYaml -Content $ReadDocs
                $m = New-WinGetPublicationManifest -Task $Task -Manifest $BaseModel -SkipInstallerAnalysis
                $IdObj = $Publication.Writer.GetIdentity()
                [ordered]@{ Status = 'Committed'; PackageIdentifier = $m.PackageIdentifier; PackageVersion = $m.PackageVersion; Writer = $IdObj; Destination = $IdObj; BaseRef = 'main'; Mode = 'Commit'; TargetId = 'test-pub'; ContentHash = 'h'; PlanHash = 'p'; SnapshotId = 1L; Baseline = @{} }
              }
              SaveReceipt       = { param($Task, $Receipt) }
            }
          }
          $ResumeTask.SnapshotId = 1L
          $ResumeTask.LastState = [ordered]@{
            Version              = '2.0.0'
            Installer            = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = $PayloadSha })
            Locale               = @()
            FullSubmissionIntent = [ordered]@{
              PublicationBindings = @($PubBinding)
              ReferenceIdentifier = 'Contoso.Pub'
              PackageIdentifier   = 'Contoso.Pub'
              PackageVersion      = '2.0.0'
            }
          }
          # Without registration -> fails closed!
          { Resume-DumplingsTaskSubmission -Context $ResumeTask -SourceVersion '2.0.0' -InstallerUrl $Url } | Should -Throw '*failed*'

          # Reconstructing registration -> recovers cleanly!
          Register-DumplingsInstallerVerification -Context $ResumeTask -InstallerUrl $Url -SignatureUrl "${Url}.sig"
          $Global:DumplingsPreference.Dry = $false
          (Resume-DumplingsTaskSubmission -Context $ResumeTask -SourceVersion '2.0.0' -InstallerUrl $Url) | Should -BeTrue
        } finally { $ResumeTask.ArtifactOwner.Dispose() }
      } finally { $Task.ArtifactOwner.Dispose() }
    }
  }
}
