#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-WinGetGitHubRepositoryDefinition
$Definition.Remove('Id')
$Definition
