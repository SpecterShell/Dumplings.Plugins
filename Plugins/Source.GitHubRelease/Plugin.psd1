# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.GitHubRelease'
  Version           = '0.1.0'
  Description       = 'Reads the latest GitHub release and supplies standalone release services.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Source.Core', 'Credentials.Token', 'Network.GitHub')
  Modules           = @('Source.GitHubRelease.psm1')
  Exports           = @('New-GitHubReleaseHttpDefinition', 'New-GitHubReleaseServiceDefinition')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
