Describe 'External installer family contract' -Tag Unit {
  BeforeAll {
    $Lib = Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit/Libraries/Infrastructure'
    Import-Module "$Lib/InstallerFamilyRegistry.psm1", "$Lib/FileSystem.psm1"
    $Manifest = Join-Path $TestDrive 'Independent.psd1'
    Set-Content -LiteralPath (Join-Path $TestDrive 'Independent.psm1') -Value @'
function New-IndependentParser {
  [CmdletBinding()]
  param ($Configuration, $Services)
  if (!$Configuration.Contains('Label')) { throw 'Missing Label.' }
  $Label = $Configuration.Label
  $Count = $Services.Count
  $Clock = $Services['clock']
  @{
    Id = 'independent'; Aliases = @('separate')
    Probe = { @{ Applicability = 'match'; Role = 'outer' } }
    Operations = @{ Inspect = { "$Label/$Count/$Clock/$PID" }.GetNewClosure() }
  }
}
'@
    Set-Content -LiteralPath $Manifest -Value @'
@{
  RootModule = 'Independent.psm1'; ModuleVersion = '1.0'; FunctionsToExport = @('New-IndependentParser')
  PrivateData = @{ DumplingsInstallerPlugin = @{ ContractVersion = 1; Id = 'independent'; Factory = 'New-IndependentParser'; Requires = @('clock') } }
}
'@
  }

  It 'keeps configurations independent and injects only the named capability into the same process' {
    foreach ($Label in 'first', 'second') {
      $Family = Import-InstallerFamilyPlugin $Manifest -Configuration @{ Label = $Label } -Service @{ clock = 'test'; unrelated = 'not-for-this-plugin' }
      $Registry = New-InstallerFamilyRegistry -Plugin $Family
      (Invoke-InstallerFamilyOperation -Family separate -Path $Manifest -Registry $Registry).Result | Should -BeExactly "$Label/1/test/$PID"
    }
    Get-Command New-IndependentParser -ErrorAction Ignore | Should -BeNullOrEmpty
  }

  It 'rejects unmet requirements and reports configuration errors without selecting another backend' {
    { Import-InstallerFamilyPlugin $Manifest -Service @{ Clock = 'wrong case' } } | Should -Throw "*requires service 'clock'*"
    { Import-InstallerFamilyPlugin $Manifest -Service @{ clock = 'test' } } | Should -Throw '*Missing Label*'
  }

  It 'rejects the contract version before executing the plugin module' {
    $Bad = Join-Path $TestDrive 'Bad.psd1'
    Set-Content -LiteralPath (Join-Path $TestDrive 'Bad.psm1') -Value "throw 'Should not load'"
    Set-Content -LiteralPath $Bad -Value "@{ RootModule = 'Bad.psm1'; ModuleVersion = '1.0'; PrivateData = @{ DumplingsInstallerPlugin = @{ ContractVersion = 2; Id = 'future'; Factory = 'New-Future' } } }"
    { Import-InstallerFamilyPlugin $Bad } | Should -Throw '*unsupported contract version*'
  }

  It 'enforces the same declaration for standalone imports and Core catalogs: <Field>' -ForEach @(
    @{ Field = "ContractVersion = '1'"; Expected = '*contract version*' }
    @{ Field = "Requires = 'clock'"; Expected = '*Requires array*' }
    @{ Field = "Requires = @('clock', 'clock')"; Expected = '*repeated capability*' }
    @{ Field = "Required = @('clock')"; Expected = '*Unknown installer plugin field*' }
    @{ Field = "Id = 'two words'"; Expected = '*descriptor*' }
  ) {
    $bad = Join-Path $TestDrive 'Invalid.psd1'
    $properties = @("ContractVersion = 1", "Id = 'independent'", "Factory = 'New-IndependentParser'").Where({ ($_ -split ' = ')[0] -ne ($Field -split ' = ')[0] })
    $body = (@($properties) + $Field) -join '; '
    Set-Content -LiteralPath $bad -Value "@{ RootModule='Missing.psm1'; ModuleVersion='1.0'; PrivateData=@{ DumplingsInstallerPlugin=@{ $body } } }"
    { Import-InstallerFamilyPlugin -Path $bad } | Should -Throw $Expected
    { New-InstallerFamilyPluginDefinition -Path $bad } | Should -Throw $Expected
  }
}
