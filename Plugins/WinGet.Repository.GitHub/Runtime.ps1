#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$Definition = New-WinGetGitHubRepositoryDefinition
$Definition.Remove('Id')
$Definition
