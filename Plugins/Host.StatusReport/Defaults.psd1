# SPDX-License-Identifier: Apache-2.0
@{
  TaskStatusLogLimit       = 20
  TaskStatusTextLimit      = 500
  TaskStatusErrorLimit     = 1000
  TaskStatusMaxRecordBytes = 65536
  HistoryFullRuns          = 24
  HistoryCompactRuns       = 168
  HistoryMaxAgeDays        = 7
  HistoryMaxTotalBytes     = [int64]104857600
  OutputSubdirectory       = 'Status'
}
