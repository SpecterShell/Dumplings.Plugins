#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-WinGetRepositoryReadChainDefinition
$Definition.Remove('Id')
$Definition
