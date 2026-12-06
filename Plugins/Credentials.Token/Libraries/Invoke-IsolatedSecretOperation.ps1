# SPDX-License-Identifier: Apache-2.0

function Invoke-IsolatedSecretOperation {
  param ([scriptblock]$Operation, [object[]]$Arguments, [powershell]$Session)

  # Running the original scriptblock would retain its module/session binding.
  # Recreate trusted code in a private runspace so its error history cannot leak.
  $OwnsSession = $null -eq $Session
  if ($OwnsSession) { $Session = [powershell]::Create() }
  try {
    $null = $Session.AddScript({
        param ($Code, $Arguments)
        $ErrorActionPreference = 'Stop'
        try {
          $Result = & ([scriptblock]::Create($Code)) @Arguments
          $Result
        } catch {
          # The caller treats missing output as failure. Do not forward any streams.
          return
        } finally {
          # This is the private runspace's history, not the calling runspace's.
          $global:Error.Clear()
        }
      }.ToString(), $true).AddArgument($Operation.ToString()).AddArgument($Arguments)
    $Output = $Session.Invoke()
    if (!$Session.Streams.Error.Count) { $Output }
  } finally {
    if ($OwnsSession) { $Session.Dispose() }
    else {
      $Session.Commands.Clear()
      $Session.Streams.ClearStreams()
    }
  }
}
