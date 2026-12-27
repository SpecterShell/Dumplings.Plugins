# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Data.ProtocolBuffers'
  Version           = '0.1.0'
  Description       = 'Decode Protocol Buffers wire data.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @()
  Modules           = @('Libraries/Data/ProtocolBuffers.psm1')
  Exports           = @('ConvertFrom-ProtoBuf')
}
