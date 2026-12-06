#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Qualified wrapper partial installer evidence' -Tag RealFixture -Skip:(-not $IsWindows) {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $Root = $Script:DumplingsPluginRoot
    $Plugins = Join-Path $Root 'Plugins'
    Import-Module "$Plugins/Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1" -ErrorAction Stop
    Import-Module "$Plugins/Installer.Toolkit/Libraries/Infrastructure/FileSystem.psm1" -ErrorAction Stop
    Import-Module "$Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerDiagnostics.psm1" -ErrorAction Stop
    Import-Module "$Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1" -ErrorAction Stop
    Import-Module "$Plugins/WinGet.Analysis.Partial/Libraries/WinGet/WinGetPartialAnalysis.psm1" -ErrorAction Stop
    Import-Module "$Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1" -ErrorAction Stop
    Import-Module "$Plugins/Installer.AdvancedInstaller/Libraries/Installers/AdvancedInstaller.psm1" -ErrorAction Stop
    $Msi = Import-Module "$Plugins/Installer.MSI/Libraries/Installers/MSI.psm1" -PassThru -ErrorAction Stop
    $Partial = Import-Module "$Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1" -PassThru -ErrorAction Stop
    $MsiReader = $Partial.ExportedFunctions['Get-MsiPartialInspection']
    $Reader = {
      param($Stream, $Offset, $Length, $MaximumReadBytes)
      & $MsiReader -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes -IncludeSummaryInformation
    }.GetNewClosure()
    $Families = @(
      Import-InstallerFamilyPlugin "$Plugins/Installer.Burn/Installer.Burn.psd1"
      Import-InstallerFamilyPlugin "$Plugins/Installer.InstallShield/Installer.InstallShield.psd1"
      Import-InstallerFamilyPlugin "$Plugins/Installer.AdvancedInstaller/Installer.AdvancedInstaller.psd1" -Service @{
        'installer.msi' = [pscustomobject]@{
          GetInfo          = $Msi.ExportedFunctions['Get-MsiInstallerInfo']
          GetPartialInfo   = $Partial.ExportedFunctions['Get-MsiPartialInfo']
          ResolveCondition = $Msi.ExportedFunctions['Resolve-MsiConditionExpression']
        }
      }
    )
    $Registry = New-InstallerFamilyRegistry -Plugin $Families
    if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) { Add-Type -LiteralPath (Join-Path $Root 'Tests/Services/WinGetHttpRangeFixture.cs') }

    function Get-PinnedWrapper {
      param([string]$Path, [string]$Sha256)
      $FullPath = Resolve-DumplingsTestFixturePath $Path
      if (![IO.File]::Exists($FullPath)) { Set-ItResult -Skipped -Because "Offline fixture unavailable: $Path"; return }
      Get-DumplingsTestFixtureHash -Path $FullPath | Should -BeExactly $Sha256
      $FullPath
    }
  }

  It 'matches static full inspection through the <Family> registry and a cold HTTP source' -ForEach @(
    @{
      Family = 'burn'; Type = 'burn'; Member = 'core.msi'; Length = 2256896L; Acquire = 'DecodedCabinetMember'
      Fixture = 'Installers/Burn/Python.Python.3.14/3.14.6/python-3.14.6-amd64.exe'; Sha256 = '14B3E9A710A3FCF0BD9B55AB6B60412BD91227563F813FC49040CABC0209E0BD'
      Options = @{ ContainerId = 'WixAttachedContainer'; PayloadId = 'core_AllUsers'; MaximumSpoolBytes = 2256896 }
      HttpBytes = 4MB; HttpRequests = 64
    }
    @{
      Family = 'installshield'; Type = 'exe'; Member = 'Dumplings InstallScript MSI.msi'; Length = 1230848L; Acquire = 'DecodedInstallShieldMember'
      Fixture = 'Builders/InstallShield/2026R1/Differential/InstallScriptMSI/setup.exe'; Sha256 = '42006EE3052B93960DFB3E126A846A18072E8A47C3D2C142D1D30EEE1E2F4B4B'
      Options = @{ MaximumSpoolBytes = 2MB }; HttpBytes = 1MB; HttpRequests = 32
    }
    @{
      Family = 'advanced-installer'; Type = 'exe'; Member = 'AccountResetInstaller.x64.msi'; Length = 564736L; Acquire = 'DirectMsiRange'
      Fixture = 'Installers/AdvancedInstaller/Cjwdev.ADAccountResetTool/Current/AccountResetInstaller.zip'; Sha256 = 'E1E2E1391F6EE398FDE9C1F9282EA1F97E2E51E26E5CACFF31FAFA1174DEAD27'
      Options = @{ Architecture = 'x64'; MaximumReadBytes = 2MB }; HttpBytes = 2MB; HttpRequests = 40
    }
  ) {
    $Path = Get-PinnedWrapper $Fixture $Sha256
    if (!$Path) { return }
    $ArtifactSha256 = $Sha256
    if ($Family -eq 'advanced-installer') {
      $Zip = [IO.Compression.ZipFile]::OpenRead($Path)
      $Path = Join-Path $TestDrive 'AccountResetInstaller.exe'
      try { [IO.Compression.ZipFileExtensions]::ExtractToFile($Zip.GetEntry('AccountResetInstaller.exe'), $Path) }
      finally { $Zip.Dispose() }
      $ArtifactSha256 = (Get-FileHash -LiteralPath $Path).Hash
    }
    $FullArguments = @{ Registry = $Registry; Family = $Family; Path = $Path }
    $Full = if ($Family -eq 'burn') {
      $Destination = Join-Path $TestDrive 'full-burn'
      $Extracted = (Invoke-InstallerFamilyOperation @FullArguments -Operation Expand -Options @{ DestinationPath = $Destination; Name = 'a0'; CollisionAction = 'Error'; MaximumExpandedBytes = $Length }).Result
      $Extracted | Should -HaveCount 1
      $Extracted.Name | Should -BeExactly $Member
      (Get-FileHash -LiteralPath $Extracted.FullName).Hash | Should -BeExactly '17015D877EA07D71F2DA6A57DD3C2F94F737DEE503F28C87F35F700251896E94'
      & $Msi.ExportedFunctions['Get-MsiInstallerInfo'] -Path $Extracted.FullName
    } else {
      $FullOptions = if ($Family -eq 'advanced-installer') { @{ Architecture = 'x64' } } else { @{} }
      (Invoke-InstallerFamilyOperation @FullArguments -Operation Selected-Msi -Options $FullOptions).Result
    }
    $Full.ProductCode | Should -Not -BeNullOrEmpty

    # Prohibit a probe once the independent full-file oracle has completed.
    $Registry.ByName[$Family].Probe = { throw 'A wrapper partial request must never probe.' }
    $Options = @{ ReadMsi = $Reader; MaximumMsiReadBytes = 1MB } + $Options
    $Borrowed = [IO.File]::OpenRead($Path)
    try {
      $Borrowed.Position = 17
      $Local = Invoke-InstallerFamilyOperation -Registry $Registry -Family $Family -Stream $Borrowed -Operation InspectPartial -Options $Options
      $Borrowed.CanRead | Should -BeTrue
      $Borrowed.Position | Should -Be 17
    } finally { $Borrowed.Dispose() }
    $Local.Applicability | Should -BeExactly 'indeterminate'
    $Local.Candidates | Should -BeNullOrEmpty
    $Evidence = $Local.Result
    $Evidence.Status | Should -BeExactly 'Complete' -Because $Evidence.Diagnostic
    $Evidence.Selection.FilePath | Should -BeExactly $Member
    $Evidence.Selection.Acquisition | Should -BeExactly $Acquire
    ($Evidence.Selection.DecodedLength ?? $Evidence.Selection.Length) | Should -Be $Length
    $Evidence.ObtainedFields | Should -BeExactly @('Msi')
    $Evidence.UnavailableFields | Should -BeNullOrEmpty
    $Evidence.Metadata.Msi.ObtainedFields | Should -BeExactly @('Properties', 'SummaryInformation')
    $Properties = $Evidence.Metadata.Msi.Metadata.Properties
    $Properties.ProductCode | Should -BeExactly $Full.ProductCode
    $Properties.UpgradeCode | Should -BeExactly $Full.UpgradeCode
    $Properties.ProductVersion | Should -BeExactly $Full.DisplayVersion
    $Properties.ProductName | Should -BeExactly $Full.DisplayName
    $Properties.Manufacturer | Should -BeExactly $Full.Publisher
    $Evidence.MsiBytesRead | Should -BeGreaterThan 0
    $Evidence.MsiBytesRead | Should -BeLessThan $Length

    if ($Family -cne 'burn') {
      $Unqualified = $Options.Clone()
      $Unqualified.ReadMsi = { throw 'An unsupported selection must not reach the MSI reader.' }
      if ($Family -ceq 'installshield') { $Unqualified.MaximumSpoolBytes = 0 }
      else { $Unqualified.Remove('Architecture') }
      $Rejected = Invoke-InstallerFamilyOperation @FullArguments -Operation InspectPartial -Options $Unqualified
      $Rejected.DiagnosticKind | Should -BeExactly 'Unsupported' -Because $Rejected.DiagnosticMessage
      $Rejected.Result.UnavailableFields | Should -BeExactly @('Msi')
      $Rejected.Result.Metadata | Should -BeNullOrEmpty
    }

    $FixtureServer = [Dumplings.Tests.HttpRangeFixture]::FromFile('Valid', $Path)
    try {
      $Installer = @{ InstallerType = $Type; InstallerUrl = $FixtureServer.Url; InstallerSha256 = $ArtifactSha256 }
      $State = @{}
      $Factory = {
        param($Uri)
        $State.Source = New-WinGetHttpRangeStream -Uri $Uri -MaxBytes $HttpBytes -MaxRequests $HttpRequests -TimeoutSec 30 -RecordRanges
        $State.Source
      }.GetNewClosure()
      $Service = New-WinGetPartialInstallerService -Registry $Registry -Family $Family -Options $Options -OpenStream $Factory
      $OnDisk = & $Service.InspectPartial -Installer $Installer -Path $Path
      $OnDisk.Status | Should -BeExactly 'Complete' -Because $OnDisk.Diagnostic
      $OnDisk.AvailableFields | Should -BeNullOrEmpty
      $OnDisk.Metadata.Count | Should -Be 0
      $FixtureServer.Requests.Count | Should -Be 0
      $Remote = & $Service.InspectPartial -Installer $Installer
      $Remote.Status | Should -BeExactly 'Complete' -Because $Remote.Diagnostic
      $Remote.EvidenceOnly | Should -BeTrue
      $Remote.WholeFileVerified | Should -BeFalse
      $Remote.AvailableFields | Should -BeNullOrEmpty
      $Remote.Metadata.Count | Should -Be 0
      $State.Source.CanRead | Should -BeFalse
      ($Remote.Evidence | ConvertTo-Json -Depth 12 -Compress) | Should -BeExactly ($Evidence | ConvertTo-Json -Depth 12 -Compress)
      ($Remote | ConvertTo-Json -Depth 12 -Compress) | Should -Not -Match 'fixture-secret|127\.0\.0\.1'
      $Requests = $FixtureServer.Requests.ToArray()
      $Remote.Transport.Requests | Should -Be $Requests.Count
      $Remote.Transport.ResponseBodyBytes | Should -Be ($Requests | Measure-Object -Property BodyBytesWritten -Sum).Sum
      $Remote.Transport.ResponseBodyBytes | Should -BeLessThan (Get-Item -LiteralPath $Path).Length
      $Remote.Transport.ResponseBodyBytes | Should -BeLessOrEqual $HttpBytes
      @($Requests | Where-Object { $_.Method -cne 'GET' -or $_.StatusCode -ne 206 }) | Should -HaveCount 0
      $Remote.Transport.Ranges.Count | Should -Be $Requests.Count
      Write-Verbose ("${Family}: {0} of {1} response bytes, {2} requests, {3} outer and {4} MSI logical bytes" -f
        $Remote.Transport.ResponseBodyBytes, (Get-Item -LiteralPath $Path).Length, $Remote.Transport.Requests, $Evidence.BytesRead, $Evidence.MsiBytesRead) -Verbose:($env:DUMPLINGS_TEST_RANGE_METRICS -eq '1')
    } finally { $FixtureServer.Dispose() }
  }

  It 'keeps Burn selection and costs when the MSI read cannot complete' {
    $Path = Get-PinnedWrapper (Resolve-DumplingsTestFixtureCatalogPath 'python-3.14.6-amd64.exe') '14B3E9A710A3FCF0BD9B55AB6B60412BD91227563F813FC49040CABC0209E0BD'
    if (!$Path) { return }
    $Options = @{ ContainerId = 'WixAttachedContainer'; PayloadId = 'core_AllUsers'; MaximumSpoolBytes = 2256896; MaximumMsiReadBytes = 32; ReadMsi = $Reader }
    $Result = Read-WinGetPartialInstallerMetadata -Installer @{ InstallerType = 'burn' } -Registry $Registry -Family burn -Path $Path -Options $Options
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly 'LimitExceeded' -Because $Result.Diagnostic
    $Result.Evidence.Selection.PayloadId | Should -BeExactly 'core_AllUsers'
    $Result.Evidence.Selection.ContainerId | Should -BeExactly 'WixAttachedContainer'
    $Result.Evidence.Selection.SourceName | Should -BeExactly 'a0'
    $Result.Evidence.BytesRead | Should -BeGreaterThan 0
    $Result.Evidence.MsiBytesRead | Should -BeLessOrEqual 32
    $Result.Evidence.UnavailableFields | Should -BeExactly @('Msi')
    $Result.Evidence.Metadata | Should -BeNullOrEmpty
    $Result.Metadata | Should -BeNullOrEmpty
  }

  It 'keeps the original LZX Burn bundle unsupported without invoking the MSI reader' {
    $Path = Get-PinnedWrapper (Resolve-DumplingsTestFixtureCatalogPath 'GrammarlyAddInSetup6.8.263.exe') 'DF9A7D7A30CB6D60D0C5EFC1AC052D664983F04C137A1BE43A477CD08660686C'
    if (!$Path) { return }
    $State = @{ Reads = 0 }
    $Options = @{ ContainerId = 'WixAttachedContainer'; PayloadId = 'GrammarlyInstallerId_x64'; MaximumSpoolBytes = 675840; ReadMsi = {
        $State.Reads++
      }.GetNewClosure() 
    }
    $Result = Invoke-InstallerFamilyOperation -Registry $Registry -Family burn -Path $Path -Operation InspectPartial -Options $Options
    $Result.DiagnosticKind | Should -BeExactly 'Unsupported'
    $Result.Result.Diagnostic | Should -BeLike '*stored and MSZIP*'
    $Result.Result.UnavailableFields | Should -BeExactly @('Msi')
    $Result.Result.Metadata | Should -BeNullOrEmpty
    $State.Reads | Should -Be 0
  }
}
