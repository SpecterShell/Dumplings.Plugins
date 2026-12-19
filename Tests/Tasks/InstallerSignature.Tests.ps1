# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  Import-Module (Join-Path $PSScriptRoot '../../../../Core/Libraries/PluginRuntime.psm1') -ErrorAction Stop
  function global:Write-Log { param($Object, $Level) }

  function New-SignatureTask {
    param ([string]$Name = 'Signature')
    $Directory = New-Item -Path (Join-Path $TestDrive ($Name + [guid]::NewGuid().ToString('N'))) -ItemType Directory
    Set-Content -LiteralPath (Join-Path $Directory 'Script.ps1') -Value ''
    $Task = [pscustomobject]@{
      Name = $Name; Path = $Directory.FullName; Config = @{}; Logs = [Collections.Generic.List[string]]::new()
      CurrentState = [ordered]@{}; LastState = [ordered]@{}; TaskData = [ordered]@{}; SavedTaskData = [ordered]@{}; InstallerSignatureBaseline = $null
      InstallerFiles = @{}; InstallerFileEvidence = @{}
      InstallerSignatureRecords = [ordered]@{}; InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}
      WrittenStatePath = $null; SnapshotId = $null; SourceInputCursor = $null; InvocationSucceeded = $false; InvocationSkipped = $false
    }
    $Task.CurrentState.Version = '2.0'
    $Task.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerType = 'exe'; InstallerUrl = 'https://example.test/2/setup.exe' })
    return $Task
  }
  function Set-SignatureBaseline {
    param ($Task, $Observation, [string]$Role = 'Download')
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0] -Role $Role
    $Task.LastState = [ordered]@{
      Version   = '1.0'
      Installer = @([ordered]@{ InstallerUrl = 'https://example.test/1/setup.exe' })
    }
    $Task.InstallerSignatureBaseline = [ordered]@{ SchemaVersion = 1; Variants = [ordered]@{ $Key = [ordered]@{ Observation = $Observation; Baseline = $Observation } } }
    return $Key
  }
}

Describe 'Authenticode observation contract' {
  BeforeEach {
    $Path = Join-Path $TestDrive 'unsigned.ps1'
    [IO.File]::WriteAllText($Path, '# unsigned test')
  }
  It 'reads a real signed host executable without executing or modifying it' {
    if (-not $IsWindows) { Set-ItResult -Skipped -Because 'Windows Authenticode API test requires Windows.'; return }
    $PwshExe = Join-Path $PSHOME 'pwsh.exe'
    $Result = Get-InstallerSignatureObservation -Path $PwshExe
    $Result.Presence | Should -Be 'Signed'
    $Result.CertificateSha256 | Should -Match '^[A-F0-9]{64}$'
    $Result.Subject | Should -Match 'Microsoft'

    # Portable CMS mode must decode embedded signer metadata independently as UnverifiedPortable.
    $Portable = Get-InstallerSignatureObservation -Path $PwshExe -PortableOnly
    $Portable.Presence | Should -BeExactly 'Signed'
    $Portable.VerificationStatus | Should -BeExactly 'UnverifiedPortable'
    $Portable.CertificateSha256 | Should -Match '^[A-F0-9]{64}$'
    $Portable.Subject | Should -Match 'Microsoft'
  }
  It 'reports an actually unsigned script' {
    if (-not $IsWindows) { Set-ItResult -Skipped -Because 'Windows Authenticode API test requires Windows.'; return }
    (Get-InstallerSignatureObservation $Path).Presence | Should -Be 'Unsigned'
  }
  It 'recognizes a signed executable in an extensionless download cache file' {
    if (-not $IsWindows) { Set-ItResult -Skipped -Because 'Windows Authenticode API test requires Windows.'; return }
    $Cached = Join-Path $TestDrive 'download'
    Copy-Item -LiteralPath (Join-Path $PSHOME 'pwsh.exe') -Destination $Cached
    (Get-InstallerSignatureObservation $Cached).Presence | Should -Be 'Signed'
  }
  It 'keeps extraction exceptions unknown' {
    if (-not $IsWindows) { Set-ItResult -Skipped -Because 'Windows Authenticode API test requires Windows.'; return }
    Mock Get-AuthenticodeSignature -ModuleName InstallerSignature { throw 'read failure' }
    $Result = Get-InstallerSignatureObservation $Path
    $Result.Presence | Should -Be 'Unknown'
    $Result.VerificationStatus | Should -Be 'ExtractionError'
  }
  It 'keeps unsupported or failed verification without a signer unknown' -ForEach @(
    @{ Status = 'UnknownError' }, @{ Status = 'NotSupportedFileFormat' }, @{ Status = 'HashMismatch' }, @{ Status = 'Incompatible' }
  ) {
    if (-not $IsWindows) { Set-ItResult -Skipped -Because 'Windows Authenticode API test requires Windows.'; return }
    Mock Get-AuthenticodeSignature -ModuleName InstallerSignature { [pscustomobject]@{ Status = $Status; SignatureType = 'None'; SignerCertificate = $null } }
    $Result = Get-InstallerSignatureObservation $Path
    $Result.Presence | Should -Be 'Unknown'
    $Result.VerificationStatus | Should -Be $Status
  }
  It 'records certificate identity independently of verification success' {
    if (-not $IsWindows) { Set-ItResult -Skipped -Because 'Windows Authenticode API test requires Windows.'; return }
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
    $Task.InstallerSignatureRecords[$Key].Baseline.CertificateSha256 | Should -Be $Signed.CertificateSha256
    $Task.InstallerSignatureRecords[$Key].Observation.Presence | Should -Be 'Unknown'
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 2 -Exactly
  }
  It 'warns on signed to unsigned without stopping or changing release fields' {
    $Key = Set-SignatureBaseline $Task $Signed
    $Global:SignatureTestObservation = $Unsigned
    { Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path } | Should -Not -Throw
    $Task.Logs -join '\n' | Should -Match 'signature lost'
    $Task.CurrentState.Version | Should -Be '2.0'
    $Task.CurrentState.Installer[0].Keys | Should -Not -Contain 'InstallerSignatures'
    $Task.InstallerSignatureRecords[$Key].Baseline.Presence | Should -Be 'Unsigned'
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
    $Task.InstallerSignatureRecords[$Key].Observation.Presence | Should -Be 'Unknown'
    $Task.InstallerSignatureRecords[$Key].Baseline.CertificateSha256 | Should -Be $Signed.CertificateSha256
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
    $Record = $Task.InstallerSignatureRecords[$Key]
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
    $Task.InstallerSignatureBaseline.Variants[$Key86] = [ordered]@{ Observation = $OtherSigner; Baseline = $OtherSigner }
    $Task.CurrentState.Installer = @($Other, $Task.CurrentState.Installer[0])
    $Path86 = Join-Path $TestDrive 'x86.exe'
    [IO.File]::WriteAllBytes($Path86, [byte[]](4, 5, 6))
    $Global:SignatureTestObservation = $OtherSigner
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Other -Path $Path86
    $Global:SignatureTestObservation = $Signed
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[1] -Path $Path
    $Task.Logs | Should -BeNullOrEmpty
    $Task.InstallerSignatureRecords[$Key64].Baseline.CertificateSha256 | Should -Be ('A' * 64)
    $Task.InstallerSignatureRecords[$Key86].Baseline.CertificateSha256 | Should -Be ('B' * 64)
  }
  It 'keeps ambiguous same-selector artifacts from overwriting a previous baseline' {
    $Global:DumplingsPreference.EnableWrite = $true
    $Key = Set-SignatureBaseline $Task $Signed
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Other = Copy-Object $Task.CurrentState.Installer[0]
    $Other.InstallerUrl = 'https://other.test/another.exe'
    $OtherPath = Join-Path $TestDrive 'ambiguous.exe'
    [IO.File]::WriteAllBytes($OtherPath, [byte[]](4, 5))
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Other -Path $OtherPath
    $Task.Logs -join '\n' | Should -Match 'ambiguous variant'
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    $Task.TaskData.InstallerSignatures.Variants[$Key].Baseline.CertificateSha256 | Should -Be $Signed.CertificateSha256
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 2 -Exactly
  }
  It 'carries history through a normal write into Data.yaml even when no artifact is downloaded' {
    $Global:DumplingsPreference.EnableWrite = $true
    $Key = Set-SignatureBaseline $Task $Signed
    Write-DumplingsTaskState -Context $Task
    $Saved = Get-Content -LiteralPath (Join-Path $Task.Path 'Data.yaml') -Raw | ConvertFrom-Yaml -Ordered
    $Saved.InstallerSignatures.Variants.Contains($Key) | Should -BeTrue
    $LogDoc = Get-Content -LiteralPath (Join-Path $Task.Path 'Log_1.yaml') -Raw | ConvertFrom-Yaml -Ordered
    $LogDoc.State.Contains('InstallerSignatures') | Should -BeFalse
  }
  It 'skips disk writes during Write when disabled while cached signer observation still works in memory' {
    $Task.InstallerFiles[$Task.CurrentState.Installer[0].InstallerUrl] = $Path
    Write-DumplingsTaskState -Context $Task
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    Test-Path -LiteralPath (Join-Path $Task.Path 'Data.yaml') | Should -BeFalse
    Register-PackageTaskCachedInstallerSignature -Task $Task
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    Test-Path -LiteralPath (Join-Path $Task.Path 'Data.yaml') | Should -BeFalse
  }
  It 'does not erase disk signer history for a script-text task pointed at a directory or warn for a pathless child' {
    $Global:DumplingsPreference.EnableWrite = $true
    $Key = Set-SignatureBaseline $Task $Signed
    Write-DumplingsTaskState -Context $Task
    $DataPath = Join-Path $Task.Path 'Data.yaml'
    $Before = Get-Content -LiteralPath $DataPath -Raw

    $ScriptTextChild = [pscustomobject]@{
      Name                      = 'DynamicChild'
      Path                      = $Task.Path
      ScriptPath                = $null
      ScriptText                = 'param($Context)'
      Config                    = @{}
      Logs                      = [Collections.Generic.List[string]]::new()
      CurrentState              = [ordered]@{ Version = '2.0'; Installer = @(); Locale = @() }
      LastState                 = [ordered]@{}
      TaskData                  = $null
      SavedTaskData             = $null
      InstallerSignatureBaseline = $null
      InstallerSignatureRecords = [ordered]@{}
    }
    Sync-PackageTaskInstallerSignature -Task $ScriptTextChild
    $ScriptTextChild.Logs | Should -BeNullOrEmpty
    (Get-Content -LiteralPath $DataPath -Raw) | Should -BeExactly $Before

    $PathlessChild = [pscustomobject]@{
      Name                      = 'PathlessChild'
      Path                      = $null
      ScriptPath                = $null
      ScriptText                = 'param($Context)'
      Config                    = @{}
      Logs                      = [Collections.Generic.List[string]]::new()
      CurrentState              = [ordered]@{ Version = '2.0'; Installer = @(); Locale = @() }
      LastState                 = [ordered]@{}
      TaskData                  = $null
      SavedTaskData             = $null
      InstallerSignatureBaseline = $null
      InstallerSignatureRecords = [ordered]@{}
    }
    Sync-PackageTaskInstallerSignature -Task $PathlessChild
    $PathlessChild.Logs | Should -BeNullOrEmpty
  }
  It 'persists late observations in Data.yaml without modifying the immutable release log' {
    $Global:DumplingsPreference.EnableWrite = $true
    Write-DumplingsTaskState -Context $Task
    $LogBefore = Get-Content -LiteralPath $Task.WrittenStatePath -Raw
    $Task.CurrentState['LateOptionalMetadata'] = 'must not replace the saved release'
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    $Saved = Get-Content -LiteralPath (Join-Path $Task.Path 'Data.yaml') -Raw | ConvertFrom-Yaml -Ordered
    $Saved.InstallerSignatures.Variants.Count | Should -Be 1
    (Get-Content -LiteralPath $Task.WrittenStatePath -Raw) | Should -BeExactly $LogBefore
  }
  It 'turns signature persistence failures into warnings' {
    $Global:DumplingsPreference.EnableWrite = $true
    Mock Save-DumplingsTaskData -ModuleName TaskEffects { throw 'simulated persistence failure' }
    { Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path } | Should -Not -Throw
    $Task.Logs -join '\n' | Should -Match 'Could not save'
  }
  It 'preserves the saved release and Data.yaml if a late signature write fails' {
    $Global:DumplingsPreference.EnableWrite = $true
    Write-DumplingsTaskState -Context $Task
    $Before = Get-Content -LiteralPath $Task.WrittenStatePath -Raw
    Mock Save-DumplingsTaskData -ModuleName TaskEffects { throw 'simulated write failure' }
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $Path
    (Get-Content -LiteralPath $Task.WrittenStatePath -Raw) | Should -BeExactly $Before
    $Task.Logs -join '\n' | Should -Match 'Could not save installer signature observations'
  }
  It 'captures registered downloads after a failed task and is idempotent' {
    $Task.InstallerFiles[$Task.CurrentState.Installer[0].InstallerUrl] = $Path
    $RuntimeDef = & (Join-Path $PSScriptRoot '../../Plugins/Task.Package/Runtime.ps1')
    $RuntimeDef.Id = 'Task.Package'
    $Runtime = Start-DumplingsPluginRuntime -Plugin $RuntimeDef -Confirm:$false
    try {
      $Context = @{ Task = $Task; TaskName = $Task.Name; Items = @{}; Storage = @{}; InvocationError = $null }
      Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'task:after' -Context $Context -Reverse
      Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'task:after' -Context $Context -Reverse
    } finally { $Runtime.Dispose() }
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
    Test-Path -LiteralPath $Path | Should -BeTrue
  }

  It 'preserves signer history and skips <Kind> cached files during Write and task:after' -ForEach @(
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
    $RuntimeDef = & (Join-Path $PSScriptRoot '../../Plugins/Task.Package/Runtime.ps1')
    $RuntimeDef.Id = 'Task.Package'
    $Runtime = Start-DumplingsPluginRuntime -Plugin $RuntimeDef -Confirm:$false
    try {
      Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'task:after' -Context @{ Task = $Task } -Reverse
    } finally { $Runtime.Dispose() }

    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
    $Task.InstallerSignatureFiles.Count | Should -Be 0
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    $Task.InstallerSignatureBaseline.Variants[$Key].Baseline.CertificateSha256 |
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
    $Task.InstallerSignatureRecords[$Key].Baseline.CertificateSha256 | Should -BeExactly ('B' * 64)
    $Task.Logs -join '\n' | Should -Match 'signer changed.*renewal'
    Test-Path -LiteralPath $Path | Should -BeTrue
  }

  It 'leaves the previous baseline intact for an absent cached file' {
    $Key = Set-SignatureBaseline $Task $Signed
    $Task.InstallerFiles[$Task.CurrentState.Installer[0].InstallerUrl] = Join-Path $TestDrive 'not-downloaded.exe'
    Register-PackageTaskCachedInstallerSignature -Task $Task
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
    $Task.InstallerSignatureBaseline.Variants[$Key].Baseline.CertificateSha256 |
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
  It 'skips the outer ZIP container, observes the selected nested payload, and cleans extraction' {
    $OldInstaller.InstallerType = 'zip'
    $OldInstaller['NestedInstallerType'] = 'msi'
    $OldInstaller['NestedInstallerFiles'] = @([ordered]@{ RelativeFilePath = 'payload/setup.msi' })
    $Manifest.Installers = @($OldInstaller)
    $Task.CurrentState.Installer = @([ordered]@{ InstallerUrl = 'https://example.test/2/setup.zip' })
    Mock Expand-TempArchive -ModuleName WinGetManifestUpdate {
      $Root = New-Item (Join-Path $TestDrive 'expanded') -ItemType Directory -Force
      $Payload = New-Item (Join-Path $Root 'payload') -ItemType Directory -Force
      $MsiFile = Join-Path $Payload 'setup.msi'
      [IO.File]::WriteAllBytes($MsiFile, [byte[]](4, 5, 6))
      [pscustomobject]@{
        RootPath       = $Root.FullName
        ExtractedPaths = [ordered]@{ 'payload/setup.msi' = $MsiFile }
        Files          = @([IO.FileInfo]::new($MsiFile))
        MissingPaths   = @()
        ExpandedBytes  = 3L
        EntryCount     = 1
      }
    }
    Mock Get-WinGetKnownInstallerManifestInfo -ModuleName WinGetManifestUpdate {
      [pscustomobject]@{ DetectedInstallerType = 'msi'; ParserName = 'Test'; Diagnostics = @(); InputObject = [ordered]@{} }
    }
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -SignatureTask $Task -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    $ExpectedKey = Get-InstallerSignatureVariantKey -Installer $OldInstaller -Role Nested
    $Task.InstallerSignatureRecords.Contains($ExpectedKey) | Should -BeTrue
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
    Test-Path -LiteralPath (Join-Path $TestDrive 'expanded') | Should -BeFalse
  }
  It 'leaves ZIP container and nested coverage unobserved when analysis is skipped' {
    $OldInstaller.InstallerType = 'zip'
    $OldInstaller['NestedInstallerType'] = 'msi'
    $OldInstaller['NestedInstallerFiles'] = @([ordered]@{ RelativeFilePath = 'payload/setup.msi' })
    $Manifest.Installers = @($OldInstaller)
    $Task.CurrentState.Installer = @([ordered]@{ InstallerUrl = 'https://example.test/2/setup.zip' })
    Mock Expand-TempArchive -ModuleName WinGetManifestUpdate { throw 'must not extract' }
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -SignatureTask $Task -SkipInstallerAnalysis -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    Should -Invoke Expand-TempArchive -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly
  }
  It 'does not download when a supplied hash has no local artifact under CachedOnly' {
    $Task.CurrentState.Installer[0]['InstallerSha256'] = 'B' * 64
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -InstallerAcquisitionPolicy CachedOnly -SignatureTask $Task -SkipInstallerAnalysis -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }
}

Describe 'Exact ZIP extraction, portable multi-payload signatures, AppX aliases, and portable CMS safety' {
  BeforeAll {
    function New-TestZipArchive {
      param ([string]$DestinationPath, [Collections.IDictionary]$Entries)
      if (Test-Path -LiteralPath $DestinationPath) { Remove-Item -LiteralPath $DestinationPath -Force }
      $Zip = [IO.Compression.ZipFile]::Open($DestinationPath, [IO.Compression.ZipArchiveMode]::Create)
      try {
        foreach ($Name in $Entries.Keys) {
          $Entry = $Zip.CreateEntry($Name)
          $Stream = $Entry.Open()
          try {
            $Bytes = $Entries[$Name]
            if ($Bytes -is [string]) { $Bytes = [Text.Encoding]::UTF8.GetBytes($Bytes) }
            $Stream.Write($Bytes, 0, $Bytes.Length)
          } finally {
            $Stream.Dispose()
          }
        }
      } finally {
        $Zip.Dispose()
      }
      return $DestinationPath
    }
  }

  It 'extracts only exact relative paths (never basename matches), rejects duplicates/traversal, and enforces one aggregate byte budget' {
    $ZipPath = Join-Path $TestDrive 'exact-select.zip'
    $null = New-TestZipArchive -DestinationPath $ZipPath -Entries ([ordered]@{
        'uv.exe'       = [byte[]]@(0x4D, 0x5A, 1, 2, 3, 4)
        'other/uv.exe' = [byte[]]@(0x4D, 0x5A, 9, 9, 9, 9)
        'uvx.exe'      = [byte[]]@(0x4D, 0x5A, 5, 6, 7, 8)
      })

    $Res = Expand-TempArchive -Path $ZipPath -ExactRelativePath @('uv.exe') -PassThru
    try {
      $Res.EntryCount | Should -Be 1
      $Res.ExtractedPaths.Contains('uv.exe') | Should -BeTrue
      Test-Path -LiteralPath $Res.ExtractedPaths['uv.exe'] | Should -BeTrue
      Test-Path -LiteralPath (Join-Path $Res.RootPath 'other/uv.exe') | Should -BeFalse
    } finally {
      Remove-Item -LiteralPath $Res.RootPath -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Aggregate budget enforced across all selected members in one pass (6 + 6 = 12 > 10)
    { Expand-TempArchive -Path $ZipPath -ExactRelativePath @('uv.exe', 'uvx.exe') -MaximumExpandedBytes 10 -PassThru } | Should -Throw '*output limit*'

    # Traversal rejected
    { Expand-TempArchive -Path $ZipPath -ExactRelativePath @('../uv.exe') -PassThru } | Should -Throw '*invalid segment*'

    # Duplicate / case-colliding archive entries rejected
    $DupZip = Join-Path $TestDrive 'dup-case.zip'
    $DupEntries = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    $DupEntries['bin/App.exe'] = [byte[]]@(1, 2, 3)
    $DupEntries['bin/app.exe'] = [byte[]]@(4, 5, 6)
    $null = New-TestZipArchive -DestinationPath $DupZip -Entries $DupEntries
    { Expand-TempArchive -Path $DupZip -ExactRelativePath @('bin/app.exe') -PassThru } | Should -Throw '*duplicate or case-colliding*'
  }

  It 'observes multiple portable ZIP executables with independent signers, stable reordered keys, and skips .cmd scripts' {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $ZipPath = Join-Path $TestDrive 'uv-bundle.zip'
    $null = New-TestZipArchive -DestinationPath $ZipPath -Entries ([ordered]@{
        'uv.exe'        = [byte[]]@(0x4D, 0x5A, 1, 1, 1, 1)
        'uvx.exe'       = [byte[]]@(0x4D, 0x5A, 2, 2, 2, 2)
        'uvw.exe'       = [byte[]]@(0x4D, 0x5A, 3, 3, 3, 3)
        'other/uv.exe'  = [byte[]]@(0x4D, 0x5A, 9, 9, 9, 9)
        'helper/run.cmd' = '@echo off'
      })

    $SignerByLeaf = @{
      'uv.exe'  = [ordered]@{ Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; CertificateSha256 = '1' * 64; Subject = 'CN=Astral UV'; Issuer = 'CN=CA' }
      'uvx.exe' = [ordered]@{ Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; CertificateSha256 = '2' * 64; Subject = 'CN=Astral UVX'; Issuer = 'CN=CA' }
      'uvw.exe' = [ordered]@{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }
    }
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      $Leaf = Split-Path $Path -Leaf
      Copy-Object $SignerByLeaf[$Leaf]
    }

    $Task = New-SignatureTask -Name 'UvPortable'
    $Url = 'https://example.test/0.13.15/uv-x64.zip'
    $Task.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Astral.Uv' -PackageVersion '0.13.14' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @([ordered]@{
          Architecture         = 'x64'
          InstallerType        = 'zip'
          NestedInstallerType  = 'portable'
          NestedInstallerFiles = @(
            [ordered]@{ RelativeFilePath = 'uvx.exe'; PortableCommandAlias = 'uvx' }
            [ordered]@{ RelativeFilePath = 'uv.exe'; PortableCommandAlias = 'uv' }
            [ordered]@{ RelativeFilePath = 'uvw.exe'; PortableCommandAlias = 'uvw' }
            [ordered]@{ RelativeFilePath = 'helper/run.cmd'; PortableCommandAlias = 'run' }
          )
          InstallerUrl         = 'https://example.test/0.13.14/uv-x64.zip'
        }) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Astral'; PackageName = 'uv'; License = 'MIT'; ShortDescription = 'uv' })

    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '0.13.15' -InstallerEntries $Task.CurrentState.Installer -InstallerFiles ([ordered]@{ $Url = $ZipPath }) -SignatureTask $Task -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 3
    ($Task.Logs -join "`n") | Should -Not -Match 'signer changed|UnknownError'
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 3 -Exactly

    # Reorder declarations in a subsequent run and verify identical keys + zero signer-change warnings.
    $Task2 = New-SignatureTask -Name 'UvPortableReordered'
    $Task2.LastState = [ordered]@{
      Version   = '0.13.15'
      Installer = @([ordered]@{ InstallerUrl = $Url })
    }
    $Task2.InstallerSignatureBaseline = [ordered]@{ SchemaVersion = 1; Variants = Copy-Object $Task.InstallerSignatureRecords }
    $Url2 = 'https://example.test/0.13.16/uv-x64.zip'
    $Task2.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url2 })
    $Manifest2 = New-WinGetManifestModel -PackageIdentifier 'Astral.Uv' -PackageVersion '0.13.15' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @([ordered]@{
          Architecture         = 'x64'
          InstallerType        = 'zip'
          NestedInstallerType  = 'portable'
          NestedInstallerFiles = @(
            [ordered]@{ RelativeFilePath = 'uvw.exe'; PortableCommandAlias = 'uvw' }
            [ordered]@{ RelativeFilePath = 'uv.exe'; PortableCommandAlias = 'uv' }
            [ordered]@{ RelativeFilePath = 'uvx.exe'; PortableCommandAlias = 'uvx' }
          )
          InstallerUrl         = $Url
        }) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Astral'; PackageName = 'uv'; License = 'MIT'; ShortDescription = 'uv' })
    $null = Update-WinGetManifest -Manifest $Manifest2 -PackageVersion '0.13.16' -InstallerEntries $Task2.CurrentState.Installer -InstallerFiles ([ordered]@{ $Url2 = $ZipPath }) -SignatureTask $Task2 -Logger (New-DumplingsTaskLogger -Context $Task2)
    $Task2.InstallerSignatureRecords.Count | Should -Be 3
    ($Task2.InstallerSignatureRecords.Keys | Sort-Object) | Should -Be ($Task.InstallerSignatureRecords.Keys | Sort-Object)
    ($Task2.Logs -join "`n") | Should -Not -Match 'signer changed|initializing signer baseline|UnknownError'
  }

  It 'handles Okular-style dual appx and zip/portable representations without cross-contaminating observations' {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $AppxPath = Join-Path $TestDrive 'okular-extensionless'
    $null = New-TestZipArchive -DestinationPath $AppxPath -Entries ([ordered]@{
        'AppxManifest.xml'    = '<Package />'
        '[Content_Types].xml' = '<Types />'
        'AppxBlockMap.xml'    = '<BlockMap />'
        'bin/okular.exe'      = [byte[]]@(0x4D, 0x5A, 1, 2, 3)
        'bin/kioworker.exe'   = [byte[]]@(0x4D, 0x5A, 4, 5, 6)
      })

    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{ Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; CertificateSha256 = 'D' * 64; Subject = 'CN=KDE'; Issuer = 'CN=CA' }
    }
    Mock Get-WinGetKnownInstallerManifestInfo -ModuleName WinGetManifestUpdate {
      [pscustomobject]@{ DetectedInstallerType = 'appx'; ParserName = 'Test'; Diagnostics = @(); InputObject = [ordered]@{} }
    }

    $Task = New-SignatureTask -Name 'OkularDual'
    $AppxUrl = 'https://example.test/okular.appx'
    $ZipUrl = 'https://example.test/okular.appx?_'
    $Task.CurrentState.Installer = @(
      [ordered]@{ Architecture = 'x64'; InstallerType = 'appx'; InstallerUrl = $AppxUrl }
      [ordered]@{ Architecture = 'x64'; InstallerType = 'zip'; NestedInstallerType = 'portable'; InstallerUrl = $ZipUrl }
    )
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'KDE.Okular.AppX' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'appx'; InstallerUrl = 'https://example.test/old.appx' }
        [ordered]@{
          Architecture         = 'x64'
          InstallerType        = 'zip'
          NestedInstallerType  = 'portable'
          NestedInstallerFiles = @(
            [ordered]@{ RelativeFilePath = 'bin\okular.exe' }
            [ordered]@{ RelativeFilePath = 'bin\kioworker.exe' }
          )
          InstallerUrl         = 'https://example.test/old.appx?_'
        }
      ) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'KDE'; PackageName = 'Okular'; License = 'GPL-2.0'; ShortDescription = 'Okular' })

    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -InstallerFiles ([ordered]@{ $AppxUrl = $AppxPath; $ZipUrl = $AppxPath }) -SignatureTask $Task -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 3
    ($Task.Logs -join "`n") | Should -Not -Match 'UnknownError'
  }

  It 'suppresses cached plain ZIP downloads without extra warnings while preserving declared MSIX mismatch and cached EXE coverage' {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $PlainZip = Join-Path $TestDrive 'cached-plain-zip'
    $null = New-TestZipArchive -DestinationPath $PlainZip -Entries ([ordered]@{ 'readme.txt' = 'plain zip' })
    $ExeFile = Join-Path $TestDrive 'cached-app.exe'
    [IO.File]::WriteAllBytes($ExeFile, [byte[]]@(0x4D, 0x5A, 0x90, 0x00))

    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{ Presence = 'Unknown'; VerificationStatus = 'UnknownError'; SignatureType = 'None' }
    }

    # Cached plain ZIP with broad selector (no InstallerType): suppressed cleanly
    $TaskZip = New-SignatureTask -Name 'CachedZip'
    $ZipUrl = 'https://example.test/cached.zip'
    $TaskZip.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ZipUrl })
    $TaskZip.InstallerFiles[$ZipUrl] = $PlainZip
    Register-PackageTaskCachedInstallerSignature -Task $TaskZip
    $TaskZip.InstallerSignatureRecords.Count | Should -Be 0
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 0 -Exactly

    # Declared MSIX containing plain ZIP (MeetingOwl): NOT suppressed
    $TaskMsix = New-SignatureTask -Name 'DeclaredMsixPlainZip'
    $MsixUrl = 'https://example.test/latest/msix'
    $TaskMsix.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerType = 'msix'; InstallerUrl = $MsixUrl })
    $TaskMsix.InstallerFiles[$MsixUrl] = $PlainZip
    Register-PackageTaskCachedInstallerSignature -Task $TaskMsix
    $TaskMsix.InstallerSignatureRecords.Count | Should -Be 1
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly

    # Cached EXE without manifest update: retains existing coverage
    $TaskExe = New-SignatureTask -Name 'CachedExe'
    $ExeUrl = 'https://example.test/app.exe'
    $TaskExe.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $ExeUrl })
    $TaskExe.InstallerFiles[$ExeUrl] = $ExeFile
    Register-PackageTaskCachedInstallerSignature -Task $TaskExe
    $TaskExe.InstallerSignatureRecords.Count | Should -Be 1
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 2 -Exactly
  }

  It 'surfaces sanitized signer subject, issuer, and short hash for Signed non-Valid observations without leaking control chars' {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $Task = New-SignatureTask -Name 'HydorDiagnostic'
    $File = Join-Path $TestDrive 'hydor.exe'
    [IO.File]::WriteAllBytes($File, [byte[]]@(0x4D, 0x5A, 1, 2))
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{
        Presence           = 'Signed'
        VerificationStatus = 'UnknownError'
        SignatureType      = 'Authenticode'
        CertificateSha256  = '4DC1FAD9FD9D518247E88CB474BA4240771914917034163991C3D248FDC125D4'
        Subject            = "CN=Developer ID Application: Christos`r`nSamarinas`t(TEST)"
        Issuer             = "CN=Apple Developer ID`nCertification Authority"
      }
    }
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $File
    $LogText = $Task.Logs -join "`n"
    $LogText | Should -Match 'UnknownError \(presence Signed\)'
    $LogText | Should -Match 'Developer ID Application: Christos Samarinas \(TEST\)'
    $LogText | Should -Match 'Apple Developer ID Certification Authority'
    $LogText | Should -Match '4DC1FAD9FD9D'
    $LogText | Should -Not -Match "Christos`r`nSamarinas"
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]
    $Task.InstallerSignatureRecords[$Key].Baseline | Should -BeNullOrEmpty
  }

  It 'keeps portable CMS failures non-unsigned and preserves Windows baselines in StateFormat 1 and 2' {
    $BadFile = Join-Path $TestDrive 'corrupt-cms.exe'
    [IO.File]::WriteAllBytes($BadFile, [byte[]]@(0x4D, 0x5A, 0x00, 0x01, 0x02))
    $ObsBad = Get-InstallerSignatureObservation -Path $BadFile -PortableOnly
    $ObsBad.Presence | Should -BeExactly 'Unknown'
    $ObsBad.VerificationStatus | Should -BeExactly 'ExtractionError'

    $BadAppx = Join-Path $TestDrive 'bad-p7x.msix'
    $null = New-TestZipArchive -DestinationPath $BadAppx -Entries ([ordered]@{
        'AppxManifest.xml'    = '<Package />'
        '[Content_Types].xml' = '<Types />'
        'AppxBlockMap.xml'    = '<BlockMap />'
        'AppxSignature.p7x'   = 'NOTPKCXgarbage'
      })
    $ObsBadAppx = Get-InstallerSignatureObservation -Path $BadAppx -PortableOnly
    $ObsBadAppx.Presence | Should -BeExactly 'Unknown'
    $ObsBadAppx.VerificationStatus | Should -BeExactly 'ExtractionError'

    # Signed Windows baseline followed by UnverifiedPortable observation preserves baseline in v2 task data
    $ValidBaseline = [ordered]@{
      Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'
      CertificateSha256 = 'A' * 64; Subject = 'CN=Trusted'; Issuer = 'CN=RootCA'
    }
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{
        Presence = 'Signed'; VerificationStatus = 'UnverifiedPortable'; SignatureType = 'Authenticode'
        CertificateSha256 = 'B' * 64; Subject = 'CN=PortableSigner'; Issuer = 'CN=RootCA'
      }
    }
    $Task = New-SignatureTask -Name 'PortableStateV2'
    $Key = Get-InstallerSignatureVariantKey $Task.CurrentState.Installer[0]
    $Task.InstallerSignatureBaseline = [ordered]@{ SchemaVersion = 1; Variants = [ordered]@{ $Key = [ordered]@{ Observation = $ValidBaseline; Baseline = $ValidBaseline } } }
    Register-PackageTaskInstallerSignature -Task $Task -Installer $Task.CurrentState.Installer[0] -Path $BadFile
    $Task.InstallerSignatureRecords[$Key].Baseline.CertificateSha256 | Should -BeExactly ('A' * 64)
    $Task.InstallerSignatureRecords[$Key].Observation.VerificationStatus | Should -BeExactly 'UnverifiedPortable'
  }

  It 'creates and cleans an extension-bearing alias for extensionless AppX/MSIX packages on Windows, including hardlink copy fallback and failure cleanup' {
    if (-not $IsWindows) { Set-ItResult -Skipped -Because 'Windows Authenticode SIP alias test only applies on Windows.'; return }
    $SyntheticAppx = Join-Path $TestDrive 'extensionless-appx'
    $null = New-TestZipArchive -DestinationPath $SyntheticAppx -Entries ([ordered]@{
        'AppxManifest.xml'    = '<Package />'
        '[Content_Types].xml' = '<Types />'
        'AppxBlockMap.xml'    = '<BlockMap />'
      })
    $Script:CapturedVerifyPath = $null
    Mock New-Item -ModuleName InstallerSignature -ParameterFilter { $ItemType -eq 'HardLink' } { throw 'HardLink unavailable' }
    Mock Get-AuthenticodeSignature -ModuleName InstallerSignature {
      $Script:CapturedVerifyPath = $LiteralPath
      [pscustomobject]@{ Status = 'NotSigned'; SignatureType = 'None'; SignerCertificate = $null }
    }
    $Obs = Get-InstallerSignatureObservation -Path $SyntheticAppx -InstallerType 'msix' -SourceUri 'https://example.test/app.msix'
    $Obs.Presence | Should -BeExactly 'Unsigned'
    $Script:CapturedVerifyPath | Should -Match '\.msix$'
    Test-Path -LiteralPath $Script:CapturedVerifyPath | Should -BeFalse
    Test-Path -LiteralPath $SyntheticAppx | Should -BeTrue

    # Failure during alias verification must still clean the alias directory and retain original file.
    $Script:FailedAliasPath = $null
    Mock Get-AuthenticodeSignature -ModuleName InstallerSignature {
      $Script:FailedAliasPath = $LiteralPath
      throw 'simulated verify failure'
    }
    $ObsFail = Get-InstallerSignatureObservation -Path $SyntheticAppx -InstallerType 'msix' -SourceUri 'https://example.test/app.msix'
    $ObsFail.Presence | Should -BeExactly 'Unknown'
    $ObsFail.VerificationStatus | Should -BeExactly 'ExtractionError'
    $Script:FailedAliasPath | Should -Match '\.msix$'
    Test-Path -LiteralPath $Script:FailedAliasPath | Should -BeFalse
    Test-Path -LiteralPath $SyntheticAppx | Should -BeTrue
  }

  It 'supports ducaale.xh style dual aliases with dot-slash prefixes using one extracted file and two alias variant keys' {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $ZipPath = Join-Path $TestDrive 'xh-bundle.zip'
    $null = New-TestZipArchive -DestinationPath $ZipPath -Entries ([ordered]@{
        'xh-v0.25/xh.exe' = [byte[]]@(0x4D, 0x5A, 1, 2, 3, 4)
      })
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{ Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; CertificateSha256 = 'E' * 64; Subject = 'CN=Xh'; Issuer = 'CN=CA' }
    }
    $Task = New-SignatureTask -Name 'XhDualAlias'
    $Url = 'https://example.test/v0.25/xh.zip'
    $Task.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'ducaale.xh' -PackageVersion '0.24' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @([ordered]@{
          Architecture         = 'x64'
          InstallerType        = 'zip'
          NestedInstallerType  = 'portable'
          NestedInstallerFiles = @(
            [ordered]@{ RelativeFilePath = 'xh-v0.25\xh.exe'; PortableCommandAlias = 'xh' }
            [ordered]@{ RelativeFilePath = '.\xh-v0.25\xh.exe'; PortableCommandAlias = 'xhs' }
          )
          InstallerUrl         = 'https://example.test/v0.24/xh.zip'
        }) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'ducaale'; PackageName = 'xh'; License = 'MIT'; ShortDescription = 'xh' })
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '0.25' -InstallerEntries $Task.CurrentState.Installer -InstallerFiles ([ordered]@{ $Url = $ZipPath }) -SignatureTask $Task -Logger (New-DumplingsTaskLogger -Context $Task)
    $Task.InstallerSignatureRecords.Count | Should -Be 2
    Should -Invoke Get-InstallerSignatureObservation -ModuleName InstallerSignature -Times 1 -Exactly
    ($Task.Logs -join "`n") | Should -Not -Match 'skipped|invalid|UnknownError'
  }

  It 'enforces one cumulative per-artifact expansion budget across shared ZIP variants and reuses overlapping extracted members' {
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $ZipPath = Join-Path $TestDrive 'shared-multi-arch.zip'
    $null = New-TestZipArchive -DestinationPath $ZipPath -Entries ([ordered]@{
        'x64/app.exe'   = [byte[]]::new(8)
        'arm64/app.exe' = [byte[]]::new(8)
      })
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }
    }
    # Cap toolkit archive expanded bytes to 12 so two 8-byte disjoint selections exceed budget (8 + 8 = 16 > 12).
    Mock Get-InstallerToolkitLimits -ModuleName WinGetManifestUpdate {
      [pscustomobject]@{ ArchiveMaximumExpandedBytes = 12L; ArchiveMaximumEntries = 100 }
    }
    $Task = New-SignatureTask -Name 'SharedBudget'
    $Url = 'https://example.test/shared.zip'
    $Task.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
    $Manifest = New-WinGetManifestModel -PackageIdentifier 'Example.SharedZip' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @(
      [ordered]@{
        Architecture         = 'x64'
        InstallerType        = 'zip'
        NestedInstallerType  = 'portable'
        NestedInstallerFiles = @([ordered]@{ RelativeFilePath = 'x64/app.exe'; PortableCommandAlias = 'app' })
        InstallerUrl         = 'https://example.test/old.zip'
      }
      [ordered]@{
        Architecture         = 'arm64'
        InstallerType        = 'zip'
        NestedInstallerType  = 'portable'
        NestedInstallerFiles = @([ordered]@{ RelativeFilePath = 'arm64/app.exe'; PortableCommandAlias = 'app' })
        InstallerUrl         = 'https://example.test/old.zip'
      }
    ) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Example'; PackageName = 'Shared'; License = 'MIT'; ShortDescription = 'Shared' })
    $null = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0' -InstallerEntries $Task.CurrentState.Installer -InstallerFiles ([ordered]@{ $Url = $ZipPath }) -SignatureTask $Task -Logger (New-DumplingsTaskLogger -Context $Task)
    # First variant (8 bytes <= 12) succeeds; second variant (8 + 8 > 12) is rejected non-fatally.
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    ($Task.Logs -join "`n") | Should -Match 'Nested portable signature extraction skipped'

    # Overlapping member across two variants reuses the already-extracted physical file (8 bytes total <= 12).
    $TaskOverlap = New-SignatureTask -Name 'OverlapReuse'
    $TaskOverlap.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
    $ManifestOverlap = New-WinGetManifestModel -PackageIdentifier 'Example.Overlap' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @(
      [ordered]@{
        Architecture         = 'x64'; Scope = 'user'
        InstallerType        = 'zip'; NestedInstallerType = 'portable'
        NestedInstallerFiles = @([ordered]@{ RelativeFilePath = 'x64/app.exe'; PortableCommandAlias = 'app' })
        InstallerUrl         = 'https://example.test/old.zip'
      }
      [ordered]@{
        Architecture         = 'x64'; Scope = 'machine'
        InstallerType        = 'zip'; NestedInstallerType = 'portable'
        NestedInstallerFiles = @([ordered]@{ RelativeFilePath = 'x64/app.exe'; PortableCommandAlias = 'app' })
        InstallerUrl         = 'https://example.test/old.zip'
      }
    ) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Example'; PackageName = 'Overlap'; License = 'MIT'; ShortDescription = 'Overlap' })
    $null = Update-WinGetManifest -Manifest $ManifestOverlap -PackageVersion '2.0' -InstallerEntries $TaskOverlap.CurrentState.Installer -InstallerFiles ([ordered]@{ $Url = $ZipPath }) -SignatureTask $TaskOverlap -Logger (New-DumplingsTaskLogger -Context $TaskOverlap)
    $TaskOverlap.InstallerSignatureRecords.Count | Should -Be 2
    ($TaskOverlap.Logs -join "`n") | Should -Not -Match 'Nested portable signature extraction skipped'
  }

  It 'rejects trailing-whitespace substitution, alternate data streams, reserved device names, missing required MSI declarations, and isolates malformed portable declarations' {
    $SpaceZip = Join-Path $TestDrive 'space-name.zip'
    $null = New-TestZipArchive -DestinationPath $SpaceZip -Entries ([ordered]@{ 'app.exe ' = [byte[]]@(1, 2, 3) })
    { Expand-TempArchive -Path $SpaceZip -ExactRelativePath @('app.exe') -PassThru } | Should -Throw '*does not contain*'
    { ConvertTo-NormalizedArchiveRelativePath -RelativePath 'bin/file:extra.exe' } | Should -Throw '*colon*'
    { ConvertTo-NormalizedArchiveRelativePath -RelativePath 'bin/aux.exe' } | Should -Throw '*reserved Windows device name*'
    { ConvertTo-NormalizedArchiveRelativePath -RelativePath 'app.exe ' } | Should -Throw '*whitespace*'

    # Missing required nested MSI declaration must NOT invoke the MSI parser on the outer ZIP.
    $Global:DumplingsPreference = [ordered]@{ EnableWrite = $false }
    $ZipPath = Join-Path $TestDrive 'missing-msi-decl.zip'
    $null = New-TestZipArchive -DestinationPath $ZipPath -Entries ([ordered]@{ 'uv.exe' = [byte[]]@(0x4D, 0x5A, 1, 2) })
    Mock Get-WinGetKnownInstallerManifestInfo -ModuleName WinGetManifestUpdate { throw 'MSI parser must not run against outer ZIP' }
    $TaskMissing = New-SignatureTask -Name 'MissingMsiDecl'
    $Url = 'https://example.test/bad.zip'
    $TaskMissing.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
    $ManifestMissing = New-WinGetManifestModel -PackageIdentifier 'Example.BadZip' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @([ordered]@{
          Architecture = 'x64'; InstallerType = 'zip'; NestedInstallerType = 'msi'; NestedInstallerFiles = @(); InstallerUrl = 'https://example.test/old.zip'
        }) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Example'; PackageName = 'Bad'; License = 'MIT'; ShortDescription = 'Bad' })
    { Update-WinGetManifest -Manifest $ManifestMissing -PackageVersion '2.0' -InstallerEntries $TaskMissing.CurrentState.Installer -InstallerFiles ([ordered]@{ $Url = $ZipPath }) -SignatureTask $TaskMissing -Logger (New-DumplingsTaskLogger -Context $TaskMissing) } | Should -Throw '*missing a declared NestedInstallerFiles*'
    Should -Invoke Get-WinGetKnownInstallerManifestInfo -ModuleName WinGetManifestUpdate -Times 0 -Exactly

    # One malformed portable declaration + one missing member + one valid member: valid member is still observed, logs sanitized.
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      [ordered]@{ Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; CertificateSha256 = 'C' * 64; Subject = 'CN=Valid'; Issuer = 'CN=CA' }
    }
    $TaskPartialBad = New-SignatureTask -Name 'IsolatedMalformed'
    $TaskPartialBad.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
    $ManifestMixed = New-WinGetManifestModel -PackageIdentifier 'Example.MixedPortable' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @([ordered]@{
          Architecture         = 'x64'; InstallerType = 'zip'; NestedInstallerType = 'portable'
          NestedInstallerFiles = @(
            [ordered]@{ RelativeFilePath = "../bad`r`n.exe"; PortableCommandAlias = 'bad' }
            [ordered]@{ RelativeFilePath = 'missing.exe'; PortableCommandAlias = 'miss' }
            [ordered]@{ RelativeFilePath = 'uv.exe'; PortableCommandAlias = "uv`u{202E}`n" }
          )
          InstallerUrl         = 'https://example.test/old.zip'
        }) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Example'; PackageName = 'Mixed'; License = 'MIT'; ShortDescription = 'Mixed' })
    $null = Update-WinGetManifest -Manifest $ManifestMixed -PackageVersion '2.0' -InstallerEntries $TaskPartialBad.CurrentState.Installer -InstallerFiles ([ordered]@{ $Url = $ZipPath }) -SignatureTask $TaskPartialBad -Logger (New-DumplingsTaskLogger -Context $TaskPartialBad)
    $TaskPartialBad.InstallerSignatureRecords.Count | Should -Be 1
    $Joined = $TaskPartialBad.Logs -join ' | '
    $Joined | Should -Match 'invalid'
    $Joined | Should -Match 'was not found in the archive'
    $Joined | Should -Not -Match "[\r\n\u202E]"

    # Partial analysis mode must not extract portable ZIPs.
    Mock Expand-TempArchive -ModuleName WinGetManifestUpdate { throw 'must not extract in Partial mode' }
    $TaskPartialMode = New-SignatureTask -Name 'PartialModePortable'
    $TaskPartialMode.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
    $PartialStub = {
      [pscustomobject]@{
        Status = 'Incomplete'; EvidenceOnly = $true; WholeFileVerified = $false
        AvailableFields = @(); Metadata = $null; Reason = 'Unsupported'
      }
    }
    $null = Update-WinGetManifest -Manifest $ManifestMixed -PackageVersion '2.0' -InstallerEntries $TaskPartialMode.CurrentState.Installer -InstallerFiles ([ordered]@{ $Url = $ZipPath }) -SignatureTask $TaskPartialMode -InstallerAnalysisMode Partial -Services @{ 'WinGet.Update.Partial' = @{ InspectPartial = $PartialStub } } -Logger (New-DumplingsTaskLogger -Context $TaskPartialMode)
    $TaskPartialMode.InstallerSignatureRecords.Count | Should -Be 0
    Should -Invoke Expand-TempArchive -ModuleName WinGetManifestUpdate -Times 0 -Exactly
  }

  It 'reports UnsupportedFormat on portable MSI and PowerShell scripts, rejects duplicate AppxSignature.p7x, preserves golden nested keys, and falls back to path on duplicate aliases' {
    # OLE Compound File (MSI) and .ps1 under -PortableOnly -> UnsupportedFormat (not ExtractionError)
    $MsiFile = Join-Path $TestDrive 'sample.msi'
    [IO.File]::WriteAllBytes($MsiFile, [byte[]]@(0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0, 0, 0, 0))
    $ObsMsi = Get-InstallerSignatureObservation -Path $MsiFile -PortableOnly
    $ObsMsi.Presence | Should -BeExactly 'Unknown'
    $ObsMsi.VerificationStatus | Should -BeExactly 'UnsupportedFormat'

    $Ps1File = Join-Path $TestDrive 'sample.ps1'
    Set-Content -LiteralPath $Ps1File -Value 'Write-Output "hi"'
    $ObsPs1 = Get-InstallerSignatureObservation -Path $Ps1File -PortableOnly
    $ObsPs1.Presence | Should -BeExactly 'Unknown'
    $ObsPs1.VerificationStatus | Should -BeExactly 'UnsupportedFormat'

    # AppX bundle with duplicate AppxSignature.p7x -> inconclusive ExtractionError
    $DupSigBundle = Join-Path $TestDrive 'dup-sig.msixbundle'
    $Zip = [IO.Compression.ZipFile]::Open($DupSigBundle, [IO.Compression.ZipArchiveMode]::Create)
    try {
      foreach ($Pair in @(
          @('AppxMetadata/AppxBundleManifest.xml', '<Bundle />'),
          @('[Content_Types].xml', '<Types />'),
          @('AppxBlockMap.xml', '<BlockMap />'),
          @('AppxSignature.p7x', 'PKCX1111'),
          @('AppxSignature.p7x', 'PKCX2222')
        )) {
        $e = $Zip.CreateEntry($Pair[0]); $s = $e.Open()
        try { $b = [Text.Encoding]::UTF8.GetBytes($Pair[1]); $s.Write($b, 0, $b.Length) } finally { $s.Dispose() }
      }
    } finally { $Zip.Dispose() }
    $ObsDup = Get-InstallerSignatureObservation -Path $DupSigBundle -PortableOnly
    $ObsDup.Presence | Should -BeExactly 'Unknown'
    $ObsDup.VerificationStatus | Should -BeExactly 'ExtractionError'

    # Duplicate PortableCommandAlias falls back deterministically to path: identity
    $Dups = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $null = $Dups.Add('tool')
    (Resolve-InstallerSignatureNestedIdentity -NestedFile ([ordered]@{ RelativeFilePath = 'a\tool.exe'; PortableCommandAlias = 'tool' }) -DuplicateAliases $Dups) | Should -BeExactly 'path:a/tool.exe'
    (Resolve-InstallerSignatureNestedIdentity -NestedFile ([ordered]@{ RelativeFilePath = 'b\tool.exe'; PortableCommandAlias = 'tool' }) -DuplicateAliases $Dups) | Should -BeExactly 'path:b/tool.exe'

    # Golden previously persisted single non-portable Nested key stability check
    $GoldenInstaller = [ordered]@{ Architecture = 'x64'; InstallerType = 'zip'; NestedInstallerType = 'msi'; Scope = 'machine' }
    $ExpectedGolden = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('{"Role":"Nested","InstallerLocale":"","Architecture":"x64","InstallerType":"zip","NestedInstallerType":"msi","Scope":"machine"}')))
    (Get-InstallerSignatureVariantKey -Installer $GoldenInstaller -Role Nested) | Should -BeExactly $ExpectedGolden
  }

  It 'persists and compares signer history across runs for dictionary-backed tasks (Hashtable and generic Dictionary)' {
    $DictTaskDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DictTaskDir -ItemType Directory -Force
    $Bin1 = Join-Path $TestDrive 'dict-signer-v1.exe'
    $Bin2 = Join-Path $TestDrive 'dict-signer-v2.exe'
    [IO.File]::WriteAllText($Bin1, 'signed-v1')
    [IO.File]::WriteAllText($Bin2, 'signed-v2')

    $Url1 = 'https://example.invalid/dict-v1.exe'
    $Url2 = 'https://example.invalid/dict-v2.exe'
    $Obs1 = [ordered]@{ ObservedAt = '2026-12-16T00:00:00Z'; Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; Subject = 'CN=Contoso V1'; Issuer = 'CN=Root'; CertificateSha256 = ('1' * 64) }
    $Obs2 = [ordered]@{ ObservedAt = '2026-12-16T01:00:00Z'; Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'; Subject = 'CN=Contoso V2'; Issuer = 'CN=Root'; CertificateSha256 = ('2' * 64) }
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      param($Path)
      if ($Path -eq $Bin1) { $Obs1 } else { $Obs2 }
    }

    $SavedPref = $Global:DumplingsPreference
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false }

      # Run 1: Hashtable disk-backed task (Path only, no ScriptPath) using Register-PackageTaskCachedInstallerSignature
      $Logs1 = [Collections.Generic.List[string]]::new()
      $DictTask1 = @{
        Name                       = 'Contoso.DictSigner'
        Path                       = $DictTaskDir
        TaskData                   = $null
        CurrentState               = @{ Version = '1.0'; Installer = @(@{ Architecture = 'x64'; InstallerType = 'inno'; InstallerUrl = $Url1 }) }
        InstallerFiles             = @{ $Url1 = $Bin1 }
        InstallerFileEvidence      = @{}
        InstallerSignatureRecords  = [ordered]@{}
        InstallerSignatureFiles    = @{}
        InstallerSignatureSources  = @{}
        InstallerSignatureBaseline = $null
        Logs                       = $Logs1
      }
      Register-PackageTaskCachedInstallerSignature -Task $DictTask1 -Logger { param($m, $l) $Logs1.Add("$l`: $m") }.GetNewClosure()
      $DataPath = Join-Path $DictTaskDir 'Data.yaml'
      [IO.File]::Exists($DataPath) | Should -BeTrue
      $SavedData1 = Get-Content -LiteralPath $DataPath -Raw | ConvertFrom-Yaml -Ordered
      $SavedData1.Contains('InstallerSignatures') | Should -BeTrue
      $SavedData1['InstallerSignatures']['Variants'].Count | Should -Be 1

      # Run 2: Generic Dictionary[string, object] task reloads saved baseline and detects signer change
      $Logs2 = [Collections.Generic.List[string]]::new()
      $DictTask2 = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $DictTask2['Name'] = 'Contoso.DictSigner'
      $DictTask2['Path'] = $DictTaskDir
      $DictTask2['TaskData'] = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $DictTask2['CurrentState'] = @{ Version = '2.0'; Installer = @(@{ Architecture = 'x64'; InstallerType = 'inno'; InstallerUrl = $Url2 }) }
      $DictTask2['InstallerFiles'] = @{ $Url2 = $Bin2 }
      $DictTask2['InstallerFileEvidence'] = @{}
      $DictTask2['InstallerSignatureRecords'] = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $DictTask2['InstallerSignatureFiles'] = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $DictTask2['InstallerSignatureSources'] = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $DictTask2['InstallerSignatureBaseline'] = $SavedData1['InstallerSignatures']
      $DictTask2['Logs'] = $Logs2

      Register-PackageTaskCachedInstallerSignature -Task $DictTask2 -Logger { param($m, $l) $Logs2.Add("$l`: $m") }.GetNewClosure()
      ($Logs2 -join "`n") | Should -Match "Warning:.*signer changed from Signed 'CN=Contoso V1'"
      $SavedData2 = Get-Content -LiteralPath $DataPath -Raw | ConvertFrom-Yaml -Ordered
      $FirstVariant = @($SavedData2['InstallerSignatures']['Variants'].Values)[0]
      $FirstVariant['Baseline']['CertificateSha256'] | Should -BeExactly ('2' * 64)

      # Ambiguous generic Dictionary signer removal must emit zero pipeline output (no leaked Boolean from Dictionary.Remove).
      $AmbOut = @(Register-PackageTaskInstallerSignature -Task $DictTask2 -Installer @{ Architecture = 'x64'; InstallerType = 'inno'; InstallerUrl = 'https://example.invalid/dict-v2-alt.exe' } -Path $Bin1 -Logger { param($m, $l) $Logs2.Add("$l`: $m") }.GetNewClosure())
      $AmbOut.Count | Should -Be 0
    } finally {
      $Global:DumplingsPreference = $SavedPref
    }
  }

  It 'compacts identical Observation==Baseline and Unsigned records on persistence while preserving inconclusive observations and partial-run history' {
    $SavedPref = $Global:DumplingsPreference
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false }
      $Dir = Join-Path $TestDrive ("sig-compact-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir -ItemType Directory -Force
      $SignedBin = Join-Path $Dir 'signed.exe'
      $UnsignedBin = Join-Path $Dir 'unsigned.exe'
      $InconclusiveBin = Join-Path $Dir 'inconclusive.exe'
      [IO.File]::WriteAllBytes($SignedBin, [byte[]]@(1, 2, 3, 4))
      [IO.File]::WriteAllBytes($UnsignedBin, [byte[]]@(5, 6, 7, 8))
      [IO.File]::WriteAllBytes($InconclusiveBin, [byte[]]@(9, 10, 11, 12))

      $SignedObs = [ordered]@{
        ObservedAt = '2026-12-19T00:00:00Z'; Presence = 'Signed'; VerificationStatus = 'Valid'; SignatureType = 'Authenticode'
        CertificateSha256 = ('A' * 64); Subject = 'CN=Example Corp'; Issuer = 'CN=Example CA'
      }
      $UnsignedObs = [ordered]@{
        ObservedAt = '2026-12-19T00:00:01Z'; Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None'
      }
      $UnknownObs = [ordered]@{
        ObservedAt = '2026-12-19T00:00:02Z'; Presence = 'Signed'; VerificationStatus = 'UnknownError'; SignatureType = 'Authenticode'
        CertificateSha256 = ('B' * 64); Subject = 'CN=Temp Error'; Issuer = 'CN=Example CA'
      }
      $Script:CompactObsMap = @{
        $SignedBin       = $SignedObs
        $UnsignedBin     = $UnsignedObs
        $InconclusiveBin = $UnknownObs
      }
      Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
        param($Path)
        return Copy-Object $Script:CompactObsMap[$Path]
      }

      $Task1 = [ordered]@{
        Name = 'Contoso.CompactSig'; Path = $Dir; TaskData = $null
        CurrentState = @{ Version = '1.0'; Installer = @() }; InstallerFiles = @{}; InstallerFileEvidence = @{}
        InstallerSignatureRecords = [ordered]@{}; InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}
        InstallerSignatureBaseline = $null
      }
      $Logs1 = [Collections.Generic.List[string]]::new()
      $LogCb = { param($m, $l) $Logs1.Add("$l`: $m") }.GetNewClosure()
      Register-PackageTaskInstallerSignature -Task $Task1 -Installer @{ Architecture = 'x64'; InstallerType = 'inno'; InstallerUrl = 'https://example.invalid/s.exe' } -Path $SignedBin -Logger $LogCb
      Register-PackageTaskInstallerSignature -Task $Task1 -Installer @{ Architecture = 'arm64'; InstallerType = 'portable'; InstallerUrl = 'https://example.invalid/u.exe' } -Path $UnsignedBin -Logger $LogCb
      Register-PackageTaskInstallerSignature -Task $Task1 -Installer @{ Architecture = 'x86'; InstallerType = 'exe'; InstallerUrl = 'https://example.invalid/i.exe' } -Path $InconclusiveBin -Logger $LogCb

      $DataPath = Join-Path $Dir 'Data.yaml'
      $Saved1 = Get-Content -LiteralPath $DataPath -Raw | ConvertFrom-Yaml -Ordered
      $Variants1 = $Saved1['InstallerSignatures']['Variants']
      $Variants1.Count | Should -Be 3

      $SignedKey = Get-InstallerSignatureVariantKey -Installer @{ Architecture = 'x64'; InstallerType = 'inno' }
      $UnsignedKey = Get-InstallerSignatureVariantKey -Installer @{ Architecture = 'arm64'; InstallerType = 'portable' }
      $IncKey = Get-InstallerSignatureVariantKey -Installer @{ Architecture = 'x86'; InstallerType = 'exe' }

      # Valid signed identical Observation==Baseline -> Baseline only
      $Variants1[$SignedKey].Contains('Observation') | Should -BeFalse
      $Variants1[$SignedKey]['Baseline']['CertificateSha256'] | Should -BeExactly ('A' * 64)

      # Normal Unsigned identical Observation==Baseline -> compact Baseline only (no VerificationStatus/SignatureType)
      $Variants1[$UnsignedKey].Contains('Observation') | Should -BeFalse
      $Variants1[$UnsignedKey]['Baseline']['Presence'] | Should -BeExactly 'Unsigned'
      $Variants1[$UnsignedKey]['Baseline'].Contains('VerificationStatus') | Should -BeFalse
      $Variants1[$UnsignedKey]['Baseline'].Contains('SignatureType') | Should -BeFalse

      # Inconclusive without prior baseline -> preserves Observation and null Baseline
      $Variants1[$IncKey].Contains('Observation') | Should -BeTrue
      $Variants1[$IncKey]['Observation']['VerificationStatus'] | Should -BeExactly 'UnknownError'
      $Variants1[$IncKey]['Baseline'] | Should -BeNullOrEmpty

      # Run 2 (partial run: observe ONLY unsigned variant again + inconclusive on signed variant) ->
      # 1) Re-observing Unsigned against compact baseline emits NO false signer-changed warning!
      # 2) Inconclusive on previously valid Signed preserves BOTH Observation (UnknownError) and Baseline (Valid A*64)!
      # 3) Unobserved variant ($IncKey) survives partial run intact!
      $Logs2 = [Collections.Generic.List[string]]::new()
      $LogCb2 = { param($m, $l) $Logs2.Add("$l`: $m") }.GetNewClosure()
      $Script:CompactObsMap[$SignedBin] = $UnknownObs
      $Task2 = [ordered]@{
        Name = 'Contoso.CompactSig'; Path = $Dir; TaskData = $null
        CurrentState = @{ Version = '1.1'; Installer = @() }; InstallerFiles = @{}; InstallerFileEvidence = @{}
        InstallerSignatureRecords = [ordered]@{}; InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}
        InstallerSignatureBaseline = $Saved1['InstallerSignatures']
      }
      Register-PackageTaskInstallerSignature -Task $Task2 -Installer @{ Architecture = 'arm64'; InstallerType = 'portable'; InstallerUrl = 'https://example.invalid/u2.exe' } -Path $UnsignedBin -Logger $LogCb2
      ($Logs2 -join "`n") | Should -Not -Match 'signer changed'
      Register-PackageTaskInstallerSignature -Task $Task2 -Installer @{ Architecture = 'x64'; InstallerType = 'inno'; InstallerUrl = 'https://example.invalid/s2.exe' } -Path $SignedBin -Logger $LogCb2

      $Saved2 = Get-Content -LiteralPath $DataPath -Raw | ConvertFrom-Yaml -Ordered
      $Variants2 = $Saved2['InstallerSignatures']['Variants']
      $Variants2.Count | Should -Be 3
      $Variants2[$UnsignedKey].Contains('Observation') | Should -BeFalse
      $Variants2[$SignedKey].Contains('Observation') | Should -BeTrue
      $Variants2[$SignedKey]['Observation']['VerificationStatus'] | Should -BeExactly 'UnknownError'
      $Variants2[$SignedKey]['Baseline']['CertificateSha256'] | Should -BeExactly ('A' * 64)
      $Variants2.Contains($IncKey) | Should -BeTrue
    } finally {
      $Global:DumplingsPreference = $SavedPref
    }
  }
}
