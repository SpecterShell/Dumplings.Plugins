. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  $Script:DumplingsTestRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
  $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsTestRoot '..'))
  $Script:DumplingsModulesRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModuleRoot '..'))
  $Script:DumplingsRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModulesRoot '..'))
  . (Join-Path $Script:DumplingsTestRoot 'Support\TestFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package

  function global:Write-Log {
    param ($Object, $Level)
    $null = $Object, $Level
  }

  function New-SubmissionTestTask {
    param (
      [Parameter(Mandatory)][string]$Name,
      [Parameter(Mandatory)][System.Collections.IDictionary]$Config
    )

    [pscustomobject]@{ Name = $Name; Config = $Config; Logs = [Collections.Generic.List[string]]::new() }
  }

  function New-CheckTestTask {
    param (
      [Parameter(Mandatory)][string]$Name,
      [Parameter(Mandatory)][string]$LastInstallerUrl,
      [Parameter(Mandatory)][string]$CurrentInstallerUrl,
      [System.Collections.IDictionary]$Config = [ordered]@{}
    )

    [pscustomobject]@{
      Name = $Name; Config = $Config; Status = [Collections.Generic.List[string]]::new(); Logs = [Collections.Generic.List[string]]::new()
      CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ InstallerUrl = $CurrentInstallerUrl }); Locale = @() }
      LastState    = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ InstallerUrl = $LastInstallerUrl }); Locale = @() }
    }
  }
}

Describe 'PackageTask WinGet submission claims' -Tag Unit {
  BeforeEach {
    $Global:DumplingsPreference = [ordered]@{ EnableSubmit = $true }
    $Global:DumplingsStorage = [hashtable]::Synchronized(@{})
    $Global:DumplingsStorage['__DumplingsWinGetSubmissionClaims'] =
    [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $Global:SubmissionTestCalls = [Collections.Generic.List[string]]::new()
    $Global:SubmissionTestSkipInstallerAnalysis = [Collections.Generic.List[bool]]::new()
    $Global:SubmissionTestShouldFail = $false
    Mock Send-WinGetManifest -ModuleName WinGetSubmission {
      param ($Task, [switch]$SkipInstallerAnalysis, [scriptblock]$Logger)
      if ($Global:SubmissionTestShouldFail) { throw 'synthetic submission failure' }
      $Global:SubmissionTestCalls.Add($Task.Name)
      $Global:SubmissionTestSkipInstallerAnalysis.Add($SkipInstallerAnalysis.IsPresent)
      $null = $Logger.Invoke('from submission', 'Info')
    }
  }

  It 'allows one task to claim an identifier and skips a different task case-insensitively' {
    $First = New-SubmissionTestTask -Name First -Config ([ordered]@{ WinGetIdentifier = 'Example.Package' })
    $Second = New-SubmissionTestTask -Name Second -Config ([ordered]@{ WinGetIdentifier = 'example.package' })

    Submit-DumplingsTaskManifest -Context $First
    Submit-DumplingsTaskManifest -Context $Second

    $Global:SubmissionTestCalls.ToArray() | Should -Be @('First')
    $First.Logs | Should -Contain 'from submission'
    $Second.Logs -join "`n" | Should -Match "task 'First' already owns"
  }

  It 'allows the owning task to submit the same identifier again' {
    $Task = New-SubmissionTestTask -Name Owner -Config ([ordered]@{ WinGetIdentifier = 'Example.Package' })

    Submit-DumplingsTaskManifest -Context $Task
    Submit-DumplingsTaskManifest -Context $Task

    $Global:SubmissionTestCalls.ToArray() | Should -Be @('Owner', 'Owner')
  }

  It 'claims the effective new identifier using submission precedence' {
    $Task = New-SubmissionTestTask -Name Alias -Config ([ordered]@{
        WinGetIdentifier           = 'Example.Reference'
        WinGetPackageIdentifier    = 'Example.PackageReference'
        WinGetNewIdentifier        = 'Example.LegacyTarget'
        WinGetNewPackageIdentifier = 'Example.Target'
      })

    Submit-DumplingsTaskManifest -Context $Task

    $Global:DumplingsStorage['__DumplingsWinGetSubmissionClaims'].ContainsKey('Example.Target') | Should -BeTrue
    $Global:DumplingsStorage['__DumplingsWinGetSubmissionClaims'].Count | Should -Be 1
  }

  It 'allows unrelated identifiers to submit independently' {
    $First = New-SubmissionTestTask -Name First -Config ([ordered]@{ WinGetIdentifier = 'Example.One' })
    $Second = New-SubmissionTestTask -Name Second -Config ([ordered]@{ WinGetIdentifier = 'Example.Two' })
    Submit-DumplingsTaskManifest -Context $First
    Submit-DumplingsTaskManifest -Context $Second

    $Global:SubmissionTestCalls.ToArray() | Should -Be @('First', 'Second')
  }

  It 'retains the claim after submission failure' {
    $First = New-SubmissionTestTask -Name First -Config ([ordered]@{ WinGetIdentifier = 'Example.Package' })
    $Second = New-SubmissionTestTask -Name Second -Config ([ordered]@{ WinGetIdentifier = 'Example.Package' })
    $Global:SubmissionTestShouldFail = $true

    { Submit-DumplingsTaskManifest -Context $First } | Should -Throw '*synthetic submission failure*'
    $Global:SubmissionTestShouldFail = $false
    Submit-DumplingsTaskManifest -Context $Second

    $Global:SubmissionTestCalls | Should -BeNullOrEmpty
    $Global:DumplingsStorage['__DumplingsWinGetSubmissionClaims']['Example.Package'] | Should -BeExactly 'First'
  }

  It 'passes the global installer-analysis skip preference to submission' {
    $Global:DumplingsPreference.SkipInstallerAnalysis = $true
    $Task = New-SubmissionTestTask -Name GlobalSkip -Config ([ordered]@{ WinGetIdentifier = 'Example.GlobalSkip' })

    Submit-DumplingsTaskManifest -Context $Task

    $Global:SubmissionTestSkipInstallerAnalysis.ToArray() | Should -Be @($true)
  }

  It 'passes the task installer-analysis skip setting to submission' {
    $Task = New-SubmissionTestTask -Name TaskSkip -Config ([ordered]@{
        WinGetIdentifier      = 'Example.TaskSkip'
        SkipInstallerAnalysis = $true
      })

    Submit-DumplingsTaskManifest -Context $Task

    $Global:SubmissionTestSkipInstallerAnalysis.ToArray() | Should -Be @($true)
  }
}

Describe 'Task status source-change warning' -Tag Unit {
  BeforeEach {
    $Global:DumplingsPreference = [ordered]@{}
  }

  It 'warns when the installer source identity changes' {
    $Task = New-CheckTestTask -Name DomainChange `
      -LastInstallerUrl 'https://github.com/example/old/releases/download/v1/app.exe' `
      -CurrentInstallerUrl 'https://github.com/example/new/releases/download/v2/app.exe'

    $null = Get-DumplingsTaskStatus -Context $Task

    $Task.Logs | Should -Contain "⚠️ [Installer #1/1] The installer source identity 'github.com/example/old' changed to 'github.com/example/new'"
  }

  It 'labels a changed source with its current installer position' {
    $Task = New-CheckTestTask -Name MultipleInstallers `
      -LastInstallerUrl 'https://download.invantive.com/setup-x64.msi' `
      -CurrentInstallerUrl 'https://download.invantive.com/setup-x64-new.msi'
    $Task.LastState.Installer += [ordered]@{ InstallerUrl = 'https://download.invantive.com/setup-arm64.msi' }
    $Task.CurrentState.Installer += [ordered]@{ InstallerUrl = 'https://download.invantive.eu/setup-arm64.msi' }

    $null = Get-DumplingsTaskStatus -Context $Task

    $Task.Logs | Should -Contain "⚠️ [Installer #2/2] The installer source identity 'download.invantive.com' changed to 'download.invantive.eu'"
    @($Task.Logs.Where({ $_ -like '*source identity*' })).Count | Should -Be 1
  }

  It 'preserves all trusted sources when reporting a new source' {
    $Task = New-CheckTestTask -Name MultipleSources `
      -LastInstallerUrl 'https://download.example.com/setup.exe' `
      -CurrentInstallerUrl 'https://new.example.com/setup.exe'
    $Task.LastState.Installer += [ordered]@{ InstallerUrl = 'https://cdn.example.com/setup.exe' }

    $null = Get-DumplingsTaskStatus -Context $Task

    $Task.Logs | Should -Contain "⚠️ [Installer #1/1] The installer source identities 'download.example.com', 'cdn.example.com' changed to 'new.example.com'"
  }

  It 'marks error logs with a cross mark and leaves info logs unmarked' {
    $Task = New-CheckTestTask -Name LogMarkers `
      -LastInstallerUrl 'https://github.com/example/repo/releases/download/v1/app.exe' `
      -CurrentInstallerUrl 'https://github.com/example/repo/releases/download/v2/app.exe'

    Write-DumplingsTaskLog -Context $Task -Message 'Something went wrong' -Level Error
    Write-DumplingsTaskLog -Context $Task -Message 'Just a note' -Level Info

    $Task.Logs[0] | Should -Be '❌ Something went wrong'
    $Task.Logs[1] | Should -Be 'Just a note'
  }

  It 'does not warn when the URL changes within the same source identity' {
    $Task = New-CheckTestTask -Name SameIdentity `
      -LastInstallerUrl 'https://github.com/example/repo/releases/download/v1/app.exe' `
      -CurrentInstallerUrl 'https://github.com/example/repo/releases/download/v2/app.exe'

    $null = Get-DumplingsTaskStatus -Context $Task

    $Task.Logs -join "`n" | Should -Not -Match 'source identity'
  }

  It 'does not warn when GitLab generic package versions change within one project' {
    $Task = New-CheckTestTask -Name GitLabPackage `
      -LastInstallerUrl 'https://gitlab.com/api/v4/projects/4207231/packages/generic/graphviz-releases/16.0.0/windows_10_cmake_Release_graphviz-install-16.0.0-win32.exe' `
      -CurrentInstallerUrl 'https://gitlab.com/api/v4/projects/4207231/packages/generic/graphviz-releases/16.1.0/windows_10_cmake_Release_graphviz-install-16.1.0-win32.exe'
    $Task.LastState.Installer += [ordered]@{ InstallerUrl = 'https://gitlab.com/api/v4/projects/4207231/packages/generic/graphviz-releases/16.0.0/windows_10_cmake_Release_graphviz-install-16.0.0-win64.exe' }
    $Task.CurrentState.Installer += [ordered]@{ InstallerUrl = 'https://gitlab.com/api/v4/projects/4207231/packages/generic/graphviz-releases/16.1.0/windows_10_cmake_Release_graphviz-install-16.1.0-win64.exe' }

    $null = Get-DumplingsTaskStatus -Context $Task

    $Task.Logs -join "`n" | Should -Not -Match 'source identity'
  }

  It 'does not warn for a new task' {
    $Task = New-CheckTestTask -Name NewTask -LastInstallerUrl 'https://old.example.test/setup.exe' -CurrentInstallerUrl 'https://new.example.test/setup.exe'
    $Task.LastState = $null
    $Task.Status.Add('New')

    $null = Get-DumplingsTaskStatus -Context $Task

    $Task.Logs -join "`n" | Should -Not -Match 'source identity'
  }

  It 'does not warn when the task checks versions only' {
    $Task = New-CheckTestTask -Name VersionOnly `
      -LastInstallerUrl 'https://github.com/example/old/releases/download/v1/app.exe' `
      -CurrentInstallerUrl 'https://github.com/example/new/releases/download/v2/app.exe' `
      -Config ([ordered]@{ CheckVersionOnly = $true })

    $null = Get-DumplingsTaskStatus -Context $Task

    $Task.Logs -join "`n" | Should -Not -Match 'source identity'
  }
}

AfterAll {
  Remove-Item -Path 'Function:\Write-Log' -Force -ErrorAction Ignore
  Remove-Variable -Name SubmissionTestCalls, SubmissionTestSkipInstallerAnalysis, SubmissionTestShouldFail -Scope Global -ErrorAction Ignore
}
