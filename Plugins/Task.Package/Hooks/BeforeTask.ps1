# SPDX-License-Identifier: Apache-2.0
param ([Parameter(Mandatory)][Collections.IDictionary]$Context)

if ($Context.Task.Config.StateFormat -eq 2 -and $Context.Task.Config.Ice -and
  (!$Context.Task.Config.Skip -or $Context.Preference.Force -or $Context.Preference.NoSkip)) {
  Invoke-DumplingsTaskIce -Context $Context.Task -RunId $Context.InvocationId
}
