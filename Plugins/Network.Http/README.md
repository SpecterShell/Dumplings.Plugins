# Network.Http

Shared cross-worker HTTP rate limiting, cooldown propagation, `Retry-After` parsing, and retry-delay budget validation for Dumplings plugins.

## Capabilities

- **Atomic multi-bucket admission (`NetworkRateLimiter`)**: Enforces concurrency limits, completion-to-start or start-to-start spacing, rolling request windows, and monotonic shared cooldowns across `ThreadJob` workers (via `$Global:DumplingsStorage`) and `ProcessWorker` child processes (via non-blocking Coordinator RPC).
- **Crash-safe leases**: Leases carry opaque IDs, unique worker-instance IDs, and bounded expiry; exited or timed-out process workers are reclaimed and revoked immediately via the `worker:process-exited` coordinator hook so queued RPCs from exited workers cannot acquire new leases. `LeaseDurationSeconds` (minimum 30s, default 180s) must exceed the combined HTTP `ConnectionTimeoutSeconds + OperationTimeoutSeconds` of protected requests.
- **Bounded `Retry-After` & reset parsing (`RetryAfterParser`)**: Parses delta-seconds, RFC HTTP-date values, and Unix `x-ratelimit-reset` timestamps while rejecting negative, NaN, infinite, or over-budget waits.
- **Native session retry guard (`Disable-WebSessionNativeRetry`)**: Prevents reused `WebRequestSession` objects from silently retaining positive `MaximumRetryCount` values when `-MaximumRetryCount 0` is bound.
