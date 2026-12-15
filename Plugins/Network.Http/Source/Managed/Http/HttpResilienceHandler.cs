// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Dumplings.Networking
{
    public interface INetworkAdmissionBackend
    {
        INetworkClock Clock { get; }

        NetworkLeaseResult TryAcquire(
            NetworkBucketRequest[] buckets,
            string workerInstanceId,
            long leaseDurationMs,
            CancellationToken cancellationToken);

        Task<NetworkLeaseResult> TryAcquireAsync(
            NetworkBucketRequest[] buckets,
            string workerInstanceId,
            long leaseDurationMs,
            CancellationToken cancellationToken);

        bool CompleteAttempt(
            string leaseId,
            string[] cooldownBucketIds,
            double? cooldownSeconds,
            bool recordCompletionSpacing);

        Task<bool> CompleteAttemptAsync(
            string leaseId,
            string[] cooldownBucketIds,
            double? cooldownSeconds,
            bool recordCompletionSpacing);

        void ReportCooldown(string[] bucketIds, double cooldownSeconds);

        Task ReportCooldownAsync(string[] bucketIds, double cooldownSeconds);
    }

    public sealed class LocalNetworkAdmissionBackend : INetworkAdmissionBackend
    {
        private readonly NetworkRateLimiter _limiter;

        public LocalNetworkAdmissionBackend(NetworkRateLimiter limiter)
        {
            _limiter = limiter ?? throw new ArgumentNullException("limiter");
        }

        public NetworkRateLimiter Limiter
        {
            get { return _limiter; }
        }

        public INetworkClock Clock
        {
            get { return _limiter.Clock; }
        }

        public NetworkLeaseResult TryAcquire(
            NetworkBucketRequest[] buckets,
            string workerInstanceId,
            long leaseDurationMs,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return _limiter.TryAcquire(buckets, workerInstanceId, leaseDurationMs);
        }

        public Task<NetworkLeaseResult> TryAcquireAsync(
            NetworkBucketRequest[] buckets,
            string workerInstanceId,
            long leaseDurationMs,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return Task.FromResult(_limiter.TryAcquire(buckets, workerInstanceId, leaseDurationMs));
        }

        public bool CompleteAttempt(
            string leaseId,
            string[] cooldownBucketIds,
            double? cooldownSeconds,
            bool recordCompletionSpacing)
        {
            return _limiter.CompleteAttempt(leaseId, cooldownBucketIds, cooldownSeconds, recordCompletionSpacing);
        }

        public Task<bool> CompleteAttemptAsync(
            string leaseId,
            string[] cooldownBucketIds,
            double? cooldownSeconds,
            bool recordCompletionSpacing)
        {
            return Task.FromResult(_limiter.CompleteAttempt(leaseId, cooldownBucketIds, cooldownSeconds, recordCompletionSpacing));
        }

        public void ReportCooldown(string[] bucketIds, double cooldownSeconds)
        {
            _limiter.ReportCooldown(bucketIds, cooldownSeconds);
        }

        public Task ReportCooldownAsync(string[] bucketIds, double cooldownSeconds)
        {
            _limiter.ReportCooldown(bucketIds, cooldownSeconds);
            return Task.CompletedTask;
        }
    }

    public sealed class CoordinatorPipeAdmissionBackend : INetworkAdmissionBackend
    {
        private const int MaxFrameChars = 4 * 1024 * 1024;
        private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);

        private readonly string _pipeName;
        private readonly string _authToken;
        private readonly int _rpcTimeoutMs;
        private readonly INetworkClock _clock;

        public CoordinatorPipeAdmissionBackend(
            string pipeName,
            string authToken,
            int rpcTimeoutMilliseconds = 15000,
            INetworkClock clock = null)
        {
            if (string.IsNullOrWhiteSpace(pipeName)) throw new ArgumentException("A coordinator pipe name is required.", "pipeName");
            if (string.IsNullOrWhiteSpace(authToken)) throw new ArgumentException("A coordinator auth token is required.", "authToken");
            _pipeName = pipeName;
            _authToken = authToken;
            _rpcTimeoutMs = rpcTimeoutMilliseconds > 0 ? rpcTimeoutMilliseconds : 15000;
            _clock = clock ?? new SystemNetworkClock();
        }

        public INetworkClock Clock
        {
            get { return _clock; }
        }

        private static string SerializeTryAcquireParams(NetworkBucketRequest[] buckets, string workerInstanceId, long leaseDurationMs)
        {
            using (MemoryStream ms = new MemoryStream())
            {
                using (Utf8JsonWriter jw = new Utf8JsonWriter(ms))
                {
                    jw.WriteStartObject();
                    jw.WritePropertyName("Buckets");
                    jw.WriteStartArray();
                    if (buckets != null)
                    {
                        for (int i = 0; i < buckets.Length; i++)
                        {
                            NetworkBucketRequest req = buckets[i];
                            jw.WriteStartObject();
                            jw.WriteString("BucketId", req.BucketId);
                            jw.WriteNumber("MaxConcurrency", req.Policy.MaxConcurrency);
                            jw.WriteNumber("MinimumIntervalMs", req.Policy.MinimumIntervalMs);
                            jw.WriteString("SpacingMode", req.Policy.SpacingMode.ToString());
                            jw.WriteNumber("MaxRequestsPerWindow", req.Policy.MaxRequestsPerWindow);
                            jw.WriteNumber("WindowMs", req.Policy.WindowMs);
                            jw.WriteEndObject();
                        }
                    }
                    jw.WriteEndArray();
                    jw.WriteString("WorkerInstanceId", workerInstanceId);
                    jw.WriteNumber("LeaseDurationMs", leaseDurationMs);
                    jw.WriteEndObject();
                }
                return Utf8NoBom.GetString(ms.ToArray());
            }
        }

        private static string SerializeCompleteAttemptParams(
            string leaseId,
            string[] cooldownBucketIds,
            double? cooldownSeconds,
            bool recordCompletionSpacing)
        {
            using (MemoryStream ms = new MemoryStream())
            {
                using (Utf8JsonWriter jw = new Utf8JsonWriter(ms))
                {
                    jw.WriteStartObject();
                    if (leaseId == null)
                    {
                        jw.WriteNull("LeaseId");
                    }
                    else
                    {
                        jw.WriteString("LeaseId", leaseId);
                    }
                    jw.WritePropertyName("CooldownBucketIds");
                    jw.WriteStartArray();
                    if (cooldownBucketIds != null)
                    {
                        for (int i = 0; i < cooldownBucketIds.Length; i++)
                        {
                            if (!string.IsNullOrWhiteSpace(cooldownBucketIds[i]))
                            {
                                jw.WriteStringValue(cooldownBucketIds[i]);
                            }
                        }
                    }
                    jw.WriteEndArray();
                    if (cooldownSeconds.HasValue)
                    {
                        jw.WriteNumber("CooldownSeconds", cooldownSeconds.Value);
                    }
                    else
                    {
                        jw.WriteNull("CooldownSeconds");
                    }
                    jw.WriteBoolean("RecordCompletionSpacing", recordCompletionSpacing);
                    jw.WriteEndObject();
                }
                return Utf8NoBom.GetString(ms.ToArray());
            }
        }

        private static bool TryGetBool(JsonElement obj, string name, out bool value)
        {
            JsonElement el;
            if (obj.TryGetProperty(name, out el))
            {
                if (el.ValueKind == JsonValueKind.True) { value = true; return true; }
                if (el.ValueKind == JsonValueKind.False) { value = false; return true; }
            }
            value = false;
            return false;
        }

        private static long GetInt64OrDefault(JsonElement obj, string name, long defaultValue)
        {
            JsonElement el;
            if (obj.TryGetProperty(name, out el) && el.ValueKind == JsonValueKind.Number)
            {
                long v;
                if (el.TryGetInt64(out v)) return v;
                double d;
                if (el.TryGetDouble(out d) && double.IsFinite(d)) return (long)Math.Ceiling(d);
            }
            return defaultValue;
        }

        private static string GetStringOrNull(JsonElement obj, string name)
        {
            JsonElement el;
            if (obj.TryGetProperty(name, out el) && el.ValueKind == JsonValueKind.String)
            {
                return el.GetString();
            }
            return null;
        }

        private static NetworkLeaseResult ParseLeaseResult(string resultJson, string workerInstanceId)
        {
            if (string.IsNullOrWhiteSpace(resultJson))
            {
                throw new InvalidOperationException("Coordinator RPC 'network.ratelimit.try-acquire' returned an empty response.");
            }
            using (JsonDocument doc = JsonDocument.Parse(resultJson))
            {
                JsonElement root = doc.RootElement;
                bool revoked;
                if (TryGetBool(root, "IsWorkerRevoked", out revoked) && revoked)
                {
                    return NetworkLeaseResult.CreateRevoked(workerInstanceId);
                }
                bool granted;
                if (TryGetBool(root, "Granted", out granted) && granted)
                {
                    string leaseId = GetStringOrNull(root, "LeaseId");
                    long expiresAt = GetInt64OrDefault(root, "ExpiresAtMonotonicMs", 0L);
                    return NetworkLeaseResult.CreateGranted(leaseId, expiresAt);
                }
                bool isCooldown;
                TryGetBool(root, "IsCooldown", out isCooldown);
                long retryAfterMs = GetInt64OrDefault(root, "RetryAfterMs", 100L);
                long otherDelayMs = GetInt64OrDefault(root, "OtherDelayMs", retryAfterMs);
                long cooldownRemainingMs = GetInt64OrDefault(root, "CooldownRemainingMs", 0L);
                string blockingBucket = GetStringOrNull(root, "BlockingBucketId");
                return NetworkLeaseResult.CreateDenied(retryAfterMs, otherDelayMs, blockingBucket, isCooldown, cooldownRemainingMs);
            }
        }

        private static bool ParseReleasedResult(string resultJson)
        {
            if (string.IsNullOrWhiteSpace(resultJson)) return false;
            using (JsonDocument doc = JsonDocument.Parse(resultJson))
            {
                bool released;
                return TryGetBool(doc.RootElement, "Released", out released) && released;
            }
        }

        private static async Task<string> ReadBoundedLineAsync(StreamReader reader, int maxChars, CancellationToken ct)
        {
            StringBuilder sb = new StringBuilder();
            char[] buf = new char[1];
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                int read = await reader.ReadAsync(buf.AsMemory(0, 1), ct).ConfigureAwait(false);
                if (read == 0)
                {
                    if (sb.Length == 0) return null;
                    throw new InvalidDataException("Truncated coordinator IPC response frame.");
                }
                char c = buf[0];
                if (c == '\n')
                {
                    if (sb.Length > 0 && sb[sb.Length - 1] == '\r') sb.Length--;
                    return sb.ToString();
                }
                if (sb.Length >= maxChars)
                {
                    throw new InvalidOperationException("Coordinator IPC response frame exceeded maximum allowed size.");
                }
                sb.Append(c);
            }
        }

        private string BuildEnvelope(string method, string paramsJson)
        {
            using (MemoryStream ms = new MemoryStream())
            {
                using (Utf8JsonWriter jw = new Utf8JsonWriter(ms))
                {
                    jw.WriteStartObject();
                    jw.WriteString("token", _authToken);
                    jw.WriteString("method", method);
                    jw.WriteNumber("timeoutMs", _rpcTimeoutMs);
                    if (paramsJson != null) jw.WriteString("paramsJson", paramsJson);
                    jw.WriteEndObject();
                }
                return Utf8NoBom.GetString(ms.ToArray());
            }
        }

        private static string UnwrapRpcResponse(string method, string responseLine)
        {
            if (string.IsNullOrEmpty(responseLine))
            {
                throw new InvalidOperationException("Coordinator IPC closed connection without responding to method '" + method + "'.");
            }
            using (JsonDocument doc = JsonDocument.Parse(responseLine))
            {
                JsonElement root = doc.RootElement;
                JsonElement okEl;
                bool ok = root.TryGetProperty("ok", out okEl) && okEl.ValueKind == JsonValueKind.True;
                if (!ok)
                {
                    string err = GetStringOrNull(root, "error") ?? ("Coordinator RPC method '" + method + "' failed.");
                    if (err.IndexOf("Unknown coordinator RPC method '" + method + "'", StringComparison.Ordinal) >= 0)
                    {
                        throw new InvalidOperationException(
                            "Coordinator RPC method '" + method + "' is not registered. Include '- id: Network.Http' (name: Network.Http) in the preset when using Process worker isolation with rate-limited HTTP plugins.");
                    }
                    throw new InvalidOperationException(err);
                }
                return GetStringOrNull(root, "resultJson");
            }
        }

        private async Task<string> SendRpcAsync(
            string method,
            string paramsJson,
            CancellationToken cancellationToken,
            bool finishReceiveAfterSend)
        {
            cancellationToken.ThrowIfCancellationRequested();

            using (CancellationTokenSource timeoutCts = new CancellationTokenSource(_rpcTimeoutMs))
            using (CancellationTokenSource connectCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, timeoutCts.Token))
            using (NamedPipeClientStream client = new NamedPipeClientStream(".", _pipeName, PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly))
            {
                try
                {
                    await client.ConnectAsync(_rpcTimeoutMs, connectCts.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception ex) when (ex is TimeoutException || ex is OperationCanceledException)
                {
                    throw new TimeoutException(
                        "Timed out connecting to coordinator IPC pipe for method '" + method + "' after " + _rpcTimeoutMs + " ms.",
                        ex);
                }

                string frame = BuildEnvelope(method, paramsJson);
                using (StreamWriter writer = new StreamWriter(client, Utf8NoBom, 4096, true) { NewLine = "\n", AutoFlush = true })
                using (StreamReader reader = new StreamReader(client, Utf8NoBom, false, 4096, true))
                {
                    try
                    {
                        await writer.WriteLineAsync(frame.AsMemory(), connectCts.Token).ConfigureAwait(false);
                        await writer.FlushAsync(connectCts.Token).ConfigureAwait(false);
                    }
                    catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                    {
                        throw;
                    }
                    catch (OperationCanceledException ex)
                    {
                        throw new TimeoutException(
                            "Timed out sending coordinator IPC request for method '" + method + "' after " + _rpcTimeoutMs + " ms.",
                            ex);
                    }

                    // Once the request frame has been transmitted for lease acquisition, finish receiving the decision
                    // under the bounded RPC timeout so any lease granted after caller cancellation can be released cleanly.
                    CancellationToken receiveToken = finishReceiveAfterSend ? timeoutCts.Token : connectCts.Token;
                    try
                    {
                        string responseLine = await ReadBoundedLineAsync(reader, MaxFrameChars, receiveToken).ConfigureAwait(false);
                        return UnwrapRpcResponse(method, responseLine);
                    }
                    catch (OperationCanceledException) when (!finishReceiveAfterSend && cancellationToken.IsCancellationRequested)
                    {
                        throw;
                    }
                    catch (OperationCanceledException ex)
                    {
                        throw new TimeoutException(
                            "Timed out waiting for coordinator IPC response for method '" + method + "' after " + _rpcTimeoutMs + " ms.",
                            ex);
                    }
                }
            }
        }

        public NetworkLeaseResult TryAcquire(
            NetworkBucketRequest[] buckets,
            string workerInstanceId,
            long leaseDurationMs,
            CancellationToken cancellationToken)
        {
            return TryAcquireAsync(buckets, workerInstanceId, leaseDurationMs, cancellationToken).GetAwaiter().GetResult();
        }

        public async Task<NetworkLeaseResult> TryAcquireAsync(
            NetworkBucketRequest[] buckets,
            string workerInstanceId,
            long leaseDurationMs,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            string paramsJson = SerializeTryAcquireParams(buckets, workerInstanceId, leaseDurationMs);
            string resultJson = await SendRpcAsync("network.ratelimit.try-acquire", paramsJson, cancellationToken, true).ConfigureAwait(false);
            NetworkLeaseResult decision = ParseLeaseResult(resultJson, workerInstanceId);
            if (cancellationToken.IsCancellationRequested)
            {
                if (decision.Granted && !string.IsNullOrEmpty(decision.LeaseId))
                {
                    try
                    {
                        await CompleteAttemptAsync(decision.LeaseId, null, null, false).ConfigureAwait(false);
                    }
                    catch
                    {
                        // Best-effort immediate release on cancellation; lease expiry / worker exit reclaim remains defense-in-depth.
                    }
                }
                cancellationToken.ThrowIfCancellationRequested();
            }
            return decision;
        }

        public bool CompleteAttempt(
            string leaseId,
            string[] cooldownBucketIds,
            double? cooldownSeconds,
            bool recordCompletionSpacing)
        {
            return CompleteAttemptAsync(leaseId, cooldownBucketIds, cooldownSeconds, recordCompletionSpacing).GetAwaiter().GetResult();
        }

        public async Task<bool> CompleteAttemptAsync(
            string leaseId,
            string[] cooldownBucketIds,
            double? cooldownSeconds,
            bool recordCompletionSpacing)
        {
            string paramsJson = SerializeCompleteAttemptParams(leaseId, cooldownBucketIds, cooldownSeconds, recordCompletionSpacing);
            string resultJson = await SendRpcAsync("network.ratelimit.complete-attempt", paramsJson, CancellationToken.None, false).ConfigureAwait(false);
            return ParseReleasedResult(resultJson);
        }

        public void ReportCooldown(string[] bucketIds, double cooldownSeconds)
        {
            if (bucketIds == null || bucketIds.Length == 0 || !double.IsFinite(cooldownSeconds) || cooldownSeconds <= 0) return;
            CompleteAttempt(null, bucketIds, cooldownSeconds, false);
        }

        public async Task ReportCooldownAsync(string[] bucketIds, double cooldownSeconds)
        {
            if (bucketIds == null || bucketIds.Length == 0 || !double.IsFinite(cooldownSeconds) || cooldownSeconds <= 0) return;
            await CompleteAttemptAsync(null, bucketIds, cooldownSeconds, false).ConfigureAwait(false);
        }
    }

    public sealed class HttpResilienceOptions
    {
        public int MaxRetryCount { get; set; }
        public int RetryIntervalMs { get; set; }
        public int MaximumRetryDelaySeconds { get; set; }
        public int MaximumTotalRetryDelaySeconds { get; set; }
        public int PerHostMaxConcurrency { get; set; }
        public long PerHostMinimumIntervalMs { get; set; }
        public long LeaseDurationMs { get; set; }
        public string WorkerInstanceId { get; set; }
        public bool AllowAutoRedirect { get; set; }
        public int MaxAutomaticRedirections { get; set; }
        public bool BufferResponseContent { get; set; }
        public long MaxResponseContentBufferSize { get; set; }

        public HttpResilienceOptions()
        {
            MaxRetryCount = 2;
            RetryIntervalMs = 2000;
            MaximumRetryDelaySeconds = 30;
            MaximumTotalRetryDelaySeconds = 60;
            PerHostMaxConcurrency = 4;
            PerHostMinimumIntervalMs = 0;
            LeaseDurationMs = 180000;
            WorkerInstanceId = Guid.NewGuid().ToString("N");
            AllowAutoRedirect = true;
            MaxAutomaticRedirections = 50;
            BufferResponseContent = true;
            MaxResponseContentBufferSize = 1024L * 1024L;
        }

        public HttpResilienceOptions Clone()
        {
            return new HttpResilienceOptions
            {
                MaxRetryCount = MaxRetryCount < 0 ? 0 : MaxRetryCount,
                RetryIntervalMs = RetryIntervalMs < 0 ? 0 : RetryIntervalMs,
                MaximumRetryDelaySeconds = MaximumRetryDelaySeconds < 0 ? 0 : MaximumRetryDelaySeconds,
                MaximumTotalRetryDelaySeconds = MaximumTotalRetryDelaySeconds < 0 ? 0 : MaximumTotalRetryDelaySeconds,
                PerHostMaxConcurrency = PerHostMaxConcurrency < 0 ? 0 : PerHostMaxConcurrency,
                PerHostMinimumIntervalMs = PerHostMinimumIntervalMs < 0 ? 0 : PerHostMinimumIntervalMs,
                LeaseDurationMs = LeaseDurationMs > 0 ? LeaseDurationMs : 180000,
                WorkerInstanceId = string.IsNullOrWhiteSpace(WorkerInstanceId) ? Guid.NewGuid().ToString("N") : WorkerInstanceId,
                AllowAutoRedirect = AllowAutoRedirect,
                MaxAutomaticRedirections = MaxAutomaticRedirections < 0 ? 0 : MaxAutomaticRedirections,
                BufferResponseContent = BufferResponseContent,
                MaxResponseContentBufferSize = MaxResponseContentBufferSize > 0 ? MaxResponseContentBufferSize : (1024L * 1024L)
            };
        }
    }

    public sealed class HttpResilienceHandler : DelegatingHandler
    {
        private const string NonRetryableKey = "DumplingsNonRetryable";

        private sealed class RequestSnapshot
        {
            public HttpMethod Method;
            public Uri RequestUri;
            public Version Version;
            public HttpVersionPolicy VersionPolicy;
            public List<KeyValuePair<string, string[]>> Headers;
            public List<KeyValuePair<string, object>> Options;

            public static RequestSnapshot Capture(HttpRequestMessage source)
            {
                RequestSnapshot snap = new RequestSnapshot
                {
                    Method = source.Method,
                    RequestUri = source.RequestUri,
                    Version = source.Version,
                    VersionPolicy = source.VersionPolicy,
                    Headers = new List<KeyValuePair<string, string[]>>(),
                    Options = new List<KeyValuePair<string, object>>()
                };
                foreach (KeyValuePair<string, IEnumerable<string>> header in source.Headers)
                {
                    List<string> values = new List<string>();
                    foreach (string v in header.Value) values.Add(v);
                    snap.Headers.Add(new KeyValuePair<string, string[]>(header.Key, values.ToArray()));
                }
                IDictionary<string, object> sourceOptions = source.Options;
                foreach (KeyValuePair<string, object> option in sourceOptions)
                {
                    snap.Options.Add(option);
                }
                return snap;
            }

            public HttpRequestMessage BuildRequest(HttpMethod overrideMethod, Uri overrideUri, bool stripSensitiveHeaders)
            {
                HttpRequestMessage req = new HttpRequestMessage(overrideMethod ?? Method, overrideUri ?? RequestUri)
                {
                    Version = Version,
                    VersionPolicy = VersionPolicy
                };
                for (int i = 0; i < Headers.Count; i++)
                {
                    string key = Headers[i].Key;
                    if (stripSensitiveHeaders && IsSensitiveRedirectHeader(key))
                    {
                        continue;
                    }
                    req.Headers.TryAddWithoutValidation(key, Headers[i].Value);
                }
                IDictionary<string, object> targetOptions = req.Options;
                for (int i = 0; i < Options.Count; i++)
                {
                    targetOptions[Options[i].Key] = Options[i].Value;
                }
                return req;
            }

            private static bool IsSensitiveRedirectHeader(string headerName)
            {
                return string.Equals(headerName, "Authorization", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(headerName, "Proxy-Authorization", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(headerName, "Cookie", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(headerName, "WWW-Authenticate", StringComparison.OrdinalIgnoreCase);
            }
        }

        private readonly INetworkAdmissionBackend _backend;
        private readonly HttpResilienceOptions _options;
        private readonly NetworkBucketPolicy _hostPolicy;

        public HttpResilienceHandler(
            HttpMessageHandler innerHandler,
            NetworkRateLimiter limiter,
            HttpResilienceOptions options)
            : this(
                innerHandler,
                new LocalNetworkAdmissionBackend(limiter ?? new NetworkRateLimiter(new SystemNetworkClock(), 100)),
                options)
        {
        }

        public HttpResilienceHandler(
            HttpMessageHandler innerHandler,
            INetworkAdmissionBackend backend,
            HttpResilienceOptions options)
            : base(innerHandler ?? throw new ArgumentNullException("innerHandler"))
        {
            _options = (options ?? new HttpResilienceOptions()).Clone();
            _backend = backend ?? new LocalNetworkAdmissionBackend(new NetworkRateLimiter(new SystemNetworkClock(), 100));
            _hostPolicy = new NetworkBucketPolicy(
                _options.PerHostMaxConcurrency,
                _options.PerHostMinimumIntervalMs,
                NetworkSpacingMode.CompletionToStart,
                0,
                0);
        }

        public HttpResilienceOptions Options
        {
            get { return _options.Clone(); }
        }

        public INetworkAdmissionBackend Backend
        {
            get { return _backend; }
        }

        public NetworkRateLimiter Limiter
        {
            get
            {
                LocalNetworkAdmissionBackend local = _backend as LocalNetworkAdmissionBackend;
                return local != null ? local.Limiter : null;
            }
        }

        private static HttpRequestException CreateNonRetryableHttpException(string message)
        {
            HttpRequestException ex = new HttpRequestException(message);
            ex.Data[NonRetryableKey] = true;
            return ex;
        }

        private static bool IsIdempotentMethod(HttpMethod method)
        {
            return method == HttpMethod.Get
                || method == HttpMethod.Head
                || method == HttpMethod.Options;
        }

        private static bool IsRetryableStatusCode(HttpStatusCode statusCode)
        {
            int code = (int)statusCode;
            return code == 408
                || code == 429
                || code == 500
                || code == 502
                || code == 503
                || code == 504;
        }

        private static bool IsRedirectStatusCode(HttpStatusCode statusCode)
        {
            int code = (int)statusCode;
            return code == 301
                || code == 302
                || code == 303
                || code == 307
                || code == 308;
        }

        private static bool HasNoResponseBody(HttpMethod method, HttpStatusCode statusCode)
        {
            if (method == HttpMethod.Head) return true;
            int code = (int)statusCode;
            return (code >= 100 && code < 200) || code == 204 || code == 205 || code == 304;
        }

        private static bool IsSameOrigin(Uri a, Uri b)
        {
            if (a == null || b == null) return false;
            return string.Equals(a.Scheme, b.Scheme, StringComparison.OrdinalIgnoreCase)
                && string.Equals(a.Host, b.Host, StringComparison.OrdinalIgnoreCase)
                && a.Port == b.Port;
        }

        private static bool TryResolveRedirect(
            HttpResponseMessage response,
            Uri currentUri,
            HttpMethod currentMethod,
            out Uri nextUri,
            out HttpMethod nextMethod,
            out bool stripSensitiveHeaders)
        {
            nextUri = null;
            nextMethod = currentMethod;
            stripSensitiveHeaders = false;

            if (response == null || !IsRedirectStatusCode(response.StatusCode) || response.Headers.Location == null)
            {
                return false;
            }

            Uri location = response.Headers.Location;
            Uri target = location.IsAbsoluteUri
                ? location
                : (currentUri != null ? new Uri(currentUri, location) : null);
            if (target == null || !target.IsAbsoluteUri)
            {
                return false;
            }
            if (!string.Equals(target.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(target.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                throw CreateNonRetryableHttpException(
                    "Refusing redirect to unsupported scheme '" + target.Scheme + "'.");
            }
            if (currentUri != null &&
                string.Equals(currentUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(target.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                throw CreateNonRetryableHttpException(
                    "Refusing insecure HTTPS-to-HTTP redirect from '" + currentUri.Host + "' to '" + target.Host + "'.");
            }

            int code = (int)response.StatusCode;
            if (code == 303 && currentMethod != HttpMethod.Get && currentMethod != HttpMethod.Head)
            {
                nextMethod = HttpMethod.Get;
            }
            else if ((code == 301 || code == 302) && currentMethod == HttpMethod.Post)
            {
                nextMethod = HttpMethod.Get;
            }
            else
            {
                nextMethod = currentMethod;
            }

            stripSensitiveHeaders = !IsSameOrigin(currentUri, target);
            nextUri = target;
            return true;
        }

        private static string GetHostBucketId(Uri requestUri)
        {
            if (requestUri == null || string.IsNullOrWhiteSpace(requestUri.Host))
            {
                return null;
            }
            string host = requestUri.Host.ToLowerInvariant();
            if (requestUri.IsDefaultPort)
            {
                return "http:host:" + host;
            }
            return "http:host:" + host + ":" + requestUri.Port.ToString(CultureInfo.InvariantCulture);
        }

        private static double? TryExtractRetryAfterSeconds(HttpResponseMessage response, DateTimeOffset utcNow)
        {
            if (response == null)
            {
                return null;
            }
            if (response.Headers.RetryAfter != null)
            {
                if (response.Headers.RetryAfter.Delta.HasValue)
                {
                    double deltaSec = response.Headers.RetryAfter.Delta.Value.TotalSeconds;
                    return deltaSec < 0 ? 0.0 : deltaSec;
                }
                if (response.Headers.RetryAfter.Date.HasValue)
                {
                    double dateSec = (response.Headers.RetryAfter.Date.Value - utcNow).TotalSeconds;
                    return dateSec < 0 ? 0.0 : dateSec;
                }
            }
            IEnumerable<string> rawValues;
            if (response.Headers.TryGetValues("Retry-After", out rawValues))
            {
                foreach (string raw in rawValues)
                {
                    if (!string.IsNullOrWhiteSpace(raw))
                    {
                        double? parsed = RetryAfterParser.TryParseRetryAfterSeconds(raw, utcNow);
                        if (parsed.HasValue)
                        {
                            return parsed;
                        }
                    }
                }
            }
            return null;
        }

        private static HttpRequestException CreateBufferOverflowException(long maxBufferSize)
        {
            return CreateNonRetryableHttpException(
                "Cannot write more bytes to the buffer than the configured maximum buffer size: " + maxBufferSize.ToString(CultureInfo.InvariantCulture) + ".");
        }

        private static void EnsureEmptyBufferedContent(HttpResponseMessage response)
        {
            if (response == null || response.Content == null) return;
            HttpContent original = response.Content;
            ByteArrayContent replacement = new ByteArrayContent(Array.Empty<byte>());
            // Pre-buffer the 0-byte content BEFORE copying headers so outer HttpClient.SendAsync (ResponseContentRead)
            // sees IsBuffered == true and does not reject advertised HEAD/304 Content-Length against MaxResponseContentBufferSize.
            replacement.LoadIntoBufferAsync().GetAwaiter().GetResult();
            replacement.Headers.Clear();
            foreach (KeyValuePair<string, IEnumerable<string>> header in original.Headers)
            {
                replacement.Headers.TryAddWithoutValidation(header.Key, header.Value);
            }
            response.Content = replacement;
            original.Dispose();
        }

        private static async Task BufferResponseContentAsync(
            HttpResponseMessage response,
            HttpMethod method,
            long maxBufferSize,
            CancellationToken cancellationToken)
        {
            if (response == null || response.Content == null) return;
            if (HasNoResponseBody(method, response.StatusCode))
            {
                EnsureEmptyBufferedContent(response);
                return;
            }
            HttpContent original = response.Content;
            if (original.Headers.ContentLength.HasValue && original.Headers.ContentLength.Value > maxBufferSize)
            {
                throw CreateBufferOverflowException(maxBufferSize);
            }

            // Read explicitly through ReadAsStreamAsync rather than HttpContent.LoadIntoBufferAsync so:
            // (1) previously buffered content cannot bypass maxBufferSize,
            // (2) custom HttpContent overriding only 2-arg SerializeToStreamAsync still aborts on cancellation, and
            // (3) responses whose stream was already opened by an inner handler remain readable.
            using (Stream stream = await original.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false))
            using (cancellationToken.Register(() => { try { stream.Dispose(); } catch { } }))
            using (MemoryStream buffer = new MemoryStream())
            {
                byte[] chunk = new byte[8192];
                long total = 0;
                while (true)
                {
                    int read;
                    try
                    {
                        read = await stream.ReadAsync(chunk.AsMemory(), cancellationToken).ConfigureAwait(false);
                    }
                    catch (ObjectDisposedException) when (cancellationToken.IsCancellationRequested)
                    {
                        throw new OperationCanceledException(cancellationToken);
                    }
                    catch (IOException) when (cancellationToken.IsCancellationRequested)
                    {
                        throw new OperationCanceledException(cancellationToken);
                    }
                    if (read <= 0) break;
                    total += read;
                    if (total > maxBufferSize)
                    {
                        throw CreateBufferOverflowException(maxBufferSize);
                    }
                    buffer.Write(chunk, 0, read);
                }

                ByteArrayContent replacement = new ByteArrayContent(buffer.ToArray());
                foreach (KeyValuePair<string, IEnumerable<string>> header in original.Headers)
                {
                    replacement.Headers.TryAddWithoutValidation(header.Key, header.Value);
                }
                response.Content = replacement;
            }
            original.Dispose();
        }

        private static void BufferResponseContentSync(
            HttpResponseMessage response,
            HttpMethod method,
            long maxBufferSize,
            CancellationToken cancellationToken)
        {
            if (response == null || response.Content == null) return;
            if (HasNoResponseBody(method, response.StatusCode))
            {
                EnsureEmptyBufferedContent(response);
                return;
            }
            // Bridge through isolated async read so HttpClient.Timeout / CancellationToken aborts stalled streams immediately.
            Task.Run(
                () => BufferResponseContentAsync(response, method, maxBufferSize, cancellationToken),
                CancellationToken.None).GetAwaiter().GetResult();
        }

        private double ComputeBackoffSeconds(int attempt)
        {
            if (_options.RetryIntervalMs <= 0)
            {
                return 0.0;
            }
            double baseSec = _options.RetryIntervalMs / 1000.0;
            return baseSec * Math.Pow(2.0, attempt);
        }

        private void ThrowCooldownCapExceeded(double cooldownSeconds, double usedCooldownSeconds, string bucketId)
        {
            string message = string.Format(
                CultureInfo.InvariantCulture,
                "Network rate-limit cooldown ({0:0.###}s remaining on bucket '{1}') exceeds configured wait limit (max single={2}s, max total={3}s, already waited={4:0.###}s).",
                cooldownSeconds,
                bucketId ?? string.Empty,
                _options.MaximumRetryDelaySeconds,
                _options.MaximumTotalRetryDelaySeconds,
                usedCooldownSeconds);
            throw new NetworkRateLimitException(
                message,
                null,
                null,
                cooldownSeconds,
                null,
                null,
                bucketId,
                false,
                true,
                "CooldownExceededWaitCap");
        }

        private void ThrowRetryDelayCapExceeded(int statusCode, double delaySeconds, double usedCooldownSeconds, string bucketId, double? retryAfterSeconds)
        {
            string message = string.Format(
                CultureInfo.InvariantCulture,
                "HTTP {0} on bucket '{1}' requested retry delay {2:0.###}s which exceeds configured wait limit (max single={3}s, max total={4}s, already waited={5:0.###}s).",
                statusCode,
                bucketId ?? string.Empty,
                delaySeconds,
                _options.MaximumRetryDelaySeconds,
                _options.MaximumTotalRetryDelaySeconds,
                usedCooldownSeconds);
            throw new NetworkRateLimitException(
                message,
                null,
                statusCode,
                retryAfterSeconds ?? delaySeconds,
                null,
                null,
                bucketId,
                false,
                true,
                "RetryDelayExceededWaitCap");
        }

        private async Task WaitAsync(TimeSpan delay, CancellationToken cancellationToken)
        {
            if (delay <= TimeSpan.Zero)
            {
                cancellationToken.ThrowIfCancellationRequested();
                return;
            }
            if (!(_backend.Clock is SystemNetworkClock))
            {
                _backend.Clock.Wait(delay, cancellationToken);
                return;
            }
            await Task.Delay(delay, cancellationToken).ConfigureAwait(false);
        }

        private void WaitSync(TimeSpan delay, CancellationToken cancellationToken)
        {
            if (delay <= TimeSpan.Zero)
            {
                cancellationToken.ThrowIfCancellationRequested();
                return;
            }
            _backend.Clock.Wait(delay, cancellationToken);
        }

        private async Task<Tuple<string, double>> AcquireHostLeaseAsync(
            string bucketId,
            double usedCooldownSeconds,
            CancellationToken cancellationToken)
        {
            if (string.IsNullOrEmpty(bucketId))
            {
                cancellationToken.ThrowIfCancellationRequested();
                return Tuple.Create<string, double>(null, usedCooldownSeconds);
            }

            NetworkBucketRequest[] buckets = new[] { new NetworkBucketRequest(bucketId, _hostPolicy) };
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                NetworkLeaseResult decision = await _backend.TryAcquireAsync(buckets, _options.WorkerInstanceId, _options.LeaseDurationMs, cancellationToken).ConfigureAwait(false);
                if (decision.IsWorkerRevoked)
                {
                    throw new OperationCanceledException(
                        "Worker instance '" + _options.WorkerInstanceId + "' was reclaimed and can no longer acquire network rate-limit leases.",
                        cancellationToken);
                }
                if (decision.Granted)
                {
                    return Tuple.Create(decision.LeaseId, usedCooldownSeconds);
                }
                if (decision.IsCooldown)
                {
                    double cooldownSec = Math.Ceiling(decision.CooldownRemainingMs / 1000.0);
                    if (!RetryAfterParser.TestRetryDelayBudget(
                        cooldownSec,
                        usedCooldownSeconds,
                        _options.MaximumRetryDelaySeconds,
                        _options.MaximumTotalRetryDelaySeconds))
                    {
                        ThrowCooldownCapExceeded(cooldownSec, usedCooldownSeconds, decision.BlockingBucketId ?? bucketId);
                    }
                    long waitMs = decision.CooldownRemainingMs > 0 ? decision.CooldownRemainingMs : 50L;
                    await WaitAsync(TimeSpan.FromMilliseconds(waitMs), cancellationToken).ConfigureAwait(false);
                    usedCooldownSeconds += waitMs / 1000.0;
                    continue;
                }

                long otherWaitMs = decision.OtherDelayMs > 0 ? decision.OtherDelayMs : 50L;
                await WaitAsync(TimeSpan.FromMilliseconds(otherWaitMs), cancellationToken).ConfigureAwait(false);
            }
        }

        private string AcquireHostLeaseSync(
            string bucketId,
            ref double usedCooldownSeconds,
            CancellationToken cancellationToken)
        {
            if (string.IsNullOrEmpty(bucketId))
            {
                cancellationToken.ThrowIfCancellationRequested();
                return null;
            }

            NetworkBucketRequest[] buckets = new[] { new NetworkBucketRequest(bucketId, _hostPolicy) };
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                NetworkLeaseResult decision = _backend.TryAcquire(buckets, _options.WorkerInstanceId, _options.LeaseDurationMs, cancellationToken);
                if (decision.IsWorkerRevoked)
                {
                    throw new OperationCanceledException(
                        "Worker instance '" + _options.WorkerInstanceId + "' was reclaimed and can no longer acquire network rate-limit leases.",
                        cancellationToken);
                }
                if (decision.Granted)
                {
                    return decision.LeaseId;
                }
                if (decision.IsCooldown)
                {
                    double cooldownSec = Math.Ceiling(decision.CooldownRemainingMs / 1000.0);
                    if (!RetryAfterParser.TestRetryDelayBudget(
                        cooldownSec,
                        usedCooldownSeconds,
                        _options.MaximumRetryDelaySeconds,
                        _options.MaximumTotalRetryDelaySeconds))
                    {
                        ThrowCooldownCapExceeded(cooldownSec, usedCooldownSeconds, decision.BlockingBucketId ?? bucketId);
                    }
                    long waitMs = decision.CooldownRemainingMs > 0 ? decision.CooldownRemainingMs : 50L;
                    WaitSync(TimeSpan.FromMilliseconds(waitMs), cancellationToken);
                    usedCooldownSeconds += waitMs / 1000.0;
                    continue;
                }

                long otherWaitMs = decision.OtherDelayMs > 0 ? decision.OtherDelayMs : 50L;
                WaitSync(TimeSpan.FromMilliseconds(otherWaitMs), cancellationToken);
            }
        }

        private async Task CompleteLeaseSafeAsync(string leaseId, string cooldownBucketId, double? cooldownSeconds)
        {
            string[] buckets = (!string.IsNullOrEmpty(cooldownBucketId) && cooldownSeconds.HasValue && cooldownSeconds.Value > 0)
                ? new[] { cooldownBucketId }
                : null;
            if (string.IsNullOrEmpty(leaseId))
            {
                if (buckets != null)
                {
                    await _backend.ReportCooldownAsync(buckets, cooldownSeconds.Value).ConfigureAwait(false);
                }
                return;
            }
            await _backend.CompleteAttemptAsync(leaseId, buckets, buckets != null ? cooldownSeconds : null, true).ConfigureAwait(false);
        }

        private void CompleteLeaseSafeSync(string leaseId, string cooldownBucketId, double? cooldownSeconds)
        {
            string[] buckets = (!string.IsNullOrEmpty(cooldownBucketId) && cooldownSeconds.HasValue && cooldownSeconds.Value > 0)
                ? new[] { cooldownBucketId }
                : null;
            if (string.IsNullOrEmpty(leaseId))
            {
                if (buckets != null)
                {
                    _backend.ReportCooldown(buckets, cooldownSeconds.Value);
                }
                return;
            }
            _backend.CompleteAttempt(leaseId, buckets, buckets != null ? cooldownSeconds : null, true);
        }

        private bool EvaluateResponseForRetry(
            HttpResponseMessage response,
            Uri currentUri,
            string fallbackBucketId,
            bool canRetry,
            int attempt,
            double usedCooldownSeconds,
            out string cooldownBucketId,
            out double? cooldownToPublish,
            out double retryDelaySeconds,
            out bool throwCapExceeded,
            out double? parsedRetryAfterSeconds)
        {
            cooldownBucketId = null;
            cooldownToPublish = null;
            retryDelaySeconds = 0.0;
            throwCapExceeded = false;
            parsedRetryAfterSeconds = TryExtractRetryAfterSeconds(response, _backend.Clock.UtcNow);

            Uri actualUri = (response.RequestMessage != null && response.RequestMessage.RequestUri != null)
                ? response.RequestMessage.RequestUri
                : currentUri;
            string respondingBucketId = GetHostBucketId(actualUri) ?? fallbackBucketId;

            int code = (int)response.StatusCode;
            double backoffSec = ComputeBackoffSeconds(attempt);
            bool isRateLimitedResponse = code == 429 || (code == 503 && parsedRetryAfterSeconds.HasValue && parsedRetryAfterSeconds.Value > 0);
            if (isRateLimitedResponse && !string.IsNullOrEmpty(respondingBucketId))
            {
                double pubSec = (parsedRetryAfterSeconds.HasValue && parsedRetryAfterSeconds.Value > 0)
                    ? parsedRetryAfterSeconds.Value
                    : backoffSec;
                if (pubSec > 0)
                {
                    cooldownBucketId = respondingBucketId;
                    cooldownToPublish = pubSec;
                }
            }

            if (!canRetry || !IsRetryableStatusCode(response.StatusCode) || attempt >= _options.MaxRetryCount)
            {
                return false;
            }

            double delaySec = (parsedRetryAfterSeconds.HasValue && parsedRetryAfterSeconds.Value > 0)
                ? Math.Ceiling(parsedRetryAfterSeconds.Value)
                : backoffSec;
            if (!RetryAfterParser.TestRetryDelayBudget(
                delaySec,
                usedCooldownSeconds,
                _options.MaximumRetryDelaySeconds,
                _options.MaximumTotalRetryDelaySeconds))
            {
                if (isRateLimitedResponse)
                {
                    throwCapExceeded = true;
                    retryDelaySeconds = delaySec;
                }
                return false;
            }

            retryDelaySeconds = (parsedRetryAfterSeconds.HasValue && parsedRetryAfterSeconds.Value > 0)
                ? parsedRetryAfterSeconds.Value
                : backoffSec;
            return true;
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (request == null) throw new ArgumentNullException("request");

            RequestSnapshot snapshot = RequestSnapshot.Capture(request);
            Uri currentUri = request.RequestUri;
            HttpMethod currentMethod = request.Method;
            bool stripSensitiveHeaders = false;
            int redirectCount = 0;
            bool canRetry = _options.MaxRetryCount > 0 && IsIdempotentMethod(currentMethod) && request.Content == null;
            bool usedOriginalRequest = false;
            double usedCooldownSeconds = 0.0;
            int attempt = 0;

            while (true)
            {
                string bucketId = GetHostBucketId(currentUri);
                Tuple<string, double> leaseTuple = await AcquireHostLeaseAsync(bucketId, usedCooldownSeconds, cancellationToken).ConfigureAwait(false);
                string leaseId = leaseTuple.Item1;
                usedCooldownSeconds = leaseTuple.Item2;

                HttpRequestMessage attemptRequest = null;
                bool ownsAttemptRequest = false;
                HttpResponseMessage response = null;
                string pendingCooldownBucketId = null;
                double? pendingCooldownToPublish = null;

                bool isRedirect = false;
                Uri nextUri = null;
                HttpMethod nextMethod = null;
                bool nextStrip = false;
                bool shouldRetry = false;
                bool throwCapExceeded = false;
                double retryDelaySeconds = 0.0;
                double? parsedRetryAfterSeconds = null;
                Exception retryableHttpError = null;
                Exception fatalHttpError = null;

                // Phase 1: Execute HTTP send, redirect check, response evaluation, and bounded body buffering.
                // Coordinator lease completion runs strictly outside this catch block so IPC failures never replay HTTP!
                try
                {
                    if (!usedOriginalRequest && redirectCount == 0 && !stripSensitiveHeaders)
                    {
                        attemptRequest = request;
                        usedOriginalRequest = true;
                    }
                    else
                    {
                        attemptRequest = snapshot.BuildRequest(currentMethod, currentUri, stripSensitiveHeaders);
                        ownsAttemptRequest = true;
                    }

                    response = await base.SendAsync(attemptRequest, cancellationToken).ConfigureAwait(false);

                    if (_options.AllowAutoRedirect &&
                        redirectCount < _options.MaxAutomaticRedirections &&
                        TryResolveRedirect(response, currentUri, currentMethod, out nextUri, out nextMethod, out nextStrip))
                    {
                        bool canFollow = request.Content == null || nextMethod == HttpMethod.Get;
                        if (canFollow)
                        {
                            isRedirect = true;
                        }
                    }

                    if (!isRedirect)
                    {
                        shouldRetry = EvaluateResponseForRetry(
                            response,
                            currentUri,
                            bucketId,
                            canRetry,
                            attempt,
                            usedCooldownSeconds,
                            out pendingCooldownBucketId,
                            out pendingCooldownToPublish,
                            out retryDelaySeconds,
                            out throwCapExceeded,
                            out parsedRetryAfterSeconds);

                        if (!shouldRetry && !throwCapExceeded && _options.BufferResponseContent)
                        {
                            await BufferResponseContentAsync(response, currentMethod, _options.MaxResponseContentBufferSize, cancellationToken).ConfigureAwait(false);
                        }
                    }
                }
                catch (Exception ex) when ((ex is HttpRequestException || ex is IOException) && !ex.Data.Contains(NonRetryableKey))
                {
                    if (response != null) { response.Dispose(); response = null; }
                    if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); attemptRequest = null; }
                    retryableHttpError = ex;
                }
                catch (Exception ex)
                {
                    if (response != null) { response.Dispose(); response = null; }
                    if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); attemptRequest = null; }
                    fatalHttpError = ex;
                }

                // Phase 2: Complete the admission lease ONCE, always preserving any calculated cooldown metadata.
                try
                {
                    await CompleteLeaseSafeAsync(leaseId, pendingCooldownBucketId, pendingCooldownToPublish).ConfigureAwait(false);
                }
                catch
                {
                    // If an HTTP/buffering error already occurred, prefer surfacing the original failure rather than masking it.
                    if (fatalHttpError == null && retryableHttpError == null)
                    {
                        if (response != null) { response.Dispose(); response = null; }
                        if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); attemptRequest = null; }
                        throw;
                    }
                }

                // Phase 3: Dispatch outcome (fatal error, retryable error, redirect, cap exceeded, retry, or success).
                if (fatalHttpError != null)
                {
                    System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(fatalHttpError).Throw();
                }

                if (retryableHttpError != null)
                {
                    if (!canRetry || attempt >= _options.MaxRetryCount)
                    {
                        System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(retryableHttpError).Throw();
                    }
                    double backoffSec = ComputeBackoffSeconds(attempt);
                    if (!RetryAfterParser.TestRetryDelayBudget(
                        backoffSec,
                        usedCooldownSeconds,
                        _options.MaximumRetryDelaySeconds,
                        _options.MaximumTotalRetryDelaySeconds))
                    {
                        System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(retryableHttpError).Throw();
                    }
                    if (backoffSec > 0)
                    {
                        long waitMs = (long)Math.Ceiling(backoffSec * 1000.0);
                        await WaitAsync(TimeSpan.FromMilliseconds(waitMs), cancellationToken).ConfigureAwait(false);
                        usedCooldownSeconds += waitMs / 1000.0;
                    }
                    attempt++;
                    continue;
                }

                if (isRedirect)
                {
                    response.Dispose();
                    if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); }
                    redirectCount++;
                    currentUri = nextUri;
                    currentMethod = nextMethod;
                    if (nextStrip) stripSensitiveHeaders = true;
                    canRetry = _options.MaxRetryCount > 0 && IsIdempotentMethod(currentMethod);
                    attempt = 0;
                    continue;
                }

                if (throwCapExceeded)
                {
                    int statusCode = (int)response.StatusCode;
                    string errBucket = pendingCooldownBucketId ?? bucketId;
                    response.Dispose();
                    if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); }
                    ThrowRetryDelayCapExceeded(statusCode, retryDelaySeconds, usedCooldownSeconds, errBucket, parsedRetryAfterSeconds);
                }

                if (!shouldRetry)
                {
                    return response;
                }

                response.Dispose();
                if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); }

                if (retryDelaySeconds > 0)
                {
                    long waitMs = (long)Math.Ceiling(retryDelaySeconds * 1000.0);
                    await WaitAsync(TimeSpan.FromMilliseconds(waitMs), cancellationToken).ConfigureAwait(false);
                    usedCooldownSeconds += waitMs / 1000.0;
                }
                attempt++;
            }
        }

        protected override HttpResponseMessage Send(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (request == null) throw new ArgumentNullException("request");

            RequestSnapshot snapshot = RequestSnapshot.Capture(request);
            Uri currentUri = request.RequestUri;
            HttpMethod currentMethod = request.Method;
            bool stripSensitiveHeaders = false;
            int redirectCount = 0;
            bool canRetry = _options.MaxRetryCount > 0 && IsIdempotentMethod(currentMethod) && request.Content == null;
            bool usedOriginalRequest = false;
            double usedCooldownSeconds = 0.0;
            int attempt = 0;

            while (true)
            {
                string bucketId = GetHostBucketId(currentUri);
                string leaseId = AcquireHostLeaseSync(bucketId, ref usedCooldownSeconds, cancellationToken);

                HttpRequestMessage attemptRequest = null;
                bool ownsAttemptRequest = false;
                HttpResponseMessage response = null;
                string pendingCooldownBucketId = null;
                double? pendingCooldownToPublish = null;

                bool isRedirect = false;
                Uri nextUri = null;
                HttpMethod nextMethod = null;
                bool nextStrip = false;
                bool shouldRetry = false;
                bool throwCapExceeded = false;
                double retryDelaySeconds = 0.0;
                double? parsedRetryAfterSeconds = null;
                Exception retryableHttpError = null;
                Exception fatalHttpError = null;

                try
                {
                    if (!usedOriginalRequest && redirectCount == 0 && !stripSensitiveHeaders)
                    {
                        attemptRequest = request;
                        usedOriginalRequest = true;
                    }
                    else
                    {
                        attemptRequest = snapshot.BuildRequest(currentMethod, currentUri, stripSensitiveHeaders);
                        ownsAttemptRequest = true;
                    }

                    response = base.Send(attemptRequest, cancellationToken);

                    if (_options.AllowAutoRedirect &&
                        redirectCount < _options.MaxAutomaticRedirections &&
                        TryResolveRedirect(response, currentUri, currentMethod, out nextUri, out nextMethod, out nextStrip))
                    {
                        bool canFollow = request.Content == null || nextMethod == HttpMethod.Get;
                        if (canFollow)
                        {
                            isRedirect = true;
                        }
                    }

                    if (!isRedirect)
                    {
                        shouldRetry = EvaluateResponseForRetry(
                            response,
                            currentUri,
                            bucketId,
                            canRetry,
                            attempt,
                            usedCooldownSeconds,
                            out pendingCooldownBucketId,
                            out pendingCooldownToPublish,
                            out retryDelaySeconds,
                            out throwCapExceeded,
                            out parsedRetryAfterSeconds);

                        if (!shouldRetry && !throwCapExceeded && _options.BufferResponseContent)
                        {
                            BufferResponseContentSync(response, currentMethod, _options.MaxResponseContentBufferSize, cancellationToken);
                        }
                    }
                }
                catch (Exception ex) when ((ex is HttpRequestException || ex is IOException) && !ex.Data.Contains(NonRetryableKey))
                {
                    if (response != null) { response.Dispose(); response = null; }
                    if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); attemptRequest = null; }
                    retryableHttpError = ex;
                }
                catch (Exception ex)
                {
                    if (response != null) { response.Dispose(); response = null; }
                    if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); attemptRequest = null; }
                    fatalHttpError = ex;
                }

                try
                {
                    CompleteLeaseSafeSync(leaseId, pendingCooldownBucketId, pendingCooldownToPublish);
                }
                catch
                {
                    if (fatalHttpError == null && retryableHttpError == null)
                    {
                        if (response != null) { response.Dispose(); response = null; }
                        if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); attemptRequest = null; }
                        throw;
                    }
                }

                if (fatalHttpError != null)
                {
                    System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(fatalHttpError).Throw();
                }

                if (retryableHttpError != null)
                {
                    if (!canRetry || attempt >= _options.MaxRetryCount)
                    {
                        System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(retryableHttpError).Throw();
                    }
                    double backoffSec = ComputeBackoffSeconds(attempt);
                    if (!RetryAfterParser.TestRetryDelayBudget(
                        backoffSec,
                        usedCooldownSeconds,
                        _options.MaximumRetryDelaySeconds,
                        _options.MaximumTotalRetryDelaySeconds))
                    {
                        System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(retryableHttpError).Throw();
                    }
                    if (backoffSec > 0)
                    {
                        long waitMs = (long)Math.Ceiling(backoffSec * 1000.0);
                        WaitSync(TimeSpan.FromMilliseconds(waitMs), cancellationToken);
                        usedCooldownSeconds += waitMs / 1000.0;
                    }
                    attempt++;
                    continue;
                }

                if (isRedirect)
                {
                    response.Dispose();
                    if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); }
                    redirectCount++;
                    currentUri = nextUri;
                    currentMethod = nextMethod;
                    if (nextStrip) stripSensitiveHeaders = true;
                    canRetry = _options.MaxRetryCount > 0 && IsIdempotentMethod(currentMethod);
                    attempt = 0;
                    continue;
                }

                if (throwCapExceeded)
                {
                    int statusCode = (int)response.StatusCode;
                    string errBucket = pendingCooldownBucketId ?? bucketId;
                    response.Dispose();
                    if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); }
                    ThrowRetryDelayCapExceeded(statusCode, retryDelaySeconds, usedCooldownSeconds, errBucket, parsedRetryAfterSeconds);
                }

                if (!shouldRetry)
                {
                    return response;
                }

                response.Dispose();
                if (ownsAttemptRequest && attemptRequest != null) { attemptRequest.Dispose(); }

                if (retryDelaySeconds > 0)
                {
                    long waitMs = (long)Math.Ceiling(retryDelaySeconds * 1000.0);
                    WaitSync(TimeSpan.FromMilliseconds(waitMs), cancellationToken);
                    usedCooldownSeconds += waitMs / 1000.0;
                }
                attempt++;
            }
        }
    }
}
