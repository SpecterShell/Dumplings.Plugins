#Requires -Version 7.6

& {
  Use-InstallerRuntimeLoadLock {
    Import-Module -Name powershell-yaml -RequiredVersion 0.4.12 -Global -ErrorAction Stop
  }
}
