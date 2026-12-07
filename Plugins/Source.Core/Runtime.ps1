#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

@{
  Provides = @('source.core')
  Apply    = {
    param($Context, $Config)
    $Context.On('task-loop:planned', {
        param($LoopContext)
        $Bindings = [hashtable]::Synchronized(@{})
        $Plan = $LoopContext['Plan']
        $Registry = $LoopContext['Registry']
        if ($null -ne $Plan -and $null -ne $Registry) {
          foreach ($TaskName in $Plan.TaskNames) {
            $TaskConfig = $Plan.Tasks[$TaskName].Config
            if ($TaskConfig -and $TaskConfig.Contains('Source')) {
              $Bindings[$TaskName] = Resolve-DumplingsTaskSource -Registry $Registry -TaskName $TaskName -Source $TaskConfig.Source
            }
          }
        }
        if ($LoopContext.Contains('Storage') -and $LoopContext['Storage'] -is [Collections.IDictionary]) {
          $LoopContext['Storage']['__DumplingsSourceBindings'] = $Bindings
        }
      })

    $Context.On('task:before', {
        param($TaskContext)
        $Binding = $null
        $TaskName = $TaskContext['TaskName']
        $Storage = $TaskContext['Storage']
        if ($Storage -is [Collections.IDictionary] -and $Storage.Contains('__DumplingsSourceBindings')) {
          $Bindings = $Storage['__DumplingsSourceBindings']
          if ($Bindings -is [Collections.IDictionary] -and $Bindings.Contains($TaskName)) {
            $Binding = $Bindings[$TaskName]
          }
        }
        if ($null -eq $Binding -and $TaskContext.Contains('Task') -and $null -ne $TaskContext['Task']) {
          $TaskObj = $TaskContext['Task']
          $TaskCfg = if ($TaskObj -is [Collections.IDictionary]) { $TaskObj['Config'] } elseif ($TaskObj.PSObject.Properties['Config']) { $TaskObj.Config } else { $null }
          if ($TaskCfg -is [Collections.IDictionary] -and $TaskCfg.Contains('Source') -and $null -ne $TaskContext['Registry']) {
            $Binding = Resolve-DumplingsTaskSource -Registry $TaskContext['Registry'] -TaskName $TaskName -Source $TaskCfg['Source']
          }
        }
        $TaskContext['SourceBinding'] = $Binding
        $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
        if ($Session -is [Collections.IDictionary]) {
          if ($null -ne $Binding) { $Session['SourceBinding'] = $Binding }
          else { $Session.Remove('SourceBinding') }
        }
      })

    $ClearBinding = {
      param($TaskContext)
      $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
      if ($Session -is [Collections.IDictionary]) { $Session.Remove('SourceBinding') }
    }
    $Context.On('task:after', $ClearBinding)
    $Context.On('task:completed', $ClearBinding)

      $Context.On('runner:stopping', {
          param($StopContext)
          $Storage = $StopContext['Storage']
          if ($Storage -is [Collections.IDictionary] -and $Storage.Contains('__DumplingsSourceBindings')) {
            $Storage.Remove('__DumplingsSourceBindings')
          }
        })

      $Context.Provide('source.core', [pscustomobject]@{ Id = $Context.Id })
    }
  }
