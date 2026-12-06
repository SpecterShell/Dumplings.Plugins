. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS Unity Editor 2022.3.62f1' -Tag 'RealFixture' {
  BeforeAll {
    $Name = 'UnitySetup64-2022.3.62f1.exe'
    $RelativePath = Resolve-DumplingsTestFixtureCatalogPath -Name $Name
    $Uri = 'https://netstorage.unity3d.com/unity/4af31df58517/Windows64EditorInstaller/UnitySetup64-2022.3.62f1.exe'
    $Sha256 = 'DE6959591114820F1A40032B87B7AF912B48851576325A754725FB5D484DD77B'
    $UnityEditor = Resolve-DumplingsTestFixturePath -RelativePath $RelativePath
    if (-not (Test-Path -LiteralPath $UnityEditor -PathType Leaf) -and
      $env:DUMPLINGS_DOWNLOAD_LARGE_TEST_FIXTURES -eq '1' -and $env:DUMPLINGS_TEST_OFFLINE -ne '1') {
      $UnityEditor = Get-DumplingsTestFixture -RelativePath $RelativePath -Uri $Uri -Sha256 $Sha256
    }
    $UnityAvailable = Test-Path -LiteralPath $UnityEditor -PathType Leaf
    if ($UnityAvailable) {
      (Get-Item -LiteralPath $UnityEditor).Length | Should -Be 3696796104L
      (Test-DumplingsTestFixtureCacheEntry -Path $UnityEditor -Sha256 $Sha256) | Should -BeTrue
    }

    function Skip-MissingUnityEditor {
      if ($UnityAvailable) { return $false }
      Set-ItResult -Skipped -Because 'The 3.7 GB Unity Editor fixture is not cached. To acquire it in an online run, set DUMPLINGS_DOWNLOAD_LARGE_TEST_FIXTURES=1.'
      return $true
    }
  }

  It 'recognizes the outer installer with an archive span above Int32.MaxValue' {
    if (Skip-MissingUnityEditor) { return }

    $Probe = Get-NSISProbe -Path $UnityEditor
    $Probe.Applicability | Should -BeExactly 'match'
    $Probe.Role | Should -BeExactly 'outer'
    $Probe.Context.StubOffset | Should -Be 0L
    $Probe.Context.Offset | Should -Be 88064L
    $Probe.Context.LengthOfHeader | Should -Be 3900202L
    $Probe.Context.LengthOfFollowingData | Should -BeGreaterThan ([int]::MaxValue)
    $Probe.Context.LengthOfFollowingData | Should -Be 3696697429L
    ([long]$Probe.Context.Offset + $Probe.Context.LengthOfFollowingData) | Should -BeLessThan 3696796104L
  }

  It 'recovers the Editor uninstall identity rather than Unity Hub metadata' {
    if (Skip-MissingUnityEditor) { return }

    $Info = Get-NSISInfo -Path $UnityEditor -Architecture x64
    $Info.InstallerType | Should -BeExactly 'nullsoft'
    $Info.ParserVersionInfo.FirstHeaderFlagRoute | Should -BeExactly 'nsisbi-narrow-records'
    $Info.Scope | Should -BeExactly 'machine'
    $Info.DisplayName | Should -BeExactly 'Unity 2022.3.62f1'
    $Info.DisplayVersion | Should -BeExactly '2022.3.62f1'
    $Info.DefaultInstallLocation | Should -BeNullOrEmpty
    $Info.ProductCode | Should -BeExactly 'Unity 2022.3.62f1'
    $Info.AppsAndFeaturesEntries.ProductCode | Should -Contain 'Unity 2022.3.62f1'
  }

  It 'extracts only the bounded embedded AccessControl payload without a sidecar' {
    if (Skip-MissingUnityEditor) { return }

    # The compiled File entries reference offset zero in the embedded data at 0xA7139.
    $Output = Join-Path $TestDrive 'unity-access-control'
    $Files = @(Expand-NSISInstaller -Path $UnityEditor -DestinationPath $Output -Name 'AccessControl.dll' -MaximumExpandedBytes 12288 -CollisionAction Skip)
    $Files | Should -HaveCount 1
    $Files[0].Name | Should -BeExactly 'AccessControl.dll'
    $Files[0].Length | Should -Be 12288
    (Get-FileHash -LiteralPath $Files[0].FullName -Algorithm SHA256).Hash |
      Should -BeExactly 'ED4054FA42CAF43DA96C6284103C457A0EBFEB58B68A7849D03BC5BAE70FEDD9'
  }
}
