# SPDX-License-Identifier: Apache-2.0
param ([Parameter(Mandatory)][Collections.IDictionary]$Context)

# Observe cached installers even when discovery or submission failed.
if ($Context.Task -and $Context.Task.PSObject.Properties['InstallerSignatureRecords']) {
  try { Register-PackageTaskCachedInstallerSignature -Task $Context.Task -ErrorAction Stop }
  catch { Write-Warning "Failed to observe cached installer signatures ($($_.Exception.GetType().Name))." }
}
