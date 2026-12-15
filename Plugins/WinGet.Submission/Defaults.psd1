# SPDX-License-Identifier: Apache-2.0
@{
  OriginRepoOwner                           = ''
  BlockingPullRequestUsers                  = $null
  PendingPackageFallback                    = $false
  PendingPackageAction                      = 'UpdatePullRequest'
  PendingPackageTrustedUsers                = @()
  PendingPackageSearchLimit                 = 30
  ExistingPackageAction                     = 'NewPullRequest'
  ExistingPackageTrustedUsers               = @()
  ExistingPackageSearchLimit                = 30
  UseExactPublishedVersionAsReference       = $false
  AllowLowerVersionPendingPullRequestUpdate = $false
  MaxRollbackRemovalPullRequests            = 2
  LocalRepoFallbackToRemote                 = $true
}
