#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  $PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package, WinGet.Analysis.Partial
  if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) {
    Add-Type -LiteralPath (Join-Path $PluginsRoot 'Tests/Services/WinGetHttpRangeFixture.cs')
  }
  function global:Write-Log { param($Object, $Level) $null = $Object, $Level }

  function New-ReplayTask {
    param (
      [string]$Name = 'Replay',
      [int]$StateFormat = 1,
      [string]$InstallerUrl = 'https://example.test/v1/setup.exe',
      [string]$InstallerType = 'portable'
    )
    $Directory = New-Item -Path (Join-Path $TestDrive ($Name + [guid]::NewGuid().ToString('N'))) -ItemType Directory
    Set-Content -LiteralPath (Join-Path $Directory 'Script.ps1') -Value 'param($Context)'
    $Task = [pscustomobject]@{
      Name                      = $Name
      Path                      = $Directory.FullName
      Config                    = @{ StateFormat = $StateFormat; WinGetIdentifier = 'Example.Replay' }
      Logs                      = [Collections.Generic.List[string]]::new()
      CurrentState              = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerType = $InstallerType; InstallerUrl = $InstallerUrl })
      }
      LastState                 = [ordered]@{}
      InstallerFiles            = [ordered]@{}
      InstallerFileEvidence     = @{}
      InstallerSignatureRecords = [ordered]@{}
      InstallerSignatureFiles   = @{}
      InstallerSignatureSources = @{}
      WrittenStatePath          = $null
      InvocationSucceeded       = $false
      InvocationSkipped         = $false
    }
    if ($StateFormat -eq 2) {
      $Task | Add-Member -NotePropertyMembers @{
        TaskData                   = [ordered]@{}
        InstallerSignatureBaseline = $null
      }
    }
    return $Task
  }

  function Step-ReplayRun {
    param (
      $Task,
      [string]$Version,
      [string]$Url,
      [string]$ArtifactPath,
      [Collections.IDictionary]$Observation
    )
    # Simulate a fresh task run carrying forward only persisted signature history.
    if ($Task.Config.StateFormat -eq 2) {
      if ($Task.TaskData.Contains('InstallerSignatures')) {
        $Task.InstallerSignatureBaseline = Copy-Object $Task.TaskData.InstallerSignatures
      }
    } else {
      if ($Task.CurrentState.Contains('InstallerSignatures')) {
        $Task.LastState = [ordered]@{
          Version             = $Task.CurrentState.Version
          Installer           = Copy-Object $Task.CurrentState.Installer
          InstallerSignatures = Copy-Object $Task.CurrentState.InstallerSignatures
        }
      }
    }
    $Task.Logs.Clear()
    $Task.InstallerSignatureRecords.Clear()
    $Task.InstallerSignatureFiles.Clear()
    $Task.InstallerSignatureSources.Clear()
    $Task.CurrentState = [ordered]@{
      Version   = $Version
      Installer = @([ordered]@{ Architecture = 'x64'; InstallerType = $Task.CurrentState.Installer[0].InstallerType; InstallerUrl = $Url })
    }
    $Global:ReplaySignatureObservation = Copy-Object $Observation
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $ArtifactPath
  }
}

AfterAll {
  Remove-Variable ReplaySignatureObservation, ReplaySubmitState -Scope Global -ErrorAction Ignore
  Remove-Item Function:\Write-Log -ErrorAction Ignore
}

Describe 'Signature transition and inconclusive baseline replay' -Tag Unit {
  BeforeEach {
    $PreviousPreference = $Global:DumplingsPreference
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $CertA = [ordered]@{
      Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'
      CertificateSha256 = 'A' * 64; Subject = 'CN=Contoso Software, O=Contoso Ltd'; Issuer = 'CN=Trusted Root CA'
    }
    $CertRenewed = [ordered]@{
      Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'
      CertificateSha256 = 'B' * 64; Subject = 'CN=Contoso Software, O=Contoso Ltd'; Issuer = 'CN=Trusted Root CA'
    }
    $CertOtherSigner = [ordered]@{
      Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'
      CertificateSha256 = 'C' * 64; Subject = 'CN=Fabrikam Corp, O=Fabrikam Inc'; Issuer = 'CN=Other Root CA'
    }
    $CertCatalog = [ordered]@{
      Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Catalog'
      CertificateSha256 = 'C' * 64; Subject = 'CN=Fabrikam Corp, O=Fabrikam Inc'; Issuer = 'CN=Other Root CA'
    }
    $Unsigned = [ordered]@{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }

    $File1 = Join-Path $TestDrive 'release-1.exe'
    $File2 = Join-Path $TestDrive 'release-2.exe'
    $File3 = Join-Path $TestDrive 'release-3.exe'
    [IO.File]::WriteAllBytes($File1, [byte[]]@(1, 2, 3))
    [IO.File]::WriteAllBytes($File2, [byte[]]@(4, 5, 6, 7))
    [IO.File]::WriteAllBytes($File3, [byte[]]@(8, 9, 10, 11, 12))

    $Global:ReplaySignatureObservation = $CertA
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature { Copy-Object $Global:ReplaySignatureObservation }
  }

  AfterEach {
    $Global:DumplingsPreference = $PreviousPreference
  }

  It 'replays certificate renewal, signer change, signature type change, signature loss, and re-signing cleanly' {
    $Task = New-ReplayTask -Name 'Transitions'
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]

    # Run 1: Initial valid signed baseline.
    Step-ReplayRun -Task $Task -Version '1.0' -Url 'https://example.test/1.0/app.exe' -ArtifactPath $File1 -Observation $CertA
    ($Task.Logs -join "`n") | Should -Match 'initializing signer baseline'
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('A' * 64)

    # Run 2: Certificate renewal (same Subject/Issuer, new valid thumbprint) warns and advances baseline.
    Step-ReplayRun -Task $Task -Version '2.0' -Url 'https://example.test/2.0/app.exe' -ArtifactPath $File2 -Observation $CertRenewed
    ($Task.Logs -join "`n") | Should -Match 'signer changed.*renewal'
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('B' * 64)

    # Run 3: Same renewed certificate on next release produces zero warnings.
    Step-ReplayRun -Task $Task -Version '2.1' -Url 'https://example.test/2.1/app.exe' -ArtifactPath $File3 -Observation $CertRenewed
    $Task.Logs | Should -BeNullOrEmpty

    # Run 4: Different signer (different Subject and Issuer) warns and advances baseline.
    Step-ReplayRun -Task $Task -Version '3.0' -Url 'https://example.test/3.0/app.exe' -ArtifactPath $File1 -Observation $CertOtherSigner
    ($Task.Logs -join "`n") | Should -Match "signer changed from Signed 'CN=Contoso Software, O=Contoso Ltd'.*to Signed 'CN=Fabrikam Corp, O=Fabrikam Inc'"
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('C' * 64)

    # Run 5: SignatureType change (Authenticode -> Catalog) warns and advances baseline.
    Step-ReplayRun -Task $Task -Version '3.1' -Url 'https://example.test/3.1/app.exe' -ArtifactPath $File2 -Observation $CertCatalog
    ($Task.Logs -join "`n") | Should -Match 'signer changed'
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.SignatureType | Should -BeExactly 'Catalog'

    # Run 6: Signature loss (Signed -> Unsigned) warns without throwing and updates baseline to Unsigned.
    Step-ReplayRun -Task $Task -Version '4.0' -Url 'https://example.test/4.0/app.exe' -ArtifactPath $File3 -Observation $Unsigned
    ($Task.Logs -join "`n") | Should -Match 'signature lost \(signed -> unsigned\)'
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.Presence | Should -BeExactly 'Unsigned'

    # Run 7: Re-signed (Unsigned -> Signed) warns and restores signed baseline.
    Step-ReplayRun -Task $Task -Version '5.0' -Url 'https://example.test/5.0/app.exe' -ArtifactPath $File1 -Observation $CertA
    ($Task.Logs -join "`n") | Should -Match 'signer changed from Unsigned'
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('A' * 64)
  }

  It 'preserves the prior comparable baseline across consecutive inconclusive/invalid statuses in StateFormat <Format>' -ForEach @(
    @{ Format = 1 }
    @{ Format = 2 }
  ) {
    if ($Format -eq 2) {
      $Global:DumplingsPreference = [ordered]@{ EnableWrite = $true }
      Mock Get-DumplingsTaskData -ModuleName TaskEffects { $Context.TaskData }
      Mock Save-DumplingsTaskData -ModuleName TaskEffects {}
    }

    $Task = New-ReplayTask -Name "InconclusiveV$Format" -StateFormat $Format
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]

    # Run 1: Establish comparable baseline (Cert A).
    Step-ReplayRun -Task $Task -Version '1.0' -Url 'https://example.test/1.0/app.exe' -ArtifactPath $File1 -Observation $CertA
    $Store = if ($Format -eq 2) { $Task.TaskData.InstallerSignatures } else { $Task.CurrentState.InstallerSignatures }
    $Store.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('A' * 64)

    # Runs 2..7: Multiple consecutive invalid/inconclusive observations must all preserve Cert A baseline.
    $InconclusiveCases = @(
      [ordered]@{ Presence = 'Signed'; VerificationStatus = 'NotTrusted'; SignatureType = 'Authenticode'; CertificateSha256 = 'D' * 64; Subject = 'CN=Untrusted'; Issuer = 'CN=Self' }
      [ordered]@{ Presence = 'Signed'; VerificationStatus = 'HashMismatch'; SignatureType = 'Authenticode'; CertificateSha256 = 'E' * 64; Subject = 'CN=Tampered'; Issuer = 'CN=CA' }
      [ordered]@{ Presence = 'Unknown'; VerificationStatus = 'ExtractionError'; SignatureType = 'None' }
      [ordered]@{ Presence = 'Unknown'; VerificationStatus = 'UnknownError'; SignatureType = 'None' }
      [ordered]@{ Presence = 'Unknown'; VerificationStatus = 'NotSupportedFileFormat'; SignatureType = 'None' }
      [ordered]@{ Presence = 'Unknown'; VerificationStatus = 'Incompatible'; SignatureType = 'None' }
      [ordered]@{ Presence = 'Signed'; VerificationStatus = 'UnverifiedPortable'; SignatureType = 'Authenticode'; CertificateSha256 = 'F' * 64; Subject = 'CN=PortableSigner'; Issuer = 'CN=PortableCA' }
      [ordered]@{ Presence = 'Unknown'; VerificationStatus = 'UnverifiedPortable'; SignatureType = 'None' }
    )
    $StepNum = 1
    foreach ($InvalidObs in $InconclusiveCases) {
      $StepNum++
      Step-ReplayRun -Task $Task -Version "1.$StepNum" -Url "https://example.test/1.$StepNum/app.exe" -ArtifactPath $File2 -Observation $InvalidObs
      if ($InvalidObs.VerificationStatus -cne 'UnverifiedPortable' -or $InvalidObs.Presence -ceq 'Signed') {
        ($Task.Logs -join "`n") | Should -Match $InvalidObs.VerificationStatus
      }
      ($Task.Logs -join "`n") | Should -Not -Match 'signer changed|signature lost|initializing'
      $Store = if ($Format -eq 2) { $Task.TaskData.InstallerSignatures } else { $Task.CurrentState.InstallerSignatures }
      $Store.Variants[$Key].Observation.VerificationStatus | Should -BeExactly $InvalidObs.VerificationStatus
      $Store.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('A' * 64)
    }

    # Recovery Run A: Returning to original valid Cert A produces zero warnings.
    Step-ReplayRun -Task $Task -Version '2.0' -Url 'https://example.test/2.0/app.exe' -ArtifactPath $File3 -Observation $CertA
    $Task.Logs | Should -BeNullOrEmpty

    # Recovery Run B: After another inconclusive run, a new valid signer compares against preserved Cert A.
    Step-ReplayRun -Task $Task -Version '2.1' -Url 'https://example.test/2.1/app.exe' -ArtifactPath $File1 -Observation $InconclusiveCases[0]
    Step-ReplayRun -Task $Task -Version '2.2' -Url 'https://example.test/2.2/app.exe' -ArtifactPath $File2 -Observation $CertOtherSigner
    ($Task.Logs -join "`n") | Should -Match "signer changed from Signed 'CN=Contoso Software, O=Contoso Ltd'.*to Signed 'CN=Fabrikam Corp, O=Fabrikam Inc'"
    $Store = if ($Format -eq 2) { $Task.TaskData.InstallerSignatures } else { $Task.CurrentState.InstallerSignatures }
    $Store.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('C' * 64)

    # Recovery Run C: After inconclusive failure, signature loss compares against preserved Cert C.
    Step-ReplayRun -Task $Task -Version '2.3' -Url 'https://example.test/2.3/app.exe' -ArtifactPath $File1 -Observation $InconclusiveCases[2]
    Step-ReplayRun -Task $Task -Version '2.4' -Url 'https://example.test/2.4/app.exe' -ArtifactPath $File3 -Observation $Unsigned
    ($Task.Logs -join "`n") | Should -Match "signature lost \(signed -> unsigned\).*'CN=Fabrikam Corp, O=Fabrikam Inc'"
  }
}

Describe 'Acquisition failure, retry after failed submission, hash mismatch, and partial-read isolation replay' -Tag Unit {
  BeforeEach {
    $PreviousPreference = $Global:DumplingsPreference
    $PreviousStorage = $Global:DumplingsStorage
    $PreviousOutput = $Global:DumplingsOutput
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false; EnableMessage = $false; EnableSubmit = $true }
    $Global:DumplingsStorage = @{ __DumplingsWinGetSubmissionClaims = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase) }
    $Global:DumplingsOutput = $TestDrive

    $GoodBytes = [byte[]]::new(2048)
    for ($i = 0; $i -lt $GoodBytes.Length; $i++) { $GoodBytes[$i] = [byte](($i * 17 + 3) % 251) }
    $GoodPath = Join-Path $TestDrive 'good-installer.msi'
    [IO.File]::WriteAllBytes($GoodPath, $GoodBytes)
    $GoodSha256 = (Get-FileHash -LiteralPath $GoodPath -Algorithm SHA256).Hash

    $BadBytes = [byte[]]$GoodBytes.Clone()
    $BadBytes[0] = [byte](($BadBytes[0] + 1) % 256)
    $BadPath = Join-Path $TestDrive 'bad-installer.msi'
    [IO.File]::WriteAllBytes($BadPath, $BadBytes)
    $BadSha256 = (Get-FileHash -LiteralPath $BadPath -Algorithm SHA256).Hash

    $CertA = [ordered]@{
      Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'
      CertificateSha256 = 'A' * 64; Subject = 'CN=Publisher A'; Issuer = 'CN=Root CA'
    }
    $CertRenewed = [ordered]@{
      Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'
      CertificateSha256 = 'B' * 64; Subject = 'CN=Publisher A'; Issuer = 'CN=Root CA'
    }
    $Global:ReplaySignatureObservation = $CertA
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature { Copy-Object $Global:ReplaySignatureObservation }
    Mock Get-WinGetInstallerReleaseDate -ModuleName WinGetManifestUpdate { $null }
  }

  AfterEach {
    $Global:DumplingsPreference = $PreviousPreference
    $Global:DumplingsStorage = $PreviousStorage
    $Global:DumplingsOutput = $PreviousOutput
  }

  It 'recovers cleanly from download failure without altering prior manifest or signer baseline' {
    $Task = New-ReplayTask -Name 'DownloadFailure' -InstallerUrl 'https://example.test/2.0/setup.exe'
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]
    $Task.LastState = [ordered]@{
      Version             = '1.0.0'
      Installer           = @([ordered]@{ InstallerUrl = 'https://example.test/1.0/setup.exe' })
      InstallerSignatures = [ordered]@{ SchemaVersion = 1; Variants = [ordered]@{ $Key = [ordered]@{ Observation = $CertA; Baseline = $CertA } } }
    }
    $OldInstaller = [ordered]@{ Architecture = 'x64'; InstallerType = 'portable'; InstallerUrl = 'https://example.test/1.0/setup.exe'; InstallerSha256 = '1' * 64 }
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.DownloadRetry' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($OldInstaller) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Test'; Publisher = 'Test' })

    $TempDownload = Join-Path $TestDrive 'retry-download.bin'
    Mock New-TempFile -ModuleName WinGetManifestUpdate { $TempDownload }
    $DownloadState = @{ Attempts = 0 }
    $Downloader = {
      param($Uri, $DestinationPath)
      $DownloadState.Attempts++
      if ($DownloadState.Attempts -eq 1) {
        [IO.File]::WriteAllBytes($DestinationPath, [byte[]]@(9, 9))
        throw 'Upstream connection reset.'
      }
      [IO.File]::Copy($GoodPath, $DestinationPath, $true)
      [pscustomobject]@{ DestinationPath = $DestinationPath; HttpStatusCode = 200; BytesDownloaded = $GoodBytes.Length; IsComplete = $true }
    }.GetNewClosure()

    $Global:ReplaySignatureObservation = $CertRenewed
    $Entry = [ordered]@{ InstallerUrl = 'https://example.test/2.0/setup.exe'; InstallerSha256 = $GoodSha256 }

    # Attempt 1: Download fails before hash or signature observation.
    {
      Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries @($Entry) `
        -InstallerAcquisitionPolicy Full -SkipInstallerAnalysis -SignatureTask $Task `
        -Services @{ 'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $Downloader } } `
        -Logger (New-DumplingsTaskLogger -Context $Task)
    } | Should -Throw '*Upstream connection reset*'

    Test-Path -LiteralPath $TempDownload | Should -BeFalse
    $Manifest.Installers[0].InstallerSha256 | Should -BeExactly ('1' * 64)
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly

    # Attempt 2: Retry succeeds, verifies SHA-256, observes renewed certificate, and updates manifest.
    $Updated = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries @($Entry) `
      -InstallerAcquisitionPolicy Full -SkipInstallerAnalysis -SignatureTask $Task `
      -Services @{ 'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $Downloader } } `
      -Logger (New-DumplingsTaskLogger -Context $Task)

    $Updated.Installers[0].InstallerSha256 | Should -BeExactly $GoodSha256
    Test-Path -LiteralPath $TempDownload | Should -BeFalse
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
    $Task.InstallerSignatureRecords[$Key].Baseline.CertificateSha256 | Should -BeExactly ('B' * 64)
    ($Task.Logs -join "`n") | Should -Match 'signer changed.*renewal'
  }

  It 'replays retry after failed submission cleanly with idempotent signer history and identical manifest' {
    $Directory = New-Item -Path (Join-Path $TestDrive ('SubmitRetry' + [guid]::NewGuid().ToString('N'))) -ItemType Directory
    [IO.File]::WriteAllText((Join-Path $Directory.FullName 'Script.ps1'), 'param($Context)')
    $Task = New-DumplingsPackageTaskContext -Properties @{ Name = 'SubmitRetry'; Path = $Directory.FullName; Config = @{ WinGetIdentifier = 'Example.SubmitRetry' } }
    $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.0/setup.exe' }
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]
    $Task.LastState = [ordered]@{
      Version             = '1.0.0'
      Installer           = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1.0/setup.exe'; InstallerSha256 = '1' * 64 })
      InstallerSignatures = [ordered]@{ SchemaVersion = 1; Variants = [ordered]@{ $Key = [ordered]@{ Observation = $CertA; Baseline = $CertA } } }
    }
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableMessage = $false; EnableSubmit = $true }
    $Global:ReplaySignatureObservation = $CertRenewed

    $Global:ReplaySubmitState = @{ Attempts = 0 }
    Mock Show-DumplingsTaskState -ModuleName TaskUpdate {}
    Mock New-Item -ModuleName TaskEffects -ParameterFilter { $ItemType -eq 'SymbolicLink' } {}
    Mock New-TempFile -ModuleName InstallerTracking { Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param($Uri, $DestinationPath)
      [IO.File]::Copy($GoodPath, $DestinationPath, $true)
      [pscustomobject]@{ DestinationPath = $DestinationPath; Sha256 = $GoodSha256; FinalUri = [string]$Uri; HttpStatusCode = 200; ResponseHeaders = '' }
    }
    Mock Send-WinGetManifest -ModuleName WinGetSubmission {
      $Global:ReplaySubmitState.Attempts++
      if ($Global:ReplaySubmitState.Attempts -eq 1) { throw 'GitHub API 503 during PR creation.' }
    }

    try {
      $Options = @{ Validator = 'Hash'; ReadVersion = { '2.0.0' } }

      # Attempt 1: Tracking succeeds, Complete writes state & observes signature, then submission fails.
      $FirstDecision = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
      { Complete-DumplingsTaskUpdate -Context $Task -Update $FirstDecision } | Should -Throw '*GitHub API 503*'
      $Global:ReplaySubmitState.Attempts | Should -Be 1
      $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('B' * 64)
      $SavedAfterFailure = Get-Content -LiteralPath $Task.WrittenStatePath -Raw | ConvertFrom-Yaml -Ordered
      $SavedAfterFailure.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('B' * 64)

      # Attempt 2: Fresh retry run after failed submission succeeds cleanly with consistent baseline.
      $Global:DumplingsStorage['__DumplingsWinGetSubmissionClaims'].Clear()
      $Task2 = New-DumplingsPackageTaskContext -Properties @{ Name = 'SubmitRetry2'; Path = $Directory.FullName; Config = @{ WinGetIdentifier = 'Example.SubmitRetry' } }
      $Task2.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.0/setup.exe' }
      $Task2.LastState = [ordered]@{
        Version             = '1.0.0'
        Installer           = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1.0/setup.exe'; InstallerSha256 = '1' * 64 })
        InstallerSignatures = Copy-Object $SavedAfterFailure.InstallerSignatures
      }
      try {
        $SecondDecision = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Options
        $SecondDecision.Outcome | Should -BeExactly 'Updated'
        $SecondDecision.ShouldSubmit | Should -BeTrue
        { Complete-DumplingsTaskUpdate -Context $Task2 -Update $SecondDecision } | Should -Not -Throw
        $Global:ReplaySubmitState.Attempts | Should -Be 2
        $Task2.CurrentState.Version | Should -BeExactly '2.0.0'
        $Task2.CurrentState.Installer[0].InstallerSha256 | Should -BeExactly $GoodSha256
        $Task2.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('B' * 64)
        ($Task2.Logs -join "`n") | Should -Not -Match 'signer changed|signature lost'
      } finally { $Task2.ArtifactOwner.Dispose() }
    } finally { $Task.ArtifactOwner.Dispose() }
  }

  It 'rejects expected vs. observed SHA-256 mismatch before signature observation in <Mode>/<Policy>' -ForEach @(
    @{ Mode = 'Full'; Policy = 'Full'; Cached = $false }
    @{ Mode = 'Partial'; Policy = 'Full'; Cached = $false }
    @{ Mode = 'Partial'; Policy = 'CachedOnly'; Cached = $true }
  ) {
    $Task = New-ReplayTask -Name "HashMismatch$Mode$Policy" -InstallerUrl 'https://example.test/2.0/app.msi' -InstallerType 'msi'
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]
    $Task.LastState = [ordered]@{
      Version             = '1.0.0'
      Installer           = @([ordered]@{ InstallerUrl = 'https://example.test/1.0/app.msi' })
      InstallerSignatures = [ordered]@{ SchemaVersion = 1; Variants = [ordered]@{ $Key = [ordered]@{ Observation = $CertA; Baseline = $CertA } } }
    }
    $OldInstaller = [ordered]@{
      Architecture = 'x64'; InstallerType = 'msi'; ProductCode = '{11111111-1111-1111-1111-111111111111}'
      InstallerUrl = 'https://example.test/1.0/app.msi'; InstallerSha256 = '1' * 64
    }
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.HashMismatch' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($OldInstaller) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Test'; Publisher = 'Test' })

    $TempPath = Join-Path $TestDrive "mismatch-$Mode-$Policy.msi"
    Mock New-TempFile -ModuleName WinGetManifestUpdate { $TempPath }
    Mock Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate { throw 'Parser must not run on hash mismatch.' }

    $PartialState = @{ Calls = 0 }
    $Services = @{
      'WinGet.Download' = @{
        'Invoke-WinGetInstallerDownload' = {
          param($Uri, $DestinationPath)
          [IO.File]::Copy($BadPath, $DestinationPath, $true)
          [pscustomobject]@{ DestinationPath = $DestinationPath; HttpStatusCode = 200; BytesDownloaded = $BadBytes.Length; IsComplete = $true }
        }.GetNewClosure()
      }
      'WinGet.Update.Partial' = @{
        InspectPartial = {
          $PartialState.Calls++
          throw 'Partial reader must not run after hash mismatch.'
        }.GetNewClosure()
      }
    }

    $UpdateArgs = @{
      Manifest                   = $Manifest
      PackageVersion             = '2.0.0'
      InstallerEntries           = @([ordered]@{ InstallerUrl = 'https://example.test/2.0/app.msi'; InstallerSha256 = $GoodSha256 })
      InstallerAcquisitionPolicy = $Policy
      InstallerAnalysisMode      = $Mode
      SignatureTask              = $Task
      Services                   = $Services
      Logger                     = (New-DumplingsTaskLogger -Context $Task)
    }
    if ($Cached) { $UpdateArgs.InstallerFiles = @{ 'https://example.test/2.0/app.msi' = $BadPath } }

    { Update-WinGetManifest @UpdateArgs } | Should -Throw "*InstallerSha256 mismatch*'$GoodSha256'*'$BadSha256'*"
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
    Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    $PartialState.Calls | Should -Be 0
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    $Manifest.Installers[0].InstallerSha256 | Should -BeExactly ('1' * 64)
    if (!$Cached) { Test-Path -LiteralPath $TempPath | Should -BeFalse }
  }

  It 'proves partial reads never satisfy whole-file hash or signature verification' {
    $FixtureServer = [Dumplings.Tests.HttpRangeFixture]::FromFile('Valid', $GoodPath)
    try {
      $Url = $FixtureServer.Url
      $Task = New-ReplayTask -Name 'PartialIsolation' -InstallerUrl $Url -InstallerType 'msi'
      $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]
      $Task.LastState = [ordered]@{
        Version             = '1.0.0'
        Installer           = @([ordered]@{ InstallerUrl = 'https://example.test/1.0/app.msi' })
        InstallerSignatures = [ordered]@{ SchemaVersion = 1; Variants = [ordered]@{ $Key = [ordered]@{ Observation = $CertA; Baseline = $CertA } } }
      }
      $OldProduct = '{11111111-1111-1111-1111-111111111111}'
      $NewProduct = '{22222222-2222-2222-2222-222222222222}'
      $OldInstaller = [ordered]@{ Architecture = 'x64'; InstallerType = 'msi'; ProductCode = $OldProduct; InstallerUrl = 'https://example.test/1.0/app.msi'; InstallerSha256 = '1' * 64 }
      $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.PartialNoVerify' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($OldInstaller) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; PackageName = 'Test'; Publisher = 'Test' })

      $Family = [pscustomobject]@{
        Id                = 'msi'
        Aliases           = @()
        Probe             = { throw 'No probe.' }
        Operations        = @{}
        PartialInspection = @{
          Fields = @('Properties')
          Invoke = {
            param($Stream, $Options)
            $Buf = [byte[]]::new(16)
            $Stream.Position = 0
            $null = $Stream.Read($Buf, 0, $Buf.Length)
            [pscustomobject]@{
              Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false
              SourceRange = [pscustomobject]@{ Offset = 0L; Length = [long]$Stream.Length }
              RequestedFields = [string[]]@('Properties'); ObtainedFields = [string[]]@('Properties'); UnavailableFields = [string[]]@()
              Metadata = @{ Properties = @{ ProductCode = $NewProduct } }
            }
          }.GetNewClosure()
        }
      }
      $Registry = New-InstallerFamilyRegistry -Plugin @($Family)
      $Service = New-WinGetPartialInstallerService -Registry $Registry -OpenStream {
        param($Uri)
        New-WinGetHttpRangeStream -Uri $Uri -MaxBytes 1MB -MaxRequests 16 -TimeoutSec 15 -BlockSize 512 -RecordRanges
      }

      # 1. Loopback HTTP partial read with matching declared SHA-256 and strong ETag never verifies hash or signature.
      $Evidence = [Collections.Generic.List[object]]::new()
      $Entry = [ordered]@{ InstallerUrl = $Url; InstallerSha256 = $GoodSha256; ReleaseDate = '2026-12-06' }
      $Result = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -SignatureTask $Task -Services @{ 'WinGet.Update.Partial' = $Service } `
        -InstallerAnalysisEvidence $Evidence -Logger (New-DumplingsTaskLogger -Context $Task)

      $Result.Installers[0].ProductCode | Should -BeExactly $OldProduct
      $Evidence[0].ArtifactVerified | Should -BeFalse
      $Evidence[0].WholeFileVerified | Should -BeFalse
      $Evidence[0].Result.WholeFileVerified | Should -BeFalse
      $Task.InstallerSignatureRecords.Count | Should -Be 0
      Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly

      # 2. Passing an unbound partial observation or rejected binding as FileEvidence is rejected for completeness & signatures.
      $RemoteObs = $Evidence[0].Result
      $RejectedBind = & $Service.BindArtifact -Observation $RemoteObs -Installer $Entry -ExpectedSha256 $GoodSha256
      $FileInfo = Get-Item -LiteralPath $GoodPath
      Test-InstallerTrackingCompleteArtifact -File $FileInfo -Observation $RemoteObs | Should -BeFalse
      Test-InstallerTrackingCompleteArtifact -File $FileInfo -Observation $RejectedBind | Should -BeFalse

      $Task.InstallerFiles[$Url] = $GoodPath
      $Task.InstallerFileEvidence[$GoodPath] = $RemoteObs
      Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $GoodPath
      Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
      $Task.InstallerSignatureRecords.Count | Should -Be 0

      # 3. CachedOnly refuses to treat a file whose FileEvidence is an unbound partial observation as verified.
      $Evidence2 = [Collections.Generic.List[object]]::new()
      $Result2 = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries @($Entry) `
        -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly `
        -InstallerFiles @{ $Url = $GoodPath } -InstallerFileEvidence @{ $GoodPath = $RemoteObs } `
        -SignatureTask $Task -Services @{ 'WinGet.Update.Partial' = $Service } `
        -InstallerAnalysisEvidence $Evidence2 -Logger (New-DumplingsTaskLogger -Context $Task)

      $Result2.Installers[0].ProductCode | Should -BeExactly $OldProduct
      $Evidence2[0].ArtifactVerified | Should -BeFalse
      Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
    } finally { $FixtureServer.Dispose() }
  }
}
