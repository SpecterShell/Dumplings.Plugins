# Loads the focused filesystem, data, and web modules required by direct-module tests.
$PackageModuleRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
Import-Module (Join-Path $PackageModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\FileSystem.psm1') -Force
Import-Module (Join-Path $PackageModuleRoot 'Plugins\Content.Text\Libraries\Data\Text.psm1') -Force
Import-Module (Join-Path $PackageModuleRoot 'Plugins\Content.Format\Libraries\Data\Format.psm1') -Force
Import-Module (Join-Path $PackageModuleRoot 'Plugins\Content.Html\Libraries\Data\HTML.psm1') -Force
Import-Module (Join-Path $PackageModuleRoot 'Plugins\Data.Conversion\Data.Conversion.psm1') -Force
Import-Module (Join-Path $PackageModuleRoot 'Plugins\Data.Object\Libraries\Data\Object.psm1') -Force
if (-not (Get-Module -Name Web)) {
  Import-Module (Join-Path $PackageModuleRoot 'Plugins\Network.Web\Libraries\Networking\Web.psm1') -Global -ErrorAction Stop
}
