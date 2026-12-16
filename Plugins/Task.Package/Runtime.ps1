#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

# Task settings and borrowed services are read by the factory after graph validation.
@{
  Requires = @{
    publish = @{ Capability = 'winget.manifest.publication'; Multiple = $true; Optional = $true }
  }
  Apply    = {
    param ($Context, $Config)
    $Context.On('task:before', {
      param ($EventContext)
      $Task = $EventContext.Task
      if ($null -eq $Task) { return }
      $ReadField = {
        param ($Obj, [string]$Key)
        if ($null -eq $Obj) { return $null }
        if ($Obj -is [Collections.IDictionary]) {
          if (([Collections.IDictionary]$Obj).Contains($Key)) { return $Obj[$Key] }
          return $null
        }
        $Prop = $Obj.PSObject.Properties[$Key]
        if ($Prop) { return $Prop.Value }
        return $null
      }
      if ([string](& $ReadField $Task 'Type') -cne 'PackageTask') { return }
      $TaskConfig = & $ReadField $Task 'Config'
      $Pref = $EventContext.Preference
      $SkipFlag = $TaskConfig -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskConfig).Contains('Skip') -and [bool]$TaskConfig['Skip']
      $ForceFlag = $Pref -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pref).Contains('Force') -and [bool]$Pref['Force']
      $NoSkipFlag = $Pref -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pref).Contains('NoSkip') -and [bool]$Pref['NoSkip']
      $Eligible = (-not $SkipFlag -or $ForceFlag -or $NoSkipFlag)
      $HasScriptText = -not [string]::IsNullOrWhiteSpace([string](& $ReadField $Task 'ScriptText'))
      $HasScriptPath = -not [string]::IsNullOrWhiteSpace([string](& $ReadField $Task 'ScriptPath'))
      $HasTaskPath = -not [string]::IsNullOrWhiteSpace([string](& $ReadField $Task 'Path'))
      $HasDiskState = (-not $HasScriptText) -and ($HasScriptPath -or $HasTaskPath)
      $EnableSubmit = $Pref -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pref).Contains('EnableSubmit') -and [bool]$Pref['EnableSubmit']
      $EnableWrite = $Pref -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pref).Contains('EnableWrite') -and [bool]$Pref['EnableWrite']
      $IsDry = $Pref -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pref).Contains('Dry') -and [bool]$Pref['Dry']
      if ($Eligible -and $HasDiskState -and $EnableSubmit -and $EnableWrite -and -not $IsDry) {
        $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
        if ($PubProvider -and ([Collections.IDictionary]$PubProvider).Contains('ResumePublicationPlan')) {
          & $PubProvider['ResumePublicationPlan'] $Task
        }
      }
      $IceEnabled = $TaskConfig -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskConfig).Contains('Ice') -and [bool]$TaskConfig['Ice']
      if ($IceEnabled -and $Eligible -and $HasDiskState) {
        Invoke-DumplingsTaskIce -Context $Task -RunId $EventContext.InvocationId
      }
    })
    $Context.On('task:after', {
      param ($EventContext)
      # Observe cached installers even when discovery or submission failed.
      $TaskObj = $EventContext.Task
      $HasSigRecords = $null -ne $TaskObj -and (
        ($TaskObj -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskObj).Contains('InstallerSignatureRecords')) -or
        $TaskObj.PSObject.Properties['InstallerSignatureRecords']
      )
      if ($HasSigRecords) {
        try { Register-PackageTaskCachedInstallerSignature -Task $TaskObj -ErrorAction Stop }
        catch { Write-Warning "Failed to observe cached installer signatures ($($_.Exception.GetType().Name))." }
      }
    })
  }
}
