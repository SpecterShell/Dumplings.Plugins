// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Threading;

namespace Dumplings.Networking
{
    public interface INetworkClock
    {
        long MonotonicMilliseconds { get; }
        DateTimeOffset UtcNow { get; }
        void Wait(TimeSpan delay, CancellationToken cancellationToken);
    }

    public sealed class SystemNetworkClock : INetworkClock
    {
        private static readonly double TickToMilliseconds = 1000.0 / Stopwatch.Frequency;

        public long MonotonicMilliseconds
        {
            get { return (long)(Stopwatch.GetTimestamp() * TickToMilliseconds); }
        }

        public DateTimeOffset UtcNow
        {
            get { return DateTimeOffset.UtcNow; }
        }

        public void Wait(TimeSpan delay, CancellationToken cancellationToken)
        {
            if (delay <= TimeSpan.Zero)
            {
                cancellationToken.ThrowIfCancellationRequested();
                return;
            }
            if (cancellationToken.WaitHandle.WaitOne(delay))
            {
                cancellationToken.ThrowIfCancellationRequested();
            }
        }
    }

    public sealed class DelegateNetworkClock : INetworkClock
    {
        private readonly Func<long> _monotonicMs;
        private readonly Func<DateTimeOffset> _utcNow;
        private readonly Action<TimeSpan, CancellationToken> _wait;

        public DelegateNetworkClock(
            Func<long> monotonicMilliseconds,
            Func<DateTimeOffset> utcNow,
            Action<TimeSpan, CancellationToken> wait)
        {
            _monotonicMs = monotonicMilliseconds ?? throw new ArgumentNullException("monotonicMilliseconds");
            _utcNow = utcNow ?? throw new ArgumentNullException("utcNow");
            _wait = wait ?? throw new ArgumentNullException("wait");
        }

        public long MonotonicMilliseconds { get { return _monotonicMs(); } }
        public DateTimeOffset UtcNow { get { return _utcNow(); } }

        public void Wait(TimeSpan delay, CancellationToken cancellationToken)
        {
            _wait(delay, cancellationToken);
        }
    }

    public enum NetworkSpacingMode
    {
        CompletionToStart = 0,
        StartToStart = 1
    }

    public sealed class NetworkBucketPolicy
    {
        public int MaxConcurrency { get; private set; }
        public long MinimumIntervalMs { get; private set; }
        public NetworkSpacingMode SpacingMode { get; private set; }
        public int MaxRequestsPerWindow { get; private set; }
        public long WindowMs { get; private set; }

        public NetworkBucketPolicy(
            int maxConcurrency,
            long minimumIntervalMs,
            NetworkSpacingMode spacingMode,
            int maxRequestsPerWindow,
            long windowMs)
        {
            if (maxConcurrency < 0) throw new ArgumentOutOfRangeException("maxConcurrency");
            if (minimumIntervalMs < 0) throw new ArgumentOutOfRangeException("minimumIntervalMs");
            if (maxRequestsPerWindow < 0) throw new ArgumentOutOfRangeException("maxRequestsPerWindow");
            if (windowMs < 0) throw new ArgumentOutOfRangeException("windowMs");

            MaxConcurrency = maxConcurrency;
            MinimumIntervalMs = minimumIntervalMs;
            SpacingMode = spacingMode;
            MaxRequestsPerWindow = maxRequestsPerWindow;
            WindowMs = windowMs;
        }
    }

    public sealed class NetworkBucketRequest
    {
        public string BucketId { get; private set; }
        public NetworkBucketPolicy Policy { get; private set; }

        public NetworkBucketRequest(string bucketId, NetworkBucketPolicy policy)
        {
            if (string.IsNullOrWhiteSpace(bucketId)) throw new ArgumentException("BucketId cannot be empty.", "bucketId");
            BucketId = bucketId;
            Policy = policy ?? new NetworkBucketPolicy(0, 0, NetworkSpacingMode.CompletionToStart, 0, 0);
        }
    }

    public sealed class NetworkLeaseResult
    {
        public bool Granted { get; private set; }
        public string LeaseId { get; private set; }
        public long ExpiresAtMonotonicMs { get; private set; }
        public long RetryAfterMs { get; private set; }
        public long OtherDelayMs { get; private set; }
        public string BlockingBucketId { get; private set; }
        public bool IsCooldown { get; private set; }
        public long CooldownRemainingMs { get; private set; }
        public bool IsWorkerRevoked { get; private set; }

        public static NetworkLeaseResult CreateGranted(string leaseId, long expiresAtMonotonicMs)
        {
            return new NetworkLeaseResult
            {
                Granted = true,
                LeaseId = leaseId,
                ExpiresAtMonotonicMs = expiresAtMonotonicMs,
                RetryAfterMs = 0,
                OtherDelayMs = 0,
                BlockingBucketId = null,
                IsCooldown = false,
                CooldownRemainingMs = 0,
                IsWorkerRevoked = false
            };
        }

        public static NetworkLeaseResult CreateDenied(
            long retryAfterMs,
            long otherDelayMs,
            string blockingBucketId,
            bool isCooldown,
            long cooldownRemainingMs)
        {
            return new NetworkLeaseResult
            {
                Granted = false,
                LeaseId = null,
                ExpiresAtMonotonicMs = 0,
                RetryAfterMs = retryAfterMs < 0 ? 0 : retryAfterMs,
                OtherDelayMs = otherDelayMs < 0 ? 0 : otherDelayMs,
                BlockingBucketId = blockingBucketId,
                IsCooldown = isCooldown,
                CooldownRemainingMs = cooldownRemainingMs < 0 ? 0 : cooldownRemainingMs,
                IsWorkerRevoked = false
            };
        }

        public static NetworkLeaseResult CreateRevoked(string workerInstanceId)
        {
            return new NetworkLeaseResult
            {
                Granted = false,
                LeaseId = null,
                ExpiresAtMonotonicMs = 0,
                RetryAfterMs = 0,
                OtherDelayMs = 0,
                BlockingBucketId = workerInstanceId,
                IsCooldown = false,
                CooldownRemainingMs = 0,
                IsWorkerRevoked = true
            };
        }
    }

    public sealed class NetworkBucketSnapshot
    {
        public string BucketId { get; private set; }
        public int ActiveLeases { get; private set; }
        public long CooldownRemainingMs { get; private set; }
        public long SpacingRemainingMs { get; private set; }
        public int WindowRequestCount { get; private set; }

        public NetworkBucketSnapshot(
            string bucketId,
            int activeLeases,
            long cooldownRemainingMs,
            long spacingRemainingMs,
            int windowRequestCount)
        {
            BucketId = bucketId;
            ActiveLeases = activeLeases;
            CooldownRemainingMs = cooldownRemainingMs;
            SpacingRemainingMs = spacingRemainingMs;
            WindowRequestCount = windowRequestCount;
        }
    }

    public class NetworkRateLimitException : InvalidOperationException
    {
        public int? StatusCode { get; private set; }
        public double? RetryAfterSeconds { get; private set; }
        public DateTimeOffset? ResetUtc { get; private set; }
        public string Resource { get; private set; }
        public string BucketId { get; private set; }
        public bool IsSecondaryRateLimit { get; private set; }
        public bool ExceededWaitCap { get; private set; }
        public string Reason { get; private set; }

        public NetworkRateLimitException(
            string message,
            Exception innerException,
            int? statusCode,
            double? retryAfterSeconds,
            DateTimeOffset? resetUtc,
            string resource,
            string bucketId,
            bool isSecondaryRateLimit,
            bool exceededWaitCap,
            string reason)
            : base(message, innerException)
        {
            StatusCode = statusCode;
            RetryAfterSeconds = retryAfterSeconds;
            ResetUtc = resetUtc;
            Resource = resource;
            BucketId = bucketId;
            IsSecondaryRateLimit = isSecondaryRateLimit;
            ExceededWaitCap = exceededWaitCap;
            Reason = reason;
        }
    }

    public static class RetryAfterParser
    {
        public static double? TryParseRetryAfterSeconds(string headerValue, DateTimeOffset utcNow)
        {
            if (string.IsNullOrWhiteSpace(headerValue)) return null;
            string trimmed = headerValue.Trim();

            bool allDigits = true;
            int dotCount = 0;
            for (int i = 0; i < trimmed.Length; i++)
            {
                char c = trimmed[i];
                if (c == '.')
                {
                    dotCount++;
                    if (dotCount > 1) { allDigits = false; break; }
                }
                else if (c < '0' || c > '9')
                {
                    allDigits = false;
                    break;
                }
            }

            if (allDigits && trimmed != ".")
            {
                double parsed;
                if (double.TryParse(trimmed, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out parsed))
                {
                    if (!double.IsFinite(parsed)) return double.MaxValue;
                    return parsed >= 0.0 ? parsed : (double?)null;
                }
                return double.MaxValue;
            }

            DateTimeOffset retryAt;
            DateTimeStyles styles = DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal;
            if (DateTimeOffset.TryParse(trimmed, CultureInfo.InvariantCulture, styles, out retryAt))
            {
                double delta = Math.Ceiling((retryAt - utcNow).TotalSeconds);
                return delta < 0.0 ? 0.0 : delta;
            }

            return null;
        }

        public static double? TryParseUnixResetSeconds(string headerValue, DateTimeOffset utcNow)
        {
            if (string.IsNullOrWhiteSpace(headerValue)) return null;
            string trimmed = headerValue.Trim();
            long epochSeconds;
            if (!long.TryParse(trimmed, NumberStyles.None, CultureInfo.InvariantCulture, out epochSeconds))
            {
                return null;
            }
            try
            {
                DateTimeOffset resetAt = DateTimeOffset.FromUnixTimeSeconds(epochSeconds);
                double delta = Math.Ceiling((resetAt - utcNow).TotalSeconds);
                return delta < 0.0 ? 0.0 : delta;
            }
            catch (ArgumentOutOfRangeException)
            {
                return null;
            }
        }

        public static bool TestRetryDelayBudget(
            double delaySeconds,
            double usedSeconds,
            double maximumSeconds,
            double maximumTotalSeconds)
        {
            return double.IsFinite(delaySeconds)
                && double.IsFinite(usedSeconds)
                && delaySeconds >= 0.0
                && usedSeconds >= 0.0
                && delaySeconds <= maximumSeconds
                && delaySeconds <= (maximumTotalSeconds - usedSeconds);
        }
    }

    public sealed class NetworkRateLimiter
    {
        private sealed class BucketState
        {
            public readonly string BucketId;
            public int ActiveLeases;
            public long CooldownUntilMs;
            public long NextAllowedMs;
            public long WindowMs;
            public readonly Queue<long> WindowTimestamps = new Queue<long>();

            public BucketState(string bucketId)
            {
                BucketId = bucketId;
                CooldownUntilMs = long.MinValue;
                NextAllowedMs = long.MinValue;
                WindowMs = 0;
            }
        }

        private sealed class LeasedBucketRecord
        {
            public readonly BucketState State;
            public readonly NetworkBucketPolicy Policy;

            public LeasedBucketRecord(BucketState state, NetworkBucketPolicy policy)
            {
                State = state;
                Policy = policy;
            }
        }

        private sealed class ActiveLease
        {
            public readonly string LeaseId;
            public readonly string WorkerInstanceId;
            public readonly long ExpiresAtMs;
            public readonly List<LeasedBucketRecord> Buckets;

            public ActiveLease(
                string leaseId,
                string workerInstanceId,
                long expiresAtMs,
                List<LeasedBucketRecord> buckets)
            {
                LeaseId = leaseId;
                WorkerInstanceId = workerInstanceId;
                ExpiresAtMs = expiresAtMs;
                Buckets = buckets;
            }
        }

        private const double MaxCooldownSecondsClamp = 86400000.0; // 1000 days in seconds, avoids long overflow.

        private readonly object _sync = new object();
        private readonly INetworkClock _clock;
        private readonly long _defaultPollIntervalMs;
        private readonly Dictionary<string, BucketState> _buckets = new Dictionary<string, BucketState>(StringComparer.Ordinal);
        private readonly Dictionary<string, ActiveLease> _leases = new Dictionary<string, ActiveLease>(StringComparer.Ordinal);
        private readonly HashSet<string> _revokedWorkers = new HashSet<string>(StringComparer.Ordinal);

        public NetworkRateLimiter()
            : this(new SystemNetworkClock(), 100)
        {
        }

        public NetworkRateLimiter(INetworkClock clock, long defaultPollIntervalMs)
        {
            _clock = clock ?? throw new ArgumentNullException("clock");
            _defaultPollIntervalMs = defaultPollIntervalMs > 0 ? defaultPollIntervalMs : 100;
        }

        public INetworkClock Clock { get { return _clock; } }

        private static long SaturatingAdd(long a, long b)
        {
            if (b > 0 && a > long.MaxValue - b) return long.MaxValue;
            if (b < 0 && a < long.MinValue - b) return long.MinValue;
            return a + b;
        }

        private BucketState GetOrCreateBucketLocked(string bucketId)
        {
            BucketState state;
            if (!_buckets.TryGetValue(bucketId, out state))
            {
                state = new BucketState(bucketId);
                _buckets[bucketId] = state;
            }
            return state;
        }

        private static NetworkBucketPolicy MergePolicy(string bucketId, NetworkBucketPolicy a, NetworkBucketPolicy b)
        {
            int maxConcurrency;
            if (a.MaxConcurrency == 0) maxConcurrency = b.MaxConcurrency;
            else if (b.MaxConcurrency == 0) maxConcurrency = a.MaxConcurrency;
            else maxConcurrency = Math.Min(a.MaxConcurrency, b.MaxConcurrency);

            long minInterval = Math.Max(a.MinimumIntervalMs, b.MinimumIntervalMs);
            NetworkSpacingMode spacingMode;
            if (a.MinimumIntervalMs > 0 && b.MinimumIntervalMs == 0)
            {
                spacingMode = a.SpacingMode;
            }
            else if (b.MinimumIntervalMs > 0 && a.MinimumIntervalMs == 0)
            {
                spacingMode = b.SpacingMode;
            }
            else if (a.MinimumIntervalMs > 0 && b.MinimumIntervalMs > 0 && a.SpacingMode != b.SpacingMode)
            {
                throw new ArgumentException("Incompatible spacing modes for duplicate bucket '" + bucketId + "'.");
            }
            else
            {
                spacingMode = a.SpacingMode;
            }

            if (a.WindowMs > 0 && b.WindowMs > 0 && a.WindowMs != b.WindowMs)
            {
                throw new ArgumentException("Incompatible rolling window durations for duplicate bucket '" + bucketId + "'.");
            }

            int maxReq;
            if (a.MaxRequestsPerWindow == 0) maxReq = b.MaxRequestsPerWindow;
            else if (b.MaxRequestsPerWindow == 0) maxReq = a.MaxRequestsPerWindow;
            else maxReq = Math.Min(a.MaxRequestsPerWindow, b.MaxRequestsPerWindow);

            long windowMs = Math.Max(a.WindowMs, b.WindowMs);
            return new NetworkBucketPolicy(maxConcurrency, minInterval, spacingMode, maxReq, windowMs);
        }

        private static void PruneWindowLocked(BucketState state, long nowMs, long windowMs)
        {
            if (windowMs <= 0 || state.WindowTimestamps.Count == 0) return;
            long cutoff = nowMs > long.MinValue + windowMs ? (nowMs - windowMs) : long.MinValue;
            while (state.WindowTimestamps.Count > 0 && state.WindowTimestamps.Peek() <= cutoff)
            {
                state.WindowTimestamps.Dequeue();
            }
        }

        private void ReleaseLeaseLocked(ActiveLease lease, long nowMs, bool applyCompletionSpacing)
        {
            for (int i = 0; i < lease.Buckets.Count; i++)
            {
                LeasedBucketRecord entry = lease.Buckets[i];
                if (entry.State.ActiveLeases > 0)
                {
                    entry.State.ActiveLeases--;
                }
                if (applyCompletionSpacing
                    && entry.Policy.SpacingMode == NetworkSpacingMode.CompletionToStart
                    && entry.Policy.MinimumIntervalMs > 0)
                {
                    long candidate = SaturatingAdd(nowMs, entry.Policy.MinimumIntervalMs);
                    if (candidate > entry.State.NextAllowedMs)
                    {
                        entry.State.NextAllowedMs = candidate;
                    }
                }
            }
        }

        private void PruneExpiredLeasesLocked(long nowMs)
        {
            if (_leases.Count == 0) return;
            List<string> expired = null;
            foreach (KeyValuePair<string, ActiveLease> kvp in _leases)
            {
                if (nowMs >= kvp.Value.ExpiresAtMs)
                {
                    if (expired == null) expired = new List<string>();
                    expired.Add(kvp.Key);
                }
            }
            if (expired == null) return;
            for (int i = 0; i < expired.Count; i++)
            {
                ActiveLease lease;
                if (_leases.TryGetValue(expired[i], out lease))
                {
                    _leases.Remove(expired[i]);
                    ReleaseLeaseLocked(lease, nowMs, true);
                }
            }
        }

        private void ApplyCooldownLocked(string[] bucketIds, double cooldownSeconds, long nowMs)
        {
            if (bucketIds == null || bucketIds.Length == 0) return;
            if (double.IsNaN(cooldownSeconds) || cooldownSeconds <= 0.0) return;

            double clampedSeconds = double.IsInfinity(cooldownSeconds) || cooldownSeconds > MaxCooldownSecondsClamp
                ? MaxCooldownSecondsClamp
                : cooldownSeconds;
            long deltaMs = (long)Math.Ceiling(clampedSeconds * 1000.0);
            if (deltaMs <= 0) return;
            long candidate = SaturatingAdd(nowMs, deltaMs);

            for (int i = 0; i < bucketIds.Length; i++)
            {
                string id = bucketIds[i];
                if (string.IsNullOrWhiteSpace(id)) continue;
                BucketState state = GetOrCreateBucketLocked(id);
                if (candidate > state.CooldownUntilMs)
                {
                    state.CooldownUntilMs = candidate;
                }
            }
        }

        public NetworkLeaseResult TryAcquire(
            NetworkBucketRequest[] requests,
            string workerInstanceId,
            long leaseDurationMs)
        {
            if (leaseDurationMs <= 0) throw new ArgumentOutOfRangeException("leaseDurationMs");

            Dictionary<string, NetworkBucketPolicy> merged = new Dictionary<string, NetworkBucketPolicy>(StringComparer.Ordinal);
            if (requests != null)
            {
                for (int i = 0; i < requests.Length; i++)
                {
                    NetworkBucketRequest req = requests[i];
                    if (req == null) continue;
                    NetworkBucketPolicy existing;
                    if (merged.TryGetValue(req.BucketId, out existing))
                    {
                        merged[req.BucketId] = MergePolicy(req.BucketId, existing, req.Policy);
                    }
                    else
                    {
                        merged[req.BucketId] = req.Policy;
                    }
                }
            }

            List<string> orderedIds = new List<string>(merged.Keys);
            orderedIds.Sort(StringComparer.Ordinal);

            lock (_sync)
            {
                long nowMs = _clock.MonotonicMilliseconds;
                PruneExpiredLeasesLocked(nowMs);

                if (!string.IsNullOrWhiteSpace(workerInstanceId) && _revokedWorkers.Contains(workerInstanceId))
                {
                    return NetworkLeaseResult.CreateRevoked(workerInstanceId);
                }

                if (orderedIds.Count == 0)
                {
                    string emptyId = Guid.NewGuid().ToString("N");
                    return NetworkLeaseResult.CreateGranted(emptyId, SaturatingAdd(nowMs, leaseDurationMs));
                }

                long maxCooldownMs = 0;
                string cooldownBucket = null;
                long maxOtherDelayMs = 0;
                string otherBlockingBucket = null;
                bool blocked = false;

                // Phase A: verify ALL requested buckets atomically before reserving anything.
                for (int i = 0; i < orderedIds.Count; i++)
                {
                    string bucketId = orderedIds[i];
                    NetworkBucketPolicy policy = merged[bucketId];
                    BucketState state = GetOrCreateBucketLocked(bucketId);

                    if (state.CooldownUntilMs > nowMs)
                    {
                        long rem = state.CooldownUntilMs - nowMs;
                        blocked = true;
                        if (rem > maxCooldownMs)
                        {
                            maxCooldownMs = rem;
                            cooldownBucket = bucketId;
                        }
                    }

                    if (policy.MaxConcurrency > 0 && state.ActiveLeases >= policy.MaxConcurrency)
                    {
                        blocked = true;
                        if (_defaultPollIntervalMs > maxOtherDelayMs)
                        {
                            maxOtherDelayMs = _defaultPollIntervalMs;
                            otherBlockingBucket = bucketId;
                        }
                    }

                    if (state.NextAllowedMs > nowMs)
                    {
                        long rem = state.NextAllowedMs - nowMs;
                        blocked = true;
                        if (rem > maxOtherDelayMs)
                        {
                            maxOtherDelayMs = rem;
                            otherBlockingBucket = bucketId;
                        }
                    }

                    if (policy.MaxRequestsPerWindow > 0 && policy.WindowMs > 0)
                    {
                        if (state.WindowMs > 0 && state.WindowMs != policy.WindowMs)
                        {
                            throw new ArgumentException("Incompatible rolling window duration for bucket '" + bucketId + "'.");
                        }
                        state.WindowMs = policy.WindowMs;
                        PruneWindowLocked(state, nowMs, policy.WindowMs);
                        if (state.WindowTimestamps.Count >= policy.MaxRequestsPerWindow)
                        {
                            long oldest = state.WindowTimestamps.Peek();
                            long expiresAt = SaturatingAdd(oldest, policy.WindowMs);
                            long rem = expiresAt > nowMs ? (expiresAt - nowMs) : 1;
                            blocked = true;
                            if (rem > maxOtherDelayMs)
                            {
                                maxOtherDelayMs = rem;
                                otherBlockingBucket = bucketId;
                            }
                        }
                    }
                }

                if (blocked)
                {
                    long retryAfterMs = Math.Max(maxCooldownMs, maxOtherDelayMs);
                    bool isCooldown = maxCooldownMs > 0;
                    string blockingBucket = isCooldown ? cooldownBucket : otherBlockingBucket;
                    return NetworkLeaseResult.CreateDenied(retryAfterMs, maxOtherDelayMs, blockingBucket, isCooldown, maxCooldownMs);
                }

                // Phase B: atomically reserve ALL requested buckets.
                List<LeasedBucketRecord> leasedBuckets = new List<LeasedBucketRecord>(orderedIds.Count);
                for (int i = 0; i < orderedIds.Count; i++)
                {
                    string bucketId = orderedIds[i];
                    NetworkBucketPolicy policy = merged[bucketId];
                    BucketState state = GetOrCreateBucketLocked(bucketId);

                    state.ActiveLeases++;
                    if (policy.MaxRequestsPerWindow > 0 && policy.WindowMs > 0)
                    {
                        state.WindowMs = policy.WindowMs;
                        state.WindowTimestamps.Enqueue(nowMs);
                    }
                    if (policy.SpacingMode == NetworkSpacingMode.StartToStart && policy.MinimumIntervalMs > 0)
                    {
                        long candidate = SaturatingAdd(nowMs, policy.MinimumIntervalMs);
                        if (candidate > state.NextAllowedMs)
                        {
                            state.NextAllowedMs = candidate;
                        }
                    }
                    leasedBuckets.Add(new LeasedBucketRecord(state, policy));
                }

                string leaseId = Guid.NewGuid().ToString("N");
                long leaseExpiresAtMs = SaturatingAdd(nowMs, leaseDurationMs);
                string owner = string.IsNullOrWhiteSpace(workerInstanceId) ? "default" : workerInstanceId;
                _leases[leaseId] = new ActiveLease(leaseId, owner, leaseExpiresAtMs, leasedBuckets);
                return NetworkLeaseResult.CreateGranted(leaseId, leaseExpiresAtMs);
            }
        }

        public bool CompleteAttempt(
            string leaseId,
            string[] cooldownBucketIds,
            double? cooldownSeconds,
            bool recordCompletionSpacing)
        {
            lock (_sync)
            {
                long nowMs = _clock.MonotonicMilliseconds;
                PruneExpiredLeasesLocked(nowMs);

                bool released = false;
                if (!string.IsNullOrWhiteSpace(leaseId))
                {
                    ActiveLease lease;
                    if (_leases.TryGetValue(leaseId, out lease))
                    {
                        _leases.Remove(leaseId);
                        ReleaseLeaseLocked(lease, nowMs, recordCompletionSpacing);
                        released = true;
                    }
                }

                if (cooldownSeconds.HasValue && cooldownSeconds.Value > 0.0)
                {
                    ApplyCooldownLocked(cooldownBucketIds, cooldownSeconds.Value, nowMs);
                }

                return released;
            }
        }

        public void ReportCooldown(string[] bucketIds, double cooldownSeconds)
        {
            lock (_sync)
            {
                long nowMs = _clock.MonotonicMilliseconds;
                PruneExpiredLeasesLocked(nowMs);
                ApplyCooldownLocked(bucketIds, cooldownSeconds, nowMs);
            }
        }

        public int ReclaimWorker(string workerInstanceId)
        {
            if (string.IsNullOrWhiteSpace(workerInstanceId)) return 0;
            lock (_sync)
            {
                long nowMs = _clock.MonotonicMilliseconds;
                PruneExpiredLeasesLocked(nowMs);
                _revokedWorkers.Add(workerInstanceId);

                List<string> toReclaim = null;
                foreach (KeyValuePair<string, ActiveLease> kvp in _leases)
                {
                    if (string.Equals(kvp.Value.WorkerInstanceId, workerInstanceId, StringComparison.Ordinal))
                    {
                        if (toReclaim == null) toReclaim = new List<string>();
                        toReclaim.Add(kvp.Key);
                    }
                }

                if (toReclaim == null) return 0;
                for (int i = 0; i < toReclaim.Count; i++)
                {
                    ActiveLease lease;
                    if (_leases.TryGetValue(toReclaim[i], out lease))
                    {
                        _leases.Remove(toReclaim[i]);
                        ReleaseLeaseLocked(lease, nowMs, true);
                    }
                }
                return toReclaim.Count;
            }
        }

        public bool IsWorkerRevoked(string workerInstanceId)
        {
            if (string.IsNullOrWhiteSpace(workerInstanceId)) return false;
            lock (_sync)
            {
                return _revokedWorkers.Contains(workerInstanceId);
            }
        }

        public NetworkBucketSnapshot GetBucketSnapshot(string bucketId)
        {
            if (string.IsNullOrWhiteSpace(bucketId)) throw new ArgumentException("BucketId cannot be empty.", "bucketId");
            lock (_sync)
            {
                long nowMs = _clock.MonotonicMilliseconds;
                PruneExpiredLeasesLocked(nowMs);

                BucketState state;
                if (!_buckets.TryGetValue(bucketId, out state))
                {
                    return new NetworkBucketSnapshot(bucketId, 0, 0, 0, 0);
                }

                if (state.WindowMs > 0)
                {
                    PruneWindowLocked(state, nowMs, state.WindowMs);
                }

                long cooldownRem = state.CooldownUntilMs > nowMs ? (state.CooldownUntilMs - nowMs) : 0;
                long spacingRem = state.NextAllowedMs > nowMs ? (state.NextAllowedMs - nowMs) : 0;
                return new NetworkBucketSnapshot(
                    bucketId,
                    state.ActiveLeases,
                    cooldownRem,
                    spacingRem,
                    state.WindowTimestamps.Count);
            }
        }
    }
}
