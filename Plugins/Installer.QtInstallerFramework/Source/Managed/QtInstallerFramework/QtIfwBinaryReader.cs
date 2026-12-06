// SPDX-License-Identifier: GPL-3.0-or-later
#nullable enable
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace Dumplings.InstallerParsers.QtInstallerFramework
{
    public sealed class QtIfwRange
    {
        public long Start { get; }
        public long Length { get; }
        public long End => Start + Length;

        public QtIfwRange(long start, long length)
        {
            Start = start;
            Length = length;
        }

        public QtIfwRange Moved(long offset) => new QtIfwRange(Start + offset, Length);
    }

    public sealed class QtIfwBinaryLayoutResult
    {
        public string Path { get; set; } = string.Empty;
        public string InstallerType { get; } = "exe";
        public string Family { get; } = "Qt Installer Framework";
        public string CookieKind { get; set; } = string.Empty;
        public long EndOfExecutable { get; set; }
        public long EndOfBinaryContent { get; set; }
        public long BinaryContentSize { get; set; }
        public long MagicMarker { get; set; }
        public string MagicMarkerName { get; set; } = string.Empty;
        public string MagicCookie { get; set; } = string.Empty;
        public long MetaResourceCount { get; set; }
        public long ResourceCount { get; set; }
        public QtIfwRange[] MetaResourceSegments { get; set; } = Array.Empty<QtIfwRange>();
        public QtIfwRange PrimaryIndexSegment { get; set; } = new QtIfwRange(0, 0);
        public QtIfwRange ResourceCollectionsSegment { get; set; } = new QtIfwRange(0, 0);
        public QtIfwRange ComponentIndexSegment { get; set; } = new QtIfwRange(0, 0);
        public QtIfwRange OperationsSegment { get; set; } = new QtIfwRange(0, 0);
    }

    public sealed class QtIfwResourceEntry
    {
        public string Name { get; }
        public QtIfwRange Segment { get; }

        public QtIfwResourceEntry(string name, QtIfwRange segment)
        {
            Name = name;
            Segment = segment;
        }
    }

    public sealed class QtIfwResourceCollection
    {
        public string Name { get; }
        public QtIfwRange Segment { get; }
        public QtIfwResourceEntry[] Resources { get; }

        public QtIfwResourceCollection(string name, QtIfwRange segment, QtIfwResourceEntry[] resources)
        {
            Name = name;
            Segment = segment;
            Resources = resources;
        }
    }

    public sealed class QtIfwLegacyComponentCollection
    {
        public string Name { get; }
        public string Kind { get; } = "LegacyComponent";
        public QtIfwRange Segment { get; }
        public QtIfwResourceEntry[] Resources { get; }

        public QtIfwLegacyComponentCollection(string name, QtIfwRange segment, QtIfwResourceEntry[] resources)
        {
            Name = name;
            Segment = segment;
            Resources = resources;
        }
    }

    public sealed class QtIfwRawOperation
    {
        public int Index { get; }
        public string Name { get; }
        public string RawXml { get; }

        public QtIfwRawOperation(int index, string name, string rawXml)
        {
            Index = index;
            Name = name;
            RawXml = rawXml;
        }
    }

    public static class QtIfwBinaryReader
    {
        private const long MarkerInstaller = 0x12023233L;
        private const long MarkerUninstaller = 0x12023234L;
        private const long MarkerUpdater = 0x12023235L;
        private const long MarkerPackageManager = 0x12023236L;

        // Shared 7-byte suffix of both IFW executable (0xF8) and DAT (0xF9) magic cookies.
        private static ReadOnlySpan<byte> CookieSuffix => new byte[] { 0x68, 0xD6, 0x99, 0x1C, 0x0A, 0x63, 0xC2 };

        public static string GetMarkerName(long marker)
        {
            return marker switch
            {
                MarkerInstaller => "Installer",
                MarkerUninstaller => "Uninstaller",
                MarkerUpdater => "Updater",
                MarkerPackageManager => "PackageManager",
                _ => "Unknown"
            };
        }

        private static void AssertRange(QtIfwRange range, long fileLength, string name)
        {
            if (range.Start < 0 || range.Length < 0 || range.End > fileLength)
            {
                throw new InvalidDataException($"Invalid Qt Installer Framework {name} range: start={range.Start} length={range.Length}");
            }
        }

        internal static void ReadExactAt(Stream stream, long offset, byte[] buffer, int count)
        {
            stream.Position = offset;
            int total = 0;
            while (total < count)
            {
                int read = stream.Read(buffer, total, count - total);
                if (read <= 0)
                {
                    throw new EndOfStreamException($"Unexpected end of stream reading {count} bytes at offset {offset}.");
                }
                total += read;
            }
        }

        private static bool TryFindCookieReverse(ReadOnlySpan<byte> window, out int localOffset, out bool isDataCookie)
        {
            // Scan backward for the 7-byte suffix preceded by 0xF8 (Executable) or 0xF9 (Data).
            int searchEnd = window.Length;
            while (searchEnd >= 8)
            {
                int suffixIndex = window.Slice(1, searchEnd - 1).LastIndexOf(CookieSuffix);
                if (suffixIndex < 0) break;
                int candidate = suffixIndex; // index of byte before suffix (since slice started at 1)
                byte first = window[candidate];
                if (first == 0xF8 || first == 0xF9)
                {
                    localOffset = candidate;
                    isDataCookie = first == 0xF9;
                    return true;
                }
                searchEnd = candidate + 7;
            }
            localOffset = -1;
            isDataCookie = false;
            return false;
        }

        public static QtIfwBinaryLayoutResult ReadBinaryLayout(Stream stream, string path, int maxCookieSearchBytes, int maxMetaResourceCount)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanSeek) throw new ArgumentException("The Qt Installer Framework analysis stream must be seekable", nameof(stream));

            long originalPosition = stream.Position;
            try
            {
                long fileLength = stream.Length;
                long maxSearch = Math.Min((long)maxCookieSearchBytes, fileLength);
                if (maxSearch < 8)
                {
                    throw new InvalidDataException("No Qt Installer Framework magic cookie was found near the end of the file");
                }

                // Fast path: check the last 64 KiB first (off LOH); only expand up to maxCookieSearchBytes if needed.
                int initialLen = (int)Math.Min(65536L, maxSearch);
                long windowStart = fileLength - initialLen;
                int windowLen = initialLen;
                byte[] rented = ArrayPool<byte>.Shared.Rent(windowLen);
                try
                {
                    ReadExactAt(stream, windowStart, rented, windowLen);
                    bool found = TryFindCookieReverse(rented.AsSpan(0, windowLen), out int localCookieOffset, out bool isData);

                    if (!found && maxSearch > initialLen)
                    {
                        ArrayPool<byte>.Shared.Return(rented);
                        windowLen = (int)maxSearch;
                        windowStart = fileLength - windowLen;
                        rented = ArrayPool<byte>.Shared.Rent(windowLen);
                        ReadExactAt(stream, windowStart, rented, windowLen);
                        found = TryFindCookieReverse(rented.AsSpan(0, windowLen), out localCookieOffset, out isData);
                    }

                    if (!found)
                    {
                        throw new InvalidDataException("No Qt Installer Framework magic cookie was found near the end of the file");
                    }

                    long cookieOffset = windowStart + localCookieOffset;
                    long endOfBinaryContent = cookieOffset + 8;
                    long metaDataCountOffset = endOfBinaryContent - 32;
                    if (metaDataCountOffset < 0)
                    {
                        throw new InvalidDataException("Qt Installer Framework trailer is truncated");
                    }

                    long metaResourceCount = ReadInt64FromWindowOrStream(stream, rented, windowStart, windowLen, metaDataCountOffset);
                    if (metaResourceCount < 0 || metaResourceCount > maxMetaResourceCount)
                    {
                        throw new InvalidDataException($"Invalid Qt Installer Framework meta resource count: {metaResourceCount}");
                    }

                    long trailerOffset = endOfBinaryContent - ((metaResourceCount * 16L) + 64L);
                    if (trailerOffset < 0)
                    {
                        throw new InvalidDataException("Qt Installer Framework segment table is truncated");
                    }

                    int trailerLength = (int)(endOfBinaryContent - trailerOffset);
                    byte[]? trailerBuffer = null;
                    ReadOnlySpan<byte> trailer;
                    if (trailerOffset >= windowStart && (trailerOffset + trailerLength) <= (windowStart + windowLen))
                    {
                        trailer = rented.AsSpan((int)(trailerOffset - windowStart), trailerLength);
                    }
                    else
                    {
                        trailerBuffer = ArrayPool<byte>.Shared.Rent(trailerLength);
                        ReadExactAt(stream, trailerOffset, trailerBuffer, trailerLength);
                        trailer = trailerBuffer.AsSpan(0, trailerLength);
                    }

                    try
                    {
                        var primarySeg = new QtIfwRange(
                            BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(0, 8)),
                            BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(8, 8)));

                        int cursor = 16;
                        var rawMeta = new QtIfwRange[(int)metaResourceCount];
                        for (int i = 0; i < (int)metaResourceCount; i++)
                        {
                            rawMeta[i] = new QtIfwRange(
                                BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(cursor, 8)),
                                BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(cursor + 8, 8)));
                            cursor += 16;
                        }

                        var rawOps = new QtIfwRange(
                            BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(cursor, 8)),
                            BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(cursor + 8, 8)));
                        long resourceCount = BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(cursor + 16, 8));
                        long binaryContentSize = BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(cursor + 24, 8));
                        long magicMarker = BinaryPrimitives.ReadInt64LittleEndian(trailer.Slice(cursor + 32, 8));
                        ulong cookieVal = BinaryPrimitives.ReadUInt64LittleEndian(trailer.Slice(cursor + 40, 8));
                        string magicCookieHex = "0x" + cookieVal.ToString("x16");

                        long endOfExecutable = endOfBinaryContent - binaryContentSize;
                        if (endOfExecutable < 0 || endOfExecutable > fileLength)
                        {
                            throw new InvalidDataException($"Invalid Qt Installer Framework executable/content split offset: {endOfExecutable}");
                        }

                        var adjustedMeta = new QtIfwRange[(int)metaResourceCount];
                        for (int i = 0; i < (int)metaResourceCount; i++)
                        {
                            var moved = rawMeta[i].Moved(endOfExecutable);
                            AssertRange(moved, fileLength, "meta resource");
                            adjustedMeta[i] = moved;
                        }

                        var adjustedPrimary = primarySeg.Moved(endOfExecutable);
                        var adjustedOps = rawOps.Moved(endOfExecutable);
                        AssertRange(adjustedPrimary, fileLength, "resource collection");
                        AssertRange(adjustedOps, fileLength, "operation");

                        return new QtIfwBinaryLayoutResult
                        {
                            Path = path,
                            CookieKind = isData ? "Data" : "Executable",
                            EndOfExecutable = endOfExecutable,
                            EndOfBinaryContent = endOfBinaryContent,
                            BinaryContentSize = binaryContentSize,
                            MagicMarker = magicMarker,
                            MagicMarkerName = GetMarkerName(magicMarker),
                            MagicCookie = magicCookieHex,
                            MetaResourceCount = metaResourceCount,
                            ResourceCount = resourceCount,
                            MetaResourceSegments = adjustedMeta,
                            PrimaryIndexSegment = adjustedPrimary,
                            ResourceCollectionsSegment = adjustedPrimary,
                            ComponentIndexSegment = adjustedPrimary,
                            OperationsSegment = adjustedOps
                        };
                    }
                    finally
                    {
                        if (trailerBuffer != null) ArrayPool<byte>.Shared.Return(trailerBuffer);
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(rented);
                }
            }
            finally
            {
                stream.Position = originalPosition;
            }
        }

        private static long ReadInt64FromWindowOrStream(Stream stream, byte[] window, long windowStart, int windowLen, long offset)
        {
            if (offset >= windowStart && (offset + 8) <= (windowStart + windowLen))
            {
                return BinaryPrimitives.ReadInt64LittleEndian(window.AsSpan((int)(offset - windowStart), 8));
            }
            byte[] small = new byte[8];
            ReadExactAt(stream, offset, small, 8);
            return BinaryPrimitives.ReadInt64LittleEndian(small);
        }

        private static string ReadUtf8ByteArray(Stream stream, ref long cursor, long maxOffset, int maxByteArrayLength)
        {
            if (cursor < 0 || cursor + 8 > maxOffset)
            {
                throw new InvalidDataException("The Qt Installer Framework byte-array length is outside its enclosing segment");
            }
            Span<byte> lenBuf = stackalloc byte[8];
            stream.Position = cursor;
            ReadSpanExact(stream, lenBuf);
            long length = BinaryPrimitives.ReadInt64LittleEndian(lenBuf);
            if (length < 0 || length > maxByteArrayLength)
            {
                throw new InvalidDataException($"Invalid Qt Installer Framework byte-array length: {length}");
            }
            if (length > maxOffset - cursor - 8)
            {
                throw new InvalidDataException("The Qt Installer Framework byte array extends beyond its enclosing segment");
            }
            cursor += 8;
            if (length == 0) return string.Empty;

            int len = (int)length;
            byte[] rented = ArrayPool<byte>.Shared.Rent(len);
            try
            {
                ReadExactAt(stream, cursor, rented, len);
                cursor += len;
                return Encoding.UTF8.GetString(rented, 0, len);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(rented);
            }
        }

        private static long ReadInt64At(Stream stream, long offset)
        {
            Span<byte> buf = stackalloc byte[8];
            stream.Position = offset;
            ReadSpanExact(stream, buf);
            return BinaryPrimitives.ReadInt64LittleEndian(buf);
        }

        private static QtIfwRange ReadRangeAt(Stream stream, long offset)
        {
            Span<byte> buf = stackalloc byte[16];
            stream.Position = offset;
            ReadSpanExact(stream, buf);
            return new QtIfwRange(
                BinaryPrimitives.ReadInt64LittleEndian(buf.Slice(0, 8)),
                BinaryPrimitives.ReadInt64LittleEndian(buf.Slice(8, 8)));
        }

        private static void ReadSpanExact(Stream stream, Span<byte> destination)
        {
            int total = 0;
            while (total < destination.Length)
            {
                int read = stream.Read(destination.Slice(total));
                if (read <= 0) throw new EndOfStreamException("Unexpected end of stream.");
                total += read;
            }
        }

        public static QtIfwResourceCollection[] ReadResourceCollections(
            Stream stream,
            long segmentStart,
            long segmentLength,
            long endOfExecutable,
            int maxCollectionCount,
            int maxResourceCount,
            int maxByteArrayLength)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (segmentLength < 8) return Array.Empty<QtIfwResourceCollection>();

            long originalPosition = stream.Position;
            try
            {
                long fileLength = stream.Length;
                long segmentEnd = segmentStart + segmentLength;
                long cursor = segmentStart;
                long collectionCount = ReadInt64At(stream, cursor);
                cursor += 8;
                if (collectionCount < 0 || collectionCount > maxCollectionCount)
                {
                    throw new InvalidDataException($"Invalid Qt Installer Framework resource collection count: {collectionCount}");
                }

                var collections = new QtIfwResourceCollection[(int)collectionCount];
                for (int c = 0; c < (int)collectionCount; c++)
                {
                    string name = ReadUtf8ByteArray(stream, ref cursor, segmentEnd, maxByteArrayLength);
                    var colSeg = ReadRangeAt(stream, cursor).Moved(endOfExecutable);
                    cursor += 16;
                    AssertRange(colSeg, fileLength, "resource collection data");

                    long dataCursor = colSeg.Start;
                    long resourceCount = ReadInt64At(stream, dataCursor);
                    dataCursor += 8;
                    if (resourceCount < 0 || resourceCount > maxResourceCount)
                    {
                        throw new InvalidDataException($"Invalid Qt Installer Framework resource count: {resourceCount}");
                    }

                    var resources = new QtIfwResourceEntry[(int)resourceCount];
                    for (int r = 0; r < (int)resourceCount; r++)
                    {
                        string resName = ReadUtf8ByteArray(stream, ref dataCursor, colSeg.End, maxByteArrayLength);
                        var resSeg = ReadRangeAt(stream, dataCursor).Moved(endOfExecutable);
                        dataCursor += 16;
                        AssertRange(resSeg, fileLength, "resource data");
                        resources[r] = new QtIfwResourceEntry(resName, resSeg);
                    }

                    collections[c] = new QtIfwResourceCollection(name, colSeg, resources);
                }

                if (cursor + 8 != segmentEnd)
                {
                    throw new InvalidDataException($"The Qt Installer Framework resource-collection index was not consumed exactly: cursor={cursor} end={segmentEnd}");
                }
                long trailingCount = ReadInt64At(stream, cursor);
                if (trailingCount != collectionCount)
                {
                    throw new InvalidDataException("The Qt Installer Framework resource-collection count footer does not match its header");
                }

                return collections;
            }
            finally
            {
                stream.Position = originalPosition;
            }
        }

        public static QtIfwLegacyComponentCollection[] ReadLegacyComponentCollections(
            Stream stream,
            long segmentStart,
            long segmentLength,
            long endOfExecutable,
            int maxComponentCount,
            int maxResourceCount,
            int maxByteArrayLength)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (segmentLength < 16)
            {
                throw new InvalidDataException("The Qt IFW 1.x component index is truncated");
            }

            long originalPosition = stream.Position;
            try
            {
                long fileLength = stream.Length;
                long segmentEnd = segmentStart + segmentLength;
                long cursor = segmentStart;
                long componentCount = ReadInt64At(stream, cursor);
                cursor += 8;
                if (componentCount < 0 || componentCount > maxComponentCount)
                {
                    throw new InvalidDataException($"Invalid Qt Installer Framework component count: {componentCount}");
                }

                var components = new QtIfwLegacyComponentCollection[(int)componentCount];
                for (int c = 0; c < (int)componentCount; c++)
                {
                    string name = ReadUtf8ByteArray(stream, ref cursor, segmentEnd, maxByteArrayLength);
                    if (cursor + 16 > segmentEnd)
                    {
                        throw new InvalidDataException("The Qt IFW 1.x component index entry is truncated");
                    }
                    var compSeg = ReadRangeAt(stream, cursor).Moved(endOfExecutable);
                    cursor += 16;
                    AssertRange(compSeg, fileLength, "legacy component data");

                    long dataCursor = compSeg.Start;
                    long archiveCount = ReadInt64At(stream, dataCursor);
                    dataCursor += 8;
                    if (archiveCount < 0 || archiveCount > maxResourceCount)
                    {
                        throw new InvalidDataException($"Invalid Qt Installer Framework archive count: {archiveCount}");
                    }

                    var archives = new QtIfwResourceEntry[(int)archiveCount];
                    for (int a = 0; a < (int)archiveCount; a++)
                    {
                        string archiveName = ReadUtf8ByteArray(stream, ref dataCursor, compSeg.End, maxByteArrayLength);
                        if (dataCursor + 16 > compSeg.End)
                        {
                            throw new InvalidDataException("The Qt IFW 1.x archive descriptor is truncated");
                        }
                        var archiveSeg = ReadRangeAt(stream, dataCursor).Moved(endOfExecutable);
                        dataCursor += 16;
                        AssertRange(archiveSeg, fileLength, "legacy component archive");
                        if (archiveSeg.Start < compSeg.Start || archiveSeg.End > compSeg.End)
                        {
                            throw new InvalidDataException($"The Qt IFW 1.x archive '{archiveName}' is outside its component data range");
                        }
                        archives[a] = new QtIfwResourceEntry(archiveName, archiveSeg);
                    }

                    components[c] = new QtIfwLegacyComponentCollection(name, compSeg, archives);
                }

                if (cursor + 8 != segmentEnd)
                {
                    throw new InvalidDataException("The Qt IFW 1.x component index was not consumed exactly");
                }
                long trailingCount = ReadInt64At(stream, cursor);
                if (trailingCount != componentCount)
                {
                    throw new InvalidDataException("The Qt IFW 1.x component index count footer does not match its header");
                }

                return components;
            }
            finally
            {
                stream.Position = originalPosition;
            }
        }

        public static QtIfwRawOperation[] ReadOperations(
            Stream stream,
            long segmentStart,
            long segmentLength,
            int maxOperationCount,
            int maxOperationBytes,
            int maxByteArrayLength)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (segmentLength == 0) return Array.Empty<QtIfwRawOperation>();
            if (segmentLength < 16 || segmentLength > maxOperationBytes)
            {
                throw new InvalidDataException($"Invalid Qt Installer Framework operations segment length: {segmentLength}");
            }

            long originalPosition = stream.Position;
            try
            {
                long segmentEnd = segmentStart + segmentLength;
                long cursor = segmentStart;
                long count = ReadInt64At(stream, cursor);
                cursor += 8;
                if (count < 0 || count > maxOperationCount)
                {
                    throw new InvalidDataException($"Invalid Qt Installer Framework performed-operation count: {count}");
                }

                var operations = new QtIfwRawOperation[(int)count];
                for (int i = 0; i < (int)count; i++)
                {
                    string name = ReadUtf8ByteArray(stream, ref cursor, segmentEnd, maxByteArrayLength);
                    string data = ReadUtf8ByteArray(stream, ref cursor, segmentEnd, maxByteArrayLength);
                    operations[i] = new QtIfwRawOperation(i, name, data);
                }

                if (cursor + 8 != segmentEnd)
                {
                    throw new InvalidDataException($"The Qt Installer Framework operations segment was not consumed exactly: cursor={cursor} end={segmentEnd}");
                }
                long trailingCount = ReadInt64At(stream, cursor);
                if (trailingCount != count)
                {
                    throw new InvalidDataException("The Qt Installer Framework performed-operation count footer does not match its header");
                }

                return operations;
            }
            finally
            {
                stream.Position = originalPosition;
            }
        }

        public static void CopyEntryStreamToFile(
            Stream entryStream,
            string outputPath,
            string entryKey,
            long expectedSize,
            long priorBytes,
            long maximumExpandedBytes)
        {
            byte[] buffer = ArrayPool<byte>.Shared.Rent(65536);
            try
            {
                using var outputStream = File.Open(outputPath, FileMode.Create, FileAccess.Write, FileShare.Read);
                long actualSize = 0;
                int read;
                while ((read = entryStream.Read(buffer, 0, 65536)) > 0)
                {
                    actualSize += read;
                    if (priorBytes + actualSize > maximumExpandedBytes)
                    {
                        throw new InvalidDataException($"The selected Qt Installer Framework package files exceed the {maximumExpandedBytes}-byte limit");
                    }
                    outputStream.Write(buffer, 0, read);
                }
                if (actualSize != expectedSize)
                {
                    throw new InvalidDataException($"The Qt Installer Framework package entry '{entryKey}' expanded to {actualSize} bytes, expected {expectedSize}");
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }
    }
}
