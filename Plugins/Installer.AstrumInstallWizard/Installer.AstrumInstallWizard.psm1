# SPDX-License-Identifier: Apache-2.0

. (Get-NativeInstallerFamilyInitializerPath) -ManifestPath (Join-Path $PSScriptRoot 'Installer.AstrumInstallWizard.psd1')
Export-ModuleMember -Function New-NativeInstallerFamilyPlugin
