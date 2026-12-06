# SPDX-License-Identifier: Apache-2.0

param ([Parameter(Mandatory)][Collections.IDictionary]$Options)

if ($Options.get_Count() -ne 1 -or $Options.get_Keys() -cnotcontains 'ProjectId') {
  throw "gitlab-release expects a single option named 'ProjectId'."
}
$Id = $Options['ProjectId']
if (($Id -isnot [int] -and $Id -isnot [long]) -or $Id -le 0) {
  throw 'gitlab-release ProjectId must be a positive YAML integer.'
}
