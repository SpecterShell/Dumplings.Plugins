. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\WinGetManifestTestSetup.ps1')

Describe 'Manifest update installer hash enforcement' -Tag Unit {
  BeforeEach {
    $Url = 'https://example.test/setup.exe'
    $Path = Join-Path $TestDrive 'cached.exe'
    $DownloadPath = Join-Path $TestDrive 'download.exe'
    [IO.File]::WriteAllBytes($Path, [byte[]](1, 2, 3))
    $ObservedHash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    $OldHash = 'A' * 64
    $OldInstaller = [ordered]@{ Architecture = 'x64'; InstallerType = 'exe'; Scope = 'user'; InstallerUrl = $Url; InstallerSha256 = $OldHash }
    $Entry = [ordered]@{ Query = @{ Scope = 'user' }; InstallerUrl = $Url; ReleaseDate = '2026-01-01' }
    $Arguments = @{
      PackageVersion   = '2.0.0'
      InstallerEntries = @($Entry)
      Logger           = {}
    }

    Mock Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate {}
    Mock Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate {}
    Mock New-TempFile -ModuleName WinGetManifestUpdate { Join-Path $TestDrive 'download.exe' }
    Mock Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate {
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
      [pscustomobject]@{ DestinationPath = $DestinationPath }
    }
  }

  Context '<Mode> mode' -ForEach @(
    @{ Mode = 'Normal'; Replace = $false }
    @{ Mode = 'Replace'; Replace = $true }
  ) {
    BeforeEach {
      $Arguments.ReplaceInstallers = $Replace
      $Arguments.Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.InstallerHash' -PackageVersion '1.0.0' -ManifestVersion '1.28.0' -InstallerDefaults ([ordered]@{}) -Installers @($OldInstaller) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US' })
    }

    It 'accepts a matching declaration on a borrowed file regardless of hex casing' {
      $Entry.InstallerSha256 = $ObservedHash.ToLowerInvariant()
      $Arguments.InstallerFiles = @{ $Url = $Path }

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash

      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    }

    It 'rejects a borrowed-file mismatch before signing or parsing under <Policy>' -ForEach @(
      @{ Policy = 'Full' }
      @{ Policy = 'CachedOnly' }
    ) {
      $Entry.InstallerSha256 = 'B' * 64
      $Arguments.InstallerFiles = @{ $Url = $Path }
      $Arguments.InstallerAcquisitionPolicy = $Policy

      { Update-WinGetManifest @Arguments } | Should -Throw "*InstallerSha256 mismatch*'$Url'*'$($Entry.InstallerSha256)'*'$ObservedHash'*"

      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Test-Path -LiteralPath $Path | Should -BeTrue
    }

    It 'acquires and verifies a declared hash by default when InstallerAcquisitionPolicy is omitted' {
      $Entry.InstallerSha256 = $ObservedHash.ToLowerInvariant()

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
    }

    It 'acquires and hashes a cold-cache hashless installer by default when InstallerAcquisitionPolicy is omitted' {
      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
    }

    It 'keeps a declared hash without acquiring a full file under CachedOnly' {
      $Entry.InstallerSha256 = 'B' * 64
      $Arguments.InstallerAcquisitionPolicy = 'CachedOnly'

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $Entry.InstallerSha256

      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    }

    It 'rejects the retired Legacy acquisition policy and non-string policy values' {
      $Arguments.InstallerAcquisitionPolicy = 'Legacy'
      { Update-WinGetManifest @Arguments } | Should -Throw '*Full, CachedOnly*'
      { Resolve-InstallerAcquisitionPolicy -Policy 'Legacy' } | Should -Throw '*Full, CachedOnly*'
      { Resolve-InstallerAcquisitionPolicy -Policy @('CachedOnly') } | Should -Throw '*Full, CachedOnly*'
    }

    It 'reconciles a deferred CachedOnly declaration when a later URL spelling resolves a borrowed cached file' {
      $MachineInstaller = $OldInstaller | Copy-Object
      $MachineInstaller.Scope = 'machine'
      $Arguments.Manifest.Installers = @($OldInstaller, $MachineInstaller)
      $MachineEntry = $Entry | Copy-Object
      $MachineEntry.Query.Scope = 'machine'
      $MachineEntry.InstallerUrl = 'https://example.test:443/setup.exe'
      $Arguments.InstallerEntries += $MachineEntry
      $Arguments.InstallerAcquisitionPolicy = 'CachedOnly'
      # Only the second spelling is keyed in InstallerFiles; the first variant defers its conflicting hash.
      $Arguments.InstallerFiles = @{ 'https://example.test:443/setup.exe' = $Path }
      $Entry.InstallerSha256 = 'B' * 64

      { Update-WinGetManifest @Arguments } | Should -Throw "*InstallerSha256 mismatch*'$($Entry.InstallerSha256)'*'$ObservedHash'*"

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    }

    It 'verifies a declaration on a fresh Full download even when analysis is disabled' {
      $Entry.InstallerSha256 = $ObservedHash.ToLowerInvariant()
      $Arguments.InstallerAcquisitionPolicy = 'Full'
      $Arguments.SkipInstallerAnalysis = $true

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
    }

    It 'fails a fresh Full mismatch before observing signatures or parsing' {
      $Entry.InstallerSha256 = 'B' * 64
      $Arguments.InstallerAcquisitionPolicy = 'Full'

      { Update-WinGetManifest @Arguments } | Should -Throw '*InstallerSha256 mismatch*'

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
    }

    It 'does not download or use the old digest when CachedOnly has no file or declaration' {
      $Arguments.InstallerAcquisitionPolicy = 'CachedOnly'

      { Update-WinGetManifest @Arguments } | Should -Throw '*CachedOnly*requires a complete cached file or a declared InstallerSha256*'

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    }

    It 'retains the declaration without treating <Kind> cached bytes as verified' -ForEach @(
      @{ Kind = 'partial'; Evidence = @{ IsComplete = $false } }
      @{ Kind = 'HTTP error'; Evidence = @{ HttpStatusCode = 404 } }
    ) {
      $Arguments.InstallerAcquisitionPolicy = 'CachedOnly'
      $Arguments.InstallerFiles = @{ $Url = $Path }
      $Arguments.InstallerFileEvidence = @{ $Path = $Evidence + @{ Sha256 = $ObservedHash } }
      $Entry.InstallerSha256 = $ObservedHash.ToLowerInvariant()

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $Entry.InstallerSha256

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Test-Path -LiteralPath $Path | Should -BeTrue
    }

    It 'reuses a complete borrowed file for Full and hashes the file when there is no declaration' {
      $Arguments.InstallerAcquisitionPolicy = 'Full'
      $Arguments.InstallerFiles = @{ $Url = $Path }

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Test-Path -LiteralPath $Path | Should -BeTrue
    }

    It 'acquires a complete replacement for marked partial cache under Full' {
      $Arguments.InstallerAcquisitionPolicy = 'Full'
      $Arguments.InstallerFiles = @{ $Url = $Path }
      $Arguments.InstallerFileEvidence = @{ $Path = @{ IsPartial = $true } }
      $Entry.InstallerSha256 = $ObservedHash

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Test-Path -LiteralPath $Path | Should -BeTrue
    }

    It 'rejects <Signal> before hashing even when a declaration matches the returned bytes' -ForEach @(
      @{ Signal = 'HTTP 206'; Observation = @{ HttpStatusCode = 206 } }
      @{ Signal = 'an HTTP error body'; Observation = @{ HttpStatusCode = 404 } }
      @{ Signal = 'a not-modified response'; Observation = @{ HttpStatusCode = 304 } }
      @{ Signal = 'a no-content response'; Observation = @{ HttpStatusCode = 204 } }
      @{ Signal = 'a Content-Range header'; Observation = @{ HttpStatusCode = 200; ResponseHeaders = 'Content-Range: bytes 0-2/10' } }
      @{ Signal = 'a short file'; Observation = @{ ContentLength = 10 } }
      @{ Signal = 'a reported byte count different from the file'; Observation = @{ BytesDownloaded = 10 } }
      @{ Signal = 'a failed transfer'; Observation = @{ Completed = $false } }
    ) {
      $Entry.InstallerSha256 = $ObservedHash
      $Arguments.InstallerAcquisitionPolicy = 'Full'
      $Downloader = {
        param($Uri, $DestinationPath)
        [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
        @{ DestinationPath = $DestinationPath } + $Observation
      }.GetNewClosure()
      $Arguments.Services = @{ 'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $Downloader } }
      Mock Get-FileHash -ModuleName WinGetManifestUpdate { throw 'Partial bytes must not be hashed.' }

      { Update-WinGetManifest @Arguments } | Should -Throw '*did not produce a complete file*'

      Should -Invoke Get-FileHash -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
    }

    It 'accepts a native finalized DO file whose transport reported a range' {
      $Entry.InstallerSha256 = $ObservedHash
      $Arguments.InstallerAcquisitionPolicy = 'Full'
      Mock Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate {
        [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
        [Dumplings.WinGetDownload.DownloadResult]@{
          DestinationPath = $DestinationPath; Completed = $true; Success = $true; Method = 'DeliveryOptimization'
          HttpStatusCode = 206; ContentLength = 3; BytesDownloaded = 3
        }
      }

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash
    }

    It 'leaves the declaration and reference intact when acquisition throws, then verifies a fresh retry' {
      $Arguments.InstallerAcquisitionPolicy = 'Full'
      $Arguments.SkipInstallerAnalysis = $true
      $Entry.InstallerSha256 = $ObservedHash.ToLowerInvariant()
      $Attempts = [Collections.Generic.List[string]]::new()
      $Downloader = {
        param($Uri, $DestinationPath)
        $Attempts.Add($DestinationPath)
        [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
        if ($Attempts.Count -eq 1) { throw 'Fixture download unavailable.' }
        @{ DestinationPath = $DestinationPath; HttpStatusCode = 200; BytesDownloaded = 3 }
      }.GetNewClosure()
      $Arguments.Services = @{ 'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $Downloader } }

      { Update-WinGetManifest @Arguments } | Should -Throw '*Fixture download unavailable*'
      $Arguments.Manifest.Installers[0].InstallerSha256 | Should -BeExactly $OldHash
      $Entry.InstallerSha256 | Should -BeExactly $ObservedHash.ToLowerInvariant()
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly

      (Update-WinGetManifest @Arguments).Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash
      $Attempts | Should -HaveCount 2
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times 0 -Exactly
    }

    It 'reconciles a deferred declaration when a later variant downloads the same URL' {
      $MachineInstaller = $OldInstaller | Copy-Object
      $MachineInstaller.Scope = 'machine'
      $Arguments.Manifest.Installers = @($OldInstaller, $MachineInstaller)
      $MachineEntry = $Entry | Copy-Object
      $MachineEntry.Query.Scope = 'machine'
      $Arguments.InstallerEntries += $MachineEntry
      $Entry.InstallerSha256 = 'B' * 64

      { Update-WinGetManifest @Arguments } | Should -Throw "*InstallerSha256 mismatch*'$($Entry.InstallerSha256)'*'$ObservedHash'*"

      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
    }

    It 'checks a <Declaration> second variant against bytes downloaded for the first variant' -ForEach @(
      @{ Declaration = 'matching'; Conflicts = $false }
      @{ Declaration = 'conflicting'; Conflicts = $true }
    ) {
      $MachineInstaller = $OldInstaller | Copy-Object
      $MachineInstaller.Scope = 'machine'
      $Arguments.Manifest.Installers = @($OldInstaller, $MachineInstaller)
      $MachineEntry = $Entry | Copy-Object
      $MachineEntry.Query.Scope = 'machine'
      $MachineEntry.InstallerSha256 = $Conflicts ? ('B' * 64) : $ObservedHash
      $Arguments.InstallerEntries += $MachineEntry

      if ($Conflicts) {
        $Output = [Collections.Generic.List[object]]::new()
        { Update-WinGetManifest @Arguments | ForEach-Object { $Output.Add($_) } } | Should -Throw "*InstallerSha256 mismatch*'$($MachineEntry.InstallerSha256)'*'$ObservedHash'*"
        $Output | Should -HaveCount 0
      } else {
        $Updated = Update-WinGetManifest @Arguments
        $Updated.Installers | Should -HaveCount 2
        $Updated.Installers[0].InstallerSha256 | Should -BeExactly $ObservedHash
        $Updated.Installers[1].InstallerSha256 | Should -BeExactly $ObservedHash
      }

      $ProcessedCount = $Conflicts ? 1 : 2
      Should -Invoke Register-PackageTaskInstallerSignature -ModuleName WinGetManifestUpdate -Times $ProcessedCount -Exactly
      Should -Invoke Invoke-WinGetUpdateParser -ModuleName WinGetManifestUpdate -Times $ProcessedCount -Exactly
      Should -Invoke Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate -Times 1 -Exactly
      Test-Path -LiteralPath $DownloadPath | Should -BeFalse
    }
  }
}
