#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$PluginRoot = $PSScriptRoot
@{
  Apply = {
    param($Context, $Config)
    $OwnerRoot = $PluginRoot
    $Context.On('providers:register', {
        param($EventContext)
        $Registry = $EventContext['Registry']
        $Scope = $EventContext['Scope']
        if ($null -eq $Registry -or $null -eq $Scope) {
          throw 'The gitee-release startup hook requires a provider registry and resource scope.'
        }

        $Source = Import-PowerShellDataFile -LiteralPath (Join-Path $OwnerRoot 'Assets/Data/Source.psd1') -ErrorAction Stop
        if ($Source.ContractVersion -ne 1) { throw "Unsupported source plugin contract: $($Source.ContractVersion)" }

        $Requirements = $Source.Requires
        $CredentialProviderId = $EventContext['CredentialProviderId']
        if (-not [string]::IsNullOrEmpty($CredentialProviderId)) {
          # Let Core preflight resolve the instance supplied by the trusted composer.
          $Requirements['credential.token'] = $CredentialProviderId
        } else {
          $CredentialPath = Join-Path (Split-Path -Parent $OwnerRoot) 'Credentials.Token/Credentials.Token.psm1'
          $CredentialModule = Import-Module -Name $CredentialPath -Scope Local -PassThru -ErrorAction Stop
          # Adapt the existing runner secret only at the composition boundary. An
          # unavailable token must not fail startup for unrelated source providers.
          $Secrets = Get-Variable -Name DumplingsSecret -Scope Global -ValueOnly -ErrorAction Ignore
          $Value = if ($Secrets -is [Collections.IDictionary]) { $Secrets['GiteeToken'] }
          $Token = if ($Value -is [string] -and $Value.Length -and $Value -notmatch '[\s\p{Cc}]') {
            [Net.NetworkCredential]::new('', $Value).SecurePassword
          }
          $Credential = & $CredentialModule.ExportedCommands['New-DumplingsTokenCredential'] -Token $Token
          $Scope.Own($Credential)
          $Registry.Register('credential.token', $Requirements['credential.token'], $Credential)
        }

        $HttpClient = $EventContext['HttpClient']
        if ($null -eq $HttpClient) {
          # Do not follow a redirect from the authenticated API or share a cookie session between tasks.
          $Handler = [Net.Http.HttpClientHandler]::new()
          $Handler.AllowAutoRedirect = $false
          $Handler.UseCookies = $false
          $HttpClient = [Net.Http.HttpClient]::new($Handler)
          $HttpClient.MaxResponseContentBufferSize = 1MB
        }
        $Scope.Own($HttpClient)
        $Registry.Register('http', $Source.Requires['http'], $HttpClient)
        Register-DumplingsSourceProvider -Registry $Registry -Id $Source.Provider -Requires $Requirements `
          -ScriptPath (Join-Path $OwnerRoot $Source.Reader) -ValidateOptionsPath (Join-Path $OwnerRoot $Source.Validator)
      }.GetNewClosure())
  }.GetNewClosure()
}
