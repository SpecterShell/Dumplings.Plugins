# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  $Script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../..'))
  $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package

  function Script:New-UpdateTestContext {
    param (
      [string]$Name = 'Contoso.UpdateOpts',
      [hashtable]$LastState = $null,
      [hashtable]$CurrentState = $null,
      [hashtable]$Config = @{}
    )
    $Dir = Join-Path $TestDrive ("updopt-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'
    $Cfg = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = $Name }
    foreach ($K in $Config.Keys) { $Cfg[$K] = $Config[$K] }
    $Ctx = New-DumplingsPackageTaskContext -Properties @{
      Name   = $Name
      Path   = $Dir
      Config = $Cfg
    }
    if ($null -ne $LastState) {
      $Ctx.LastState = Copy-Object $LastState
      $Ctx.Status.Clear()
    }
    if ($null -ne $CurrentState) {
      $Ctx.CurrentState = Copy-Object $CurrentState
    }
    return $Ctx
  }
}

Describe 'Get-DumplingsTaskUpdate -SubmitOnChanged and -AllowRollback' -Tag Unit, Offline {
  BeforeEach {
    $Script:SavedPref = $Global:DumplingsPreference
    $Global:DumplingsPreference = @{ EnableWrite = $false; EnableMessage = $false; EnableSubmit = $false; Dry = $false }
  }
  AfterEach {
    $Global:DumplingsPreference = $Script:SavedPref
  }

  It 'gates Ordinary -SubmitOnChanged strictly on Outcome == Changed' {
    $Last = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ InstallerUrl = 'https://example.test/app-2.0-en.exe' }); Locale = @() }
    $CurChanged = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ InstallerUrl = 'https://example.test/app-2.0-en.exe' }, [ordered]@{ InstallerUrl = 'https://example.test/app-2.0-fr.exe' }); Locale = @() }

    $Ctx1 = New-UpdateTestContext -LastState $Last -CurrentState $CurChanged
    try {
      $UDefault = Get-DumplingsTaskUpdate -Context $Ctx1
      $UDefault.Outcome | Should -BeExactly 'Changed'
      $UDefault.ShouldMessage | Should -BeTrue
      $UDefault.ShouldSubmit | Should -BeFalse

      $USubmit = Get-DumplingsTaskUpdate -Context $Ctx1 -SubmitOnChanged
      $USubmit.Outcome | Should -BeExactly 'Changed'
      $USubmit.Accepted | Should -BeTrue
      $USubmit.NeedsMetadata | Should -BeTrue
      $USubmit.ShouldWrite | Should -BeTrue
      $USubmit.ShouldMessage | Should -BeTrue
      $USubmit.ShouldSubmit | Should -BeTrue
    } finally { $Ctx1.ArtifactOwner.Dispose() }

    # New and Unchanged must NEVER submit even when -SubmitOnChanged is set.
    $CtxNew = New-UpdateTestContext -LastState $null -CurrentState $CurChanged
    try {
      $UNew = Get-DumplingsTaskUpdate -Context $CtxNew -SubmitOnChanged
      $UNew.Outcome | Should -BeExactly 'New'
      $UNew.ShouldSubmit | Should -BeFalse
    } finally { $CtxNew.ArtifactOwner.Dispose() }

    $CtxSame = New-UpdateTestContext -LastState $Last -CurrentState $Last
    try {
      $USame = Get-DumplingsTaskUpdate -Context $CtxSame -SubmitOnChanged
      $USame.Outcome | Should -BeExactly 'Unchanged'
      $USame.ShouldSubmit | Should -BeFalse
    } finally { $CtxSame.ArtifactOwner.Dispose() }
  }

  It 'supports Ordinary -AllowRollback with full five-effect acceptance and preserves default rejection' {
    $Last = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ InstallerUrl = 'https://example.test/app-2.0.exe' }); Locale = @() }
    $CurLower = [ordered]@{ Version = '1.9.0'; Installer = @([ordered]@{ InstallerUrl = 'https://example.test/app-1.9.exe' }); Locale = @() }

    $Ctx = New-UpdateTestContext -LastState $Last -CurrentState $CurLower
    try {
      $UReject = Get-DumplingsTaskUpdate -Context $Ctx -SubmitOnChanged
      $UReject.Outcome | Should -BeExactly 'Rollbacked'
      $UReject.Accepted | Should -BeFalse
      $UReject.NeedsMetadata | Should -BeFalse
      $UReject.ShouldWrite | Should -BeFalse
      $UReject.ShouldMessage | Should -BeFalse
      $UReject.ShouldSubmit | Should -BeFalse

      $UAllow = Get-DumplingsTaskUpdate -Context $Ctx -AllowRollback
      $UAllow.Outcome | Should -BeExactly 'Rollbacked'
      $UAllow.Accepted | Should -BeTrue
      $UAllow.NeedsMetadata | Should -BeTrue
      $UAllow.ShouldWrite | Should -BeTrue
      $UAllow.ShouldMessage | Should -BeTrue
      $UAllow.ShouldSubmit | Should -BeTrue
    } finally { $Ctx.ArtifactOwner.Dispose() }
  }

  It 'validates Tracked -SubmitOnChanged and -AllowRollback strictly and submits URL-only same-bytes changes only when opted in' {
    $PayloadPath = Join-Path $TestDrive 'tracked-same-bytes.bin'
    [IO.File]::WriteAllBytes($PayloadPath, [Text.Encoding]::UTF8.GetBytes('same-installer-bytes'))
    $ExpectedHash = (Get-FileHash -LiteralPath $PayloadPath -Algorithm SHA256).Hash

    $ProbeCb = { param($Uri, $Opts) @{ StatusCode = 200; Headers = @{ ETag = @('"etag-1"') }; RequestUri = $Uri } }
    $DownloadCb = {
      param($Uri, $Dest, $Opts)
      Copy-Item -LiteralPath $PayloadPath -Destination $Dest -Force
      @{ Path = $Dest; OwnsFile = $true; Response = @{ StatusCode = 200; Headers = @{ ETag = @('"etag-1"') }; RequestUri = $Uri } }
    }.GetNewClosure()
    $ReadVerCb = { param($Path, $Inst) '2.0.0' }

    # Reject non-boolean string "false", explicit $null, per-installer overrides, and conflicting top-level vs dict values.
    $CtxErr = New-UpdateTestContext -CurrentState ([ordered]@{ Version = $null; Installer = @([ordered]@{ InstallerUrl = 'https://example.test/a.exe' }); Locale = @() })
    try {
      { Get-DumplingsTaskUpdate -Context $CtxErr -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; AllowRollback = 'false' } } | Should -Throw '*must be a boolean*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; SubmitOnChanged = 'false' } } | Should -Throw '*must be a boolean*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; AllowRollback = $null } } | Should -Throw '*must be a boolean*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; SubmitOnChanged = $null } } | Should -Throw '*must be a boolean*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -AllowRollback -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; AllowRollback = $null } } | Should -Throw '*must be a boolean*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -SubmitOnChanged -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; SubmitOnChanged = $null } } | Should -Throw '*must be a boolean*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; Installers = @(@{ InstallerIndex = 0; SubmitOnChanged = $true }) } } | Should -Throw '*Unknown per-installer tracking option*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; Installers = @(@{ InstallerIndex = 0; Keys = 'InstallerIndex'; SubmitOnChanged = $true }) } } | Should -Throw '*Unknown per-installer tracking option*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; Installers = @(@{ InstallerIndex = 0; Keys = 'InstallerIndex'; AllowRollback = $true }) } } | Should -Throw '*Unknown per-installer tracking option*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -AllowRollback -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; AllowRollback = $false } } | Should -Throw '*Conflicting*'
      { Get-DumplingsTaskUpdate -Context $CtxErr -SubmitOnChanged -InstallerTracking @{ Validator = 'ETag'; ReadVersion = $ReadVerCb; SubmitOnChanged = $false } } | Should -Throw '*Conflicting*'
    } finally { $CtxErr.ArtifactOwner.Dispose() }

    # Poll 1: establish tracked baseline at URL v1.
    $Ctx1 = New-UpdateTestContext -LastState $null -CurrentState ([ordered]@{ Version = $null; Installer = @([ordered]@{ InstallerUrl = 'https://example.test/v1/app.exe' }); Locale = @() })
    try {
      $U1 = Get-DumplingsTaskUpdate -Context $Ctx1 -InstallerTracking @{
        Validator = 'ETag'; Probe = $ProbeCb; Download = $DownloadCb; RequestKey = 'rk-1'; ReadVersion = $ReadVerCb
      }
      $U1.Outcome | Should -BeExactly 'New'
      $SeededState = Copy-Object $U1.CandidateState
      $SeededState.Installer[0].InstallerSha256 | Should -BeExactly $ExpectedHash

      # Poll 2: URL changes to v2 with IDENTICAL bytes => Outcome = 'Changed'.
      $Ctx2 = New-UpdateTestContext -LastState $SeededState -CurrentState ([ordered]@{ Version = $null; Installer = @([ordered]@{ InstallerUrl = 'https://example.test/v2/app.exe' }); Locale = @() })
      try {
        $U2Default = Get-DumplingsTaskUpdate -Context $Ctx2 -InstallerTracking @{
          Validator = 'ETag'; Probe = $ProbeCb; Download = $DownloadCb; RequestKey = 'rk-1'; ReadVersion = $ReadVerCb
        }
        $U2Default.Outcome | Should -BeExactly 'Changed'
        $U2Default.ShouldMessage | Should -BeTrue
        $U2Default.ShouldSubmit | Should -BeFalse

        $U2OptIn = Get-DumplingsTaskUpdate -Context $Ctx2 -SubmitOnChanged -InstallerTracking @{
          Validator = 'ETag'; Probe = $ProbeCb; Download = $DownloadCb; RequestKey = 'rk-1'; ReadVersion = $ReadVerCb
        }
        $U2OptIn.Outcome | Should -BeExactly 'Changed'
        $U2OptIn.ShouldSubmit | Should -BeTrue

        $U2DictOptIn = Get-DumplingsTaskUpdate -Context $Ctx2 -InstallerTracking @{
          Validator = 'ETag'; Probe = $ProbeCb; Download = $DownloadCb; RequestKey = 'rk-1'; ReadVersion = $ReadVerCb; SubmitOnChanged = $true
        }
        $U2DictOptIn.Outcome | Should -BeExactly 'Changed'
        $U2DictOptIn.ShouldSubmit | Should -BeTrue
      } finally { $Ctx2.ArtifactOwner.Dispose() }
    } finally { $Ctx1.ArtifactOwner.Dispose() }
  }

  It 'preserves RARLab.WinRAR 14 -> 15 Changed-URL submission with conditional IgnorePRCheck and normal Updated without IgnorePRCheck' {
    $SubmittedCalls = [Collections.Generic.List[object]]::new()
    Mock Show-DumplingsTaskState -ModuleName TaskUpdate {}
    Mock Write-DumplingsTaskState -ModuleName TaskUpdate {}
    Mock Send-DumplingsTaskMessage -ModuleName TaskUpdate {}
    Mock Submit-DumplingsTaskManifest -ModuleName TaskUpdate {
      param($Context, $SubmissionOptions)
      $SubmittedCalls.Add([ordered]@{ Version = $Context.CurrentState.Version; Count = $Context.CurrentState.Installer.Count; Options = (Copy-Object $SubmissionOptions) })
    }

    $MakeWinRarState = {
      param([string]$Ver, [int]$Count)
      $Inst = @(for ($i = 1; $i -le $Count; $i++) { [ordered]@{ InstallerLocale = "loc-$i"; Architecture = 'x64'; InstallerUrl = "https://www.rarlab.com/rar/winrar-x64-$($Ver.Replace('.', ''))-$i.exe" } })
      [ordered]@{ Version = $Ver; Installer = $Inst; Locale = @() }
    }

    # Poll 1: 7.30 with 14 installers (Updated from 7.20) -> below 15 gate, SkipSubmit!
    $Last720 = & $MakeWinRarState '7.20' 15
    $Cur730_14 = & $MakeWinRarState '7.30' 14
    $Ctx1 = New-UpdateTestContext -Name 'RARLab.WinRAR' -LastState $Last720 -CurrentState $Cur730_14
    try {
      $U1 = Get-DumplingsTaskUpdate -Context $Ctx1 -RecordCheck -SubmitOnChanged
      $U1.Outcome | Should -BeExactly 'Updated'
      $U1.ShouldSubmit | Should -BeTrue
      if ($U1.CandidateState.Installer.Count -ge 15) {
        Complete-DumplingsTaskUpdate -Context $Ctx1 -Update $U1
      } else {
        Complete-DumplingsTaskUpdate -Context $Ctx1 -Update $U1 -SkipSubmit
      }
      $SubmittedCalls.Count | Should -Be 0

      # Poll 2: 7.30 grows 14 -> 15 installers (Outcome = 'Changed') -> submits with IgnorePRCheck = $true!
      $Cur730_15 = & $MakeWinRarState '7.30' 15
      $Ctx2 = New-UpdateTestContext -Name 'RARLab.WinRAR' -LastState $Ctx1.CurrentState -CurrentState $Cur730_15
      try {
        $U2 = Get-DumplingsTaskUpdate -Context $Ctx2 -RecordCheck -SubmitOnChanged
        $U2.Outcome | Should -BeExactly 'Changed'
        $U2.ShouldSubmit | Should -BeTrue
        $SubOpts2 = [ordered]@{}
        if ('Changed' -in $U2.StatusFlags -and 'Updated' -notin $U2.StatusFlags) { $SubOpts2['IgnorePRCheck'] = $true }
        Complete-DumplingsTaskUpdate -Context $Ctx2 -Update $U2 -SubmissionOptions $SubOpts2
        $SubmittedCalls.Count | Should -Be 1
        $SubmittedCalls[0].Version | Should -BeExactly '7.30'
        $SubmittedCalls[0].Count | Should -Be 15
        $SubmittedCalls[0].Options['IgnorePRCheck'] | Should -BeTrue

        # Poll 3: 7.31 with 15 installers (Outcome = 'Updated') -> submits WITHOUT IgnorePRCheck!
        $Cur731_15 = & $MakeWinRarState '7.31' 15
        $Ctx3 = New-UpdateTestContext -Name 'RARLab.WinRAR' -LastState $Ctx2.CurrentState -CurrentState $Cur731_15
        try {
          $U3 = Get-DumplingsTaskUpdate -Context $Ctx3 -RecordCheck -SubmitOnChanged
          $U3.Outcome | Should -BeExactly 'Updated'
          $U3.ShouldSubmit | Should -BeTrue
          $SubOpts3 = [ordered]@{}
          if ('Changed' -in $U3.StatusFlags -and 'Updated' -notin $U3.StatusFlags) { $SubOpts3['IgnorePRCheck'] = $true }
          Complete-DumplingsTaskUpdate -Context $Ctx3 -Update $U3 -SubmissionOptions $SubOpts3
          $SubmittedCalls.Count | Should -Be 2
          $SubmittedCalls[1].Version | Should -BeExactly '7.31'
          ($null -eq $SubmittedCalls[1].Options -or -not $SubmittedCalls[1].Options.Contains('IgnorePRCheck')) | Should -BeTrue
        } finally { $Ctx3.ArtifactOwner.Dispose() }
      } finally { $Ctx2.ArtifactOwner.Dispose() }
    } finally { $Ctx1.ArtifactOwner.Dispose() }
  }
}
