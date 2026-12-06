#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

# Task settings and borrowed services are read by the factory after graph validation.
@{
  Requires = @{ publish = @{ Capability = 'winget.manifest.publication'; Multiple = $true; Optional = $true } }
}
