# SPDX-License-Identifier: Apache-2.0
param (
  [string]$ManifestPath,
  [object]$Descriptor,
  [Collections.IDictionary]$Requires = @{},
  [string[]]$Provides = @()
)

# Adapt a family manifest to the Cordis installer.pipeline service contract.
New-InstallerPipelinePluginDefinition -ManifestPath $ManifestPath -Descriptor $Descriptor -Requires $Requires -Provides $Provides
