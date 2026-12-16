#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

# Task settings and borrowed services are read by the factory after graph validation.
@{
  Requires = @{ publish = @{ Capability = 'winget.manifest.publication'; Multiple = $true; Optional = $true } }
  Apply    = {
    param ($Context, $Config)
    $Context.On('task:before', {
      param ($EventContext)
      $TaskConfig = $EventContext.Task.Config
      $Pref = $EventContext.Preference
      if ($TaskConfig['StateFormat'] -eq 2 -and $TaskConfig['Ice'] -and
        (!$TaskConfig['Skip'] -or $Pref['Force'] -or $Pref['NoSkip'])) {
        Invoke-DumplingsTaskIce -Context $EventContext.Task -RunId $EventContext.InvocationId
      }
    })
    $Context.On('task:after', {
      param ($EventContext)
      # Observe cached installers even when discovery or submission failed.
      if ($EventContext.Task -and $EventContext.Task.PSObject.Properties['InstallerSignatureRecords']) {
        try { Register-PackageTaskCachedInstallerSignature -Task $EventContext.Task -ErrorAction Stop }
        catch { Write-Warning "Failed to observe cached installer signatures ($($_.Exception.GetType().Name))." }
      }
    })
  }
}
