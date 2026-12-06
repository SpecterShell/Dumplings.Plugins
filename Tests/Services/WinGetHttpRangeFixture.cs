// SPDX-License-Identifier: Apache-2.0

using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Dumplings.Tests
{
    public sealed class HttpRangeFixture : IDisposable
    {
        public sealed class Request
        {
            public string Method { get; init; }
            public string Target { get; init; }
            public Dictionary<string, string> Headers { get; init; }
            public int StatusCode { get; set; }
            public int BodyBytesWritten { get; set; }
        }

        private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;
        private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
        private readonly CancellationTokenSource stop = new CancellationTokenSource();
        private readonly string mode;
        private readonly long length;
        private readonly byte[] content;
        private readonly string filePath;
        private readonly Task worker;
        public readonly ConcurrentQueue<Request> Requests = new ConcurrentQueue<Request>();
        public string Url { get; }

        public HttpRangeFixture(string mode, long length, byte[] content)
            : this(mode, length, content, null) { }

        public static HttpRangeFixture FromFile(string mode, string path)
        {
            string resolved = Path.GetFullPath(path);
            return new HttpRangeFixture(mode, new FileInfo(resolved).Length, null, resolved);
        }

        private HttpRangeFixture(string mode, long length, byte[] content, string filePath)
        {
            this.mode = mode;
            this.length = length;
            this.content = content;
            this.filePath = filePath;
            listener.Start();
            Url = "http://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port + "/start?key=fixture-secret";
            worker = AcceptAsync();
        }

        private async Task AcceptAsync()
        {
            while (!stop.IsCancellationRequested)
            {
                using TcpClient client = await listener.AcceptTcpClientAsync(stop.Token).ConfigureAwait(false);
                try { await RespondAsync(client.GetStream()).ConfigureAwait(false); }
                catch (IOException) { }
            }
        }

        private async Task RespondAsync(NetworkStream stream)
        {
            var token = stop.Token;
            using var reader = new StreamReader(stream, Encoding.ASCII, false, 1024, true);
            string firstLine = await reader.ReadLineAsync(token).ConfigureAwait(false);
            if (firstLine == null) return;
            string[] requestLine = firstLine.Split(' ');
            var request = new Request
            {
                Method = requestLine[0],
                Target = requestLine[1],
                Headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
            };
            for (string line; !string.IsNullOrEmpty(line = await reader.ReadLineAsync(token).ConfigureAwait(false));)
            {
                int separator = line.IndexOf(':');
                request.Headers[line.Substring(0, separator)] = line.Substring(separator + 1).Trim();
            }
            Requests.Enqueue(request);
            int number = Requests.Count;
            if (mode == "DropConnection") return;
            if ((mode == "Redirect" && request.Target.StartsWith("/start?", StringComparison.Ordinal)) ||
                (mode == "ChangedUri" && number > 1))
            {
                request.StatusCode = 302;
                await WriteAsync(stream, "HTTP/1.1 302 Found\r\nLocation: /final?key=fixture-redirect-secret\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return;
            }
            if (mode == "Full" || (mode == "LaterFull" && number > 1))
            {
                request.StatusCode = 200;
                await WriteAsync(stream, "HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\nConnection: close\r\n\r\n");
                await Task.Delay(Timeout.Infinite, token).ConfigureAwait(false);
                return;
            }
            if (mode == "Precondition" && number > 1)
            {
                request.StatusCode = 412;
                await WriteAsync(stream, "HTTP/1.1 412 Precondition Failed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return;
            }
            if (mode == "StallHeaders") await Task.Delay(Timeout.Infinite, token).ConfigureAwait(false);

            if (!request.Headers.TryGetValue("Range", out string range))
            {
                request.StatusCode = 400;
                await WriteAsync(stream, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return;
            }
            string[] bounds = range.Substring(6).Split('-');
            long first = long.Parse(bounds[0], Invariant);
            long last = long.Parse(bounds[1], Invariant);
            var bytes = new byte[checked((int)(last - first + 1))];
            if (filePath != null)
            {
                // Serve even multi-gigabyte fixtures without retaining their payloads.
                using FileStream file = File.OpenRead(filePath);
                file.Position = first;
                await file.ReadExactlyAsync(bytes.AsMemory(), token).ConfigureAwait(false);
            }
            else for (int i = 0; i < bytes.Length; i++) bytes[i] = content == null ? (byte)((first + i) % 251) : content[first + i];
            bool chunked = mode == "Chunked" || mode == "LongChunked";
            string tag = mode switch
            {
                "MissingTag" => "",
                "WeakTag" => "W/\"asset-a\"",
                "ChangedTag" when number > 1 => "\"fixture-secret-tag\"",
                _ => "\"asset-a\"",
            };
            string head = "HTTP/1.1 206 Partial Content\r\nConnection: close\r\n";
            if (tag.Length != 0) head += "ETag: " + tag + "\r\n";
            if (mode == "DuplicateTag") head += "ETag: \"second\"\r\n";
            if (mode != "MissingRange")
                head += FormattableString.Invariant($"Content-Range: bytes {(mode == "WrongStart" ? first + 1 : first)}-{last}/{(mode == "ChangedLength" && number > 1 ? length + 1 : length)}\r\n");
            if (mode == "DuplicateRange") head += "Content-Range: bytes 1-1/8192\r\n";
            if (mode == "Encoded") head += "Content-Encoding: gzip\r\n";
            if (mode == "Multipart") head += "Content-Type: multipart/byteranges; boundary=fixture\r\n";
            if (mode == "TransferCoding") head += "Transfer-Encoding: gzip\r\n";
            head += chunked ? "Transfer-Encoding: chunked\r\n" :
                FormattableString.Invariant($"Content-Length: {bytes.Length + (mode == "WrongContentLength" ? 1 : 0)}\r\n");
            request.StatusCode = 206;
            await WriteAsync(stream, head + "\r\n");
            if (mode == "StallBody" && number > 1) await Task.Delay(Timeout.Infinite, token).ConfigureAwait(false);
            if (chunked) await WriteAsync(stream, (bytes.Length + (mode == "LongChunked" ? 1 : 0)).ToString("X", Invariant) + "\r\n");
            int bodyLength = bytes.Length - (mode == "Truncated" || (mode == "TruncatedLater" && number > 1) ? 1 : 0);
            await stream.WriteAsync(bytes.AsMemory(0, bodyLength), token).ConfigureAwait(false);
            request.BodyBytesWritten = bodyLength;
            if (mode == "LongChunked")
            {
                await WriteAsync(stream, "!");
                request.BodyBytesWritten++;
            }
            if (chunked) await WriteAsync(stream, "\r\n0\r\n\r\n");
        }

        private ValueTask WriteAsync(NetworkStream stream, string text) =>
            stream.WriteAsync(Encoding.ASCII.GetBytes(text).AsMemory(), stop.Token);

        public void Dispose()
        {
            stop.Cancel();
            listener.Stop();
            try { worker.GetAwaiter().GetResult(); }
            catch (OperationCanceledException) { }
            catch (SocketException) when (stop.IsCancellationRequested) { }
            finally { stop.Dispose(); }
        }
    }
}
