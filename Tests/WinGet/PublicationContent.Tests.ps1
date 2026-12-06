# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

Describe 'Publication content identities' -Tag Unit, Offline {
  BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force
  }
  It 'ignores locale map insertion order without ignoring content' {
    $First = @{ Version = 'version'; Installer = 'installer'; Locale = [ordered]@{ 'en-US' = 'English'; 'zh-CN' = 'Chinese' } }
    $Second = @{ Locale = [ordered]@{ 'zh-CN' = 'Chinese'; 'en-US' = 'English' }; Installer = 'installer'; Version = 'version' }
    Get-WinGetPublicationContentHash $First | Should -BeExactly (Get-WinGetPublicationContentHash $Second)
    $Second.Locale['en-US'] = 'different'
    Get-WinGetPublicationContentHash $First | Should -Not -BeExactly (Get-WinGetPublicationContentHash $Second)
  }
  It 'includes names and part lengths in the content identity' {
    $First = @{ Version = 'ab'; Installer = 'c'; Locale = @{} }
    $Second = @{ Version = 'a'; Installer = 'bc'; Locale = @{} }
    Get-WinGetPublicationContentHash $First | Should -Not -BeExactly (Get-WinGetPublicationContentHash $Second)
  }
}
