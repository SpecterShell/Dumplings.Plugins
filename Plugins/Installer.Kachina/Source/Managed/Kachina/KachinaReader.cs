// SPDX-License-Identifier: Apache-2.0

using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace Dumplings.Kachina
{
    public sealed class KachinaRecord
    {
        public string Name { get; set; }
        public string DisplayName { get; set; }
        public long RawOffset { get; set; }
        public long HeaderLength { get; set; }
        public long DataOffset { get; set; }
        public long Length { get; set; }
        public long EndOffset { get; set; }
    }

    public sealed class KachinaPreIndexInfo
    {
        public long Offset { get; set; }
        public long FieldOffset { get; set; }
        public uint[] Values { get; set; }
        public bool IsCleared { get; set; }
    }

    public sealed class KachinaIndexEntry
    {
        public string Name { get; set; }
        public string DisplayName { get; set; }
        public long Size { get; set; }
        public long RelativeOffset { get; set; }
        public long AbsoluteOffset { get; set; }
        public bool IsValidated { get; set; }
    }

    /// <summary>
    /// Compiled zero-churn binary readers for Kachina TLV record streams, compact indexes,
    /// DOS-stub pre-index blocks, and streaming MD5 verification.
    /// </summary>
    public static class KachinaReader
    {
        private static readonly UTF8Encoding StrictUtf8 = new UTF8Encoding(false, true);
        private static readonly byte[] PreIndexMagic = Encoding.ASCII.GetBytes("!KachinaInstaller!");

        private static int ReadExact(Stream stream, byte[] buffer, int count)
        {
            int total = 0;
            while (total < count)
            {
                int read = stream.Read(buffer, total, count - total);
                if (read <= 0)
                    break;
                total += read;
            }
            return total;
        }

        public static KachinaRecord[] ReadRecordSequence(
            Stream stream,
            long startOffset,
            byte[] magic,
            int maximumRecords,
            int maximumNameBytes)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (magic == null || magic.Length != 4) throw new ArgumentException("Magic must be 4 bytes.", nameof(magic));

            long savedPosition = stream.Position;
            byte[] headerBuf = ArrayPool<byte>.Shared.Rent(Math.Max(64, maximumNameBytes + 16));
            try
            {
                var records = new List<KachinaRecord>(32);
                long length = stream.Length;
                long offset = startOffset;
                byte m0 = magic[0], m1 = magic[1], m2 = magic[2], m3 = magic[3];

                while (offset < length)
                {
                    if (records.Count >= maximumRecords)
                        throw new InvalidOperationException($"The Kachina record stream exceeds the {maximumRecords}-record limit.");
                    if (length - offset < 10)
                        throw new InvalidOperationException($"The Kachina record header at offset {offset} is truncated.");

                    stream.Position = offset;
                    if (ReadExact(stream, headerBuf, 6) != 6)
                        throw new InvalidOperationException($"The Kachina record header at offset {offset} is truncated.");

                    if (headerBuf[0] != m0 || headerBuf[1] != m1 || headerBuf[2] != m2 || headerBuf[3] != m3)
                        throw new InvalidOperationException($"Unexpected data follows the Kachina record stream at offset {offset}.");

                    int nameLength = BinaryPrimitives.ReadUInt16BigEndian(headerBuf.AsSpan(4, 2));
                    if (nameLength <= 0 || nameLength > maximumNameBytes)
                        throw new InvalidOperationException($"The Kachina record at offset {offset} has an invalid {nameLength}-byte name.");

                    long headerLength = 10L + nameLength;
                    if (headerLength > length - offset)
                        throw new InvalidOperationException($"The Kachina record name at offset {offset} is truncated.");

                    int tailLen = nameLength + 4;
                    if (ReadExact(stream, headerBuf, tailLen) != tailLen)
                        throw new InvalidOperationException($"The Kachina record name at offset {offset} is truncated.");

                    string name;
                    try
                    {
                        name = StrictUtf8.GetString(headerBuf, 0, nameLength);
                    }
                    catch (DecoderFallbackException)
                    {
                        throw new InvalidOperationException($"The Kachina record name at offset {offset} is not valid UTF-8.");
                    }

                    long contentLength = BinaryPrimitives.ReadUInt32BigEndian(headerBuf.AsSpan(nameLength, 4));
                    long dataOffset = offset + headerLength;
                    if (contentLength > length - dataOffset)
                        throw new InvalidOperationException($"Kachina record '{name.Replace("\0", "\\0")}' extends beyond the installer.");

                    long endOffset = dataOffset + contentLength;
                    records.Add(new KachinaRecord
                    {
                        Name = name,
                        DisplayName = name.Replace("\0", "\\0"),
                        RawOffset = offset,
                        HeaderLength = headerLength,
                        DataOffset = dataOffset,
                        Length = contentLength,
                        EndOffset = endOffset
                    });
                    offset = endOffset;
                }

                return records.ToArray();
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(headerBuf);
                stream.Position = savedPosition;
            }
        }

        public static KachinaPreIndexInfo ReadPreIndex(Stream stream, long searchEnd)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            int length = (int)Math.Min(Math.Min(searchEnd, 4096L), stream.Length);
            if (length < 38)
                return null;

            long savedPosition = stream.Position;
            byte[] buf = ArrayPool<byte>.Shared.Rent(length);
            try
            {
                stream.Position = 0;
                int read = ReadExact(stream, buf, length);
                if (read < 38)
                    return null;

                var span = buf.AsSpan(0, read);
                int first = span.IndexOf(PreIndexMagic);
                if (first < 0)
                    return null;
                if (first + 1 < read && span.Slice(first + 1).IndexOf(PreIndexMagic) >= 0)
                    return null;
                if (first + 38 > stream.Length)
                    return null;

                var values = new uint[5];
                bool isCleared = true;
                int fieldBase = first + 18;
                for (int i = 0; i < 5; i++)
                {
                    uint v = BinaryPrimitives.ReadUInt32BigEndian(span.Slice(fieldBase + (i * 4), 4));
                    values[i] = v;
                    if (v != 0)
                        isCleared = false;
                }

                return new KachinaPreIndexInfo
                {
                    Offset = first,
                    FieldOffset = fieldBase,
                    Values = values,
                    IsCleared = isCleared
                };
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buf);
                stream.Position = savedPosition;
            }
        }

        public static KachinaIndexEntry[] ReadIndex(
            Stream stream,
            long dataOffset,
            int length,
            long recordStart,
            int maximumRecords,
            int maximumNameBytes,
            HashSet<string> recordRanges,
            List<string> warnings)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            long savedPosition = stream.Position;
            byte[] buf = ArrayPool<byte>.Shared.Rent(Math.Max(1, length));
            try
            {
                stream.Position = dataOffset;
                if (ReadExact(stream, buf, length) != length)
                    throw new InvalidOperationException("The Kachina index contains a truncated entry.");

                var entries = new List<KachinaIndexEntry>(32);
                int pos = 0;
                while (pos < length)
                {
                    if (entries.Count >= maximumRecords)
                        throw new InvalidOperationException($"The Kachina index exceeds the {maximumRecords}-entry limit.");

                    int nameLength = buf[pos++];
                    if (nameLength <= 0 || nameLength > maximumNameBytes)
                        throw new InvalidOperationException($"The Kachina index contains an invalid {nameLength}-byte name.");
                    if (length - pos < nameLength + 8)
                        throw new InvalidOperationException("The Kachina index contains a truncated entry.");

                    string name;
                    try
                    {
                        name = StrictUtf8.GetString(buf, pos, nameLength);
                    }
                    catch (DecoderFallbackException)
                    {
                        throw new InvalidOperationException("The Kachina index contains a non-UTF-8 name.");
                    }
                    pos += nameLength;

                    long size = BinaryPrimitives.ReadUInt32BigEndian(buf.AsSpan(pos, 4));
                    pos += 4;
                    long relativeOffset = BinaryPrimitives.ReadUInt32BigEndian(buf.AsSpan(pos, 4));
                    pos += 4;

                    long absoluteOffset = recordStart + relativeOffset;
                    string rangeKey = $"{name}\u001F{absoluteOffset}\u001F{size}";
                    bool isValidated = recordRanges.Contains(rangeKey);
                    string displayName = name.Replace("\0", "\\0");
                    if (!isValidated && warnings != null)
                        warnings.Add($"Kachina index entry '{displayName}' does not match a sequential record boundary.");

                    entries.Add(new KachinaIndexEntry
                    {
                        Name = name,
                        DisplayName = displayName,
                        Size = size,
                        RelativeOffset = relativeOffset,
                        AbsoluteOffset = absoluteOffset,
                        IsValidated = isValidated
                    });
                }

                return entries.ToArray();
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buf);
                stream.Position = savedPosition;
            }
        }

        public static string ComputeMd5Hex(string path)
        {
            byte[] buffer = ArrayPool<byte>.Shared.Rent(65536);
            try
            {
                using (var md5 = IncrementalHash.CreateHash(HashAlgorithmName.MD5))
                using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, FileOptions.SequentialScan))
                {
                    int read;
                    while ((read = fs.Read(buffer, 0, buffer.Length)) > 0)
                        md5.AppendData(buffer, 0, read);
                    return Convert.ToHexString(md5.GetHashAndReset());
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }
    }
}
