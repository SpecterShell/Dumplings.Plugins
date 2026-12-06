// SPDX-License-Identifier: Apache-2.0
// Bounded GEA v1/v2 archive table parsing, logical-range I/O, block scanning, and
// pooled zero-copy extraction for CreateInstall archives.

using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using System.Text;
using ArmCrc32 = System.Runtime.Intrinsics.Arm.Crc32;

namespace Dumplings.Gentee
{
    public sealed class GeaEntryInfo
    {
        public int Index { get; init; }
        public ushort Flags { get; init; }
        public long FileTime { get; init; }
        public ulong Size { get; init; }
        public ulong CompressedSize { get; init; }
        public uint Crc32 { get; init; }
        public uint Attributes { get; init; }
        public uint? VersionHigh { get; init; }
        public uint? VersionLow { get; init; }
        public uint GroupId { get; init; }
        public uint PasswordId { get; init; }
        public bool IsSolid { get; init; }
        public string Name { get; init; }
        public string Folder { get; init; }
        public string FullName { get; init; }
        public long DataOffset { get; init; }
    }

    public sealed class GeaSegmentInfo
    {
        public int Index { get; init; }
        public long LogicalOffset { get; init; }
        public long Length { get; init; }
        public string Path { get; init; }
        public long PhysicalOffset { get; init; }
        public bool Available { get; init; }
    }

    public sealed class GeaBlockInfo
    {
        public byte RawOrder { get; init; }
        public int CompressionType { get; init; }
        public string CompressionName { get; init; }
        public int CompressionOrder { get; init; }
        public long HeaderOffset { get; init; }
        public long DataOffset { get; init; }
        public long CompressedSize { get; init; }
        public long OutputSize { get; init; }
    }

    public static class GeaArchiveReader
    {
        private const ushort FlagAttribute = 0x0001;
        private const ushort FlagFolder = 0x0010;
        private const ushort FlagVersion = 0x0020;
        private const ushort FlagGroup = 0x0040;
        private const ushort FlagProtect = 0x0080;
        private const ushort FlagSolid = 0x0100;
        private const int MaximumStringBytes = 65536;

        private static readonly uint[] Crc32Tables = BuildCrc32Tables();

        private static uint[] BuildCrc32Tables()
        {
            uint[] tables = new uint[8 * 256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int bit = 0; bit < 8; bit++)
                {
                    c = (c & 1) != 0 ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
                }
                tables[i] = c;
            }
            for (int t = 1; t < 8; t++)
            {
                int prev = (t - 1) * 256;
                int curr = t * 256;
                for (int i = 0; i < 256; i++)
                {
                    uint c = tables[prev + i];
                    tables[curr + i] = tables[c & 0xFF] ^ (c >> 8);
                }
            }
            return tables;
        }

        private static uint UpdateCrc32(uint crc, ReadOnlySpan<byte> data)
        {
            if (data.IsEmpty) return crc;
            if (Pclmulqdq.IsSupported && Sse41.IsSupported && data.Length >= 64)
                return UpdateCrc32Pclmulqdq(crc, data);
            if (ArmCrc32.IsSupported)
                return UpdateCrc32Arm(crc, data);
            return UpdateCrc32Scalar(crc, data);
        }

        private static uint UpdateCrc32Pclmulqdq(uint crc, ReadOnlySpan<byte> data)
        {
            int length = data.Length;
            ref byte start = ref MemoryMarshal.GetReference(data);
            Vector128<ulong> k1k2 = Vector128.Create(0x154442BD4UL, 0x1C6E41596UL);
            Vector128<ulong> k3k4 = Vector128.Create(0x1751997D0UL, 0x0CCAA009EUL);

            Vector128<ulong> x0 = Sse2.Xor(Vector128.LoadUnsafe(ref start, 0).AsUInt64(), Vector128.CreateScalar(crc).AsUInt64());
            Vector128<ulong> x1 = Vector128.LoadUnsafe(ref start, 16).AsUInt64();
            Vector128<ulong> x2 = Vector128.LoadUnsafe(ref start, 32).AsUInt64();
            Vector128<ulong> x3 = Vector128.LoadUnsafe(ref start, 48).AsUInt64();

            int offset = 64, limit64 = length - 64;
            while (offset <= limit64)
            {
                x0 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x0, k1k2, 0x00), Pclmulqdq.CarrylessMultiply(x0, k1k2, 0x11)), Vector128.LoadUnsafe(ref start, (nuint)offset).AsUInt64());
                x1 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x1, k1k2, 0x00), Pclmulqdq.CarrylessMultiply(x1, k1k2, 0x11)), Vector128.LoadUnsafe(ref start, (nuint)(offset + 16)).AsUInt64());
                x2 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x2, k1k2, 0x00), Pclmulqdq.CarrylessMultiply(x2, k1k2, 0x11)), Vector128.LoadUnsafe(ref start, (nuint)(offset + 32)).AsUInt64());
                x3 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x3, k1k2, 0x00), Pclmulqdq.CarrylessMultiply(x3, k1k2, 0x11)), Vector128.LoadUnsafe(ref start, (nuint)(offset + 48)).AsUInt64());
                offset += 64;
            }

            x1 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x0, k3k4, 0x00), Pclmulqdq.CarrylessMultiply(x0, k3k4, 0x11)), x1);
            x2 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x1, k3k4, 0x00), Pclmulqdq.CarrylessMultiply(x1, k3k4, 0x11)), x2);
            x3 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x2, k3k4, 0x00), Pclmulqdq.CarrylessMultiply(x2, k3k4, 0x11)), x3);

            int limit16 = length - 16;
            while (offset <= limit16)
            {
                x3 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x3, k3k4, 0x00), Pclmulqdq.CarrylessMultiply(x3, k3k4, 0x11)), Vector128.LoadUnsafe(ref start, (nuint)offset).AsUInt64());
                offset += 16;
            }

            Vector128<ulong> k5Mask = Vector128.Create(0x163CD6124UL, 0x00000000FFFFFFFFUL);
            Vector128<ulong> mask32 = Vector128.Create(0x00000000FFFFFFFFUL, 0UL);
            Vector128<ulong> folded = Sse2.Xor(Pclmulqdq.CarrylessMultiply(x3, k3k4, 0x10), Sse2.ShiftRightLogical128BitLane(x3.AsByte(), 8).AsUInt64());
            folded = Sse2.Xor(Pclmulqdq.CarrylessMultiply(Sse2.And(folded, mask32), k5Mask, 0x00), Sse2.ShiftRightLogical128BitLane(folded.AsByte(), 4).AsUInt64());

            Vector128<ulong> muPoly = Vector128.Create(0x1F7011641UL, 0x1DB710641UL);
            Vector128<ulong> q = Pclmulqdq.CarrylessMultiply(Sse2.And(folded, mask32), muPoly, 0x00);
            Vector128<ulong> p = Pclmulqdq.CarrylessMultiply(Sse2.And(q, mask32), muPoly, 0x10);
            uint result = Sse2.Xor(folded, p).AsUInt32().GetElement(1);
            return offset < length ? UpdateCrc32Scalar(result, data.Slice(offset)) : result;
        }

        private static uint UpdateCrc32Arm(uint crc, ReadOnlySpan<byte> data)
        {
            int i = 0, length = data.Length;
            ref byte start = ref MemoryMarshal.GetReference(data);
            if (ArmCrc32.Arm64.IsSupported)
            {
                int limit8 = length - 8;
                while (i <= limit8) { crc = ArmCrc32.Arm64.ComputeCrc32(crc, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref start, i))); i += 8; }
            }
            int limit4 = length - 4;
            while (i <= limit4) { crc = ArmCrc32.ComputeCrc32(crc, Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref start, i))); i += 4; }
            if (i <= length - 2) { crc = ArmCrc32.ComputeCrc32(crc, Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref start, i))); i += 2; }
            if (i < length) crc = ArmCrc32.ComputeCrc32(crc, Unsafe.Add(ref start, i));
            return crc;
        }

        private static uint UpdateCrc32Scalar(uint crc, ReadOnlySpan<byte> data)
        {
            uint[] table = Crc32Tables;
            int i = 0, limit = data.Length - 8;
            while (i <= limit)
            {
                uint lo = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(i, 4)) ^ crc;
                uint hi = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(i + 4, 4));
                crc = table[(7 * 256) + (lo & 0xFF)] ^ table[(6 * 256) + ((lo >> 8) & 0xFF)] ^
                      table[(5 * 256) + ((lo >> 16) & 0xFF)] ^ table[(4 * 256) + (lo >> 24)] ^
                      table[(3 * 256) + (hi & 0xFF)] ^ table[(2 * 256) + ((hi >> 8) & 0xFF)] ^
                      table[(1 * 256) + ((hi >> 16) & 0xFF)] ^ table[hi >> 24];
                i += 8;
            }
            for (; i < data.Length; i++)
            {
                crc = table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
            }
            return crc;
        }

        private static string GetCompressionName(int compressionType) => compressionType switch
        {
            0 => "Store",
            1 => "LZGE",
            2 => "PPMd",
            _ => "Unknown",
        };

        private static string ReadNullTerminatedUtf8(byte[] bytes, ref int offset)
        {
            if (offset < 0 || offset >= bytes.Length)
                throw new InvalidDataException("The GEA string offset is outside the metadata table");
            int searchLength = Math.Min(MaximumStringBytes, bytes.Length - offset);
            int end = Array.IndexOf(bytes, (byte)0, offset, searchLength);
            if (end < 0)
                throw new InvalidDataException("The GEA metadata contains an unterminated string");
            string value = Encoding.UTF8.GetString(bytes, offset, end - offset);
            offset = end + 1;
            return value;
        }

        public static GeaEntryInfo[] ParseFileTable(byte[] bytes, int majorVersion, int maxEntries)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            int baseSize = majorVersion >= 2 ? 30 : 22;
            int offset = 0;
            long logicalOffset = 0;
            uint currentAttribute = 0;
            uint currentGroup = 0;
            uint currentPassword = 0;
            string currentFolder = string.Empty;
            var entries = new List<GeaEntryInfo>();

            while (offset < bytes.Length)
            {
                if (entries.Count >= maxEntries)
                    throw new InvalidDataException("The GEA metadata exceeds the configured entry-count limit");
                if (offset + baseSize > bytes.Length)
                    throw new InvalidDataException("The GEA file descriptor table is truncated");

                ushort flags = BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(offset, 2));
                offset += 2;
                long fileTime = BinaryPrimitives.ReadInt64LittleEndian(bytes.AsSpan(offset, 8));
                offset += 8;

                ulong size;
                ulong compressedSize;
                if (majorVersion >= 2)
                {
                    size = BinaryPrimitives.ReadUInt64LittleEndian(bytes.AsSpan(offset, 8));
                    offset += 8;
                    compressedSize = BinaryPrimitives.ReadUInt64LittleEndian(bytes.AsSpan(offset, 8));
                    offset += 8;
                }
                else
                {
                    size = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4));
                    offset += 4;
                    compressedSize = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4));
                    offset += 4;
                }

                uint crc32 = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4));
                offset += 4;

                uint? versionHigh = null;
                uint? versionLow = null;
                if ((flags & FlagAttribute) != 0)
                {
                    if (offset + 4 > bytes.Length) throw new InvalidDataException("The GEA file descriptor table is truncated");
                    currentAttribute = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4));
                    offset += 4;
                }
                if ((flags & FlagVersion) != 0)
                {
                    if (offset + 8 > bytes.Length) throw new InvalidDataException("The GEA file descriptor table is truncated");
                    versionHigh = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4));
                    versionLow = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset + 4, 4));
                    offset += 8;
                }
                if ((flags & FlagGroup) != 0)
                {
                    if (offset + 4 > bytes.Length) throw new InvalidDataException("The GEA file descriptor table is truncated");
                    currentGroup = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4));
                    offset += 4;
                }
                if ((flags & FlagProtect) != 0)
                {
                    if (offset + 4 > bytes.Length) throw new InvalidDataException("The GEA file descriptor table is truncated");
                    currentPassword = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4));
                    offset += 4;
                }

                string name = ReadNullTerminatedUtf8(bytes, ref offset);
                if ((flags & FlagFolder) != 0)
                {
                    currentFolder = ReadNullTerminatedUtf8(bytes, ref offset);
                }
                if (string.IsNullOrWhiteSpace(name))
                    throw new InvalidDataException("The GEA metadata contains an empty file name");

                string relativePath = string.IsNullOrEmpty(currentFolder)
                    ? name
                    : Path.Combine(currentFolder, name);

                entries.Add(new GeaEntryInfo
                {
                    Index = entries.Count,
                    Flags = flags,
                    FileTime = fileTime,
                    Size = size,
                    CompressedSize = compressedSize,
                    Crc32 = crc32,
                    Attributes = currentAttribute,
                    VersionHigh = versionHigh,
                    VersionLow = versionLow,
                    GroupId = currentGroup,
                    PasswordId = currentPassword,
                    IsSolid = (flags & FlagSolid) != 0,
                    Name = name,
                    Folder = currentFolder,
                    FullName = relativePath,
                    DataOffset = logicalOffset,
                });

                logicalOffset += (long)compressedSize;
            }

            return entries.ToArray();
        }

        private static void ReadExact(Stream stream, long offset, Span<byte> destination)
        {
            long saved = stream.Position;
            try
            {
                if (offset < 0 || offset + destination.Length > stream.Length)
                    throw new EndOfStreamException("The GEA archive stream is truncated");
                stream.Position = offset;
                int total = 0;
                while (total < destination.Length)
                {
                    int read = stream.Read(destination.Slice(total));
                    if (read <= 0) throw new EndOfStreamException("The GEA archive stream is truncated");
                    total += read;
                }
            }
            finally
            {
                stream.Position = saved;
            }
        }

        private static GeaSegmentInfo FindSegment(GeaSegmentInfo[] segments, long logicalOffset)
        {
            for (int i = 0; i < segments.Length; i++)
            {
                GeaSegmentInfo seg = segments[i];
                if (logicalOffset >= seg.LogicalOffset && logicalOffset < seg.LogicalOffset + seg.Length)
                    return seg;
            }
            throw new InvalidDataException("The GEA logical range crosses an unavailable volume");
        }

        private static void ReadLogicalInto(
            GeaSegmentInfo[] segments,
            long summarySize,
            string mainPath,
            Stream mainStream,
            Dictionary<string, FileStream> companionStreams,
            long offset,
            Span<byte> destination)
        {
            int count = destination.Length;
            if (offset < 0 || offset + count > summarySize)
                throw new InvalidDataException("The requested GEA logical range is outside the compressed data stream");
            if (count == 0) return;

            int remaining = count;
            long logicalOffset = offset;
            int destOffset = 0;

            while (remaining > 0)
            {
                GeaSegmentInfo seg = FindSegment(segments, logicalOffset);
                if (!seg.Available)
                    throw new InvalidDataException($"The GEA companion volume '{seg.Path}' is unavailable");

                long segOffset = logicalOffset - seg.LogicalOffset;
                long available = seg.Length - segOffset;
                long physicalOffset = seg.PhysicalOffset + segOffset;
                int readCount = (int)Math.Min(remaining, available);
                if (readCount <= 0)
                    throw new InvalidDataException("The GEA logical range crosses an unavailable volume");

                Stream segStream;
                if (string.Equals(seg.Path, mainPath, StringComparison.OrdinalIgnoreCase))
                {
                    segStream = mainStream;
                }
                else
                {
                    if (!companionStreams.TryGetValue(seg.Path, out FileStream opened))
                    {
                        opened = File.Open(seg.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                        companionStreams[seg.Path] = opened;
                    }
                    segStream = opened;
                }

                ReadExact(segStream, physicalOffset, destination.Slice(destOffset, readCount));
                remaining -= readCount;
                destOffset += readCount;
                logicalOffset += readCount;
            }
        }

        public static byte[] ReadLogicalRange(GeaSegmentInfo[] segments, long summarySize, string mainPath, Stream mainStream, long offset, int count)
        {
            if (count < 0) throw new ArgumentOutOfRangeException(nameof(count));
            if (offset < 0 || offset + count > summarySize)
                throw new InvalidDataException("The requested GEA logical range is outside the compressed data stream");
            byte[] result = new byte[count];
            if (count == 0) return result;

            FileStream ownedMain = null;
            Stream stream = mainStream;
            if (stream == null)
            {
                ownedMain = File.Open(mainPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                stream = ownedMain;
            }
            var companions = new Dictionary<string, FileStream>(StringComparer.OrdinalIgnoreCase);
            try
            {
                ReadLogicalInto(segments, summarySize, mainPath, stream, companions, offset, result.AsSpan());
                return result;
            }
            finally
            {
                foreach (var fs in companions.Values) fs.Dispose();
                ownedMain?.Dispose();
            }
        }

        public static GeaBlockInfo[] GetEntryBlocks(
            GeaSegmentInfo[] segments,
            long summarySize,
            string mainPath,
            Stream mainStream,
            int majorVersion,
            long blockSize,
            GeaEntryInfo entry)
        {
            FileStream ownedMain = null;
            Stream stream = mainStream;
            if (stream == null)
            {
                ownedMain = File.Open(mainPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                stream = ownedMain;
            }
            var companions = new Dictionary<string, FileStream>(StringComparer.OrdinalIgnoreCase);
            try
            {
                var blocks = new List<GeaBlockInfo>();
                Span<byte> header = stackalloc byte[9];
                int headerSize = majorVersion >= 2 ? 9 : 5;
                long logicalOffset = entry.DataOffset;
                long compressedRemaining = (long)entry.CompressedSize;
                long outputRemaining = (long)entry.Size;

                while (outputRemaining > 0)
                {
                    if (compressedRemaining < headerSize)
                        throw new InvalidDataException($"The GEA data for '{entry.FullName}' is truncated");
                    ReadLogicalInto(segments, summarySize, mainPath, stream, companions, logicalOffset, header.Slice(0, headerSize));
                    byte rawOrder = header[0];
                    int storedOrder = rawOrder & 0x7F;
                    ulong compSizeU64 = majorVersion >= 2
                        ? BinaryPrimitives.ReadUInt64LittleEndian(header.Slice(1, 8))
                        : BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(1, 4));
                    if (compSizeU64 > (ulong)long.MaxValue || (long)compSizeU64 > compressedRemaining - headerSize)
                        throw new InvalidDataException($"The GEA block for '{entry.FullName}' exceeds its file data range");
                    long compSize = (long)compSizeU64;
                    int compressionType = storedOrder >> 4;
                    int compressionOrder = (storedOrder & 0x0F) + 1;
                    long outputSize = compressionType == 0 ? compSize : Math.Min(blockSize, outputRemaining);
                    if (outputSize <= 0 || outputSize > outputRemaining)
                        throw new InvalidDataException($"The GEA block for '{entry.FullName}' has an invalid output size");

                    blocks.Add(new GeaBlockInfo
                    {
                        RawOrder = rawOrder,
                        CompressionType = compressionType,
                        CompressionName = GetCompressionName(compressionType),
                        CompressionOrder = compressionOrder,
                        HeaderOffset = logicalOffset,
                        DataOffset = logicalOffset + headerSize,
                        CompressedSize = compSize,
                        OutputSize = outputSize,
                    });

                    logicalOffset += headerSize + compSize;
                    compressedRemaining -= headerSize + compSize;
                    outputRemaining -= outputSize;
                }
                if (compressedRemaining != 0)
                    throw new InvalidDataException($"The GEA file '{entry.FullName}' has trailing compressed data");
                return blocks.ToArray();
            }
            finally
            {
                foreach (var fs in companions.Values) fs.Dispose();
                ownedMain?.Dispose();
            }
        }

        public static string[] ScanCompressionMethods(
            GeaSegmentInfo[] segments,
            long summarySize,
            string mainPath,
            int majorVersion,
            long blockSize,
            GeaEntryInfo[] entries)
        {
            var methods = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            using FileStream mainStream = File.Open(mainPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            var companions = new Dictionary<string, FileStream>(StringComparer.OrdinalIgnoreCase);
            try
            {
                Span<byte> header = stackalloc byte[9];
                int headerSize = majorVersion >= 2 ? 9 : 5;
                for (int i = 0; i < entries.Length; i++)
                {
                    GeaEntryInfo entry = entries[i];
                    long logicalOffset = entry.DataOffset;
                    long compressedRemaining = (long)entry.CompressedSize;
                    long outputRemaining = (long)entry.Size;

                    while (outputRemaining > 0)
                    {
                        if (compressedRemaining < headerSize)
                            throw new InvalidDataException($"The GEA data for '{entry.FullName}' is truncated");
                        ReadLogicalInto(segments, summarySize, mainPath, mainStream, companions, logicalOffset, header.Slice(0, headerSize));
                        int storedOrder = header[0] & 0x7F;
                        ulong compSizeU64 = majorVersion >= 2
                            ? BinaryPrimitives.ReadUInt64LittleEndian(header.Slice(1, 8))
                            : BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(1, 4));
                        if (compSizeU64 > (ulong)long.MaxValue || (long)compSizeU64 > compressedRemaining - headerSize)
                            throw new InvalidDataException($"The GEA block for '{entry.FullName}' exceeds its file data range");
                        long compSize = (long)compSizeU64;
                        int compressionType = storedOrder >> 4;
                        long outputSize = compressionType == 0 ? compSize : Math.Min(blockSize, outputRemaining);
                        if (outputSize <= 0 || outputSize > outputRemaining)
                            throw new InvalidDataException($"The GEA block for '{entry.FullName}' has an invalid output size");

                        methods.Add(GetCompressionName(compressionType));
                        logicalOffset += headerSize + compSize;
                        compressedRemaining -= headerSize + compSize;
                        outputRemaining -= outputSize;
                    }
                    if (compressedRemaining != 0)
                        throw new InvalidDataException($"The GEA file '{entry.FullName}' has trailing compressed data");
                }
            }
            finally
            {
                foreach (var fs in companions.Values) fs.Dispose();
            }

            string[] result = new string[methods.Count];
            methods.CopyTo(result);
            Array.Sort(result, StringComparer.OrdinalIgnoreCase);
            return result;
        }

        private static bool TryReadFirstBlockHeader(
            GeaSegmentInfo[] segments,
            long summarySize,
            string mainPath,
            Stream mainStream,
            Dictionary<string, FileStream> companions,
            int majorVersion,
            long blockSize,
            GeaEntryInfo entry,
            out int compressionType,
            out int compressionOrder)
        {
            compressionType = 0;
            compressionOrder = 0;
            if (entry.Size == 0)
            {
                if (entry.CompressedSize != 0)
                    throw new InvalidDataException($"The GEA file '{entry.FullName}' has trailing compressed data");
                return false;
            }
            Span<byte> header = stackalloc byte[9];
            int headerSize = majorVersion >= 2 ? 9 : 5;
            if ((long)entry.CompressedSize < headerSize)
                throw new InvalidDataException($"The GEA data for '{entry.FullName}' is truncated");
            ReadLogicalInto(segments, summarySize, mainPath, mainStream, companions, entry.DataOffset, header.Slice(0, headerSize));
            int storedOrder = header[0] & 0x7F;
            ulong compSizeU64 = majorVersion >= 2
                ? BinaryPrimitives.ReadUInt64LittleEndian(header.Slice(1, 8))
                : BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(1, 4));
            if (compSizeU64 > (ulong)long.MaxValue || (long)compSizeU64 > (long)entry.CompressedSize - headerSize)
                throw new InvalidDataException($"The GEA block for '{entry.FullName}' exceeds its file data range");
            compressionType = storedOrder >> 4;
            compressionOrder = (storedOrder & 0x0F) + 1;
            long outputSize = compressionType == 0 ? (long)compSizeU64 : Math.Min(blockSize, (long)entry.Size);
            if (outputSize <= 0 || outputSize > (long)entry.Size)
                throw new InvalidDataException($"The GEA block for '{entry.FullName}' has an invalid output size");
            return true;
        }

        public static string[] ExtractSelection(
            GeaSegmentInfo[] segments,
            long summarySize,
            string mainPath,
            int majorVersion,
            long blockSize,
            long solidSize,
            GeaEntryInfo[] entries,
            bool[] selectedEntries,
            string[] outputPaths,
            int firstSelectedIndex,
            int lastSelectedIndex,
            long maxExpandedBytes,
            long maxBlockBytes,
            Func<object> createPpmdDecoder)
        {
            var writtenPaths = new List<string>();
            using FileStream mainStream = File.Open(mainPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            var companions = new Dictionary<string, FileStream>(StringComparer.OrdinalIgnoreCase);

            byte[] workspace = null;
            byte[] inputBuf = null;
            object ppmdDecoderObj = null;
            Action<byte[], int, int, byte[], int, int, int> ppmdDecodeBlockInto = null;
            Func<Stream, int, int, int, byte[]> ppmdDecodeBlock = null;
            try
            {
                int firstDecodeIndex = 0;
                for (int idx = firstSelectedIndex; idx >= 0; idx--)
                {
                    GeaEntryInfo e = entries[idx];
                    if (!e.IsSolid)
                    {
                        firstDecodeIndex = idx;
                        break;
                    }
                    if (!TryReadFirstBlockHeader(segments, summarySize, mainPath, mainStream, companions, majorVersion, blockSize, e, out int cType, out int cOrder)
                        || cType == 0 || cOrder > 1)
                    {
                        firstDecodeIndex = idx;
                        break;
                    }
                }

                long expandedBytes = 0;
                int solidLength = 0;
                int headerSize = majorVersion >= 2 ? 9 : 5;
                Span<byte> header = stackalloc byte[9];

                for (int idx = firstDecodeIndex; idx <= lastSelectedIndex; idx++)
                {
                    GeaEntryInfo entry = entries[idx];
                    if (entry.PasswordId > 0)
                        throw new InvalidDataException($"The CreateInstall entry '{entry.FullName}' is password-protected and cannot be extracted");
                    if (!entry.IsSolid) solidLength = 0;

                    bool selected = selectedEntries[idx] && outputPaths[idx] != null;
                    string outputPath = null;
                    FileStream output = null;
                    if (selected)
                    {
                        expandedBytes += (long)entry.Size;
                        if (expandedBytes > maxExpandedBytes)
                            throw new InvalidDataException("CreateInstall extraction exceeds the configured output limit");
                        outputPath = outputPaths[idx];
                        string parent = Path.GetDirectoryName(outputPath);
                        if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                        output = new FileStream(outputPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536);
                    }

                    uint runningCrc = 0xFFFFFFFFu;
                    ulong writtenSize = 0;
                    try
                    {
                        long logicalOffset = entry.DataOffset;
                        long compressedRemaining = (long)entry.CompressedSize;
                        long outputRemaining = (long)entry.Size;

                        while (outputRemaining > 0)
                        {
                            if (compressedRemaining < headerSize)
                                throw new InvalidDataException($"The GEA data for '{entry.FullName}' is truncated");
                            ReadLogicalInto(segments, summarySize, mainPath, mainStream, companions, logicalOffset, header.Slice(0, headerSize));
                            int storedOrder = header[0] & 0x7F;
                            ulong compSizeU64 = majorVersion >= 2
                                ? BinaryPrimitives.ReadUInt64LittleEndian(header.Slice(1, 8))
                                : BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(1, 4));
                            if (compSizeU64 > (ulong)long.MaxValue || (long)compSizeU64 > compressedRemaining - headerSize)
                                throw new InvalidDataException($"The GEA block for '{entry.FullName}' exceeds its file data range");
                            long compSize = (long)compSizeU64;
                            int compressionType = storedOrder >> 4;
                            int compressionOrder = (storedOrder & 0x0F) + 1;
                            long outSize = compressionType == 0 ? compSize : Math.Min(blockSize, outputRemaining);
                            if (outSize <= 0 || outSize > outputRemaining)
                                throw new InvalidDataException($"The GEA block for '{entry.FullName}' has an invalid output size");
                            if (compSize > maxBlockBytes || outSize > maxBlockBytes)
                                throw new InvalidDataException($"The CreateInstall block for '{entry.FullName}' exceeds the configured block limit");

                            int compSizeInt = (int)compSize;
                            int outSizeInt = (int)outSize;
                            if (inputBuf == null || inputBuf.Length < compSizeInt)
                            {
                                if (inputBuf != null) ArrayPool<byte>.Shared.Return(inputBuf);
                                inputBuf = ArrayPool<byte>.Shared.Rent(compSizeInt);
                            }
                            ReadLogicalInto(segments, summarySize, mainPath, mainStream, companions, logicalOffset + headerSize, inputBuf.AsSpan(0, compSizeInt));

                            switch (compressionType)
                            {
                                case 0:
                                    solidLength = 0;
                                    if (output != null)
                                    {
                                        ReadOnlySpan<byte> slice = inputBuf.AsSpan(0, compSizeInt);
                                        runningCrc = UpdateCrc32(runningCrc, slice);
                                        output.Write(slice);
                                        writtenSize += (ulong)compSizeInt;
                                    }
                                    break;

                                case 1:
                                    if (compressionOrder != 1) solidLength = 0;
                                    int needed = solidLength + outSizeInt;
                                    if (workspace == null || workspace.Length < needed)
                                    {
                                        int targetCap = (int)Math.Max(needed, Math.Min(maxBlockBytes, blockSize + solidSize));
                                        byte[] nextWorkspace = ArrayPool<byte>.Shared.Rent(targetCap);
                                        if (solidLength > 0 && workspace != null)
                                            Buffer.BlockCopy(workspace, 0, nextWorkspace, 0, solidLength);
                                        if (workspace != null) ArrayPool<byte>.Shared.Return(workspace);
                                        workspace = nextWorkspace;
                                    }
                                    LzgeDecoder.DecodeInto(
                                        inputBuf.AsSpan(0, compSizeInt),
                                        workspace.AsSpan(0, needed),
                                        solidLength,
                                        outSizeInt);

                                    if (output != null)
                                    {
                                        ReadOnlySpan<byte> decodedSlice = workspace.AsSpan(solidLength, outSizeInt);
                                        runningCrc = UpdateCrc32(runningCrc, decodedSlice);
                                        output.Write(decodedSlice);
                                        writtenSize += (ulong)outSizeInt;
                                    }

                                    int keep = (int)Math.Min(solidSize, needed);
                                    if (keep > 0 && needed > keep)
                                        Buffer.BlockCopy(workspace, needed - keep, workspace, 0, keep);
                                    solidLength = keep;
                                    break;

                                case 2:
                                    solidLength = 0;
                                    if (ppmdDecodeBlockInto == null && ppmdDecodeBlock == null)
                                    {
                                        if (createPpmdDecoder == null)
                                            throw new InvalidDataException("The GEA PPMd decoder callback is unavailable");
                                        ppmdDecoderObj = createPpmdDecoder();
                                        if (ppmdDecoderObj == null)
                                            throw new InvalidDataException("The GEA PPMd decoder could not be created");
                                        var decodeIntoMethod = ppmdDecoderObj.GetType().GetMethod(
                                            "DecodeBlockInto",
                                            new[] { typeof(byte[]), typeof(int), typeof(int), typeof(byte[]), typeof(int), typeof(int), typeof(int) });
                                        if (decodeIntoMethod != null)
                                        {
                                            ppmdDecodeBlockInto = (Action<byte[], int, int, byte[], int, int, int>)Delegate.CreateDelegate(
                                                typeof(Action<byte[], int, int, byte[], int, int, int>),
                                                ppmdDecoderObj,
                                                decodeIntoMethod);
                                        }
                                        else
                                        {
                                            var decodeMethod = ppmdDecoderObj.GetType().GetMethod(
                                                "DecodeBlock",
                                                new[] { typeof(Stream), typeof(int), typeof(int), typeof(int) });
                                            if (decodeMethod == null)
                                                throw new InvalidDataException("The GEA PPMd decoder does not expose DecodeBlock");
                                            ppmdDecodeBlock = (Func<Stream, int, int, int, byte[]>)Delegate.CreateDelegate(
                                                typeof(Func<Stream, int, int, int, byte[]>),
                                                ppmdDecoderObj,
                                                decodeMethod);
                                        }
                                    }
                                    if (ppmdDecodeBlockInto != null)
                                    {
                                        if (workspace == null || workspace.Length < outSizeInt)
                                        {
                                            int targetCap = (int)Math.Max(outSizeInt, Math.Min(maxBlockBytes, blockSize));
                                            byte[] nextWorkspace = ArrayPool<byte>.Shared.Rent(targetCap);
                                            if (workspace != null) ArrayPool<byte>.Shared.Return(workspace);
                                            workspace = nextWorkspace;
                                        }
                                        ppmdDecodeBlockInto(inputBuf, 0, compSizeInt, workspace, 0, outSizeInt, compressionOrder);
                                        if (output != null)
                                        {
                                            ReadOnlySpan<byte> decodedSlice = workspace.AsSpan(0, outSizeInt);
                                            runningCrc = UpdateCrc32(runningCrc, decodedSlice);
                                            output.Write(decodedSlice);
                                            writtenSize += (ulong)outSizeInt;
                                        }
                                    }
                                    else
                                    {
                                        byte[] ppmdOut;
                                        using (var ppmdStream = new MemoryStream(inputBuf, 0, compSizeInt, writable: false))
                                        {
                                            ppmdOut = ppmdDecodeBlock(ppmdStream, compSizeInt, outSizeInt, compressionOrder);
                                        }
                                        if (output != null)
                                        {
                                            runningCrc = UpdateCrc32(runningCrc, ppmdOut.AsSpan());
                                            output.Write(ppmdOut, 0, ppmdOut.Length);
                                            writtenSize += (ulong)ppmdOut.Length;
                                        }
                                    }
                                    break;

                                default:
                                    throw new InvalidDataException($"The CreateInstall entry '{entry.FullName}' uses an unknown compression method");
                            }

                            logicalOffset += headerSize + compSize;
                            compressedRemaining -= headerSize + compSize;
                            outputRemaining -= outSize;
                        }

                        if (compressedRemaining != 0)
                            throw new InvalidDataException($"The GEA file '{entry.FullName}' has trailing compressed data");
                    }
                    catch
                    {
                        if (output != null) { output.Dispose(); output = null; }
                        if (outputPath != null) { try { File.Delete(outputPath); } catch { } }
                        throw;
                    }
                    finally
                    {
                        output?.Dispose();
                    }

                    if (!selected) continue;
                    if (writtenSize != entry.Size)
                    {
                        try { File.Delete(outputPath); } catch { }
                        throw new InvalidDataException($"The extracted CreateInstall file '{entry.FullName}' has an unexpected length");
                    }
                    if (runningCrc != entry.Crc32)
                    {
                        try { File.Delete(outputPath); } catch { }
                        throw new InvalidDataException($"The extracted CreateInstall file '{entry.FullName}' failed its GEA CRC32 check");
                    }
                    writtenPaths.Add(outputPath);
                }

                return writtenPaths.ToArray();
            }
            finally
            {
                if (ppmdDecoderObj is IDisposable disposablePpmd) disposablePpmd.Dispose();
                if (workspace != null) ArrayPool<byte>.Shared.Return(workspace);
                if (inputBuf != null) ArrayPool<byte>.Shared.Return(inputBuf);
                foreach (var fs in companions.Values) fs.Dispose();
            }
        }
    }
}
