# SPDX-License-Identifier: Apache-2.0
@{
  MaximumRetryDelaySeconds      = 60
  MaximumTotalRetryDelaySeconds = 120
  LeaseDurationSeconds          = 180
  DefaultPollIntervalMs         = 100
  Policies                      = @{
    'github.global'   = @{
      MinimumIntervalSeconds = 0
      SpacingMode            = 'StartToStart'
    }
    'github.core'     = @{}
    'github.graphql'  = @{}
    'github.search'      = @{
      MaxRequestsPerWindow = 28
      WindowSeconds        = 60
    }
    'github.code_search' = @{
      MaxRequestsPerWindow = 9
      WindowSeconds        = 60
    }
    'github.mutation' = @{
      MaxConcurrency                = 1
      MinimumIntervalSeconds        = 1.5
      SpacingMode                   = 'CompletionToStart'
      MaximumRetryDelaySeconds      = 360
      MaximumTotalRetryDelaySeconds = 360
    }
    'github.read'     = @{
      MaxConcurrency                = 3
      MaximumRetryDelaySeconds      = 60
      MaximumTotalRetryDelaySeconds = 120
    }
  }
}
