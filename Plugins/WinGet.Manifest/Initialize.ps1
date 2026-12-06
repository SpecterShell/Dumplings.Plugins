#Requires -Version 7.4

& {
  Use-InstallerRuntimeLoadLock {
    Import-Module -Name powershell-yaml -RequiredVersion 0.4.12 -Global -ErrorAction Stop
  }
}
