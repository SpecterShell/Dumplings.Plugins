// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;

namespace Dumplings.Installers.QSetup
{
    public sealed class QSetupRecordEntry
    {
        public string Name { get; set; } = string.Empty;
        public bool Required { get; set; }
        public string Stamp { get; set; } = string.Empty;
        public long Offset { get; set; }
        public long CompressedLength { get; set; }
        public long NextOffset { get; set; }
        public long? ContentLength { get; set; }
        public byte[] Content { get; set; }
        public string SourcePath { get; set; }
        public string SourceRole { get; set; }
        public long DataEndOffset { get; set; }
    }

    public sealed class QSetupRecordTableResult
    {
        public QSetupRecordEntry[] Records { get; set; } = Array.Empty<QSetupRecordEntry>();
        public long EndOffset { get; set; }
        public string FailureMessage { get; set; }
    }

    internal sealed class BoundedSubStream : Stream
    {
        private readonly Stream _inner;
        private readonly long _start;
        private readonly long _length;
        private long _pos;

        public BoundedSubStream(Stream inner, long start, long length)
        {
            _inner = inner;
            _start = start;
            _length = length;
            _pos = 0;
        }

        public override bool CanRead => true;
        public override bool CanSeek => true;
        public override bool CanWrite => false;
        public override long Length => _length;
        public override long Position
        {
            get => _pos;
            set
            {
                if (value < 0 || value > _length) throw new ArgumentOutOfRangeException(nameof(value));
                _pos = value;
            }
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            long remaining = _length - _pos;
            if (remaining <= 0) return 0;
            int toRead = (int)Math.Min(count, remaining);
            _inner.Position = _start + _pos;
            int n = _inner.Read(buffer, offset, toRead);
            _pos += n;
            return n;
        }

        public override int Read(Span<byte> buffer)
        {
            long remaining = _length - _pos;
            if (remaining <= 0) return 0;
            int toRead = (int)Math.Min(buffer.Length, remaining);
            _inner.Position = _start + _pos;
            int n = _inner.Read(buffer.Slice(0, toRead));
            _pos += n;
            return n;
        }

        public override long Seek(long offset, SeekOrigin origin)
        {
            long target = origin switch
            {
                SeekOrigin.Begin => offset,
                SeekOrigin.Current => _pos + offset,
                SeekOrigin.End => _length + offset,
                _ => throw new ArgumentOutOfRangeException(nameof(origin))
            };
            if (target < 0 || target > _length) throw new IOException("Seek outside bounded range.");
            _pos = target;
            return _pos;
        }

        public override void Flush() { }
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }

    public static class QSetupRecordReader
    {
        private static bool TryParseHeader(ReadOnlySpan<byte> headerBytes, out string name, out bool required, out string stamp)
        {
            name = null;
            required = false;
            stamp = null;
            if (headerBytes.Length < 5 || headerBytes[0] != (byte)'|' || headerBytes[headerBytes.Length - 1] != (byte)'|')
                return false;

            int secondPipe = -1;
            for (int i = 1; i < headerBytes.Length - 1; i++)
            {
                if (headerBytes[i] == (byte)'|')
                {
                    if (secondPipe >= 0) return false;
                    secondPipe = i;
                }
            }
            if (secondPipe <= 1 || secondPipe >= headerBytes.Length - 2)
                return false;

            int nameEnd = secondPipe;
            if (headerBytes[nameEnd - 1] == (byte)'*')
            {
                required = true;
                nameEnd--;
            }
            if (nameEnd <= 1) return false;
            for (int i = 1; i < nameEnd; i++)
            {
                if (headerBytes[i] == (byte)'*' || headerBytes[i] == (byte)'|')
                    return false;
            }
            for (int i = secondPipe + 1; i < headerBytes.Length - 1; i++)
            {
                byte b = headerBytes[i];
                if (b < (byte)'0' || b > (byte)'9')
                    return false;
            }
            name = Encoding.ASCII.GetString(headerBytes.Slice(1, nameEnd - 1));
            stamp = Encoding.ASCII.GetString(headerBytes.Slice(secondPipe + 1, headerBytes.Length - secondPipe - 2));
            return true;
        }

        public static QSetupRecordEntry ReadRecord(
            Stream stream,
            long offset,
            long recordTableEnd,
            long maxRecordBytes,
            bool readContent,
            long maxContentBytes)
        {
            if (recordTableEnd > stream.Length)
                throw new InvalidOperationException("The QSetup record boundary exceeds the file length");
            if (offset < 0 || offset + 4 > recordTableEnd)
                throw new InvalidOperationException("The QSetup record length is truncated");

            Span<byte> lenBuf = stackalloc byte[4];
            stream.Position = offset;
            int lr = 0;
            while (lr < 4)
            {
                int n = stream.Read(lenBuf.Slice(lr));
                if (n <= 0) throw new InvalidOperationException("The QSetup record length is truncated");
                lr += n;
            }
            uint compressedLength = BinaryPrimitives.ReadUInt32LittleEndian(lenBuf);
            if (compressedLength == 0 || compressedLength > maxRecordBytes)
                throw new InvalidOperationException("The QSetup record length is invalid");
            if (compressedLength > recordTableEnd - offset - 4)
                throw new InvalidOperationException("The QSetup record data is truncated");

            using var sub = new BoundedSubStream(stream, offset + 4, compressedLength);
            using var zlib = new ZLibStream(sub, CompressionMode.Decompress, leaveOpen: true);

            byte[] hdrBuf = ArrayPool<byte>.Shared.Rent(4096);
            try
            {
                int hdrLen = 0;
                int pipeCount = 0;
                while (hdrLen < 4096 && pipeCount < 3)
                {
                    int b = zlib.ReadByte();
                    if (b < 0) break;
                    hdrBuf[hdrLen++] = (byte)b;
                    if (b == '|') pipeCount++;
                }
                if (!TryParseHeader(hdrBuf.AsSpan(0, hdrLen), out string name, out bool required, out string stamp))
                    throw new InvalidOperationException("The QSetup record header is invalid");

                if (zlib.ReadByte() != 0)
                    throw new InvalidOperationException("The QSetup record body marker is invalid");

                byte[] content = null;
                long? contentLength = null;
                if (readContent)
                {
                    using var ms = new MemoryStream();
                    byte[] copyBuf = ArrayPool<byte>.Shared.Rent(65536);
                    long written = 0;
                    try
                    {
                        int n;
                        while ((n = zlib.Read(copyBuf, 0, copyBuf.Length)) > 0)
                        {
                            written += n;
                            if (written > maxContentBytes)
                                throw new InvalidOperationException($"The QSetup record exceeds the {maxContentBytes}-byte content limit");
                            ms.Write(copyBuf, 0, n);
                        }
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(copyBuf);
                    }
                    content = ms.ToArray();
                    contentLength = written;
                }

                return new QSetupRecordEntry
                {
                    Name = name,
                    Required = required,
                    Stamp = stamp,
                    Offset = offset,
                    CompressedLength = compressedLength,
                    NextOffset = offset + 4L + compressedLength,
                    ContentLength = contentLength,
                    Content = content
                };
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(hdrBuf);
            }
        }

        public static long ExportRecordToFile(
            Stream stream,
            long offset,
            long recordTableEnd,
            long maxRecordBytes,
            string destinationPath,
            long maxContentBytes)
        {
            if (recordTableEnd > stream.Length)
                throw new InvalidOperationException("The QSetup record boundary exceeds the file length");
            if (offset < 0 || offset + 4 > recordTableEnd)
                throw new InvalidOperationException("The QSetup record length is truncated");

            Span<byte> lenBuf = stackalloc byte[4];
            stream.Position = offset;
            int lr = 0;
            while (lr < 4)
            {
                int n = stream.Read(lenBuf.Slice(lr));
                if (n <= 0) throw new InvalidOperationException("The QSetup record length is truncated");
                lr += n;
            }
            uint compressedLength = BinaryPrimitives.ReadUInt32LittleEndian(lenBuf);
            if (compressedLength == 0 || compressedLength > maxRecordBytes)
                throw new InvalidOperationException("The QSetup record length is invalid");
            if (compressedLength > recordTableEnd - offset - 4)
                throw new InvalidOperationException("The QSetup record data is truncated");

            using var sub = new BoundedSubStream(stream, offset + 4, compressedLength);
            using var zlib = new ZLibStream(sub, CompressionMode.Decompress, leaveOpen: true);

            byte[] hdrBuf = ArrayPool<byte>.Shared.Rent(4096);
            try
            {
                int hdrLen = 0;
                int pipeCount = 0;
                while (hdrLen < 4096 && pipeCount < 3)
                {
                    int b = zlib.ReadByte();
                    if (b < 0) break;
                    hdrBuf[hdrLen++] = (byte)b;
                    if (b == '|') pipeCount++;
                }
                if (!TryParseHeader(hdrBuf.AsSpan(0, hdrLen), out _, out _, out _))
                    throw new InvalidOperationException("The QSetup record header is invalid");

                if (zlib.ReadByte() != 0)
                    throw new InvalidOperationException("The QSetup record body marker is invalid");
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(hdrBuf);
            }

            string parent = Path.GetDirectoryName(destinationPath);
            if (!string.IsNullOrEmpty(parent))
                Directory.CreateDirectory(parent);

            byte[] copyBuf = ArrayPool<byte>.Shared.Rent(65536);
            FileStream output = null;
            try
            {
                output = new FileStream(destinationPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536);
                long written = 0;
                int n;
                while ((n = zlib.Read(copyBuf, 0, copyBuf.Length)) > 0)
                {
                    written += n;
                    if (written > maxContentBytes)
                        throw new InvalidOperationException($"The QSetup record exceeds the {maxContentBytes}-byte content limit");
                    output.Write(copyBuf, 0, n);
                }
                output.Dispose();
                output = null;
                return written;
            }
            catch
            {
                if (output != null)
                {
                    output.Dispose();
                    output = null;
                }
                try { File.Delete(destinationPath); } catch { }
                throw;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(copyBuf);
            }
        }

        public static QSetupRecordTableResult ReadRecordTable(
            Stream stream,
            long startOffset,
            long recordTableEnd,
            long maxRecordBytes,
            int maxRecords)
        {
            var records = new List<QSetupRecordEntry>();
            long offset = startOffset;
            string failure = null;
            while (offset + 4 <= recordTableEnd && records.Count < maxRecords)
            {
                QSetupRecordEntry rec;
                try
                {
                    rec = ReadRecord(stream, offset, recordTableEnd, maxRecordBytes, false, 0);
                }
                catch (Exception ex)
                {
                    failure = ex.Message;
                    break;
                }
                records.Add(rec);
                if (rec.NextOffset <= offset)
                {
                    failure = "The QSetup record table does not advance.";
                    break;
                }
                offset = rec.NextOffset;
            }
            return new QSetupRecordTableResult
            {
                Records = records.ToArray(),
                EndOffset = offset,
                FailureMessage = failure
            };
        }
    }
}
