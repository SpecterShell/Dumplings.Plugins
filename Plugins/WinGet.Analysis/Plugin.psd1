# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Analysis'
  Version           = '0.1.0'
  Description       = 'Analyze installer files and project WinGet manifest suggestions.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @('Content.Text', 'Data.Object', 'Data.Versioning', 'Installer.Toolkit', 'WinGet.Manifest')
  Modules           = @('Libraries/WinGet/WinGetArpPipeline.psm1', 'Libraries/Infrastructure/InstallerAnalyzer.psm1', 'Libraries/WinGet/WinGetAnalysis.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
