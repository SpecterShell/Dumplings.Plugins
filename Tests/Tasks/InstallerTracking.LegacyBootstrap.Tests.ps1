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

  Context 'Feature B: SkipOlderLastModifiedScope cross-URL timestamp veto' {
    It 'validates SkipOlderLastModifiedScope values, requirement on SkipOlderLastModified, and override reset' {
      $Url = 'https://example.test/app-v2.exe'
      $Bytes = [byte[]](10, 20, 30)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$Url] = $Bytes
      $Global:BootstrapProbeHeaders[$Url] = @{ 'Last-Modified' = @('Tue, 22 Sep 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$Url] = 'Last-Modified: Tue, 22 Sep 2026 10:00:00 GMT'

      $LastState = [ordered]@{
        Version   = '2.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = $Sha })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'Scope.Validation' -LastState $LastState -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url })
      try {
        {
          Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
            Validator                  = 'LastModified'
            SkipOlderLastModified      = $true
            SkipOlderLastModifiedScope = 'AllUrls'
            ReadVersion                = { '2.0.0' }
          }
        } | Should -Throw "*SkipOlderLastModifiedScope*must be 'SameUrl' or 'AnyUrl'*"

        {
          Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
            Validator                  = 'LastModified'
            SkipOlderLastModified      = $false
            SkipOlderLastModifiedScope = 'AnyUrl'
            ReadVersion                = { '2.0.0' }
          }
        } | Should -Throw "*SkipOlderLastModifiedScope = 'AnyUrl' requires SkipOlderLastModified*"

        {
          Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
            Validator                  = 'LastModified'
            SkipOlderLastModified      = 'false'
            SkipOlderLastModifiedScope = 'AnyUrl'
            ReadVersion                = { '2.0.0' }
          }
        } | Should -Throw "*SkipOlderLastModified*must be a boolean*"

        {
          Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
            Validator                  = 'LastModified'
            SkipOlderLastModified      = $true
            SkipOlderLastModifiedScope = 'AnyUrl'
            ReadVersion                = { '2.0.0' }
            Installers                 = @(@{ InstallerIndex = 0; SkipOlderLastModified = 'false' })
          }
        } | Should -Throw "*SkipOlderLastModified*must be a boolean*"

        {
          Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
            Validator                  = 'LastModified'
            SkipOlderLastModified      = 'false'
            SkipOlderLastModifiedScope = 'AnyUrl'
            ReadVersion                = { '2.0.0' }
            Installers                 = @(@{ InstallerIndex = 0; SkipOlderLastModified = $false })
          }
        } | Should -Throw "*SkipOlderLastModified*must be a boolean*"

        # Override disabling SkipOlderLastModified inherits clean default SameUrl instead of throwing
        $U = Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'anyurl'
          ReadVersion                = { '2.0.0' }
          Installers                 = @(@{ InstallerIndex = 0; SkipOlderLastModified = $false })
        }
        $U.Outcome | Should -BeExactly 'EvidenceChanged'
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'vetoes older Last-Modified across different URLs under AnyUrl (but not SameUrl), while allowing Force, missing headers, and equal timestamps' {
      $UrlV2 = 'https://example.test/midas-9.8.5.zip'
      $UrlV1 = 'https://example.test/midas-9.7.5.zip'
      $UrlEq = 'https://example.test/midas-9.8.6.zip'
      $BytesV2 = [byte[]](2, 2, 2, 2)
      $BytesV1 = [byte[]](1, 1, 1, 1)
      $BytesEq = [byte[]](3, 3, 3, 3)
      $ShaV2 = Get-BytesSha256 $BytesV2

      $Global:BootstrapPayloads[$UrlV2] = $BytesV2
      $Global:BootstrapPayloads[$UrlV1] = $BytesV1
      $Global:BootstrapPayloads[$UrlEq] = $BytesEq
      $Global:BootstrapProbeHeaders[$UrlV2] = @{ 'Last-Modified' = @('Tue, 22 Sep 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$UrlV2] = 'Last-Modified: Tue, 22 Sep 2026 10:00:00 GMT'
      $Global:BootstrapProbeHeaders[$UrlV1] = @{ 'Last-Modified' = @('Mon, 21 Sep 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$UrlV1] = 'Last-Modified: Mon, 21 Sep 2026 10:00:00 GMT'
      $Global:BootstrapProbeHeaders[$UrlEq] = @{ 'Last-Modified' = @('Tue, 22 Sep 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$UrlEq] = 'Last-Modified: Tue, 22 Sep 2026 10:00:00 GMT'

      # Bootstrap v2 first into tracked state
      $LastState = [ordered]@{
        Version   = '9.8.5'
        Installer = @([ordered]@{ InstallerUrl = $UrlV2; InstallerSha256 = $ShaV2 })
        Locale    = @()
      }
      $Task1 = New-BootstrapTask -Name 'Midas.CrossUrl' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlV2 })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          ReadVersion                = { '9.8.5' }
        }
        $U1.Outcome | Should -BeExactly 'EvidenceChanged'
        $TrackedState = Copy-Object $U1.CandidateState
      } finally { $Task1.ArtifactOwner.Dispose() }

      # Poll 2a: AnyUrl vetoes older timestamp on different URL with 0 downloads
      $TaskAny = New-BootstrapTask -Name 'Midas.AnyUrl' -LastState $TrackedState -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlV1 })
      try {
        $UAny = Get-DumplingsTaskUpdate -Context $TaskAny -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'anyurl'
          ReadVersion                = { '9.7.5' }
        }
        $UAny.Outcome | Should -BeExactly 'OlderLastModified'
        $UAny.Accepted | Should -BeFalse
        $UAny.ShouldWrite | Should -BeFalse
        $UAny.ShouldSubmit | Should -BeFalse
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
      } finally { $TaskAny.ArtifactOwner.Dispose() }

      # Poll 2b: SameUrl (default) does NOT veto older timestamp on different URL
      $TaskSame = New-BootstrapTask -Name 'Midas.SameUrl' -LastState $TrackedState -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlV1 })
      try {
        $USame = Get-DumplingsTaskUpdate -Context $TaskSame -AllowRollback -InstallerTracking @{
          Validator             = 'LastModified'
          SkipOlderLastModified = $true
          ReadVersion           = { '9.7.5' }
        }
        $USame.Outcome | Should -BeExactly 'Rollbacked'
        $USame.Accepted | Should -BeTrue
      } finally { $TaskSame.ArtifactOwner.Dispose() }

      # Poll 2c: Force bypasses AnyUrl timestamp veto
      $TaskForce = New-BootstrapTask -Name 'Midas.Force' -LastState $TrackedState -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlV1 })
      try {
        $UForce = Get-DumplingsTaskUpdate -Context $TaskForce -Force -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          ReadVersion                = { '9.7.5' }
        }
        $UForce.Outcome | Should -BeExactly 'Forced'
        $UForce.Accepted | Should -BeTrue
      } finally { $TaskForce.ArtifactOwner.Dispose() }

      # Poll 2d: Missing Last-Modified header falls back to Hash instead of vetoing
      $Global:BootstrapProbeHeaders[$UrlV1] = @{}
      $TaskNoHdr = New-BootstrapTask -Name 'Midas.NoHeader' -LastState $TrackedState -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlV1 })
      try {
        $UNoHdr = Get-DumplingsTaskUpdate -Context $TaskNoHdr -AllowRollback -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          ReadVersion                = { '9.7.5' }
        }
        $UNoHdr.Outcome | Should -BeExactly 'Rollbacked'
      } finally { $TaskNoHdr.ArtifactOwner.Dispose() }

      # Poll 2e: Equal Last-Modified on a different URL proceeds to download and inspect
      $TaskEq = New-BootstrapTask -Name 'Midas.EqualTimestamp' -LastState $TrackedState -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlEq })
      try {
        $UEq = Get-DumplingsTaskUpdate -Context $TaskEq -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          ReadVersion                = { '9.8.6' }
        }
        $UEq.Outcome | Should -BeExactly 'Updated'
        $UEq.CandidateState.Version | Should -BeExactly '9.8.6'
      } finally { $TaskEq.ArtifactOwner.Dispose() }
    }

    It 'applies legacy bootstrap AnyUrl veto only when a historical row matched the artifact key' {
      $UrlOld = 'https://example.test/legacy-2.0.exe'
      $UrlRegressed = 'https://example.test/legacy-1.9.exe'
      $BytesOld = [byte[]](5, 5, 5)
      $BytesReg = [byte[]](4, 4, 4)
      $ShaOld = Get-BytesSha256 $BytesOld
      $Global:BootstrapPayloads[$UrlRegressed] = $BytesReg
      $Global:BootstrapProbeHeaders[$UrlRegressed] = @{ 'Last-Modified' = @('Mon, 21 Sep 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$UrlRegressed] = 'Last-Modified: Mon, 21 Sep 2026 10:00:00 GMT'

      # Matched historical row -> AnyUrl vetoes with 0 downloads
      $LastMatched = [ordered]@{
        Version      = '2.0.0'
        Installer    = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlOld; InstallerSha256 = $ShaOld })
        Locale       = @()
        LastModified = 'Tue, 22 Sep 2026 10:00:00 GMT'
      }
      $TaskMatched = New-BootstrapTask -Name 'Legacy.AnyUrl.Matched' -LastState $LastMatched -CurrentInstallers @([ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlRegressed })
      try {
        $UM = Get-DumplingsTaskUpdate -Context $TaskMatched -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          ReadVersion                = { '1.9.0' }
          LegacyBaseline             = @(@{ Architecture = 'x64'; Validator = 'LastModified'; Values = @($TaskMatched.LastState['LastModified']) })
        }
        $UM.Outcome | Should -BeExactly 'OlderLastModified'
        $UM.Accepted | Should -BeFalse
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 0 -Exactly
      } finally { $TaskMatched.ArtifactOwner.Dispose() }

      # Unmatched selector (arm64 candidate vs x64-only history) -> must NOT veto via unmatched baseline
      $TaskUnmatched = New-BootstrapTask -Name 'Legacy.AnyUrl.Unmatched' -LastState $LastMatched -CurrentInstallers @([ordered]@{ Architecture = 'arm64'; InstallerUrl = $UrlRegressed })
      try {
        $UU = Get-DumplingsTaskUpdate -Context $TaskUnmatched -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          ReadVersion                = { '2.0.0' }
          LegacyBaseline             = @(@{ Architecture = 'arm64'; Validator = 'LastModified'; Values = @($TaskUnmatched.LastState['LastModified']) })
        }
        $UU.Outcome | Should -Not -BeExactly 'OlderLastModified'
        $UU.Outcome | Should -BeExactly 'BootstrapInconclusive'
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
      } finally { $TaskUnmatched.ArtifactOwner.Dispose() }
    }

    It 'preserves LastAcceptedLastModified for SkipOlderLastModified even when download omits Last-Modified (ValidatorKind = Hash)' {
      $UrlNew = 'https://example.test/midas-9.8.5.zip'
      $UrlOld = 'https://example.test/midas-9.7.5.zip'
      $BytesNew = [byte[]](9, 8, 5)
      $BytesOld = [byte[]](9, 7, 5)
      $ShaNew = Get-BytesSha256 $BytesNew

      $Global:BootstrapPayloads[$UrlNew] = $BytesNew
      $Global:BootstrapPayloads[$UrlOld] = $BytesOld
      $Global:BootstrapProbeHeaders[$UrlNew] = @{ 'Last-Modified' = @('Mon, 30 Nov 2026 11:48:04 GMT') }
      $Global:BootstrapGetHeaders[$UrlNew] = '' # Download omits Last-Modified!
      $Global:BootstrapProbeHeaders[$UrlOld] = @{ 'Last-Modified' = @('Wed, 28 Oct 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$UrlOld] = 'Last-Modified: Wed, 28 Oct 2026 10:00:00 GMT'

      $LastState = [ordered]@{
        Version      = '9.8.5'
        Installer    = @([ordered]@{ InstallerUrl = $UrlNew; InstallerSha256 = $ShaNew })
        Locale       = @()
        LastModified = 'Mon, 30 Nov 2026 11:48:04 GMT'
      }
      $Task1 = New-BootstrapTask -Name 'Midas.HeaderlessGet.Poll1' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlNew })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -AllowRollback -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          ReadVersion                = { '9.8.5' }
          LegacyBaseline             = @(@{ Validator = 'LastModified'; Values = @($Task1.LastState['LastModified']) })
        }
        $U1.Outcome | Should -BeExactly 'EvidenceChanged'
        $Key = $U1.Artifacts[0].Key
        $U1.CandidateState.InstallerTracking.Artifacts[$Key].ValidatorKind | Should -BeExactly 'Hash'
        $U1.CandidateState.InstallerTracking.Artifacts[$Key].AcceptedValues | Should -HaveCount 0
        $U1.CandidateState.InstallerTracking.Artifacts[$Key].LastAcceptedLastModified | Should -BeExactly '2026-11-30T11:48:04.0000000+00:00'
        $SavedState = Copy-Object $U1.CandidateState
      } finally { $Task1.ArtifactOwner.Dispose() }

      # Poll 2: Older timestamp at different URL MUST still be vetoed as OlderLastModified (0 downloads, ShouldSubmit = false)!
      $Task2 = New-BootstrapTask -Name 'Midas.HeaderlessGet.Poll2' -LastState $SavedState -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlOld })
      try {
        $U2 = Get-DumplingsTaskUpdate -Context $Task2 -AllowRollback -InstallerTracking @{
          Validator                  = 'LastModified'
          SkipOlderLastModified      = $true
          SkipOlderLastModifiedScope = 'AnyUrl'
          ReadVersion                = { '9.7.5' }
        }
        $U2.Outcome | Should -BeExactly 'OlderLastModified'
        $U2.Accepted | Should -BeFalse
        $U2.ShouldSubmit | Should -BeFalse
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
      } finally { $Task2.ArtifactOwner.Dispose() }
    }

    It 'carries LastAcceptedLastModified across a dateless changed-bytes release under AnyUrl, and isolates URL dates under SameUrl' {
      # Sequence 1 (AnyUrl 3-poll): Nov 30 (9.8.5) -> dateless changed-bytes (9.9.0) -> Oct 28 at different URL (9.7.5) => OlderLastModified!
      $Url985 = 'https://example.test/seq-9.8.5.zip'
      $Url990 = 'https://example.test/seq-9.9.0.zip'
      $Url975 = 'https://example.test/seq-9.7.5.zip'
      $Bytes985 = [byte[]](10, 1, 1)
      $Bytes990 = [byte[]](10, 2, 2)
      $Bytes975 = [byte[]](10, 0, 0)
      $Sha985 = Get-BytesSha256 $Bytes985
      $Global:BootstrapPayloads[$Url985] = $Bytes985
      $Global:BootstrapPayloads[$Url990] = $Bytes990
      $Global:BootstrapPayloads[$Url975] = $Bytes975
      $Global:BootstrapProbeHeaders[$Url985] = @{ 'Last-Modified' = @('Mon, 30 Nov 2026 11:48:04 GMT') }
      $Global:BootstrapGetHeaders[$Url985] = 'Last-Modified: Mon, 30 Nov 2026 11:48:04 GMT'
      $Global:BootstrapProbeHeaders[$Url990] = @{}
      $Global:BootstrapGetHeaders[$Url990] = ''
      $Global:BootstrapProbeHeaders[$Url975] = @{ 'Last-Modified' = @('Wed, 28 Oct 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$Url975] = 'Last-Modified: Wed, 28 Oct 2026 10:00:00 GMT'

      $Last985 = [ordered]@{ Version = '9.8.5'; Installer = @([ordered]@{ InstallerUrl = $Url985; InstallerSha256 = $Sha985 }); Locale = @(); LastModified = 'Mon, 30 Nov 2026 11:48:04 GMT' }
      $T1 = New-BootstrapTask -Name 'AnyUrl.3Poll.P1' -LastState $Last985 -CurrentInstallers @([ordered]@{ InstallerUrl = $Url985 })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $T1 -AllowRollback -InstallerTracking @{
          Validator = 'LastModified'; SkipOlderLastModified = $true; SkipOlderLastModifiedScope = 'AnyUrl'; ReadVersion = { '9.8.5' }
          LegacyBaseline = @(@{ Validator = 'LastModified'; Values = @($T1.LastState['LastModified']) })
        }
        $U1.Outcome | Should -BeExactly 'EvidenceChanged'
        $State1 = Copy-Object $U1.CandidateState
      } finally { $T1.ArtifactOwner.Dispose() }

      $T2 = New-BootstrapTask -Name 'AnyUrl.3Poll.P2' -LastState $State1 -CurrentInstallers @([ordered]@{ InstallerUrl = $Url990 })
      try {
        $U2 = Get-DumplingsTaskUpdate -Context $T2 -AllowRollback -InstallerTracking @{
          Validator = 'LastModified'; SkipOlderLastModified = $true; SkipOlderLastModifiedScope = 'AnyUrl'; ReadVersion = { '9.9.0' }
        }
        $U2.Outcome | Should -BeExactly 'Updated'
        $Key2 = $U2.Artifacts[0].Key
        $U2.CandidateState.InstallerTracking.Artifacts[$Key2].LastAcceptedLastModified | Should -BeExactly '2026-11-30T11:48:04.0000000+00:00'
        $State2 = Copy-Object $U2.CandidateState
      } finally { $T2.ArtifactOwner.Dispose() }

      $T3 = New-BootstrapTask -Name 'AnyUrl.3Poll.P3' -LastState $State2 -CurrentInstallers @([ordered]@{ InstallerUrl = $Url975 })
      try {
        $U3 = Get-DumplingsTaskUpdate -Context $T3 -AllowRollback -InstallerTracking @{
          Validator = 'LastModified'; SkipOlderLastModified = $true; SkipOlderLastModifiedScope = 'AnyUrl'; ReadVersion = { '9.7.5' }
        }
        $U3.Outcome | Should -BeExactly 'OlderLastModified'
        $U3.Accepted | Should -BeFalse
        $U3.ShouldSubmit | Should -BeFalse
      } finally { $T3.ArtifactOwner.Dispose() }

      # Sequence 2 (SameUrl 3-poll): URL A (Nov 30) -> URL B (Oct 1, identical bytes) -> URL B (Oct 28, new release) => Updated!
      $UrlA = 'https://example.test/same-a.exe'
      $UrlB = 'https://example.test/same-b.exe'
      $BytesSame = [byte[]](20, 20, 20)
      $BytesNext = [byte[]](21, 21, 21)
      $ShaSame = Get-BytesSha256 $BytesSame
      $Global:BootstrapPayloads[$UrlA] = $BytesSame
      $Global:BootstrapPayloads[$UrlB] = $BytesSame
      $Global:BootstrapProbeHeaders[$UrlA] = @{ 'Last-Modified' = @('Mon, 30 Nov 2026 11:48:04 GMT') }
      $Global:BootstrapGetHeaders[$UrlA] = 'Last-Modified: Mon, 30 Nov 2026 11:48:04 GMT'
      $Global:BootstrapProbeHeaders[$UrlB] = @{ 'Last-Modified' = @('Thu, 01 Oct 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$UrlB] = 'Last-Modified: Thu, 01 Oct 2026 10:00:00 GMT'

      $LastA = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ InstallerUrl = $UrlA; InstallerSha256 = $ShaSame }); Locale = @() }
      $SA1 = New-BootstrapTask -Name 'SameUrl.3Poll.P1' -LastState $LastA -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlA })
      try {
        $SU1 = Get-DumplingsTaskUpdate -Context $SA1 -InstallerTracking @{ Validator = 'LastModified'; SkipOlderLastModified = $true; ReadVersion = { '1.0.0' } }
        $SU1.Outcome | Should -BeExactly 'EvidenceChanged'
        $SState1 = Copy-Object $SU1.CandidateState
      } finally { $SA1.ArtifactOwner.Dispose() }

      $SA2 = New-BootstrapTask -Name 'SameUrl.3Poll.P2' -LastState $SState1 -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlB })
      try {
        $SU2 = Get-DumplingsTaskUpdate -Context $SA2 -InstallerTracking @{ Validator = 'LastModified'; SkipOlderLastModified = $true; ReadVersion = { '1.0.0' } }
        $SU2.Outcome | Should -BeExactly 'Changed'
        $SKey2 = $SU2.Artifacts[0].Key
        $SU2.CandidateState.InstallerTracking.Artifacts[$SKey2].LastAcceptedLastModified | Should -BeExactly '2026-10-01T10:00:00.0000000+00:00'
        $SState2 = Copy-Object $SU2.CandidateState
      } finally { $SA2.ArtifactOwner.Dispose() }

      $Global:BootstrapPayloads[$UrlB] = $BytesNext
      $Global:BootstrapProbeHeaders[$UrlB] = @{ 'Last-Modified' = @('Wed, 28 Oct 2026 10:00:00 GMT') }
      $Global:BootstrapGetHeaders[$UrlB] = 'Last-Modified: Wed, 28 Oct 2026 10:00:00 GMT'
      $SA3 = New-BootstrapTask -Name 'SameUrl.3Poll.P3' -LastState $SState2 -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlB })
      try {
        $SU3 = Get-DumplingsTaskUpdate -Context $SA3 -InstallerTracking @{ Validator = 'LastModified'; SkipOlderLastModified = $true; ReadVersion = { '1.1.0' } }
        $SU3.Outcome | Should -BeExactly 'Updated'
        $SU3.CandidateState.Version | Should -BeExactly '1.1.0'
      } finally { $SA3.ArtifactOwner.Dispose() }
    }
  }

  Context 'Feature C: Verified-digest Value tracking bootstrap' {
    It 'caches ValidatorValue immediately on Enforced SHA-256 verification and fast-matches Poll 2 with zero downloads' {
      $Url = 'https://example.test/tosutil'
      $Bytes = [byte[]](7, 8, 9, 10, 11)
      $Sha = Get-BytesSha256 $Bytes
      $Global:BootstrapPayloads[$Url] = $Bytes

      $LastState = [ordered]@{
        Version   = '1.0.19'
        Installer = @([ordered]@{ InstallerUrl = $Url; InstallerSha256 = $Sha })
        Locale    = @()
      }
      $Task1 = New-BootstrapTask -Name 'ByteDance.Tosutil.Poll1' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $Url })
      try {
        $U1 = Get-DumplingsTaskUpdate -Context $Task1 -InstallerTracking @{
          Validator      = 'Value'
          ValidatorValue = $Sha
          ReadVersion    = { '1.0.19' }
          Verification   = [ordered]@{
            ExpectedHash      = $Sha
            ChecksumAlgorithm = 'SHA256'
            Mode              = 'Enforce'
          }
        }
        $U1.Outcome | Should -BeExactly 'EvidenceChanged'
        $U1.Accepted | Should -BeTrue
        $U1.ShouldWrite | Should -BeTrue
        $U1.ShouldSubmit | Should -BeFalse
        $ArtKey = $U1.Artifacts[0].Key
        $U1.CandidateState.InstallerTracking.Artifacts[$ArtKey].AcceptedValues | Should -Be @($Sha)
        ($U1.Warnings -join "`n") | Should -Not -Match 'deferring caching'
        Complete-DumplingsTaskUpdate -Context $Task1 -Update $U1
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly

        # Poll 2 with persisted state and same publisher digest -> 0 downloads
        $SavedState = Copy-Object $U1.CandidateState
      } finally { $Task1.ArtifactOwner.Dispose() }

      $Task2 = New-BootstrapTask -Name 'ByteDance.Tosutil.Poll2' -LastState $SavedState -CurrentInstallers @([ordered]@{ InstallerUrl = $Url })
      try {
        $U2 = Get-DumplingsTaskUpdate -Context $Task2 -InstallerTracking @{
          Validator      = 'Value'
          ValidatorValue = $Sha
          ReadVersion    = { '1.0.19' }
          Verification   = [ordered]@{
            ExpectedHash      = $Sha
            ChecksumAlgorithm = 'SHA256'
            Mode              = 'Enforce'
          }
        }
        $U2.Outcome | Should -BeExactly 'Unchanged'
        $U2.Accepted | Should -BeTrue
        $U2.ShouldWrite | Should -BeFalse
        $U2.ShouldSubmit | Should -BeFalse
        Should -Invoke Invoke-HttpInstallerDownload -ModuleName InstallerTracking -Times 1 -Exactly
      } finally { $Task2.ArtifactOwner.Dispose() }
    }

    It 'throws before adoption on an Enforce checksum mismatch without writing state or triggering release effects' {
      $Url = 'https://example.test/tosutil-bad'
      $Bytes = [byte[]](7, 8, 9, 10, 12)
      $RealSha = Get-BytesSha256 $Bytes
      $WrongSha = '0' * 64
      $Global:BootstrapPayloads[$Url] = $Bytes

      $LastState = [ordered]@{
        Version   = '1.0.19'
        Installer = @([ordered]@{ InstallerUrl = $Url; InstallerSha256 = $RealSha })
        Locale    = @()
      }
      $Task = New-BootstrapTask -Name 'ByteDance.Tosutil.Mismatch' -LastState $LastState -CurrentInstallers @([ordered]@{ InstallerUrl = $Url })
      try {
        $LogBefore = Get-Content (Join-Path $Task.Path 'Log_1.yaml') -Raw
        {
          Get-DumplingsTaskUpdate -Context $Task -InstallerTracking @{
            Validator      = 'Value'
            ValidatorValue = $WrongSha
            ReadVersion    = { '1.0.19' }
            Verification   = [ordered]@{
              ExpectedHash      = $WrongSha
              ChecksumAlgorithm = 'SHA256'
              Mode              = 'Enforce'
            }
          }
        } | Should -Throw '*mismatch*'
        (Get-Content (Join-Path $Task.Path 'Log_1.yaml') -Raw) | Should -BeExactly $LogBefore
        Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Times 0 -Exactly
        Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
      } finally { $Task.ArtifactOwner.Dispose() }
    }

    It 'still defers ValidatorValue under Warn mode or for opaque non-digest tokens, and scopes qualification per row' {
      $UrlA = 'https://example.test/row-a.exe'
      $UrlB = 'https://example.test/row-b.exe'
      $BytesA = [byte[]](11, 22, 33)
      $BytesB = [byte[]](44, 55, 66)
      $ShaA = Get-BytesSha256 $BytesA
      $ShaB = Get-BytesSha256 $BytesB
      $Global:BootstrapPayloads[$UrlA] = $BytesA
      $Global:BootstrapPayloads[$UrlB] = $BytesB

      # Case 1: Warn mode -> defers caching
      $LastWarn = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ InstallerUrl = $UrlA; InstallerSha256 = $ShaA })
        Locale    = @()
      }
      $TaskWarn = New-BootstrapTask -Name 'Digest.WarnMode' -LastState $LastWarn -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlA })
      try {
        $UWarn = Get-DumplingsTaskUpdate -Context $TaskWarn -InstallerTracking @{
          Validator      = 'Value'
          ValidatorValue = $ShaA
          ReadVersion    = { '1.0.0' }
          Verification   = [ordered]@{ ExpectedHash = $ShaA; ChecksumAlgorithm = 'SHA256'; Mode = 'Warn' }
        }
        $UWarn.Outcome | Should -BeExactly 'EvidenceChanged'
        $KeyWarn = $UWarn.Artifacts[0].Key
        $UWarn.CandidateState.InstallerTracking.Artifacts[$KeyWarn].AcceptedValues | Should -HaveCount 0
      } finally { $TaskWarn.ArtifactOwner.Dispose() }

      # Case 2: Opaque token with Enforce verification -> defers caching
      $TaskOpaque = New-BootstrapTask -Name 'Digest.OpaqueToken' -LastState $LastWarn -CurrentInstallers @([ordered]@{ InstallerUrl = $UrlA })
      try {
        $UOpaque = Get-DumplingsTaskUpdate -Context $TaskOpaque -InstallerTracking @{
          Validator      = 'Value'
          ValidatorValue = 'opaque-build-token'
          ReadVersion    = { '1.0.0' }
          Verification   = [ordered]@{ ExpectedHash = $ShaA; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' }
        }
        $UOpaque.Outcome | Should -BeExactly 'EvidenceChanged'
        $KeyOpaque = $UOpaque.Artifacts[0].Key
        $UOpaque.CandidateState.InstallerTracking.Artifacts[$KeyOpaque].AcceptedValues | Should -HaveCount 0
      } finally { $TaskOpaque.ArtifactOwner.Dispose() }

      # Case 3: Mixed 2-row release (Row 0 verified digest, Row 1 opaque token) -> only Row 0 caches immediately
      $LastMixed = [ordered]@{
        Version   = '1.0.0'
        Installer = @(
          [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlA; InstallerSha256 = $ShaA }
          [ordered]@{ Architecture = 'x86'; InstallerUrl = $UrlB; InstallerSha256 = $ShaB }
        )
        Locale    = @()
      }
      $TaskMixed = New-BootstrapTask -Name 'Digest.MixedTwoRow' -LastState $LastMixed -CurrentInstallers @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlA }
        [ordered]@{ Architecture = 'x86'; InstallerUrl = $UrlB }
      )
      try {
        $UMixed = Get-DumplingsTaskUpdate -Context $TaskMixed -InstallerTracking @{
          Validator   = 'Value'
          ReadVersion = { '1.0.0' }
          Installers  = @(
            @{ InstallerIndex = 0; ValidatorValue = $ShaA; Verification = [ordered]@{ ExpectedHash = $ShaA; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } }
            @{ InstallerIndex = 1; ValidatorValue = 'opaque-x86-token' }
          )
        }
        $UMixed.Outcome | Should -BeExactly 'EvidenceChanged'
        $KeyA = $UMixed.Artifacts[0].Key
        $KeyB = $UMixed.Artifacts[1].Key
        $UMixed.CandidateState.InstallerTracking.Artifacts[$KeyA].AcceptedValues | Should -Be @($ShaA)
        $UMixed.CandidateState.InstallerTracking.Artifacts[$KeyB].AcceptedValues | Should -HaveCount 0
      } finally { $TaskMixed.ArtifactOwner.Dispose() }

      # Case 4: Row 0 qualifies, Row 1 is Inconclusive -> whole bootstrap rejected (BootstrapInconclusive), nothing cached
      $LastInc = [ordered]@{
        Version   = '1.0.0'
        Installer = @(
          [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlA; InstallerSha256 = $ShaA }
          [ordered]@{ Architecture = 'x86'; InstallerUrl = $UrlB }
        )
        Locale    = @()
      }
      $TaskInc = New-BootstrapTask -Name 'Digest.OneInconclusive' -LastState $LastInc -CurrentInstallers @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlA }
        [ordered]@{ Architecture = 'x86'; InstallerUrl = $UrlB }
      )
      try {
        $UInc = Get-DumplingsTaskUpdate -Context $TaskInc -InstallerTracking @{
          Validator   = 'Value'
          ReadVersion = { '1.0.0' }
          Installers  = @(
            @{ InstallerIndex = 0; ValidatorValue = $ShaA; Verification = [ordered]@{ ExpectedHash = $ShaA; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } }
            @{ InstallerIndex = 1; ValidatorValue = $ShaB; Verification = [ordered]@{ ExpectedHash = $ShaB; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } }
          )
        }
        $UInc.Outcome | Should -BeExactly 'BootstrapInconclusive'
        $UInc.Accepted | Should -BeFalse
        $UInc.CandidateState.Contains('InstallerTracking') | Should -BeFalse
      } finally { $TaskInc.ArtifactOwner.Dispose() }

      # Case 5: Row 0 triggers Rebuilt, Row 1 has Enforce SHA-256 receipt but no legacy history (Inconclusive) -> Row 1 stays uncached
      $OldShaA = Get-BytesSha256 ([byte[]](99, 98, 97))
      $LastSiblingRebuild = [ordered]@{
        Version   = '1.0.0'
        Installer = @(
          [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlA; InstallerSha256 = $OldShaA }
          [ordered]@{ Architecture = 'x86'; InstallerUrl = $UrlB }
        )
        Locale    = @()
      }
      $TaskSib = New-BootstrapTask -Name 'Digest.SiblingRebuildInconclusive' -LastState $LastSiblingRebuild -CurrentInstallers @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = $UrlA }
        [ordered]@{ Architecture = 'x86'; InstallerUrl = $UrlB }
      )
      try {
        $USib = Get-DumplingsTaskUpdate -Context $TaskSib -InstallerTracking @{
          Validator   = 'Value'
          ReadVersion = { '1.0.0' }
          Installers  = @(
            @{ InstallerIndex = 0; ValidatorValue = $ShaA; Verification = [ordered]@{ ExpectedHash = $ShaA; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } }
            @{ InstallerIndex = 1; ValidatorValue = $ShaB; Verification = [ordered]@{ ExpectedHash = $ShaB; ChecksumAlgorithm = 'SHA256'; Mode = 'Enforce' } }
          )
        }
        $USib.Outcome | Should -BeExactly 'Rebuilt'
        $KeySibA = $USib.Artifacts[0].Key
        $KeySibB = $USib.Artifacts[1].Key
        $USib.CandidateState.InstallerTracking.Artifacts[$KeySibA].AcceptedValues | Should -Be @($ShaA)
        $USib.CandidateState.InstallerTracking.Artifacts[$KeySibB].AcceptedValues | Should -HaveCount 0
      } finally { $TaskSib.ArtifactOwner.Dispose() }
    }
  }
}
