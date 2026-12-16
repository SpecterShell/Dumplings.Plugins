#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

# Task settings and borrowed services are read by the factory after graph validation.
@{
  Requires = @{
    publish         = @{ Capability = 'winget.manifest.publication'; Multiple = $true; Optional = $true }
    recoveryPublish = @{ Capability = 'winget.manifest.publication'; Multiple = $true; Optional = $true }
  }
  Apply    = {
    param ($Context, $Config)
    $Context.On('task:before', {
      param ($EventContext)
      $Task = $EventContext.Task
      if ($null -eq $Task -or $Task.Type -cne 'PackageTask') { return }
      $TaskConfig = $Task.Config
      $Pref = $EventContext.Preference
      $Eligible = (-not $TaskConfig['Skip'] -or $Pref['Force'] -or $Pref['NoSkip'])
      if ($TaskConfig['StateFormat'] -eq 2 -and $Eligible -and
        -not [string]::IsNullOrWhiteSpace([string]$Task.ScriptPath) -and
        $Pref['EnableSubmit'] -and $Pref['EnableWrite'] -and -not $Pref['Dry']) {
        $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
        if ($PubProvider -and $PubProvider.Contains('ResumePublicationPlan')) {
          & $PubProvider['ResumePublicationPlan'] $Task
        }
      }
      if ($TaskConfig['StateFormat'] -eq 2 -and $TaskConfig['Ice'] -and $Eligible) {
        Invoke-DumplingsTaskIce -Context $Task -RunId $EventContext.InvocationId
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
