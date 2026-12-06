# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Validation.Repository'
  Version           = '0.1.0'
  Description       = 'Classify WinGet manifest repository changes from local Git trees.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @()
  Modules           = @('Libraries/RepositoryChange.psm1')
}
