// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;

namespace Dumplings.Host
{
    public sealed class TelemetryTaskTiming
    {
        public string Task { get; set; } = string.Empty;
        public string Worker { get; set; } = string.Empty;
        public double ElapsedMs { get; set; }
        public string Outcome { get; set; } = string.Empty;
    }

    internal sealed class ActiveTaskState
    {
        public string Task;
        public string Worker;
        public long StartedTimestamp;
        public long LastHeartbeatMs;
    }

    public sealed class TelemetrySample
    {
        public string TimestampUtc { get; set; } = string.Empty;
        public long ElapsedMs { get; set; }
        public string Phase { get; set; } = "running";
        public long WorkingSetBytes { get; set; }
        public long PrivateMemoryBytes { get; set; }
        public long PeakWorkingSetBytes { get; set; }
        public long ManagedHeapBytes { get; set; }
        public long GcHeapSizeBytes { get; set; }
        public long GcFragmentedBytes { get; set; }
        public long GcMemoryLoadBytes { get; set; }
        public long TotalAvailableMemoryBytes { get; set; }
        public double SystemMemoryLoadPercent { get; set; }
        public long TotalAllocatedBytes { get; set; }
        public double ProcessCpuPercent { get; set; }
        public double TotalProcessorTimeMs { get; set; }
        public double UserProcessorTimeMs { get; set; }
        public double PrivilegedProcessorTimeMs { get; set; }
        public int Gen0Collections { get; set; }
        public int Gen1Collections { get; set; }
        public int Gen2Collections { get; set; }
        public int ThreadCount { get; set; }
        public int ThreadPoolThreadCount { get; set; }
        public long ThreadPoolPendingWorkItems { get; set; }
        public long ThreadPoolCompletedWorkItems { get; set; }
        public int HandleCount { get; set; }
        public int ChildProcessCount { get; set; }
        public long ChildWorkingSetBytes { get; set; }
        public long ChildPrivateMemoryBytes { get; set; }
        public string TopChildProcessName { get; set; } = string.Empty;
        public long TopChildWorkingSetBytes { get; set; }
        public long DiskAvailableFreeBytes { get; set; } = -1;
        public long DiskTotalBytes { get; set; }
        public int ActiveTaskCount { get; set; }
    }

    public sealed class TelemetrySnapshot
    {
        public string StartedUtc { get; set; } = string.Empty;
        public string StoppedUtc { get; set; } = string.Empty;
        public long ElapsedMs { get; set; }
        public int ProcessorCount { get; set; }
        public long TotalAvailableMemoryBytes { get; set; }
        public int SampleIntervalMs { get; set; }
        public int MaxSamples { get; set; }
        public int TotalSamples { get; set; }
        public int RetainedSamples { get; set; }
        public bool Truncated { get; set; }
        public int HighMemoryAlertCount { get; set; }
        public int SlowTaskHeartbeatCount { get; set; }
        public int TelegramUpdateCount { get; set; }
        public int TelegramErrorCount { get; set; }
        public string TelegramLastError { get; set; }
        public TelemetrySample Baseline { get; set; }
        public TelemetrySample Final { get; set; }
        public Dictionary<string, long> Peaks { get; set; }
        public Dictionary<string, double> PeakRates { get; set; }
        public Dictionary<string, int> GcDelta { get; set; }
        public Dictionary<string, double> CpuSummary { get; set; }
        public Dictionary<string, object> DiskSummary { get; set; }
        public TelemetryTaskTiming[] TopSlowTasks { get; set; }
        public TelemetryTaskTiming[] ActiveTasks { get; set; }
        public TelemetrySample[] Samples { get; set; }
    }

    public sealed class TelemetrySampler : IDisposable
    {
        private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);
        private static readonly double TickToMs = 1000.0 / Stopwatch.Frequency;
        private readonly object _sync = new object();
        private readonly int _sampleIntervalMs;
        private readonly int _maxSamples;
        private readonly bool _consoleHeartbeat;
        private readonly int _consoleHeartbeatIntervalMs;
        private readonly int _memoryWarningPercent;
        private readonly int _topSlowTasksCount;
        private readonly string _diskMonitorPath;
        private readonly int _slowTaskHeartbeatThresholdMs;
        private readonly int _slowTaskHeartbeatIntervalMs;
        private readonly int _telegramHeartbeatIntervalMs;
        private readonly int _telegramHighMemoryIntervalMs;
        private readonly int _currentPid = Environment.ProcessId;
        private readonly List<TelemetrySample> _samples;
        private readonly Dictionary<string, ActiveTaskState> _activeTasks = new Dictionary<string, ActiveTaskState>(StringComparer.Ordinal);
        private readonly List<TelemetryTaskTiming> _topSlowTasks = new List<TelemetryTaskTiming>();
        private readonly Stopwatch _stopwatch = new Stopwatch();
        private readonly DateTimeOffset _startedUtc;
        private readonly int _processorCount = Math.Max(1, Environment.ProcessorCount);
        private DateTimeOffset? _stoppedUtc;
        private Timer _timer;
        private StreamWriter _samplesWriter;
        private TelemetryTelegramSink _telegramSink;
        private string _telegramRunLabel = string.Empty;
        private string _telegramRunUrl = string.Empty;
        private string _phase = "init";
        private string _stopReason = string.Empty;
        private bool _disposed;
        private int _totalSamples;
        private bool _truncated;
        private int _highMemoryAlertCount;
        private int _slowTaskHeartbeatCount;
        private int _totalTaskCount;
        private System.Collections.ICollection _taskPlanCollection;
        private int _completedTaskCount;
        private int _failedTaskCount;
        private long _lastTaskCompletedTimestamp;
        private TelemetrySample _baseline;
        private TelemetrySample _final;
        private long _lastCpuWallMs;
        private double _lastTotalProcMs;
        private bool _hasCpuPrev;
        private long _lastHeartbeatMs;
        private long _lastHighMemAlertMs = -10000;
        private long _lastTelegramEmitMs = long.MinValue;
        private long _peakWorkingSet;
        private long _peakPrivateMemory;
        private long _peakProcessWorkingSet;
        private long _peakManagedHeap;
        private long _peakGcHeapSize;
        private long _peakGcMemoryLoad;
        private long _peakThreadCount;
        private long _peakThreadPoolThreads;
        private long _peakThreadPoolPending;
        private long _peakHandleCount;
        private long _peakChildProcessCount;
        private long _peakChildWorkingSet;
        private long _peakChildPrivateMemory;
        private long _minDiskAvailableFreeBytes = -1;
        private long _diskTotalBytes;
        private double _peakProcessCpuPercent;
        private double _peakSystemMemoryLoadPercent;
        private long _totalAvailableMemoryBytes;

        public TelemetrySampler(
            int sampleIntervalMs = 5000,
            int maxSamples = 2000,
            bool consoleHeartbeat = false,
            int consoleHeartbeatIntervalMs = 60000,
            int memoryWarningPercent = 80,
            int topSlowTasksCount = 20,
            string diskMonitorPath = null,
            int slowTaskHeartbeatThresholdMs = 30000,
            int slowTaskHeartbeatIntervalMs = 30000,
            int telegramHeartbeatIntervalMs = 60000,
            int telegramHighMemoryIntervalMs = 30000)
        {
            if (sampleIntervalMs < 100 || sampleIntervalMs > 300000)
            {
                throw new ArgumentOutOfRangeException(nameof(sampleIntervalMs));
            }
            if (maxSamples < 10 || maxSamples > 100000)
            {
                throw new ArgumentOutOfRangeException(nameof(maxSamples));
            }
            if (consoleHeartbeatIntervalMs < 1000 || consoleHeartbeatIntervalMs > 3600000)
            {
                throw new ArgumentOutOfRangeException(nameof(consoleHeartbeatIntervalMs));
            }
            if (memoryWarningPercent < 1 || memoryWarningPercent > 100)
            {
                throw new ArgumentOutOfRangeException(nameof(memoryWarningPercent));
            }
            if (topSlowTasksCount < 0 || topSlowTasksCount > 200)
            {
                throw new ArgumentOutOfRangeException(nameof(topSlowTasksCount));
            }
            if (slowTaskHeartbeatThresholdMs < 0 || slowTaskHeartbeatThresholdMs > 3600000)
            {
                throw new ArgumentOutOfRangeException(nameof(slowTaskHeartbeatThresholdMs));
            }
            if (slowTaskHeartbeatIntervalMs < 100 || slowTaskHeartbeatIntervalMs > 3600000)
            {
                throw new ArgumentOutOfRangeException(nameof(slowTaskHeartbeatIntervalMs));
            }
            if (telegramHeartbeatIntervalMs < 1000 || telegramHeartbeatIntervalMs > 3600000)
            {
                throw new ArgumentOutOfRangeException(nameof(telegramHeartbeatIntervalMs));
            }
            if (telegramHighMemoryIntervalMs < 1000 || telegramHighMemoryIntervalMs > 3600000)
            {
                throw new ArgumentOutOfRangeException(nameof(telegramHighMemoryIntervalMs));
            }

            _sampleIntervalMs = sampleIntervalMs;
            _maxSamples = maxSamples;
            _consoleHeartbeat = consoleHeartbeat;
            _consoleHeartbeatIntervalMs = consoleHeartbeatIntervalMs;
            _memoryWarningPercent = memoryWarningPercent;
            _topSlowTasksCount = topSlowTasksCount;
            _diskMonitorPath = string.IsNullOrWhiteSpace(diskMonitorPath) ? Path.GetTempPath() : diskMonitorPath.Trim();
            _slowTaskHeartbeatThresholdMs = slowTaskHeartbeatThresholdMs;
            _slowTaskHeartbeatIntervalMs = slowTaskHeartbeatIntervalMs;
            _telegramHeartbeatIntervalMs = telegramHeartbeatIntervalMs;
            _telegramHighMemoryIntervalMs = telegramHighMemoryIntervalMs;
            _samples = new List<TelemetrySample>(Math.Min(maxSamples, 256));
            _startedUtc = DateTimeOffset.UtcNow;
            _stopwatch.Start();
        }

        public void AttachTelegramSink(TelemetryTelegramSink sink, string runLabel = null, string runUrl = null)
        {
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }
                _telegramSink = sink;
                _telegramRunLabel = runLabel ?? string.Empty;
                _telegramRunUrl = runUrl ?? string.Empty;
            }
        }

        public void SetTotalTaskCount(int totalTasks)
        {
            if (totalTasks < 0) totalTasks = 0;
            lock (_sync)
            {
                _totalTaskCount = totalTasks;
            }
        }

        public void SetTaskPlanCollection(System.Collections.ICollection taskPlanCollection)
        {
            lock (_sync)
            {
                _taskPlanCollection = taskPlanCollection;
            }
        }

        public void SetStopReason(string stopReason)
        {
            lock (_sync)
            {
                _stopReason = string.IsNullOrWhiteSpace(stopReason) ? string.Empty : stopReason.Trim();
            }
        }

        public string FormatTelegramSummary(TelemetrySample sample = null, bool isFinal = false)
        {
            lock (_sync)
            {
                var target = sample ?? _final;
                if (target == null)
                {
                    return string.Empty;
                }

                bool isHighMem = target.TotalAvailableMemoryBytes > 0 && target.SystemMemoryLoadPercent >= _memoryWarningPercent;
                return FormatTelegramSummaryLocked(target, isFinal, isHighMem);
            }
        }

        public void EmitTelegramUpdateNow()
        {
            TelemetryTelegramSink sink;
            string html = null;
            lock (_sync)
            {
                if (_disposed || _telegramSink == null)
                {
                    return;
                }

                sink = _telegramSink;
                TelemetrySample target = _final ?? CaptureSampleLocked(_phase, emitConsoleHeartbeat: false, emitTelegramHeartbeat: false, out _);
                if (target == null)
                {
                    return;
                }

                bool isHighMem = target.TotalAvailableMemoryBytes > 0 && target.SystemMemoryLoadPercent >= _memoryWarningPercent;
                _lastTelegramEmitMs = target.ElapsedMs;
                html = FormatTelegramSummaryLocked(target, isFinal: false, isHighMem: isHighMem);
            }

            if (!string.IsNullOrEmpty(html))
            {
                sink.Submit(html);
            }
        }

        private string FormatTelegramSummaryLocked(TelemetrySample sample, bool isFinal, bool isHighMem)
        {
            long? lastDoneAgeSec = null;
            if (_lastTaskCompletedTimestamp > 0)
            {
                double deltaMs = Math.Max(0.0, (Stopwatch.GetTimestamp() - _lastTaskCompletedTimestamp) * TickToMs);
                lastDoneAgeSec = (long)(deltaMs / 1000.0);
            }

            TelemetryTaskTiming[] active = isFinal ? Array.Empty<TelemetryTaskTiming>() : CaptureActiveTasksLocked(maxCount: 3);
            int effectiveTotalTasks = _totalTaskCount;
            if (_taskPlanCollection != null)
            {
                try { effectiveTotalTasks = Math.Max(effectiveTotalTasks, _taskPlanCollection.Count); } catch { }
            }
            if (effectiveTotalTasks > 0)
            {
                effectiveTotalTasks = Math.Max(effectiveTotalTasks, _completedTaskCount + _activeTasks.Count);
            }
            return TelemetryTelegramSink.FormatTelemetryHtml(
                sample: sample,
                runLabel: _telegramRunLabel,
                runUrl: _telegramRunUrl,
                isFinal: isFinal,
                isHighMem: isHighMem,
                stopReason: _stopReason,
                totalTasks: effectiveTotalTasks,
                completedTasks: _completedTaskCount,
                failedTasks: _failedTaskCount,
                lastDoneAgeSeconds: lastDoneAgeSec,
                peakMemLoadPercent: _peakSystemMemoryLoadPercent,
                peakCpuPercent: _peakProcessCpuPercent,
                peakChildCount: _peakChildProcessCount,
                peakChildWorkingSetBytes: _peakChildWorkingSet,
                minDiskFreeBytes: _minDiskAvailableFreeBytes,
                highMemoryAlertCount: _highMemoryAlertCount,
                activeTasks: active);
        }

        public void Start(string samplesFilePath = null)
        {
            lock (_sync)
            {
                if (_disposed || _timer != null)
                {
                    return;
                }

                if (!string.IsNullOrWhiteSpace(samplesFilePath))
                {
                    OpenSamplesWriterLocked(samplesFilePath);
                }

                _timer = new Timer(OnTimerTick, null, _sampleIntervalMs, _sampleIntervalMs);
            }
        }

        public void SetPhase(string phase)
        {
            if (string.IsNullOrWhiteSpace(phase))
            {
                return;
            }

            lock (_sync)
            {
                _phase = phase.Trim();
            }
        }

        public Action<string, string, long> CreateStartCallback()
        {
            return (taskName, workerName, startedTimestamp) => RecordTaskStart(taskName, workerName, startedTimestamp);
        }

        public Action<string, string, string, long> CreateCompleteCallback()
        {
            return (taskName, workerName, outcome, startedTimestamp) => RecordTaskComplete(taskName, outcome, startedTimestamp);
        }

        public void RecordTaskStart(string taskName, long startedTimestamp = 0)
        {
            RecordTaskStart(taskName, null, startedTimestamp);
        }

        public void RecordTaskStart(string taskName, string workerName, long startedTimestamp = 0)
        {
            if (string.IsNullOrWhiteSpace(taskName))
            {
                return;
            }

            var ts = startedTimestamp > 0 ? startedTimestamp : Stopwatch.GetTimestamp();
            var worker = string.IsNullOrWhiteSpace(workerName) ? "DumplingsWok" : workerName.Trim();
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }

                _activeTasks[taskName] = new ActiveTaskState
                {
                    Task = taskName,
                    Worker = worker,
                    StartedTimestamp = ts,
                    LastHeartbeatMs = -1
                };
            }
        }

        public void RecordTaskComplete(string taskName, string outcome = null, long startedTimestamp = 0)
        {
            if (string.IsNullOrWhiteSpace(taskName))
            {
                return;
            }

            var now = Stopwatch.GetTimestamp();
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }

                long startTs = startedTimestamp;
                string worker = string.Empty;
                if (_activeTasks.TryGetValue(taskName, out ActiveTaskState state))
                {
                    _activeTasks.Remove(taskName);
                    worker = state.Worker ?? string.Empty;
                    if (startTs <= 0)
                    {
                        startTs = state.StartedTimestamp;
                    }
                }

                _completedTaskCount++;
                _lastTaskCompletedTimestamp = now;
                if (!string.IsNullOrWhiteSpace(outcome) &&
                    (outcome.IndexOf("Fail", StringComparison.OrdinalIgnoreCase) >= 0 ||
                     outcome.IndexOf("Timeout", StringComparison.OrdinalIgnoreCase) >= 0 ||
                     outcome.IndexOf("TimedOut", StringComparison.OrdinalIgnoreCase) >= 0 ||
                     outcome.IndexOf("Error", StringComparison.OrdinalIgnoreCase) >= 0))
                {
                    _failedTaskCount++;
                }

                if (_topSlowTasksCount <= 0 || startTs <= 0)
                {
                    return;
                }

                var elapsedMs = Math.Max(0.0, (now - startTs) * TickToMs);
                InsertTopSlowTaskLocked(taskName, worker, elapsedMs, outcome);
            }
        }

        public void RecordTaskTiming(string taskName, double elapsedMs, string outcome = null, string workerName = null)
        {
            if (string.IsNullOrWhiteSpace(taskName) || elapsedMs < 0)
            {
                return;
            }

            lock (_sync)
            {
                if (_disposed || _topSlowTasksCount <= 0)
                {
                    return;
                }

                InsertTopSlowTaskLocked(taskName, workerName ?? string.Empty, elapsedMs, outcome);
            }
        }

        private void InsertTopSlowTaskLocked(string taskName, string worker, double elapsedMs, string outcome)
        {
            var rounded = Math.Round(elapsedMs, 2);
            if (_topSlowTasks.Count >= _topSlowTasksCount && rounded <= _topSlowTasks[_topSlowTasks.Count - 1].ElapsedMs)
            {
                return;
            }

            var entry = new TelemetryTaskTiming
            {
                Task = taskName,
                Worker = worker ?? string.Empty,
                ElapsedMs = rounded,
                Outcome = string.IsNullOrWhiteSpace(outcome) ? "Completed" : outcome.Trim()
            };

            int insertAt = _topSlowTasks.Count;
            for (int i = 0; i < _topSlowTasks.Count; i++)
            {
                if (rounded > _topSlowTasks[i].ElapsedMs)
                {
                    insertAt = i;
                    break;
                }
            }

            _topSlowTasks.Insert(insertAt, entry);
            if (_topSlowTasks.Count > _topSlowTasksCount)
            {
                _topSlowTasks.RemoveAt(_topSlowTasks.Count - 1);
            }
        }

        public TelemetrySample SampleNow(string phase = null)
        {
            lock (_sync)
            {
                if (_disposed)
                {
                    return _final;
                }

                return CaptureSampleLocked(
                    string.IsNullOrWhiteSpace(phase) ? _phase : phase.Trim(),
                    emitConsoleHeartbeat: false,
                    emitTelegramHeartbeat: false,
                    out _);
            }
        }

        public void Stop()
        {
            Timer timerToDispose;
            StreamWriter writerToDispose;
            lock (_sync)
            {
                timerToDispose = _timer;
                _timer = null;
                writerToDispose = _samplesWriter;
                _samplesWriter = null;
                if (_stoppedUtc == null)
                {
                    _stoppedUtc = DateTimeOffset.UtcNow;
                    _stopwatch.Stop();
                }
            }

            DisposeQuietly(timerToDispose);
            DisposeQuietly(writerToDispose);
        }

        public TelemetrySnapshot GetSnapshot()
        {
            lock (_sync)
            {
                var baseline = _baseline;
                var finalSample = _final;
                var gen0Delta = (baseline != null && finalSample != null) ? Math.Max(0, finalSample.Gen0Collections - baseline.Gen0Collections) : 0;
                var gen1Delta = (baseline != null && finalSample != null) ? Math.Max(0, finalSample.Gen1Collections - baseline.Gen1Collections) : 0;
                var gen2Delta = (baseline != null && finalSample != null) ? Math.Max(0, finalSample.Gen2Collections - baseline.Gen2Collections) : 0;
                var totalCpuDeltaMs = (baseline != null && finalSample != null) ? Math.Max(0.0, finalSample.TotalProcessorTimeMs - baseline.TotalProcessorTimeMs) : 0.0;
                var userCpuDeltaMs = (baseline != null && finalSample != null) ? Math.Max(0.0, finalSample.UserProcessorTimeMs - baseline.UserProcessorTimeMs) : 0.0;
                var privCpuDeltaMs = (baseline != null && finalSample != null) ? Math.Max(0.0, finalSample.PrivilegedProcessorTimeMs - baseline.PrivilegedProcessorTimeMs) : 0.0;
                var elapsedMs = Math.Max(1L, _stopwatch.ElapsedMilliseconds);
                var avgCpuPercent = Math.Round((totalCpuDeltaMs / (elapsedMs * (double)_processorCount)) * 100.0, 2);

                var activeList = CaptureActiveTasksLocked(maxCount: 20);

                return new TelemetrySnapshot
                {
                    StartedUtc = _startedUtc.ToString("O"),
                    StoppedUtc = (_stoppedUtc ?? DateTimeOffset.UtcNow).ToString("O"),
                    ElapsedMs = _stopwatch.ElapsedMilliseconds,
                    ProcessorCount = _processorCount,
                    TotalAvailableMemoryBytes = _totalAvailableMemoryBytes,
                    SampleIntervalMs = _sampleIntervalMs,
                    MaxSamples = _maxSamples,
                    TotalSamples = _totalSamples,
                    RetainedSamples = _samples.Count,
                    Truncated = _truncated,
                    HighMemoryAlertCount = _highMemoryAlertCount,
                    SlowTaskHeartbeatCount = _slowTaskHeartbeatCount,
                    TelegramUpdateCount = _telegramSink != null ? _telegramSink.UpdateCount : 0,
                    TelegramErrorCount = _telegramSink != null ? _telegramSink.ErrorCount : 0,
                    TelegramLastError = _telegramSink != null ? _telegramSink.LastError : null,
                    Baseline = baseline,
                    Final = finalSample,
                    Peaks = new Dictionary<string, long>(StringComparer.Ordinal)
                    {
                        { "WorkingSetBytes", _peakWorkingSet },
                        { "PrivateMemoryBytes", _peakPrivateMemory },
                        { "ProcessPeakWorkingSetBytes", _peakProcessWorkingSet },
                        { "ManagedHeapBytes", _peakManagedHeap },
                        { "GcHeapSizeBytes", _peakGcHeapSize },
                        { "GcMemoryLoadBytes", _peakGcMemoryLoad },
                        { "ThreadCount", _peakThreadCount },
                        { "ThreadPoolThreadCount", _peakThreadPoolThreads },
                        { "ThreadPoolPendingWorkItems", _peakThreadPoolPending },
                        { "HandleCount", _peakHandleCount },
                        { "ChildProcessCount", _peakChildProcessCount },
                        { "ChildWorkingSetBytes", _peakChildWorkingSet },
                        { "ChildPrivateMemoryBytes", _peakChildPrivateMemory }
                    },
                    PeakRates = new Dictionary<string, double>(StringComparer.Ordinal)
                    {
                        { "ProcessCpuPercent", Math.Round(_peakProcessCpuPercent, 2) },
                        { "SystemMemoryLoadPercent", Math.Round(_peakSystemMemoryLoadPercent, 2) }
                    },
                    GcDelta = new Dictionary<string, int>(StringComparer.Ordinal)
                    {
                        { "Gen0", gen0Delta },
                        { "Gen1", gen1Delta },
                        { "Gen2", gen2Delta }
                    },
                    CpuSummary = new Dictionary<string, double>(StringComparer.Ordinal)
                    {
                        { "AverageProcessCpuPercent", avgCpuPercent },
                        { "PeakProcessCpuPercent", Math.Round(_peakProcessCpuPercent, 2) },
                        { "TotalProcessorTimeDeltaMs", Math.Round(totalCpuDeltaMs, 2) },
                        { "UserProcessorTimeDeltaMs", Math.Round(userCpuDeltaMs, 2) },
                        { "PrivilegedProcessorTimeDeltaMs", Math.Round(privCpuDeltaMs, 2) }
                    },
                    DiskSummary = new Dictionary<string, object>(StringComparer.Ordinal)
                    {
                        { "MonitoredPath", _diskMonitorPath },
                        { "TotalBytes", _diskTotalBytes },
                        { "BaselineFreeBytes", baseline != null ? baseline.DiskAvailableFreeBytes : -1L },
                        { "FinalFreeBytes", finalSample != null ? finalSample.DiskAvailableFreeBytes : -1L },
                        { "MinFreeBytes", _minDiskAvailableFreeBytes }
                    },
                    TopSlowTasks = _topSlowTasks.ToArray(),
                    ActiveTasks = activeList,
                    Samples = _samples.ToArray()
                };
            }
        }

        private TelemetryTaskTiming[] CaptureActiveTasksLocked(int maxCount)
        {
            if (_activeTasks.Count == 0 || maxCount <= 0)
            {
                return Array.Empty<TelemetryTaskTiming>();
            }

            var now = Stopwatch.GetTimestamp();
            var list = new List<TelemetryTaskTiming>(_activeTasks.Count);
            foreach (var kv in _activeTasks)
            {
                list.Add(new TelemetryTaskTiming
                {
                    Task = kv.Key,
                    Worker = kv.Value.Worker ?? string.Empty,
                    ElapsedMs = Math.Round(Math.Max(0.0, (now - kv.Value.StartedTimestamp) * TickToMs), 2),
                    Outcome = "Running"
                });
            }

            list.Sort((a, b) => b.ElapsedMs.CompareTo(a.ElapsedMs));
            if (list.Count > maxCount)
            {
                list.RemoveRange(maxCount, list.Count - maxCount);
            }
            return list.ToArray();
        }

        private void OpenSamplesWriterLocked(string samplesFilePath)
        {
            try
            {
                var dir = Path.GetDirectoryName(samplesFilePath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
                {
                    Directory.CreateDirectory(dir);
                }

                var stream = new FileStream(samplesFilePath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite);
                _samplesWriter = new StreamWriter(stream, Utf8NoBom) { AutoFlush = true };
                foreach (var existing in _samples)
                {
                    _samplesWriter.WriteLine(JsonSerializer.Serialize(existing));
                }
            }
            catch
            {
                DisposeQuietly(_samplesWriter);
                _samplesWriter = null;
            }
        }

        private void OnTimerTick(object state)
        {
            if (!Monitor.TryEnter(_sync))
            {
                return;
            }

            TelemetryTelegramSink sink = null;
            string telegramHtml = null;
            try
            {
                if (_disposed || _timer == null)
                {
                    return;
                }

                sink = _telegramSink;
                CaptureSampleLocked(
                    _phase,
                    emitConsoleHeartbeat: _consoleHeartbeat,
                    emitTelegramHeartbeat: sink != null,
                    out telegramHtml);
            }
            catch
            {
            }
            finally
            {
                Monitor.Exit(_sync);
            }

            if (sink != null && !string.IsNullOrEmpty(telegramHtml))
            {
                sink.Submit(telegramHtml);
            }
        }

        private TelemetrySample CaptureSampleLocked(
            string phase,
            bool emitConsoleHeartbeat,
            bool emitTelegramHeartbeat,
            out string telegramHtml)
        {
            telegramHtml = null;
            long ws = 0;
            long priv = 0;
            long peakWs = 0;
            double totalProcMs = 0;
            double userProcMs = 0;
            double privProcMs = 0;
            int threads = 0;
            int handles = 0;

            try
            {
                using (var proc = Process.GetCurrentProcess())
                {
                    ws = proc.WorkingSet64;
                    priv = proc.PrivateMemorySize64;
                    peakWs = proc.PeakWorkingSet64;
                    try { totalProcMs = proc.TotalProcessorTime.TotalMilliseconds; } catch { totalProcMs = 0; }
                    try { userProcMs = proc.UserProcessorTime.TotalMilliseconds; } catch { userProcMs = 0; }
                    try { privProcMs = proc.PrivilegedProcessorTime.TotalMilliseconds; } catch { privProcMs = 0; }
                    try { threads = proc.Threads.Count; } catch { threads = 0; }
                    try { handles = proc.HandleCount; } catch { handles = 0; }
                }
            }
            catch
            {
            }

            var elapsedMs = _stopwatch.ElapsedMilliseconds;
            double cpuPercent = 0.0;
            if (_hasCpuPrev)
            {
                var wallDelta = elapsedMs - _lastCpuWallMs;
                var procDelta = totalProcMs - _lastTotalProcMs;
                if (wallDelta > 0 && procDelta >= 0)
                {
                    cpuPercent = Math.Round((procDelta / (wallDelta * (double)_processorCount)) * 100.0, 2);
                }
            }
            _lastCpuWallMs = elapsedMs;
            _lastTotalProcMs = totalProcMs;
            _hasCpuPrev = true;

            var managed = GC.GetTotalMemory(false);
            var gcInfo = GC.GetGCMemoryInfo();
            var totalAvail = gcInfo.TotalAvailableMemoryBytes;
            if (totalAvail > 0)
            {
                _totalAvailableMemoryBytes = totalAvail;
            }

            var sysMemPct = totalAvail > 0
                ? Math.Round((gcInfo.MemoryLoadBytes / (double)totalAvail) * 100.0, 2)
                : 0.0;

            var tpThreads = ThreadPool.ThreadCount;
            var tpPending = ThreadPool.PendingWorkItemCount;
            var tpCompleted = ThreadPool.CompletedWorkItemCount;

            SampleDescendantProcesses(
                _currentPid,
                out int childCount,
                out long childWs,
                out long childPriv,
                out string topChildName,
                out long topChildWs);

            SampleDiskSpace(_diskMonitorPath, out long diskFreeBytes, out long diskTotalBytes);
            if (diskTotalBytes > 0)
            {
                _diskTotalBytes = diskTotalBytes;
            }
            if (diskFreeBytes >= 0 && (_minDiskAvailableFreeBytes < 0 || diskFreeBytes < _minDiskAvailableFreeBytes))
            {
                _minDiskAvailableFreeBytes = diskFreeBytes;
            }

            var activeTaskCount = _activeTasks.Count;

            var sample = new TelemetrySample
            {
                TimestampUtc = DateTimeOffset.UtcNow.ToString("O"),
                ElapsedMs = elapsedMs,
                Phase = phase,
                WorkingSetBytes = ws,
                PrivateMemoryBytes = priv,
                PeakWorkingSetBytes = peakWs,
                ManagedHeapBytes = managed,
                GcHeapSizeBytes = gcInfo.HeapSizeBytes,
                GcFragmentedBytes = gcInfo.FragmentedBytes,
                GcMemoryLoadBytes = gcInfo.MemoryLoadBytes,
                TotalAvailableMemoryBytes = totalAvail,
                SystemMemoryLoadPercent = sysMemPct,
                TotalAllocatedBytes = GC.GetTotalAllocatedBytes(false),
                ProcessCpuPercent = cpuPercent,
                TotalProcessorTimeMs = Math.Round(totalProcMs, 2),
                UserProcessorTimeMs = Math.Round(userProcMs, 2),
                PrivilegedProcessorTimeMs = Math.Round(privProcMs, 2),
                Gen0Collections = GC.CollectionCount(0),
                Gen1Collections = GC.CollectionCount(1),
                Gen2Collections = GC.CollectionCount(2),
                ThreadCount = threads,
                ThreadPoolThreadCount = tpThreads,
                ThreadPoolPendingWorkItems = tpPending,
                ThreadPoolCompletedWorkItems = tpCompleted,
                HandleCount = handles,
                ChildProcessCount = childCount,
                ChildWorkingSetBytes = childWs,
                ChildPrivateMemoryBytes = childPriv,
                TopChildProcessName = topChildName,
                TopChildWorkingSetBytes = topChildWs,
                DiskAvailableFreeBytes = diskFreeBytes,
                DiskTotalBytes = diskTotalBytes,
                ActiveTaskCount = activeTaskCount
            };

            _totalSamples++;
            if (_baseline == null)
            {
                _baseline = sample;
            }
            _final = sample;

            if (ws > _peakWorkingSet) _peakWorkingSet = ws;
            if (priv > _peakPrivateMemory) _peakPrivateMemory = priv;
            if (peakWs > _peakProcessWorkingSet) _peakProcessWorkingSet = peakWs;
            if (managed > _peakManagedHeap) _peakManagedHeap = managed;
            if (gcInfo.HeapSizeBytes > _peakGcHeapSize) _peakGcHeapSize = gcInfo.HeapSizeBytes;
            if (gcInfo.MemoryLoadBytes > _peakGcMemoryLoad) _peakGcMemoryLoad = gcInfo.MemoryLoadBytes;
            if (threads > _peakThreadCount) _peakThreadCount = threads;
            if (tpThreads > _peakThreadPoolThreads) _peakThreadPoolThreads = tpThreads;
            if (tpPending > _peakThreadPoolPending) _peakThreadPoolPending = tpPending;
            if (handles > _peakHandleCount) _peakHandleCount = handles;
            if (childCount > _peakChildProcessCount) _peakChildProcessCount = childCount;
            if (childWs > _peakChildWorkingSet) _peakChildWorkingSet = childWs;
            if (childPriv > _peakChildPrivateMemory) _peakChildPrivateMemory = childPriv;
            if (cpuPercent > _peakProcessCpuPercent) _peakProcessCpuPercent = cpuPercent;
            if (sysMemPct > _peakSystemMemoryLoadPercent) _peakSystemMemoryLoadPercent = sysMemPct;

            if (_samples.Count < _maxSamples)
            {
                _samples.Add(sample);
                if (_samplesWriter != null)
                {
                    try
                    {
                        _samplesWriter.WriteLine(JsonSerializer.Serialize(sample));
                    }
                    catch
                    {
                    }
                }
            }
            else
            {
                _truncated = true;
            }

            var isHighMem = totalAvail > 0 && sysMemPct >= _memoryWarningPercent;
            if (emitConsoleHeartbeat)
            {
                var shouldEmitHighMem = isHighMem && (elapsedMs - _lastHighMemAlertMs >= 10000);
                var shouldEmitRoutine = elapsedMs - _lastHeartbeatMs >= _consoleHeartbeatIntervalMs;
                if (shouldEmitHighMem || shouldEmitRoutine)
                {
                    if (shouldEmitHighMem)
                    {
                        _highMemoryAlertCount++;
                        _lastHighMemAlertMs = elapsedMs;
                    }
                    _lastHeartbeatMs = elapsedMs;
                    var runningSummary = shouldEmitHighMem ? CaptureActiveTasksLocked(maxCount: 3) : null;
                    EmitConsoleHeartbeat(sample, shouldEmitHighMem, runningSummary);
                }

                if (_slowTaskHeartbeatThresholdMs > 0 && _activeTasks.Count > 0)
                {
                    EmitSlowTaskHeartbeatsLocked(sample);
                }
            }

            if (emitTelegramHeartbeat && _telegramSink != null && _telegramSink.IsReadyToSend)
            {
                int effectiveIntervalMs = isHighMem
                    ? Math.Min(_telegramHeartbeatIntervalMs, _telegramHighMemoryIntervalMs)
                    : _telegramHeartbeatIntervalMs;
                if (_lastTelegramEmitMs == long.MinValue || (elapsedMs - _lastTelegramEmitMs) >= effectiveIntervalMs)
                {
                    _lastTelegramEmitMs = elapsedMs;
                    telegramHtml = FormatTelegramSummaryLocked(sample, isFinal: false, isHighMem: isHighMem);
                }
            }

            return sample;
        }

        private static void SampleDiskSpace(string path, out long availableFreeBytes, out long totalBytes)
        {
            availableFreeBytes = -1;
            totalBytes = 0;
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }

            try
            {
                var root = Path.GetPathRoot(Path.GetFullPath(path));
                if (string.IsNullOrWhiteSpace(root))
                {
                    return;
                }

                var drive = new DriveInfo(root);
                if (drive.IsReady)
                {
                    availableFreeBytes = drive.AvailableFreeSpace;
                    totalBytes = drive.TotalSize;
                }
            }
            catch
            {
            }
        }

        private static void SampleDescendantProcesses(
            int rootPid,
            out int count,
            out long totalWs,
            out long totalPriv,
            out string topName,
            out long topWs)
        {
            count = 0;
            totalWs = 0;
            totalPriv = 0;
            topName = string.Empty;
            topWs = 0;

            try
            {
                List<int> descendants = null;
                if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
                {
                    descendants = GetDescendantPidsWindows(rootPid);
                }
                else if (RuntimeInformation.IsOSPlatform(OSPlatform.Linux))
                {
                    descendants = GetDescendantPidsLinux(rootPid);
                }

                if (descendants == null || descendants.Count == 0)
                {
                    return;
                }

                for (int i = 0; i < descendants.Count; i++)
                {
                    try
                    {
                        using (var p = Process.GetProcessById(descendants[i]))
                        {
                            long pWs = 0;
                            long pPriv = 0;
                            string pName = string.Empty;
                            try { pWs = p.WorkingSet64; } catch { pWs = 0; }
                            try { pPriv = p.PrivateMemorySize64; } catch { pPriv = 0; }
                            try { pName = p.ProcessName ?? string.Empty; } catch { pName = string.Empty; }

                            count++;
                            totalWs += pWs;
                            totalPriv += pPriv;
                            if (pWs > topWs || (pWs == topWs && string.IsNullOrEmpty(topName)))
                            {
                                topWs = pWs;
                                topName = pName;
                            }
                        }
                    }
                    catch
                    {
                    }
                }
            }
            catch
            {
            }
        }

        private static List<int> CollectDescendantsFromMap(int rootPid, Dictionary<int, List<int>> childrenByParent)
        {
            if (!childrenByParent.TryGetValue(rootPid, out List<int> direct) || direct.Count == 0)
            {
                return null;
            }

            var result = new List<int>(direct.Count);
            var seen = new HashSet<int> { rootPid };
            var queue = new Queue<int>(direct.Count);
            for (int i = 0; i < direct.Count; i++)
            {
                if (seen.Add(direct[i]))
                {
                    queue.Enqueue(direct[i]);
                }
            }

            while (queue.Count > 0)
            {
                int pid = queue.Dequeue();
                result.Add(pid);
                if (childrenByParent.TryGetValue(pid, out List<int> grandChildren))
                {
                    for (int i = 0; i < grandChildren.Count; i++)
                    {
                        if (seen.Add(grandChildren[i]))
                        {
                            queue.Enqueue(grandChildren[i]);
                        }
                    }
                }
            }

            return result;
        }

        private const uint Th32csSnapProcess = 0x00000002;
        private static readonly IntPtr InvalidHandleValue = new IntPtr(-1);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct ProcessEntry32W
        {
            public uint dwSize;
            public uint cntUsage;
            public uint th32ProcessID;
            public IntPtr th32DefaultHeapID;
            public uint th32ModuleID;
            public uint cntThreads;
            public uint th32ParentProcessID;
            public int pcPriClassBase;
            public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string szExeFile;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool Process32FirstW(IntPtr hSnapshot, ref ProcessEntry32W lppe);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool Process32NextW(IntPtr hSnapshot, ref ProcessEntry32W lppe);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        private static List<int> GetDescendantPidsWindows(int rootPid)
        {
            IntPtr snap = CreateToolhelp32Snapshot(Th32csSnapProcess, 0);
            if (snap == IntPtr.Zero || snap == InvalidHandleValue)
            {
                return null;
            }

            try
            {
                var childrenByParent = new Dictionary<int, List<int>>(64);
                var entry = new ProcessEntry32W { dwSize = (uint)Marshal.SizeOf<ProcessEntry32W>() };
                if (Process32FirstW(snap, ref entry))
                {
                    do
                    {
                        int pid = unchecked((int)entry.th32ProcessID);
                        int ppid = unchecked((int)entry.th32ParentProcessID);
                        if (pid > 0 && ppid > 0 && pid != ppid)
                        {
                            if (!childrenByParent.TryGetValue(ppid, out List<int> list))
                            {
                                list = new List<int>(2);
                                childrenByParent[ppid] = list;
                            }
                            list.Add(pid);
                        }
                        entry.dwSize = (uint)Marshal.SizeOf<ProcessEntry32W>();
                    }
                    while (Process32NextW(snap, ref entry));
                }

                return CollectDescendantsFromMap(rootPid, childrenByParent);
            }
            finally
            {
                CloseHandle(snap);
            }
        }

        private static List<int> GetDescendantPidsLinux(int rootPid)
        {
            if (!Directory.Exists("/proc"))
            {
                return null;
            }

            var childrenByParent = new Dictionary<int, List<int>>(64);
            foreach (var dir in Directory.EnumerateDirectories("/proc"))
            {
                var name = Path.GetFileName(dir);
                if (!int.TryParse(name, NumberStyles.None, CultureInfo.InvariantCulture, out int pid) || pid <= 0)
                {
                    continue;
                }

                try
                {
                    var stat = File.ReadAllText(Path.Combine(dir, "stat"));
                    int closeParen = stat.LastIndexOf(')');
                    if (closeParen < 0 || closeParen + 2 >= stat.Length)
                    {
                        continue;
                    }

                    // Format after ') ': "<state> <ppid> ..."
                    var rest = stat.Substring(closeParen + 2).Split(' ', StringSplitOptions.RemoveEmptyEntries);
                    if (rest.Length >= 2 && int.TryParse(rest[1], NumberStyles.None, CultureInfo.InvariantCulture, out int ppid) && ppid > 0 && ppid != pid)
                    {
                        if (!childrenByParent.TryGetValue(ppid, out List<int> list))
                        {
                            list = new List<int>(2);
                            childrenByParent[ppid] = list;
                        }
                        list.Add(pid);
                    }
                }
                catch
                {
                }
            }

            return CollectDescendantsFromMap(rootPid, childrenByParent);
        }

        private static void EmitConsoleHeartbeat(TelemetrySample s, bool highMem, TelemetryTaskTiming[] runningTasks)
        {
            try
            {
                var tag = highMem ? "[Telemetry][HIGH-MEM]" : "[Telemetry]";
                var wsMiB = s.WorkingSetBytes / (1024.0 * 1024.0);
                var privMiB = s.PrivateMemoryBytes / (1024.0 * 1024.0);
                var mgdMiB = s.ManagedHeapBytes / (1024.0 * 1024.0);
                var childMiB = s.ChildWorkingSetBytes / (1024.0 * 1024.0);
                var childPart = s.ChildProcessCount > 0 && !string.IsNullOrEmpty(s.TopChildProcessName)
                    ? string.Format(CultureInfo.InvariantCulture, "{0}/{1:F0}MiB({2})", s.ChildProcessCount, childMiB, s.TopChildProcessName)
                    : string.Format(CultureInfo.InvariantCulture, "{0}/{1:F0}MiB", s.ChildProcessCount, childMiB);
                var diskPart = s.DiskAvailableFreeBytes >= 0
                    ? string.Format(CultureInfo.InvariantCulture, "{0:F1}GiB", s.DiskAvailableFreeBytes / (1024.0 * 1024.0 * 1024.0))
                    : "n/a";

                var sb = new StringBuilder(192);
                sb.AppendFormat(
                    CultureInfo.InvariantCulture,
                    "{0} t={1}s ws={2:F0}MiB priv={3:F0}MiB mgd={4:F0}MiB sysMem={5:F1}% cpu={6:F1}% thr={7} tp={8}/{9} hdl={10} gc={11}/{12}/{13} child={14} disk={15} act={16}",
                    tag,
                    s.ElapsedMs / 1000,
                    wsMiB,
                    privMiB,
                    mgdMiB,
                    s.SystemMemoryLoadPercent,
                    s.ProcessCpuPercent,
                    s.ThreadCount,
                    s.ThreadPoolThreadCount,
                    s.ThreadPoolPendingWorkItems,
                    s.HandleCount,
                    s.Gen0Collections,
                    s.Gen1Collections,
                    s.Gen2Collections,
                    childPart,
                    diskPart,
                    s.ActiveTaskCount);

                if (runningTasks != null && runningTasks.Length > 0)
                {
                    sb.Append(" running=");
                    for (int i = 0; i < runningTasks.Length; i++)
                    {
                        if (i > 0) sb.Append(',');
                        sb.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1:F0}s", runningTasks[i].Task, runningTasks[i].ElapsedMs / 1000.0);
                    }
                }

                Console.Out.WriteLine(sb.ToString());
                Console.Out.Flush();
            }
            catch
            {
            }
        }

        private void EmitSlowTaskHeartbeatsLocked(TelemetrySample s)
        {
            var now = Stopwatch.GetTimestamp();
            var due = new List<KeyValuePair<ActiveTaskState, long>>();
            foreach (var kv in _activeTasks)
            {
                var state = kv.Value;
                var taskElapsedMs = (long)Math.Max(0.0, (now - state.StartedTimestamp) * TickToMs);
                if (taskElapsedMs < _slowTaskHeartbeatThresholdMs)
                {
                    continue;
                }

                if (state.LastHeartbeatMs < 0 || (taskElapsedMs - state.LastHeartbeatMs) >= _slowTaskHeartbeatIntervalMs)
                {
                    state.LastHeartbeatMs = taskElapsedMs;
                    due.Add(new KeyValuePair<ActiveTaskState, long>(state, taskElapsedMs));
                }
            }

            if (due.Count == 0)
            {
                return;
            }

            due.Sort((a, b) => b.Value.CompareTo(a.Value));
            for (int i = 0; i < due.Count; i++)
            {
                var state = due[i].Key;
                var taskElapsedSec = due[i].Value / 1000.0;
                _slowTaskHeartbeatCount++;
                try
                {
                    var worker = string.IsNullOrEmpty(state.Worker) ? "DumplingsWok" : state.Worker;
                    string line;
                    if (s != null && s.ChildProcessCount > 0)
                    {
                        var childMiB = s.ChildWorkingSetBytes / (1024.0 * 1024.0);
                        var childDetail = string.IsNullOrEmpty(s.TopChildProcessName)
                            ? string.Format(CultureInfo.InvariantCulture, "{0}/{1:F0}MiB", s.ChildProcessCount, childMiB)
                            : string.Format(CultureInfo.InvariantCulture, "{0}/{1:F0}MiB({2})", s.ChildProcessCount, childMiB, s.TopChildProcessName);
                        line = string.Format(
                            CultureInfo.InvariantCulture,
                            "[{0}][{1}] [Heartbeat] Still running ({2:F0}s, child={3})",
                            worker,
                            state.Task,
                            taskElapsedSec,
                            childDetail);
                    }
                    else
                    {
                        line = string.Format(
                            CultureInfo.InvariantCulture,
                            "[{0}][{1}] [Heartbeat] Still running ({2:F0}s)",
                            worker,
                            state.Task,
                            taskElapsedSec);
                    }
                    Console.Out.WriteLine(line);
                    Console.Out.Flush();
                }
                catch
                {
                }
            }
        }

        private static void DisposeQuietly(IDisposable disposable)
        {
            if (disposable == null)
            {
                return;
            }

            try
            {
                disposable.Dispose();
            }
            catch
            {
            }
        }

        public void Dispose()
        {
            Timer timerToDispose;
            StreamWriter writerToDispose;
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }

                _disposed = true;
                timerToDispose = _timer;
                _timer = null;
                writerToDispose = _samplesWriter;
                _samplesWriter = null;
                if (_stoppedUtc == null)
                {
                    _stoppedUtc = DateTimeOffset.UtcNow;
                    _stopwatch.Stop();
                }
            }

            DisposeQuietly(timerToDispose);
            DisposeQuietly(writerToDispose);
        }
    }
}
