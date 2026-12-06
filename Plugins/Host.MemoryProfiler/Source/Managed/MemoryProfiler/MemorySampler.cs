// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;

namespace Dumplings.Host
{
    public sealed class MemorySample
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
        public int Gen0Collections { get; set; }
        public int Gen1Collections { get; set; }
        public int Gen2Collections { get; set; }
        public int ThreadCount { get; set; }
        public int HandleCount { get; set; }
    }

    public sealed class MemoryProfileSnapshot
    {
        public int SchemaVersion { get; set; } = 1;
        public string StartedUtc { get; set; } = string.Empty;
        public string StoppedUtc { get; set; } = string.Empty;
        public long ElapsedMs { get; set; }
        public int SampleIntervalMs { get; set; }
        public int MaxSamples { get; set; }
        public int TotalSamples { get; set; }
        public int RetainedSamples { get; set; }
        public bool Truncated { get; set; }
        public MemorySample Baseline { get; set; }
        public MemorySample Final { get; set; }
        public Dictionary<string, long> Peaks { get; set; }
        public Dictionary<string, int> GcDelta { get; set; }
        public MemorySample[] Samples { get; set; }
    }

    public sealed class MemorySampler : IDisposable
    {
        private readonly object _sync = new object();
        private readonly int _sampleIntervalMs;
        private readonly int _maxSamples;
        private readonly List<MemorySample> _samples;
        private readonly Stopwatch _stopwatch = new Stopwatch();
        private readonly DateTimeOffset _startedUtc;
        private DateTimeOffset? _stoppedUtc;
        private Timer _timer;
        private string _phase = "init";
        private bool _disposed;
        private int _totalSamples;
        private bool _truncated;
        private MemorySample _baseline;
        private MemorySample _final;
        private long _peakWorkingSet;
        private long _peakPrivateMemory;
        private long _peakProcessWorkingSet;
        private long _peakManagedHeap;
        private long _peakGcHeapSize;
        private long _peakThreadCount;
        private long _peakHandleCount;

        public MemorySampler(int sampleIntervalMs = 5000, int maxSamples = 2000)
        {
            if (sampleIntervalMs < 100 || sampleIntervalMs > 300000)
            {
                throw new ArgumentOutOfRangeException(nameof(sampleIntervalMs));
            }
            if (maxSamples < 10 || maxSamples > 100000)
            {
                throw new ArgumentOutOfRangeException(nameof(maxSamples));
            }

            _sampleIntervalMs = sampleIntervalMs;
            _maxSamples = maxSamples;
            _samples = new List<MemorySample>(Math.Min(maxSamples, 256));
            _startedUtc = DateTimeOffset.UtcNow;
            _stopwatch.Start();
        }

        public void Start()
        {
            lock (_sync)
            {
                if (_disposed || _timer != null)
                {
                    return;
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

        public MemorySample SampleNow(string phase = null)
        {
            lock (_sync)
            {
                if (_disposed)
                {
                    return _final;
                }

                return CaptureSampleLocked(string.IsNullOrWhiteSpace(phase) ? _phase : phase.Trim());
            }
        }

        public void Stop()
        {
            Timer timerToDispose;
            lock (_sync)
            {
                timerToDispose = _timer;
                _timer = null;
                if (_stoppedUtc == null)
                {
                    _stoppedUtc = DateTimeOffset.UtcNow;
                    _stopwatch.Stop();
                }
            }

            if (timerToDispose != null)
            {
                try
                {
                    timerToDispose.Dispose();
                }
                catch
                {
                }
            }
        }

        public MemoryProfileSnapshot GetSnapshot()
        {
            lock (_sync)
            {
                var baseline = _baseline;
                var finalSample = _final;
                var gen0Delta = (baseline != null && finalSample != null) ? Math.Max(0, finalSample.Gen0Collections - baseline.Gen0Collections) : 0;
                var gen1Delta = (baseline != null && finalSample != null) ? Math.Max(0, finalSample.Gen1Collections - baseline.Gen1Collections) : 0;
                var gen2Delta = (baseline != null && finalSample != null) ? Math.Max(0, finalSample.Gen2Collections - baseline.Gen2Collections) : 0;

                return new MemoryProfileSnapshot
                {
                    SchemaVersion = 1,
                    StartedUtc = _startedUtc.ToString("O"),
                    StoppedUtc = (_stoppedUtc ?? DateTimeOffset.UtcNow).ToString("O"),
                    ElapsedMs = _stopwatch.ElapsedMilliseconds,
                    SampleIntervalMs = _sampleIntervalMs,
                    MaxSamples = _maxSamples,
                    TotalSamples = _totalSamples,
                    RetainedSamples = _samples.Count,
                    Truncated = _truncated,
                    Baseline = baseline,
                    Final = finalSample,
                    Peaks = new Dictionary<string, long>(StringComparer.Ordinal)
                    {
                        { "WorkingSetBytes", _peakWorkingSet },
                        { "PrivateMemoryBytes", _peakPrivateMemory },
                        { "ProcessPeakWorkingSetBytes", _peakProcessWorkingSet },
                        { "ManagedHeapBytes", _peakManagedHeap },
                        { "GcHeapSizeBytes", _peakGcHeapSize },
                        { "ThreadCount", _peakThreadCount },
                        { "HandleCount", _peakHandleCount }
                    },
                    GcDelta = new Dictionary<string, int>(StringComparer.Ordinal)
                    {
                        { "Gen0", gen0Delta },
                        { "Gen1", gen1Delta },
                        { "Gen2", gen2Delta }
                    },
                    Samples = _samples.ToArray()
                };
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

                CaptureSampleLocked(_phase);
            }
            catch
            {
            }
            finally
            {
                Monitor.Exit(_sync);
            }
        }

        private MemorySample CaptureSampleLocked(string phase)
        {
            long ws = 0;
            long priv = 0;
            long peakWs = 0;
            int threads = 0;
            int handles = 0;

            try
            {
                using (var proc = Process.GetCurrentProcess())
                {
                    ws = proc.WorkingSet64;
                    priv = proc.PrivateMemorySize64;
                    peakWs = proc.PeakWorkingSet64;
                    try { threads = proc.Threads.Count; } catch { threads = 0; }
                    try { handles = proc.HandleCount; } catch { handles = 0; }
                }
            }
            catch
            {
            }

            var managed = GC.GetTotalMemory(false);
            var gcInfo = GC.GetGCMemoryInfo();
            var sample = new MemorySample
            {
                TimestampUtc = DateTimeOffset.UtcNow.ToString("O"),
                ElapsedMs = _stopwatch.ElapsedMilliseconds,
                Phase = phase,
                WorkingSetBytes = ws,
                PrivateMemoryBytes = priv,
                PeakWorkingSetBytes = peakWs,
                ManagedHeapBytes = managed,
                GcHeapSizeBytes = gcInfo.HeapSizeBytes,
                GcFragmentedBytes = gcInfo.FragmentedBytes,
                GcMemoryLoadBytes = gcInfo.MemoryLoadBytes,
                Gen0Collections = GC.CollectionCount(0),
                Gen1Collections = GC.CollectionCount(1),
                Gen2Collections = GC.CollectionCount(2),
                ThreadCount = threads,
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
            if (threads > _peakThreadCount) _peakThreadCount = threads;
            if (handles > _peakHandleCount) _peakHandleCount = handles;

            if (_samples.Count < _maxSamples)
            {
                _samples.Add(sample);
            }
            else
            {
                _truncated = true;
            }

            return sample;
        }

        public void Dispose()
        {
            Timer timerToDispose;
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }

                _disposed = true;
                timerToDispose = _timer;
                _timer = null;
                if (_stoppedUtc == null)
                {
                    _stoppedUtc = DateTimeOffset.UtcNow;
                    _stopwatch.Stop();
                }
            }

            if (timerToDispose != null)
            {
                try
                {
                    timerToDispose.Dispose();
                }
                catch
                {
                }
            }
        }
    }
}
