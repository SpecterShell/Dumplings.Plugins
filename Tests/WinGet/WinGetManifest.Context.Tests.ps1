. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\WinGetManifestTestSetup.ps1')

Describe 'Manifest update operation ownership and cache isolation' -Tag Unit {
  InModuleScope WinGetManifestUpdate {
    BeforeAll {
      function Get-ParserRecorderSpy {
        $Recorder = [pscustomobject]@{
          Registrations = [Collections.Generic.List[object]]::new()
          Samples       = [Collections.Generic.List[object]]::new()
        }
        $Recorder | Add-Member ScriptMethod RegisterBreakdown {
          param($Stage, $Section, $Column, [string[]]$Labels)
          $this.Registrations.Add(@{ Stage = $Stage; Section = $Section; Column = $Column; Labels = $Labels })
          $Counter = [pscustomobject]@{ Labels = $Labels; Samples = $this.Samples }
          $Counter | Add-Member ScriptMethod Record {
            param([int]$Bucket, [long]$StartedAt)
            $this.Samples.Add(@{ Label = $this.Labels[$Bucket]; StartedAt = $StartedAt })
          }
          $Counter
        }
        $Recorder
      }
    }
    BeforeEach {
      $FilePath = Join-Path $TestDrive 'source.bin'
      [IO.File]::WriteAllBytes($FilePath, [byte[]](1, 2, 3))
      $Context = New-WinGetManifestUpdateContext
    }
    AfterEach { Close-WinGetManifestUpdateContext $Context }

    It 'upgrades historical manifests and their serialized headers to schema 1.28.0' {
      Mock Update-WinGetInstallerManifestInstallers { $OldInstallers }
      $Manifest = New-WinGetManifestModel -PackageIdentifier 'Test.SchemaUpdate' -PackageVersion '1.0.0' -ManifestVersion '1.12.0' -InstallerDefaults ([ordered]@{}) -Installers @([ordered]@{ Architecture = 'x64'; InstallerType = 'portable'; InstallerUrl = 'https://example.test/app.exe'; InstallerSha256 = 'A' * 64 }) -DefaultLocalization ([ordered]@{ PackageLocale = 'en-US'; Publisher = 'Test'; PackageName = 'Schema Update'; License = 'MIT'; ShortDescription = 'Tests schema upgrades.' }) -Localizations @([ordered]@{ PackageLocale = 'zh-CN'; ShortDescription = 'Localized schema test.' })

      $Updated = Update-WinGetManifest -Manifest $Manifest -PackageVersion '2.0.0' -InstallerEntries @([ordered]@{ Architecture = 'x64' }) -Logger {}
      $Bundle = ConvertTo-WinGetManifestYaml -Manifest $Updated

      $Manifest.ManifestVersion | Should -Be '1.12.0'
      $Updated.ManifestVersion | Should -Be '1.28.0'
      foreach ($Content in @($Bundle.Version, $Bundle.Installer, $Bundle.Locale['en-US'], $Bundle.Locale['zh-CN'])) {
        $Content | Should -Match 'winget-manifest\.[A-Za-z]+\.1\.28\.0\.schema\.json'
        $Content | Should -Match '(?m)^ManifestVersion: 1\.28\.0\r?$'
      }
      Should -Invoke Update-WinGetInstallerManifestInstallers -Times 1 -Exactly
    }

    It 'indexes literal selectors while keeping queries and wildcard entries in authored order' {
      $Entries = @(@{ Architecture = 'x86' }, @{ Query = { $true } }, @{ Architecture = 'x64' }, @{ InstallerUrl = 'https://example.test/all' }, @{ Query = @{ Scope = 'user' } })
      $Index = New-WinGetInstallerEntryIndex $Entries
      @(Get-WinGetInstallerEntryCandidate $Index @{ Architecture = 'x64'; Scope = 'machine' }) | Should -Be @(1, 2, 3, 4)
      @(Get-WinGetInstallerEntryCandidate $Index @{ Architecture = 'X64' }) | Should -Be @(1, 3, 4)
      @(Get-WinGetInstallerEntryCandidate $Index @{}) | Should -Be @(1, 3, 4)
    }

    It 'reuses exact parser requests but separates architecture, scope and command line' {
      Mock Get-WinGetKnownInstallerManifestInfo { [pscustomobject]@{ ProductCode = 'Evidence' } }
      $Arguments = @{ Path = $FilePath; InstallerType = 'nullsoft'; Architecture = 'x64'; Scope = 'machine'; CommandLine = '/S' }
      $First = Invoke-WinGetUpdateParser $Context $Arguments
      $Second = Invoke-WinGetUpdateParser $Context $Arguments
      [object]::ReferenceEquals($First, $Second) | Should -BeTrue
      $Arguments.Architecture = 'arm64'
      $null = Invoke-WinGetUpdateParser $Context $Arguments
      $Arguments.Scope = 'user'
      $null = Invoke-WinGetUpdateParser $Context $Arguments
      $Arguments.CommandLine = '/S /currentuser'
      $null = Invoke-WinGetUpdateParser $Context $Arguments
      Should -Invoke Get-WinGetKnownInstallerManifestInfo -Times 4 -Exactly
    }

    It 'does not cache failed parsing or reuse a changed artifact' {
      Mock Get-WinGetKnownInstallerManifestInfo { throw 'parser failure' }
      $Arguments = @{ Path = $FilePath; InstallerType = 'inno' }
      { Invoke-WinGetUpdateParser $Context $Arguments } | Should -Throw '*parser failure*'
      $Context.ParserResults.Count | Should -Be 0
      Mock Get-WinGetKnownInstallerManifestInfo { [pscustomobject]@{ ProductCode = 'Evidence' } }
      $null = Invoke-WinGetUpdateParser $Context $Arguments
      [IO.File]::WriteAllBytes($FilePath, [byte[]](4, 5, 6, 7))
      $null = Invoke-WinGetUpdateParser $Context $Arguments
      $Context.ParserResults.Count | Should -Be 2
    }

    It 'measures actual parser misses and uses the returned generic parser name' {
      $Recorder = Get-ParserRecorderSpy
      $Context.Performance = $Recorder
      Mock Get-WinGetGenericInstallerManifestInfo { [pscustomobject]@{ ParserName = '7z SFX' } }
      $Arguments = @{ Path = $FilePath; Architecture = 'x64'; Logger = {} }
      $null = Invoke-WinGetUpdateParser $Context $Arguments -Generic
      $null = Invoke-WinGetUpdateParser $Context $Arguments -Generic
      $Arguments.Architecture = 'arm64'
      $null = Invoke-WinGetUpdateParser $Context $Arguments -Generic
      Should -Invoke Get-WinGetGenericInstallerManifestInfo -Times 2 -Exactly
      $Recorder.Registrations | Should -HaveCount 1
      $Recorder.Registrations[0].Stage | Should -BeExactly 'Parsing'
      $Recorder.Registrations[0].Section | Should -BeExactly 'Parsers'
      $Recorder.Registrations[0].Column | Should -BeExactly 'Parser'
      $Recorder.Samples | Should -HaveCount 2
      foreach ($Sample in $Recorder.Samples) {
        $Sample.Label | Should -BeExactly '7z SFX'
        $Sample.StartedAt | Should -BeGreaterThan 0
      }
    }

    It 'records the declared family on failures and still propagates the parser error' {
      $Recorder = Get-ParserRecorderSpy
      $Context.Performance = $Recorder
      Mock Get-WinGetKnownInstallerManifestInfo { throw 'parser failure: C:\private\setup.exe' }
      $Arguments = @{ Path = $FilePath; InstallerType = 'wix' }
      { Invoke-WinGetUpdateParser $Context $Arguments } | Should -Throw '*parser failure: C:\private\setup.exe*'
      { Invoke-WinGetUpdateParser $Context $Arguments } | Should -Throw '*parser failure: C:\private\setup.exe*'
      $Context.ParserResults.Count | Should -Be 0
      $Recorder.Samples | Should -HaveCount 2
      $Recorder.Samples.Label | Should -BeExactly @('Windows Installer', 'Windows Installer')
    }

    It 'does not coerce malformed label objects or evaluate parser properties for telemetry' {
      $Recorder = Get-ParserRecorderSpy
      $Context.Performance = $Recorder
      Mock Get-WinGetGenericInstallerManifestInfo { [pscustomobject]@{ ParserName = @('NSIS') } }
      $Arguments = @{ Path = $FilePath; Architecture = 'x64'; Logger = {} }
      $null = Invoke-WinGetUpdateParser $Context $Arguments -Generic
      Mock Get-WinGetGenericInstallerManifestInfo {
        $Result = [pscustomobject]@{}
        $Result | Add-Member ScriptProperty ParserName { throw 'Do not evaluate' }
        $Result
      }
      $Arguments.Architecture = 'arm64'
      $null = Invoke-WinGetUpdateParser $Context $Arguments -Generic
      $Recorder.Samples | Should -HaveCount 2
      $Recorder.Samples.Label | Should -BeExactly @('Generic EXE (unresolved)', 'Generic EXE (unresolved)')
    }

    It 'uses canonical names and never sends raw parser names, identities or errors to the host' {
      $Recorder = Get-ParserRecorderSpy
      $Context.Performance = $Recorder
      Mock Get-WinGetKnownInstallerManifestInfo { [pscustomobject]@{ ParserName = 'iNNo' } }
      $null = Invoke-WinGetUpdateParser $Context @{ Path = $FilePath; InstallerType = 'nullsoft' }
      Mock Get-WinGetKnownInstallerManifestInfo { [pscustomobject]@{ ParserName = 'https://example.invalid/release?id=Secret.Package' } }
      $null = Invoke-WinGetUpdateParser $Context @{ Path = $FilePath; InstallerType = 'appx' }
      { Invoke-WinGetUpdateParser $Context @{ Path = $FilePath; InstallerType = 'C:\private\setup.exe' } } | Should -Throw '*ValidateSet*'
      Mock Get-WinGetGenericInstallerManifestInfo { [pscustomobject]@{ ParserName = 'Generic EXE' } }
      $null = Invoke-WinGetUpdateParser $Context @{ Path = $FilePath; Logger = {} } -Generic
      Mock Get-WinGetGenericInstallerManifestInfo { throw 'parser error: C:\private\setup.exe' }
      { Invoke-WinGetUpdateParser $Context @{ Path = $FilePath; Architecture = 'x64'; Logger = {} } -Generic } | Should -Throw '*parser error*'
      $Recorder.Samples.Label | Should -BeExactly @('Inno Setup', 'MSIX/AppX', 'Unknown', 'Generic EXE (unresolved)', 'Generic EXE (unresolved)')
      (ConvertTo-Json -InputObject @($Recorder.Registrations, $Recorder.Samples) -Depth 5) | Should -Not -Match 'example\.invalid|Secret\.Package|private|setup\.exe|parser error'
    }

    It 'does not require a recorder when performance is disabled' {
      $Context.Performance = $null
      Mock Get-WinGetKnownInstallerManifestInfo { [pscustomobject]@{ ParserName = 'NSIS' } }
      (Invoke-WinGetUpdateParser $Context @{ Path = $FilePath; InstallerType = 'nullsoft' }).ParserName | Should -BeExactly 'NSIS'
      $Context.ParserResults.Count | Should -Be 1
    }

    It 'hashes a borrowed artifact once and leaves it intact after cleanup' {
      Mock Get-FileHash { [pscustomobject]@{ Hash = ('A' * 64) } }
      Mock Get-WinGetInstallerReleaseDate { $null }
      $Installer = [ordered]@{ InstallerUrl = 'https://example.test/setup'; InstallerType = 'exe'; Architecture = 'x64' }
      $Arguments = @{ Installer = $Installer; OldInstaller = $Installer; InstallerEntry = [ordered]@{}; InstallerFiles = @{ $Installer.InstallerUrl = $FilePath }; SkipInstallerAnalysis = $true; Logger = {}; Operation = $Context }
      $null = Update-WinGetInstallerManifestInstallerMetadata @Arguments
      $null = Update-WinGetInstallerManifestInstallerMetadata @Arguments
      Should -Invoke Get-FileHash -Times 1 -Exactly
      Close-WinGetManifestUpdateContext $Context
      Test-Path -LiteralPath $FilePath | Should -BeTrue
    }

    It 'removes owned extraction trees and downloads idempotently without removing borrowed files' {
      $Directory = New-Item (Join-Path $TestDrive 'extracted') -ItemType Directory
      $Owned = Join-Path $TestDrive 'download.bin'
      [IO.File]::WriteAllText($Owned, 'owned')
      $null = $Context.OwnedDirectories.Add($Directory.FullName)
      $null = $Context.OwnedFiles.Add($Owned)
      Close-WinGetManifestUpdateContext $Context
      Close-WinGetManifestUpdateContext $Context
      Test-Path $Owned | Should -BeFalse
      Test-Path $Directory.FullName | Should -BeFalse
      Test-Path $FilePath | Should -BeTrue
    }

    It 'reuses a tracking hash only while its local file identity matches' {
      Mock Get-FileHash { [pscustomobject]@{ Hash = ('B' * 64) } }
      Mock Get-WinGetInstallerReleaseDate { $null }
      $Context.FileEvidence[$FilePath] = @{ Identity = Get-InstallerTrackingFileIdentity $FilePath; Sha256 = 'A' * 64 }
      $Installer = [ordered]@{ InstallerUrl = 'https://example.test/setup'; InstallerType = 'exe'; Architecture = 'x64' }
      $Arguments = @{ Installer = $Installer; OldInstaller = $Installer; InstallerEntry = [ordered]@{}; InstallerFiles = @{ $Installer.InstallerUrl = $FilePath }; SkipInstallerAnalysis = $true; Logger = {}; Operation = $Context }
      $null = Update-WinGetInstallerManifestInstallerMetadata @Arguments
      $Installer.InstallerSha256 | Should -Be ('A' * 64)
      Should -Invoke Get-FileHash -Times 0 -Exactly
      [IO.File]::WriteAllBytes($FilePath, [byte[]](4, 5, 6, 7))
      $null = Update-WinGetInstallerManifestInstallerMetadata @Arguments
      $Installer.InstallerSha256 | Should -Be ('B' * 64)
      Should -Invoke Get-FileHash -Times 1 -Exactly
    }

  }
}
