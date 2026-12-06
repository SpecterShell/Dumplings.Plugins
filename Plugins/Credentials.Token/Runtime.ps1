#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

# The store loader supplies identity and defaults for this service definition.
$Definition = New-DumplingsTokenCredentialDefinition
$Definition.Remove('Id')
$Definition
