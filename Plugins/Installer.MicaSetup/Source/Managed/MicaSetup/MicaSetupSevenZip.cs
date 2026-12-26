// SPDX-License-Identifier: Apache-2.0
// Format specification: 7z container, LZMA, LZMA2, BCJ (x86), and BCJ2 (public domain LZMA SDK specification).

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

namespace Dumplings.MicaSetup
{
    /// <summary>Describes one non-directory file entry inside a MicaSetup 7z payload archive.</summary>
    public sealed class MicaSetupSevenZipEntry
    {
        public int Index { get; internal set; }
        public string Key { get; internal set; } = string.Empty;
        public string FullName => Key;
        public long Size { get; internal set; }
        public long Length => Size;
        public long CompressedSize => 0L;
        public int FolderIndex { get; internal set; } = -1;
        public long OffsetInFolder { get; internal set; }
        public uint? Crc { get; internal set; }
        public bool IsEncrypted => false;
        public string LinkTarget => null;
    }

    /// <summary>Describes one requested output file for single-pass folder-grouped extraction.</summary>
    public sealed class MicaSetupSevenZipExtractionRequest
    {
        public int EntryIndex { get; set; }
        public string DestinationPath { get; set; } = string.Empty;
        public long MaximumBytes { get; set; }
    }

    /// <summary>
    /// Bounded, streaming, low-allocation 7z reader supporting Copy, LZMA, LZMA2, x86 BCJ, and BCJ2.
    /// Returns null from TryOpen for non-7z formats or unsupported codecs (such as AES encryption) so callers
    /// can fall back to the general SharpCompress archive path.
    /// </summary>
    public sealed class MicaSetupSevenZipArchive : IDisposable
    {
        private const int HeaderSize = 32;
        private const int MaxSupportedCodersPerFolder = 8;
        private const int MaxEncodedHeaderBytes = 64 * 1024 * 1024;
        private const uint MaxDictionaryBytes = 256u * 1024u * 1024u;
        private const int PooledDictionaryLimit = 1024 * 1024;
        private const int IoBufferSize = 65536;

        // 7z header property IDs
        private const byte PropEnd = 0x00;
        private const byte PropHeader = 0x01;
        private const byte PropArchiveProperties = 0x02;
        private const byte PropAdditionalStreamsInfo = 0x03;
        private const byte PropMainStreamsInfo = 0x04;
        private const byte PropFilesInfo = 0x05;
        private const byte PropPackInfo = 0x06;
        private const byte PropUnpackInfo = 0x07;
        private const byte PropSubStreamsInfo = 0x08;
        private const byte PropSize = 0x09;
        private const byte PropCrc = 0x0A;
        private const byte PropFolder = 0x0B;
        private const byte PropCodersUnpackSize = 0x0C;
        private const byte PropNumUnpackStream = 0x0D;
        private const byte PropEmptyStream = 0x0E;
        private const byte PropEmptyFile = 0x0F;
        private const byte PropAnti = 0x10;
        private const byte PropName = 0x11;
        private const byte PropWinAttributes = 0x15;
        private const byte PropEncodedHeader = 0x17;

        // 7z codec IDs encoded big-endian into ulong
        private const ulong MethodCopy = 0x00UL;
        private const ulong MethodLzma2 = 0x21UL;
        private const ulong MethodLzma = 0x030101UL;
        private const ulong MethodBcj = 0x03030103UL;
        private const ulong MethodBcj2 = 0x0303011BUL;

        private readonly Stream _stream;
        private readonly long _rangeOffset;
        private readonly long _rangeLength;
        private readonly long _dataStartOffset;
        private readonly long[] _packStreamOffsets;
        private readonly long[] _packSizes;
        private readonly FolderInfo[] _folders;
        private readonly MicaSetupSevenZipEntry[] _entries;
        private bool _disposed;

        public IReadOnlyList<MicaSetupSevenZipEntry> Entries => _entries;

        private MicaSetupSevenZipArchive(
            Stream stream,
            long rangeOffset,
            long rangeLength,
            long dataStartOffset,
            long[] packStreamOffsets,
            long[] packSizes,
            FolderInfo[] folders,
            MicaSetupSevenZipEntry[] entries)
        {
            _stream = stream;
            _rangeOffset = rangeOffset;
            _rangeLength = rangeLength;
            _dataStartOffset = dataStartOffset;
            _packStreamOffsets = packStreamOffsets;
            _packSizes = packSizes;
            _folders = folders;
            _entries = entries;
        }

        public void Dispose()
        {
            _disposed = true;
        }

        /// <summary>
        /// Attempt to open a 7z archive within the specified byte range of a caller-owned seekable stream.
        /// Returns null when the range is not a 7z archive or uses features/codecs that require SharpCompress.
        /// Throws InvalidDataException when a 7z signature is present but its headers are corrupt or exceed limits.
        /// </summary>
        public static MicaSetupSevenZipArchive TryOpen(Stream stream, long rangeOffset, long rangeLength, int maximumEntries = 65536)
        {
            if (stream == null) { throw new ArgumentNullException(nameof(stream)); }
            if (!stream.CanRead || !stream.CanSeek) { throw new ArgumentException("The 7z reader requires a readable, seekable stream.", nameof(stream)); }
            if (rangeOffset < 0 || rangeLength < 0 || rangeOffset > stream.Length || rangeLength > stream.Length - rangeOffset)
            {
                throw new InvalidDataException("The 7z archive range is outside its containing stream.");
            }
            if (rangeLength < HeaderSize) { return null; }

            long originalPosition = stream.Position;
            try
            {
                Span<byte> sigHeader = stackalloc byte[HeaderSize];
                stream.Position = rangeOffset;
                ReadExactly(stream, sigHeader);

                if (sigHeader[0] != 0x37 || sigHeader[1] != 0x7A || sigHeader[2] != 0xBC ||
                    sigHeader[3] != 0xAF || sigHeader[4] != 0x27 || sigHeader[5] != 0x1C)
                {
                    return null;
                }

                if (sigHeader[6] != 0)
                {
                    return null;
                }

                uint startHeaderCrc = BinaryPrimitives.ReadUInt32LittleEndian(sigHeader.Slice(8, 4));
                if (Crc32.Compute(sigHeader.Slice(12, 20)) != startHeaderCrc)
                {
                    throw new InvalidDataException("The 7z start header CRC is invalid.");
                }

                ulong nextHeaderOffset = BinaryPrimitives.ReadUInt64LittleEndian(sigHeader.Slice(12, 8));
                ulong nextHeaderSize = BinaryPrimitives.ReadUInt64LittleEndian(sigHeader.Slice(20, 8));
                uint nextHeaderCrc = BinaryPrimitives.ReadUInt32LittleEndian(sigHeader.Slice(28, 4));

                if (nextHeaderSize == 0)
                {
                    return new MicaSetupSevenZipArchive(
                        stream,
                        rangeOffset,
                        rangeLength,
                        HeaderSize,
                        Array.Empty<long>(),
                        Array.Empty<long>(),
                        Array.Empty<FolderInfo>(),
                        Array.Empty<MicaSetupSevenZipEntry>());
                }

                if (nextHeaderSize > MaxEncodedHeaderBytes ||
                    nextHeaderOffset > (ulong)(rangeLength - HeaderSize) ||
                    nextHeaderSize > (ulong)(rangeLength - HeaderSize) - nextHeaderOffset)
                {
                    throw new InvalidDataException("The 7z next header range is outside the archive stream.");
                }

                byte[] headerBytes = new byte[(int)nextHeaderSize];
                stream.Position = checked(rangeOffset + HeaderSize + (long)nextHeaderOffset);
                ReadExactly(stream, headerBytes);

                if (Crc32.Compute(headerBytes) != nextHeaderCrc)
                {
                    throw new InvalidDataException("The 7z next header CRC is invalid.");
                }

                HeaderReader headerReader = new HeaderReader(headerBytes);
                byte headerType = headerReader.ReadByte();
                if (headerType == PropEncodedHeader)
                {
                    if (!TryDecodeEncodedHeader(stream, rangeOffset, rangeLength, ref headerReader, out byte[] decodedHeader))
                    {
                        return null;
                    }
                    headerReader = new HeaderReader(decodedHeader);
                    headerType = headerReader.ReadByte();
                }

                if (headerType != PropHeader)
                {
                    throw new InvalidDataException("The 7z header does not begin with a valid kHeader marker.");
                }

                return ParseHeader(stream, rangeOffset, rangeLength, ref headerReader, maximumEntries);
            }
            finally
            {
                stream.Position = originalPosition;
            }
        }

        /// <summary>
        /// Extract selected entries grouped by solid folder so each needed folder is decoded at most once
        /// and decoding stops immediately after the last requested entry in that folder.
        /// </summary>
        public void ExtractEntries(IReadOnlyList<MicaSetupSevenZipExtractionRequest> requests, long maximumTotalBytes)
        {
            if (_disposed) { throw new ObjectDisposedException(nameof(MicaSetupSevenZipArchive)); }
            if (requests == null || requests.Count == 0) { return; }

            long plannedBytes = 0;
            Dictionary<int, List<MicaSetupSevenZipExtractionRequest>> byFolder = null;
            List<MicaSetupSevenZipExtractionRequest> emptyRequests = null;

            for (int i = 0; i < requests.Count; i++)
            {
                MicaSetupSevenZipExtractionRequest req = requests[i];
                if (req == null) { throw new ArgumentNullException(nameof(requests)); }
                if (req.EntryIndex < 0 || req.EntryIndex >= _entries.Length)
                {
                    throw new ArgumentOutOfRangeException(nameof(requests), "Requested 7z entry index is out of range.");
                }
                MicaSetupSevenZipEntry entry = _entries[req.EntryIndex];
                if (entry.Size < 0 || entry.Size > req.MaximumBytes)
                {
                    throw new InvalidDataException("The archive entry exceeds the " + req.MaximumBytes + "-byte output limit.");
                }
                if (entry.Size > maximumTotalBytes - plannedBytes)
                {
                    throw new InvalidDataException("The archive selection exceeds the " + maximumTotalBytes + "-byte output limit.");
                }
                plannedBytes += entry.Size;

                if (entry.Size == 0 || entry.FolderIndex < 0)
                {
                    if (emptyRequests == null) { emptyRequests = new List<MicaSetupSevenZipExtractionRequest>(); }
                    emptyRequests.Add(req);
                }
                else
                {
                    if (byFolder == null) { byFolder = new Dictionary<int, List<MicaSetupSevenZipExtractionRequest>>(); }
                    if (!byFolder.TryGetValue(entry.FolderIndex, out List<MicaSetupSevenZipExtractionRequest> list))
                    {
                        list = new List<MicaSetupSevenZipExtractionRequest>();
                        byFolder[entry.FolderIndex] = list;
                    }
                    list.Add(req);
                }
            }

            if (emptyRequests != null)
            {
                for (int i = 0; i < emptyRequests.Count; i++)
                {
                    WriteEmptyFile(emptyRequests[i].DestinationPath);
                }
            }

            if (byFolder == null) { return; }

            long originalPosition = _stream.Position;
            byte[] ioBuffer = ArrayPool<byte>.Shared.Rent(IoBufferSize);
            try
            {
                foreach (KeyValuePair<int, List<MicaSetupSevenZipExtractionRequest>> pair in byFolder)
                {
                    int folderIndex = pair.Key;
                    List<MicaSetupSevenZipExtractionRequest> folderRequests = pair.Value;
                    folderRequests.Sort((a, b) =>
                    {
                        long offA = _entries[a.EntryIndex].OffsetInFolder;
                        long offB = _entries[b.EntryIndex].OffsetInFolder;
                        int cmp = offA.CompareTo(offB);
                        return cmp != 0 ? cmp : a.EntryIndex.CompareTo(b.EntryIndex);
                    });

                    long maxEndOffset = 0;
                    for (int i = 0; i < folderRequests.Count; i++)
                    {
                        MicaSetupSevenZipEntry e = _entries[folderRequests[i].EntryIndex];
                        long end = checked(e.OffsetInFolder + e.Size);
                        if (end > maxEndOffset) { maxEndOffset = end; }
                    }

                    FolderInfo folder = _folders[folderIndex];
                    if (maxEndOffset > folder.UnpackSize)
                    {
                        throw new InvalidDataException("A 7z entry range exceeds its containing folder unpack size.");
                    }

                    using (Stream folderStream = OpenFolderStream(_stream, _rangeOffset, _rangeLength, _dataStartOffset, _packStreamOffsets, _packSizes, folder, maxEndOffset))
                    {
                        long currentPos = 0;
                        int reqIdx = 0;
                        while (reqIdx < folderRequests.Count)
                        {
                            MicaSetupSevenZipExtractionRequest firstReq = folderRequests[reqIdx];
                            MicaSetupSevenZipEntry entry = _entries[firstReq.EntryIndex];

                            if (entry.OffsetInFolder < currentPos)
                            {
                                throw new InvalidDataException("Overlapping 7z entry offsets within a solid folder.");
                            }
                            if (entry.OffsetInFolder > currentPos)
                            {
                                DrainBytes(folderStream, entry.OffsetInFolder - currentPos, ioBuffer);
                                currentPos = entry.OffsetInFolder;
                            }

                            // Collect any duplicate requests targeting the exact same entry index.
                            int groupEnd = reqIdx + 1;
                            while (groupEnd < folderRequests.Count && folderRequests[groupEnd].EntryIndex == firstReq.EntryIndex)
                            {
                                groupEnd++;
                            }

                            ExtractSingleEntryFromStream(folderStream, entry, folderRequests, reqIdx, groupEnd, ioBuffer);
                            currentPos += entry.Size;
                            reqIdx = groupEnd;
                        }
                    }
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(ioBuffer);
                _stream.Position = originalPosition;
            }
        }

        private static void WriteEmptyFile(string destinationPath)
        {
            string parent = Path.GetDirectoryName(destinationPath);
            if (!string.IsNullOrEmpty(parent)) { Directory.CreateDirectory(parent); }
            using (FileStream fs = new FileStream(destinationPath, FileMode.Create, FileAccess.Write, FileShare.None))
            {
            }
        }

        private static void ExtractSingleEntryFromStream(
            Stream folderStream,
            MicaSetupSevenZipEntry entry,
            List<MicaSetupSevenZipExtractionRequest> requests,
            int startIndex,
            int endIndex,
            byte[] ioBuffer)
        {
            int targetCount = endIndex - startIndex;
            FileStream[] outputs = new FileStream[targetCount];
            bool succeeded = false;
            try
            {
                for (int i = 0; i < targetCount; i++)
                {
                    string path = requests[startIndex + i].DestinationPath;
                    string parent = Path.GetDirectoryName(path);
                    if (!string.IsNullOrEmpty(parent)) { Directory.CreateDirectory(parent); }
                    outputs[i] = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, IoBufferSize);
                }

                uint crc = 0xFFFFFFFFu;
                bool checkCrc = entry.Crc.HasValue;
                long remaining = entry.Size;
                while (remaining > 0)
                {
                    int toRead = (int)Math.Min(remaining, ioBuffer.Length);
                    int read = folderStream.Read(ioBuffer, 0, toRead);
                    if (read <= 0)
                    {
                        throw new EndOfStreamException("Unexpected end of 7z folder stream while extracting '" + entry.Key + "'.");
                    }
                    if (checkCrc)
                    {
                        crc = Crc32.Update(crc, ioBuffer, 0, read);
                    }
                    for (int i = 0; i < targetCount; i++)
                    {
                        outputs[i].Write(ioBuffer, 0, read);
                    }
                    remaining -= read;
                }

                if (checkCrc && (crc ^ 0xFFFFFFFFu) != entry.Crc.Value)
                {
                    throw new InvalidDataException("CRC mismatch while extracting 7z entry '" + entry.Key + "'.");
                }

                succeeded = true;
            }
            finally
            {
                for (int i = 0; i < targetCount; i++)
                {
                    if (outputs[i] != null)
                    {
                        outputs[i].Dispose();
                    }
                    if (!succeeded)
                    {
                        try
                        {
                            string path = requests[startIndex + i].DestinationPath;
                            if (File.Exists(path)) { File.Delete(path); }
                        }
                        catch (IOException) { }
                        catch (UnauthorizedAccessException) { }
                    }
                }
            }
        }

        private static void DrainBytes(Stream stream, long byteCount, byte[] scratch)
        {
            long remaining = byteCount;
            while (remaining > 0)
            {
                int toRead = (int)Math.Min(remaining, scratch.Length);
                int read = stream.Read(scratch, 0, toRead);
                if (read <= 0)
                {
                    throw new EndOfStreamException("Unexpected end of 7z folder stream while skipping preceding entries.");
                }
                remaining -= read;
            }
        }

        private static bool TryDecodeEncodedHeader(
            Stream stream,
            long rangeOffset,
            long rangeLength,
            ref HeaderReader reader,
            out byte[] decodedHeader)
        {
            decodedHeader = null;
            if (!TryReadStreamsInfo(ref reader, 1024, out StreamsInfo info))
            {
                return false;
            }
            if (info.Folders == null || info.Folders.Length != 1)
            {
                return false;
            }
            FolderInfo folder = info.Folders[0];
            if (!IsFolderSupported(folder))
            {
                return false;
            }
            if (folder.UnpackSize < 0 || folder.UnpackSize > MaxEncodedHeaderBytes)
            {
                throw new InvalidDataException("The 7z encoded header unpack size exceeds parser limits.");
            }

            long dataStartOffset = checked(HeaderSize + info.PackPos);
            long[] packOffsets = ComputePackOffsets(info.PackSizes, dataStartOffset, rangeLength);
            byte[] buffer = new byte[(int)folder.UnpackSize];
            using (Stream folderStream = OpenFolderStream(stream, rangeOffset, rangeLength, dataStartOffset, packOffsets, info.PackSizes, folder, folder.UnpackSize))
            {
                int offset = 0;
                int remaining = buffer.Length;
                while (remaining > 0)
                {
                    int read = folderStream.Read(buffer, offset, remaining);
                    if (read <= 0)
                    {
                        throw new EndOfStreamException("The 7z encoded header stream ended prematurely.");
                    }
                    offset += read;
                    remaining -= read;
                }
            }

            if (folder.HasCrc && Crc32.Compute(buffer) != folder.Crc)
            {
                throw new InvalidDataException("The 7z encoded header CRC is invalid.");
            }

            decodedHeader = buffer;
            return true;
        }

        private static MicaSetupSevenZipArchive ParseHeader(
            Stream stream,
            long rangeOffset,
            long rangeLength,
            ref HeaderReader reader,
            int maximumEntries)
        {
            StreamsInfo mainStreams = null;
            FileRecord[] rawFiles = null;

            while (true)
            {
                byte prop = reader.ReadByte();
                if (prop == PropEnd) { break; }
                switch (prop)
                {
                    case PropArchiveProperties:
                        SkipArchiveProperties(ref reader);
                        break;
                    case PropAdditionalStreamsInfo:
                        return null;
                    case PropMainStreamsInfo:
                        if (!TryReadStreamsInfo(ref reader, maximumEntries, out mainStreams))
                        {
                            return null;
                        }
                        break;
                    case PropFilesInfo:
                        if (!TryReadFilesInfo(ref reader, maximumEntries, out rawFiles))
                        {
                            return null;
                        }
                        break;
                    default:
                        return null;
                }
            }

            FolderInfo[] folders = mainStreams?.Folders ?? Array.Empty<FolderInfo>();
            for (int i = 0; i < folders.Length; i++)
            {
                if (!IsFolderSupported(folders[i]))
                {
                    return null;
                }
            }

            long dataStartOffset = mainStreams != null ? checked(HeaderSize + mainStreams.PackPos) : HeaderSize;
            long[] packSizes = mainStreams?.PackSizes ?? Array.Empty<long>();
            long[] packOffsets = ComputePackOffsets(packSizes, dataStartOffset, rangeLength);

            List<MicaSetupSevenZipEntry> entries = new List<MicaSetupSevenZipEntry>();
            if (rawFiles != null && rawFiles.Length > 0)
            {
                int folderIdx = 0;
                int subIdx = 0;
                long folderOffset = 0;
                int substreamCrcCursor = 0;
                int substreamSizeCursor = 0;

                int[] numSubStreams = mainStreams?.NumUnpackStreamsPerFolder;
                long[] subSizes = mainStreams?.SubStreamSizes ?? Array.Empty<long>();
                uint?[] subCrcs = mainStreams?.SubStreamCrcs ?? Array.Empty<uint?>();

                // Precompute per-folder substream sizes and CRCs cleanly.
                long[][] folderSubSizes = new long[folders.Length][];
                uint?[][] folderSubCrcs = new uint?[folders.Length][];
                for (int fi = 0; fi < folders.Length; fi++)
                {
                    int count = (numSubStreams != null && fi < numSubStreams.Length) ? numSubStreams[fi] : 1;
                    folderSubSizes[fi] = new long[count];
                    folderSubCrcs[fi] = new uint?[count];
                    if (count == 1)
                    {
                        folderSubSizes[fi][0] = folders[fi].UnpackSize;
                        if (folders[fi].HasCrc)
                        {
                            folderSubCrcs[fi][0] = folders[fi].Crc;
                        }
                        else if (substreamCrcCursor < subCrcs.Length)
                        {
                            folderSubCrcs[fi][0] = subCrcs[substreamCrcCursor++];
                        }
                    }
                    else if (count > 1)
                    {
                        long sum = 0;
                        for (int si = 0; si < count - 1; si++)
                        {
                            if (substreamSizeCursor >= subSizes.Length)
                            {
                                throw new InvalidDataException("The 7z SubStreamsInfo size table is truncated.");
                            }
                            long sz = subSizes[substreamSizeCursor++];
                            folderSubSizes[fi][si] = sz;
                            sum = checked(sum + sz);
                        }
                        if (sum > folders[fi].UnpackSize)
                        {
                            throw new InvalidDataException("The 7z SubStreamsInfo sizes exceed their folder unpack size.");
                        }
                        folderSubSizes[fi][count - 1] = folders[fi].UnpackSize - sum;
                        for (int si = 0; si < count; si++)
                        {
                            if (substreamCrcCursor < subCrcs.Length)
                            {
                                folderSubCrcs[fi][si] = subCrcs[substreamCrcCursor++];
                            }
                        }
                    }
                }

                for (int i = 0; i < rawFiles.Length; i++)
                {
                    FileRecord rec = rawFiles[i];
                    // If a POSIX symlink is indicated in upper 16 bits of WinAttributes, defer to SharpCompress.
                    if (rec.HasWinAttributes && ((rec.WinAttributes >> 16) & 0xF000u) == 0xA000u)
                    {
                        return null;
                    }
                    if (rec.IsAnti)
                    {
                        continue;
                    }
                    if (rec.IsEmptyStream)
                    {
                        if (!rec.IsEmptyFile)
                        {
                            // Directory entry: excluded from Entries to match Get-InstallerArchiveEntry.
                            continue;
                        }
                        entries.Add(new MicaSetupSevenZipEntry
                        {
                            Index = entries.Count,
                            Key = rec.Name,
                            Size = 0,
                            FolderIndex = -1,
                            OffsetInFolder = 0,
                            Crc = null
                        });
                        continue;
                    }

                    while (folderIdx < folders.Length && subIdx >= folderSubSizes[folderIdx].Length)
                    {
                        folderIdx++;
                        subIdx = 0;
                        folderOffset = 0;
                    }
                    if (folderIdx >= folders.Length)
                    {
                        throw new InvalidDataException("The 7z FilesInfo references more non-empty streams than exist in MainStreamsInfo.");
                    }

                    long size = folderSubSizes[folderIdx][subIdx];
                    uint? crc = folderSubCrcs[folderIdx][subIdx];
                    entries.Add(new MicaSetupSevenZipEntry
                    {
                        Index = entries.Count,
                        Key = rec.Name,
                        Size = size,
                        FolderIndex = folderIdx,
                        OffsetInFolder = folderOffset,
                        Crc = crc
                    });
                    folderOffset = checked(folderOffset + size);
                    subIdx++;
                }
            }

            return new MicaSetupSevenZipArchive(
                stream,
                rangeOffset,
                rangeLength,
                dataStartOffset,
                packOffsets,
                packSizes,
                folders,
                entries.ToArray());
        }

        private static long[] ComputePackOffsets(long[] packSizes, long dataStartOffset, long rangeLength)
        {
            long[] offsets = new long[packSizes.Length];
            long cursor = 0;
            for (int i = 0; i < packSizes.Length; i++)
            {
                if (packSizes[i] < 0)
                {
                    throw new InvalidDataException("A 7z pack stream has a negative size.");
                }
                offsets[i] = cursor;
                cursor = checked(cursor + packSizes[i]);
                if (dataStartOffset > rangeLength || cursor > rangeLength - dataStartOffset)
                {
                    throw new InvalidDataException("A 7z pack stream range exceeds the archive length.");
                }
            }
            return offsets;
        }

        private static void SkipArchiveProperties(ref HeaderReader reader)
        {
            while (true)
            {
                byte prop = reader.ReadByte();
                if (prop == PropEnd) { break; }
                ulong size = reader.ReadNumber();
                reader.Skip(size);
            }
        }

        private static bool TryReadStreamsInfo(ref HeaderReader reader, int maximumEntries, out StreamsInfo info)
        {
            info = new StreamsInfo();
            byte prop = reader.ReadByte();

            if (prop == PropPackInfo)
            {
                info.PackPos = checked((long)reader.ReadNumber());
                int numPackStreams = checked((int)reader.ReadNumber());
                if (numPackStreams < 0 || numPackStreams > 1048576)
                {
                    throw new InvalidDataException("The 7z pack stream count exceeds parser limits.");
                }
                info.PackSizes = new long[numPackStreams];
                while (true)
                {
                    byte p = reader.ReadByte();
                    if (p == PropEnd) { break; }
                    if (p == PropSize)
                    {
                        for (int i = 0; i < numPackStreams; i++)
                        {
                            info.PackSizes[i] = checked((long)reader.ReadNumber());
                        }
                    }
                    else if (p == PropCrc)
                    {
                        ReadHashDigests(ref reader, numPackStreams);
                    }
                    else
                    {
                        return false;
                    }
                }
                prop = reader.ReadByte();
            }

            if (prop == PropUnpackInfo)
            {
                byte folderMarker = reader.ReadByte();
                if (folderMarker != PropFolder)
                {
                    throw new InvalidDataException("Expected kFolder in 7z UnpackInfo.");
                }
                ulong rawNumFolders = reader.ReadNumber();
                if (rawNumFolders > (ulong)maximumEntries || rawNumFolders > 1048576UL)
                {
                    throw new InvalidDataException("The 7z folder count exceeds the configured entry limit.");
                }
                int numFolders = (int)rawNumFolders;
                byte external = reader.ReadByte();
                if (external != 0)
                {
                    return false;
                }

                FolderInfo[] folders = new FolderInfo[numFolders];
                int packStreamCursor = 0;
                for (int fi = 0; fi < numFolders; fi++)
                {
                    if (!TryReadFolder(ref reader, packStreamCursor, out FolderInfo folder))
                    {
                        return false;
                    }
                    packStreamCursor = checked(packStreamCursor + folder.PackedStreamIndices.Length);
                    folders[fi] = folder;
                }

                byte unpackSizeMarker = reader.ReadByte();
                if (unpackSizeMarker != PropCodersUnpackSize)
                {
                    throw new InvalidDataException("Expected kCodersUnpackSize in 7z UnpackInfo.");
                }
                for (int fi = 0; fi < numFolders; fi++)
                {
                    FolderInfo folder = folders[fi];
                    folder.UnpackSizes = new long[folder.TotalOutStreams];
                    for (int oi = 0; oi < folder.TotalOutStreams; oi++)
                    {
                        folder.UnpackSizes[oi] = checked((long)reader.ReadNumber());
                    }
                    folder.UnpackSize = folder.UnpackSizes[folder.FinalOutStreamIndex];
                }

                byte next = reader.ReadByte();
                if (next == PropCrc)
                {
                    uint?[] crcs = ReadHashDigests(ref reader, numFolders);
                    for (int fi = 0; fi < numFolders; fi++)
                    {
                        if (crcs[fi].HasValue)
                        {
                            folders[fi].HasCrc = true;
                            folders[fi].Crc = crcs[fi].Value;
                        }
                    }
                    next = reader.ReadByte();
                }
                if (next != PropEnd)
                {
                    throw new InvalidDataException("Expected kEnd at the end of 7z UnpackInfo.");
                }
                info.Folders = folders;
                prop = reader.ReadByte();
            }

            if (prop == PropSubStreamsInfo)
            {
                int numFolders = info.Folders?.Length ?? 0;
                int[] numUnpackStreams = new int[numFolders];
                for (int i = 0; i < numFolders; i++) { numUnpackStreams[i] = 1; }
                long totalUnpackStreams = numFolders;
                bool seenNumUnpackStream = false;
                bool seenSize = false;
                bool seenCrc = false;
                List<long> subSizes = new List<long>();
                uint?[] subCrcs = null;

                while (true)
                {
                    byte p = reader.ReadByte();
                    if (p == PropEnd) { break; }
                    if (p == PropNumUnpackStream)
                    {
                        if (seenNumUnpackStream)
                        {
                            throw new InvalidDataException("Duplicate kNumUnpackStream section in 7z SubStreamsInfo.");
                        }
                        seenNumUnpackStream = true;
                        totalUnpackStreams = 0;
                        for (int i = 0; i < numFolders; i++)
                        {
                            ulong rawCount = reader.ReadNumber();
                            if (rawCount > (ulong)maximumEntries || totalUnpackStreams + (long)rawCount > maximumEntries)
                            {
                                throw new InvalidDataException("The 7z SubStreamsInfo unpack stream count exceeds the configured entry limit.");
                            }
                            numUnpackStreams[i] = (int)rawCount;
                            totalUnpackStreams += (long)rawCount;
                        }
                    }
                    else if (p == PropSize)
                    {
                        if (seenSize)
                        {
                            throw new InvalidDataException("Duplicate kSize section in 7z SubStreamsInfo.");
                        }
                        seenSize = true;
                        if (totalUnpackStreams > maximumEntries)
                        {
                            throw new InvalidDataException("The 7z SubStreamsInfo unpack stream count exceeds the configured entry limit.");
                        }
                        for (int i = 0; i < numFolders; i++)
                        {
                            int count = numUnpackStreams[i];
                            for (int j = 0; j < count - 1; j++)
                            {
                                subSizes.Add(checked((long)reader.ReadNumber()));
                            }
                        }
                    }
                    else if (p == PropCrc)
                    {
                        if (seenCrc)
                        {
                            throw new InvalidDataException("Duplicate kCRC section in 7z SubStreamsInfo.");
                        }
                        seenCrc = true;
                        if (totalUnpackStreams > maximumEntries)
                        {
                            throw new InvalidDataException("The 7z SubStreamsInfo unpack stream count exceeds the configured entry limit.");
                        }
                        int numDigests = 0;
                        for (int i = 0; i < numFolders; i++)
                        {
                            int count = numUnpackStreams[i];
                            if (count != 1 || !info.Folders[i].HasCrc)
                            {
                                numDigests = checked(numDigests + count);
                            }
                        }
                        if (numDigests > maximumEntries)
                        {
                            throw new InvalidDataException("The 7z SubStreamsInfo unpack stream count exceeds the configured entry limit.");
                        }
                        subCrcs = ReadHashDigests(ref reader, numDigests);
                    }
                    else
                    {
                        return false;
                    }
                }
                if (totalUnpackStreams > maximumEntries)
                {
                    throw new InvalidDataException("The 7z SubStreamsInfo unpack stream count exceeds the configured entry limit.");
                }

                info.NumUnpackStreamsPerFolder = numUnpackStreams;
                info.SubStreamSizes = subSizes.ToArray();
                info.SubStreamCrcs = subCrcs ?? Array.Empty<uint?>();
                prop = reader.ReadByte();
            }

            if (prop != PropEnd)
            {
                throw new InvalidDataException("Expected kEnd at the end of 7z StreamsInfo.");
            }
            return true;
        }

        private static bool TryReadFolder(ref HeaderReader reader, int firstPackStreamId, out FolderInfo folder)
        {
            folder = null;
            int numCoders = checked((int)reader.ReadNumber());
            if (numCoders <= 0 || numCoders > MaxSupportedCodersPerFolder)
            {
                return false;
            }

            CoderInfo[] coders = new CoderInfo[numCoders];
            int totalIn = 0;
            int totalOut = 0;
            for (int i = 0; i < numCoders; i++)
            {
                byte flags = reader.ReadByte();
                int idSize = flags & 0x0F;
                bool isComplex = (flags & 0x10) != 0;
                bool hasAttributes = (flags & 0x20) != 0;
                if ((flags & 0xC0) != 0 || idSize > 8)
                {
                    return false;
                }

                ulong methodId = 0;
                for (int b = 0; b < idSize; b++)
                {
                    methodId = (methodId << 8) | reader.ReadByte();
                }

                int numIn = 1;
                int numOut = 1;
                if (isComplex)
                {
                    numIn = checked((int)reader.ReadNumber());
                    numOut = checked((int)reader.ReadNumber());
                }
                if (numIn <= 0 || numOut != 1 || numIn > 4)
                {
                    return false;
                }

                byte[] props = Array.Empty<byte>();
                if (hasAttributes)
                {
                    int propsSize = checked((int)reader.ReadNumber());
                    if (propsSize < 0 || propsSize > 1024)
                    {
                        return false;
                    }
                    props = reader.ReadBytes(propsSize);
                }

                coders[i] = new CoderInfo
                {
                    MethodId = methodId,
                    NumInStreams = numIn,
                    NumOutStreams = numOut,
                    InStreamStart = totalIn,
                    OutStreamIndex = totalOut,
                    Properties = props
                };
                totalIn = checked(totalIn + numIn);
                totalOut = checked(totalOut + numOut);
            }

            int numBindPairs = totalOut - 1;
            int[] bindIn = new int[numBindPairs];
            int[] bindOut = new int[numBindPairs];
            bool[] inBound = new bool[totalIn];
            bool[] outBound = new bool[totalOut];
            for (int i = 0; i < numBindPairs; i++)
            {
                int inIdx = checked((int)reader.ReadNumber());
                int outIdx = checked((int)reader.ReadNumber());
                if (inIdx < 0 || inIdx >= totalIn || outIdx < 0 || outIdx >= totalOut)
                {
                    throw new InvalidDataException("A 7z folder bind pair index is out of range.");
                }
                bindIn[i] = inIdx;
                bindOut[i] = outIdx;
                inBound[inIdx] = true;
                outBound[outIdx] = true;
            }

            int numPackedStreams = totalIn - numBindPairs;
            if (numPackedStreams <= 0)
            {
                throw new InvalidDataException("A 7z folder has no packed input streams.");
            }
            int[] packedIndices = new int[numPackedStreams];
            if (numPackedStreams == 1)
            {
                int unbound = -1;
                for (int i = 0; i < totalIn; i++)
                {
                    if (!inBound[i]) { unbound = i; break; }
                }
                if (unbound < 0)
                {
                    throw new InvalidDataException("A 7z folder has no unbound input stream.");
                }
                packedIndices[0] = unbound;
            }
            else
            {
                for (int i = 0; i < numPackedStreams; i++)
                {
                    int idx = checked((int)reader.ReadNumber());
                    if (idx < 0 || idx >= totalIn)
                    {
                        throw new InvalidDataException("A 7z packed stream index is out of range.");
                    }
                    packedIndices[i] = idx;
                }
            }

            int finalOut = -1;
            for (int i = 0; i < totalOut; i++)
            {
                if (!outBound[i]) { finalOut = i; break; }
            }
            if (finalOut < 0)
            {
                throw new InvalidDataException("A 7z folder has no unbound output stream.");
            }

            folder = new FolderInfo
            {
                Coders = coders,
                BindIn = bindIn,
                BindOut = bindOut,
                PackedStreamIndices = packedIndices,
                FirstPackStreamId = firstPackStreamId,
                TotalInStreams = totalIn,
                TotalOutStreams = totalOut,
                FinalOutStreamIndex = finalOut
            };
            return true;
        }

        private static bool TryReadFilesInfo(ref HeaderReader reader, int maximumEntries, out FileRecord[] files)
        {
            files = null;
            int numFiles = checked((int)reader.ReadNumber());
            if (numFiles < 0 || numFiles > maximumEntries)
            {
                throw new InvalidDataException("The 7z file count exceeds the " + maximumEntries + "-entry analysis limit.");
            }

            FileRecord[] records = new FileRecord[numFiles];
            for (int i = 0; i < numFiles; i++) { records[i] = new FileRecord(); }

            bool[] emptyStreams = null;
            int numEmptyStreams = 0;
            bool[] emptyFiles = null;
            bool[] antiItems = null;

            while (true)
            {
                byte prop = reader.ReadByte();
                if (prop == PropEnd) { break; }
                ulong propSize = reader.ReadNumber();
                int propStart = reader.Position;
                if (propSize > (ulong)reader.Remaining)
                {
                    throw new InvalidDataException("A 7z FilesInfo property extends past the header.");
                }
                int propEnd = checked(propStart + (int)propSize);

                switch (prop)
                {
                    case PropEmptyStream:
                        emptyStreams = reader.ReadBitVector(numFiles);
                        numEmptyStreams = 0;
                        for (int i = 0; i < numFiles; i++)
                        {
                            if (emptyStreams[i])
                            {
                                records[i].IsEmptyStream = true;
                                numEmptyStreams++;
                            }
                        }
                        break;
                    case PropEmptyFile:
                        emptyFiles = reader.ReadBitVector(numEmptyStreams);
                        break;
                    case PropAnti:
                        antiItems = reader.ReadBitVector(numEmptyStreams);
                        break;
                    case PropName:
                        if (reader.ReadByte() != 0) { return false; }
                        int nameBytes = propEnd - reader.Position;
                        if ((nameBytes & 1) != 0)
                        {
                            throw new InvalidDataException("The 7z UTF-16LE file name block has an odd byte length.");
                        }
                        for (int i = 0; i < numFiles; i++)
                        {
                            records[i].Name = reader.ReadNullTerminatedUtf16(propEnd);
                        }
                        break;
                    case PropWinAttributes:
                        bool[] defined = ReadOptionalBitVector(ref reader, numFiles);
                        if (reader.ReadByte() != 0) { return false; }
                        for (int i = 0; i < numFiles; i++)
                        {
                            if (defined[i])
                            {
                                records[i].HasWinAttributes = true;
                                records[i].WinAttributes = reader.ReadUInt32();
                            }
                        }
                        break;
                    default:
                        reader.Position = propEnd;
                        break;
                }

                if (reader.Position != propEnd)
                {
                    reader.Position = propEnd;
                }
            }

            if (emptyStreams != null)
            {
                int emptyIdx = 0;
                for (int i = 0; i < numFiles; i++)
                {
                    if (!emptyStreams[i]) { continue; }
                    if (emptyFiles != null && emptyIdx < emptyFiles.Length)
                    {
                        records[i].IsEmptyFile = emptyFiles[emptyIdx];
                    }
                    if (antiItems != null && emptyIdx < antiItems.Length)
                    {
                        records[i].IsAnti = antiItems[emptyIdx];
                    }
                    emptyIdx++;
                }
            }

            files = records;
            return true;
        }

        private static bool[] ReadOptionalBitVector(ref HeaderReader reader, int count)
        {
            byte allDefined = reader.ReadByte();
            if (allDefined != 0)
            {
                bool[] all = new bool[count];
                for (int i = 0; i < count; i++) { all[i] = true; }
                return all;
            }
            return reader.ReadBitVector(count);
        }

        private static uint?[] ReadHashDigests(ref HeaderReader reader, int count)
        {
            bool[] defined = ReadOptionalBitVector(ref reader, count);
            uint?[] result = new uint?[count];
            for (int i = 0; i < count; i++)
            {
                if (defined[i])
                {
                    result[i] = reader.ReadUInt32();
                }
            }
            return result;
        }

        private static bool IsFolderSupported(FolderInfo folder)
        {
            if (folder == null || folder.Coders == null || folder.Coders.Length == 0) { return false; }
            for (int i = 0; i < folder.Coders.Length; i++)
            {
                CoderInfo coder = folder.Coders[i];
                switch (coder.MethodId)
                {
                    case MethodCopy:
                        if (coder.NumInStreams != 1) { return false; }
                        break;
                    case MethodLzma:
                        if (coder.NumInStreams != 1 || coder.Properties.Length != 5) { return false; }
                        if (coder.Properties[0] >= 225) { return false; }
                        uint lzmaDict = BinaryPrimitives.ReadUInt32LittleEndian(coder.Properties.AsSpan(1, 4));
                        if (lzmaDict > MaxDictionaryBytes) { return false; }
                        break;
                    case MethodLzma2:
                        if (coder.NumInStreams != 1 || coder.Properties.Length != 1) { return false; }
                        byte p = coder.Properties[0];
                        if (p > 39) { return false; }
                        uint lzma2Dict = (uint)(2 | (p & 1)) << (p / 2 + 11);
                        if (lzma2Dict > MaxDictionaryBytes) { return false; }
                        break;
                    case MethodBcj:
                        if (coder.NumInStreams != 1 || (coder.Properties.Length != 0 && coder.Properties.Length != 4)) { return false; }
                        break;
                    case MethodBcj2:
                        if (coder.NumInStreams != 4 || coder.Properties.Length != 0) { return false; }
                        break;
                    default:
                        return false;
                }
            }
            return true;
        }

        private static Stream OpenFolderStream(
            Stream baseStream,
            long rangeOffset,
            long rangeLength,
            long dataStartOffset,
            long[] packStreamOffsets,
            long[] packSizes,
            FolderInfo folder,
            long maxOutputNeeded)
        {
            return BuildOutputStream(
                baseStream,
                rangeOffset,
                dataStartOffset,
                packStreamOffsets,
                packSizes,
                folder,
                folder.FinalOutStreamIndex,
                maxOutputNeeded,
                0);
        }

        private static Stream BuildOutputStream(
            Stream baseStream,
            long rangeOffset,
            long dataStartOffset,
            long[] packStreamOffsets,
            long[] packSizes,
            FolderInfo folder,
            int outStreamIndex,
            long maxOutputNeeded,
            int depth)
        {
            if (depth > MaxSupportedCodersPerFolder)
            {
                throw new InvalidDataException("A 7z folder coder graph contains a cycle.");
            }

            CoderInfo coder = folder.Coders[outStreamIndex];
            long declaredUnpackSize = folder.UnpackSizes[outStreamIndex];
            long effectiveLimit = declaredUnpackSize;
            if (maxOutputNeeded >= 0 && maxOutputNeeded < declaredUnpackSize)
            {
                // Allow one chunk-reader prefetch window beyond maxOutputNeeded, clamped to declaredUnpackSize,
                // so downstream chunked readers never ask the LZMA core to emit bytes past its window limit.
                long padded = maxOutputNeeded <= long.MaxValue - IoBufferSize ? maxOutputNeeded + IoBufferSize : declaredUnpackSize;
                if (padded < effectiveLimit) { effectiveLimit = padded; }
            }

            Stream[] inputs = new Stream[coder.NumInStreams];
            bool success = false;
            try
            {
                for (int i = 0; i < coder.NumInStreams; i++)
                {
                    int inIndex = coder.InStreamStart + i;
                    int boundOut = folder.FindBoundOutStream(inIndex);
                    if (boundOut >= 0)
                    {
                        // For BCJ2, call/jump/range streams are bounded by their own unpack sizes, while
                        // main stream never produces more bytes than the BCJ2 output limit.
                        long childLimit = (coder.MethodId == MethodBcj2 && i == 0) ? effectiveLimit : -1;
                        inputs[i] = BuildOutputStream(
                            baseStream,
                            rangeOffset,
                            dataStartOffset,
                            packStreamOffsets,
                            packSizes,
                            folder,
                            boundOut,
                            childLimit,
                            depth + 1);
                    }
                    else
                    {
                        int packPosIndex = folder.FindPackedStreamPosition(inIndex);
                        int packId = checked(folder.FirstPackStreamId + packPosIndex);
                        if (packId < 0 || packId >= packSizes.Length)
                        {
                            throw new InvalidDataException("A 7z folder references a missing pack stream.");
                        }
                        long absOffset = checked(rangeOffset + dataStartOffset + packStreamOffsets[packId]);
                        inputs[i] = new PooledRangeReadStream(baseStream, absOffset, packSizes[packId]);
                    }
                }

                Stream result;
                switch (coder.MethodId)
                {
                    case MethodCopy:
                        result = inputs[0];
                        inputs[0] = null;
                        break;
                    case MethodLzma:
                        result = new FastLzmaStream(inputs[0], coder.Properties, declaredUnpackSize, effectiveLimit);
                        inputs[0] = null;
                        break;
                    case MethodLzma2:
                        result = new FastLzma2Stream(inputs[0], coder.Properties[0], declaredUnpackSize, effectiveLimit);
                        inputs[0] = null;
                        break;
                    case MethodBcj:
                        uint startOffset = coder.Properties.Length == 4
                            ? BinaryPrimitives.ReadUInt32LittleEndian(coder.Properties)
                            : 0u;
                        result = new FastBcjX86Stream(inputs[0], declaredUnpackSize, startOffset);
                        inputs[0] = null;
                        break;
                    case MethodBcj2:
                        result = new FastBcj2Stream(inputs[0], inputs[1], inputs[2], inputs[3], declaredUnpackSize);
                        inputs[0] = inputs[1] = inputs[2] = inputs[3] = null;
                        break;
                    default:
                        throw new NotSupportedException("Unsupported 7z coder 0x" + coder.MethodId.ToString("X") + ".");
                }
                success = true;
                return result;
            }
            finally
            {
                if (!success)
                {
                    for (int i = 0; i < inputs.Length; i++)
                    {
                        if (inputs[i] != null) { inputs[i].Dispose(); }
                    }
                }
            }
        }

        private static void ReadExactly(Stream stream, Span<byte> destination)
        {
            int offset = 0;
            while (offset < destination.Length)
            {
                int read = stream.Read(destination.Slice(offset));
                if (read <= 0) { throw new EndOfStreamException("Unexpected end of 7z stream."); }
                offset += read;
            }
        }

        private sealed class StreamsInfo
        {
            internal long PackPos;
            internal long[] PackSizes = Array.Empty<long>();
            internal FolderInfo[] Folders = Array.Empty<FolderInfo>();
            internal int[] NumUnpackStreamsPerFolder;
            internal long[] SubStreamSizes = Array.Empty<long>();
            internal uint?[] SubStreamCrcs = Array.Empty<uint?>();
        }

        private sealed class CoderInfo
        {
            internal ulong MethodId;
            internal int NumInStreams;
            internal int NumOutStreams;
            internal int InStreamStart;
            internal int OutStreamIndex;
            internal byte[] Properties = Array.Empty<byte>();
        }

        private sealed class FolderInfo
        {
            internal CoderInfo[] Coders;
            internal int[] BindIn;
            internal int[] BindOut;
            internal int[] PackedStreamIndices;
            internal int FirstPackStreamId;
            internal int TotalInStreams;
            internal int TotalOutStreams;
            internal int FinalOutStreamIndex;
            internal long[] UnpackSizes;
            internal long UnpackSize;
            internal bool HasCrc;
            internal uint Crc;

            internal int FindBoundOutStream(int inIndex)
            {
                for (int i = 0; i < BindIn.Length; i++)
                {
                    if (BindIn[i] == inIndex) { return BindOut[i]; }
                }
                return -1;
            }

            internal int FindPackedStreamPosition(int inIndex)
            {
                for (int i = 0; i < PackedStreamIndices.Length; i++)
                {
                    if (PackedStreamIndices[i] == inIndex) { return i; }
                }
                throw new InvalidDataException("A 7z folder input stream is neither bound nor listed as packed.");
            }
        }

        private sealed class FileRecord
        {
            internal string Name = string.Empty;
            internal bool IsEmptyStream;
            internal bool IsEmptyFile;
            internal bool IsAnti;
            internal bool HasWinAttributes;
            internal uint WinAttributes;
        }

        private struct HeaderReader
        {
            private readonly byte[] _data;
            internal int Position;

            internal HeaderReader(byte[] data)
            {
                _data = data;
                Position = 0;
            }

            internal int Remaining => _data.Length - Position;

            internal byte ReadByte()
            {
                if (Position >= _data.Length) { throw new EndOfStreamException("Truncated 7z header."); }
                return _data[Position++];
            }

            internal uint ReadUInt32()
            {
                if (Position > _data.Length - 4) { throw new EndOfStreamException("Truncated 7z header uint32."); }
                uint value = BinaryPrimitives.ReadUInt32LittleEndian(_data.AsSpan(Position, 4));
                Position += 4;
                return value;
            }

            internal byte[] ReadBytes(int count)
            {
                if (count < 0 || Position > _data.Length - count) { throw new EndOfStreamException("Truncated 7z header bytes."); }
                byte[] copy = new byte[count];
                Buffer.BlockCopy(_data, Position, copy, 0, count);
                Position += count;
                return copy;
            }

            internal void Skip(ulong count)
            {
                if (count > (ulong)Remaining) { throw new EndOfStreamException("Truncated 7z header skip."); }
                Position += (int)count;
            }

            internal ulong ReadNumber()
            {
                byte first = ReadByte();
                byte mask = 0x80;
                ulong value = 0;
                for (int i = 0; i < 8; i++)
                {
                    if ((first & mask) == 0)
                    {
                        ulong high = (ulong)(first & (mask - 1));
                        return value | (high << (8 * i));
                    }
                    value |= (ulong)ReadByte() << (8 * i);
                    mask >>= 1;
                }
                return value;
            }

            internal bool[] ReadBitVector(int count)
            {
                bool[] bits = new bool[count];
                int mask = 0;
                byte current = 0;
                for (int i = 0; i < count; i++)
                {
                    if (mask == 0)
                    {
                        current = ReadByte();
                        mask = 0x80;
                    }
                    bits[i] = (current & mask) != 0;
                    mask >>= 1;
                }
                return bits;
            }

            internal string ReadNullTerminatedUtf16(int limit)
            {
                int start = Position;
                int cursor = start;
                while (cursor + 1 < limit)
                {
                    if (_data[cursor] == 0 && _data[cursor + 1] == 0)
                    {
                        string text = Encoding.Unicode.GetString(_data, start, cursor - start);
                        Position = cursor + 2;
                        return text;
                    }
                    cursor += 2;
                }
                throw new InvalidDataException("Unterminated UTF-16LE file name in 7z header.");
            }
        }

        private static class Crc32
        {
            private static readonly uint[] Tables = BuildTables();

            private static uint[] BuildTables()
            {
                uint[] tables = new uint[8 * 256];
                for (uint i = 0; i < 256; i++)
                {
                    uint c = i;
                    for (int k = 0; k < 8; k++)
                    {
                        c = (c & 1u) != 0 ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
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
                        tables[curr + i] = tables[c & 0xFFu] ^ (c >> 8);
                    }
                }
                return tables;
            }

            internal static uint Compute(ReadOnlySpan<byte> data)
            {
                return UpdateSpan(0xFFFFFFFFu, data) ^ 0xFFFFFFFFu;
            }

            internal static uint Update(uint crc, byte[] buffer, int offset, int count)
            {
                return UpdateSpan(crc, buffer.AsSpan(offset, count));
            }

            private static uint UpdateSpan(uint crc, ReadOnlySpan<byte> data)
            {
                if (data.IsEmpty) return crc;
                if (Pclmulqdq.IsSupported && Sse41.IsSupported && data.Length >= 64)
                    return UpdatePclmulqdq(crc, data);
                if (ArmCrc32.IsSupported)
                    return UpdateArm(crc, data);
                return UpdateScalar(crc, data);
            }

            private static uint UpdatePclmulqdq(uint crc, ReadOnlySpan<byte> data)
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
                return offset < length ? UpdateScalar(result, data.Slice(offset)) : result;
            }

            private static uint UpdateArm(uint crc, ReadOnlySpan<byte> data)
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

            private static uint UpdateScalar(uint crc, ReadOnlySpan<byte> data)
            {
                uint[] table = Tables;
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
                    crc = table[(crc ^ data[i]) & 0xFFu] ^ (crc >> 8);
                }
                return crc;
            }
        }

        /// <summary>
        /// Zero-allocation buffered range view over a shared seekable base stream.
        /// Safely repositions the underlying stream on each chunk refill so multiple
        /// parallel folder inputs (such as BCJ2's 4 streams) can share one FileStream.
        /// </summary>
        private sealed class PooledRangeReadStream : Stream
        {
            private readonly Stream _baseStream;
            private readonly long _startOffset;
            private readonly long _length;
            private byte[] _buffer;
            private int _bufPos;
            private int _bufLen;
            private long _position;
            private bool _disposed;

            internal PooledRangeReadStream(Stream baseStream, long startOffset, long length)
            {
                _baseStream = baseStream;
                _startOffset = startOffset;
                _length = length;
                int chunkSize = (int)Math.Min(IoBufferSize, Math.Max(4096L, length));
                _buffer = ArrayPool<byte>.Shared.Rent(chunkSize);
            }

            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => _length;
            public override long Position
            {
                get => _position;
                set => throw new NotSupportedException();
            }

            public override int ReadByte()
            {
                if (_bufPos < _bufLen)
                {
                    _position++;
                    return _buffer[_bufPos++];
                }
                if (_position >= _length) { return -1; }
                FillBuffer();
                if (_bufPos < _bufLen)
                {
                    _position++;
                    return _buffer[_bufPos++];
                }
                return -1;
            }

            public override int Read(byte[] buffer, int offset, int count)
            {
                if (count <= 0 || _position >= _length) { return 0; }
                if (_bufPos >= _bufLen)
                {
                    FillBuffer();
                    if (_bufPos >= _bufLen) { return 0; }
                }
                int available = _bufLen - _bufPos;
                int toCopy = Math.Min(count, available);
                Buffer.BlockCopy(_buffer, _bufPos, buffer, offset, toCopy);
                _bufPos += toCopy;
                _position += toCopy;
                return toCopy;
            }

            private void FillBuffer()
            {
                long remaining = _length - _position;
                if (remaining <= 0)
                {
                    _bufPos = 0;
                    _bufLen = 0;
                    return;
                }
                _baseStream.Position = _startOffset + _position;
                int toRead = (int)Math.Min(remaining, _buffer.Length);
                _bufLen = _baseStream.Read(_buffer, 0, toRead);
                _bufPos = 0;
            }

            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

            protected override void Dispose(bool disposing)
            {
                if (!_disposed)
                {
                    _disposed = true;
                    if (_buffer != null)
                    {
                        ArrayPool<byte>.Shared.Return(_buffer);
                        _buffer = null;
                    }
                }
                base.Dispose(disposing);
            }
        }

        /// <summary>
        /// High-throughput buffered byte feeder for LZMA/LZMA2/BCJ2 avoiding virtual Stream.ReadByte calls.
        /// </summary>
        private sealed class ByteChunkReader : IDisposable
        {
            private readonly Stream _source;
            private byte[] _buffer;
            private int _pos;
            private int _len;
            private bool _disposed;

            internal ByteChunkReader(Stream source, int chunkSize = IoBufferSize)
            {
                _source = source;
                _buffer = ArrayPool<byte>.Shared.Rent(chunkSize);
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            internal int ReadByte()
            {
                if (_pos < _len) { return _buffer[_pos++]; }
                return FillAndReadByte();
            }

            private int FillAndReadByte()
            {
                _len = _source.Read(_buffer, 0, _buffer.Length);
                _pos = 0;
                if (_len <= 0) { return -1; }
                return _buffer[_pos++];
            }

            internal byte ReadByteRequired()
            {
                int value = ReadByte();
                if (value < 0) { throw new EndOfStreamException("Unexpected end of compressed 7z input stream."); }
                return (byte)value;
            }

            internal uint ReadUInt32BigEndianRequired()
            {
                if (_len - _pos >= 4)
                {
                    uint v = BinaryPrimitives.ReadUInt32BigEndian(_buffer.AsSpan(_pos, 4));
                    _pos += 4;
                    return v;
                }
                uint b0 = ReadByteRequired();
                uint b1 = ReadByteRequired();
                uint b2 = ReadByteRequired();
                uint b3 = ReadByteRequired();
                return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
            }

            internal int ReadInto(byte[] destination, int offset, int count)
            {
                int total = 0;
                while (total < count)
                {
                    int avail = _len - _pos;
                    if (avail > 0)
                    {
                        int n = Math.Min(count - total, avail);
                        Buffer.BlockCopy(_buffer, _pos, destination, offset + total, n);
                        _pos += n;
                        total += n;
                    }
                    else
                    {
                        _len = _source.Read(_buffer, 0, _buffer.Length);
                        _pos = 0;
                        if (_len <= 0) { break; }
                    }
                }
                return total;
            }

            public void Dispose()
            {
                if (!_disposed)
                {
                    _disposed = true;
                    if (_buffer != null)
                    {
                        ArrayPool<byte>.Shared.Return(_buffer);
                        _buffer = null;
                    }
                }
            }
        }

        /// <summary>
        /// Core LZMA sliding-window and range-decoder engine shared by LZMA and LZMA2 streams.
        /// Uses ArrayPool for buffers up to 1 MiB and exact-size allocations for larger dictionaries
        /// so post-GC retained heap never grows on large solid blocks.
        /// </summary>
        private sealed class LzmaCore : IDisposable
        {
            private const int NumStates = 12;
            private const int NumPosStatesMax = 16;
            private const int NumLenToPosStates = 4;
            private const int MatchMinLen = 2;
            private const int ProbInit = 1024;
            private const int NumMoveBits = 5;
            private const uint TopValue = 0x01000000u;

            // Output sliding window
            private byte[] _window;
            private readonly bool _windowPooled;
            private readonly int _windowSize;
            private readonly uint _dictSize;
            private int _winPos;
            private int _winReadPos;
            private int _winUnread;
            private long _totalWritten;

            // Range decoder state
            private uint _range;
            private uint _code;
            private ByteChunkReader _input;
            private byte[] _chunkBuf;
            private int _chunkPos;
            private int _chunkEnd;
            private bool _chunkDirect;

            // LZMA model state
            private int _lc;
            private int _lp;
            private int _lpMask;
            private int _pbMask;
            private uint _state;
            private uint _rep0;
            private uint _rep1;
            private uint _rep2;
            private uint _rep3;

            private ushort[] _probs; // pooled fixed-size probabilities
            private ushort[] _litProbs;
            private int _litProbsLength;

            // Pending match copy that spanned a caller Read() boundary
            private int _pendingCopyLen;
            private uint _pendingCopyDist;
            private bool _disposed;

            // Offsets within _probs
            private const int OffIsMatch = 0;                                   // 12 * 16 = 192
            private const int OffIsRep = OffIsMatch + 192;                      // 12
            private const int OffIsRepG0 = OffIsRep + 12;                       // 12
            private const int OffIsRepG1 = OffIsRepG0 + 12;                     // 12
            private const int OffIsRepG2 = OffIsRepG1 + 12;                     // 12
            private const int OffIsRep0Long = OffIsRepG2 + 12;                  // 192
            private const int OffPosSlot = OffIsRep0Long + 192;                 // 4 * 64 = 256
            private const int OffSpecPos = OffPosSlot + 256;                    // 114
            private const int OffAlign = OffSpecPos + 114;                      // 16
            private const int OffLenChoice = OffAlign + 16;                     // 2
            private const int OffLenLow = OffLenChoice + 2;                     // 16 * 8 = 128
            private const int OffLenMid = OffLenLow + 128;                      // 16 * 8 = 128
            private const int OffLenHigh = OffLenMid + 128;                     // 256
            private const int OffRepLenChoice = OffLenHigh + 256;               // 2
            private const int OffRepLenLow = OffRepLenChoice + 2;               // 16 * 8 = 128
            private const int OffRepLenMid = OffRepLenLow + 128;                // 16 * 8 = 128
            private const int OffRepLenHigh = OffRepLenMid + 128;               // 256
            private const int TotalFixedProbs = OffRepLenHigh + 256;            // 1846

            internal LzmaCore(uint dictSize, long maxOutputNeeded)
            {
                if (dictSize < 4096u) { dictSize = 4096u; }
                _dictSize = dictSize;
                long effective = dictSize;
                if (maxOutputNeeded > 0 && maxOutputNeeded < effective)
                {
                    effective = Math.Max(4096L, maxOutputNeeded);
                }
                _windowSize = checked((int)effective);
                if (_windowSize <= PooledDictionaryLimit)
                {
                    _window = ArrayPool<byte>.Shared.Rent(_windowSize);
                    _windowPooled = true;
                }
                else
                {
                    _window = new byte[_windowSize];
                    _windowPooled = false;
                }
                _probs = ArrayPool<ushort>.Shared.Rent(TotalFixedProbs);
            }

            internal int AvailableOutput => _winUnread;
            internal int FreeWindowSpace => _windowSize - _winUnread;

            internal void SetProperties(byte prop)
            {
                if (prop >= 225) { throw new InvalidDataException("Invalid LZMA properties byte."); }
                int lc = prop % 9;
                int rem = prop / 9;
                int lp = rem % 5;
                int pb = rem / 5;
                _lc = lc;
                _lp = lp;
                _lpMask = (1 << lp) - 1;
                _pbMask = (1 << pb) - 1;

                int neededLit = 0x300 << (lc + lp);
                if (_litProbs == null || _litProbs.Length < neededLit)
                {
                    if (_litProbs != null) { ArrayPool<ushort>.Shared.Return(_litProbs); }
                    _litProbs = ArrayPool<ushort>.Shared.Rent(neededLit);
                }
                _litProbsLength = neededLit;
            }

            internal void ResetDictionary()
            {
                _winPos = 0;
                _winReadPos = 0;
                _winUnread = 0;
                _totalWritten = 0;
                _pendingCopyLen = 0;
            }

            internal void ResetState()
            {
                _state = 0;
                _rep0 = 0;
                _rep1 = 0;
                _rep2 = 0;
                _rep3 = 0;
                _probs.AsSpan(0, TotalFixedProbs).Fill(ProbInit);
                if (_litProbs != null && _litProbsLength > 0)
                {
                    _litProbs.AsSpan(0, _litProbsLength).Fill(ProbInit);
                }
            }

            internal void InitRangeDecoder(ByteChunkReader input, int chunkPackSize, bool bounded)
            {
                _input = input;
                if (bounded)
                {
                    if (_chunkBuf == null) { _chunkBuf = ArrayPool<byte>.Shared.Rent(IoBufferSize + 16); }
                    if (chunkPackSize < 5 || chunkPackSize > IoBufferSize)
                    {
                        throw new InvalidDataException("Invalid LZMA2 compressed chunk size.");
                    }
                    int read = input.ReadInto(_chunkBuf, 0, chunkPackSize);
                    if (read != chunkPackSize)
                    {
                        throw new EndOfStreamException("Unexpected end of LZMA2 compressed chunk.");
                    }
                    // Zero-pad 16 guard bytes so a single symbol iteration cannot index past the buffer
                    // before the per-symbol overrun check throws InvalidDataException.
                    for (int i = 0; i < 16; i++) { _chunkBuf[chunkPackSize + i] = 0; }
                    if (_chunkBuf[0] != 0)
                    {
                        throw new InvalidDataException("Invalid LZMA range coder leading byte.");
                    }
                    _code = BinaryPrimitives.ReadUInt32BigEndian(_chunkBuf.AsSpan(1, 4));
                    _range = 0xFFFFFFFFu;
                    _chunkPos = 5;
                    _chunkEnd = chunkPackSize;
                    _chunkDirect = true;
                }
                else
                {
                    _chunkDirect = false;
                    byte lead = ReadRangeByteSlow();
                    if (lead != 0)
                    {
                        throw new InvalidDataException("Invalid LZMA range coder leading byte.");
                    }
                    uint c0 = ReadRangeByteSlow();
                    uint c1 = ReadRangeByteSlow();
                    uint c2 = ReadRangeByteSlow();
                    uint c3 = ReadRangeByteSlow();
                    _code = (c0 << 24) | (c1 << 16) | (c2 << 8) | c3;
                    _range = 0xFFFFFFFFu;
                }
            }

            internal void WriteUncompressed(ByteChunkReader input, int count)
            {
                int remaining = count;
                while (remaining > 0)
                {
                    int space = _windowSize - _winPos;
                    int toRead = Math.Min(remaining, space);
                    int read = input.ReadInto(_window, _winPos, toRead);
                    if (read <= 0) { throw new EndOfStreamException("Unexpected end of LZMA2 uncompressed chunk."); }
                    _winPos += read;
                    if (_winPos == _windowSize) { _winPos = 0; }
                    _winUnread += read;
                    _totalWritten += read;
                    remaining -= read;
                }
            }

            internal int DrainWindow(byte[] destination, int offset, int count)
            {
                int total = 0;
                while (total < count && _winUnread > 0)
                {
                    int contiguous = _windowSize - _winReadPos;
                    int n = Math.Min(count - total, Math.Min(_winUnread, contiguous));
                    Buffer.BlockCopy(_window, _winReadPos, destination, offset + total, n);
                    _winReadPos += n;
                    if (_winReadPos == _windowSize) { _winReadPos = 0; }
                    _winUnread -= n;
                    total += n;
                }
                return total;
            }

            /// <summary>
            /// Decode up to maxBytes into the sliding window, ensuring we do not overwrite unread window bytes.
            /// Returns the number of decoded bytes produced (may stop early on EOS marker).
            /// </summary>
            internal int DecodeUpTo(int maxBytes, out bool hitEndOfStreamMarker)
            {
                hitEndOfStreamMarker = false;
                if (maxBytes <= 0) { return 0; }

                if (_chunkDirect)
                {
                    return DecodeUpToDirect(maxBytes, out hitEndOfStreamMarker);
                }

                int produced = 0;
                ushort[] probs = _probs;
                ushort[] litProbs = _litProbs;
                byte[] window = _window;
                int windowSize = _windowSize;

                // Flush any pending match copy from previous chunk first.
                if (_pendingCopyLen > 0)
                {
                    int step = Math.Min(_pendingCopyLen, maxBytes);
                    CopyMatch(window, windowSize, _pendingCopyDist, step);
                    _pendingCopyLen -= step;
                    produced += step;
                    _winUnread += step;
                    if (produced >= maxBytes) { return produced; }
                }

                while (produced < maxBytes)
                {
                    int posState = (int)_totalWritten & _pbMask;
                    if (DecodeBit(probs, OffIsMatch + ((int)_state << 4) + posState) == 0)
                    {
                        byte prevByte = _totalWritten == 0 ? (byte)0 : window[_winPos == 0 ? windowSize - 1 : _winPos - 1];
                        int litIndex = (((int)_totalWritten & _lpMask) << _lc) + (prevByte >> (8 - _lc));
                        int subBase = litIndex * 0x300;
                        uint symbol = 1;
                        if (_state >= 7)
                        {
                            byte matchByte = GetHistoryByte(window, windowSize, _rep0);
                            do
                            {
                                uint matchBit = (uint)((matchByte >> 7) & 1);
                                matchByte <<= 1;
                                uint bit = DecodeBit(litProbs, subBase + (int)(((1u + matchBit) << 8) + symbol));
                                symbol = (symbol << 1) | bit;
                                if (matchBit != bit)
                                {
                                    while (symbol < 0x100u)
                                    {
                                        symbol = (symbol << 1) | DecodeBit(litProbs, subBase + (int)symbol);
                                    }
                                    break;
                                }
                            }
                            while (symbol < 0x100u);
                        }
                        else
                        {
                            do
                            {
                                symbol = (symbol << 1) | DecodeBit(litProbs, subBase + (int)symbol);
                            }
                            while (symbol < 0x100u);
                        }

                        window[_winPos++] = (byte)symbol;
                        if (_winPos == windowSize) { _winPos = 0; }
                        _winUnread++;
                        _totalWritten++;
                        produced++;
                        _state = _state < 4u ? 0u : (_state < 10u ? _state - 3u : _state - 6u);
                    }
                    else
                    {
                        uint len;
                        if (DecodeBit(probs, OffIsRep + (int)_state) != 0)
                        {
                            if (DecodeBit(probs, OffIsRepG0 + (int)_state) == 0)
                            {
                                if (DecodeBit(probs, OffIsRep0Long + ((int)_state << 4) + posState) == 0)
                                {
                                    _state = _state < 7u ? 9u : 11u;
                                    if (_rep0 >= (ulong)_totalWritten || _rep0 >= _dictSize || _rep0 >= (uint)windowSize)
                                    {
                                        throw new InvalidDataException("LZMA short-rep distance exceeds history.");
                                    }
                                    byte b = GetHistoryByte(window, windowSize, _rep0);
                                    window[_winPos++] = b;
                                    if (_winPos == windowSize) { _winPos = 0; }
                                    _winUnread++;
                                    _totalWritten++;
                                    produced++;
                                    continue;
                                }
                            }
                            else
                            {
                                uint dist;
                                if (DecodeBit(probs, OffIsRepG1 + (int)_state) == 0)
                                {
                                    dist = _rep1;
                                }
                                else
                                {
                                    if (DecodeBit(probs, OffIsRepG2 + (int)_state) == 0)
                                    {
                                        dist = _rep2;
                                    }
                                    else
                                    {
                                        dist = _rep3;
                                        _rep3 = _rep2;
                                    }
                                    _rep2 = _rep1;
                                }
                                _rep1 = _rep0;
                                _rep0 = dist;
                            }
                            len = MatchMinLen + DecodeLength(probs, OffRepLenChoice, OffRepLenLow, OffRepLenMid, OffRepLenHigh, posState);
                            _state = _state < 7u ? 8u : 11u;
                        }
                        else
                        {
                            _rep3 = _rep2;
                            _rep2 = _rep1;
                            _rep1 = _rep0;
                            len = MatchMinLen + DecodeLength(probs, OffLenChoice, OffLenLow, OffLenMid, OffLenHigh, posState);
                            _state = _state < 7u ? 7u : 10u;

                            int lenToPosState = (int)(len - MatchMinLen);
                            if (lenToPosState >= NumLenToPosStates) { lenToPosState = NumLenToPosStates - 1; }
                            uint posSlot = DecodeBitTree(probs, OffPosSlot + (lenToPosState << 6), 6);
                            if (posSlot >= 4u)
                            {
                                int numDirectBits = (int)((posSlot >> 1) - 1);
                                uint dist = (2u | (posSlot & 1u)) << numDirectBits;
                                if (posSlot < 14u)
                                {
                                    dist += DecodeReverseBitTree(probs, OffSpecPos + (int)(dist - posSlot - 1u), numDirectBits);
                                }
                                else
                                {
                                    dist += DecodeDirectBits(numDirectBits - 4) << 4;
                                    dist += DecodeReverseBitTree(probs, OffAlign, 4);
                                }
                                if (dist == 0xFFFFFFFFu)
                                {
                                    hitEndOfStreamMarker = true;
                                    break;
                                }
                                _rep0 = dist;
                            }
                            else
                            {
                                _rep0 = posSlot;
                            }
                        }

                        if (_rep0 >= (ulong)_totalWritten || _rep0 >= _dictSize || _rep0 >= (uint)windowSize)
                        {
                            throw new InvalidDataException("LZMA match distance exceeds history.");
                        }

                        int availOut = maxBytes - produced;
                        int copyNow = (int)Math.Min((long)len, availOut);
                        CopyMatch(window, windowSize, _rep0, copyNow);
                        _winUnread += copyNow;
                        produced += copyNow;
                        if (copyNow < (int)len)
                        {
                            _pendingCopyLen = (int)len - copyNow;
                            _pendingCopyDist = _rep0;
                            break;
                        }
                    }
                }

                return produced;
            }

            private int DecodeUpToDirect(int maxBytes, out bool hitEndOfStreamMarker)
            {
                hitEndOfStreamMarker = false;
                int produced = 0;
                ushort[] probs = _probs;
                ushort[] litProbs = _litProbs;
                byte[] window = _window;
                int windowSize = _windowSize;
                byte[] inBuf = _chunkBuf;
                int inPos = _chunkPos;
                int inEnd = _chunkEnd;
                uint range = _range;
                uint code = _code;
                int winPos = _winPos;
                long totalWritten = _totalWritten;
                uint state = _state;
                uint rep0 = _rep0;
                uint rep1 = _rep1;
                uint rep2 = _rep2;
                uint rep3 = _rep3;
                int lc = _lc;
                int lcShift = 8 - lc;
                int lpMask = _lpMask;
                int pbMask = _pbMask;
                uint dictSize = _dictSize;

                if (_pendingCopyLen > 0)
                {
                    int step = Math.Min(_pendingCopyLen, maxBytes);
                    CopyMatchDirect(window, windowSize, ref winPos, _pendingCopyDist, step);
                    totalWritten += step;
                    _pendingCopyLen -= step;
                    produced += step;
                    _winUnread += step;
                    if (produced >= maxBytes)
                    {
                        _winPos = winPos;
                        _totalWritten = totalWritten;
                        return produced;
                    }
                }

                while (produced < maxBytes)
                {
                    if (inPos > inEnd)
                    {
                        throw new InvalidDataException("LZMA2 chunk range decoder overran its packed size.");
                    }
                    int posState = (int)totalWritten & pbMask;
                    int isMatchIdx = OffIsMatch + ((int)state << 4) + posState;
                    ushort prob = probs[isMatchIdx];
                    uint bound = (range >> 11) * prob;
                    if (code < bound)
                    {
                        range = bound;
                        probs[isMatchIdx] = (ushort)(prob + ((2048 - prob) >> NumMoveBits));
                        if (range < TopValue) { range <<= 8; code = (code << 8) | inBuf[inPos++]; }

                        byte prevByte = totalWritten == 0 ? (byte)0 : window[winPos == 0 ? windowSize - 1 : winPos - 1];
                        int litIndex = (((int)totalWritten & lpMask) << lc) + (prevByte >> lcShift);
                        int subBase = litIndex * 0x300;
                        uint symbol = 1;
                        if (state >= 7u)
                        {
                            int mIdx = winPos - (int)rep0 - 1;
                            if (mIdx < 0) { mIdx += windowSize; }
                            byte matchByte = window[mIdx];
                            do
                            {
                                uint matchBit = (uint)((matchByte >> 7) & 1);
                                matchByte <<= 1;
                                int lpIdx = subBase + (int)(((1u + matchBit) << 8) + symbol);
                                ushort lp = litProbs[lpIdx];
                                uint lBound = (range >> 11) * lp;
                                uint bit;
                                if (code < lBound)
                                {
                                    range = lBound;
                                    litProbs[lpIdx] = (ushort)(lp + ((2048 - lp) >> NumMoveBits));
                                    bit = 0u;
                                }
                                else
                                {
                                    range -= lBound;
                                    code -= lBound;
                                    litProbs[lpIdx] = (ushort)(lp - (lp >> NumMoveBits));
                                    bit = 1u;
                                }
                                if (range < TopValue) { range <<= 8; code = (code << 8) | inBuf[inPos++]; }
                                symbol = (symbol << 1) | bit;
                                if (matchBit != bit)
                                {
                                    while (symbol < 0x100u)
                                    {
                                        int lp2 = subBase + (int)symbol;
                                        ushort p2 = litProbs[lp2];
                                        uint b2 = (range >> 11) * p2;
                                        if (code < b2)
                                        {
                                            range = b2;
                                            litProbs[lp2] = (ushort)(p2 + ((2048 - p2) >> NumMoveBits));
                                            symbol <<= 1;
                                        }
                                        else
                                        {
                                            range -= b2;
                                            code -= b2;
                                            litProbs[lp2] = (ushort)(p2 - (p2 >> NumMoveBits));
                                            symbol = (symbol << 1) | 1u;
                                        }
                                        if (range < TopValue) { range <<= 8; code = (code << 8) | inBuf[inPos++]; }
                                    }
                                    break;
                                }
                            }
                            while (symbol < 0x100u);
                        }
                        else
                        {
                            do
                            {
                                int lpIdx = subBase + (int)symbol;
                                ushort lp = litProbs[lpIdx];
                                uint lBound = (range >> 11) * lp;
                                if (code < lBound)
                                {
                                    range = lBound;
                                    litProbs[lpIdx] = (ushort)(lp + ((2048 - lp) >> NumMoveBits));
                                    symbol <<= 1;
                                }
                                else
                                {
                                    range -= lBound;
                                    code -= lBound;
                                    litProbs[lpIdx] = (ushort)(lp - (lp >> NumMoveBits));
                                    symbol = (symbol << 1) | 1u;
                                }
                                if (range < TopValue) { range <<= 8; code = (code << 8) | inBuf[inPos++]; }
                            }
                            while (symbol < 0x100u);
                        }

                        window[winPos++] = (byte)symbol;
                        if (winPos == windowSize) { winPos = 0; }
                        _winUnread++;
                        totalWritten++;
                        produced++;
                        state = state < 4u ? 0u : (state < 10u ? state - 3u : state - 6u);
                    }
                    else
                    {
                        range -= bound;
                        code -= bound;
                        probs[isMatchIdx] = (ushort)(prob - (prob >> NumMoveBits));
                        if (range < TopValue) { range <<= 8; code = (code << 8) | inBuf[inPos++]; }

                        uint len;
                        if (DecodeBitDirect(probs, OffIsRep + (int)state, inBuf, ref inPos, ref range, ref code) != 0)
                        {
                            if (DecodeBitDirect(probs, OffIsRepG0 + (int)state, inBuf, ref inPos, ref range, ref code) == 0)
                            {
                                if (DecodeBitDirect(probs, OffIsRep0Long + ((int)state << 4) + posState, inBuf, ref inPos, ref range, ref code) == 0)
                                {
                                    state = state < 7u ? 9u : 11u;
                                    if (rep0 >= (ulong)totalWritten || rep0 >= dictSize || rep0 >= (uint)windowSize)
                                    {
                                        throw new InvalidDataException("LZMA short-rep distance exceeds history.");
                                    }
                                    int sIdx = winPos - (int)rep0 - 1;
                                    if (sIdx < 0) { sIdx += windowSize; }
                                    window[winPos++] = window[sIdx];
                                    if (winPos == windowSize) { winPos = 0; }
                                    _winUnread++;
                                    totalWritten++;
                                    produced++;
                                    continue;
                                }
                            }
                            else
                            {
                                uint dist;
                                if (DecodeBitDirect(probs, OffIsRepG1 + (int)state, inBuf, ref inPos, ref range, ref code) == 0)
                                {
                                    dist = rep1;
                                }
                                else
                                {
                                    if (DecodeBitDirect(probs, OffIsRepG2 + (int)state, inBuf, ref inPos, ref range, ref code) == 0)
                                    {
                                        dist = rep2;
                                    }
                                    else
                                    {
                                        dist = rep3;
                                        rep3 = rep2;
                                    }
                                    rep2 = rep1;
                                }
                                rep1 = rep0;
                                rep0 = dist;
                            }
                            len = MatchMinLen + DecodeLengthDirect(probs, OffRepLenChoice, OffRepLenLow, OffRepLenMid, OffRepLenHigh, posState, inBuf, ref inPos, ref range, ref code);
                            state = state < 7u ? 8u : 11u;
                        }
                        else
                        {
                            rep3 = rep2;
                            rep2 = rep1;
                            rep1 = rep0;
                            len = MatchMinLen + DecodeLengthDirect(probs, OffLenChoice, OffLenLow, OffLenMid, OffLenHigh, posState, inBuf, ref inPos, ref range, ref code);
                            state = state < 7u ? 7u : 10u;

                            int lenToPosState = (int)(len - MatchMinLen);
                            if (lenToPosState >= NumLenToPosStates) { lenToPosState = NumLenToPosStates - 1; }
                            uint posSlot = DecodeBitTreeDirect(probs, OffPosSlot + (lenToPosState << 6), 6, inBuf, ref inPos, ref range, ref code);
                            if (posSlot >= 4u)
                            {
                                int numDirectBits = (int)((posSlot >> 1) - 1);
                                uint dist = (2u | (posSlot & 1u)) << numDirectBits;
                                if (posSlot < 14u)
                                {
                                    dist += DecodeReverseBitTreeDirect(probs, OffSpecPos + (int)(dist - posSlot - 1u), numDirectBits, inBuf, ref inPos, ref range, ref code);
                                }
                                else
                                {
                                    int directCount = numDirectBits - 4;
                                    uint directVal = 0;
                                    for (int i = directCount; i > 0; i--)
                                    {
                                        range >>= 1;
                                        uint t = (code - range) >> 31;
                                        code -= range & (t - 1u);
                                        directVal = (directVal << 1) | (1u - t);
                                        if (range < TopValue) { range <<= 8; code = (code << 8) | inBuf[inPos++]; }
                                    }
                                    dist += directVal << 4;
                                    dist += DecodeReverseBitTreeDirect(probs, OffAlign, 4, inBuf, ref inPos, ref range, ref code);
                                }
                                if (dist == 0xFFFFFFFFu)
                                {
                                    hitEndOfStreamMarker = true;
                                    break;
                                }
                                rep0 = dist;
                            }
                            else
                            {
                                rep0 = posSlot;
                            }
                        }

                        if (rep0 >= (ulong)totalWritten || rep0 >= dictSize || rep0 >= (uint)windowSize)
                        {
                            throw new InvalidDataException("LZMA match distance exceeds history.");
                        }

                        int availOut = maxBytes - produced;
                        int copyNow = (int)Math.Min((long)len, availOut);
                        CopyMatchDirect(window, windowSize, ref winPos, rep0, copyNow);
                        totalWritten += copyNow;
                        _winUnread += copyNow;
                        produced += copyNow;
                        if (copyNow < (int)len)
                        {
                            _pendingCopyLen = (int)len - copyNow;
                            _pendingCopyDist = rep0;
                            break;
                        }
                    }
                }

                if (inPos > inEnd)
                {
                    throw new InvalidDataException("LZMA2 chunk range decoder overran its packed size.");
                }
                _chunkPos = inPos;
                _range = range;
                _code = code;
                _winPos = winPos;
                _totalWritten = totalWritten;
                _state = state;
                _rep0 = rep0;
                _rep1 = rep1;
                _rep2 = rep2;
                _rep3 = rep3;
                return produced;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private static void CopyMatchDirect(byte[] window, int windowSize, ref int winPos, uint dist, int len)
            {
                int src = winPos - (int)dist - 1;
                if (src < 0) { src += windowSize; }
                int dst = winPos;
                if (len <= (int)dist + 1 && src + len <= windowSize && dst + len <= windowSize)
                {
                    Buffer.BlockCopy(window, src, window, dst, len);
                    dst += len;
                    if (dst == windowSize) { dst = 0; }
                    winPos = dst;
                    return;
                }
                for (int i = 0; i < len; i++)
                {
                    window[dst++] = window[src++];
                    if (src == windowSize) { src = 0; }
                    if (dst == windowSize) { dst = 0; }
                }
                winPos = dst;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private static uint DecodeBitDirect(ushort[] probs, int index, byte[] inBuf, ref int inPos, ref uint range, ref uint code)
            {
                ushort prob = probs[index];
                uint bound = (range >> 11) * prob;
                if (code < bound)
                {
                    range = bound;
                    probs[index] = (ushort)(prob + ((2048 - prob) >> NumMoveBits));
                    if (range < TopValue) { range <<= 8; code = (code << 8) | inBuf[inPos++]; }
                    return 0u;
                }
                range -= bound;
                code -= bound;
                probs[index] = (ushort)(prob - (prob >> NumMoveBits));
                if (range < TopValue) { range <<= 8; code = (code << 8) | inBuf[inPos++]; }
                return 1u;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private static uint DecodeBitTreeDirect(ushort[] probs, int baseOffset, int numBits, byte[] inBuf, ref int inPos, ref uint range, ref uint code)
            {
                uint m = 1;
                for (int i = 0; i < numBits; i++)
                {
                    m = (m << 1) | DecodeBitDirect(probs, baseOffset + (int)m, inBuf, ref inPos, ref range, ref code);
                }
                return m - (1u << numBits);
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private static uint DecodeReverseBitTreeDirect(ushort[] probs, int baseOffset, int numBits, byte[] inBuf, ref int inPos, ref uint range, ref uint code)
            {
                uint m = 1;
                uint symbol = 0;
                for (int i = 0; i < numBits; i++)
                {
                    uint bit = DecodeBitDirect(probs, baseOffset + (int)m, inBuf, ref inPos, ref range, ref code);
                    m = (m << 1) | bit;
                    symbol |= bit << i;
                }
                return symbol;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private static uint DecodeLengthDirect(ushort[] probs, int choiceOff, int lowOff, int midOff, int highOff, int posState, byte[] inBuf, ref int inPos, ref uint range, ref uint code)
            {
                if (DecodeBitDirect(probs, choiceOff, inBuf, ref inPos, ref range, ref code) == 0)
                {
                    return DecodeBitTreeDirect(probs, lowOff + (posState << 3), 3, inBuf, ref inPos, ref range, ref code);
                }
                if (DecodeBitDirect(probs, choiceOff + 1, inBuf, ref inPos, ref range, ref code) == 0)
                {
                    return 8u + DecodeBitTreeDirect(probs, midOff + (posState << 3), 3, inBuf, ref inPos, ref range, ref code);
                }
                return 16u + DecodeBitTreeDirect(probs, highOff, 8, inBuf, ref inPos, ref range, ref code);
            }

            internal void ConsumeRemainingChunkInput()
            {
                _chunkDirect = false;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private byte GetHistoryByte(byte[] window, int windowSize, uint dist)
            {
                int idx = _winPos - (int)dist - 1;
                if (idx < 0) { idx += windowSize; }
                return window[idx];
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private void CopyMatch(byte[] window, int windowSize, uint dist, int len)
            {
                int src = _winPos - (int)dist - 1;
                if (src < 0) { src += windowSize; }
                int dst = _winPos;
                for (int i = 0; i < len; i++)
                {
                    window[dst++] = window[src++];
                    if (src == windowSize) { src = 0; }
                    if (dst == windowSize) { dst = 0; }
                }
                _winPos = dst;
                _totalWritten += len;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private byte ReadRangeByteSlow()
            {
                int b = _input.ReadByte();
                return b < 0 ? (byte)0 : (byte)b;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private byte ReadRangeByte()
            {
                return ReadRangeByteSlow();
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private uint DecodeBit(ushort[] probs, int index)
            {
                ushort prob = probs[index];
                uint bound = (_range >> 11) * prob;
                if (_code < bound)
                {
                    _range = bound;
                    probs[index] = (ushort)(prob + ((2048 - prob) >> NumMoveBits));
                    if (_range < TopValue)
                    {
                        _range <<= 8;
                        _code = (_code << 8) | ReadRangeByte();
                    }
                    return 0u;
                }
                _range -= bound;
                _code -= bound;
                probs[index] = (ushort)(prob - (prob >> NumMoveBits));
                if (_range < TopValue)
                {
                    _range <<= 8;
                    _code = (_code << 8) | ReadRangeByte();
                }
                return 1u;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private uint DecodeDirectBits(int numBits)
            {
                uint result = 0;
                for (int i = numBits; i > 0; i--)
                {
                    _range >>= 1;
                    uint t = (_code - _range) >> 31;
                    _code -= _range & (t - 1u);
                    result = (result << 1) | (1u - t);
                    if (_range < TopValue)
                    {
                        _range <<= 8;
                        _code = (_code << 8) | ReadRangeByte();
                    }
                }
                return result;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private uint DecodeBitTree(ushort[] probs, int baseOffset, int numBits)
            {
                uint m = 1;
                for (int i = 0; i < numBits; i++)
                {
                    m = (m << 1) | DecodeBit(probs, baseOffset + (int)m);
                }
                return m - (1u << numBits);
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private uint DecodeReverseBitTree(ushort[] probs, int baseOffset, int numBits)
            {
                uint m = 1;
                uint symbol = 0;
                for (int i = 0; i < numBits; i++)
                {
                    uint bit = DecodeBit(probs, baseOffset + (int)m);
                    m = (m << 1) | bit;
                    symbol |= bit << i;
                }
                return symbol;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private uint DecodeLength(ushort[] probs, int choiceOff, int lowOff, int midOff, int highOff, int posState)
            {
                if (DecodeBit(probs, choiceOff) == 0)
                {
                    return DecodeBitTree(probs, lowOff + (posState << 3), 3);
                }
                if (DecodeBit(probs, choiceOff + 1) == 0)
                {
                    return 8u + DecodeBitTree(probs, midOff + (posState << 3), 3);
                }
                return 16u + DecodeBitTree(probs, highOff, 8);
            }

            public void Dispose()
            {
                if (!_disposed)
                {
                    _disposed = true;
                    if (_window != null)
                    {
                        if (_windowPooled) { ArrayPool<byte>.Shared.Return(_window); }
                        _window = null;
                    }
                    if (_probs != null)
                    {
                        ArrayPool<ushort>.Shared.Return(_probs);
                        _probs = null;
                    }
                    if (_litProbs != null)
                    {
                        ArrayPool<ushort>.Shared.Return(_litProbs);
                        _litProbs = null;
                    }
                    if (_chunkBuf != null)
                    {
                        ArrayPool<byte>.Shared.Return(_chunkBuf);
                        _chunkBuf = null;
                    }
                }
            }
        }

        private sealed class FastLzmaStream : Stream
        {
            private readonly Stream _sourceStream;
            private readonly ByteChunkReader _reader;
            private readonly LzmaCore _core;
            private readonly long _unpackSize;
            private long _position;
            private bool _initialized;
            private bool _finished;
            private bool _disposed;

            internal FastLzmaStream(Stream sourceStream, byte[] properties, long unpackSize, long maxOutputNeeded)
            {
                _sourceStream = sourceStream;
                _reader = new ByteChunkReader(sourceStream);
                uint dictSize = BinaryPrimitives.ReadUInt32LittleEndian(properties.AsSpan(1, 4));
                _core = new LzmaCore(dictSize, maxOutputNeeded);
                _core.SetProperties(properties[0]);
                _core.ResetDictionary();
                _core.ResetState();
                _unpackSize = maxOutputNeeded >= 0 && maxOutputNeeded < unpackSize ? maxOutputNeeded : unpackSize;
            }

            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => _unpackSize;
            public override long Position { get => _position; set => throw new NotSupportedException(); }

            public override int Read(byte[] buffer, int offset, int count)
            {
                if (count <= 0 || _finished || _position >= _unpackSize) { return 0; }
                if (!_initialized)
                {
                    _core.InitRangeDecoder(_reader, 0, false);
                    _initialized = true;
                }
                int total = 0;
                while (total < count && !_finished && _position < _unpackSize)
                {
                    int drained = _core.DrainWindow(buffer, offset + total, count - total);
                    if (drained > 0)
                    {
                        total += drained;
                        _position += drained;
                        continue;
                    }

                    long remaining = _unpackSize - _position;
                    int step = (int)Math.Min(Math.Min((long)(count - total), remaining), Math.Min(IoBufferSize, _core.FreeWindowSpace));
                    int produced = _core.DecodeUpTo(step, out bool hitEos);
                    if (produced > 0)
                    {
                        int copied = _core.DrainWindow(buffer, offset + total, produced);
                        total += copied;
                        _position += copied;
                    }
                    if (hitEos || produced == 0)
                    {
                        _finished = true;
                    }
                }
                return total;
            }

            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

            protected override void Dispose(bool disposing)
            {
                if (!_disposed)
                {
                    _disposed = true;
                    _core.Dispose();
                    _reader.Dispose();
                    _sourceStream.Dispose();
                }
                base.Dispose(disposing);
            }
        }

        private sealed class FastLzma2Stream : Stream
        {
            private readonly Stream _sourceStream;
            private readonly ByteChunkReader _reader;
            private readonly LzmaCore _core;
            private readonly long _unpackSize;
            private long _position;
            private int _chunkUnpackRemaining;
            private bool _chunkIsUncompressed;
            private bool _needDictReset = true;
            private bool _needStateReset = true;
            private bool _needProps = true;
            private bool _finished;
            private bool _disposed;

            internal FastLzma2Stream(Stream sourceStream, byte propByte, long unpackSize, long maxOutputNeeded)
            {
                _sourceStream = sourceStream;
                _reader = new ByteChunkReader(sourceStream);
                uint dictSize = (uint)(2 | (propByte & 1)) << (propByte / 2 + 11);
                _core = new LzmaCore(dictSize, maxOutputNeeded);
                _unpackSize = maxOutputNeeded >= 0 && maxOutputNeeded < unpackSize ? maxOutputNeeded : unpackSize;
            }

            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => _unpackSize;
            public override long Position { get => _position; set => throw new NotSupportedException(); }

            public override int Read(byte[] buffer, int offset, int count)
            {
                if (count <= 0 || _finished || _position >= _unpackSize) { return 0; }
                int total = 0;
                while (total < count && !_finished && _position < _unpackSize)
                {
                    int drained = _core.DrainWindow(buffer, offset + total, count - total);
                    if (drained > 0)
                    {
                        total += drained;
                        _position += drained;
                        continue;
                    }

                    if (_chunkUnpackRemaining == 0)
                    {
                        if (!BeginNextChunk())
                        {
                            _finished = true;
                            break;
                        }
                    }

                    long fileRemaining = _unpackSize - _position;
                    int step = (int)Math.Min(
                        Math.Min((long)(count - total), fileRemaining),
                        Math.Min(_chunkUnpackRemaining, Math.Min(IoBufferSize, _core.FreeWindowSpace)));
                    if (_chunkIsUncompressed)
                    {
                        _core.WriteUncompressed(_reader, step);
                        _chunkUnpackRemaining -= step;
                        int copied = _core.DrainWindow(buffer, offset + total, step);
                        total += copied;
                        _position += copied;
                    }
                    else
                    {
                        int produced = _core.DecodeUpTo(step, out bool hitEos);
                        _chunkUnpackRemaining -= produced;
                        if (produced > 0)
                        {
                            int copied = _core.DrainWindow(buffer, offset + total, produced);
                            total += copied;
                            _position += copied;
                        }
                        if (_chunkUnpackRemaining == 0 || hitEos)
                        {
                            _core.ConsumeRemainingChunkInput();
                            _chunkUnpackRemaining = 0;
                        }
                    }
                }
                return total;
            }

            private bool BeginNextChunk()
            {
                int ctrlByte = _reader.ReadByte();
                if (ctrlByte <= 0) { return false; }
                byte ctrl = (byte)ctrlByte;

                if (ctrl == 0x01 || ctrl == 0x02)
                {
                    if (ctrl == 0x01)
                    {
                        _core.ResetDictionary();
                        _needDictReset = false;
                    }
                    else if (_needDictReset)
                    {
                        throw new InvalidDataException("LZMA2 uncompressed chunk missing initial dictionary reset.");
                    }
                    int hi = _reader.ReadByteRequired();
                    int lo = _reader.ReadByteRequired();
                    _chunkUnpackRemaining = ((hi << 8) | lo) + 1;
                    _chunkIsUncompressed = true;
                    return true;
                }

                if (ctrl < 0x80)
                {
                    throw new InvalidDataException("Invalid LZMA2 chunk control byte 0x" + ctrl.ToString("X2") + ".");
                }

                int mode = (ctrl >> 5) & 3;
                bool resetDict = mode == 3;
                bool resetState = mode >= 1;
                bool resetProps = mode >= 2;

                if (resetDict)
                {
                    _core.ResetDictionary();
                    _needDictReset = false;
                }
                else if (_needDictReset)
                {
                    throw new InvalidDataException("LZMA2 compressed chunk missing initial dictionary reset.");
                }

                int uHi = ctrl & 0x1F;
                int uMid = _reader.ReadByteRequired();
                int uLo = _reader.ReadByteRequired();
                int unpackSize = ((uHi << 16) | (uMid << 8) | uLo) + 1;

                int pHi = _reader.ReadByteRequired();
                int pLo = _reader.ReadByteRequired();
                int packSize = ((pHi << 8) | pLo) + 1;

                if (resetProps)
                {
                    _core.SetProperties(_reader.ReadByteRequired());
                    _needProps = false;
                }
                else if (_needProps)
                {
                    throw new InvalidDataException("LZMA2 compressed chunk missing initial properties.");
                }

                if (resetState)
                {
                    _core.ResetState();
                    _needStateReset = false;
                }
                else if (_needStateReset)
                {
                    throw new InvalidDataException("LZMA2 compressed chunk missing initial state reset.");
                }

                _core.InitRangeDecoder(_reader, packSize, true);
                _chunkUnpackRemaining = unpackSize;
                _chunkIsUncompressed = false;
                return true;
            }

            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

            protected override void Dispose(bool disposing)
            {
                if (!_disposed)
                {
                    _disposed = true;
                    _core.Dispose();
                    _reader.Dispose();
                    _sourceStream.Dispose();
                }
                base.Dispose(disposing);
            }
        }

        /// <summary>
        /// Zero-allocation chunked BCJ2 decoder replacing SharpCompress's per-byte iterator and Stream.ReadByte chain.
        /// </summary>
        private sealed class FastBcj2Stream : Stream
        {
            private const int ProbInit = 1024;
            private const int NumMoveBits = 5;
            private const uint TopValue = 0x01000000u;

            private readonly Stream _mainSource;
            private readonly Stream _callSource;
            private readonly Stream _jumpSource;
            private readonly Stream _rangeSource;
            private readonly ByteChunkReader _main;
            private readonly ByteChunkReader _call;
            private readonly ByteChunkReader _jump;
            private readonly ByteChunkReader _rangeReader;
            private readonly long _unpackSize;

            private ushort[] _probs;
            private uint _range;
            private uint _code;
            private uint _ip;
            private byte _prevByte;
            private long _position;

            // Up to 4 residual bytes from a converted 32-bit target that straddled a caller buffer boundary
            private readonly byte[] _pending = new byte[4];
            private int _pendingPos;
            private int _pendingLen;
            private bool _disposed;

            internal FastBcj2Stream(Stream mainStream, Stream callStream, Stream jumpStream, Stream rangeStream, long unpackSize)
            {
                _mainSource = mainStream;
                _callSource = callStream;
                _jumpSource = jumpStream;
                _rangeSource = rangeStream;
                _main = new ByteChunkReader(mainStream, IoBufferSize);
                _call = new ByteChunkReader(callStream, 16384);
                _jump = new ByteChunkReader(jumpStream, 16384);
                _rangeReader = new ByteChunkReader(rangeStream, 16384);
                _unpackSize = unpackSize;

                _probs = ArrayPool<ushort>.Shared.Rent(258);
                _probs.AsSpan(0, 258).Fill(ProbInit);

                // Initialize BCJ2 range coder (1 ignored leading byte + 4-byte big-endian code).
                _rangeReader.ReadByteRequired();
                _code = _rangeReader.ReadUInt32BigEndianRequired();
                _range = 0xFFFFFFFFu;
            }

            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => _unpackSize;
            public override long Position { get => _position; set => throw new NotSupportedException(); }

            public override int Read(byte[] buffer, int offset, int count)
            {
                if (count <= 0 || _position >= _unpackSize) { return 0; }

                int maxWrite = (int)Math.Min((long)count, _unpackSize - _position);
                int written = 0;

                while (_pendingPos < _pendingLen && written < maxWrite)
                {
                    buffer[offset + written++] = _pending[_pendingPos++];
                }

                ushort[] probs = _probs;
                while (written < maxWrite)
                {
                    int bInt = _main.ReadByte();
                    if (bInt < 0) { break; }
                    byte b = (byte)bInt;

                    buffer[offset + written++] = b;
                    _ip++;

                    int probIdx;
                    if (b == 0xE8) { probIdx = _prevByte; }
                    else if (b == 0xE9) { probIdx = 256; }
                    else if (_prevByte == 0x0F && (b & 0xF0) == 0x80) { probIdx = 257; }
                    else
                    {
                        _prevByte = b;
                        continue;
                    }

                    ushort prob = probs[probIdx];
                    uint bound = (_range >> 11) * prob;
                    if (_code < bound)
                    {
                        _range = bound;
                        probs[probIdx] = (ushort)(prob + ((2048 - prob) >> NumMoveBits));
                        if (_range < TopValue)
                        {
                            _range <<= 8;
                            int rb = _rangeReader.ReadByte();
                            _code = (_code << 8) | (uint)(rb < 0 ? 0 : rb);
                        }
                        _prevByte = b;
                        continue;
                    }

                    _range -= bound;
                    _code -= bound;
                    probs[probIdx] = (ushort)(prob - (prob >> NumMoveBits));
                    if (_range < TopValue)
                    {
                        _range <<= 8;
                        int rb = _rangeReader.ReadByte();
                        _code = (_code << 8) | (uint)(rb < 0 ? 0 : rb);
                    }

                    uint dest = (b == 0xE8 ? _call : _jump).ReadUInt32BigEndianRequired();
                    _ip += 4;
                    uint rel = dest - _ip;
                    byte r0 = (byte)rel;
                    byte r1 = (byte)(rel >> 8);
                    byte r2 = (byte)(rel >> 16);
                    byte r3 = (byte)(rel >> 24);
                    _prevByte = r3;

                    if (written + 4 <= maxWrite)
                    {
                        buffer[offset + written] = r0;
                        buffer[offset + written + 1] = r1;
                        buffer[offset + written + 2] = r2;
                        buffer[offset + written + 3] = r3;
                        written += 4;
                    }
                    else
                    {
                        _pending[0] = r0;
                        _pending[1] = r1;
                        _pending[2] = r2;
                        _pending[3] = r3;
                        _pendingPos = 0;
                        _pendingLen = 4;
                        while (_pendingPos < _pendingLen && written < maxWrite)
                        {
                            buffer[offset + written++] = _pending[_pendingPos++];
                        }
                    }
                }

                _position += written;
                return written;
            }

            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

            protected override void Dispose(bool disposing)
            {
                if (!_disposed)
                {
                    _disposed = true;
                    if (_probs != null)
                    {
                        ArrayPool<ushort>.Shared.Return(_probs);
                        _probs = null;
                    }
                    _main.Dispose();
                    _call.Dispose();
                    _jump.Dispose();
                    _rangeReader.Dispose();
                    _mainSource.Dispose();
                    _callSource.Dispose();
                    _jumpSource.Dispose();
                    _rangeSource.Dispose();
                }
                base.Dispose(disposing);
            }
        }

        /// <summary>Streaming x86 BCJ (Bra86) filter for 7z archives packed with -mf=BCJ.</summary>
        private sealed class FastBcjX86Stream : Stream
        {
            private static readonly bool[] MaskToAllowed = { true, true, true, false, true, false, false, false };
            private static readonly byte[] MaskToBitNumber = { 0, 1, 2, 2, 3, 3, 3, 3 };

            private readonly Stream _source;
            private readonly long _unpackSize;
            private byte[] _buffer;
            private int _bufPos;
            private int _bufLen;
            private int _convertedEnd;
            private uint _ip;
            private uint _prevMask;
            private long _position;
            private bool _eof;
            private bool _disposed;

            internal FastBcjX86Stream(Stream source, long unpackSize, uint startOffset)
            {
                _source = source;
                _unpackSize = unpackSize;
                _ip = startOffset;
                _buffer = ArrayPool<byte>.Shared.Rent(IoBufferSize);
            }

            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => _unpackSize;
            public override long Position { get => _position; set => throw new NotSupportedException(); }

            public override int Read(byte[] buffer, int offset, int count)
            {
                if (count <= 0 || _position >= _unpackSize) { return 0; }
                int maxRead = (int)Math.Min((long)count, _unpackSize - _position);
                int total = 0;
                while (total < maxRead)
                {
                    if (_bufPos < _convertedEnd)
                    {
                        int n = Math.Min(maxRead - total, _convertedEnd - _bufPos);
                        Buffer.BlockCopy(_buffer, _bufPos, buffer, offset + total, n);
                        _bufPos += n;
                        total += n;
                        continue;
                    }

                    if (_eof) { break; }

                    int leftover = _bufLen - _bufPos;
                    if (leftover > 0 && _bufPos > 0)
                    {
                        Buffer.BlockCopy(_buffer, _bufPos, _buffer, 0, leftover);
                    }
                    _bufPos = 0;
                    _bufLen = leftover;

                    while (_bufLen < _buffer.Length)
                    {
                        int r = _source.Read(_buffer, _bufLen, _buffer.Length - _bufLen);
                        if (r <= 0)
                        {
                            _eof = true;
                            break;
                        }
                        _bufLen += r;
                    }

                    if (_bufLen == 0) { break; }
                    if (_eof)
                    {
                        ConvertX86(_buffer, _bufLen);
                        _convertedEnd = _bufLen;
                    }
                    else
                    {
                        _convertedEnd = ConvertX86(_buffer, _bufLen);
                        if (_convertedEnd == 0)
                        {
                            _convertedEnd = _bufLen;
                        }
                    }
                }
                _position += total;
                return total;
            }

            private int ConvertX86(byte[] data, int size)
            {
                if (size < 5) { return 0; }
                int limit = size - 4;
                int pos = 0;
                uint mask = _prevMask;
                int prevPos = -1;

                while (pos < limit)
                {
                    byte b = data[pos];
                    if ((b & 0xFE) != 0xE8)
                    {
                        pos++;
                        continue;
                    }
                    int d = pos - prevPos;
                    prevPos = pos;
                    if (d > 3)
                    {
                        mask = 0;
                    }
                    else
                    {
                        mask = (mask << (d - 1)) & 7u;
                        if (mask != 0)
                        {
                            byte test = data[pos + 4 - MaskToBitNumber[mask]];
                            if (!MaskToAllowed[mask] || test == 0x00 || test == 0xFF)
                            {
                                mask = (mask << 1) | 1u;
                                pos++;
                                continue;
                            }
                        }
                    }

                    byte msb = data[pos + 4];
                    if (msb == 0x00 || msb == 0xFF)
                    {
                        uint src = BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(pos + 1, 4));
                        uint dest;
                        while (true)
                        {
                            dest = src - (_ip + (uint)pos + 5u);
                            if (mask == 0) { break; }
                            int shift = 24 - MaskToBitNumber[mask] * 8;
                            byte check = (byte)(dest >> shift);
                            if (check != 0x00 && check != 0xFF) { break; }
                            src = dest ^ ((1u << (32 - MaskToBitNumber[mask] * 8)) - 1u);
                        }
                        dest &= 0x01FFFFFFu;
                        if ((dest & 0x01000000u) != 0) { dest |= 0xFF000000u; }
                        BinaryPrimitives.WriteUInt32LittleEndian(data.AsSpan(pos + 1, 4), dest);
                        pos += 5;
                        mask = 0;
                    }
                    else
                    {
                        mask = (mask << 1) | 1u;
                        pos++;
                    }
                }

                int tail = pos - prevPos;
                _prevMask = tail > 3 ? 0u : ((mask << (tail - 1)) & 7u);
                _ip += (uint)pos;
                return pos;
            }

            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

            protected override void Dispose(bool disposing)
            {
                if (!_disposed)
                {
                    _disposed = true;
                    if (_buffer != null)
                    {
                        ArrayPool<byte>.Shared.Return(_buffer);
                        _buffer = null;
                    }
                    _source.Dispose();
                }
                base.Dispose(disposing);
            }
        }
    }
}
