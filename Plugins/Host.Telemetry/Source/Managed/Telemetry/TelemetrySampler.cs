// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Threading;

namespace Dumplings.Host
{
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
        public TelemetrySample Baseline { get; set; }
        public TelemetrySample Final { get; set; }
        public Dictionary<string, long> Peaks { get; set; }
        public Dictionary<string, double> PeakRates { get; set; }
        public Dictionary<string, int> GcDelta { get; set; }
        public Dictionary<string, double> CpuSummary { get; set; }
        public TelemetrySample[] Samples { get; set; }
    }

    public sealed class TelemetrySampler : IDisposable
    {
        private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);
        private readonly object _sync = new object();
        private readonly int _sampleIntervalMs;
        private readonly int _maxSamples;
        private readonly bool _consoleHeartbeat;
        private readonly int _consoleHeartbeatIntervalMs;
        private readonly int _memoryWarningPercent;
        private readonly List<TelemetrySample> _samples;
        private readonly Stopwatch _stopwatch = new Stopwatch();
        private readonly DateTimeOffset _startedUtc;
        private readonly int _processorCount = Math.Max(1, Environment.ProcessorCount);
        private DateTimeOffset? _stoppedUtc;
        private Timer _timer;
        private StreamWriter _samplesWriter;
        private string _phase = "init";
        private bool _disposed;
        private int _totalSamples;
        private bool _truncated;
        private int _highMemoryAlertCount;
        private TelemetrySample _baseline;
        private TelemetrySample _final;
        private long _lastCpuWallMs;
        private double _lastTotalProcMs;
        private bool _hasCpuPrev;
        private long _lastHeartbeatMs;
        private long _lastHighMemAlertMs = -10000;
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
        private double _peakProcessCpuPercent;
        private double _peakSystemMemoryLoadPercent;
        private long _totalAvailableMemoryBytes;

        public TelemetrySampler(
            int sampleIntervalMs = 5000,
            int maxSamples = 2000,
            bool consoleHeartbeat = false,
            int consoleHeartbeatIntervalMs = 60000,
            int memoryWarningPercent = 80)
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

            _sampleIntervalMs = sampleIntervalMs;
            _maxSamples = maxSamples;
            _consoleHeartbeat = consoleHeartbeat;
            _consoleHeartbeatIntervalMs = consoleHeartbeatIntervalMs;
            _memoryWarningPercent = memoryWarningPercent;
            _samples = new List<TelemetrySample>(Math.Min(maxSamples, 256));
            _startedUtc = DateTimeOffset.UtcNow;
            _stopwatch.Start();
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

        public TelemetrySample SampleNow(string phase = null)
        {
            lock (_sync)
            {
                if (_disposed)
                {
                    return _final;
                }

                return CaptureSampleLocked(string.IsNullOrWhiteSpace(phase) ? _phase : phase.Trim(), emitHeartbeat: false);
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
                        { "HandleCount", _peakHandleCount }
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
                    Samples = _samples.ToArray()
                };
            }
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

            try
            {
                if (_disposed || _timer == null)
                {
                    return;
                }

                CaptureSampleLocked(_phase, emitHeartbeat: _consoleHeartbeat);
            }
            catch
            {
            }
            finally
            {
                Monitor.Exit(_sync);
            }
        }

        private TelemetrySample CaptureSampleLocked(string phase, bool emitHeartbeat)
        {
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
                HandleCount = handles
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

            if (emitHeartbeat)
            {
                var isHighMem = sysMemPct >= _memoryWarningPercent;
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
                    EmitConsoleHeartbeat(sample, shouldEmitHighMem);
                }
            }

            return sample;
        }

        private static void EmitConsoleHeartbeat(TelemetrySample s, bool highMem)
        {
            try
            {
                var tag = highMem ? "[Telemetry][HIGH-MEM]" : "[Telemetry]";
                var wsMiB = s.WorkingSetBytes / (1024.0 * 1024.0);
                var privMiB = s.PrivateMemoryBytes / (1024.0 * 1024.0);
                var mgdMiB = s.ManagedHeapBytes / (1024.0 * 1024.0);
                var line = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} t={1}s ws={2:F0}MiB priv={3:F0}MiB mgd={4:F0}MiB sysMem={5:F1}% cpu={6:F1}% thr={7} tp={8}/{9} hdl={10} gc={11}/{12}/{13}",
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
                    s.Gen2Collections);
                Console.Out.WriteLine(line);
                Console.Out.Flush();
            }
            catch
            {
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
