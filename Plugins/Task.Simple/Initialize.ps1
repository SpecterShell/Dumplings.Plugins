# SPDX-License-Identifier: Apache-2.0
if (Get-Command -Name Register-DumplingsTaskProvider -ListImported -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name SimpleTask -IfActive -Create { param($properties) New-DumplingsSimpleTaskContext -Properties $properties }
}
