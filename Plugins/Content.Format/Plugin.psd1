# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Content.Format'
  Version           = '0.1.0'
  Description       = 'Format text and release notes.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Content.Text')
  Modules           = @('Libraries/Data/Format.psm1')
}
