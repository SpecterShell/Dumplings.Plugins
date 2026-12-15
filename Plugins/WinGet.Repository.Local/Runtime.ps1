#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$Definition = New-WinGetLocalRepositoryDefinition
$Definition.Remove('Id')
$Definition
