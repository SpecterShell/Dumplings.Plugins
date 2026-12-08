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
          throw 'The electron-builder startup hook requires a provider registry and resource scope.'
        }

        $Source = Import-PowerShellDataFile -LiteralPath (Join-Path $OwnerRoot 'Assets/Data/Source.psd1') -ErrorAction Stop
        if ($Source.ContractVersion -ne 1) { throw "Unsupported source plugin contract: $($Source.ContractVersion)" }

        # Standalone hosts can supply a client; either way the runner scope owns it.
        $HttpClient = $EventContext['HttpClient']
        if ($null -eq $HttpClient) {
          $HttpClient = [Net.Http.HttpClient]::new()
          $HttpClient.MaxResponseContentBufferSize = 1MB
        }
        $Scope.Own($HttpClient)
        $Registry.Register('http', $Source.Requires['http'], $HttpClient)
        Register-DumplingsSourceProvider -Registry $Registry -Id $Source.Provider -Requires $Source.Requires `
          -ScriptPath (Join-Path $OwnerRoot $Source.Reader) -ValidateOptionsPath (Join-Path $OwnerRoot $Source.Validator)
      }.GetNewClosure())
  }.GetNewClosure()
}
