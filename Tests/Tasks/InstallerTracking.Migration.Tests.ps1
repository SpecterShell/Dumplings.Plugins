# SPDX-License-Identifier: Apache-2.0
. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

$Root = $Script:DumplingsRepositoryRoot
$Cases = @(
  @{ Name = '1IC.BPMN-RPAStudio'; Count = 1; Downloads = 1 }
  @{ Name = 'AnyDesk.AnyDesk'; Count = 1; Downloads = 1 }
  @{ Name = 'Ardisk.Ardisk'; Count = 1; Downloads = 1 }
  @{ Name = 'Alibaba.Taobao'; Count = 1; Downloads = 1 }
  @{ Name = 'ABC.PowerExtension'; Count = 1; Downloads = 1 }
  @{ Name = 'Untis.Untis.2026'; Count = 2; Downloads = 2 }
  @{ Name = 'Cjwdev.ADAccountResetTool'; Count = 2; Downloads = 1 }
  @{ Name = 'Bazwise.FolderSizeExplorer'; Count = 1; Downloads = 1 }
)

Describe 'Migrated versionless task scripts' -Tag Unit -Skip:(-not (Test-Path (Join-Path $Root 'Tasks/1IC.BPMN-RPAStudio/Script.ps1'))) {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package, Installer.MSI, Installer.PE, Installer.AdvancedInstaller, Content.Html, WinGet.Authoring
    $Root = $Script:DumplingsRepositoryRoot
    function global:Write-Log { param($Object, $Level) }
    # A stub keeps this suite independent of installed extraction utilities. It
    # produces only the two requested synthetic members, never runs a payload.
    function global:7z.exe {
      $Destination = @($args | Where-Object { $_ -like '-o*' })[0].Substring(2)
      [IO.File]::WriteAllText((Join-Path $Destination 'FolderSizeExplorer.msi'), 'fixture')
      [IO.File]::WriteAllText((Join-Path $Destination 'ReleaseNotes.txt'), "Version 2026.1.2.3 22-September-2026`n`nFixed an issue.`nVersion 2026.0.0.0")
    }
  }
  BeforeEach {
    $Global:DumplingsPreference = @{}
    Mock Invoke-WebRequest {
      param($Uri)
      if ($Uri -like '*jianghu*') { return '<div id="detailContent"><p><strong>V2026.1.2.3</strong> 2026.09.22</p><p>Fixed an issue.</p></div>' }
      if ($Uri -like '*releasenotes*') { return '<h2>2026.1.2 22.09.2026</h2><p>Fixed an issue.</p>' }
      return @{ Links = @(@{ href = 'fixture.zip' }, @{ href = 'fixture.exe' }) }
    }
    Mock Get-RedirectedUrl { 'https://example.test/folder-size.exe' }
    Mock Read-ProductVersionFromMsi { '2026.1.2.3' }
    Mock Read-ProductVersionFromExe { '2026.1.2.3' }
    Mock Read-FileVersionFromExe { '2026.1.2.3' }
    Mock Read-ProductVersionRawFromExe { [version]'2026.1.2.3' }
    Mock Expand-TempArchive { New-TempFolder }
    Mock Get-AdvancedInstallerMsiInfo { @{ DisplayVersion = '2026.1.2.3' } }
    Mock Get-WinGetInstallerReleaseDate -ModuleName WinGetManifestUpdate { $null }
    Mock Get-FileHash -ModuleName WinGetManifestUpdate { throw 'Tracking hashes should be reused' }
    Mock New-TempFile -ModuleName InstallerTracking { Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param($Uri, $DestinationPath)
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
      @{ DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 200; ResponseHeaders = "HTTP/1.1 200 OK`r`nETag: sample`r`nLast-Modified: Tue, 22 Sep 2026 10:00:00 GMT`r`nContent-Length: 3`r`nContent-MD5: opaque`r`nx-goog-hash: md5=opaque`r`n"; Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]](1, 2, 3))) }
    }
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
      @{ StatusCode = 200; Headers = @{ ETag = 'sample'; 'Last-Modified' = 'Tue, 22 Sep 2026 10:00:00 GMT'; 'Content-Length' = '3'; 'Content-MD5' = 'opaque'; 'x-goog-hash' = 'md5=opaque' } }
    }
  }

  It 'runs <Name> with synthetic responses and reuses its accepted validators' -ForEach $Cases {
    $Directory = New-Item (Join-Path $TestDrive $Name) -ItemType Directory -Force
    $Source = Join-Path $Root "Tasks/$Name"
    Copy-Item -LiteralPath "$Source/Script.ps1", "$Source/Config.yaml" -Destination $Directory.FullName
    if ($Name -eq 'Cjwdev.ADAccountResetTool') {
      Copy-Item -LiteralPath "$Source/Ice.ps1" -Destination $Directory.FullName
      Copy-Item -LiteralPath (Join-Path $Root 'Tasks/Cjwdev.Changelog') -Destination $TestDrive -Recurse
      Mock Invoke-WebRequest -ModuleName TaskIce {
        if ($Uri.AbsoluteUri -cne 'https://cjwdev.com/Software/AccountReset/VersionHistory.txt') { throw "Unexpected Ice request: $Uri" }
        $Text = @('VERSION HISTORY FOR CJWDEV ACCOUNT RESET TOOL', 'Version 2026.1.2.3', 'Fixed an issue.', 'Version 1.0') -join [Environment]::NewLine
        @{ RawContentStream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($Text)) }
      }
    }
    $Task = New-DumplingsPackageTaskContext -Properties @{ Name = $Name; Path = $Directory.FullName; Services = @{ publish = @() } }
    try {
      $ScriptCommand = Get-Command $Task.ScriptPath -CommandType ExternalScript
      $ScriptCommand.Parameters.Keys | Should -Contain 'Context'
      & $Task.ScriptPath -Context $Task
      $Task.CurrentState.Version | Should -Be '2026.1.2.3'
      $Task.CurrentState.Installer.Count | Should -Be $Count
      $Task.CurrentState.InstallerTracking.Artifacts.Count | Should -Be $Count
      $Task.InstallerFiles.Count | Should -Be $Downloads
      $Task.Config.Contains('IgnorePRCheck') | Should -BeFalse
      foreach ($Installer in $Task.CurrentState.Installer) { $Installer.InstallerSha256 | Should -Match '^[A-F0-9]{64}$' }
      if ($Name -eq 'Untis.Untis.2026') { $Task.CurrentState.RealVersion | Should -Be '2026' }
      if ($Name -eq 'Cjwdev.ADAccountResetTool') {
        Should -Invoke Get-AdvancedInstallerMsiInfo -Times 1 -Exactly -ParameterFilter { $Architecture -eq 'x86' }
        Should -Invoke Get-AdvancedInstallerMsiInfo -Times 1 -Exactly -ParameterFilter { $Architecture -eq 'x64' }
        Should -Invoke Invoke-WebRequest -ModuleName TaskIce -Times 1 -Exactly
      }
      if ($Name -in 'Alibaba.Taobao', 'Untis.Untis.2026', 'Cjwdev.ADAccountResetTool', 'Bazwise.FolderSizeExplorer') { $Task.CurrentState.Locale[0].Value | Should -Match 'Fixed an issue' }
      $OldInstallers = @($Task.CurrentState.Installer | ForEach-Object {
          [ordered]@{ Architecture = $_.Architecture ?? 'x64'; InstallerType = 'msi'; InstallerUrl = 'https://example.test/previous.msi'; InstallerSha256 = 'A' * 64; ProductCode = '{00000000-0000-0000-0000-000000000001}' }
        })
      $Locale = @{ PackageLocale = if ($Name -eq 'Untis.Untis.2026') { 'de-AT' } else { 'en-US' }; PackageName = $Name; Publisher = 'Test'; License = 'MIT'; ShortDescription = 'Synthetic migration check' }
      $Manifest = New-WinGetManifest -PackageIdentifier $Name -PackageVersion '1.0' -Installer $OldInstallers -DefaultLocalization $Locale
      $Updated = Update-WinGetManifest -Manifest $Manifest -PackageVersion ($Task.CurrentState.RealVersion ?? $Task.CurrentState.Version) -InstallerEntries $Task.CurrentState.Installer -LocaleEntries $Task.CurrentState.Locale -InstallerFiles $Task.InstallerFiles -InstallerFileEvidence $Task.InstallerFileEvidence -SkipInstallerAnalysis -Logger {}
      $Updated.Installers.Count | Should -Be $Count
      for ($Index = 0; $Index -lt $Count; $Index++) {
        $Updated.Installers[$Index].InstallerUrl | Should -Be ([uri]$Task.CurrentState.Installer[$Index].InstallerUrl).AbsoluteUri
        $Updated.Installers[$Index].InstallerSha256 | Should -Be $Task.CurrentState.Installer[$Index].InstallerSha256
        $Updated.Installers[$Index].ProductCode | Should -Be $OldInstallers[$Index].ProductCode
      }
      (Get-WinGetManifestValidationResult -Manifest $Updated).HasErrors | Should -BeFalse
      Should -Invoke Get-FileHash -ModuleName WinGetManifestUpdate -Times 0 -Exactly
      $Task.LastState = Copy-Object $Task.CurrentState
      $Task.CurrentState = [ordered]@{ Version = $null; Installer = @(); Locale = @() }
      $Task.Status.Clear()
      & $Task.ScriptPath -Context $Task
      Test-ObjectValueEqual $Task.LastState $Task.CurrentState | Should -BeTrue
      Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times $Downloads -Exactly
      Test-Path (Join-Path $Directory.FullName 'State.yaml') | Should -BeFalse
    } finally { $Task.ArtifactOwner.Dispose() }
  }
  Context 'HHDSoftware Hex Editor Neo ARM64 config.xml fallback' -Skip:(-not (Test-Path (Join-Path $Root 'Tasks/HHDSoftware.FreeHexEditorNeo/Script.ps1'))) {
    BeforeAll {
      $Global:HhdArm64Build = '9631'
      $Script:SavedSevenZipFunctions = @{}
      foreach ($FnName in '7zz', '7z', '7z.exe') {
        $Existing = Get-Item "Function:\$FnName" -ErrorAction SilentlyContinue
        if ($Existing) { $Script:SavedSevenZipFunctions[$FnName] = $Existing.ScriptBlock }
      }
      function global:Invoke-HhdMockSevenZip {
        param([object[]]$Arguments)
        $Destination = @($Arguments | Where-Object { $_ -like '-o*' })[0].Substring(2)
        $Xml = @"
<?xml version="1.0" encoding="utf-8"?>
<Setup><Configuration><MAJOR>8</MAJOR><MINOR>30</MINOR><REVISION>00</REVISION><BUILD>$($Global:HhdArm64Build)</BUILD></Configuration></Setup>
"@
        [IO.File]::WriteAllText((Join-Path $Destination 'config.xml'), $Xml)
      }
      function global:7zz { Invoke-HhdMockSevenZip -Arguments $args }
      function global:7z { Invoke-HhdMockSevenZip -Arguments $args }
      function global:7z.exe { Invoke-HhdMockSevenZip -Arguments $args }
    }

    BeforeEach {
      $Global:HhdArm64Build = '9631'
      Mock Invoke-WebRequest {
        '<div class="p-vh-item"><div class="p-vh-item-header-title">8.30.00.9631 11/18/2026</div><div class="p-vh-item-main-title">Changes</div><p>Fixed an issue.</p></div>'
      }
      Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
        param($Uri, $DestinationPath)
        $Bytes = if ([string]$Uri -like '*-arm64.exe') { [Text.Encoding]::UTF8.GetBytes('hhd-arm64-no-rt-version') } else { [Text.Encoding]::UTF8.GetBytes('hhd-x64-with-rt-version') }
        [IO.File]::WriteAllBytes($DestinationPath, $Bytes)
        @{ DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 200; ResponseHeaders = "HTTP/1.1 200 OK`r`nLast-Modified: Wed, 18 Nov 2026 06:31:00 GMT`r`nContent-Length: $($Bytes.Length)`r`n"; Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)) }
      }
      Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
        @{ StatusCode = 200; Headers = @{ 'Last-Modified' = 'Wed, 18 Nov 2026 06:31:00 GMT' } }
      }
      Mock Read-ProductVersionFromExe {
        param($Path)
        if ([IO.File]::ReadAllText($Path) -like 'hhd-arm64-*') { return $null }
        return '8.30.00.9631'
      }
    }

    It 'resolves <Name> version via PE for x64 and config.xml fallback for ARM64' -ForEach @(
      @{ Name = 'HHDSoftware.FreeHexEditorNeo' }
      @{ Name = 'HHDSoftware.HexEditorNeo' }
    ) {
      $Directory = New-Item (Join-Path $TestDrive "$Name-ok") -ItemType Directory -Force
      $Source = Join-Path $Root "Tasks/$Name"
      Copy-Item -LiteralPath "$Source/Script.ps1", "$Source/Config.yaml" -Destination $Directory.FullName
      $Task = New-DumplingsPackageTaskContext -Properties @{ Name = $Name; Path = $Directory.FullName; Services = @{ publish = @() } }
      try {
        & $Task.ScriptPath -Context $Task
        $Task.CurrentState.Version | Should -BeExactly '8.30.00.9631'
        $Task.CurrentState.Installer.Count | Should -Be 2
        $Task.CurrentState.InstallerTracking.Artifacts.Count | Should -Be 2
        foreach ($Installer in $Task.CurrentState.Installer) { $Installer.InstallerSha256 | Should -Match '^[A-F0-9]{64}$' }
        $Task.LastState = Copy-Object $Task.CurrentState
        $Task.CurrentState = [ordered]@{ Version = $null; Installer = @(); Locale = @() }
        $Task.Status.Clear()
        & $Task.ScriptPath -Context $Task
        Test-ObjectValueEqual $Task.LastState $Task.CurrentState | Should -BeTrue
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 2 -Exactly
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'rejects staggered ARM64 config.xml build mismatch for <Name> without replacing accepted state' -ForEach @(
      @{ Name = 'HHDSoftware.FreeHexEditorNeo' }
      @{ Name = 'HHDSoftware.HexEditorNeo' }
    ) {
      $Directory = New-Item (Join-Path $TestDrive "$Name-staggered") -ItemType Directory -Force
      $Source = Join-Path $Root "Tasks/$Name"
      Copy-Item -LiteralPath "$Source/Script.ps1", "$Source/Config.yaml" -Destination $Directory.FullName
      $Task = New-DumplingsPackageTaskContext -Properties @{ Name = $Name; Path = $Directory.FullName; Services = @{ publish = @() } }
      try {
        & $Task.ScriptPath -Context $Task
        $Accepted = Copy-Object $Task.CurrentState
        $Task.LastState = Copy-Object $Accepted
        $Task.CurrentState = [ordered]@{ Version = $null; Installer = @(); Locale = @() }
        $Task.Status.Clear()
        $Global:HhdArm64Build = '9632'
        Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
          @{ StatusCode = 200; Headers = @{ 'Last-Modified' = 'Thu, 19 Nov 2026 06:31:00 GMT' } }
        }
        Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
          param($Uri, $DestinationPath)
          $Bytes = if ([string]$Uri -like '*-arm64.exe') { [Text.Encoding]::UTF8.GetBytes('hhd-arm64-no-rt-version-9632') } else { [Text.Encoding]::UTF8.GetBytes('hhd-x64-with-rt-version') }
          [IO.File]::WriteAllBytes($DestinationPath, $Bytes)
          @{ DestinationPath = $DestinationPath; FinalUri = [string]$Uri; HttpStatusCode = 200; ResponseHeaders = "HTTP/1.1 200 OK`r`nLast-Modified: Thu, 19 Nov 2026 06:31:00 GMT`r`nContent-Length: $($Bytes.Length)`r`n"; Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)) }
        }
        { & $Task.ScriptPath -Context $Task } | Should -Throw '*inconsistent Version/RealVersion*'
        Test-ObjectValueEqual $Task.LastState $Accepted | Should -BeTrue
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    AfterAll {
      foreach ($FnName in '7zz', '7z', '7z.exe') {
        if ($Script:SavedSevenZipFunctions.ContainsKey($FnName)) {
          Set-Item -Path "Function:\global:$FnName" -Value $Script:SavedSevenZipFunctions[$FnName]
        } else {
          Remove-Item -Path "Function:\$FnName" -ErrorAction Ignore
        }
      }
      Remove-Item Function:\Invoke-HhdMockSevenZip -ErrorAction Ignore
      Remove-Variable -Scope Global -Name HhdArm64Build -ErrorAction Ignore
    }
  }

  AfterAll { Remove-Item Function:\Write-Log, Function:\7z.exe -ErrorAction Ignore }
}
