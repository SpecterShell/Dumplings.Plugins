# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  function global:Write-Log { param($Object, $Level) }

  function New-SignatureTask {
    param ([string]$Name = 'Signature')
    $Directory = New-Item -Path (Join-Path $TestDrive ($Name + [guid]::NewGuid().ToString('N'))) -ItemType Directory
    Set-Content -LiteralPath (Join-Path $Directory 'Script.ps1') -Value ''
    $Task = [pscustomobject]@{
      Name = $Name; Path = $Directory.FullName; Config = @{}; Logs = [Collections.Generic.List[string]]::new()
      CurrentState = [ordered]@{}; LastState = [ordered]@{}; InstallerFiles = @{}; InstallerFileEvidence = @{}
      InstallerSignatureRecords = [ordered]@{}; InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}
      WrittenStatePath = $null; InvocationSucceeded = $false; InvocationSkipped = $false
    }
    $Task.CurrentState.Version = '2.0'
    $Task.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerType = 'exe'; InstallerUrl = 'https://example.test/2/setup.exe' })
    return $Task
  }
  function Set-SignatureBaseline {
    param ($Task, $Observation, [string]$Role = 'Download')
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0] -Role $Role
    $Task.LastState = [ordered]@{
      Version             = '1.0'
      Installer           = @([ordered]@{ InstallerUrl = 'https://example.test/1/setup.exe' })
      InstallerSignatures = [ordered]@{ SchemaVersion = 1; Variants = [ordered]@{ $Key = [ordered]@{ Observation = $Observation; Baseline = $Observation } } }
    }
    return $Key
  }
}

Describe 'Authenticode observation contract' {
  BeforeEach {
    $Path = Join-Path $TestDrive 'unsigned.ps1'
    [IO.File]::WriteAllText($Path, '# unsigned test')
  }
  It 'reads a real signed host executable without executing or modifying it' {
    $Result = Get-InstallerSignatureObservation -Path (Join-Path $PSHOME 'pwsh.exe')
    $Result.Presence | Should -Be 'Signed'
    $Result.CertificateSha256 | Should -Match '^[A-F0-9]{64}$'
    $Result.Subject | Should -Match 'Microsoft'
  }
  It 'reports an actually unsigned script' {
    (Get-InstallerSignatureObservation $Path).Presence | Should -Be 'Unsigned'
  }
  It 'recognizes a signed executable in an extensionless download cache file' {
    $Cached = Join-Path $TestDrive 'download'
    Copy-Item -LiteralPath (Join-Path $PSHOME 'pwsh.exe') -Destination $Cached
    (Get-InstallerSignatureObservation $Cached).Presence | Should -Be 'Signed'
  }
  It 'keeps extraction exceptions unknown' {
    Mock Get-AuthenticodeSignature -ModuleName InstallerSignature { throw 'read failure' }
    $Result = Get-InstallerSignatureObservation $Path
    $Result.Presence | Should -Be 'Unknown'
    $Result.VerificationStatus | Should -Be 'ExtractionError'
  }
  It 'keeps unsupported or failed verification without a signer unknown' -ForEach @(
    @{ Status = 'UnknownError' }, @{ Status = 'NotSupportedFileFormat' }, @{ Status = 'HashMismatch' }, @{ Status = 'Incompatible' }
  ) {
    Mock Get-AuthenticodeSignature -ModuleName InstallerSignature { [pscustomobject]@{ Status = $Status; SignatureType = 'None'; SignerCertificate = $null } }
    $Result = Get-InstallerSignatureObservation $Path
    $Result.Presence | Should -Be 'Unknown'
    $Result.VerificationStatus | Should -Be $Status
  }
  It 'records certificate identity independently of verification success' {
    Mock Get-AuthenticodeSignature -ModuleName InstallerSignature {
      [pscustomobject]@{ Status = 'NotTrusted'; SignatureType = 'Authenticode'; SignerCertificate = [pscustomobject]@{ RawData = [byte[]](1, 2); Subject = 'Publisher'; Issuer = 'CA' } }
    }
    $Result = Get-InstallerSignatureObservation $Path
    $Result.Presence | Should -Be 'Signed'
    $Result.VerificationStatus | Should -Be 'NotTrusted'
    $Result.CertificateSha256 | Should -Be ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]](1, 2))))
  }
}

Describe 'PackageTask signer history and warnings' {
  BeforeEach {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $Task = New-SignatureTask
    $Path = Join-Path $TestDrive 'setup.exe'
    [IO.File]::WriteAllBytes($Path, [byte[]](1, 2, 3))
    $Signed = [ordered]@{ Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; CertificateSha256 = 'A' * 64; Subject = 'Publisher'; Issuer = 'CA' }
    $Unsigned = [ordered]@{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }
    $Global:SignatureTestObservation = $Signed
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature { Copy-Object $Global:SignatureTestObservation }
  }
  It 'explicitly initializes a baseline and deduplicates reused files' {
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Task.Logs -join '\n' | Should -Match 'initializing signer baseline'
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
  }
  It 'reobserves changed cache files and retains an earlier comparable observation from the same run' {
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Global:SignatureTestObservation = [ordered]@{ Presence = 'Unknown'; VerificationStatus = 'ExtractionError'; SignatureType = 'None' }
    [IO.File]::WriteAllBytes($Path, [byte[]](4, 5, 6, 7))
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -Be $Signed.CertificateSha256
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Observation.Presence | Should -Be 'Unknown'
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 2 -Exactly
  }
  It 'warns on signed to unsigned without stopping or changing release fields' {
    $Key = Set-SignatureBaseline $Task $Signed
    $Global:SignatureTestObservation = $Unsigned
    { Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path } | Should -Not -Throw
    $Task.Logs -join '\n' | Should -Match 'signature lost'
    $Task.CurrentState.Version | Should -Be '2.0'
    $Task.CurrentState.Installer[0].Keys | Should -Not -Contain 'InstallerSignatures'
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.Presence | Should -Be 'Unsigned'
  }
  It 'warns on certificate rotation including renewal under the same subject' {
    $null = Set-SignatureBaseline $Task $Signed
    $Global:SignatureTestObservation = Copy-Object $Signed
    $Global:SignatureTestObservation.CertificateSha256 = 'B' * 64
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Task.Logs -join '\n' | Should -Match 'signer changed.*renewal'
  }
  It 'warns on unsigned to signed' {
    $null = Set-SignatureBaseline $Task $Unsigned
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Task.Logs -join '\n' | Should -Match 'signer changed from Unsigned'
  }
  It 'preserves the last comparable signer after extraction failure' {
    $Key = Set-SignatureBaseline $Task $Signed
    $Global:SignatureTestObservation = [ordered]@{ Presence = 'Unknown'; VerificationStatus = 'ExtractionError'; SignatureType = 'None' }
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Observation.Presence | Should -Be 'Unknown'
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -Be $Signed.CertificateSha256
    $Task.Logs -join '\n' | Should -Not -Match 'signature lost|initializing'
    $Task.Logs -join '\n' | Should -Match 'ExtractionError'
  }
  It 'warns about failed verification even when the signer stays unchanged' {
    $null = Set-SignatureBaseline $Task $Signed
    $Global:SignatureTestObservation = Copy-Object $Signed
    $Global:SignatureTestObservation.VerificationStatus = 'HashMismatch'
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Task.Logs -join '\n' | Should -Match 'HashMismatch'
    $Task.Logs -join '\n' | Should -Not -Match 'signer changed'
  }

  It 'records a signed <VerificationStatus> observation without replacing or comparing the baseline' -ForEach @(
    @{ VerificationStatus = 'HashMismatch' }
    @{ VerificationStatus = 'NotTrusted' }
  ) {
    $Key = Set-SignatureBaseline $Task $Signed
    $Global:SignatureTestObservation = Copy-Object $Signed
    $Global:SignatureTestObservation.VerificationStatus = $VerificationStatus
    $Global:SignatureTestObservation.CertificateSha256 = 'B' * 64
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Record = $Task.CurrentState.InstallerSignatures.Variants[$Key]
    $Record.Observation.VerificationStatus | Should -BeExactly $VerificationStatus
    $Record.Observation.CertificateSha256 | Should -BeExactly ('B' * 64)
    $Record.Baseline.CertificateSha256 | Should -BeExactly $Signed.CertificateSha256
    $Task.Logs -join '\n' | Should -Match $VerificationStatus
    $Task.Logs -join '\n' | Should -Not -Match 'signer changed'
  }
  It 'retains the same key across URLs, versions and ordering while separating variants and roles' {
    $First = $Task.CurrentState.Installer[0]
    $Second = Copy-Object $First
    $Second.InstallerUrl = 'https://other.test/3/setup.exe'
    (Get-InstallerSignatureVariantKey $First) | Should -Be (Get-InstallerSignatureVariantKey $Second)
    foreach ($Field in 'Architecture', 'Scope', 'InstallerLocale', 'InstallerType', 'NestedInstallerType') {
      $Variant = Copy-Object $Second
      $Variant[$Field] = 'different'
      (Get-InstallerSignatureVariantKey $First) | Should -Not -Be (Get-InstallerSignatureVariantKey $Variant)
    }
    (Get-InstallerSignatureVariantKey $First -Role Nested) | Should -Not -Be (Get-InstallerSignatureVariantKey $First)
  }
  It 'does not warn for an unchanged certificate on a new release URL' {
    $null = Set-SignatureBaseline $Task $Signed
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Task.Logs | Should -BeNullOrEmpty
  }
  It 'compares reordered architectures against their own signers' {
    $Key64 = Set-SignatureBaseline $Task $Signed
    $Other = Copy-Object $Task.CurrentState.Installer[0]
    $Other.Architecture = 'x86'
    $Other.InstallerUrl = 'https://example.test/2/setup-x86.exe'
    $Key86 = Get-InstallerSignatureVariantKey $Other
    $OtherSigner = Copy-Object $Signed
    $OtherSigner.CertificateSha256 = 'B' * 64
    $Task.LastState.InstallerSignatures.Variants[$Key86] = [ordered]@{ Observation = $OtherSigner; Baseline = $OtherSigner }
    $Task.CurrentState.Installer = @($Other, $Task.CurrentState.Installer[0])
    $Path86 = Join-Path $TestDrive 'x86.exe'
    [IO.File]::WriteAllBytes($Path86, [byte[]](4, 5, 6))
    $Global:SignatureTestObservation = $OtherSigner
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Other -Path $Path86
    $Global:SignatureTestObservation = $Signed
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[1] -Path $Path
    $Task.Logs | Should -BeNullOrEmpty
    $Task.CurrentState.InstallerSignatures.Variants[$Key64].Baseline.CertificateSha256 | Should -Be ('A' * 64)
    $Task.CurrentState.InstallerSignatures.Variants[$Key86].Baseline.CertificateSha256 | Should -Be ('B' * 64)
  }
  It 'keeps ambiguous same-selector artifacts from overwriting a previous baseline' {
    $Key = Set-SignatureBaseline $Task $Signed
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Other = Copy-Object $Task.CurrentState.Installer[0]
    $Other.InstallerUrl = 'https://other.test/another.exe'
    $OtherPath = Join-Path $TestDrive 'ambiguous.exe'
    [IO.File]::WriteAllBytes($OtherPath, [byte[]](4, 5))
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Other -Path $OtherPath
    $Task.Logs -join '\n' | Should -Match 'ambiguous variant'
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -Be $Signed.CertificateSha256
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 2 -Exactly
  }
  It 'carries history through a normal write even when no artifact is downloaded' {
    $Key = Set-SignatureBaseline $Task $Signed
    Write-DumplingsTaskState -Context $Task
    $Task.CurrentState.InstallerSignatures.Variants.Contains($Key) | Should -BeTrue
    Test-Path -LiteralPath (Join-Path $Task.Path 'State.yaml') | Should -BeFalse
  }
  It 'observes registered files during Write even with disk writes disabled' {
    $Task.InstallerFiles[$Task.CurrentState.Installer[0].InstallerUrl] = $Path
    Write-DumplingsTaskState -Context $Task
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    Test-Path -LiteralPath (Join-Path $Task.Path 'State.yaml') | Should -BeFalse
  }
  It 'persists late observations in the already written release snapshot and reloads them' {
    $Global:DumplingsPreference.EnableWrite = $true
    Write-DumplingsTaskState -Context $Task
    $Task.CurrentState['LateOptionalMetadata'] = 'must not replace the saved release'
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Saved = Get-Content -LiteralPath (Join-Path $Task.Path 'State.yaml') -Raw | ConvertFrom-Yaml -Ordered
    $Saved.InstallerSignatures.Variants.Count | Should -Be 1
    $Saved.Contains('LateOptionalMetadata') | Should -BeFalse
    (Get-Content -LiteralPath $Task.WrittenStatePath -Raw | ConvertFrom-Yaml -Ordered).InstallerSignatures.Variants.Count | Should -Be 1
  }
  It 'turns signature persistence failures into warnings' {
    $Global:DumplingsPreference.EnableWrite = $true
    $Task.WrittenStatePath = Join-Path $TestDrive 'missing/log.yaml'
    { Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path } | Should -Not -Throw
    $Task.Logs -join '\n' | Should -Match 'Could not save'
  }
  It 'preserves the saved release and cleans staging files if a late signature write fails' {
    $Global:DumplingsPreference.EnableWrite = $true
    Write-DumplingsTaskState -Context $Task
    $Before = Get-Content -LiteralPath $Task.WrittenStatePath -Raw
    $Lock = [IO.File]::Open($Task.WrittenStatePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
      Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    } finally { $Lock.Dispose() }
    (Get-Content -LiteralPath $Task.WrittenStatePath -Raw) | Should -BeExactly $Before
    @(Get-ChildItem -LiteralPath $Task.Path -File).Count | Should -Be 3
    $Task.Logs -join '\n' | Should -Match 'Could not save installer signature observations'
  }
  It 'captures registered downloads after a failed task and is idempotent' {
    $Task.InstallerFiles[$Task.CurrentState.Installer[0].InstallerUrl] = $Path
    $Hook = Join-Path $PSScriptRoot '../../Plugins/Task.Package/Hooks/AfterTask.ps1'
    $Context = @{ Task = $Task; TaskName = $Task.Name; Items = @{}; Storage = @{}; InvocationError = $null }
    & $Hook -Context $Context
    & $Hook -Context $Context
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
    Test-Path -LiteralPath $Path | Should -BeTrue
  }

  It 'preserves signer history and skips <Kind> cached files during Write and AfterTask' -ForEach @(
    @{ Kind = 'partial'; Evidence = @{ IsPartial = $true } }
    @{ Kind = 'HTTP range'; Evidence = @{ HttpStatusCode = 206 } }
    @{ Kind = 'HTTP error'; Evidence = @{ HttpStatusCode = 404 } }
    @{ Kind = 'short'; Evidence = @{ ContentLength = 10 } }
    @{ Kind = 'failed'; Evidence = @{ Completed = $false } }
  ) {
    $Key = Set-SignatureBaseline $Task $Signed
    $Global:SignatureTestObservation = $Unsigned
    $Installer = $Task.CurrentState.Installer[0]
    $Task.InstallerFiles[$Installer.InstallerUrl] = $Path
    $Task.InstallerFileEvidence[$Path] = $Evidence

    Write-DumplingsTaskState -Context $Task
    $Hook = Join-Path $PSScriptRoot '../../Plugins/Task.Package/Hooks/AfterTask.ps1'
    & $Hook -Context @{ Task = $Task }

    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
    $Task.InstallerSignatureFiles.Count | Should -Be 0
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 |
      Should -BeExactly $Signed.CertificateSha256
    Test-Path -LiteralPath $Path | Should -BeTrue
  }

  It 'starts observing once a previously rejected cache file has complete evidence' {
    $Key = Set-SignatureBaseline $Task $Signed
    $Global:SignatureTestObservation = Copy-Object $Signed
    $Global:SignatureTestObservation.CertificateSha256 = 'B' * 64
    $Installer = $Task.CurrentState.Installer[0]
    $Task.InstallerFiles[$Installer.InstallerUrl] = $Path
    $Task.InstallerFileEvidence[$Path] = @{ IsPartial = $true }
    Register-PackageTaskCachedInstallerSignature -Task $Task
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly

    $Task.InstallerFileEvidence[$Path] = @{ HttpStatusCode = 200; BytesDownloaded = 3; IsComplete = $true }
    Register-PackageTaskCachedInstallerSignature -Task $Task
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -BeExactly ('B' * 64)
    $Task.Logs -join '\n' | Should -Match 'signer changed.*renewal'
    Test-Path -LiteralPath $Path | Should -BeTrue
  }

  It 'leaves the previous baseline intact for an absent cached file' {
    $Key = Set-SignatureBaseline $Task $Signed
    $Task.InstallerFiles[$Task.CurrentState.Installer[0].InstallerUrl] = Join-Path $TestDrive 'not-downloaded.exe'
    Register-PackageTaskCachedInstallerSignature -Task $Task
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
    $Task.CurrentState.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 |
      Should -BeExactly $Signed.CertificateSha256
  }
}

Describe 'Signer observations in versionless downloads' {
  BeforeEach {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $Global:DumplingsCache = $TestDrive
    $Task = New-SignatureTask
    $Owner = New-DumplingsTaskArtifactOwner
    $Task | Add-Member -NotePropertyMembers @{
      ArtifactOwner = $Owner; Status = [Collections.Generic.List[string]]@('New'); MessageEnabled = $false; PendingTaskUpdate = $null
    }
    $Task.InstallerFiles = $Owner.InstallerFiles
    Mock New-TempFile -ModuleName InstallerTracking { Join-Path $TestDrive 'tracked-download.exe' }
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }
    }
    $Options = @{
      Validator   = 'Hash'
      RequestKey  = 'signature-test'
      Download    = { param($Uri, $Destination) [IO.File]::WriteAllBytes($Destination, [byte[]](1, 2, 3)); @{ Path = $Destination; OwnsFile = $true } }
      ReadVersion = { '2.0' }
    }
  }
  AfterEach { $Owner.Dispose() }

  It 'observes the tracked download on adoption, not while checking' {
    $Result = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
    Complete-DumplingsTaskUpdate -Context $Task -Update $Result
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    $Task.CurrentState.InstallerSignatures.Variants.Count | Should -Be 1
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
  }
  It 'keeps failed downloads out of the signer history and removes their files' {
    $Options.ReadVersion = { throw 'version failure' }
    { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options } | Should -Throw '*version failure*'
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    $Task.CurrentState.Contains('InstallerSignatures') | Should -BeFalse
    Test-Path -LiteralPath (Join-Path $TestDrive 'tracked-download.exe') | Should -BeFalse
  }
}

Describe 'Signer observations in manifest downloads and reuse' {
  BeforeEach {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $Global:DumplingsCache = $TestDrive
    $Task = New-SignatureTask
    $Task.CurrentState.Installer[0].InstallerType = 'portable'
    $OldInstaller = Copy-Object $Task.CurrentState.Installer[0]
    $OldInstaller.InstallerUrl = 'https://example.test/1/setup.exe'
    $OldInstaller['InstallerSha256'] = 'A' * 64
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.Signature' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($OldInstaller) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Test'; PackageName = 'Signature'; License = 'MIT'; ShortDescription = 'Signature tests' })
    $Path = Join-Path $TestDrive 'cached.exe'
    [IO.File]::WriteAllBytes($Path, [byte[]](1, 2, 3))
    $CachedInstallerSha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    Mock Get-WinGetInstallerReleaseDate -ModuleName WinGetManifestUpdate { $null }
    Mock Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate {
      param($DestinationPath)
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
      [pscustomobject]@{ DestinationPath = $DestinationPath }
    }
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }
    }
  }
  It 'observes a downloaded installer with analysis skipped and cleans its owned file' {
    $Signed = [ordered]@{ Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; CertificateSha256 = 'A' * 64; Subject = 'Publisher'; Issuer = 'CA' }
    $null = Set-SignatureBaseline $Task $Signed
    $Result = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -SignatureTask $Task -SkipInstallerAnalysis -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    $Result.Installers[0].InstallerSha256 | Should -Match '^[A-F0-9]{64}$'
    $Result.Installers[0].Contains('InstallerSignatures') | Should -BeFalse
    $Result.PackageVersion | Should -Be '2.0'
    $Task.Logs -join '\n' | Should -Match 'signature lost'
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
  }
  It 'observes caller files even with an authored hash and retains caller ownership' {
    $Task.InstallerFiles[$Task.CurrentState.Installer[0].InstallerUrl] = $Path
    $Task.CurrentState.Installer[0]['InstallerSha256'] = $CachedInstallerSha256
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -InstallerFiles $Task.InstallerFiles -SignatureTask $Task -SkipInstallerAnalysis -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    Test-Path -LiteralPath $Path | Should -BeTrue
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }
  It 'observes legacy shared cached files even with an authored hash' {
    $Task.CurrentState.Installer[0]['InstallerSha256'] = $CachedInstallerSha256
    $UpdateModule = Get-Module WinGetManifestUpdate
    & $UpdateModule { param($Url, $File) $Script:WinGetSharedInstallerFiles[$Url] = $File } $Task.CurrentState.Installer[0].InstallerUrl $Path
    try {
      $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -SignatureTask $Task -SkipInstallerAnalysis -Logger (New-DumplingsTaskLogger -Context $Task)
      $Task.InstallerSignatureRecords.Count | Should -Be 1
      Test-Path -LiteralPath $Path | Should -BeTrue
      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    } finally { & $UpdateModule { $Script:WinGetSharedInstallerFiles.Clear() } }
  }
  It 'keeps selector variants separate while downloading and reading shared bytes once' {
    $Other = Copy-Object $OldInstaller
    $OldInstaller['Scope'] = 'user'
    $Other['Scope'] = 'machine'
    $Manifest.Installers = @($OldInstaller, $Other)
    $Task.CurrentState.Installer = @([ordered]@{ InstallerUrl = 'https://example.test/2/setup.exe' })
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -SignatureTask $Task -SkipInstallerAnalysis -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 2
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
  }
  It 'keeps a ZIP container and the selected nested payload separate and cleans extraction' {
    $OldInstaller.InstallerType = 'zip'
    $OldInstaller['NestedInstallerType'] = 'msi'
    $OldInstaller['NestedInstallerFiles'] = @([ordered]@{ RelativeFilePath = 'payload/setup.msi' })
    $Manifest.Installers = @($OldInstaller)
    $Task.CurrentState.Installer = @([ordered]@{ InstallerUrl = 'https://example.test/2/setup.zip' })
    Mock Expand-TempArchive -ModuleName WinGetManifestUpdate {
      $Root = New-Item (Join-Path $TestDrive 'expanded') -ItemType Directory -Force
      $Payload = New-Item (Join-Path $Root 'payload') -ItemType Directory -Force
      [IO.File]::WriteAllBytes((Join-Path $Payload 'setup.msi'), [byte[]](4, 5, 6))
      $Root.FullName
    }
    Mock Get-WinGetKnownInstallerManifestInfo -ModuleName WinGetManifestUpdate {
      [pscustomobject]@{ DetectedInstallerType = 'msi'; ParserName = 'Test'; Diagnostics = @(); InputObject = [ordered]@{} }
    }
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -SignatureTask $Task -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 2
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 2 -Exactly
    Test-Path -LiteralPath (Join-Path $TestDrive 'expanded') | Should -BeFalse
  }
  It 'leaves nested coverage unobserved when analysis is skipped' {
    $OldInstaller.InstallerType = 'zip'
    $OldInstaller['NestedInstallerType'] = 'msi'
    $OldInstaller['NestedInstallerFiles'] = @([ordered]@{ RelativeFilePath = 'payload/setup.msi' })
    $Manifest.Installers = @($OldInstaller)
    $Task.CurrentState.Installer = @([ordered]@{ InstallerUrl = 'https://example.test/2/setup.zip' })
    Mock Expand-TempArchive -ModuleName WinGetManifestUpdate { throw 'must not extract' }
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -SignatureTask $Task -SkipInstallerAnalysis -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    Should -Invoke Expand-TempArchive -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }
  It 'does not download when a supplied hash has no local artifact' {
    $Task.CurrentState.Installer[0]['InstallerSha256'] = 'B' * 64
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -SignatureTask $Task -SkipInstallerAnalysis -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }
}
