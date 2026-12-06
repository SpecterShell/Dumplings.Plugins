# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Data.YamlSchema'
  Version           = '0.1.0'
  Description       = 'Expand schemas and validate YAML-shaped objects.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Data.Conversion')
  Modules           = @('Libraries/Data/YamlSchema.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
