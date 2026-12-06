// SPDX-License-Identifier: Apache-2.0

using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Threading;
using System.Threading.Tasks;

namespace Dumplings.WinGetDownload
{
    /// <summary>A completed range without source URLs, headers, or credentials.</summary>
    public sealed class HttpRangeRead
    {
        public long Offset { get; }
        public int Length { get; }
        public int RequestNumber { get; }
        internal HttpRangeRead(long offset, int length, int requestNumber)
        { Offset = offset; Length = length; RequestNumber = requestNumber; }
    }

    // One reader and a bounded block cache. This is metadata transport, not hash or signer evidence.
    public sealed class HttpRangeStream : Stream
    {
        private const int MaximumRedirects = 5;
        private const int CachedBlockLimit = 8;
        private readonly HttpClient client;
        private readonly CancellationTokenSource deadline;
        private readonly int maxRequests;
        private readonly long maxBytes;
        private readonly int blockSize;
        private Uri finalUri;
        private EntityTagHeaderValue entityTag;
        private long length;
        private long position;
        private readonly LinkedList<(long Start, byte[] Bytes)> blocks = new LinkedList<(long, byte[])>();
        private int requestsUsed;
        private bool requestBudgetDenied;
        private bool failed;
        private bool disposed;
        private readonly List<HttpRangeRead> completedRanges;

        public int RequestsUsed => Volatile.Read(ref requestsUsed);
        public long ResponseBytesRead { get; private set; }
        // Opt-in tracing is bounded by the caller's request budget. Failed bodies
        // remain in ResponseBytesRead but are never described as completed ranges.
        public HttpRangeRead[] CompletedRanges => completedRanges?.ToArray() ?? Array.Empty<HttpRangeRead>();
        public override bool CanRead => !disposed;
        public override bool CanSeek => !disposed;
        public override bool CanWrite => false;

        private sealed class RangeException : IOException
        {
            internal RangeException(string message) : base(message) { }
        }

        private HttpRangeStream(int maxRequests, long maxBytes, int timeoutSec, int blockSize, bool recordRanges)
        {
            if (recordRanges) completedRanges = new List<HttpRangeRead>();
            this.maxRequests = maxRequests;
            this.maxBytes = maxBytes;
            this.blockSize = blockSize;
            deadline = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSec));
            client = new HttpClient(new SocketsHttpHandler
            {
                AllowAutoRedirect = false,
                AutomaticDecompression = DecompressionMethods.None,
                UseCookies = false,
                MaxResponseDrainSize = 0,
                PlaintextStreamFilter = ReserveRequest,
            })
            { Timeout = Timeout.InfiniteTimeSpan };
        }

        public static HttpRangeStream Open(string address, int maxRequests, long maxBytes, int timeoutSec, int blockSize)
            => Open(address, maxRequests, maxBytes, timeoutSec, blockSize, false);

        public static HttpRangeStream Open(string address, int maxRequests, long maxBytes, int timeoutSec, int blockSize, bool recordRanges)
        {
            if (!Uri.TryCreate(address, UriKind.Absolute, out Uri uri) || !IsAllowedUri(uri))
                throw new RangeException("HTTP range transport requires an absolute HTTP or HTTPS URI without user information or a fragment.");
            if (maxRequests <= 0 || maxBytes <= 0 || timeoutSec <= 0 || timeoutSec > 3600 || blockSize <= 0 || blockSize > 1024 * 1024)
                throw new RangeException("HTTP range transport budgets are out of bounds.");

            var stream = new HttpRangeStream(maxRequests, maxBytes, timeoutSec, blockSize, recordRanges);
            try
            {
                stream.blocks.AddFirst((0, stream.Fetch(uri, 0, 1, true)));
                return stream;
            }
            catch
            {
                stream.Dispose();
                throw;
            }
        }

        private static bool IsAllowedUri(Uri uri) =>
            uri.IsAbsoluteUri && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps)
                && uri.Host.Length != 0 && uri.UserInfo.Length == 0 && uri.Fragment.Length == 0;

        private static bool IsRedirect(HttpStatusCode status)
        {
            int code = (int)status;
            return code == 301 || code == 302 || code == 303 || code == 307 || code == 308;
        }

        private ValueTask<Stream> ReserveRequest(SocketsHttpPlaintextStreamFilterContext context, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            // SendAsync can retry a lost connection internally. Each HTTP/1.1
            // request closes its connection, so this gate also counts those retries.
            for (int used = RequestsUsed; used < maxRequests; used = RequestsUsed)
            {
                if (Interlocked.CompareExchange(ref requestsUsed, used + 1, used) == used)
                    return new ValueTask<Stream>(context.PlaintextStream);
            }
            Volatile.Write(ref requestBudgetDenied, true);
            throw new RangeException("HTTP range request budget exhausted.");
        }

        private void EnsureOpen()
        {
            EnsureNotDisposed();
            if (failed) throw new RangeException("HTTP range stream cannot be used after a failed request.");
            if (deadline.IsCancellationRequested) throw new RangeException("HTTP range time budget exceeded.");
        }

        private void EnsureNotDisposed()
        {
            if (disposed) throw new ObjectDisposedException(nameof(HttpRangeStream));
        }

        private byte[] Fetch(Uri uri, long start, int count, bool opening)
        {
            try
            {
                return FetchAsync(uri, start, count, opening).GetAwaiter().GetResult();
            }
            catch (RangeException)
            {
                failed = true;
                throw;
            }
            catch (OperationCanceledException)
            {
                failed = true;
                throw new RangeException("HTTP range time budget exceeded.");
            }
            catch (EndOfStreamException)
            {
                failed = true;
                throw new RangeException("HTTP range response body was shorter than the requested range.");
            }
            catch (Exception error) when (error is HttpRequestException || error is IOException ||
                error is FormatException || error is InvalidOperationException)
            {
                // HttpClient errors may include a signed URI, header, or proxy credentials.
                failed = true;
                if (Volatile.Read(ref requestBudgetDenied)) throw new RangeException("HTTP range request budget exhausted.");
                throw new RangeException("HTTP range request or response body failed.");
            }
        }

        private async Task<byte[]> FetchAsync(Uri uri, long start, int count, bool opening)
        {
            long end = start + (count - 1L);
            CancellationToken token = deadline.Token;

            for (int redirects = 0; ; redirects++)
            {
                token.ThrowIfCancellationRequested();
                if (RequestsUsed >= maxRequests) throw new RangeException("HTTP range request budget exhausted.");
                if (count > maxBytes - ResponseBytesRead) throw new RangeException("HTTP range byte budget exhausted.");
                using var request = new HttpRequestMessage(HttpMethod.Get, uri)
                {
                    Version = HttpVersion.Version11,
                    VersionPolicy = HttpVersionPolicy.RequestVersionExact,
                };
                request.Headers.ConnectionClose = true;
                request.Headers.Range = new RangeHeaderValue(start, end);
                request.Headers.AcceptEncoding.ParseAdd("identity");
                if (!opening) request.Headers.IfMatch.Add(entityTag);

                using HttpResponseMessage response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
                if (IsRedirect(response.StatusCode))
                {
                    if (!opening) throw new RangeException("HTTP range final URI changed after opening.");
                    if (redirects >= MaximumRedirects) throw new RangeException("HTTP range redirect limit exceeded.");
                    Uri location = response.Headers.Location;
                    if (location == null || !Uri.TryCreate(uri, location, out Uri next) || !IsAllowedUri(next) ||
                        (uri.Scheme == Uri.UriSchemeHttps && next.Scheme != Uri.UriSchemeHttps))
                        throw new RangeException("HTTP range redirect was not permitted.");
                    uri = next;
                    continue;
                }
                if (response.StatusCode == HttpStatusCode.OK)
                    throw new RangeException("HTTP range server returned a full response; no installer body was read.");
                if (response.StatusCode == HttpStatusCode.PreconditionFailed)
                    throw new RangeException("HTTP range object changed after opening.");
                if (response.StatusCode != HttpStatusCode.PartialContent)
                    throw new RangeException("HTTP range server did not return 206 Partial Content.");
                if (!string.Equals(response.RequestMessage?.RequestUri?.AbsoluteUri, uri.AbsoluteUri, StringComparison.Ordinal))
                    throw new RangeException("HTTP range final URI did not match the request.");

                HttpContentHeaders headers = response.Content.Headers;
                ContentRangeHeaderValue range = headers.ContentRange;
                if (!headers.NonValidated.TryGetValues("Content-Range", out var ranges) || ranges.Count != 1 ||
                    range == null || !string.Equals(range.Unit, "bytes", StringComparison.OrdinalIgnoreCase) ||
                    range.From != start || range.To != end || !range.Length.HasValue || range.Length.Value <= end ||
                    (!opening && range.Length.Value != length))
                    throw new RangeException("HTTP range response had an invalid Content-Range.");
                var tag = response.Headers.ETag;
                if (!response.Headers.NonValidated.TryGetValues("ETag", out var tags) || tags.Count != 1 ||
                    tag == null || tag.IsWeak || tag.Tag == "*")
                    throw new RangeException("HTTP range response did not supply a strong ETag.");
                if (!opening && !string.Equals(tag.Tag, entityTag.Tag, StringComparison.Ordinal))
                    throw new RangeException("HTTP range object changed after opening.");
                foreach (string encoding in headers.ContentEncoding)
                {
                    if (!string.Equals(encoding, "identity", StringComparison.OrdinalIgnoreCase))
                        throw new RangeException("HTTP range response used a non-identity content encoding.");
                }
                foreach (TransferCodingHeaderValue encoding in response.Headers.TransferEncoding)
                {
                    if (!string.Equals(encoding.Value, "chunked", StringComparison.OrdinalIgnoreCase))
                        throw new RangeException("HTTP range response used an unsupported transfer coding.");
                }
                if (string.Equals(headers.ContentType?.MediaType, "multipart/byteranges", StringComparison.OrdinalIgnoreCase))
                    throw new RangeException("HTTP range response unexpectedly contained multiple ranges.");
                long? contentLength = headers.ContentLength;
                if (contentLength.HasValue && contentLength.Value != count)
                    throw new RangeException("HTTP range response had an invalid Content-Length.");
                if (!contentLength.HasValue && count >= maxBytes - ResponseBytesRead)
                    throw new RangeException("HTTP range byte budget cannot accommodate checking the unframed body.");

                // No body bytes are exposed until the complete validated block is available.
                var bytes = new byte[count];
                using Stream body = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
                int read = 0;
                while (read < count)
                {
                    int received = await body.ReadAsync(bytes.AsMemory(read), token).ConfigureAwait(false);
                    if (received == 0) throw new EndOfStreamException();
                    read += received;
                    ResponseBytesRead += received;
                }
                if (!contentLength.HasValue && await body.ReadAsync(new byte[1], token).ConfigureAwait(false) != 0)
                {
                    ResponseBytesRead++;
                    throw new RangeException("HTTP range response body was longer than the requested range.");
                }
                token.ThrowIfCancellationRequested();

                if (opening)
                {
                    finalUri = uri;
                    entityTag = tag;
                    length = range.Length.Value;
                }
                completedRanges?.Add(new HttpRangeRead(start, count, RequestsUsed));
                return bytes;
            }
        }

        public override long Length
        {
            get { EnsureNotDisposed(); return length; }
        }

        public override long Position
        {
            get { EnsureNotDisposed(); return position; }
            set { Seek(value, SeekOrigin.Begin); }
        }

        public override long Seek(long offset, SeekOrigin origin)
        {
            // Cursor restoration is local and must remain possible after an I/O
            // failure. Reads still reject a failed or expired transport.
            EnsureNotDisposed();
            long originPosition = origin switch
            {
                SeekOrigin.Begin => 0,
                SeekOrigin.Current => position,
                SeekOrigin.End => length,
                _ => throw new ArgumentOutOfRangeException(nameof(origin))
            };
            long sought;
            try { sought = checked(originPosition + offset); }
            catch (OverflowException) { throw new IOException("HTTP range seek overflowed the stream position."); }
            if (sought < 0) throw new IOException("HTTP range seek precedes the start of the stream.");
            return position = sought;
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            ValidateBufferArguments(buffer, offset, count);
            return Read(buffer.AsSpan(offset, count));
        }

        public override int Read(Span<byte> buffer)
        {
            EnsureOpen();
            if (buffer.IsEmpty || position >= length) return 0;
            int offset = (int)(position % blockSize);
            long start = position - offset;
            var node = blocks.First;
            while (node != null && node.Value.Start != start) node = node.Next;

            var bytes = node?.Value.Bytes;
            if (bytes == null || offset >= bytes.Length)
            {
                int count = (int)Math.Min(blockSize, Math.Min(length - start, maxBytes - ResponseBytesRead));
                if (offset >= count)
                {
                    failed = true;
                    throw new RangeException("HTTP range byte budget exhausted.");
                }
                bytes = Fetch(finalUri, start, count, false);
                if (node != null) blocks.Remove(node);
                else if (blocks.Count == CachedBlockLimit) blocks.RemoveLast();
                blocks.AddFirst((start, bytes));
            }
            else if (node != blocks.First)
            {
                blocks.Remove(node);
                blocks.AddFirst(node);
            }
            int available = Math.Min(buffer.Length, bytes.Length - offset);
            bytes.AsSpan(offset, available).CopyTo(buffer);
            position += available;
            return available;
        }

        public override void Flush() { EnsureOpen(); }
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            if (disposing && !disposed)
            {
                disposed = true;
                blocks.Clear();
                client.Dispose();
                deadline.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
