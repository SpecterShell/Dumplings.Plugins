# Migrated InstallerParsers tests

The files transferred into `Tests/AdvancedInstaller`, `Tests/Inno`, `Tests/NSIS`, `Tests/QtInstallerFramework` and `Tests/SetupFactory`, including their fixtures and recipes, retain the licenses and attribution from Dumplings.InstallerParsers. The move does not apply the destination repository's Apache-2.0 default to those files.

An explicit file license or attribution takes precedence. The GPL-3.0-or-later test headers and the MIT fixture recipe and helper headers are retained. Transferred files without separate terms retain the original repository's [GPL v3 terms](../Licenses/Installers/LICENSE). The Advanced Installer parser's [GPL v2 terms](../Plugins/Installer.AdvancedInstaller.InProcess/LICENSE.GPL2) still apply to that parser. See the [parser third-party notices](../Licenses/Installers/THIRD-PARTY-NOTICES.md) for the separately licensed components the tests exercise.

`Tests/Infrastructure/IndependentInstallerCommand.Invocation.Tests.ps1` and `Tests/Support/InstallerParserTestPaths.ps1` retain their MIT headers. `Tests/Support/InnoTestSetup.ps1` and `Tests/Support/NSISTestSetup.ps1` were transferred without separate license headers and retain the original repository's GPL terms.
