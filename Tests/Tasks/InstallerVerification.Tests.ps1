# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares setup variables across test blocks.')]
param()

Describe 'Installer checksum and detached signature verification' -Tag Unit, Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package

    function New-EphemeralGpgFixture {
      param ([Parameter(Mandatory)][string]$RootDir)

      $GpgExe = (Get-Command -Name 'gpg' -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
      $GpgConfExe = (Get-Command -Name 'gpgconf' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)?.Source
      $HomeDir = Join-Path $RootDir ('gpg-home-' + [guid]::NewGuid().ToString('N'))
      New-Item -ItemType Directory -Path $HomeDir -Force | Out-Null

      $InvokeGpg = {
        param ([string[]]$GpgArgs)
        $Psi = [Diagnostics.ProcessStartInfo]::new()
        $Psi.FileName = $GpgExe
        $Psi.UseShellExecute = $false
        $Psi.RedirectStandardOutput = $true
        $Psi.RedirectStandardError = $true
        $Psi.RedirectStandardInput = $true
        $Psi.CreateNoWindow = $true
        foreach ($a in @('--homedir', $HomeDir, '--batch', '--no-tty', '--yes') + $GpgArgs) { $null = $Psi.ArgumentList.Add($a) }
        $Proc = [Diagnostics.Process]::new()
        $Proc.StartInfo = $Psi
        try {
          $null = $Proc.Start()
          $Proc.StandardInput.Close()
          $Out = $Proc.StandardOutput.ReadToEndAsync()
          $Err = $Proc.StandardError.ReadToEndAsync()
          if (-not $Proc.WaitForExit(30000)) { try { $Proc.Kill($true) } catch {}; throw 'gpg fixture command timed out' }
          [pscustomobject]@{ ExitCode = $Proc.ExitCode; Stdout = $Out.GetAwaiter().GetResult(); Stderr = $Err.GetAwaiter().GetResult() }
        } finally { $Proc.Dispose() }
      }

      # Primary key #1 (cert only, no expiry), then add signing subkeys with explicit expirations
      $r = & $InvokeGpg @('--passphrase', '', '--quick-generate-key', 'Dumplings Primary Signer <signer1@example.invalid>', 'ed25519', 'cert', 'never')
      if ($r.ExitCode -ne 0) { throw "gpg quick-generate-key 1 failed: $($r.Stderr)" }

      $list1 = & $InvokeGpg @('--with-colons', '--with-fingerprint', '--list-secret-keys', 'signer1@example.invalid')
      $Primary1 = $null
      foreach ($l in ($list1.Stdout -split '\r\n|\n')) {
        $f = $l.Split(':')
        if ($f[0] -ceq 'fpr' -and $f.Length -gt 9) { $Primary1 = $f[9].ToUpperInvariant(); break }
      }

      # Subkey 1 (10d), Sibling subkey (30d), and short-lived sibling subkey (1s -> expires immediately!)
      $r = & $InvokeGpg @('--passphrase', '', '--quick-add-key', $Primary1, 'ed25519', 'sign', '10d')
      if ($r.ExitCode -ne 0) { throw "gpg quick-add-key sub1 failed: $($r.Stderr)" }
      $r = & $InvokeGpg @('--passphrase', '', '--quick-add-key', $Primary1, 'ed25519', 'sign', '30d')
      if ($r.ExitCode -ne 0) { throw "gpg quick-add-key sibling failed: $($r.Stderr)" }
      $r = & $InvokeGpg @('--passphrase', '', '--quick-add-key', $Primary1, 'ed25519', 'sign', 'seconds=1')
      if ($r.ExitCode -ne 0) { throw "gpg quick-add-key short-lived sibling failed: $($r.Stderr)" }

      $list1b = & $InvokeGpg @('--with-colons', '--with-fingerprint', '--list-secret-keys', 'signer1@example.invalid')
      $Subkeys1 = [Collections.Generic.List[string]]::new()
      $Kind = ''
      foreach ($l in ($list1b.Stdout -split '\r\n|\n')) {
        $f = $l.Split(':')
        if ($f[0] -cin 'sec', 'ssb') { $Kind = $f[0] }
        elseif ($f[0] -ceq 'fpr' -and $f.Length -gt 9 -and $Kind -ceq 'ssb') {
          $Subkeys1.Add($f[9].ToUpperInvariant())
        }
      }
      $Sub1 = $Subkeys1[0]
      $SiblingSub = $Subkeys1[1]
      $ExpiredSiblingSub = $Subkeys1[2]

      # Primary key #2 (unrelated signer in the same keyring)
      $r = & $InvokeGpg @('--passphrase', '', '--quick-generate-key', 'Dumplings Unrelated Signer <signer2@example.invalid>', 'ed25519', 'cert,sign', 'never')
      if ($r.ExitCode -ne 0) { throw "gpg quick-generate-key 2 failed: $($r.Stderr)" }

      $list2 = & $InvokeGpg @('--with-colons', '--with-fingerprint', '--list-secret-keys', 'signer2@example.invalid')
      $Primary2 = $null
      foreach ($l in ($list2.Stdout -split '\r\n|\n')) {
        $f = $l.Split(':')
        if ($f[0] -ceq 'fpr' -and $f.Length -gt 9) { $Primary2 = $f[9].ToUpperInvariant(); break }
      }

      # Primary key #3 (will be revoked)
      $r = & $InvokeGpg @('--passphrase', '', '--quick-generate-key', 'Dumplings Revoked Signer <revoked@example.invalid>', 'ed25519', 'cert,sign', 'never')
      if ($r.ExitCode -ne 0) { throw "gpg quick-generate-key 3 failed: $($r.Stderr)" }
      $list3 = & $InvokeGpg @('--with-colons', '--with-fingerprint', '--list-secret-keys', 'revoked@example.invalid')
      $Primary3 = $null
      foreach ($l in ($list3.Stdout -split '\r\n|\n')) {
        $f = $l.Split(':')
        if ($f[0] -ceq 'fpr' -and $f.Length -gt 9) { $Primary3 = $f[9].ToUpperInvariant(); break }
      }

      # Sign a payload with Primary3 BEFORE revoking it
      $Payload = Join-Path $HomeDir 'payload.bin'
      [IO.File]::WriteAllBytes($Payload, [Text.Encoding]::UTF8.GetBytes("installer-binary-content-v1`n"))
      $RevokedSig = Join-Path $HomeDir 'revoked.sig'
      $r = & $InvokeGpg @('--local-user', "${Primary3}!", '--digest-algo', 'SHA256', '--detach-sign', '--output', $RevokedSig, $Payload)
      if ($r.ExitCode -ne 0) { throw "gpg sign revoked failed: $($r.Stderr)" }

      # Generate revocation cert and import it so the exported keyring carries a known revocation
      $RevCert = Join-Path $HomeDir 'revoke3.asc'
      $PsiRev = [Diagnostics.ProcessStartInfo]::new()
      $PsiRev.FileName = $GpgExe
      $PsiRev.UseShellExecute = $false
      $PsiRev.RedirectStandardInput = $true
      $PsiRev.RedirectStandardOutput = $true
      $PsiRev.RedirectStandardError = $true
      $PsiRev.CreateNoWindow = $true
      foreach ($a in @('--homedir', $HomeDir, '--no-tty', '--yes', '--command-fd', '0', '--status-fd', '2', '--output', $RevCert, '--gen-revoke', $Primary3)) { $null = $PsiRev.ArgumentList.Add($a) }
      $PRev = [Diagnostics.Process]::new(); $PRev.StartInfo = $PsiRev
      try {
        $null = $PRev.Start()
        $PRev.StandardInput.Write("y`n1`ncompromised test key`n`ny`n")
        $PRev.StandardInput.Close()
        $null = $PRev.StandardOutput.ReadToEnd()
        $RevErr = $PRev.StandardError.ReadToEnd()
        $null = $PRev.WaitForExit(15000)
        if ($PRev.ExitCode -ne 0) { throw "gpg gen-revoke failed: $RevErr" }
      } finally { $PRev.Dispose() }
      $r = & $InvokeGpg @('--import', $RevCert)
      if ($r.ExitCode -ne 0) { throw "gpg import revocation failed: $($r.Stderr)" }

      # Export combined armored keyring containing Primary1 (with subkeys), Primary2, and revoked Primary3
      $KeyringAsc = Join-Path $HomeDir 'keyring.asc'
      $r = & $InvokeGpg @('--armor', '--export', '--output', $KeyringAsc)
      if ($r.ExitCode -ne 0) { throw "gpg export failed: $($r.Stderr)" }

      # Wait briefly so ExpiredSiblingSub (1s lifetime) is definitely expired
      Start-Sleep -Seconds 2

      # Produce detached binary sig (Sub1), armored sig (Sub1), sibling sig (SiblingSub), unrelated sig (Primary2), canonical-text sig (--textmode)
      $DetachedBin = Join-Path $HomeDir 'payload.bin.sig'
      $DetachedAsc = Join-Path $HomeDir 'payload.bin.asc'
      $SiblingSig = Join-Path $HomeDir 'sibling.sig'
      $UnrelatedSig = Join-Path $HomeDir 'unrelated.sig'
      $TextModeSig = Join-Path $HomeDir 'textmode.asc'
      $WeakSha1Sig = Join-Path $HomeDir 'weak-sha1.sig'

      $null = & $InvokeGpg @('--local-user', "${Sub1}!", '--digest-algo', 'SHA256', '--detach-sign', '--output', $DetachedBin, $Payload)
      $null = & $InvokeGpg @('--local-user', "${Sub1}!", '--digest-algo', 'SHA512', '--armor', '--detach-sign', '--output', $DetachedAsc, $Payload)
      $null = & $InvokeGpg @('--local-user', "${SiblingSub}!", '--digest-algo', 'SHA256', '--detach-sign', '--output', $SiblingSig, $Payload)
      $null = & $InvokeGpg @('--local-user', "${Primary2}!", '--digest-algo', 'SHA256', '--detach-sign', '--output', $UnrelatedSig, $Payload)
      $null = & $InvokeGpg @('--local-user', "${Sub1}!", '--digest-algo', 'SHA256', '--armor', '--textmode', '--detach-sign', '--output', $TextModeSig, $Payload)
      $null = & $InvokeGpg @('--local-user', "${Sub1}!", '--digest-algo', 'SHA1', '--detach-sign', '--output', $WeakSha1Sig, $Payload)

      # Clearsigned SHA256SUMS.asc with dash-escaped comment & CRLF
      $PayloadSha = (Get-FileHash -LiteralPath $Payload -Algorithm SHA256).Hash.ToLowerInvariant()
      $SumsRaw = Join-Path $HomeDir 'SHA256SUMS.raw'
      [IO.File]::WriteAllText($SumsRaw, "# - dash comment`r`n${PayloadSha}  app-1.0.0.exe`r`n", [Text.UTF8Encoding]::new($false))
      $ClearSums = Join-Path $HomeDir 'SHA256SUMS.asc'
      $r = & $InvokeGpg @('--local-user', "${Sub1}!", '--digest-algo', 'SHA256', '--clearsign', '--output', $ClearSums, $SumsRaw)
      if ($r.ExitCode -ne 0) { throw "gpg clearsign failed: $($r.Stderr)" }

      return [pscustomobject]@{
        HomeDir           = $HomeDir
        GpgConfExe        = $GpgConfExe
        KeyringAsc        = $KeyringAsc
        KeyringBytes      = [IO.File]::ReadAllBytes($KeyringAsc)
        Primary1          = $Primary1
        Sub1              = $Sub1
        SiblingSub        = $SiblingSub
        ExpiredSiblingSub = $ExpiredSiblingSub
        Primary2          = $Primary2
        Primary3          = $Primary3
        Payload           = $Payload
        PayloadSha        = $PayloadSha.ToUpperInvariant()
        DetachedBin       = $DetachedBin
        DetachedAsc       = $DetachedAsc
        SiblingSig        = $SiblingSig
        UnrelatedSig      = $UnrelatedSig
        RevokedSig        = $RevokedSig
        TextModeSig       = $TextModeSig
        WeakSha1Sig       = $WeakSha1Sig
        ClearSums         = $ClearSums
      }
    }

    function New-MinisignTestVector {
      param (
        [Parameter(Mandatory)][byte[]]$PayloadBytes,
        [string]$TrustedComment = 'timestamp:1700000000	file:app-2.0.0.exe',
        [switch]$LegacyEd,
        [switch]$TauriWrapped
      )
      $BcPath = Resolve-DumplingsNuGetAssembly -Name 'BouncyCastle.Cryptography.dll'
      if (-not ([Management.Automation.PSTypeName]'Org.BouncyCastle.Math.EC.Rfc8032.Ed25519').Type) {
        $null = [Reflection.Assembly]::LoadFrom($BcPath)
      }
      $Priv = [byte[]]::new(32)
      [Security.Cryptography.RandomNumberGenerator]::Fill($Priv)
      $Pub = [byte[]]::new(32)
      [Org.BouncyCastle.Math.EC.Rfc8032.Ed25519]::GeneratePublicKey($Priv, 0, $Pub, 0)
      $KeyId = [byte[]]::new(8)
      [Security.Cryptography.RandomNumberGenerator]::Fill($KeyId)

      $PubRaw = [byte[]]::new(42)
      $PubRaw[0] = [byte][char]'E'; $PubRaw[1] = [byte][char]'d'
      [Buffer]::BlockCopy($KeyId, 0, $PubRaw, 2, 8)
      [Buffer]::BlockCopy($Pub, 0, $PubRaw, 10, 32)
      $PubB64 = [Convert]::ToBase64String($PubRaw)
      $PubDoc = "untrusted comment: minisign public key`n${PubB64}`n"

      $Message = if ($LegacyEd) {
        $PayloadBytes
      } else {
        $Digest = [Org.BouncyCastle.Crypto.Digests.Blake2bDigest]::new(512)
        $Digest.BlockUpdate($PayloadBytes, 0, $PayloadBytes.Length)
        $HashOut = [byte[]]::new(64)
        $null = $Digest.DoFinal($HashOut, 0)
        $HashOut
      }
      $FileSig = [byte[]]::new(64)
      [Org.BouncyCastle.Math.EC.Rfc8032.Ed25519]::Sign($Priv, 0, $Message, 0, $Message.Length, $FileSig, 0)

      $SigRaw = [byte[]]::new(74)
      $SigRaw[0] = [byte][char]'E'; $SigRaw[1] = $LegacyEd ? [byte][char]'d' : [byte][char]'D'
      [Buffer]::BlockCopy($KeyId, 0, $SigRaw, 2, 8)
      [Buffer]::BlockCopy($FileSig, 0, $SigRaw, 10, 64)

      $TcBytes = [Text.Encoding]::UTF8.GetBytes($TrustedComment)
      $GlobalMsg = [byte[]]::new(64 + $TcBytes.Length)
      [Buffer]::BlockCopy($FileSig, 0, $GlobalMsg, 0, 64)
      [Buffer]::BlockCopy($TcBytes, 0, $GlobalMsg, 64, $TcBytes.Length)
      $GlobalSig = [byte[]]::new(64)
      [Org.BouncyCastle.Math.EC.Rfc8032.Ed25519]::Sign($Priv, 0, $GlobalMsg, 0, $GlobalMsg.Length, $GlobalSig, 0)

      $SigDoc = "untrusted comment: signature from minisign secret key`n$([Convert]::ToBase64String($SigRaw))`ntrusted comment: ${TrustedComment}`n$([Convert]::ToBase64String($GlobalSig))`n"
      if ($TauriWrapped) {
        return [pscustomobject]@{
          PublicKey     = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($PubDoc))
          SignatureText = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($SigDoc))
          KeyIdHex      = [Convert]::ToHexString($KeyId)
        }
      }
      return [pscustomobject]@{
        PublicKey     = $PubB64
        PublicKeyDoc  = $PubDoc
        SignatureText = $SigDoc
        KeyIdHex      = [Convert]::ToHexString($KeyId)
      }
    }

    $Script:GpgFixture = New-EphemeralGpgFixture -RootDir $TestDrive
  }

  AfterAll {
    if ($Script:GpgFixture -and $Script:GpgFixture.GpgConfExe) {
      try { & $Script:GpgFixture.GpgConfExe --homedir $Script:GpgFixture.HomeDir --kill all 2>$null } catch {}
    }
  }

  Context 'Checksum parsing and streaming verification' {
    It 'parses GNU, BSD, prefixed, SRI, explicit Base64, and bare formats' {
      $Sha256 = 'A' * 64
      $Sha512 = 'B' * 128
      $RawBytes512 = [Convert]::FromHexString($Sha512)
      $B64512 = [Convert]::ToBase64String($RawBytes512)

      (ConvertFrom-ChecksumText -Text "${Sha256}  ./dist/app-x64.exe" -FileName 'app-x64.exe').Hash | Should -BeExactly $Sha256
      (ConvertFrom-ChecksumText -Text "${Sha256} *app-x64.exe" -FileName 'app-x64.exe').Hash | Should -BeExactly $Sha256
      (ConvertFrom-ChecksumText -Text "SHA512 (app-x64.exe) = ${Sha512}" -FileName 'app-x64.exe').Hash | Should -BeExactly $Sha512
      (ConvertFrom-ChecksumText -Text "sha256:${Sha256}").Hash | Should -BeExactly $Sha256
      (ConvertFrom-ChecksumText -Text "sha512-${B64512}").Hash | Should -BeExactly $Sha512
      (ConvertFrom-ChecksumText -Text $B64512 -Algorithm SHA512 -ChecksumFormat Base64).Hash | Should -BeExactly $Sha512
      (ConvertFrom-ChecksumText -Text "  $Sha256  ").Hash | Should -BeExactly $Sha256
    }

    It 'enforces exact relative-path lookup without basename fallback and rejects ambiguous or unverified clearsigned input' {
      $H1 = '1' * 64
      $H2 = '2' * 64
      $Table = "${H1}  win-x64/setup.exe`n${H2}  win-arm64/setup.exe`n"

      (ConvertFrom-ChecksumText -Text $Table -FileName 'win-x64/setup.exe').Hash | Should -BeExactly $H1
      # Explicit relative paths must match with true Unicode ordinal equality (no case or NFC/NFD folding)!
      { ConvertFrom-ChecksumText -Text $Table -FileName 'win-X64/setup.exe' } | Should -Throw '*No checksum entry matched*'
      $NfcTable = "${H1}  caf`u{00E9}/setup.exe`n"
      (ConvertFrom-ChecksumText -Text $NfcTable -FileName "caf`u{00E9}/setup.exe").Hash | Should -BeExactly $H1
      { ConvertFrom-ChecksumText -Text $NfcTable -FileName "cafe`u{0301}/setup.exe" } | Should -Throw '*No checksum entry matched*'
      { ConvertFrom-ChecksumText -Text $Table -FileName 'other/setup.exe' } | Should -Throw '*No checksum entry matched*'
      { ConvertFrom-ChecksumText -Text $Table -FileName 'setup.exe' } | Should -Throw '*Ambiguous*'
      # ExpectedHash + RequireFilenameMatch rejected eagerly
      { New-InstallerVerificationSpec -InstallerUrl 'https://example.test/setup.exe' -RawSpec @{ ExpectedHash = $H1; RequireFilenameMatch = $true } -ResolvedConfig $null } | Should -Throw '*cannot be combined with RequireFilenameMatch*'
      { ConvertFrom-ChecksumText -Text "-----BEGIN PGP SIGNED MESSAGE-----`nHash: SHA256`n`n${H1}  setup.exe`n-----BEGIN PGP SIGNATURE-----`n-----END PGP SIGNATURE-----" } | Should -Throw '*unverified OpenPGP clearsigned*'
      { Get-InstallerVerificationFileNameFromUrl -InstallerUrl 'https://example.test/releases/foo%2Fbar.exe' } | Should -Throw '*invalid*'
      (Get-InstallerVerificationFileNameFromUrl -InstallerUrl 'https://example.test/releases/My%20App%201.0.exe') | Should -BeExactly 'My App 1.0.exe'
    }

    It 'verifies file SHA256 and SHA512 in constant time and fails closed on mismatch' {
      $File = Join-Path $TestDrive 'chk.bin'
      [IO.File]::WriteAllBytes($File, [Text.Encoding]::UTF8.GetBytes('checksum-test-bytes'))
      $Sha256 = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash
      $Sha512 = (Get-FileHash -LiteralPath $File -Algorithm SHA512).Hash

      (Test-InstallerChecksum -Path $File -Algorithm SHA256 -ExpectedHash $Sha256).Verified | Should -BeTrue
      (Test-InstallerChecksum -Path $File -Algorithm SHA512 -ExpectedHash $Sha512).Verified | Should -BeTrue
      { Test-InstallerChecksum -Path $File -Algorithm SHA256 -ExpectedHash ('0' * 64) } | Should -Throw '*mismatch*'
    }
  }

  Context 'OpenPGP v4 verification via isolated gpg' {
    It 'accepts valid signing subkey via PrimaryFingerprints even with an expired unused sibling subkey' {
      $Root = @{
        Scheme              = 'OpenPGP'
        PublicKey           = [IO.File]::ReadAllText($Script:GpgFixture.KeyringAsc)
        PrimaryFingerprints = @($Script:GpgFixture.Primary1)
      }
      $Res = Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot $Root -SignaturePath $Script:GpgFixture.DetachedBin
      $Res.Verified | Should -BeTrue
      $Res.PrimaryFingerprint | Should -BeExactly $Script:GpgFixture.Primary1
      $Res.SignerFingerprint | Should -BeExactly $Script:GpgFixture.Sub1
      $Res.SignatureClass | Should -BeExactly '00'
      $Res.ExpiresAtUtc | Should -Not -BeNullOrEmpty

      # Advancing clock past actual signing subkey expiry (10d) fails closed!
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot $Root -SignaturePath $Script:GpgFixture.DetachedBin -NowUtc ([DateTimeOffset]::UtcNow.AddDays(15)) } | Should -Throw '*expired*'

      # Expiry-driven tracking FastMatch test: FastMatch hits before subkey expiry, then invalidates and fails closed after 15d!
      $TrackDir = Join-Path $TestDrive ('gpg-fastmatch-' + [guid]::NewGuid().ToString('N'))
      New-Item -ItemType Directory -Path $TrackDir -Force | Out-Null
      [IO.File]::WriteAllText((Join-Path $TrackDir 'Script.ps1'), 'param($Context)')
      $SigBytes = [IO.File]::ReadAllBytes($Script:GpgFixture.DetachedBin)
      $PayloadBytes = [IO.File]::ReadAllBytes($Script:GpgFixture.Payload)
      $DlHits = [ref]0
      $TrackUrl = 'https://example.test/gpg-tracked.bin'
      $TrackTask = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.GpgTrack'
        Path     = $TrackDir
        Services = @{ 'Network.InstallerTracking.SidecarFetcher' = @{ Fetch = { param($u, $h, $m) , $SigBytes }.GetNewClosure() } }
        Config   = [ordered]@{
          InstallerVerification = [ordered]@{
            Required   = $true
            TrustRoots = [ordered]@{
              release = [ordered]@{
                Scheme              = 'OpenPGP'
                PublicKey           = [IO.File]::ReadAllText($Script:GpgFixture.KeyringAsc)
                PrimaryFingerprints = @($Script:GpgFixture.Primary1)
              }
            }
          }
        }
      }
      try {
        $TrackOpts = @{
          Validator      = 'Value'; ValidatorValue = 'v1'; RequestKey = 'gpg-exp'
          Download       = { param($u, $dest) $DlHits.Value++; [IO.File]::WriteAllBytes($dest, $PayloadBytes); @{ Path = $dest; OwnsFile = $true } }.GetNewClosure()
          ReadVersion    = { param($p) '1.0.0' }
        }
        $Cand = [ordered]@{ Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $TrackUrl }); Locale = @() }
        Register-DumplingsInstallerVerification -Context $TrackTask -InstallerUrl $TrackUrl -SignatureUrl "${TrackUrl}.sig"
        $First = Get-DumplingsTaskUpdate -Context $TrackTask -CurrentState $Cand -InstallerTracking $TrackOpts
        $First.Accepted | Should -BeTrue
        $DlHits.Value | Should -Be 1
        $SavedLast = Copy-Object $First.CandidateState
        # Before expiry -> FastMatch hits (0 additional downloads)
        $Second = Get-DumplingsTaskUpdate -Context $TrackTask -CurrentState $Cand -LastState $SavedLast -InstallerTracking $TrackOpts
        $Second.Artifacts[0].Downloaded | Should -BeFalse
        $DlHits.Value | Should -Be 1
        # After signing subkey expiry (+15d) -> FastMatch invalidated, re-downloads & fails closed!
        { Get-DumplingsTaskUpdate -Context $TrackTask -CurrentState $Cand -LastState $SavedLast -InstallerTracking $TrackOpts -NowUtc ([DateTimeOffset]::UtcNow.AddDays(15)) } | Should -Throw '*expired*'
        $DlHits.Value | Should -Be 2
      } finally { $TrackTask.ArtifactOwner.Dispose() }
    }

    It 'enforces SigningKeyFingerprints strictly against sibling subkeys and rejects unrelated/revoked/textmode/trailing-garbage signatures' {
      $KeyText = [IO.File]::ReadAllText($Script:GpgFixture.KeyringAsc)
      $PinnedSub1 = @{
        Scheme                 = 'OpenPGP'
        PublicKey              = $KeyText
        SigningKeyFingerprints = @($Script:GpgFixture.Sub1)
      }
      (Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot $PinnedSub1 -SignaturePath $Script:GpgFixture.DetachedAsc).Verified | Should -BeTrue
      # Sibling subkey under the SAME primary key must be rejected when SigningKeyFingerprints pins Sub1!
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot $PinnedSub1 -SignaturePath $Script:GpgFixture.SiblingSig } | Should -Throw '*SigningKeyFingerprints*'
      # Unrelated primary key in the same keyring rejected!
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot @{ Scheme = 'OpenPGP'; PublicKey = $KeyText; PrimaryFingerprints = @($Script:GpgFixture.Primary1) } -SignaturePath $Script:GpgFixture.UnrelatedSig } | Should -Throw '*PrimaryFingerprints*'
      # Known revoked key rejected!
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot @{ Scheme = 'OpenPGP'; PublicKey = $KeyText; PrimaryFingerprints = @($Script:GpgFixture.Primary3) } -SignaturePath $Script:GpgFixture.RevokedSig } | Should -Throw '*REVKEYSIG*'
      # Canonical-text (01) signature rejected for binary installer!
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot $PinnedSub1 -SignaturePath $Script:GpgFixture.TextModeSig -OpenPgpSignatureClass Binary } | Should -Throw '*signature class*'
      # Weak SHA-1 digest algorithm rejected!
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot $PinnedSub1 -SignaturePath $Script:GpgFixture.WeakSha1Sig } | Should -Throw '*disallowed digest algorithm*'
      # Trailing garbage on binary detached signature rejected!
      $BinWithJunk = [IO.File]::ReadAllBytes($Script:GpgFixture.DetachedBin) + [byte[]]@(0x00, 0x01, 0x02)
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot $PinnedSub1 -SignatureBytes $BinWithJunk } | Should -Throw '*invalid packet header*'
      # Concatenated dual binary signatures rejected!
      $DualBin = [IO.File]::ReadAllBytes($Script:GpgFixture.DetachedBin) + [IO.File]::ReadAllBytes($Script:GpgFixture.SiblingSig)
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot @{ Scheme = 'OpenPGP'; PublicKey = $KeyText; PrimaryFingerprints = @($Script:GpgFixture.Primary1) } -SignatureBytes $DualBin } | Should -Throw '*multiple packets*'
      # Trailing garbage on armored detached signature rejected!
      $AscWithJunk = ([IO.File]::ReadAllText($Script:GpgFixture.DetachedAsc)) + "`nextra unsigned trailing text`n"
      { Test-InstallerDetachedSignature -Path $Script:GpgFixture.Payload -TrustRoot $PinnedSub1 -SignatureText $AscWithJunk } | Should -Throw '*leading or trailing*'
    }

    It 'verifies clearsigned SHA256SUMS.asc and rejects leading/trailing garbage or second blocks' {
      $KeyText = [IO.File]::ReadAllText($Script:GpgFixture.KeyringAsc)
      $Root = @{ Scheme = 'OpenPGP'; PublicKey = $KeyText; PrimaryFingerprints = @($Script:GpgFixture.Primary1) }
      $VerifiedOut = Join-Path $TestDrive ('clear-verified-' + [guid]::NewGuid().ToString('N') + '.txt')
      $Res = Test-InstallerDetachedSignature -Path $Script:GpgFixture.ClearSums -TrustRoot $Root -Clearsigned -VerifiedOutputPath $VerifiedOut -OpenPgpSignatureClass CanonicalText
      $Res.Verified | Should -BeTrue
      $Parsed = ConvertFrom-ChecksumText -Text ([IO.File]::ReadAllText($VerifiedOut)) -FileName 'app-1.0.0.exe'
      $Parsed.Hash | Should -BeExactly $Script:GpgFixture.PayloadSha

      # Leading garbage before clearsigned header rejected
      $WithLead = Join-Path $TestDrive 'lead.asc'
      [IO.File]::WriteAllText($WithLead, "unsigned header`n" + [IO.File]::ReadAllText($Script:GpgFixture.ClearSums))
      $OutLead = Join-Path $TestDrive 'lead.out'
      { Test-InstallerDetachedSignature -Path $WithLead -TrustRoot $Root -Clearsigned -VerifiedOutputPath $OutLead -OpenPgpSignatureClass CanonicalText } | Should -Throw '*leading content*'

      # Trailing garbage after clearsigned footer rejected
      $WithTrail = Join-Path $TestDrive 'trail.asc'
      [IO.File]::WriteAllText($WithTrail, [IO.File]::ReadAllText($Script:GpgFixture.ClearSums) + "`nunsigned footer`n")
      $OutTrail = Join-Path $TestDrive 'trail.out'
      { Test-InstallerDetachedSignature -Path $WithTrail -TrustRoot $Root -Clearsigned -VerifiedOutputPath $OutTrail -OpenPgpSignatureClass CanonicalText } | Should -Throw '*trailing content*'
    }
  }

  Context 'Minisign and Tauri verification via pinned BouncyCastle' {
    It 'verifies ED prehashed, Tauri base64-wrapped pubkey+sig, ExpectedVersion, and gates legacy Ed behind AllowLegacyEd' {
      $PayloadFile = Join-Path $TestDrive 'tauri-setup.exe'
      $PayloadBytes = [Text.Encoding]::UTF8.GetBytes('tauri-installer-payload-2.0.0')
      [IO.File]::WriteAllBytes($PayloadFile, $PayloadBytes)

      $VecED = New-MinisignTestVector -PayloadBytes $PayloadBytes -TrustedComment 'timestamp:1700000000	file:app-2.0.0.exe'
      $RootED = @{ Scheme = 'Minisign'; PublicKey = $VecED.PublicKey; TrustedCommentPattern = '^timestamp:\d+' }
      $ResED = Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot $RootED -SignatureText $VecED.SignatureText -ExpectedVersion '2.0.0'
      $ResED.Verified | Should -BeTrue
      $ResED.Algorithm | Should -BeExactly 'ED'
      $ResED.KeyIdHex | Should -BeExactly $VecED.KeyIdHex

      # ExpectedVersion mismatch fails closed, including prereleases (rc.1, milestone.1) and +build.1 metadata!
      { Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot $RootED -SignatureText $VecED.SignatureText -ExpectedVersion '2.0.1' } | Should -Throw '*does not bind expected version*'
      $VecPrerelease = New-MinisignTestVector -PayloadBytes $PayloadBytes -TrustedComment 'timestamp:1700000000	file:app-2.0.0-rc.1.exe'
      $RootPre = @{ Scheme = 'Minisign'; PublicKey = $VecPrerelease.PublicKey }
      { Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot $RootPre -SignatureText $VecPrerelease.SignatureText -ExpectedVersion '2.0.0' } | Should -Throw '*does not bind expected version*'
      (Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot $RootPre -SignatureText $VecPrerelease.SignatureText -ExpectedVersion '2.0.0-rc.1').Verified | Should -BeTrue
      $VecMilestone = New-MinisignTestVector -PayloadBytes $PayloadBytes -TrustedComment 'timestamp:1700000000	file:app-2.0.0-milestone.1.exe'
      { Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot @{ Scheme = 'Minisign'; PublicKey = $VecMilestone.PublicKey } -SignatureText $VecMilestone.SignatureText -ExpectedVersion '2.0.0' } | Should -Throw '*does not bind expected version*'
      $VecBuild = New-MinisignTestVector -PayloadBytes $PayloadBytes -TrustedComment 'timestamp:1700000000	file:app-2.0.0+build.1.exe'
      $RootBuild = @{ Scheme = 'Minisign'; PublicKey = $VecBuild.PublicKey }
      { Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot $RootBuild -SignatureText $VecBuild.SignatureText -ExpectedVersion '2.0.0' } | Should -Throw '*does not bind expected version*'
      (Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot $RootBuild -SignatureText $VecBuild.SignatureText -ExpectedVersion '2.0.0+build.1').Verified | Should -BeTrue
      $VecArch = New-MinisignTestVector -PayloadBytes $PayloadBytes -TrustedComment 'timestamp:1700000000	file:app-2.0.0-x64-setup.exe'
      (Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot @{ Scheme = 'Minisign'; PublicKey = $VecArch.PublicKey } -SignatureText $VecArch.SignatureText -ExpectedVersion '2.0.0').Verified | Should -BeTrue
      # Contradictory explicit version field MUST win over filename in BOTH field orders!
      $VecConflict1 = New-MinisignTestVector -PayloadBytes $PayloadBytes -TrustedComment 'version:1.0.0	file:app-2.0.0.exe'
      $VecConflict2 = New-MinisignTestVector -PayloadBytes $PayloadBytes -TrustedComment 'file:app-2.0.0.exe	version:1.0.0'
      { Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot @{ Scheme = 'Minisign'; PublicKey = $VecConflict1.PublicKey } -SignatureText $VecConflict1.SignatureText -ExpectedVersion '2.0.0' } | Should -Throw '*does not bind expected version*'
      { Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot @{ Scheme = 'Minisign'; PublicKey = $VecConflict2.PublicKey } -SignatureText $VecConflict2.SignatureText -ExpectedVersion '2.0.0' } | Should -Throw '*does not bind expected version*'

      # Tampered trusted comment fails global Ed25519 verification
      $TamperedSig = $VecED.SignatureText.Replace('app-2.0.0.exe', 'app-9.9.9.exe')
      { Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot $RootED -SignatureText $TamperedSig } | Should -Throw '*global Ed25519*'

      # Tauri format (base64-encoded 2-line pubkey AND base64-encoded 4-line sig)
      $VecTauri = New-MinisignTestVector -PayloadBytes $PayloadBytes -TrustedComment 'timestamp:1700000000	file:app-2.0.0.exe' -TauriWrapped
      $RootTauri = @{ Scheme = 'Minisign'; PublicKey = $VecTauri.PublicKey }
      (Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot $RootTauri -SignatureText $VecTauri.SignatureText).Verified | Should -BeTrue

      # Legacy Ed rejected by default, accepted only with AllowLegacyEd = $true
      $VecLegacy = New-MinisignTestVector -PayloadBytes $PayloadBytes -LegacyEd
      { Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot @{ Scheme = 'Minisign'; PublicKey = $VecLegacy.PublicKey } -SignatureText $VecLegacy.SignatureText } | Should -Throw '*AllowLegacyEd*'
      (Test-InstallerDetachedSignature -Path $PayloadFile -TrustRoot @{ Scheme = 'Minisign'; PublicKey = $VecLegacy.PublicKey; AllowLegacyEd = $true } -SignatureText $VecLegacy.SignatureText).Algorithm | Should -BeExactly 'Ed'
    }
  }

  Context 'PEM PublicKey named profiles with curve OID enforcement' {
    It 'verifies ECDSA P-256/P-384 and RSA-PSS/PKCS1 and rejects curve/key-type mismatches' {
      $File = Join-Path $TestDrive 'cosign-blob.exe'
      $Bytes = [Text.Encoding]::UTF8.GetBytes('cosign-signed-payload')
      [IO.File]::WriteAllBytes($File, $Bytes)

      $Ec256 = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
      $Ec384 = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP384)
      $Rsa = [Security.Cryptography.RSA]::Create(2048)
      try {
        $Pem256 = $Ec256.ExportSubjectPublicKeyInfoPem()
        $Sig256Der = $Ec256.SignData($Bytes, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence)
        $Sig256B64 = [Convert]::ToBase64String($Sig256Der)

        (Test-InstallerDetachedSignature -Path $File -TrustRoot @{ Scheme = 'PublicKey'; PublicKey = $Pem256; Profile = 'EcdsaP256Sha256DerBase64' } -SignatureText $Sig256B64).Verified | Should -BeTrue
        (Test-InstallerDetachedSignature -Path $File -TrustRoot @{ Scheme = 'PublicKey'; PublicKey = $Pem256; Profile = 'EcdsaP256Sha256DerRaw' } -SignatureBytes $Sig256Der).Verified | Should -BeTrue

        # Wrong curve OID rejected
        $Pem384 = $Ec384.ExportSubjectPublicKeyInfoPem()
        $Sig384B64 = [Convert]::ToBase64String($Ec384.SignData($Bytes, [Security.Cryptography.HashAlgorithmName]::SHA384, [Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence))
        (Test-InstallerDetachedSignature -Path $File -TrustRoot @{ Scheme = 'PublicKey'; PublicKey = $Pem384; Profile = 'EcdsaP384Sha384DerBase64' } -SignatureText $Sig384B64).Verified | Should -BeTrue
        { Test-InstallerDetachedSignature -Path $File -TrustRoot @{ Scheme = 'PublicKey'; PublicKey = $Pem384; Profile = 'EcdsaP256Sha256DerBase64' } -SignatureText $Sig384B64 } | Should -Throw '*OID*'

        # RSA-PSS and RSA-PKCS1
        $PemRsa = $Rsa.ExportSubjectPublicKeyInfoPem()
        $SigPss = [Convert]::ToBase64String($Rsa.SignData($Bytes, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pss))
        $SigPkcs1 = [Convert]::ToBase64String($Rsa.SignData($Bytes, [Security.Cryptography.HashAlgorithmName]::SHA512, [Security.Cryptography.RSASignaturePadding]::Pkcs1))
        (Test-InstallerDetachedSignature -Path $File -TrustRoot @{ Scheme = 'PublicKey'; PublicKey = $PemRsa; Profile = 'RsaPssSha256Base64' } -SignatureText $SigPss).Verified | Should -BeTrue
        (Test-InstallerDetachedSignature -Path $File -TrustRoot @{ Scheme = 'PublicKey'; PublicKey = $PemRsa; Profile = 'RsaPkcs1Sha512Base64' } -SignatureText $SigPkcs1).Verified | Should -BeTrue
        # Cross-padding mismatch fails closed
        { Test-InstallerDetachedSignature -Path $File -TrustRoot @{ Scheme = 'PublicKey'; PublicKey = $PemRsa; Profile = 'RsaPkcs1Sha256Base64' } -SignatureText $SigPss } | Should -Throw '*failed*'
      } finally {
        $Ec256.Dispose(); $Ec384.Dispose(); $Rsa.Dispose()
      }
    }
  }

  Context 'Key file containment and sidecar fetch/cache hardening' {
    It 'enforces component-walking containment and rejects traversal, ADS, sibling prefixes, and symlinks' {
      $TaskRoot = Join-Path $TestDrive 'ContainmentTask'
      $SiblingRoot = Join-Path $TestDrive 'ContainmentTask2'
      New-Item -ItemType Directory -Path (Join-Path $TaskRoot 'keys') -Force | Out-Null
      New-Item -ItemType Directory -Path $SiblingRoot -Force | Out-Null
      $ValidKey = Join-Path $TaskRoot 'keys\release.pub'
      $OutsideKey = Join-Path $SiblingRoot 'outside.pub'
      [IO.File]::WriteAllText($ValidKey, 'dummy-key-bytes')
      [IO.File]::WriteAllText($OutsideKey, 'outside-key-bytes')

      $Loaded = Resolve-InstallerVerificationKeyFile -RelativePath 'keys/release.pub' -TaskRootPath $TaskRoot
      $Loaded.Bytes.Length | Should -BeGreaterThan 0
      { Resolve-InstallerVerificationKeyFile -RelativePath '../ContainmentTask2/outside.pub' -TaskRootPath $TaskRoot } | Should -Throw '*invalid segment*'
      { Resolve-InstallerVerificationKeyFile -RelativePath $ValidKey -TaskRootPath $TaskRoot } | Should -Throw '*relative path*'
      { Resolve-InstallerVerificationKeyFile -RelativePath 'keys/release.pub:stream' -TaskRootPath $TaskRoot } | Should -Throw '*alternate data*'
      { Resolve-InstallerVerificationKeyFile -RelativePath 'keys/release.pub' -TaskRootPath '' } | Should -Throw '*filesystem task directory*'

      $LinkDir = Join-Path $TaskRoot 'linked'
      $LinkCreated = $false
      try {
        $null = New-Item -ItemType SymbolicLink -Path $LinkDir -Target $SiblingRoot -ErrorAction Stop
        $LinkCreated = $true
      } catch {
        if ($IsWindows) {
          $null = New-Item -ItemType Junction -Path $LinkDir -Target $SiblingRoot -ErrorAction SilentlyContinue
          $LinkCreated = Test-Path -LiteralPath $LinkDir
        }
      }
      if ($LinkCreated) {
        { Resolve-InstallerVerificationKeyFile -RelativePath 'linked/outside.pub' -TaskRootPath $TaskRoot } | Should -Throw '*symlink or reparse point*'
      }
    }

    It 're-applies role byte caps on raw-cache hits and keeps verified manifest cache isolated per trust root' {
      $RawCache = New-InstallerOrdinalDictionary
      $BigBytes = [byte[]]::new(2 * 1024 * 1024)
      $BigBytes[0] = 65
      $Fetcher = { param($u, $h, $max) , $BigBytes }.GetNewClosure()

      $Got = Invoke-InstallerSidecarFetch -Uri 'https://example.test/SHA256SUMS' -MaxBytes (4 * 1024 * 1024) -SidecarFetcher $Fetcher -RawCache $RawCache
      $Got.Length | Should -Be (2 * 1024 * 1024)
      # Same cached URL requested under 1 MiB signature cap must FAIL CLOSED!
      { Invoke-InstallerSidecarFetch -Uri 'https://example.test/SHA256SUMS' -MaxBytes (1 * 1024 * 1024) -SidecarFetcher $Fetcher -RawCache $RawCache } | Should -Throw '*exceeds role limit*'

      # Separate verified manifest cache per trust root
      $Cache = New-InstallerVerificationCache
      $KeyText = [IO.File]::ReadAllText($Script:GpgFixture.KeyringAsc)
      $Cfg1 = Resolve-InstallerVerificationConfig -Config @{
        TrustRoots = @{
          good  = @{ Scheme = 'OpenPGP'; PublicKey = $KeyText; PrimaryFingerprints = @($Script:GpgFixture.Primary1) }
          other = @{ Scheme = 'OpenPGP'; PublicKey = $KeyText; PrimaryFingerprints = @($Script:GpgFixture.Primary2) }
        }
      }
      $ClearText = [IO.File]::ReadAllText($Script:GpgFixture.ClearSums)
      $Sidecar = { param($u, $h, $m) $ClearText }.GetNewClosure()
      $SpecGood = New-InstallerVerificationSpec -InstallerUrl 'https://example.test/app-1.0.0.exe' -RawSpec @{
        ChecksumUrl = 'https://example.test/SHA256SUMS.asc'; ChecksumClearsigned = $true; ChecksumTrustRoot = 'good'
      } -ResolvedConfig $Cfg1
      $SpecOther = New-InstallerVerificationSpec -InstallerUrl 'https://example.test/app-1.0.0.exe' -RawSpec @{
        ChecksumUrl = 'https://example.test/SHA256SUMS.asc'; ChecksumClearsigned = $true; ChecksumTrustRoot = 'other'
      } -ResolvedConfig $Cfg1

      $R1 = Invoke-InstallerArtifactVerification -Path $Script:GpgFixture.Payload -Spec $SpecGood -Cache $Cache -SidecarFetcher $Sidecar
      $R1.Verified | Should -BeTrue
      # Same URL & same cache with a different trust root MUST NOT reuse 'good' approval!
      { Invoke-InstallerArtifactVerification -Path $Script:GpgFixture.Payload -Spec $SpecOther -Cache $Cache -SidecarFetcher $Sidecar } | Should -Throw '*PrimaryFingerprints*'
    }

    It 'rejects HTTP sidecars by default and strips custom headers across cross-origin redirects' {
      # HTTP rejected by default
      { Invoke-InstallerSidecarFetch -Uri 'http://127.0.0.1:9/SHA256SUMS' -MaxBytes 1024 } | Should -Throw '*must use HTTPS*'
      # Custom headers forbidden on HTTP even when AllowHttp is true
      { Invoke-InstallerSidecarFetch -Uri 'http://127.0.0.1:9/SHA256SUMS' -MaxBytes 1024 -AllowHttp $true -Headers @{ 'X-Api-Key' = 'secret' } } | Should -Throw '*Custom headers are not permitted*'

      # Spin up two loopback TCP servers on distinct ports (distinct origins) to verify redirect handling!
      $ListenerA = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
      $ListenerB = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
      $ListenerA.Start()
      $ListenerB.Start()
      try {
        $PortA = ([Net.IPEndPoint]$ListenerA.LocalEndpoint).Port
        $PortB = ([Net.IPEndPoint]$ListenerB.LocalEndpoint).Port

        $TaskA = $ListenerA.AcceptTcpClientAsync()
        $TaskB = $ListenerB.AcceptTcpClientAsync()

        $Job = Start-ThreadJob -ScriptBlock {
          param($PortA, $PortB)
          . $using:PSScriptRoot/../Support/Import-TestPluginSelection.ps1 -Plugin Network.InstallerTracking
          Invoke-InstallerSidecarFetch -Uri "http://127.0.0.1:${PortA}/start.sig" -MaxBytes 1024 -AllowHttp $true
        } -ArgumentList $PortA, $PortB

        # Server A redirects to Server B (different port = different origin)
        if (-not $TaskA.Wait(10000)) { throw 'Server A did not receive request' }
        $ClientA = $TaskA.Result
        try {
          $StreamA = $ClientA.GetStream()
          $BufA = [byte[]]::new(4096)
          $null = $StreamA.Read($BufA, 0, $BufA.Length)
          $RespA = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 302 Found`r`nLocation: http://127.0.0.1:${PortB}/final.sig`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
          $StreamA.Write($RespA, 0, $RespA.Length)
        } finally { $ClientA.Dispose() }

        # Server B responds with payload
        if (-not $TaskB.Wait(10000)) { throw 'Server B did not receive redirected request' }
        $ClientB = $TaskB.Result
        try {
          $StreamB = $ClientB.GetStream()
          $BufB = [byte[]]::new(4096)
          $ReadB = $StreamB.Read($BufB, 0, $BufB.Length)
          $ReqB = [Text.Encoding]::ASCII.GetString($BufB, 0, $ReadB)
          $RespB = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 4`r`nConnection: close`r`n`r`nOKAY")
          $StreamB.Write($RespB, 0, $RespB.Length)
        } finally { $ClientB.Dispose() }

        $ResultBytes = Receive-Job -Job $Job -Wait -ErrorAction Stop
        Remove-Job -Job $Job -Force
        [Text.Encoding]::ASCII.GetString([byte[]]$ResultBytes) | Should -BeExactly 'OKAY'
        $ReqB | Should -Not -Match 'Cookie:'
      } finally {
        $ListenerA.Stop()
        $ListenerB.Stop()
      }

      # Deterministic in-memory HttpMessageHandler proving:
      # 1. Origin A receives X-Api-Key, while cross-origin redirect to Origin B strips X-Api-Key!
      # 2. HTTP 206 Partial Content is rejected!
      # 3. http -> https -> http downgrade is rejected!
      # 4. Redirect to userinfo URL is rejected!
      if (-not ([Management.Automation.PSTypeName]'Dumplings.Test.SidecarRedirectTestHandler').Type) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
namespace Dumplings.Test {
  public sealed class SidecarRedirectTestHandler : HttpMessageHandler {
    private readonly Func<HttpRequestMessage, HttpResponseMessage> responder;
    public List<string> ObservedUrls { get; } = new List<string>();
    public List<bool> ObservedHasApiKey { get; } = new List<bool>();
    public SidecarRedirectTestHandler(Func<HttpRequestMessage, HttpResponseMessage> responder) { this.responder = responder; }
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
      ObservedUrls.Add(request.RequestUri.AbsoluteUri);
      ObservedHasApiKey.Add(request.Headers.Contains("X-Api-Key"));
      return Task.FromResult(responder(request));
    }
  }
}
'@ -ReferencedAssemblies @('System.Net.Http', 'System.Net.Primitives', 'System.Collections', 'System.Runtime')
      }

      $CrossOriginHandler = [Dumplings.Test.SidecarRedirectTestHandler]::new([Func[Net.Http.HttpRequestMessage, Net.Http.HttpResponseMessage]]{
        param($req)
        if ($req.RequestUri.Host -eq 'origin-a.test') {
          $r = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Redirect)
          $r.Headers.Location = [uri]'https://origin-b.test/final.sig'
          return $r
        }
        $ok = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::OK)
        $ok.Content = [Net.Http.ByteArrayContent]::new([Text.Encoding]::ASCII.GetBytes('SIGNED'))
        return $ok
      })
      try {
        $Bytes = Invoke-InstallerSidecarFetch -Uri 'https://origin-a.test/start.sig' -MaxBytes 1024 -Headers @{ 'X-Api-Key' = 'top-secret' } -MessageHandler $CrossOriginHandler
        [Text.Encoding]::ASCII.GetString($Bytes) | Should -BeExactly 'SIGNED'
        $CrossOriginHandler.ObservedUrls.Count | Should -Be 2
        $CrossOriginHandler.ObservedHasApiKey[0] | Should -BeTrue
        $CrossOriginHandler.ObservedHasApiKey[1] | Should -BeFalse
      } finally { $CrossOriginHandler.Dispose() }

      # HTTP 206 rejected
      $PartialHandler = [Dumplings.Test.SidecarRedirectTestHandler]::new([Func[Net.Http.HttpRequestMessage, Net.Http.HttpResponseMessage]]{
        param($req)
        $r = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::PartialContent)
        $r.Content = [Net.Http.ByteArrayContent]::new([Text.Encoding]::ASCII.GetBytes('PART'))
        return $r
      })
      try {
        { Invoke-InstallerSidecarFetch -Uri 'https://origin-a.test/part.sig' -MaxBytes 1024 -MessageHandler $PartialHandler } | Should -Throw '*only HTTP 200*'
      } finally { $PartialHandler.Dispose() }

      # http -> https -> http downgrade rejected
      $DowngradeHandler = [Dumplings.Test.SidecarRedirectTestHandler]::new([Func[Net.Http.HttpRequestMessage, Net.Http.HttpResponseMessage]]{
        param($req)
        $r = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Redirect)
        if ($req.RequestUri.Scheme -eq 'http') { $r.Headers.Location = [uri]'https://origin-b.test/mid.sig' }
        else { $r.Headers.Location = [uri]'http://origin-c.test/downgraded.sig' }
        return $r
      })
      try {
        { Invoke-InstallerSidecarFetch -Uri 'http://origin-a.test/start.sig' -MaxBytes 1024 -AllowHttp $true -MessageHandler $DowngradeHandler } | Should -Throw '*HTTPS-to-HTTP downgrade*'
      } finally { $DowngradeHandler.Dispose() }

      # Userinfo in redirect target rejected
      $UserInfoHandler = [Dumplings.Test.SidecarRedirectTestHandler]::new([Func[Net.Http.HttpRequestMessage, Net.Http.HttpResponseMessage]]{
        param($req)
        $r = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::Redirect)
        $r.Headers.Location = [uri]'https://user:pass@origin-b.test/secret.sig'
        return $r
      })
      try {
        { Invoke-InstallerSidecarFetch -Uri 'https://origin-a.test/start.sig' -MaxBytes 1024 -MessageHandler $UserInfoHandler } | Should -Throw '*embedded credentials*'
      } finally { $UserInfoHandler.Dispose() }
    }
  }
}
