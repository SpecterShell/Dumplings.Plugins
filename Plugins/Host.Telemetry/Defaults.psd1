# SPDX-License-Identifier: Apache-2.0
@{
  Enabled                    = $false
  SampleIntervalMs           = 5000
  MaxSamples                 = 2000
  WriteSamples               = $true
  OutputFileName             = 'performance.json'
  SamplesFileName            = 'telemetry-samples.jsonl'
  ConsoleHeartbeat           = $false
  ConsoleHeartbeatIntervalMs = 60000
  MemoryWarningPercent         = 80
  TopSlowTasksCount            = 20
  SlowTaskHeartbeatThresholdMs = 30000
  SlowTaskHeartbeatIntervalMs  = 30000
  TelegramHeartbeat            = $false
  TelegramHeartbeatIntervalMs  = 60000
  TelegramHighMemoryIntervalMs = 30000
  TelegramRequestTimeoutMs     = 10000
  TelegramShutdownTimeoutMs    = 5000
}
