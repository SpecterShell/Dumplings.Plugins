# SPDX-License-Identifier: Apache-2.0

. (Get-NativeInstallerFamilyInitializerPath) -ManifestPath (Join-Path $PSScriptRoot 'Installer.WinRarSfx.psd1')
Export-ModuleMember -Function New-NativeInstallerFamilyPlugin
