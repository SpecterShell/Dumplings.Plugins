# SPDX-License-Identifier: Apache-2.0
. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  function New-TrackingTask {
    param ([object[]]$Installers = @([ordered]@{ InstallerUrl = 'https://example.test/setup.exe'; Architecture = 'x64' }))
    [pscustomobject]@{
      Status         = [Collections.Generic.List[string]]::new()
      LastState      = [ordered]@{ Version = $null; Installer = @(); Locale = @() }
      CurrentState   = [ordered]@{ Version = $null; Installer = $Installers; Locale = @() }
      InstallerFiles = [ordered]@{}
    }
  }
  function Save-TrackingBaseline {
    param ($Task, $Options)
    $First = Get-PackageTaskInstallerUpdate -Task $Task -Options $Options
    $Task.LastState = Copy-Object $First.CandidateState
    return $First
  }
}

Describe 'Versionless installer tracking decisions' -Tag Unit {
  BeforeEach {
    $Global:TrackingBytes = [byte[]](1, 2, 3)
    $Global:TrackingHeaders = 'ETag: "one"'
    $Global:TrackingProbeHeaders = @{ ETag = @('"one"') }
    $Global:TrackingVersion = '2.0'
    $Global:TrackingVersions = @{}
    $Global:TrackingReadCalls = [Collections.Generic.List[string]]::new()
    $Task = New-TrackingTask
    $Options = @{
      Validator   = 'ETag'
      ReadVersion = {
        param ($Path, $Installer)
        $null = $Path
        $Global:TrackingReadCalls.Add($Installer.Architecture)
        if ($Global:TrackingVersions.Contains($Installer.Architecture)) { return $Global:TrackingVersions[$Installer.Architecture] }
        return $Global:TrackingVersion
      }
    }
    $ExistingTestFiles = @(Get-ChildItem $TestDrive -File).FullName
    Mock New-TempFile -ModuleName InstallerTracking { Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
      [pscustomobject]@{ StatusCode = 200; Headers = $Global:TrackingProbeHeaders; RequestUri = 'https://example.test/setup.exe' }
    }
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param ($Uri, $DestinationPath)
      [IO.File]::WriteAllBytes($DestinationPath, $Global:TrackingBytes)
      [pscustomobject]@{
        DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 200
        ResponseHeaders = "HTTP/1.1 200 OK`r`n$Global:TrackingHeaders`r`n"
        Sha256          = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Global:TrackingBytes))
      }
    }
  }

  It 'initializes without probing or submitting, then skips unchanged bytes entirely' {
    $First = Save-TrackingBaseline $Task $Options
    $First.Outcome | Should -Be 'New'
    $First.ShouldWrite | Should -BeTrue
    $First.ShouldSubmit | Should -BeFalse
    $Second = Get-PackageTaskInstallerUpdate $Task $Options
    $Second.Outcome | Should -Be 'Unchanged'
    $Second.ShouldWrite | Should -BeFalse
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
    $Global:TrackingReadCalls.Count | Should -Be 1
  }

  It 'retains package metadata when accepting a new ETag for identical bytes' {
    $null = Save-TrackingBaseline $Task $Options
    $Task.LastState.Locale = @(@{ Locale = 'en-US'; Key = 'ReleaseNotes'; Value = 'Keep me' })
    $Task.LastState.Installer[0]['ProductCode'] = 'Keep product'
    $Before = Copy-Object $Task.LastState
    $Global:TrackingHeaders = 'ETag: "two"'
    $Global:TrackingProbeHeaders.ETag = @('"two"')
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -Be 'EvidenceChanged'
    $Result.NeedsMetadata | Should -BeFalse
    $Result.CandidateState.Locale[0].Value | Should -Be 'Keep me'
    $Result.CandidateState.Installer[0].ProductCode | Should -Be 'Keep product'
    @($Result.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('"one"', '"two"')
    Test-ObjectValueEqual $Task.LastState $Before | Should -BeTrue
    $Global:TrackingReadCalls.Count | Should -Be 1
  }

  It 'reports <Expected> when changed bytes resolve version <Version>' -ForEach @(
    @{ Version = '3.0'; Expected = 'Updated'; Submit = $true }
    @{ Version = '2.0'; Expected = 'Rebuilt'; Submit = $true }
    @{ Version = '1.0'; Expected = 'Rollbacked'; Submit = $false }
  ) {
    $null = Save-TrackingBaseline $Task $Options
    $Global:TrackingBytes = [byte[]](4, 5)
    $Global:TrackingVersion = $Version
    $Global:TrackingProbeHeaders.ETag = @('"two"')
    $Global:TrackingHeaders = 'ETag: "two"'
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -Be $Expected
    $Result.ShouldSubmit | Should -Be $Submit
    if ($Submit) { @($Result.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('"two"') }
    else { $Result.ShouldWrite | Should -BeFalse; foreach ($Path in $Result.Files.Values) { Test-Path $Path | Should -BeFalse } }
  }

  It 'permits explicit rollbacks and force bypasses fast and hash matches' {
    $null = Save-TrackingBaseline $Task $Options
    $Forced = Get-PackageTaskInstallerUpdate $Task $Options -Force
    $Forced.Outcome | Should -Be 'Forced'
    $Forced.ShouldSubmit | Should -BeTrue
    $Global:TrackingReadCalls.Count | Should -Be 2
    $Options.AllowRollback = $true
    $Global:TrackingProbeHeaders.ETag = @('"two"')
    $Global:TrackingBytes = [byte[]](5)
    $Global:TrackingVersion = '1.0'
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.ShouldSubmit | Should -BeTrue
    $Result.Outcome | Should -Be 'Rollbacked'
  }

  It 'compares opaque ETags case-sensitively and never substitutes a missing explicit validator' {
    $null = Save-TrackingBaseline $Task $Options
    $Global:TrackingProbeHeaders = @{ ETag = '"ONE"'; 'Content-Length' = '3' }
    $null = Get-PackageTaskInstallerUpdate $Task $Options
    $Global:TrackingProbeHeaders.Remove('ETag')
    $null = Get-PackageTaskInstallerUpdate $Task $Options
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 3 -Exactly
  }

  It 'uses download validators rather than caching a raced probe' {
    $null = Save-TrackingBaseline $Task $Options
    $Global:TrackingProbeHeaders.ETag = '"probe"'
    $Global:TrackingHeaders = 'ETag: "download"'
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Values = @($Result.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues
    $Values | Should -Contain '"download"'
    $Values | Should -Not -Contain '"probe"'
    $Global:TrackingHeaders = ''
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    @($Result.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -BeNullOrEmpty
  }

  It 'accepts validated DO files without trusting absent status or partial lengths' -ForEach @(
    @{ Status = $null; Headers = 'ETag: unproven'; Mode = 'ETag' }
    @{ Status = 206; Headers = 'Content-Length: 1'; Mode = 'ContentLength' }
  ) {
    $Options.Validator = $Mode
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param($Uri, $DestinationPath)
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
      [Dumplings.WinGetDownload.DownloadResult]@{
        DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = $Status; ResponseHeaders = $Headers
        Method = 'DeliveryOptimization'; Completed = $true; Success = $true; ContentLength = 3; BytesDownloaded = 3; Sha256 = 'A' * 64
      }
    }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -Be 'New'
    $Record = @($Result.CandidateState.InstallerTracking.Artifacts.Values)[0]
    $Record.AcceptedValues | Should -BeNullOrEmpty
    $Record.ValidatorKind | Should -Be 'Hash'
  }

  It 'bounds accepted validator history to sixteen values for the same SHA256' {
    $null = Save-TrackingBaseline $Task $Options
    $Record = @($Task.LastState.InstallerTracking.Artifacts.Values)[0]
    $Record.AcceptedValues = @(1..16 | ForEach-Object { "tag$_" })
    $Global:TrackingProbeHeaders.ETag = 'tag17'
    $Global:TrackingHeaders = 'ETag: tag17'
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Values = @($Result.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues
    $Values.Count | Should -Be 16
    $Values[0] | Should -Be 'tag2'
    $Values[-1] | Should -Be 'tag17'
  }

  It 'normalizes <Mode> and uses it for the explicitly chosen fast check' -ForEach @(
    @{ Mode = 'LastModified'; Header = 'Last-Modified'; Old = 'Tue, 22 Sep 2026 10:00:00 GMT'; New = 'Tue, 22 Sep 2026 12:00:00 +0200' }
    @{ Mode = 'ContentLength'; Header = 'Content-Length'; Old = '003'; New = '3' }
    @{ Mode = 'Header'; Header = 'Content-MD5'; Old = 'AbC+/=='; New = 'AbC+/==' }
  ) {
    $Options.Validator = $Mode
    $Options.HeaderName = $Header
    $Global:TrackingHeaders = "${Header}: $Old"
    $null = Save-TrackingBaseline $Task $Options
    $Global:TrackingProbeHeaders = @{ $Header = $New }
    (Get-PackageTaskInstallerUpdate $Task $Options).Outcome | Should -Be 'Unchanged'
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
  }

  It 'verifies regressed timestamps and malformed lengths rather than accepting them' {
    $Options.Validator = 'LastModified'
    $Global:TrackingHeaders = 'Last-Modified: Tue, 22 Sep 2026 10:00:00 GMT'
    $null = Save-TrackingBaseline $Task $Options
    $Global:TrackingProbeHeaders = @{ 'Last-Modified' = 'Mon, 21 Sep 2026 10:00:00 GMT' }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Warnings -join ' ' | Should -Match 'older Last-Modified'
    $Options.Validator = 'ContentLength'
    $Global:TrackingProbeHeaders = @{ 'Content-Length' = '-1' }
    $null = Get-PackageTaskInstallerUpdate $Task $Options
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 3 -Exactly
  }

  It 'selects a compound checksum member and falls back to Hash with no usable headers' {
    $Options.Validator = 'Auto'
    $Options.HeaderName = 'x-goog-hash'
    $Options.SelectValue = { param($Values) @($Values) -split ',' | Where-Object { $_.Trim().StartsWith('md5=') } | ForEach-Object { $_.Trim().Substring(4) } }
    $Global:TrackingHeaders = "x-goog-hash: crc32c=abc,md5=base64==`r`nETag: misleading"
    $null = Save-TrackingBaseline $Task $Options
    $Global:TrackingProbeHeaders = @{ 'x-goog-hash' = @('md5=base64==', 'crc32c=xyz'); ETag = 'different' }
    (Get-PackageTaskInstallerUpdate $Task $Options).Outcome | Should -Be 'Unchanged'
    $Global:TrackingProbeHeaders = @{}
    $null = Get-PackageTaskInstallerUpdate $Task $Options
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
  }

  It 'Hash mode downloads every run but reads the version only when bytes change' {
    $Options.Validator = 'Hash'
    $null = Save-TrackingBaseline $Task $Options
    (Get-PackageTaskInstallerUpdate $Task $Options).Outcome | Should -Be 'Unchanged'
    Should -Invoke Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking -Times 0 -Exactly
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
    $Global:TrackingReadCalls.Count | Should -Be 1
  }

  It 'falls back from unsupported HEAD to GET, but rejects authentication failures' {
    $null = Save-TrackingBaseline $Task $Options
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
      param($Method)
      if ($Method -eq 'HEAD') { return @{ StatusCode = 405; Headers = @{} } }
      return @{ StatusCode = 200; Headers = $Global:TrackingProbeHeaders }
    }
    (Get-PackageTaskInstallerUpdate $Task $Options).Outcome | Should -Be 'Unchanged'
    Should -Invoke Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking -Times 1 -Exactly -ParameterFilter { $Method -eq 'GET' }
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking { @{ StatusCode = 403; Headers = @{ ETag = '"one"' } } }
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*403*'
  }

  It 'shares downloads across architectures, preserves readers, and handles reordered entries' {
    $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x86'; InstallerUrl = 'https://example.test/setup.exe' }
    $null = Save-TrackingBaseline $Task $Options
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
    $Global:TrackingReadCalls | Should -Be @('x64', 'x86')
    $Task.CurrentState.Installer = @($Task.CurrentState.Installer[1], $Task.CurrentState.Installer[0])
    (Get-PackageTaskInstallerUpdate $Task $Options).Outcome | Should -Be 'Unchanged'
  }

  It 'does not let an unchanged architecture hide a changed one and rejects inconsistent releases' {
    $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x86'; InstallerUrl = 'https://example.test/x86.exe' }
    $null = Save-TrackingBaseline $Task $Options
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
      param($Uri)
      @{ StatusCode = 200; Headers = @{ ETag = $(if ($Uri.AbsolutePath -eq '/x86.exe') { '"changed"' } else { '"one"' }) } }
    }
    $Global:TrackingBytes = [byte[]](5)
    $Global:TrackingVersion = '3.0'
    $Before = Copy-Object $Task.LastState
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*inconsistent*'
    Test-ObjectValueEqual $Task.LastState $Before | Should -BeTrue
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 3 -Exactly
  }

  It 'uses one downloaded payload for all shared entries when any entry lacks history' {
    $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x86'; InstallerUrl = 'https://example.test/setup.exe' }
    $First = Save-TrackingBaseline $Task $Options
    $Task.LastState.InstallerTracking.Artifacts.Remove($First.Artifacts[1].Key)
    $Global:TrackingBytes = [byte[]](9, 8, 7)
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -Be 'Rebuilt'
    @($Result.Artifacts.Sha256 | Sort-Object -Unique).Count | Should -Be 1
    @($Result.Artifacts | Where-Object Downloaded).Count | Should -Be 2
    $Result.Artifacts[0].Sha256 | Should -Not -Be $First.Artifacts[0].Sha256
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
    $Global:TrackingReadCalls | Should -Be @('x64', 'x86', 'x64', 'x86')
  }

  It 'invalidates validators when request headers change without persisting secrets' {
    $Options.Headers = @{ Authorization = 'Bearer SECRET'; 'X-Flavor' = 'one' }
    $null = Save-TrackingBaseline $Task $Options
    $Options.Headers['X-Flavor'] = 'two'
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
    $Serialized = $Result.CandidateState.InstallerTracking | ConvertTo-Json -Depth 10
    $Serialized | Should -Not -Match 'SECRET|Authorization|https://|[A-Z]:\\'
  }

  It 'preserves URL-only Changed behavior after confirming identical bytes' {
    $null = Save-TrackingBaseline $Task $Options
    $Task.CurrentState.Installer[0].InstallerUrl = 'https://example.test/new-name.exe'
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -Be 'Changed'
    $Result.ShouldMessage | Should -BeTrue
    $Result.ShouldSubmit | Should -BeFalse
  }

  It 'rejects duplicate and query-based keys unless explicitly disambiguated' {
    $Task.CurrentState.Installer += Copy-Object $Task.CurrentState.Installer[0]
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*Ambiguous*'
    $Options.Installers = @(@{ InstallerIndex = 1; Key = 'second' })
    $Task.CurrentState.Installer[1].Architecture = { 'x86' }
    $Options.Installers[0].ReadVersion = { '2.0' }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Artifacts.Count | Should -Be 2
  }

  It 'rejects unknown options, future state, and empty versions' {
    { Get-PackageTaskInstallerUpdate $Task @{ Validater = 'ETag' } } | Should -Throw '*Unknown*'
    $Task.LastState['InstallerTracking'] = @{ SchemaVersion = 2; Artifacts = @{} }
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*Unsupported*'
    $Task.LastState.Remove('InstallerTracking')
    $Options.ReadVersion = { '' }
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*empty version*'
  }

  It 'imports explicit legacy mappings without editing their accepted source object' {
    $First = Save-TrackingBaseline $Task $Options
    $Task.LastState.Remove('InstallerTracking')
    $Task.LastState['ETag'] = @('"one"')
    $Options.LegacyState = @{ ValidatorField = 'ETag' }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -Be 'EvidenceChanged'
    $Result.CandidateState.Contains('ETag') | Should -BeFalse
    $Task.LastState.ETag | Should -Be @('"one"')
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
    $Global:TrackingReadCalls.Count | Should -Be 2
    $Task.LastState.Installer[0].Remove('InstallerSha256')
    $null = Get-PackageTaskInstallerUpdate $Task $Options
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 3 -Exactly
  }

  It 'verifies an indexed legacy SHA256 without requiring or deleting a root hash field' {
    $Options.Validator = 'Hash'
    $Options.LegacyState = @{ InstallerIndex = 0 }
    $old = Copy-Object $Task.CurrentState.Installer[0]
    $old['InstallerSha256'] = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Global:TrackingBytes))
    $Task.LastState = @{ Version = '2.0'; Installer = @($old); Hash = 'unrelated' }
    $result = Get-PackageTaskInstallerUpdate $Task $Options
    $result.Outcome | Should -Be 'EvidenceChanged'
    $result.ShouldSubmit | Should -BeFalse
    $result.CandidateState.Hash | Should -BeExactly 'unrelated'
    $Global:TrackingBytes = [byte[]](4, 5)
    (Get-PackageTaskInstallerUpdate $Task $Options).Outcome | Should -Be 'Rebuilt'
    $Global:TrackingReadCalls.Count | Should -Be 2
    Should -Invoke Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking -Times 0 -Exactly
    $Options.Validator = 'ETag'
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*ValidatorField*'
  }

  It 'can retain legacy state on a timestamp rollback independently of package rollback permission' {
    $Options.Validator = 'LastModified'
    $Options.AllowRollback = $Options.SkipOlderLastModified = $true
    $Options.LegacyState = @{ ValidatorField = 'LastModified' }
    $Task.LastState = @{ Version = '3.0'; Installer = (Copy-Object $Task.CurrentState.Installer); LastModified = 'Thu, 03 Dec 2026 00:00:00 GMT' }
    $Global:TrackingProbeHeaders = @{ 'Last-Modified' = 'Tue, 01 Dec 2026 00:00:00 GMT' }
    $result = Get-PackageTaskInstallerUpdate $Task $Options
    $result.Outcome | Should -BeExactly OlderLastModified
    $result.Accepted | Should -BeFalse
    $result.ShouldSubmit | Should -BeFalse
    $result.ShouldWrite | Should -BeFalse
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 0 -Exactly
    (Get-PackageTaskInstallerUpdate $Task $Options -Force).Outcome | Should -Be Forced
    $Global:TrackingProbeHeaders['Last-Modified'] = 'Fri, 04 Dec 2026 00:00:00 GMT'
    $result = Get-PackageTaskInstallerUpdate $Task $Options
    $result.Outcome | Should -Be Rollbacked
    $result.ShouldSubmit | Should -BeTrue
  }

  It 'does not download a newer architecture when another tracked timestamp goes backwards' {
    $Task = New-TrackingTask @(
      @{ Architecture = 'x64'; InstallerUrl = 'https://example.test/x64.exe' }
      @{ Architecture = 'arm64'; InstallerUrl = 'https://example.test/arm64.exe' }
    )
    $Options.Validator = 'LastModified'
    $Options.SkipOlderLastModified = $true
    $Global:TrackingHeaders = 'Last-Modified: Thu, 03 Dec 2026 00:00:00 GMT'
    $null = Save-TrackingBaseline $Task $Options
    $Before = Copy-Object $Task.LastState
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
      param($Uri)
      $Stamp = if (([uri]$Uri).LocalPath -eq '/x64.exe') { 'Fri, 04 Dec 2026 00:00:00 GMT' } else { 'Tue, 01 Dec 2026 00:00:00 GMT' }
      @{ StatusCode = 200; Headers = @{ 'Last-Modified' = $Stamp }; RequestUri = [string]$Uri }
    }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -BeExactly 'OlderLastModified'
    $Result.ShouldSubmit | Should -BeFalse
    (Test-ObjectValueEqual $Task.LastState $Before) | Should -BeTrue
    Should -Invoke Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking -Times 2 -Exactly
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
  }

  It 'retains caller-owned custom downloads and removes only owned files after errors' {
    $Borrowed = Join-Path $TestDrive 'borrowed.exe'
    [IO.File]::WriteAllBytes($Borrowed, $Global:TrackingBytes)
    $Options.RequestKey = 'custom-source'
    $Options.Download = { param($Uri, $DestinationPath, $Settings) @{ Path = $Borrowed } }.GetNewClosure()
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.OwnedFiles | Should -Not -Contain $Borrowed
    Test-Path $Borrowed | Should -BeTrue
    $Options.ReadVersion = { throw 'version failed' }
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*version failed*'
    Test-Path $Borrowed | Should -BeTrue
    @(Get-ChildItem $TestDrive -File | Where-Object { $_.Name -match '^[0-9a-f]{32}$' -and $_.FullName -notin $ExistingTestFiles }).Count | Should -Be 0
  }

  It 'does not persist a hash supplied by a custom callback without hashing the file' {
    $Options.RequestKey = 'untrusted-hash'
    $Options.Download = { param($Uri, $DestinationPath) [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1)); @{ Path = $DestinationPath; Sha256 = 'A' * 64 } }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Artifacts[0].Sha256 | Should -Not -Be ('A' * 64)
  }

  It 'keeps complete custom HTTP response evidence and hashes the local file' {
    $Options.RequestKey = 'custom-complete'
    $Options.Download = {
      param($Uri, $DestinationPath)
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
      [pscustomobject]@{
        Path     = $DestinationPath
        Response = [pscustomobject]@{
          StatusCode = 200; Headers = @{ 'Content-Length' = @('3'); ETag = '"custom"'; 'Set-Cookie' = 'private' }
          RequestUri = $Uri
        }
      }
    }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -BeExactly 'New'
    $Path = $Result.Files[$Task.CurrentState.Installer[0].InstallerUrl]
    $Evidence = $Result.FileEvidence[$Path]
    $Evidence.Sha256 | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]](1, 2, 3))))
    $Evidence.HttpStatusCode | Should -Be 200
    $Evidence.IsComplete | Should -BeTrue
    ($Result | ConvertTo-Json -Depth 12) | Should -Not -Match 'Set-Cookie'
    @($Result.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('"custom"')
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 0 -Exactly
  }

  It 'propagates cancellation and removes partial downloads' {
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param($DestinationPath)
      [IO.File]::WriteAllText($DestinationPath, 'partial')
      throw [OperationCanceledException]::new('cancelled')
    }
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*cancelled*'
    @(Get-ChildItem $TestDrive -File | Where-Object FullName -NotIn $ExistingTestFiles).Count | Should -Be 0
  }

  It 'preserves explicit RealVersion and rejects mutation of the input installer' {
    $Options.ReadVersion = { @{ Version = '2.0.4'; RealVersion = '2.0' } }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.CandidateState.RealVersion | Should -Be '2.0'
    $Options.ReadVersion = { param($Path) [IO.File]::AppendAllText($Path, 'changed'); '2.0' }
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*modified*'
  }

  It 'invalidates resolved versions when the version reader changes' {
    $null = Save-TrackingBaseline $Task $Options
    $Options.ReadVersion = { '3.0' }
    (Get-PackageTaskInstallerUpdate $Task $Options).Outcome | Should -Be 'Updated'
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
  }

  It 'applies a corrected manifest version even when the comparison version is unchanged' {
    $null = Save-TrackingBaseline $Task $Options
    $Options.ReadVersion = { @{ Version = '2.0'; RealVersion = '2.0.0' } }
    $Result = Get-PackageTaskInstallerUpdate $Task $Options
    $Result.Outcome | Should -Be 'Updated'
    $Result.CandidateState.RealVersion | Should -Be '2.0.0'
  }

  It 'runs a synchronous custom probe and rejects malformed artifact history' {
    $Options.RequestKey = 'endpoint-v1'
    $Options.Probe = { param($Uri, $Settings) @{ StatusCode = 200; Headers = @{ ETag = '"one"' }; RequestUri = [string]$Uri } }
    $null = Save-TrackingBaseline $Task $Options
    (Get-PackageTaskInstallerUpdate $Task $Options).Outcome | Should -Be 'Unchanged'
    Should -Invoke Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking -Times 0 -Exactly
    $Key = @($Task.LastState.InstallerTracking.Artifacts.Keys)[0]
    $Task.LastState.InstallerTracking.Artifacts[$Key] = 'invalid'
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*Malformed*'
  }

  It 'normalizes typed legacy dates without relying on the current culture' {
    InModuleScope InstallerTracking {
      (ConvertTo-InstallerTrackingValidator LastModified ([datetime]::new(2026, 9, 22, 10, 0, 0, [DateTimeKind]::Utc))) | Should -Be '2026-09-22T10:00:00.0000000+00:00'
      (ConvertTo-InstallerTrackingValidator ETag "bad`nvalue") | Should -BeNullOrEmpty
    }
    $Options.LegacyState = @{ ValidatorField = 'Version' }
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*dedicated validator*'
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 0 -Exactly
  }

  It 'reports distinct installer-contextual errors for empty, non-HTTP(S), and credentialed URLs' {
    $Task.CurrentState.Installer[0].InstallerUrl = ''
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*Installer #1/1*Architecture=x64*non-empty InstallerUrl*'

    $Task.CurrentState.Installer[0].InstallerUrl = 'ftp://example.test/setup.exe'
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*Installer #1/1*Architecture=x64*absolute HTTP(S) URL*'

    $Task.CurrentState.Installer[0].InstallerUrl = 'https://user:pass@example.test/setup.exe'
    { Get-PackageTaskInstallerUpdate $Task $Options } | Should -Throw '*Installer #1/1*Architecture=x64*without embedded credentials*'
  }
}

Describe 'PackageTask installer tracking lifecycle' -Tag Unit {
  BeforeAll {
    function global:Write-Log { param($Object, $Level) $null = $Object, $Level }
    function New-LifecycleTask {
      $Directory = New-Item -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -ItemType Directory
      [IO.File]::WriteAllText((Join-Path $Directory.FullName 'Script.ps1'), 'param($Context)')
      $Task = New-DumplingsPackageTaskContext -Properties @{ Name = 'Tracking'; Path = $Directory.FullName; Config = @{ WinGetIdentifier = 'Example.Package' } }
      $Task.CurrentState.Installer += [ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/setup.exe' }
      return $Task
    }
  }
  BeforeEach {
    $PreviousPreference = $Global:DumplingsPreference
    $PreviousStorage = $Global:DumplingsStorage
    $PreviousOutput = $Global:DumplingsOutput
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableMessage = $true; EnableSubmit = $true }
    $Global:DumplingsStorage = @{ __DumplingsWinGetSubmissionClaims = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase) }
    $Global:DumplingsOutput = $TestDrive
    $Task = New-LifecycleTask
    $Options = @{ Validator = 'Hash'; ReadVersion = { '2.0' } }
    Mock Show-DumplingsTaskState -ModuleName TaskUpdate {}
    Mock New-Item -ModuleName TaskEffects -ParameterFilter { $ItemType -eq 'SymbolicLink' } {}
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { [pscustomobject]@{ State = 'Pending' } }
    Mock Register-PackageTaskCachedInstallerSignature -ModuleName TaskUpdate {}
    Mock Register-PackageTaskCachedInstallerSignature -ModuleName TaskEffects {}
    Mock New-TempFile -ModuleName InstallerTracking { Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param($Uri, $DestinationPath)
      [IO.File]::WriteAllText($DestinationPath, 'installer')
      [pscustomobject]@{ DestinationPath = $DestinationPath; Sha256 = 'B' * 64; FinalUri = [string]$Uri; HttpStatusCode = 200; ResponseHeaders = '' }
    }
  }
  AfterEach {
    try { $Task.ArtifactOwner.Dispose() } finally {
      $Global:DumplingsPreference = $PreviousPreference
      $Global:DumplingsStorage = $PreviousStorage
      $Global:DumplingsOutput = $PreviousOutput
    }
  }
  It 'rejects <Case> callback files before hashing, observing signatures, or caching' -ForEach @(
    @{ Case = 'HTTP 200 with three of ten bytes'; Response = @{ StatusCode = 200; Headers = @{ 'Content-Range' = 'bytes 0-2/10'; 'Content-Length' = '10' } } }
    @{ Case = 'HTTP 200 with range even when length matches'; Response = @{ StatusCode = 200; Headers = @{ 'content-range' = 'bytes 0-2/10'; 'Content-Length' = '3' } } }
    @{ Case = 'HTTP 200 with short body but no range'; Response = @{ StatusCode = 200; Headers = @{ 'Content-Length' = @('10') } } }
    @{ Case = 'HTTP 200 with conflicting lengths'; Response = @{ StatusCode = 200; Headers = @{ 'Content-Length' = @('3', '10') } } }
    @{ Case = 'HTTP 200 with malformed header evidence'; Response = @{ StatusCode = 200; Headers = 'Content-Length: 10' } }
    @{ Case = 'HTTP 206 without a range header'; Response = @{ StatusCode = 206; Headers = @{} } }
    @{ Case = 'HTTP 404 with a body'; Response = @{ StatusCode = 404; Headers = @{} } }
    @{ Case = 'explicit incomplete file'; Response = $null; Transfer = @{ IsComplete = $false } }
    @{ Case = 'empty file with no response'; Response = $null; Empty = $true }
  ) {
    $Options.RequestKey = 'custom-incomplete'
    $Options.Download = {
      param($Uri, $DestinationPath)
      $Bytes = if ($Empty) { @() } else { 1, 2, 3 }
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]]@($Bytes))
      @{ Path = $DestinationPath; Response = $Response } + ($Transfer ?? @{})
    }.GetNewClosure()
    Mock Get-FileHash -ModuleName InstallerTracking { throw 'Unexpected hash of incomplete bytes' }
    Mock Register-PackageTaskInstallerSignature -ModuleName InstallerTracking { throw 'Unexpected signature observation' }
    $Task.InstallerSignatureRecords['fixture'] = @{ Baseline = @{ Presence = 'Signed'; VerificationStatus = 'Valid' } }
    $Options.ReadVersion = { throw 'Unexpected version read' }

    { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options } | Should -Throw '*did not produce a complete file*'

    Should -Invoke Get-FileHash -ModuleName InstallerTracking -Times 0 -Exactly
    Should -Invoke Register-PackageTaskInstallerSignature -ModuleName InstallerTracking -Times 0 -Exactly
    $Task.InstallerSignatureRecords.Count | Should -Be 1
    $Task.InstallerSignatureRecords['fixture'].Baseline.Presence | Should -BeExactly 'Signed'
    $Task.InstallerFiles.Count | Should -Be 0
    $Task.InstallerFileEvidence.Count | Should -Be 0
    $Task.PendingTaskUpdate | Should -BeNullOrEmpty
    @(Get-ChildItem -LiteralPath $TestDrive -File | Where-Object { $_.Name -match '^[0-9a-f]{32}$' }).Count | Should -Be 0
  }

  It 'does not publish while checking and completes a new task exactly once' {
    Mock Send-WinGetManifest -ModuleName TaskEffects { throw 'Unexpected submission' }
    $Task.MessageEnabled = $true
    $Superseded = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
    $Result = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
    { Complete-DumplingsTaskUpdate -Context $Task -Update $Superseded } | Should -Throw '*superseded*'
    $Superseded.Completed | Should -BeFalse
    foreach ($Path in $Superseded.Files.Values) { Test-Path -LiteralPath $Path | Should -BeFalse }
    $Task.InstallerFiles.Count | Should -Be 0
    $Task.WrittenStatePath | Should -BeNullOrEmpty
    Should -Invoke Show-DumplingsTaskState -ModuleName TaskUpdate -Times 0 -Exactly
    Should -Invoke New-Item -ModuleName TaskEffects -Times 0 -Exactly -ParameterFilter { $ItemType -eq 'SymbolicLink' }
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
    Should -Invoke Send-WinGetManifest -ModuleName TaskEffects -Times 0 -Exactly

    Complete-DumplingsTaskUpdate -Context $Task -Update $Result
    Complete-DumplingsTaskUpdate -Context $Task -Update $Result
    Should -Invoke Show-DumplingsTaskState -ModuleName TaskUpdate -Times 1 -Exactly
    Should -Invoke New-Item -ModuleName TaskEffects -Times 1 -Exactly -ParameterFilter { $ItemType -eq 'SymbolicLink' }
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
    Should -Invoke Send-WinGetManifest -ModuleName TaskEffects -Times 0 -Exactly
    Test-Path -LiteralPath $Task.WrittenStatePath | Should -BeTrue
    foreach ($Path in $Result.Files.Values) { Test-Path -LiteralPath $Path | Should -BeTrue }
    $Task.ArtifactOwner.Dispose()
    foreach ($Path in $Result.Files.Values) { Test-Path -LiteralPath $Path | Should -BeFalse }
  }
  It 'rejects foreign decisions, preserves PR policy, and honors disabled gates' {
    Mock Send-WinGetManifest -ModuleName TaskEffects { throw 'Unexpected submission' }
    $Other = New-LifecycleTask
    $Result = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
    try {
      { Complete-DumplingsTaskUpdate -Context $Other -Update $Result } | Should -Throw '*another task*'
      $Result.Completed | Should -BeFalse
    } finally { $Other.ArtifactOwner.Dispose() }
    Complete-DumplingsTaskUpdate -Context $Task -Update $Result
    $Task.LastState = Copy-Object $Task.CurrentState
    $Task.Status.Clear()
    $Global:DumplingsPreference = @{ Force = $true }
    $Result = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
    $Result.ShouldWrite | Should -BeTrue
    $Result.ShouldMessage | Should -BeTrue
    $Result.ShouldSubmit | Should -BeTrue
    Complete-DumplingsTaskUpdate -Context $Task -Update $Result
    $Task.Config.Contains('IgnorePRCheck') | Should -BeFalse
    Should -Invoke New-Item -ModuleName TaskEffects -Times 1 -Exactly -ParameterFilter { $ItemType -eq 'SymbolicLink' }
    Should -Invoke Send-WinGetManifest -ModuleName TaskEffects -Times 0 -Exactly
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
  }
  It 'retains borrowed custom files through successful and failed checks' {
    $Borrowed = Join-Path $TestDrive 'external.exe'
    [IO.File]::WriteAllText($Borrowed, 'caller-owned')
    $Options.RequestKey = 'borrowed'
    $Options.Download = { @{ Path = $Borrowed } }.GetNewClosure()
    $Result = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
    Complete-DumplingsTaskUpdate -Context $Task -Update $Result
    $Task.InstallerFiles[$Task.CurrentState.Installer[0].InstallerUrl] | Should -BeExactly $Borrowed
    $Task.ArtifactOwner.Dispose()
    [IO.File]::ReadAllText($Borrowed) | Should -BeExactly 'caller-owned'

    $Task = New-LifecycleTask
    $Options.ReadVersion = { throw 'failed' }
    { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options } | Should -Throw '*failed*'
    $Task.PendingTaskUpdate | Should -BeNullOrEmpty
    $Task.ArtifactOwner.Dispose()
    [IO.File]::ReadAllText($Borrowed) | Should -BeExactly 'caller-owned'
  }

  It 'keeps another authors PR blocking a same-version rebuild' {
    $First = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
    Complete-DumplingsTaskUpdate -Context $Task -Update $First
    $Task.LastState = Copy-Object $Task.CurrentState
    $Task.Status.Clear()
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param($Uri, $DestinationPath)
      [IO.File]::WriteAllText($DestinationPath, 'replacement')
      @{ DestinationPath = $DestinationPath; Sha256 = 'C' * 64; FinalUri = [string]$Uri; HttpStatusCode = 200; ResponseHeaders = '' }
    }
    $Result = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking $Options
    $Result.Outcome | Should -Be 'Rebuilt'
    $Result.ShouldSubmit | Should -BeTrue
    $Global:DumplingsPreference.WinGetOriginRepoOwner = 'TestBot'
    Mock Get-WinGetLocalRepoPath -ModuleName WinGetSubmission { $null }
    Mock Get-WinGetGitHubBranch -ModuleName WinGetSubmission { @{ object = @{ sha = 'A' * 40 } } }
    Mock Get-WinGetGitHubPackageVersion -ModuleName WinGetSubmission { '2.0' }
    Mock Get-WinGetGitHubApiTokenUser -ModuleName WinGetSubmission { @{ login = 'TestBot' } }
    Mock Find-WinGetGitHubPullRequest -ModuleName WinGetSubmission {
      @{ items = @(@{ number = 42; title = 'Update: Example.Package version 2.0'; html_url = 'https://example.test/pr/42'; user = @{ login = 'OtherAuthor' } }) }
    }
    Mock Read-WinGetGitHubManifests -ModuleName WinGetSubmission { throw 'Should not reach manifest reads' }
    { Complete-DumplingsTaskUpdate -Context $Task -Update $Result } | Should -Throw '*process will be terminated*'
    Should -Invoke Find-WinGetGitHubPullRequest -ModuleName WinGetSubmission -Times 1 -Exactly
    Should -Invoke Read-WinGetGitHubManifests -ModuleName WinGetSubmission -Times 0 -Exactly
    $Task.Config.Contains('IgnorePRCheck') | Should -BeFalse
  }
  AfterAll { Remove-Item Function:\Write-Log -ErrorAction Ignore }
}

Describe 'Value validator installer tracking' -Tag Unit, Offline {
  BeforeEach {
    $Global:TrackingBytes = [byte[]](10, 20, 30)
    $Global:TrackingHeaders = ''
    $Global:TrackingProbeHeaders = @{}
    $Global:TrackingVersion = '1.0.0'
    $Global:TrackingVersions = @{}
    $Global:TrackingReadCalls = [Collections.Generic.List[string]]::new()
    $Task = New-TrackingTask
    $ReadVersion = {
      param ($Path, $Installer)
      $null = $Path
      $Global:TrackingReadCalls.Add($Installer.Architecture)
      if ($Global:TrackingVersions.Contains($Installer.Architecture)) { return $Global:TrackingVersions[$Installer.Architecture] }
      return $Global:TrackingVersion
    }
    Mock New-TempFile -ModuleName InstallerTracking { Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking { throw 'Value validator must not probe HTTP headers.' }
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param ($Uri, $DestinationPath)
      [IO.File]::WriteAllBytes($DestinationPath, $Global:TrackingBytes)
      [pscustomobject]@{
        DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 200
        ResponseHeaders = "HTTP/1.1 200 OK`r`n"
        Sha256          = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Global:TrackingBytes))
      }
    }
  }

  It 'skips HTTP probes, fast-matches unchanged ValidatorValue, and reacts to changed bytes' {
    $Opts = @{ Validator = 'Value'; ValidatorValue = 'sha256:aaa'; ReadVersion = $ReadVersion }
    $First = Save-TrackingBaseline $Task $Opts
    $First.Outcome | Should -Be 'New'
    @($First.CandidateState.InstallerTracking.Artifacts.Values)[0].ValidatorKind | Should -BeExactly 'Value'
    @($First.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('sha256:aaa')

    $Second = Get-PackageTaskInstallerUpdate -Task $Task -Options $Opts
    $Second.Outcome | Should -Be 'Unchanged'
    $Second.ShouldWrite | Should -BeFalse
    Should -Invoke Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking -Times 0 -Exactly
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly

    $Global:TrackingBytes = [byte[]](40, 50, 60)
    $Global:TrackingVersion = '1.1.0'
    $Third = Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = 'sha256:bbb'; ReadVersion = $ReadVersion }
    $Third.Outcome | Should -Be 'Updated'
    $Third.ShouldSubmit | Should -BeTrue
    @($Third.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('sha256:bbb')
    Should -Invoke Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking -Times 0 -Exactly
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
  }

  It 'prevents CDN-lag blindness by refusing to cache a new ValidatorValue against unchanged bytes' {
    $OptsA = @{ Validator = 'Value'; ValidatorValue = 'token-A'; ReadVersion = $ReadVersion }
    $null = Save-TrackingBaseline $Task $OptsA

    # Upstream publishes token-B while CDN still serves bytes A
    $OptsB = @{ Validator = 'Value'; ValidatorValue = 'token-B'; ReadVersion = $ReadVersion }
    $Lagged = Get-PackageTaskInstallerUpdate -Task $Task -Options $OptsB
    $Lagged.Outcome | Should -Be 'Unchanged'
    @($Lagged.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('token-A')
    ($Lagged.Warnings -join "`n") | Should -Match 'ValidatorValue changed while downloaded bytes were unchanged'
    $Global:TrackingReadCalls.Count | Should -Be 1 # unchanged bytes + same reader skips ReadVersion

    # Next run: CDN now serves bytes B -> must NOT fast-match token-B; must download and publish!
    $Task.LastState = Copy-Object $Lagged.CandidateState
    $Global:TrackingBytes = [byte[]](99, 98, 97)
    $Global:TrackingVersion = '2.0.0'
    $Updated = Get-PackageTaskInstallerUpdate -Task $Task -Options $OptsB
    $Updated.Outcome | Should -Be 'Updated'
    $Updated.ShouldSubmit | Should -BeTrue
    @($Updated.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('token-B')
    Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 3 -Exactly
  }

  It 'does not prematurely cache an unconfirmed ValidatorValue when migrating from ETag on unchanged bytes' {
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
      [pscustomobject]@{ StatusCode = 200; Headers = @{ ETag = @('"v1"') }; RequestUri = 'https://example.test/setup.exe' }
    }
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param ($Uri, $DestinationPath)
      [IO.File]::WriteAllBytes($DestinationPath, $Global:TrackingBytes)
      [pscustomobject]@{
        DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 200
        ResponseHeaders = "HTTP/1.1 200 OK`r`nETag: `"v1`"`r`n"
        Sha256          = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Global:TrackingBytes))
      }
    }
    $null = Save-TrackingBaseline $Task @{ Validator = 'ETag'; ReadVersion = $ReadVersion }

    $Migrated = Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = 'token-unconfirmed'; ReadVersion = $ReadVersion }
    $Migrated.Outcome | Should -Be 'EvidenceChanged'
    @($Migrated.CandidateState.InstallerTracking.Artifacts.Values)[0].ValidatorKind | Should -BeExactly 'Value'
    @($Migrated.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -HaveCount 0

    # Because token-unconfirmed was not cached, once CDN finishes propagating bytes, the next run catches it
    $Task.LastState = Copy-Object $Migrated.CandidateState
    $Global:TrackingBytes = [byte[]](77, 88)
    $Global:TrackingVersion = '2.0.0'
    $Next = Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = 'token-unconfirmed'; ReadVersion = $ReadVersion }
    $Next.Outcome | Should -Be 'Updated'
    @($Next.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('token-unconfirmed')
  }

  It 'uses ordinal equality so soft-hyphens and decomposed Unicode never false-match' {
    $null = Save-TrackingBaseline $Task @{ Validator = 'Value'; ValidatorValue = "ab`u{00E9}"; ReadVersion = $ReadVersion }
    # Soft-hyphen variant and NFD decomposed variant must miss fast-match and download
    $SoftHyphen = Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = "a`u{00AD}b`u{00E9}"; ReadVersion = $ReadVersion }
    $SoftHyphen.Artifacts[0].Downloaded | Should -BeTrue
    $Decomposed = Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = "abe`u{0301}"; ReadVersion = $ReadVersion }
    $Decomposed.Artifacts[0].Downloaded | Should -BeTrue
  }

  It 'validates ValidatorValue strictly and supports per-installer override switching' {
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ReadVersion = $ReadVersion } } | Should -Throw '*ValidatorValue*'
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = '   '; ReadVersion = $ReadVersion } } | Should -Throw '*ValidatorValue*'
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = "bad`nval"; ReadVersion = $ReadVersion } } | Should -Throw '*ValidatorValue*'
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = "bad`u{0085}val"; ReadVersion = $ReadVersion } } | Should -Throw '*ValidatorValue*'
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = ('x' * 4097); ReadVersion = $ReadVersion } } | Should -Throw '*ValidatorValue*'
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = 12345; ReadVersion = $ReadVersion } } | Should -Throw '*ValidatorValue*'
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = @('arr'); ReadVersion = $ReadVersion } } | Should -Throw '*ValidatorValue*'
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'ETag'; ValidatorValue = 'nope'; ReadVersion = $ReadVersion } } | Should -Throw "*Validator = 'Value'*"
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = 'ok'; HeaderName = 'X-Test'; ReadVersion = $ReadVersion } } | Should -Throw '*cannot be combined*'
    { Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = 'ok'; Probe = { @{} }; RequestKey = 'k'; ReadVersion = $ReadVersion } } | Should -Throw '*cannot be combined*'

    # Multi-installer overrides switching into and out of Value
    $MultiTask = New-TrackingTask -Installers @(
      [ordered]@{ InstallerUrl = 'https://example.test/a.exe'; Architecture = 'x64' }
      [ordered]@{ InstallerUrl = 'https://example.test/b.exe'; Architecture = 'arm64' }
    )
    $Mixed = Get-PackageTaskInstallerUpdate -Task $MultiTask -Options @{
      Validator      = 'Value'
      ValidatorValue = 'root-token'
      ReadVersion    = $ReadVersion
      Installers     = @(
        @{ InstallerIndex = 0; ValidatorValue = 'x64-token' }
        @{ InstallerIndex = 1; Validator = 'Hash' }
      )
    }
    $Mixed.Outcome | Should -Be 'New'
    $Vals = @($Mixed.CandidateState.InstallerTracking.Artifacts.Values)
    $Vals[0].ValidatorKind | Should -BeExactly 'Value'
    $Vals[0].AcceptedValues | Should -Be @('x64-token')
    $Vals[1].ValidatorKind | Should -BeExactly 'Hash'
  }

  It 'supports LegacyState migration with non-string rejection and YAML string round-trip' {
    $Task.LastState = [ordered]@{
      Version        = '1.0.0'
      UpstreamDigest = '0123'
      Installer      = @([ordered]@{
          InstallerUrl    = 'https://example.test/setup.exe'
          Architecture    = 'x64'
          InstallerSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Global:TrackingBytes))
        })
      Locale         = @()
    }
    $Migrated = Get-PackageTaskInstallerUpdate -Task $Task -Options @{
      Validator      = 'Value'
      ValidatorValue = '0123'
      ReadVersion    = $ReadVersion
      LegacyState    = @{ ValidatorField = 'UpstreamDigest'; InstallerIndex = 0 }
    }
    $Migrated.Outcome | Should -Be 'EvidenceChanged'
    $Migrated.CandidateState.Contains('UpstreamDigest') | Should -BeFalse
    @($Migrated.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -Be @('0123')

    # Round-trip through powershell-yaml preserves numeric/boolean-looking strings
    $Yaml = ConvertTo-Yaml $Migrated.CandidateState
    $RoundTripped = ConvertFrom-Yaml -Yaml $Yaml -Ordered
    $Task.LastState = $RoundTripped
    $Fast = Get-PackageTaskInstallerUpdate -Task $Task -Options @{ Validator = 'Value'; ValidatorValue = '0123'; ReadVersion = $ReadVersion }
    $Fast.Outcome | Should -Be 'Unchanged'
    $Fast.Artifacts[0].Downloaded | Should -BeFalse

    # Non-string scalar in LegacyState.ValidatorField is ignored (not coerced to string)
    $Task.LastState = [ordered]@{
      Version        = '1.0.0'
      UpstreamDigest = 123
      Installer      = @([ordered]@{
          InstallerUrl    = 'https://example.test/setup.exe'
          Architecture    = 'x64'
          InstallerSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Global:TrackingBytes))
        })
      Locale         = @()
    }
    $NonStr = Get-PackageTaskInstallerUpdate -Task $Task -Options @{
      Validator      = 'Value'
      ValidatorValue = '123'
      ReadVersion    = $ReadVersion
      LegacyState    = @{ ValidatorField = 'UpstreamDigest'; InstallerIndex = 0 }
    }
    @($NonStr.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -HaveCount 0

    # HashSet[string] and nested singleton list are NOT unwrapped into valid legacy Value tokens
    $HashSetVal = [Collections.Generic.HashSet[string]]::new([string[]]@('0123'))
    $Task.LastState['UpstreamDigest'] = $HashSetVal
    $FromSet = Get-PackageTaskInstallerUpdate -Task $Task -Options @{
      Validator      = 'Value'
      ValidatorValue = '0123'
      ReadVersion    = $ReadVersion
      LegacyState    = @{ ValidatorField = 'UpstreamDigest'; InstallerIndex = 0 }
    }
    @($FromSet.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -HaveCount 0

    $Task.LastState['UpstreamDigest'] = @(,@('0123'))
    $FromNested = Get-PackageTaskInstallerUpdate -Task $Task -Options @{
      Validator      = 'Value'
      ValidatorValue = '0123'
      ReadVersion    = $ReadVersion
      LegacyState    = @{ ValidatorField = 'UpstreamDigest'; InstallerIndex = 0 }
    }
    @($FromNested.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -HaveCount 0

    # Public Get-DumplingsTaskUpdate also rejects HashSet[string] BEFORE Copy-Object normalizes it into Object[]
    $PubDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $PubDir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $PubDir 'Script.ps1') -Value ''
    $PubTask = New-DumplingsPackageTaskContext -Properties @{ Name = 'Example.HashSetLegacy'; Path = $PubDir; Config = @{ Type = 'PackageTask' } }
    try {
      $PubTask.Status.Clear()
      $PubTask.CurrentState.Installer = @([ordered]@{ InstallerUrl = 'https://example.test/setup.exe'; Architecture = 'x64' })
      $PubLast = [ordered]@{
        Version        = '1.0.0'
        UpstreamDigest = [Collections.Generic.HashSet[string]]::new([string[]]@('0123'))
        Installer      = @([ordered]@{
            InstallerUrl    = 'https://example.test/setup.exe'
            Architecture    = 'x64'
            InstallerSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Global:TrackingBytes))
          })
        Locale         = @()
      }
      $PubUpdate = Get-DumplingsTaskUpdate -Context $PubTask -LastState $PubLast -InstallerTracking @{
        Validator      = 'Value'
        ValidatorValue = '0123'
        ReadVersion    = $ReadVersion
        LegacyState    = @{ ValidatorField = 'UpstreamDigest'; InstallerIndex = 0 }
      }
      @($PubUpdate.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -HaveCount 0

      # Inherited LegacyState when an installer override switches to Validator = 'Value'
      $PubUpdateOv = Get-DumplingsTaskUpdate -Context $PubTask -LastState $PubLast -InstallerTracking @{
        Validator   = 'Hash'
        ReadVersion = $ReadVersion
        LegacyState = @{ ValidatorField = 'UpstreamDigest'; InstallerIndex = 0 }
        Installers  = @(@{ InstallerIndex = 0; Validator = 'Value'; ValidatorValue = '0123' })
      }
      @($PubUpdateOv.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -HaveCount 0
    } finally {
      $PubTask.ArtifactOwner.Dispose()
    }
  }
}

AfterAll {
  Remove-Variable TrackingBytes, TrackingHeaders, TrackingProbeHeaders, TrackingVersion, TrackingVersions, TrackingReadCalls -Scope Global -ErrorAction Ignore
}
