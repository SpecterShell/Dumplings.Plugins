// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace Dumplings.InstallBuilder
{
    public sealed class CookfsBlockInfo
    {
        public uint Page { get; set; }
        public uint Offset { get; set; }
        public uint Length { get; set; }
    }

    public sealed class CookfsEntryInfo
    {
        public string Path { get; set; }
        public long Length { get; set; }
        public ulong ModificationTimeUnixSeconds { get; set; }
        public DateTime? ModificationTimeUtc { get; set; }
        public CookfsBlockInfo[] Blocks { get; set; }
    }

    public sealed class CookfsMetadataInfo
    {
        public string Key { get; set; }
        public string Value { get; set; }
        public int ValueLength { get; set; }
        public bool IsText { get; set; }
        public bool IsRedacted { get; set; }
    }

    public sealed class CookfsIndexParseResult
    {
        public CookfsEntryInfo[] Entries { get; set; }
        public CookfsMetadataInfo[] Metadata { get; set; }
    }

    public static class InstallBuilderCookfsReader
    {
        private const int MaxDirectoryDepth = 256;
        private static readonly Encoding StrictUtf8 = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);
        private static readonly char[] UnsafeNameChars = new[] { '/', '\\', ':' };
        private static readonly Regex SensitiveKeyRegex = new Regex(@"(?i)(?:password|passphrase|secret|token|credential|privatekey)", RegexOptions.Compiled);

        public static long[] ReadPageSizes(Stream stream, long sizeOffset, int pageCount, long maximumPageBytes)
        {
            if (stream is null) throw new ArgumentNullException(nameof(stream));
            if (pageCount == 0) return Array.Empty<long>();

            int totalBytes = checked(pageCount * 4);
            byte[] buf = ArrayPool<byte>.Shared.Rent(totalBytes);
            try
            {
                stream.Position = sizeOffset;
                int read = 0;
                while (read < totalBytes)
                {
                    int n = stream.Read(buf, read, totalBytes - read);
                    if (n <= 0) throw new InvalidDataException("The CookFS page table is truncated.");
                    read += n;
                }

                var sizes = new long[pageCount];
                ReadOnlySpan<byte> span = buf.AsSpan(0, totalBytes);
                for (int i = 0; i < pageCount; i++)
                {
                    uint sz = BinaryPrimitives.ReadUInt32BigEndian(span.Slice(i * 4, 4));
                    if (sz == 0 || sz > (ulong)maximumPageBytes)
                    {
                        throw new InvalidDataException("The CookFS page table contains an invalid page size");
                    }
                    sizes[i] = sz;
                }
                return sizes;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buf);
            }
        }

        public static CookfsIndexParseResult ParseIndex(byte[] indexData, int maximumEntries, long maximumPageBytes)
        {
            if (indexData is null || indexData.Length < 8)
            {
                throw new InvalidDataException("The CookFS file index signature is invalid");
            }
            if (Encoding.ASCII.GetString(indexData, 0, 8) != "CFS2.200")
            {
                throw new InvalidDataException("The CookFS file index signature is invalid");
            }

            ReadOnlySpan<byte> span = indexData;
            int position = 8;
            var entries = new List<CookfsEntryInfo>();
            int totalNodes = 0;
            ReadNode(span, ref position, string.Empty, entries, maximumEntries, maximumPageBytes, 0, ref totalNodes);
            var metadata = ReadMetadata(span, ref position, maximumEntries);

            return new CookfsIndexParseResult
            {
                Entries = entries.ToArray(),
                Metadata = metadata
            };
        }

        private static void ReadNode(
          ReadOnlySpan<byte> span,
          ref int position,
          string prefix,
          List<CookfsEntryInfo> entries,
          int maximumEntries,
          long maximumPageBytes,
          int depth,
          ref int totalNodes)
        {
            uint itemCount = ReadUInt32BE(span, ref position);
            if (itemCount > (uint)maximumEntries || totalNodes + (long)itemCount > maximumEntries)
            {
                throw new InvalidDataException("The CookFS index exceeds the configured entry-count limit");
            }
            totalNodes += (int)itemCount;

            for (uint itemIndex = 0; itemIndex < itemCount; itemIndex++)
            {
                if (position >= span.Length) throw new InvalidDataException("The CookFS index is truncated while reading a file name");
                int nameLength = span[position++];
                if (nameLength == 0 || position + nameLength + 1 > span.Length)
                {
                    throw new InvalidDataException("The CookFS index contains an invalid file name");
                }
                string name = Encoding.UTF8.GetString(span.Slice(position, nameLength));
                position += nameLength;
                if (span[position++] != 0) throw new InvalidDataException("The CookFS index file name is not null terminated");
                if (name.IndexOf('\0') >= 0 || name.IndexOfAny(UnsafeNameChars) >= 0 || name == "." || name == "..")
                {
                    throw new InvalidDataException("The CookFS index contains an unsafe file name");
                }

                ulong modUnix = ReadUInt64BE(span, ref position);
                DateTime? modUtc = null;
                if (modUnix <= (ulong)long.MaxValue)
                {
                    try { modUtc = DateTimeOffset.FromUnixTimeSeconds((long)modUnix).UtcDateTime; }
                    catch { modUtc = null; }
                }

                uint blockCount = ReadUInt32BE(span, ref position);
                string relativePath = string.IsNullOrEmpty(prefix) ? name : (prefix + "/" + name);
                if (blockCount == uint.MaxValue)
                {
                    if (depth >= MaxDirectoryDepth)
                    {
                        throw new InvalidDataException("The CookFS index exceeds the maximum directory nesting depth");
                    }
                    ReadNode(span, ref position, relativePath, entries, maximumEntries, maximumPageBytes, depth + 1, ref totalNodes);
                    continue;
                }

                if (blockCount > 1048576u || (long)blockCount * 12L > span.Length - position)
                {
                    throw new InvalidDataException("The CookFS index contains an invalid block list");
                }

                var blocks = new CookfsBlockInfo[blockCount];
                long length = 0;
                for (uint b = 0; b < blockCount; b++)
                {
                    uint page = ReadUInt32BE(span, ref position);
                    uint offset = ReadUInt32BE(span, ref position);
                    uint size = ReadUInt32BE(span, ref position);
                    if (size > (ulong)maximumPageBytes || length > long.MaxValue - size)
                    {
                        throw new InvalidDataException("The CookFS index contains an oversized file block");
                    }
                    length += size;
                    blocks[b] = new CookfsBlockInfo { Page = page, Offset = offset, Length = size };
                }

                entries.Add(new CookfsEntryInfo
                {
                    Path = relativePath,
                    Length = length,
                    ModificationTimeUnixSeconds = modUnix,
                    ModificationTimeUtc = modUtc,
                    Blocks = blocks
                });
            }
        }

        private static CookfsMetadataInfo[] ReadMetadata(ReadOnlySpan<byte> span, ref int position, int maximumEntries)
        {
            if (position == span.Length) return Array.Empty<CookfsMetadataInfo>();

            uint count = ReadUInt32BE(span, ref position);
            if (count > (uint)maximumEntries)
            {
                throw new InvalidDataException("The CookFS index metadata exceeds the configured entry-count limit");
            }

            var result = new CookfsMetadataInfo[count];
            for (uint i = 0; i < count; i++)
            {
                uint size = ReadUInt32BE(span, ref position);
                if (size > (uint)(span.Length - position))
                {
                    throw new InvalidDataException("The CookFS index metadata record is truncated");
                }
                ReadOnlySpan<byte> record = span.Slice(position, (int)size);
                position += (int)size;
                int sep = record.IndexOf((byte)0);
                if (sep < 0) throw new InvalidDataException("The CookFS index metadata record has no key terminator");

                string key = StrictUtf8.GetString(record.Slice(0, sep));
                if (string.IsNullOrWhiteSpace(key)) throw new InvalidDataException("The CookFS index metadata record has an empty key");

                ReadOnlySpan<byte> valSpan = record.Slice(sep + 1);
                bool sensitive = SensitiveKeyRegex.IsMatch(key);
                string valueText = null;
                if (!sensitive)
                {
                    try { valueText = StrictUtf8.GetString(valSpan); }
                    catch { valueText = null; }
                }

                result[i] = new CookfsMetadataInfo
                {
                    Key = key,
                    Value = sensitive ? "<redacted>" : valueText,
                    ValueLength = valSpan.Length,
                    IsText = valueText is not null,
                    IsRedacted = sensitive
                };
            }

            if (position != span.Length)
            {
                throw new InvalidDataException("The CookFS index contains trailing bytes after its metadata table");
            }

            return result;
        }

        private static uint ReadUInt32BE(ReadOnlySpan<byte> span, ref int position)
        {
            if (position < 0 || position + 4 > span.Length) throw new InvalidDataException("The CookFS index is truncated while reading an integer");
            uint value = BinaryPrimitives.ReadUInt32BigEndian(span.Slice(position, 4));
            position += 4;
            return value;
        }

        private static ulong ReadUInt64BE(ReadOnlySpan<byte> span, ref int position)
        {
            if (position < 0 || position + 8 > span.Length) throw new InvalidDataException("The CookFS index is truncated while reading a wide integer");
            ulong value = BinaryPrimitives.ReadUInt64BigEndian(span.Slice(position, 8));
            position += 8;
            return value;
        }
    }
}
