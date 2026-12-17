# SPDX-License-Identifier: Apache-2.0
. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  function global:Write-Log { param($Object, $Level) $null = $Object, $Level }

  function New-BootstrapTask {
    param(
      [Parameter(Mandatory)][string]$Name,
      [Parameter(Mandatory)][Collections.IDictionary]$LastState,
      [Parameter(Mandatory)][object[]]$CurrentInstallers,
      [hashtable]$Config = @{ WinGetIdentifier = 'Example.Bootstrap' }
    )
    $Dir = New-Item -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -ItemType Directory
    [IO.File]::WriteAllText((Join-Path $Dir.FullName 'Script.ps1'), 'param($Context)')
    $Log1 = [ordered]@{
      StateFormat = 2
      State       = Copy-Object $LastState
    }
    [IO.File]::WriteAllText((Join-Path $Dir.FullName 'Log_1.yaml'), (ConvertTo-Yaml $Log1), [Text.UTF8Encoding]::new($false))
    $StateYaml = [ordered]@{
      StateFormat = 2
      SnapshotId  = 1
      Comparison  = [ordered]@{
        Version           = [string]$LastState.Version
        InstallerUrls     = @($LastState.Installer | ForEach-Object { [string]$_.InstallerUrl })
        InstallerTracking = $null
      }
    }
    [IO.File]::WriteAllText((Join-Path $Dir.FullName 'State.yaml'), (ConvertTo-Yaml $StateYaml), [Text.UTF8Encoding]::new($false))
    $Task = New-DumplingsPackageTaskContext -Properties @{
      Name     = $Name
      Path     = $Dir.FullName
      Config   = $Config
      Services = @{ publish = @([pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }) }
    }
    $Task.CurrentState.Installer = @($CurrentInstallers | ForEach-Object { Copy-Object $_ })
    return $Task
  }

  function Get-BytesSha256 {
    param([byte[]]$Bytes)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
  }
}

AfterAll {
  Remove-Item Function:\Write-Log -ErrorAction Ignore
}

Describe 'InstallerTracking legacy snapshot bootstrap (Wave 0B)' -Tag Unit, Offline {
  BeforeEach {
    $PreviousPreference = $Global:DumplingsPreference
    $PreviousStorage = $Global:DumplingsStorage
    $PreviousOutput = $Global:DumplingsOutput
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableMessage = $true; EnableSubmit = $true }
    $Global:DumplingsStorage = @{ __DumplingsWinGetSubmissionClaims = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase) }
    $Global:DumplingsOutput = $TestDrive

    $Global:BootstrapPayloads = @{}
    $Global:BootstrapProbeHeaders = @{}
    $Global:BootstrapGetHeaders = @{}
    $Global:BootstrapVersions = @{}
    $Global:BootstrapReadCalls = [Collections.Generic.List[string]]::new()

    Mock Show-DumplingsTaskState -ModuleName TaskUpdate {}
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { [pscustomobject]@{ State = 'Pending' } }
    Mock Register-PackageTaskCachedInstallerSignature -ModuleName TaskUpdate {}
    Mock Register-PackageTaskCachedInstallerSignature -ModuleName TaskEffects {}
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication { @{ Status = 'Submitted'; TargetId = $Publication.Id } }
    Mock Save-WinGetPublicationReceipt -ModuleName WinGet.Publication {}
    Mock New-TempFile -ModuleName InstallerTracking { Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }
    Mock Invoke-HttpInstallerHeaderProbe -ModuleName InstallerTracking {
      param($Uri)
      $Key = [string]$Uri
      $Hdrs = if ($Global:BootstrapProbeHeaders.ContainsKey($Key)) { $Global:BootstrapProbeHeaders[$Key] } else { @{} }
      [pscustomobject]@{ StatusCode = 200; Headers = $Hdrs; RequestUri = $Key }
    }
    Mock Invoke-HttpInstallerDownload -ModuleName InstallerTracking {
      param($Uri, $DestinationPath)
      $Key = [string]$Uri
      $Bytes = $Global:BootstrapPayloads[$Key]
      [IO.File]::WriteAllBytes($DestinationPath, $Bytes)
      $HdrLines = if ($Global:BootstrapGetHeaders.ContainsKey($Key)) { $Global:BootstrapGetHeaders[$Key] } else { '' }
      [pscustomobject]@{
        DestinationPath = $DestinationPath
        FinalUri        = $Key
        HttpStatusCode  = 200
        ResponseHeaders = "HTTP/1.1 200 OK`r`n$HdrLines`r`n"
        Sha256          = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
      }
    }
  }

  AfterEach {
    $Global:DumplingsPreference = $PreviousPreference
    $Global:DumplingsStorage = $PreviousStorage
    $Global:DumplingsOutput = $PreviousOutput
    Remove-Variable BootstrapPayloads, BootstrapProbeHeaders, BootstrapGetHeaders, BootstrapVersions, BootstrapReadCalls -Scope Global -ErrorAction Ignore
  }

  Context 'Unambiguous legacy SHA-256 bootstrap (ALTEC.DataPrint-style)' {
    It 'bootstraps unchanged legacy SHA-256 snapshot as EvidenceChanged, preserves ARP metadata, then fast-matches on poll 2' {
      $Url = 'https://files.altec.nl/20240214141216/Altec_DataPrint.exe'
      $Bytes = [byte[]](11, 22, 33, 44)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$Url] = $Bytes
      $Global:BootstrapProbeHeaders[$Url] = @{ ETag = @('"0ec49a6a93b82bd26abaffee24bb7c69"') }
      $Global:BootstrapGetHeaders[$Url] = 'ETag: "0ec49a6a93b82bd26abaffee24bb7c69"'

      $LastState = [ordered]@{
        Version   = '1.20.9944'
        Installer = @(
          [ordered]@{
            InstallerUrl           = $Url
            InstallerSha256        = $Sha.ToLowerInvariant()
            ProductCode            = '{95ABAE41-BFF0-4807-8521-9C6FE6971D0B}'
            AppsAndFeaturesEntries = @(
              [ordered]@{
                UpgradeCode   = '{65A4150E-529B-4ECE-ADB1-DE37ED53FF37}'
                InstallerType = 'msi'
              }
            )
          }
        )
        Locale    = @([ordered]@{ Locale = 'en-US'; Key = 'ReleaseNotes'; Value = 'Preserved notes' })
        ETag      = @('"0ec49a6a93b82bd26abaffee24bb7c69"')
      }

      $Task1 = New-BootstrapTask -Name 'ALTEC.DataPrint' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $Url })
      $Opts = @{
        Validator   = 'ETag'
        ReadVersion = {
          param($Path, $Installer)
          $Global:BootstrapReadCalls.Add([string]$Installer.InstallerUrl)
          '1.20.9944'
        }
      }
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        $U1.Outcome | Should -BeExactly 'EvidenceChanged'
        $U1.Accepted | Should -BeTrue
        $U1.NeedsMetadata | Should -BeFalse
        $U1.ShouldWrite | Should -BeTrue
        $U1.ShouldMessage | Should -BeFalse
        $U1.ShouldSubmit | Should -BeFalse
        $U1.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Sha
        $U1.CandidateState.Installer[0].ProductCode | Should -BeExactly '{95ABAE41-BFF0-4807-8521-9C6FE6971D0B}'
        $U1.CandidateState.Installer[0].AppsAndFeaturesEntries[0].UpgradeCode | Should -BeExactly '{65A4150E-529B-4ECE-ADB1-DE37ED53FF37}'
        $U1.CandidateState.Locale[0].Value | Should -BeExactly 'Preserved notes'

        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1
        Test-Path -LiteralPath (Join-Path $Task1.Path 'Log_2.yaml') | Should -BeTrue
        Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
        Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Times 0 -Exactly
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
        $Global:BootstrapReadCalls.Count | Should -Be 1

        # Poll 2 reloads persisted Log_2.yaml from disk and fast-matches with 0 additional downloads
        $Task2 = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'ALTEC.DataPrint'
          Path     = $Task1.Path
          Config   = @{ WinGetIdentifier = 'ALTEC.DataPrint' }
          Services = @{ publish = @([pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }) }
        }
        try {
          $Task2.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'Unchanged'
          $U2.ShouldWrite | Should -BeFalse
          $U2.ShouldMessage | Should -BeFalse
          $U2.ShouldSubmit | Should -BeFalse
          Complete-DumplingsTaskUpdate -Context $Task2 -Update $U2
          Test-Path -LiteralPath (Join-Path $Task1.Path 'Log_3.yaml') | Should -BeFalse
          Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
          $Global:BootstrapReadCalls.Count | Should -Be 1
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'detects a simultaneous genuine rebuild on first run and preserves blocking PR policy' {
      $Url = 'https://files.altec.nl/20240214141216/Altec_DataPrint.exe'
      $OldSha = Get-BytesSha256 ([byte[]](1, 2, 3))
      $Global:BootstrapPayloads[$Url] = [byte[]](9, 8, 7, 6)
      $Global:BootstrapProbeHeaders[$Url] = @{ ETag = @('"new-etag"') }
      $Global:BootstrapGetHeaders[$Url] = 'ETag: "new-etag"'

      $LastState = [ordered]@{
        Version   = '1.20.9944'
        Installer = @([ordered]@{ InstallerUrl = $Url; InstallerSha256 = $OldSha })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'ALTEC.DataPrint' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $Url })
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.20.9944' } }
        $U.Outcome | Should -BeExactly 'Rebuilt'
        $U.NeedsMetadata | Should -BeTrue
        $U.ShouldWrite | Should -BeTrue
        $U.ShouldMessage | Should -BeTrue
        $U.ShouldSubmit | Should -BeTrue

        $ObservedIgnorePr = $null
        Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication {
          $ObservedIgnorePr = [bool]$Task.Config['IgnorePRCheck']
          throw 'Another author already opened a PR for this package version.'
        }
        { Complete-DumplingsTaskUpdate -Context $Task -Update $U } | Should -Throw '*Another author*'
        $ObservedIgnorePr | Should -BeFalse
        $Task.Config.Contains('IgnorePRCheck') | Should -BeFalse
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'classifies hash-identical URL change on first run as Changed (never Rebuilt) and honors SubmitOnChanged' {
      $OldUrl = 'https://files.altec.nl/20240214141216/Altec_DataPrint.exe'
      $NewUrl = 'https://files.altec.nl/20261217000000/Altec_DataPrint.exe'
      $Bytes = [byte[]](10, 20, 30, 40)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$NewUrl] = $Bytes
      $Global:BootstrapProbeHeaders[$NewUrl] = @{ ETag = @('"moved-etag"') }
      $Global:BootstrapGetHeaders[$NewUrl] = 'ETag: "moved-etag"'

      $LastState = [ordered]@{
        Version   = '1.20.9944'
        Installer = @([ordered]@{ InstallerUrl = $OldUrl; InstallerSha256 = $Sha })
        Locale    = @()
      }

      $TaskDefault = New-BootstrapTask -Name 'ALTEC.MovedDefault' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $NewUrl })
      try {
        $UDefault = Get-DumplingsTaskUpdate -Context $TaskDefault -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.20.9944' } }
        $UDefault.Outcome | Should -BeExactly 'Changed'
        $UDefault.NeedsMetadata | Should -BeTrue
        $UDefault.ShouldWrite | Should -BeTrue
        $UDefault.ShouldMessage | Should -BeTrue
        $UDefault.ShouldSubmit | Should -BeFalse
      } finally { $TaskDefault.ArtifactOwner.Dispose() }

      $TaskSubmit = New-BootstrapTask -Name 'ALTEC.MovedSubmit' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $NewUrl })
      try {
        $USubmit = Get-DumplingsTaskUpdate -Context $TaskSubmit -SubmitOnChanged -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.20.9944' } }
        $USubmit.Outcome | Should -BeExactly 'Changed'
        $USubmit.ShouldSubmit | Should -BeTrue
      } finally { $TaskSubmit.ArtifactOwner.Dispose() }
    }
  }

  Context 'Selector-keyed LegacyBaseline validator-only bootstrap (Alibaba.QwenWork.CN-style)' {
    BeforeEach {
      $Script:QwenUrl = 'https://assets.qwenwork.cn/release/latest/qwenworkcn-setup-x64.exe'
      $Script:QwenBytes = [byte[]](55, 66, 77, 88)
      $Script:QwenSha = Get-BytesSha256 $Script:QwenBytes
      $Script:QwenLastState = [ordered]@{
        Version   = '2.7.0'
        Installer = @(
          [ordered]@{
            Architecture = 'x64'
            InstallerUrl = $Script:QwenUrl
            ProductCode  = 'QwenWork-ARP-Keep'
          }
        )
        Locale    = @()
        Hash      = '16537401952975188506'
      }
      $Global:BootstrapPayloads[$Script:QwenUrl] = $Script:QwenBytes
    }

    It 'bootstraps to EvidenceChanged when download-response validator matches, writes verified InstallerSha256, and fast-matches poll 2' {
      $Global:BootstrapProbeHeaders[$Script:QwenUrl] = @{ 'x-oss-hash-crc64ecma' = @('16537401952975188506') }
      $Global:BootstrapGetHeaders[$Script:QwenUrl] = 'x-oss-hash-crc64ecma: 16537401952975188506'

      $Task1 = New-BootstrapTask -Name 'Alibaba.QwenWork.CN' -LastState $Script:QwenLastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Script:QwenUrl })
      $Opts = @{
        Validator      = 'Header'
        HeaderName     = 'x-oss-hash-crc64ecma'
        ReadVersion    = { '2.7.0' }
        LegacyBaseline = @(
          @{
            Architecture = 'x64'
            Validator    = 'Header'
            HeaderName   = 'x-oss-hash-crc64ecma'
            Values       = @($Task1.LastState['Hash'])
          }
        )
      }
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        $U1.Outcome | Should -BeExactly 'EvidenceChanged'
        $U1.Accepted | Should -BeTrue
        $U1.ShouldWrite | Should -BeTrue
        $U1.ShouldMessage | Should -BeFalse
        $U1.ShouldSubmit | Should -BeFalse
        $U1.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Script:QwenSha
        $U1.CandidateState.Installer[0].ProductCode | Should -BeExactly 'QwenWork-ARP-Keep'
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        $Task2 = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'Alibaba.QwenWork.CN'
          Path     = $Task1.Path
          Config   = @{ WinGetIdentifier = 'Alibaba.QwenWork.CN' }
          Services = @{ publish = @([pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }) }
        }
        try {
          $Task2.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Script:QwenUrl })
          $Opts2 = @{
            Validator      = 'Header'
            HeaderName     = 'x-oss-hash-crc64ecma'
            ReadVersion    = { '2.7.0' }
            LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'Header'; HeaderName = 'x-oss-hash-crc64ecma'; Values = @($Task2.LastState['Hash']) })
          }
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts2
          $U2.Outcome | Should -BeExactly 'Unchanged'
          Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'returns BootstrapInconclusive without writing or publishing when HEAD matches LegacyBaseline but GET returns a different validator' {
      $Global:BootstrapProbeHeaders[$Script:QwenUrl] = @{ 'x-oss-hash-crc64ecma' = @('16537401952975188506') }
      $Global:BootstrapGetHeaders[$Script:QwenUrl] = 'x-oss-hash-crc64ecma: 99999999999999999999'

      $Task = New-BootstrapTask -Name 'Alibaba.QwenWork.CN' -LastState $Script:QwenLastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Script:QwenUrl })
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator      = 'Header'
          HeaderName     = 'x-oss-hash-crc64ecma'
          ReadVersion    = { '2.7.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'Header'; HeaderName = 'x-oss-hash-crc64ecma'; Values = @($Task.LastState['Hash']) })
        }
        $U.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $U.Accepted | Should -BeFalse
        $U.ShouldWrite | Should -BeFalse
        $U.ShouldMessage | Should -BeFalse
        $U.ShouldSubmit | Should -BeFalse
        ($U.Warnings -join "`n") | Should -Match 'HEAD probe matched.*download response validator did not match'

        Complete-DumplingsTaskUpdate -Context $Task -Update $U
        Test-Path -LiteralPath (Join-Path $Task.Path 'Log_2.yaml') | Should -BeFalse
        Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
        Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Times 0 -Exactly
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'returns BootstrapInconclusive when validator changed at same version with no prior SHA-256, and Updated when version bumps' {
      $Global:BootstrapProbeHeaders[$Script:QwenUrl] = @{ 'x-oss-hash-crc64ecma' = @('22222222222222222222') }
      $Global:BootstrapGetHeaders[$Script:QwenUrl] = 'x-oss-hash-crc64ecma: 22222222222222222222'

      $TaskSame = New-BootstrapTask -Name 'Alibaba.QwenWork.Same' -LastState $Script:QwenLastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Script:QwenUrl })
      try {
        $USame = Get-DumplingsTaskUpdate -Context $TaskSame -InstallerTracking @{
          Validator      = 'Header'
          HeaderName     = 'x-oss-hash-crc64ecma'
          ReadVersion    = { '2.7.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'Header'; HeaderName = 'x-oss-hash-crc64ecma'; Values = @($TaskSame.LastState['Hash']) })
        }
        $USame.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $USame.Accepted | Should -BeFalse
        $USame.ShouldSubmit | Should -BeFalse
      } finally { $TaskSame.ArtifactOwner.Dispose() }

      $TaskBump = New-BootstrapTask -Name 'Alibaba.QwenWork.Bump' -LastState $Script:QwenLastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Script:QwenUrl })
      try {
        $UBump = Get-DumplingsTaskUpdate -Context $TaskBump -InstallerTracking @{
          Validator      = 'Header'
          HeaderName     = 'x-oss-hash-crc64ecma'
          ReadVersion    = { '2.8.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'Header'; HeaderName = 'x-oss-hash-crc64ecma'; Values = @($TaskBump.LastState['Hash']) })
        }
        $UBump.Outcome | Should -BeExactly 'Updated'
        $UBump.Accepted | Should -BeTrue
        $UBump.ShouldWrite | Should -BeTrue
        $UBump.ShouldSubmit | Should -BeTrue
        $UBump.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Script:QwenSha
      } finally { $TaskBump.ArtifactOwner.Dispose() }
    }
  }

  Context 'Mixed-evidence multi-installer boundary (Box.BoxForOffice-style)' {
    It 'rejects unverified mixed row without LegacyBaseline, and stamps verified hashes + preserves sibling ARP when LegacyBaseline matches' {
      $MsiUrl = 'https://e3.boxcdn.net/box-installers/boxforoffice/currentrelease/BoxForOffice.msi'
      $ExeUrl = 'https://e3.boxcdn.net/box-installers/boxforoffice/currentrelease/BoxForOffice.exe'
      $MsiBytes = [byte[]](1, 2, 3, 4)
      $ExeBytes = [byte[]](5, 6, 7, 8)
      $MsiSha = Get-BytesSha256 $MsiBytes
      $ExeSha = Get-BytesSha256 $ExeBytes

      $Global:BootstrapPayloads[$MsiUrl] = $MsiBytes
      $Global:BootstrapPayloads[$ExeUrl] = $ExeBytes
      $Global:BootstrapProbeHeaders[$MsiUrl] = @{ ETag = @('"msi-v1"') }
      $Global:BootstrapGetHeaders[$MsiUrl] = 'ETag: "msi-v1"'
      $Global:BootstrapProbeHeaders[$ExeUrl] = @{ ETag = @('"exe-v1"') }
      $Global:BootstrapGetHeaders[$ExeUrl] = 'ETag: "exe-v1"'

      $LastState = [ordered]@{
        Version   = '4.24.1585.0'
        Installer = @(
          [ordered]@{
            InstallerType          = 'msi'
            InstallerUrl           = $MsiUrl
            InstallerSha256        = $MsiSha
            ProductCode            = '{975CBBA5-D30B-4393-A8C6-6F8A0C449DD2}'
            AppsAndFeaturesEntries = @([ordered]@{ UpgradeCode = '{E43A09BF-C7C4-4B45-9C6C-25DED779A30B}' })
          }
          [ordered]@{
            InstallerType = 'exe'
            InstallerUrl  = $ExeUrl
            ProductCode   = 'Box for Office 4.24.1585.0'
          }
        )
        Locale    = @()
        ETag      = @('"msi-v1"')
        ETagEXE   = @('"exe-v1"')
      }

      $InstallersReordered = @(
        [ordered]@{ InstallerType = 'exe'; InstallerUrl = $ExeUrl }
        [ordered]@{ InstallerType = 'msi'; InstallerUrl = $MsiUrl }
      )

      # Without LegacyBaseline for EXE, mixed-evidence snapshot must be BootstrapInconclusive
      $TaskNoBaseline = New-BootstrapTask -Name 'Box.NoBaseline' -LastState $LastState -CurrentInstallers $InstallersReordered
      try {
        $UNo = Get-DumplingsTaskUpdate -Context $TaskNoBaseline -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '4.24.1585.0' } }
        $UNo.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $UNo.Accepted | Should -BeFalse
      } finally { $TaskNoBaseline.ArtifactOwner.Dispose() }

      # With selector-keyed LegacyBaseline for EXE (even with reordered rows!), bootstrap succeeds cleanly
      $TaskOk = New-BootstrapTask -Name 'Box.WithBaseline' -LastState $LastState -CurrentInstallers $InstallersReordered
      try {
        $UOk = Get-DumplingsTaskUpdate -Context $TaskOk -InstallerTracking @{
          Validator      = 'ETag'
          ReadVersion    = { '4.24.1585.0' }
          LegacyBaseline = @(@{ InstallerType = 'exe'; Validator = 'ETag'; Values = @($TaskOk.LastState['ETagEXE']) })
        }
        $UOk.Outcome | Should -BeExactly 'EvidenceChanged'
        $UOk.Accepted | Should -BeTrue
        $UOk.CandidateState.Installer[0].InstallerType | Should -BeExactly 'msi'
        $UOk.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $MsiSha
        $UOk.CandidateState.Installer[0].ProductCode | Should -BeExactly '{975CBBA5-D30B-4393-A8C6-6F8A0C449DD2}'
        $UOk.CandidateState.Installer[1].InstallerType | Should -BeExactly 'exe'
        $UOk.CandidateState.Installer[1].InstallerSha256 | Should -BeExactly $ExeSha
        $UOk.CandidateState.Installer[1].ProductCode | Should -BeExactly 'Box for Office 4.24.1585.0'
        Complete-DumplingsTaskUpdate -Context $TaskOk -Update $UOk

        # Poll 2: EXE rebuilds at same version while MSI is unchanged -> MSI keeps verified SHA256 for sibling ARP restoration
        $Global:BootstrapPayloads[$ExeUrl] = [byte[]](99, 88, 77, 66)
        $Global:BootstrapProbeHeaders[$ExeUrl] = @{ ETag = @('"exe-v2"') }
        $Global:BootstrapGetHeaders[$ExeUrl] = 'ETag: "exe-v2"'
        $Task2 = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'Box.WithBaseline'
          Path     = $TaskOk.Path
          Config   = @{ WinGetIdentifier = 'Box.BoxForOffice' }
          Services = @{ publish = @([pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }) }
        }
        try {
          $Task2.CurrentState.Installer = @(
            [ordered]@{ InstallerType = 'msi'; InstallerUrl = $MsiUrl }
            [ordered]@{ InstallerType = 'exe'; InstallerUrl = $ExeUrl }
          )
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '4.24.1585.0' } }
          $U2.Outcome | Should -BeExactly 'Rebuilt'
          $U2.Artifacts[0].Downloaded | Should -BeFalse
          $U2.Artifacts[0].Sha256 | Should -BeExactly $MsiSha
          $U2.Artifacts[1].Downloaded | Should -BeTrue
          $Task2.LastState.Installer[0].InstallerSha256 | Should -BeExactly $MsiSha
          $Task2.LastState.Installer[0].ProductCode | Should -BeExactly '{975CBBA5-D30B-4393-A8C6-6F8A0C449DD2}'
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $TaskOk.ArtifactOwner.Dispose() }
    }
  }

  Context 'Value migration safety, SkipOlderLastModified, and strict LegacyBaseline validation' {
    It 'defers caching unconfirmed ValidatorValue when bootstrapping from legacy SHA-256 on unchanged bytes' {
      $Url = 'https://example.test/app.exe'
      $Bytes = [byte[]](7, 7, 7)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$Url] = $Bytes

      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = $Sha })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'Value.Migration' -LastState $LastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator      = 'Value'
          ValidatorValue = 'unconfirmed-token'
          ReadVersion    = { '1.0.0' }
        }
        $U.Outcome | Should -BeExactly 'EvidenceChanged'
        @($U.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -HaveCount 0
        ($U.Warnings -join "`n") | Should -Match 'deferring caching of ValidatorValue'
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'honors SkipOlderLastModified against LegacyBaseline on first run without downloading' {
      $Url = 'https://example.test/lm.exe'
      $Global:BootstrapPayloads[$Url] = [byte[]](1, 2)
      $Global:BootstrapProbeHeaders[$Url] = @{ 'Last-Modified' = @('Mon, 21 Sep 2026 10:00:00 GMT') }

      $LastState = [ordered]@{
        Version      = '1.0.0'
        Installer    = @([ordered]@{ InstallerUrl = $Url })
        Locale       = @()
        LastModified = @('Tue, 22 Sep 2026 10:00:00 GMT')
      }
      $Task = New-BootstrapTask -Name 'LM.Guard' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $Url })
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator             = 'LastModified'
          SkipOlderLastModified = $true
          ReadVersion           = { '1.0.0' }
          LegacyBaseline        = @(@{ Validator = 'LastModified'; Values = @($Task.LastState['LastModified']) })
        }
        $U.Outcome | Should -BeExactly 'OlderLastModified'
        $U.Accepted | Should -BeFalse
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 0 -Exactly
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'strictly rejects malformed LegacyBaseline options and per-installer LegacyBaseline overrides' {
      $Url = 'https://example.test/app.exe'
      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'Validate.Baseline' -LastState $LastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' }; LegacyBaseline = 'bad' } } | Should -Throw '*LegacyBaseline must be*'
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' }; LegacyBaseline = @(@{ Keys = 'x'; Architecture = 'x64' }) } } | Should -Throw '*Unknown LegacyBaseline option*'
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' }; LegacyBaseline = @(@{ Key = 'k'; Architecture = 'x64'; Validator = 'ETag' }) } } | Should -Throw '*cannot specify both Key and selector*'
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' }; LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'Auto'; Values = @('a') }) } } | Should -Throw '*must be one of*'
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'Value'; ValidatorValue = 'tok'; ReadVersion = { '1.0.0' }; LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'Value'; Values = @('tok') }) } } | Should -Throw '*must be one of*'
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'Auto'; ReadVersion = { '1.0.0' }; LegacyBaseline = @(@{ Architecture = 'x64'; Values = @('a') }) } } | Should -Throw '*requires an explicit HTTP Validator*'
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' }; LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'ETag' }, @{ Architecture = 'x64'; Validator = 'ETag' }) } } | Should -Throw '*Duplicate LegacyBaseline*'
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' }; LegacyBaseline = @(@{ Architecture = 'arm64'; Validator = 'ETag'; Values = @('a') }) } } | Should -Throw '*does not match any tracked installer*'
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' }; Installers = @(@{ InstallerIndex = 0; LegacyBaseline = @() }) } } | Should -Throw '*Unknown per-installer tracking option*'
      } finally { $Task.ArtifactOwner.Dispose() }
    }
  }

  Context 'Codex Wave 0B regression guards' {
    It 'keeps an inconclusive Value sibling unaccepted when a hashed sibling triggers Rebuilt' {
      $UrlA = 'https://example.test/a.msi'
      $UrlB = 'https://example.test/b.exe'
      $OldShaA = Get-BytesSha256 ([byte[]](1, 1, 1))
      $Global:BootstrapPayloads[$UrlA] = [byte[]](2, 2, 2)
      $Global:BootstrapPayloads[$UrlB] = [byte[]](3, 3, 3)
      $Global:BootstrapProbeHeaders[$UrlA] = @{ ETag = @('"a2"') }
      $Global:BootstrapGetHeaders[$UrlA] = 'ETag: "a2"'

      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @(
          [ordered]@{ InstallerType = 'msi'; InstallerUrl = $UrlA; InstallerSha256 = $OldShaA }
          [ordered]@{ InstallerType = 'exe'; InstallerUrl = $UrlB }
        )
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'Sibling.ValueUnaccepted' -LastState $LastState -CurrentInstallers @(
        [ordered]@{ InstallerType = 'msi'; InstallerUrl = $UrlA }
        [ordered]@{ InstallerType = 'exe'; InstallerUrl = $UrlB }
      )
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator   = 'ETag'
          ReadVersion = { '1.0.0' }
          Installers  = @(@{ InstallerIndex = 1; Validator = 'Value'; ValidatorValue = 'new-unconfirmed-tok' })
        }
        $U.Outcome | Should -BeExactly 'Rebuilt'
        $ExeKey = $U.Artifacts[1].Key
        $U.CandidateState.InstallerTracking.Artifacts[$ExeKey].AcceptedValues | Should -HaveCount 0
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'rejects a LegacyBaseline.InstallerUrl that contradicts the matched LastState installer URL' {
      $SavedUrl = 'https://example.test/saved-b.exe'
      $CandUrl = 'https://example.test/cand-a.exe'
      $Bytes = [byte[]](4, 5, 6)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$CandUrl] = $Bytes
      $Global:BootstrapProbeHeaders[$CandUrl] = @{ ETag = @('"e1"') }
      $Global:BootstrapGetHeaders[$CandUrl] = 'ETag: "e1"'

      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $SavedUrl; InstallerSha256 = $Sha })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'Contradict.Url' -LastState $LastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $CandUrl })
      try {
        {
          Get-DumplingsTaskUpdate -Context $Task -SubmitOnChanged -InstallerTracking @{
            Validator      = 'ETag'
            ReadVersion    = { '1.0.0' }
            LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'ETag'; Values = @('"e1"'); InstallerUrl = $CandUrl })
          }
        } | Should -Throw '*contradicts matched LastState installer URL*'
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'canonicalizes lowercase validator names for SkipOlderLastModified and Header LegacyBaseline' {
      $LmUrl = 'https://example.test/lm-lower.exe'
      $Global:BootstrapPayloads[$LmUrl] = [byte[]](9, 9)
      $Global:BootstrapProbeHeaders[$LmUrl] = @{ 'Last-Modified' = @('Mon, 21 Sep 2026 10:00:00 GMT') }
      $LmLast = [ordered]@{
        Version      = '1.0.0'
        Installer    = @([ordered]@{ InstallerUrl = $LmUrl })
        Locale       = @()
        LastModified = @('Tue, 22 Sep 2026 10:00:00 GMT')
      }
      $LmTask = New-BootstrapTask -Name 'LM.Lower' -LastState $LmLast -CurrentInstallers @([ordered]@{ InstallerUrl = $LmUrl })
      try {
        $ULm = Get-DumplingsTaskUpdate -Context $LmTask -InstallerTracking @{
          Validator             = 'lastmodified'
          SkipOlderLastModified = $true
          ReadVersion           = { '1.0.0' }
          LegacyBaseline        = @(@{ Validator = 'lastmodified'; Values = @($LmTask.LastState['LastModified']) })
        }
        $ULm.Outcome | Should -BeExactly 'OlderLastModified'
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 0 -Exactly
      } finally { $LmTask.ArtifactOwner.Dispose() }

      $HdrUrl = 'https://example.test/hdr-lower.exe'
      $Global:BootstrapPayloads[$HdrUrl] = [byte[]](8, 8)
      $Global:BootstrapProbeHeaders[$HdrUrl] = @{ 'x-oss-hash-crc64ecma' = @('12345') }
      $Global:BootstrapGetHeaders[$HdrUrl] = 'x-oss-hash-crc64ecma: 12345'
      $HdrLast = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $HdrUrl })
        Locale    = @()
        Hash      = '12345'
      }
      $HdrTask = New-BootstrapTask -Name 'Hdr.Lower' -LastState $HdrLast -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $HdrUrl })
      try {
        $UHdr = Get-DumplingsTaskUpdate -Context $HdrTask -InstallerTracking @{
          Validator      = 'header'
          HeaderName     = 'x-oss-hash-crc64ecma'
          ReadVersion    = { '1.0.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'header'; HeaderName = 'x-oss-hash-crc64ecma'; Values = @('12345') })
        }
        $UHdr.Outcome | Should -BeExactly 'EvidenceChanged'
      } finally { $HdrTask.ArtifactOwner.Dispose() }
    }

    It 'rejects malformed non-dictionary entries in LastState.Installer instead of shifting hash indices' {
      $UrlX64 = 'https://example.test/x64.exe'
      $UrlArm = 'https://example.test/arm64.exe'
      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @(
          $null
          [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlX64; InstallerSha256 = Get-BytesSha256 ([byte[]](1)) }
          [ordered]@{ Architecture = 'arm64'; InstallerUrl = $UrlArm; InstallerSha256 = Get-BytesSha256 ([byte[]](2)) }
        )
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'Malformed.LastInstallers' -LastState $LastState -CurrentInstallers @(
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $UrlArm }
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlX64 }
      )
      try {
        { Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' } } } | Should -Throw '*Malformed LastState installer entry*'
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'prevents Rule C URL fallback from matching across a selector conflict (x86 vs x64)' {
      $Url = 'https://example.test/shared-url.exe'
      $Bytes = [byte[]](12, 34)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$Url] = $Bytes
      $Global:BootstrapProbeHeaders[$Url] = @{ ETag = @('"same"') }
      $Global:BootstrapGetHeaders[$Url] = 'ETag: "same"'

      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x86'; InstallerUrl = $Url; InstallerSha256 = $Sha })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'Selector.Conflict' -LastState $LastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' } }
        $U.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $U.Accepted | Should -BeFalse
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'does not invoke SelectValue when the configured header is absent, and rejects URL-moved validator-only rows without prior SHA-256' {
      $Url1 = 'https://example.test/no-header.exe'
      $Global:BootstrapPayloads[$Url1] = [byte[]](5, 5)
      $Global:BootstrapProbeHeaders[$Url1] = @{}
      $Global:BootstrapGetHeaders[$Url1] = ''
      $Last1 = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url1 })
        Locale    = @()
      }
      $Task1 = New-BootstrapTask -Name 'Missing.HeaderSelect' -LastState $Last1 -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url1 })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking @{
          Validator      = 'Header'
          HeaderName     = 'x-custom-hash'
          SelectValue    = { param($v) if ($null -eq $v) { 'forged-default' } else { [string]$v } }
          ReadVersion    = { '1.0.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'Header'; HeaderName = 'x-custom-hash'; Values = @('forged-default') })
        }
        $U1.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $U1.Accepted | Should -BeFalse
      } finally { $Task1.ArtifactOwner.Dispose() }

      $OldUrl = 'https://example.test/old-path.exe'
      $NewUrl = 'https://example.test/new-path.exe'
      $Global:BootstrapPayloads[$NewUrl] = [byte[]](6, 6)
      $Global:BootstrapProbeHeaders[$NewUrl] = @{ ETag = @('"same-etag"') }
      $Global:BootstrapGetHeaders[$NewUrl] = 'ETag: "same-etag"'
      $Last2 = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $OldUrl })
        Locale    = @()
      }
      $Task2 = New-BootstrapTask -Name 'Moved.ValidatorOnly' -LastState $Last2 -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $NewUrl })
      try {
        $U2 = Get-DumplingsTaskUpdate -Context $Task2 -SubmitOnChanged -InstallerTracking @{
          Validator      = 'ETag'
          ReadVersion    = { '1.0.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'ETag'; Values = @('"same-etag"') })
        }
        $U2.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $U2.Accepted | Should -BeFalse
        $U2.ShouldSubmit | Should -BeFalse
      } finally { $Task2.ArtifactOwner.Dispose() }
    }

    It 'rejects legacy InstallerSha256 with trailing LF instead of fabricating Rebuilt on identical bytes' {
      $Url = 'https://example.test/lf-sha.exe'
      $Bytes = [byte[]](21, 22, 23)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$Url] = $Bytes
      $Global:BootstrapProbeHeaders[$Url] = @{ ETag = @('"t1"') }
      $Global:BootstrapGetHeaders[$Url] = 'ETag: "t1"'

      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = "$Sha`n" })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'TrailingLf.Sha' -LastState $LastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' } }
        $U.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $U.Accepted | Should -BeFalse
        $U.ShouldSubmit | Should -BeFalse
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'does not cache ValidatorValue on Updated when bytes matched legacy SHA-256 (RealVersion-only update)' {
      $Url = 'https://example.test/realver.exe'
      $OldBytes = [byte[]](31, 32, 33)
      $Sha = Get-BytesSha256 $OldBytes
      $Global:BootstrapPayloads[$Url] = $OldBytes

      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = $Sha })
        Locale    = @()
      }
      $Task1 = New-BootstrapTask -Name 'RealVer.ValueNoCache' -LastState $LastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $Opts = @{
          Validator      = 'Value'
          ValidatorValue = 'tok-v1'
          ReadVersion    = { @{ Version = '1.0.0'; RealVersion = '1.0' } }
        }
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking $Opts
        $U1.Outcome | Should -BeExactly 'Updated'
        @($U1.CandidateState.InstallerTracking.Artifacts.Values)[0].AcceptedValues | Should -HaveCount 0
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        # Poll 2: different bytes under the same token must NOT fast-match!
        $NewBytes = [byte[]](91, 92, 93)
        $Global:BootstrapPayloads[$Url] = $NewBytes
        $Task2 = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'RealVer.ValueNoCache'
          Path     = $Task1.Path
          Config   = @{ WinGetIdentifier = 'RealVer.ValueNoCache' }
          Services = @{ publish = @([pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }) }
        }
        try {
          $Task2.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking $Opts
          $U2.Outcome | Should -BeExactly 'Rebuilt'
          $U2.Artifacts[0].Downloaded | Should -BeTrue
          $U2.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly (Get-BytesSha256 $NewBytes)
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'skips SelectValue when the configured header is present but blank or whitespace-only' {
      $Url = 'https://example.test/blank-hdr.exe'
      $Global:BootstrapPayloads[$Url] = [byte[]](41, 42)
      $Global:BootstrapProbeHeaders[$Url] = @{ 'x-custom-hash' = @('   ') }
      $Global:BootstrapGetHeaders[$Url] = 'x-custom-hash:    '
      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'Blank.HeaderSelect' -LastState $LastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator      = 'Header'
          HeaderName     = 'x-custom-hash'
          SelectValue    = { param($v) if ([string]::IsNullOrWhiteSpace([string]$v)) { 'fallback-val' } else { [string]$v } }
          ReadVersion    = { '1.0.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'Header'; HeaderName = 'x-custom-hash'; Values = @('fallback-val') })
        }
        $U.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $U.Accepted | Should -BeFalse
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'allows an unmatched historical LegacyBaseline entry with inherited HeaderName after an architecture is removed on poll 2' {
      $UrlX64 = 'https://example.test/x64-arch.exe'
      $UrlArm = 'https://example.test/arm64-arch.exe'
      $Global:BootstrapPayloads[$UrlX64] = [byte[]](51, 52)
      $Global:BootstrapPayloads[$UrlArm] = [byte[]](53, 54)
      $Global:BootstrapProbeHeaders[$UrlX64] = @{ 'x-oss-hash' = @('h1') }
      $Global:BootstrapGetHeaders[$UrlX64] = 'x-oss-hash: h1'
      $Global:BootstrapProbeHeaders[$UrlArm] = @{ 'x-oss-hash' = @('h2') }
      $Global:BootstrapGetHeaders[$UrlArm] = 'x-oss-hash: h2'

      $LastState = [ordered]@{
        Version   = '1.0.0'
        Installer = @(
          [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlX64 }
          [ordered]@{ Architecture = 'arm64'; InstallerUrl = $UrlArm }
        )
        Locale    = @()
      }
      $Baseline = @(
        @{ Architecture = 'x64'; Validator = 'Header'; Values = @('h1') }
        @{ Architecture = 'arm64'; Validator = 'Header'; Values = @('h2') }
      )
      $Task1 = New-BootstrapTask -Name 'Arch.Removed' -LastState $LastState -CurrentInstallers @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlX64 }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = $UrlArm }
      )
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking @{
          Validator      = 'Header'
          HeaderName     = 'x-oss-hash'
          ReadVersion    = { '1.0.0' }
          LegacyBaseline = $Baseline
        }
        $U1.Outcome | Should -BeExactly 'EvidenceChanged'
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1

        $Task2 = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'Arch.Removed'
          Path     = $Task1.Path
          Config   = @{ WinGetIdentifier = 'Arch.Removed' }
          Services = @{ publish = @([pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }) }
        }
        try {
          $Task2.CurrentState.Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlX64 })
          $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking @{
            Validator      = 'Header'
            HeaderName     = 'x-oss-hash'
            ReadVersion    = { '1.0.0' }
            LegacyBaseline = $Baseline
          }
          $U2.Outcome | Should -BeExactly 'Changed'
        } finally { $Task2.ArtifactOwner.Dispose() }
      } finally { $Task1.ArtifactOwner.Dispose() }
    }

    It 'classifies a legacy row missing InstallerUrl as Changed even when LegacyBaseline.InstallerUrl supplies the discovered URL' {
      $Url = 'https://example.test/discovered.exe'
      $Bytes = [byte[]](61, 62, 63)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$Url] = $Bytes
      $Global:BootstrapProbeHeaders[$Url] = @{ ETag = @('"u1"') }
      $Global:BootstrapGetHeaders[$Url] = 'ETag: "u1"'

      # Case 1: Hashed row missing InstallerUrl without LegacyBaseline
      $LastHashed = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerSha256 = $Sha })
        Locale    = @()
      }
      $Task1 = New-BootstrapTask -Name 'Missing.LegacyUrl1' -LastState $LastHashed -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { '1.0.0' } }
        $U1.Outcome | Should -BeExactly 'Changed'
        $U1.ShouldSubmit | Should -BeFalse
        $U1.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $Url
        $U1.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Sha
      } finally { $Task1.ArtifactOwner.Dispose() }

      # Case 2: Hashed row missing InstallerUrl WITH LegacyBaseline.InstallerUrl = discovered URL + SubmitOnChanged
      $Task2 = New-BootstrapTask -Name 'Missing.LegacyUrl2' -LastState $LastHashed -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $U2 = Get-DumplingsTaskUpdate -Context $Task2 -SubmitOnChanged -InstallerTracking @{
          Validator      = 'ETag'
          ReadVersion    = { '1.0.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'ETag'; Values = @('"u1"'); InstallerUrl = $Url })
        }
        $U2.Outcome | Should -BeExactly 'Changed'
        $U2.ShouldSubmit | Should -BeTrue
        $U2.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $Url
      } finally { $Task2.ArtifactOwner.Dispose() }

      # Case 3: Validator-only row missing InstallerUrl WITH LegacyBaseline.InstallerUrl = discovered URL + SubmitOnChanged
      $LastValOnly = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64' })
        Locale    = @()
      }
      $Task3 = New-BootstrapTask -Name 'Missing.LegacyUrl3' -LastState $LastValOnly -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        $U3 = Get-DumplingsTaskUpdate -Context $Task3 -SubmitOnChanged -InstallerTracking @{
          Validator      = 'ETag'
          ReadVersion    = { '1.0.0' }
          LegacyBaseline = @(@{ Architecture = 'x64'; Validator = 'ETag'; Values = @('"u1"'); InstallerUrl = $Url })
        }
        $U3.Outcome | Should -BeExactly 'Changed'
        $U3.ShouldSubmit | Should -BeTrue
        $U3.CandidateState.Installer[0].InstallerUrl | Should -BeExactly $Url
        $U3.CandidateState.Installer[0].InstallerSha256 | Should -BeExactly $Sha
      } finally { $Task3.ArtifactOwner.Dispose() }
    }
  }
}
