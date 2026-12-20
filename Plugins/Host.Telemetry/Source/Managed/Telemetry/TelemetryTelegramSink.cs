// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Threading;

namespace Dumplings.Host
{
    public interface ITelemetryClock
    {
        long MonotonicMilliseconds { get; }
        DateTimeOffset UtcNow { get; }
    }

    public sealed class SystemTelemetryClock : ITelemetryClock
    {
        private static readonly double TickToMs = 1000.0 / Stopwatch.Frequency;

        public long MonotonicMilliseconds
        {
            get { return (long)(Stopwatch.GetTimestamp() * TickToMs); }
        }

        public DateTimeOffset UtcNow
        {
            get { return DateTimeOffset.UtcNow; }
        }
    }

    public sealed class TelemetryTelegramSink : IDisposable
    {
        private sealed class RateLimiterBinding
        {
            public readonly object Limiter;
            public readonly MethodInfo TryAcquireMethod;
            public readonly MethodInfo CompleteAttemptMethod;
            public readonly Array TypedBucketRequests;
            public readonly string[] CooldownBucketIds;
            public readonly PropertyInfo GrantedProp;
            public readonly PropertyInfo LeaseIdProp;
            public readonly PropertyInfo IsCooldownProp;
            public readonly PropertyInfo CooldownRemainingMsProp;
            public readonly PropertyInfo RetryAfterMsProp;

            public RateLimiterBinding(object limiter, object[] bucketRequests, string[] cooldownBucketIds)
            {
                if (limiter == null) throw new ArgumentNullException(nameof(limiter));
                if (bucketRequests == null || bucketRequests.Length == 0)
                {
                    throw new ArgumentException("At least one bucket request is required.", nameof(bucketRequests));
                }

                Type limiterType = limiter.GetType();
                MethodInfo tryAcquire = limiterType.GetMethod("TryAcquire", BindingFlags.Public | BindingFlags.Instance);
                MethodInfo completeAttempt = limiterType.GetMethod("CompleteAttempt", BindingFlags.Public | BindingFlags.Instance);
                if (tryAcquire == null || completeAttempt == null)
                {
                    throw new ArgumentException("Rate limiter does not expose TryAcquire and CompleteAttempt.", nameof(limiter));
                }

                ParameterInfo[] acquireParams = tryAcquire.GetParameters();
                if (acquireParams.Length != 3 || !acquireParams[0].ParameterType.IsArray)
                {
                    throw new ArgumentException("Unexpected TryAcquire signature on rate limiter.", nameof(limiter));
                }

                Type reqElemType = acquireParams[0].ParameterType.GetElementType();
                Array typedArray = Array.CreateInstance(reqElemType, bucketRequests.Length);
                for (int i = 0; i < bucketRequests.Length; i++)
                {
                    object item = bucketRequests[i];
                    if (item == null || !reqElemType.IsInstanceOfType(item))
                    {
                        throw new ArgumentException("Bucket request element does not match rate limiter request type.", nameof(bucketRequests));
                    }
                    typedArray.SetValue(item, i);
                }

                Type leaseResultType = tryAcquire.ReturnType;
                Limiter = limiter;
                TryAcquireMethod = tryAcquire;
                CompleteAttemptMethod = completeAttempt;
                TypedBucketRequests = typedArray;
                CooldownBucketIds = cooldownBucketIds ?? Array.Empty<string>();
                GrantedProp = leaseResultType.GetProperty("Granted", BindingFlags.Public | BindingFlags.Instance);
                LeaseIdProp = leaseResultType.GetProperty("LeaseId", BindingFlags.Public | BindingFlags.Instance);
                IsCooldownProp = leaseResultType.GetProperty("IsCooldown", BindingFlags.Public | BindingFlags.Instance);
                CooldownRemainingMsProp = leaseResultType.GetProperty("CooldownRemainingMs", BindingFlags.Public | BindingFlags.Instance);
                RetryAfterMsProp = leaseResultType.GetProperty("RetryAfterMs", BindingFlags.Public | BindingFlags.Instance);

                if (GrantedProp == null || LeaseIdProp == null || IsCooldownProp == null || CooldownRemainingMsProp == null || RetryAfterMsProp == null)
                {
                    throw new ArgumentException("Unexpected NetworkLeaseResult properties on rate limiter.", nameof(limiter));
                }
            }
        }

        private const int MaxTelegramLength = 4000;
        private const string LimiterOwnerId = "Host.Telemetry";

        private readonly object _sync = new object();
        private readonly string _cleanToken;
        private readonly string _chatId;
        private readonly Uri _sendMessageUri;
        private readonly Uri _editMessageTextUri;
        private readonly int _requestTimeoutMs;
        private readonly bool _requireRateLimiter;
        private readonly ITelemetryClock _clock;
        private readonly HttpClient _httpClient;
        private readonly CancellationTokenSource _shutdownCts = new CancellationTokenSource();
        private readonly Thread _workerThread;

        private RateLimiterBinding _rateLimiterBinding;
        private string _pendingRoutineText;
        private string _finalText;
        private bool _closing;
        private bool _disposed;
        private bool _disabled;
        private long _shutdownDeadlineMs;
        private long _messageId;
        private string _lastSentText;
        private long _backoffUntilMs = long.MinValue;
        private int _consecutiveErrors;
        private int _updateCount;
        private int _errorCount;
        private int _skippedCount;
        private string _lastError;

        public TelemetryTelegramSink(
            string botToken,
            string chatId,
            int requestTimeoutMs = 10000,
            bool requireRateLimiter = true,
            HttpMessageHandler httpHandler = null,
            ITelemetryClock clock = null,
            Uri apiBaseUri = null)
        {
            if (string.IsNullOrWhiteSpace(botToken))
            {
                throw new ArgumentException("Bot token cannot be empty.", nameof(botToken));
            }
            if (string.IsNullOrWhiteSpace(chatId))
            {
                throw new ArgumentException("Chat ID cannot be empty.", nameof(chatId));
            }
            if (requestTimeoutMs < 1000 || requestTimeoutMs > 60000)
            {
                throw new ArgumentOutOfRangeException(nameof(requestTimeoutMs));
            }

            _chatId = chatId.Trim();
            _requestTimeoutMs = requestTimeoutMs;
            _requireRateLimiter = requireRateLimiter;
            _clock = clock ?? new SystemTelemetryClock();

            Uri baseUri = apiBaseUri ?? new Uri("https://api.telegram.org/");
            if (!baseUri.IsAbsoluteUri ||
                (!string.Equals(baseUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase) &&
                 !string.Equals(baseUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)) ||
                !string.IsNullOrEmpty(baseUri.Query) ||
                !string.IsNullOrEmpty(baseUri.Fragment))
            {
                throw new ArgumentException("API base URI must be an absolute HTTP or HTTPS URI without query or fragment.", nameof(apiBaseUri));
            }
            string cleanToken = botToken.Trim();
            _cleanToken = cleanToken;
            // Telegram tokens contain ':' (e.g. "123456:ABC..."). Do NOT use new Uri(baseUri, "bot" + token + "/..."),
            // because RFC 3986 parses "bot123456:" as a custom URI scheme instead of a relative path segment.
            string normalizedBase = baseUri.AbsoluteUri.TrimEnd('/');
            _sendMessageUri = new Uri(normalizedBase + "/bot" + cleanToken + "/sendMessage", UriKind.Absolute);
            _editMessageTextUri = new Uri(normalizedBase + "/bot" + cleanToken + "/editMessageText", UriKind.Absolute);

            _httpClient = httpHandler != null
                ? new HttpClient(httpHandler, disposeHandler: false)
                : new HttpClient(new SocketsHttpHandler { AllowAutoRedirect = false }, disposeHandler: true);
            _httpClient.Timeout = Timeout.InfiniteTimeSpan;

            _workerThread = new Thread(SenderLoop)
            {
                IsBackground = true,
                Name = "Dumplings.TelemetryTelegram"
            };
            _workerThread.Start();
        }

        public int UpdateCount { get { lock (_sync) return _updateCount; } }
        public int ErrorCount { get { lock (_sync) return _errorCount; } }
        public int SkippedCount { get { lock (_sync) return _skippedCount; } }
        public string LastError { get { lock (_sync) return _lastError; } }
        public bool IsDisabled { get { lock (_sync) return _disabled; } }
        public long MessageId { get { lock (_sync) return _messageId; } }
        public bool HasRateLimiterBinding { get { lock (_sync) return _rateLimiterBinding != null; } }
        public bool IsReadyToSend { get { lock (_sync) return !_disposed && !_disabled && !_closing && (!_requireRateLimiter || _rateLimiterBinding != null); } }

        public void BindRateLimiter(object limiter, object[] bucketRequests, string[] cooldownBucketIds)
        {
            var binding = new RateLimiterBinding(limiter, bucketRequests, cooldownBucketIds);
            lock (_sync)
            {
                if (_disposed) return;
                _rateLimiterBinding = binding;
                Monitor.PulseAll(_sync);
            }
        }

        public void Submit(string htmlText)
        {
            if (string.IsNullOrWhiteSpace(htmlText))
            {
                return;
            }

            lock (_sync)
            {
                if (_disposed || _closing || _disabled)
                {
                    return;
                }

                _pendingRoutineText = htmlText;
                Monitor.PulseAll(_sync);
            }
        }

        public void CompleteAndFlush(string finalHtmlText, int timeoutMs = 5000)
        {
            int clampedTimeout = Math.Max(0, timeoutMs);
            long deadlineMs = _clock.MonotonicMilliseconds + clampedTimeout;

            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }

                if (!_closing)
                {
                    _closing = true;
                    _pendingRoutineText = null;
                    _finalText = string.IsNullOrWhiteSpace(finalHtmlText) ? null : finalHtmlText;
                    _shutdownDeadlineMs = deadlineMs;
                    Monitor.PulseAll(_sync);
                }
            }

            if (clampedTimeout <= 0)
            {
                CancelShutdownQuietly();
            }
            else
            {
                try { _shutdownCts.CancelAfter(clampedTimeout); } catch { }
            }

            JoinWorkerWithDeadline(clampedTimeout);
        }

        private void JoinWorkerWithDeadline(int budgetMs)
        {
            if (_workerThread == null || Thread.CurrentThread == _workerThread)
            {
                return;
            }

            try
            {
                if (budgetMs <= 0)
                {
                    CancelShutdownQuietly();
                    return;
                }

                if (!_workerThread.Join(budgetMs))
                {
                    CancelShutdownQuietly();
                }
            }
            catch
            {
            }
        }

        private void CancelShutdownQuietly()
        {
            try
            {
                if (!_shutdownCts.IsCancellationRequested)
                {
                    _shutdownCts.Cancel();
                }
            }
            catch
            {
            }
        }

        private void SenderLoop()
        {
            try
            {
                while (true)
                {
                    string textToSend = null;
                    bool isFinal = false;
                    long shutdownDeadlineMs = 0;
                    RateLimiterBinding binding;

                    lock (_sync)
                    {
                        while (!_disposed && !_disabled)
                        {
                            if (_closing)
                            {
                                if (_finalText != null)
                                {
                                    textToSend = _finalText;
                                    _finalText = null;
                                    isFinal = true;
                                    shutdownDeadlineMs = _shutdownDeadlineMs;
                                    break;
                                }
                                return;
                            }

                            if (_pendingRoutineText != null)
                            {
                                textToSend = _pendingRoutineText;
                                _pendingRoutineText = null;
                                isFinal = false;
                                break;
                            }

                            Monitor.Wait(_sync, 500);
                        }

                        if (_disposed || _disabled)
                        {
                            return;
                        }

                        binding = _rateLimiterBinding;
                    }

                    if (textToSend == null)
                    {
                        continue;
                    }

                    if (_requireRateLimiter && binding == null)
                    {
                        lock (_sync) { _skippedCount++; }
                        if (isFinal) return;
                        continue;
                    }

                    ProcessSnapshot(textToSend, isFinal, shutdownDeadlineMs, binding);

                    if (isFinal)
                    {
                        return;
                    }
                }
            }
            catch
            {
            }
        }

        private void ProcessSnapshot(string text, bool isFinal, long shutdownDeadlineMs, RateLimiterBinding binding)
        {
            if (text.Length > MaxTelegramLength)
            {
                text = text.Substring(0, MaxTelegramLength);
            }

            long currentMessageId;
            string lastSent;
            long backoffUntilMs;
            lock (_sync)
            {
                if (_disposed || _disabled) return;
                currentMessageId = _messageId;
                lastSent = _lastSentText;
                backoffUntilMs = _backoffUntilMs;
            }

            if (currentMessageId > 0 && string.Equals(text, lastSent, StringComparison.Ordinal))
            {
                return;
            }

            long nowMs = _clock.MonotonicMilliseconds;
            if (backoffUntilMs > nowMs)
            {
                if (!isFinal)
                {
                    lock (_sync) { _skippedCount++; }
                    return;
                }

                if (backoffUntilMs >= shutdownDeadlineMs)
                {
                    lock (_sync) { _skippedCount++; }
                    return;
                }

                long waitMs = backoffUntilMs - nowMs;
                if (!WaitUntilOrCanceled(waitMs))
                {
                    return;
                }
            }

            string leaseId = null;
            if (binding != null)
            {
                if (!TryAcquireSharedLease(binding, isFinal, shutdownDeadlineMs, out leaseId))
                {
                    lock (_sync) { _skippedCount++; }
                    return;
                }
            }

            double? cooldownToPublishSec = null;
            try
            {
                int effectiveTimeoutMs = _requestTimeoutMs;
                if (isFinal)
                {
                    long remMs = shutdownDeadlineMs - _clock.MonotonicMilliseconds;
                    if (remMs <= 0)
                    {
                        lock (_sync) { _skippedCount++; }
                        return;
                    }
                    effectiveTimeoutMs = (int)Math.Min(_requestTimeoutMs, remMs);
                }

                SendOrEdit(text, currentMessageId, effectiveTimeoutMs, out cooldownToPublishSec);
            }
            finally
            {
                if (binding != null && !string.IsNullOrEmpty(leaseId))
                {
                    CompleteSharedLeaseQuietly(binding, leaseId, cooldownToPublishSec);
                }
            }
        }

        private bool TryAcquireSharedLease(
            RateLimiterBinding binding,
            bool isFinal,
            long shutdownDeadlineMs,
            out string leaseId)
        {
            leaseId = null;
            long leaseDurationMs = Math.Max(15000L, _requestTimeoutMs + 5000L);

            while (true)
            {
                if (_shutdownCts.IsCancellationRequested)
                {
                    return false;
                }

                object leaseResult;
                try
                {
                    leaseResult = binding.TryAcquireMethod.Invoke(
                        binding.Limiter,
                        new object[] { binding.TypedBucketRequests, LimiterOwnerId, leaseDurationMs });
                }
                catch
                {
                    return false;
                }

                if (leaseResult == null)
                {
                    return false;
                }

                bool granted = (bool)binding.GrantedProp.GetValue(leaseResult);
                if (granted)
                {
                    leaseId = (string)binding.LeaseIdProp.GetValue(leaseResult);
                    return !string.IsNullOrEmpty(leaseId);
                }

                bool isCooldown = (bool)binding.IsCooldownProp.GetValue(leaseResult);
                long cooldownRemainingMs = (long)binding.CooldownRemainingMsProp.GetValue(leaseResult);
                long retryAfterMs = (long)binding.RetryAfterMsProp.GetValue(leaseResult);

                long nowMs = _clock.MonotonicMilliseconds;
                if (isCooldown && cooldownRemainingMs > 0)
                {
                    long candidateBackoff = nowMs + cooldownRemainingMs;
                    lock (_sync)
                    {
                        if (candidateBackoff > _backoffUntilMs)
                        {
                            _backoffUntilMs = candidateBackoff;
                        }
                    }
                }

                if (!isFinal)
                {
                    return false;
                }

                long remMs = shutdownDeadlineMs - nowMs;
                if (remMs <= 0)
                {
                    return false;
                }

                long delayMs = isCooldown && cooldownRemainingMs > 0 ? cooldownRemainingMs : Math.Max(25L, retryAfterMs);
                if (delayMs >= remMs)
                {
                    return false;
                }

                long sleepMs = Math.Min(delayMs, Math.Min(250L, remMs));
                if (!WaitUntilOrCanceled(sleepMs))
                {
                    return false;
                }
            }
        }

        private static void CompleteSharedLeaseQuietly(
            RateLimiterBinding binding,
            string leaseId,
            double? cooldownSeconds)
        {
            try
            {
                string[] cooldownBuckets = (cooldownSeconds.HasValue && cooldownSeconds.Value > 0.0)
                    ? binding.CooldownBucketIds
                    : null;
                binding.CompleteAttemptMethod.Invoke(
                    binding.Limiter,
                    new object[] { leaseId, cooldownBuckets, cooldownSeconds, true });
            }
            catch
            {
            }
        }

        private bool WaitUntilOrCanceled(long delayMs)
        {
            if (delayMs <= 0)
            {
                return !_shutdownCts.IsCancellationRequested;
            }

            try
            {
                int bounded = (int)Math.Min(delayMs, int.MaxValue);
                return !_shutdownCts.Token.WaitHandle.WaitOne(bounded);
            }
            catch
            {
                return false;
            }
        }

        private void SendOrEdit(
            string htmlText,
            long currentMessageId,
            int timeoutMs,
            out double? cooldownToPublishSec)
        {
            cooldownToPublishSec = null;
            bool isCreate = currentMessageId <= 0;
            Uri targetUri = isCreate ? _sendMessageUri : _editMessageTextUri;

            string payloadJson;
            if (isCreate)
            {
                payloadJson = JsonSerializer.Serialize(new Dictionary<string, object>(StringComparer.Ordinal)
                {
                    { "chat_id", _chatId },
                    { "text", htmlText },
                    { "parse_mode", "HTML" },
                    { "disable_web_page_preview", true },
                    { "disable_notification", true }
                });
            }
            else
            {
                payloadJson = JsonSerializer.Serialize(new Dictionary<string, object>(StringComparer.Ordinal)
                {
                    { "chat_id", _chatId },
                    { "message_id", currentMessageId },
                    { "text", htmlText },
                    { "parse_mode", "HTML" },
                    { "disable_web_page_preview", true }
                });
            }

            HttpResponseMessage response = null;
            string responseBody = null;
            int statusCode = 0;
            bool transportFailed = false;
            string transportErrorSummary = null;

            using (var timeoutCts = new CancellationTokenSource(timeoutMs))
            using (var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(_shutdownCts.Token, timeoutCts.Token))
            using (var request = new HttpRequestMessage(HttpMethod.Post, targetUri))
            {
                request.Content = new StringContent(payloadJson, Encoding.UTF8, "application/json");
                try
                {
                    response = _httpClient.Send(request, linkedCts.Token);
                    statusCode = (int)response.StatusCode;
                    responseBody = response.Content != null
                        ? response.Content.ReadAsStringAsync(linkedCts.Token).GetAwaiter().GetResult()
                        : string.Empty;
                }
                catch (Exception ex)
                {
                    transportFailed = true;
                    transportErrorSummary = SanitizeErrorSummary(ex.GetType().Name + ": " + ex.Message);
                }
            }

            try
            {
                if (transportFailed || response == null)
                {
                    HandleTransientOrCreateFailure(isCreate, isConfirmedTelegram429: false, retryAfterSec: null, errorSummary: transportErrorSummary ?? "Transport failure");
                    return;
                }

                bool isStructuredJson = TryParseTelegramJson(
                    responseBody,
                    out bool jsonOk,
                    out bool hasErrorCode,
                    out int jsonErrorCode,
                    out string description,
                    out double? bodyRetryAfterSec,
                    out long parsedMessageId);

                if (statusCode < 400 && isStructuredJson && jsonOk)
                {
                    if (isCreate)
                    {
                        if (parsedMessageId <= 0)
                        {
                            lock (_sync)
                            {
                                _errorCount++;
                                _lastError = "sendMessage response missing valid message_id";
                                _disabled = true;
                            }
                            return;
                        }
                    }

                    lock (_sync)
                    {
                        if (isCreate)
                        {
                            _messageId = parsedMessageId;
                        }
                        _lastSentText = htmlText;
                        _consecutiveErrors = 0;
                        _backoffUntilMs = long.MinValue;
                        _updateCount++;
                    }
                    return;
                }

                int effectiveErrorCode = hasErrorCode ? jsonErrorCode : (statusCode > 0 ? statusCode : 502);

                if (!isCreate &&
                    effectiveErrorCode == 400 &&
                    !string.IsNullOrEmpty(description) &&
                    description.IndexOf("message is not modified", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    lock (_sync)
                    {
                        _lastSentText = htmlText;
                        _consecutiveErrors = 0;
                        _backoffUntilMs = long.MinValue;
                    }
                    return;
                }

                string httpErrorSummary = SanitizeErrorSummary(
                    string.IsNullOrEmpty(description)
                        ? string.Format(CultureInfo.InvariantCulture, "HTTP {0}", effectiveErrorCode)
                        : string.Format(CultureInfo.InvariantCulture, "HTTP {0}: {1}", effectiveErrorCode, description));

                double? headerRetryAfterSec = TryParseRetryAfterHeader(response, _clock.UtcNow);
                double? effectiveRetryAfterSec = bodyRetryAfterSec ?? headerRetryAfterSec;
                bool isConfirmed429 = isStructuredJson && !jsonOk && hasErrorCode && jsonErrorCode == 429;

                if (effectiveErrorCode == 429)
                {
                    double delaySec = effectiveRetryAfterSec.HasValue && effectiveRetryAfterSec.Value > 0.0
                        ? Math.Ceiling(effectiveRetryAfterSec.Value)
                        : 15.0;
                    cooldownToPublishSec = delaySec;
                    HandleTransientOrCreateFailure(isCreate, isConfirmedTelegram429: isConfirmed429, retryAfterSec: delaySec, errorSummary: httpErrorSummary);
                    return;
                }

                if (effectiveErrorCode == 503 && effectiveRetryAfterSec.HasValue && effectiveRetryAfterSec.Value > 0.0)
                {
                    cooldownToPublishSec = Math.Ceiling(effectiveRetryAfterSec.Value);
                }

                if (!isCreate && IsTerminalEditError(effectiveErrorCode, description))
                {
                    lock (_sync)
                    {
                        _errorCount++;
                        _lastError = httpErrorSummary;
                        _disabled = true;
                    }
                    return;
                }

                HandleTransientOrCreateFailure(isCreate, isConfirmedTelegram429: false, retryAfterSec: cooldownToPublishSec, errorSummary: httpErrorSummary);
            }
            finally
            {
                if (response != null)
                {
                    try { response.Dispose(); } catch { }
                }
            }
        }

        private string SanitizeErrorSummary(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw))
            {
                return string.Empty;
            }
            string s = raw.Replace('\r', ' ').Replace('\n', ' ').Trim();
            if (!string.IsNullOrEmpty(_cleanToken))
            {
                s = s.Replace(_cleanToken, "<redacted>", StringComparison.Ordinal);
                string escaped = Uri.EscapeDataString(_cleanToken);
                if (!string.Equals(escaped, _cleanToken, StringComparison.Ordinal))
                {
                    s = s.Replace(escaped, "<redacted>", StringComparison.OrdinalIgnoreCase);
                }
            }
            if (s.Length > 200)
            {
                s = s.Substring(0, 200);
            }
            return s;
        }

        private void HandleTransientOrCreateFailure(bool isCreate, bool isConfirmedTelegram429, double? retryAfterSec, string errorSummary)
        {
            long nowMs = _clock.MonotonicMilliseconds;
            lock (_sync)
            {
                _errorCount++;
                if (!string.IsNullOrEmpty(errorSummary))
                {
                    _lastError = errorSummary;
                }
                if (isCreate && !isConfirmedTelegram429)
                {
                    // At-most-once create guarantee: never send a second sendMessage after an ambiguous or non-429 result.
                    _disabled = true;
                    return;
                }

                if (isConfirmedTelegram429)
                {
                    double delaySec = retryAfterSec.HasValue && retryAfterSec.Value > 0.0 ? retryAfterSec.Value : 15.0;
                    long candidate = nowMs + (long)Math.Ceiling((delaySec + 1.0) * 1000.0);
                    if (candidate > _backoffUntilMs)
                    {
                        _backoffUntilMs = candidate;
                    }
                    return;
                }

                _consecutiveErrors++;
                double backoffSec = Math.Min(120.0, 15.0 * Math.Pow(2.0, Math.Min(_consecutiveErrors - 1, 3)));
                if (retryAfterSec.HasValue && retryAfterSec.Value > backoffSec)
                {
                    backoffSec = Math.Min(300.0, retryAfterSec.Value);
                }
                long nextAllowed = nowMs + (long)Math.Ceiling(backoffSec * 1000.0);
                if (nextAllowed > _backoffUntilMs)
                {
                    _backoffUntilMs = nextAllowed;
                }
            }
        }

        private static bool IsTerminalEditError(int errorCode, string description)
        {
            if (errorCode == 401 || errorCode == 403)
            {
                return true;
            }
            if (errorCode == 400 && !string.IsNullOrEmpty(description))
            {
                if (description.IndexOf("message to edit not found", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    description.IndexOf("MESSAGE_ID_INVALID", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    description.IndexOf("chat not found", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    description.IndexOf("message can't be edited", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    return true;
                }
            }
            return false;
        }

        private static bool TryParseTelegramJson(
            string json,
            out bool ok,
            out bool hasErrorCode,
            out int errorCode,
            out string description,
            out double? retryAfterSec,
            out long messageId)
        {
            ok = false;
            hasErrorCode = false;
            errorCode = 0;
            description = string.Empty;
            retryAfterSec = null;
            messageId = 0;

            if (string.IsNullOrWhiteSpace(json))
            {
                return false;
            }

            try
            {
                using (var doc = JsonDocument.Parse(json))
                {
                    if (doc.RootElement.ValueKind != JsonValueKind.Object)
                    {
                        return false;
                    }

                    if (!doc.RootElement.TryGetProperty("ok", out JsonElement okElem) ||
                        (okElem.ValueKind != JsonValueKind.True && okElem.ValueKind != JsonValueKind.False))
                    {
                        return false;
                    }
                    ok = okElem.GetBoolean();

                    if (doc.RootElement.TryGetProperty("error_code", out JsonElement errElem) &&
                        errElem.ValueKind == JsonValueKind.Number &&
                        errElem.TryGetInt32(out int parsedErr))
                    {
                        hasErrorCode = true;
                        errorCode = parsedErr;
                    }

                    if (doc.RootElement.TryGetProperty("description", out JsonElement descElem) &&
                        descElem.ValueKind == JsonValueKind.String)
                    {
                        description = descElem.GetString() ?? string.Empty;
                    }

                    if (doc.RootElement.TryGetProperty("parameters", out JsonElement paramsElem) &&
                        paramsElem.ValueKind == JsonValueKind.Object &&
                        paramsElem.TryGetProperty("retry_after", out JsonElement retryElem))
                    {
                        if (retryElem.ValueKind == JsonValueKind.Number && retryElem.TryGetDouble(out double d) && double.IsFinite(d) && d >= 0.0)
                        {
                            retryAfterSec = d;
                        }
                    }

                    if (doc.RootElement.TryGetProperty("result", out JsonElement resultElem) &&
                        resultElem.ValueKind == JsonValueKind.Object &&
                        resultElem.TryGetProperty("message_id", out JsonElement msgIdElem) &&
                        msgIdElem.ValueKind == JsonValueKind.Number &&
                        msgIdElem.TryGetInt64(out long parsedId) &&
                        parsedId > 0)
                    {
                        messageId = parsedId;
                    }

                    return true;
                }
            }
            catch
            {
                return false;
            }
        }

        private static double? TryParseRetryAfterHeader(HttpResponseMessage response, DateTimeOffset utcNow)
        {
            if (response == null || response.Headers == null || response.Headers.RetryAfter == null)
            {
                return null;
            }

            var retryAfter = response.Headers.RetryAfter;
            if (retryAfter.Delta.HasValue)
            {
                double sec = retryAfter.Delta.Value.TotalSeconds;
                return sec >= 0.0 ? sec : 0.0;
            }
            if (retryAfter.Date.HasValue)
            {
                double sec = (retryAfter.Date.Value - utcNow).TotalSeconds;
                return sec >= 0.0 ? Math.Ceiling(sec) : 0.0;
            }
            return null;
        }

        public static string EscapeHtml(string value)
        {
            if (string.IsNullOrEmpty(value))
            {
                return string.Empty;
            }

            return value
                .Replace("&", "&amp;")
                .Replace("<", "&lt;")
                .Replace(">", "&gt;")
                .Replace("\"", "&quot;");
        }

        public static string FormatDuration(long totalSeconds)
        {
            if (totalSeconds < 0) totalSeconds = 0;
            long hours = totalSeconds / 3600;
            long minutes = (totalSeconds % 3600) / 60;
            long seconds = totalSeconds % 60;
            if (hours > 0)
            {
                return string.Format(CultureInfo.InvariantCulture, "{0}h{1:D2}m{2:D2}s", hours, minutes, seconds);
            }
            if (minutes > 0)
            {
                return string.Format(CultureInfo.InvariantCulture, "{0}m{1:D2}s", minutes, seconds);
            }
            return string.Format(CultureInfo.InvariantCulture, "{0}s", seconds);
        }

        public static string FormatBytes(long bytes)
        {
            if (bytes < 0) return "n/a";
            double mib = bytes / (1024.0 * 1024.0);
            if (mib >= 1024.0)
            {
                return string.Format(CultureInfo.InvariantCulture, "{0:F2}GiB", mib / 1024.0);
            }
            return string.Format(CultureInfo.InvariantCulture, "{0:F0}MiB", mib);
        }

        public static string FormatTelemetryHtml(
            TelemetrySample sample,
            string runLabel,
            string runUrl,
            bool isFinal,
            bool isHighMem,
            string stopReason,
            int totalTasks,
            int completedTasks,
            int failedTasks,
            long? lastDoneAgeSeconds,
            double peakMemLoadPercent,
            double peakCpuPercent,
            long peakChildCount,
            long peakChildWorkingSetBytes,
            long minDiskFreeBytes,
            int highMemoryAlertCount,
            TelemetryTaskTiming[] activeTasks)
        {
            if (sample == null)
            {
                return string.Empty;
            }

            string icon;
            string stateLabel;
            if (isFinal)
            {
                if (string.Equals(stopReason, "Completed", StringComparison.OrdinalIgnoreCase))
                {
                    icon = "\u2705";
                    stateLabel = "completed";
                }
                else if (!string.IsNullOrWhiteSpace(stopReason))
                {
                    icon = "\u26A0\uFE0F";
                    stateLabel = stopReason.Trim();
                }
                else
                {
                    icon = "\u23F9\uFE0F";
                    stateLabel = "stopped";
                }
            }
            else if (isHighMem)
            {
                icon = "\U0001F6A8";
                stateLabel = "high-mem";
            }
            else
            {
                icon = "\U0001F4E1";
                stateLabel = "running";
            }

            string safeLabel = EscapeHtml(string.IsNullOrWhiteSpace(runLabel) ? "Dumplings" : runLabel.Trim());
            string runPart = (!string.IsNullOrWhiteSpace(runUrl) &&
                              (runUrl.StartsWith("https://", StringComparison.OrdinalIgnoreCase) ||
                               runUrl.StartsWith("http://", StringComparison.OrdinalIgnoreCase)))
                ? string.Format(CultureInfo.InvariantCulture, "<a href=\"{0}\">{1}</a>", EscapeHtml(runUrl.Trim()), safeLabel)
                : safeLabel;

            var sb = new StringBuilder(384);
            sb.AppendFormat(
                CultureInfo.InvariantCulture,
                "{0} <b>Telemetry</b> \u00B7 {1} ({2} \u00B7 {3})",
                icon,
                runPart,
                EscapeHtml(stateLabel),
                FormatDuration(sample.ElapsedMs / 1000));

            sb.Append('\n');
            if (totalTasks > 0)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "Tasks: {0}/{1}", completedTasks, totalTasks);
            }
            else
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, "Tasks: {0} done", completedTasks);
            }
            sb.AppendFormat(CultureInfo.InvariantCulture, " \u00B7 {0} act", sample.ActiveTaskCount);
            if (failedTasks > 0)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, " \u00B7 {0} fail", failedTasks);
            }
            if (!isFinal && lastDoneAgeSeconds.HasValue && lastDoneAgeSeconds.Value >= 0)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, " \u00B7 lastDone {0}", FormatDuration(lastDoneAgeSeconds.Value));
            }

            string memLoadPart = sample.TotalAvailableMemoryBytes > 0
                ? string.Format(CultureInfo.InvariantCulture, "{0:F1}% (pk {1:F1}%)", sample.SystemMemoryLoadPercent, peakMemLoadPercent)
                : "n/a";
            sb.Append('\n');
            sb.AppendFormat(
                CultureInfo.InvariantCulture,
                "Mem: gcLoad {0} \u00B7 ws {1} / priv {2} / mgd {3}",
                memLoadPart,
                FormatBytes(sample.WorkingSetBytes),
                FormatBytes(sample.PrivateMemoryBytes),
                FormatBytes(sample.ManagedHeapBytes));

            string diskPart = sample.DiskAvailableFreeBytes >= 0
                ? (minDiskFreeBytes >= 0
                    ? string.Format(
                        CultureInfo.InvariantCulture,
                        "{0:F1}GiB (min {1:F1})",
                        sample.DiskAvailableFreeBytes / (1024.0 * 1024.0 * 1024.0),
                        minDiskFreeBytes / (1024.0 * 1024.0 * 1024.0))
                    : string.Format(
                        CultureInfo.InvariantCulture,
                        "{0:F1}GiB",
                        sample.DiskAvailableFreeBytes / (1024.0 * 1024.0 * 1024.0)))
                : "n/a";

            sb.Append('\n');
            sb.AppendFormat(
                CultureInfo.InvariantCulture,
                "CPU/IO: {0:F0}% (pk {1:F0}%) \u00B7 thr {2} \u00B7 tp {3}/{4} \u00B7 hdl {5} \u00B7 disk {6}",
                sample.ProcessCpuPercent,
                peakCpuPercent,
                sample.ThreadCount,
                sample.ThreadPoolThreadCount,
                sample.ThreadPoolPendingWorkItems,
                sample.HandleCount,
                diskPart);

            if (sample.ChildProcessCount > 0 || peakChildCount > 0)
            {
                sb.Append('\n');
                sb.AppendFormat(
                    CultureInfo.InvariantCulture,
                    "Child: {0} ({1}, pk {2}/{3})",
                    sample.ChildProcessCount,
                    FormatBytes(sample.ChildWorkingSetBytes),
                    peakChildCount,
                    FormatBytes(peakChildWorkingSetBytes));
                if (sample.ChildProcessCount > 0 && !string.IsNullOrEmpty(sample.TopChildProcessName))
                {
                    string topName = sample.TopChildProcessName.Length > 32
                        ? sample.TopChildProcessName.Substring(0, 32)
                        : sample.TopChildProcessName;
                    sb.AppendFormat(
                        CultureInfo.InvariantCulture,
                        " top: <code>{0}</code> {1}",
                        EscapeHtml(topName),
                        FormatBytes(sample.TopChildWorkingSetBytes));
                }
            }

            if (!isFinal && activeTasks != null && activeTasks.Length > 0)
            {
                sb.Append("\nRunning: ");
                int count = Math.Min(activeTasks.Length, 3);
                for (int i = 0; i < count; i++)
                {
                    if (i > 0) sb.Append(", ");
                    string taskName = activeTasks[i].Task ?? string.Empty;
                    if (taskName.Length > 48)
                    {
                        taskName = taskName.Substring(0, 45) + "...";
                    }
                    sb.AppendFormat(
                        CultureInfo.InvariantCulture,
                        "<code>{0}</code> {1}",
                        EscapeHtml(taskName),
                        FormatDuration((long)(activeTasks[i].ElapsedMs / 1000.0)));
                }
            }

            string sampleClock = sample.TimestampUtc;
            if (DateTimeOffset.TryParse(sample.TimestampUtc, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out DateTimeOffset parsedUtc))
            {
                sampleClock = parsedUtc.ToUniversalTime().ToString("HH:mm:ss'Z'", CultureInfo.InvariantCulture);
            }
            sb.Append('\n');
            sb.AppendFormat(CultureInfo.InvariantCulture, "Sample: {0}", EscapeHtml(sampleClock));
            if (highMemoryAlertCount > 0)
            {
                sb.AppendFormat(CultureInfo.InvariantCulture, " \u00B7 highMem={0}", highMemoryAlertCount);
            }

            return sb.ToString();
        }

        public void Dispose()
        {
            lock (_sync)
            {
                if (_disposed)
                {
                    return;
                }
                _disposed = true;
                _closing = true;
                _pendingRoutineText = null;
                _finalText = null;
                Monitor.PulseAll(_sync);
            }

            CancelShutdownQuietly();
            JoinWorkerWithDeadline(500);

            try { _httpClient.Dispose(); } catch { }
            try { _shutdownCts.Dispose(); } catch { }
        }
    }
}
