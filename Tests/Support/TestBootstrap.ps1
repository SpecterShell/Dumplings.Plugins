# SPDX-License-Identifier: MIT

# Discovery-time helpers are loaded here. Suite-owned BeforeAll blocks repeat the same initialization
# because Pester 6 intentionally separates discovery and execution scopes.
. (Join-Path $PSScriptRoot 'TestFixture.ps1')
$DumplingsTestLayout = Get-DumplingsTestLayout
$Script:DumplingsTestRoot = $DumplingsTestLayout.TestRoot
$Script:DumplingsModuleRoot = $DumplingsTestLayout.ModuleRoot
$Script:DumplingsPluginRoot = $DumplingsTestLayout.PluginRoot
$Script:DumplingsRepositoryRoot = $DumplingsTestLayout.RepositoryRoot
