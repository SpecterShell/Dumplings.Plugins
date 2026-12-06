// SPDX-License-Identifier: Apache-2.0
// Microsoft Cabinet format: https://learn.microsoft.com/en-us/previous-versions/bb417343(v=msdn.10)
// Offsets below are cabinet-relative; integers are unsigned little-endian.
// CFHEADER (36 bytes + optional reserves / cabinet names)
// +-- CFFOLDER[count]: data offset:u32, block count:u16, compression:u16, reserve
// +-- CFFILE[count]: size:u32, folder offset:u32, folder:u16, DOS date/time, attributes, name:NUL
// `-- CFDATA per folder: checksum:u32, compressed:u16, expanded:u16, reserve, data
// MSZIP data = "CK" + raw DEFLATE, with the previous 32 KiB retained within a folder.
// LZX data = MS-CAB LZX (window bits 15..21) with per-folder sliding window and E8 translation.
// This reader handles single cabinets with stored, MSZIP, and LZX folders. Other variants remain explicit.
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text;

namespace Dumplings.InstallerInfrastructure
{
    /// <summary>A configured cabinet bound, distinct from corrupt record data.</summary>
    public sealed class CabinetLimitException : IOException
    {
        public CabinetLimitException(string message) : base(message) { }
    }

    public sealed class CabinetEntry
    {
        public string Name { get; internal set; }
        public long Length { get; internal set; }
        public int FolderIndex { get; internal set; }
        public long FolderOffset { get; internal set; }
    }

    /// <summary>Bounded, non-owning cabinet reads. Public operations restore the caller's position.</summary>
    public static class ManagedCabinet
    {
        private static readonly UTF8Encoding StrictUtf8 = new UTF8Encoding(false, true);
        private static readonly Encoding LegacyEncoding = CreateLegacyEncoding();

        private static Encoding CreateLegacyEncoding()
        {
            Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
            // On Windows, CodePagesEncodingProvider.GetEncoding(0) resolves the system ANSI code page
            // (matching FDI's GetACP()) without any kernel32.dll P/Invoke; when the system ACP is UTF-8
            // (65001), CodePagesEncodingProvider returns null and UTF-8 is used.
            return OperatingSystem.IsWindows()
              ? (CodePagesEncodingProvider.Instance.GetEncoding(0) ?? Encoding.UTF8)
              : Encoding.GetEncoding(1252);
        }

        private sealed class Folder
        {
            internal long Offset;
            internal int Blocks;
            internal int Compression;
        }

        private sealed class Catalog
        {
            internal long Length;
            internal int DataReserve;
            internal Folder[] Folders;
            internal CabinetEntry[] Entries;
        }

        // One pooled workspace per extraction, reused across blocks and folders,
        // and returned to ArrayPool on completion. No payload buffer escapes.
        private sealed class DecodeBuffers : IDisposable
        {
            internal readonly byte[] Header = ArrayPool<byte>.Shared.Rent(263);
            internal readonly byte[] Packed = ArrayPool<byte>.Shared.Rent(38912);
            internal readonly byte[] Expanded = ArrayPool<byte>.Shared.Rent(32768);
            internal readonly byte[] History = ArrayPool<byte>.Shared.Rent(32768);
            internal readonly byte[] Deflate = ArrayPool<byte>.Shared.Rent(32768 + 5 + 38912);

            public void Dispose()
            {
                ArrayPool<byte>.Shared.Return(Header);
                ArrayPool<byte>.Shared.Return(Packed);
                ArrayPool<byte>.Shared.Return(Expanded);
                ArrayPool<byte>.Shared.Return(History);
                ArrayPool<byte>.Shared.Return(Deflate);
            }
        }

        /// <summary>Read the directory without decoding any folder. The stream begins at cabinet offset zero.</summary>
        public static CabinetEntry[] ReadCatalog(Stream stream, int maximumEntries)
        {
            CheckStream(stream, maximumEntries);
            long position = stream.Position;
            try { return ReadDirectory(stream, maximumEntries).Entries; }
            finally { if (stream.Position != position) stream.Position = position; }
        }

        /// <summary>
        /// Export exact source names to caller-validated, previously nonexistent staging paths.
        /// maximumExpandedBytes limits selected outputs; maximumDecodedBytes also counts skipped folder data.
        /// On failure, delete only outputs created by this operation. The input remains open.
        /// </summary>
        public static void Extract(Stream stream, IDictionary<string, string> selection, int maximumEntries,
          long maximumExpandedBytes, long maximumDecodedBytes = 4294967296L)
        {
            CheckStream(stream, maximumEntries);
            if (selection == null) throw new ArgumentNullException(nameof(selection));
            if (maximumExpandedBytes < 1 || maximumDecodedBytes < 1) throw new ArgumentOutOfRangeException(nameof(maximumExpandedBytes));
            long position = stream.Position;
            var created = new List<string>(selection.Count);
            bool restoringPosition = false;
            try
            {
                Catalog catalog = ReadDirectory(stream, maximumEntries);
                var byName = new Dictionary<string, CabinetEntry>(catalog.Entries.Length, StringComparer.OrdinalIgnoreCase);
                foreach (CabinetEntry entry in catalog.Entries) byName.Add(entry.Name, entry);
                var groups = new SortedDictionary<int, List<CabinetEntry>>();
                var destinations = new Dictionary<string, string>(selection.Count, StringComparer.OrdinalIgnoreCase);
                var outputPaths = new HashSet<string>(selection.Count, OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
                long total = 0;
                foreach (var pair in selection)
                {
                    CabinetEntry entry;
                    if (!byName.TryGetValue(pair.Key, out entry)) throw new InvalidDataException("The cabinet entry was not found: " + pair.Key);
                    if (entry.Length > maximumExpandedBytes - total) throw new CabinetLimitException("The cabinet output limit was exceeded.");
                    total += entry.Length;
                    string output = Path.GetFullPath(pair.Value);
                    if (!outputPaths.Add(output)) throw new InvalidDataException("Cabinet selections have duplicate output paths.");
                    destinations.Add(entry.Name, output);
                    List<CabinetEntry> entries;
                    if (!groups.TryGetValue(entry.FolderIndex, out entries)) groups.Add(entry.FolderIndex, entries = new List<CabinetEntry>());
                    entries.Add(entry);
                }
                // Preflight all selected folders before opening any output, so unsupported formats can
                // fall back on Windows without leaving partial files or hiding a corrupt input error.
                foreach (int index in groups.Keys)
                {
                    int comp = catalog.Folders[index].Compression;
                    if (!IsSupportedCompression(comp))
                        throw new NotSupportedException("Portable cabinet extraction supports stored, MSZIP, and LZX folders only.");
                }

                long decoded = 0;
                var finished = new List<CabinetEntry>();
                using (DecodeBuffers buffers = groups.Count == 0 ? null : new DecodeBuffers())
                {
                    foreach (var group in groups)
                    {
                        Folder folder = catalog.Folders[group.Key];
                        int method = folder.Compression & 0x0F;
                        LzxFolderDecoder lzxDecoder = method == 3 ? new LzxFolderDecoder((folder.Compression >> 8) & 0x1F) : null;
                        var outputs = new Dictionary<CabinetEntry, FileStream>();
                        try
                        {
                            group.Value.Sort((left, right) => left.FolderOffset.CompareTo(right.FolderOffset));
                            long needed = 0;
                            int completed = 0;
                            foreach (CabinetEntry entry in group.Value)
                            {
                                if (entry.Length == 0)
                                {
                                    using (FileStream empty = CreateOutput(destinations[entry.Name], created)) { }
                                    completed++;
                                }
                                else needed = Math.Max(needed, entry.FolderOffset + entry.Length);
                            }
                            stream.Position = folder.Offset;
                            int historyLength = 0;
                            long folderPosition = 0;
                            int pending = 0;
                            int headerLength = 8 + catalog.DataReserve;
                            for (int block = 0; block < folder.Blocks && folderPosition < needed; block++)
                            {
                                ReadInto(stream, buffers.Header.AsSpan(0, headerLength), catalog.Length);
                                uint checksum = U32(buffers.Header, 0);
                                int packedLength = U16(buffers.Header, 4), expandedLength = U16(buffers.Header, 6);
                                if (expandedLength == 0) throw new NotSupportedException("A split cabinet data block requires the complete cabinet set.");
                                if (expandedLength > 32768 || packedLength == 0 || packedLength > 38912)
                                    throw new InvalidDataException("The cabinet data block lengths are invalid.");
                                if (expandedLength > maximumDecodedBytes - decoded) throw new CabinetLimitException("The cabinet decoded-byte limit was exceeded.");
                                ReadInto(stream, buffers.Packed.AsSpan(0, packedLength), catalog.Length);
                                if (checksum != 0 && (Checksum(buffers.Packed.AsSpan(0, packedLength)) ^ Checksum(buffers.Header.AsSpan(4, headerLength - 4))) != checksum)
                                    throw new InvalidDataException("The cabinet data block checksum does not match.");
                                byte[] expanded;
                                if (method == 0)
                                {
                                    if (packedLength != expandedLength) throw new InvalidDataException("A stored cabinet block has inconsistent lengths.");
                                    expanded = buffers.Packed;
                                }
                                else if (method == 1)
                                {
                                    Inflate(buffers, packedLength, expandedLength, historyLength);
                                    expanded = buffers.Expanded;
                                }
                                else
                                {
                                    lzxDecoder.DecodeFrame(buffers.Packed, packedLength, buffers.Expanded, expandedLength);
                                    expanded = buffers.Expanded;
                                }
                                decoded += expandedLength;
                                // Finish continuing files before opening newly reached members.
                                // Thousands of tiny files can occupy one block, so even block-local
                                // eager opening would exhaust file descriptors on a Linux worker.
                                if (outputs.Count > 0)
                                {
                                    finished.Clear();
                                    foreach (var output in outputs)
                                    {
                                        CabinetEntry entry = output.Key;
                                        if (WriteOutputBlock(entry, output.Value, expanded, expandedLength, folderPosition))
                                        {
                                            output.Value.Dispose();
                                            finished.Add(entry);
                                            completed++;
                                        }
                                    }
                                    for (int f = 0; f < finished.Count; f++) outputs.Remove(finished[f]);
                                }
                                while (pending < group.Value.Count && group.Value[pending].FolderOffset < folderPosition + expandedLength)
                                {
                                    CabinetEntry entry = group.Value[pending++];
                                    if (entry.Length == 0) continue;
                                    FileStream output = CreateOutput(destinations[entry.Name], created);
                                    bool continuing = false;
                                    try
                                    {
                                        if (WriteOutputBlock(entry, output, expanded, expandedLength, folderPosition)) completed++;
                                        else { outputs.Add(entry, output); continuing = true; }
                                    }
                                    finally { if (!continuing) output.Dispose(); }
                                }
                                folderPosition += expandedLength;
                                if (method == 1) historyLength = NextHistory(buffers.History, historyLength, expanded, expandedLength);
                            }
                            if (completed != group.Value.Count) throw new InvalidDataException("The cabinet folder ended before the selected file was complete.");
                        }
                        finally
                        {
                            foreach (FileStream output in outputs.Values) output.Dispose();
                            if (lzxDecoder != null) lzxDecoder.Dispose();
                        }
                    }
                }
                restoringPosition = true;
                if (stream.Position != position) stream.Position = position;
            }
            catch
            {
                foreach (string path in created) { try { File.Delete(path); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
                // A failed best-effort seek must not replace the original extraction error.
                if (!restoringPosition) { try { stream.Position = position; } catch { } }
                throw;
            }
        }

        private static bool WriteOutputBlock(CabinetEntry entry, FileStream output, byte[] block, int length, long position)
        {
            long start = Math.Max(position, entry.FolderOffset);
            long end = Math.Min(position + length, entry.FolderOffset + entry.Length);
            if (end > start) output.Write(block, (int)(start - position), (int)(end - start));
            if (entry.FolderOffset + entry.Length > position + length) return false;
            if (output.Length != entry.Length) throw new InvalidDataException("The selected cabinet file has an inconsistent length.");
            return true;
        }

        private static FileStream CreateOutput(string path, List<string> created)
        {
            // CreateNew protects an existing file even if the supplied staging map is unsafe.
            // Each write is already a complete decoded block slice. Avoid a separate
            // 4 KiB FileStream buffer for every tiny member.
            var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1);
            created.Add(path);
            return stream;
        }

        private static void CheckStream(Stream stream, int maximumEntries)
        {
            if (stream == null || !stream.CanRead || !stream.CanSeek) throw new ArgumentException("A readable seekable cabinet stream is required.", nameof(stream));
            if (maximumEntries < 1) throw new ArgumentOutOfRangeException(nameof(maximumEntries));
        }

        private static Catalog ReadDirectory(Stream stream, int maximumEntries)
        {
            stream.Position = 0;
            Span<byte> header = stackalloc byte[36];
            ReadInto(stream, header, stream.Length);
            if (U32(header, 0) != 0x4643534d) throw new InvalidDataException("The cabinet MSCF signature is missing.");
            long length = U32(header, 8), fileOffset = U32(header, 16);
            int folderCount = U16(header, 26), fileCount = U16(header, 28), flags = U16(header, 30);
            if (length < 36 || length > stream.Length || fileOffset > length) throw new InvalidDataException("The cabinet header range is invalid.");
            if (header[24] != 3 || header[25] != 1 || (flags & ~7) != 0) throw new NotSupportedException("The cabinet header version or flags are unsupported.");
            if (fileCount > maximumEntries) throw new CabinetLimitException("The cabinet catalog exceeds the configured entry limit.");
            if ((flags & 3) != 0) throw new NotSupportedException("A linked cabinet requires the complete cabinet set.");
            int folderReserve = 0, dataReserve = 0;
            if ((flags & 4) != 0)
            {
                Span<byte> reserve = stackalloc byte[4];
                ReadInto(stream, reserve, length);
                folderReserve = reserve[2]; dataReserve = reserve[3];
                Skip(stream, U16(reserve, 0), length);
            }

            var folders = new Folder[folderCount];
            long minFolderOffset = long.MaxValue;
            if (folderCount > 0)
            {
                int entryStride = 8 + folderReserve;
                int totalFolderBytes = checked(folderCount * entryStride);
                byte[] folderBuf = ArrayPool<byte>.Shared.Rent(totalFolderBytes);
                try
                {
                    ReadInto(stream, folderBuf.AsSpan(0, totalFolderBytes), length);
                    for (int i = 0; i < folderCount; i++)
                    {
                        int at = i * entryStride;
                        long folderOffset = U32(folderBuf, at);
                        if (folderOffset < minFolderOffset) minFolderOffset = folderOffset;
                        folders[i] = new Folder { Offset = folderOffset, Blocks = U16(folderBuf, at + 4), Compression = U16(folderBuf, at + 6) };
                    }
                }
                finally { ArrayPool<byte>.Shared.Return(folderBuf); }
            }
            if (fileOffset < stream.Position) throw new InvalidDataException("The cabinet file catalog overlaps its header.");
            stream.Position = fileOffset;

            var entries = new CabinetEntry[fileCount];
            var names = new HashSet<string>(fileCount, StringComparer.OrdinalIgnoreCase);

            // Bound buffered reads to the folder start so partial/HTTP reads never spill into CFDATA.
            long dirHardEnd = Math.Min(length, fileOffset + 16777216L + 1);
            long readLimit = (minFolderOffset > fileOffset && minFolderOffset <= length) ? Math.Min(minFolderOffset, dirHardEnd) : dirHardEnd;
            int bufferCap = fileCount == 0 ? 0 : (int)Math.Min(65536L, Math.Max(4096L, readLimit - fileOffset));
            byte[] buf = fileCount == 0 ? null : ArrayPool<byte>.Shared.Rent(bufferCap);
            int bufPos = 0, bufLen = 0;
            long logicalPos = fileOffset;
            try
            {
                int EnsureBytes(int needed, long remainingEntries)
                {
                    int avail = bufLen - bufPos;
                    if (avail >= needed) return avail;
                    if (avail > 0) Buffer.BlockCopy(buf, bufPos, buf, 0, avail);
                    bufPos = 0;
                    bufLen = avail;
                    while (bufLen < needed)
                    {
                        long streamPos = stream.Position;
                        long remainingToLimit = readLimit - streamPos;
                        if (remainingToLimit <= 0)
                        {
                            // If minFolderOffset was shorter than actual directory (malformed cabinet), allow reading up to dirHardEnd.
                            if (readLimit < dirHardEnd) { readLimit = dirHardEnd; remainingToLimit = readLimit - streamPos; }
                            if (remainingToLimit <= 0) break;
                        }
                        int want = (int)Math.Min(bufferCap - bufLen, remainingToLimit);
                        if (minFolderOffset <= fileOffset || minFolderOffset > length)
                        {
                            // Unknown folder boundary: avoid reading far past the remaining entries on tight budgets.
                            long conservative = Math.Max(needed - bufLen, remainingEntries * 18L);
                            want = (int)Math.Min(want, conservative);
                        }
                        if (want <= 0) break;
                        int read = stream.Read(buf, bufLen, want);
                        if (read <= 0) break;
                        bufLen += read;
                    }
                    return bufLen - bufPos;
                }

                for (int i = 0; i < entries.Length; i++)
                {
                    long remainingFiles = entries.Length - i;
                    if (EnsureBytes(16, remainingFiles) < 16)
                        throw new InvalidDataException("A cabinet record extends beyond its declared range.");
                    ReadOnlySpan<byte> record = buf.AsSpan(bufPos, 16);
                    long size = U32(record, 0), offset = U32(record, 4);
                    int folder = U16(record, 8);
                    int attribs = U16(record, 14);
                    bufPos += 16;
                    logicalPos += 16;

                    if (folder >= 0xfffd) throw new NotSupportedException("A continued cabinet file requires the complete cabinet set.");
                    if (folder >= folderCount) throw new InvalidDataException("The cabinet file references an invalid folder.");

                    // Scan for NUL terminator within the pooled buffer.
                    int nulIndex = -1;
                    while (true)
                    {
                        int avail = bufLen - bufPos;
                        if (avail > 0)
                        {
                            nulIndex = buf.AsSpan(bufPos, avail).IndexOf((byte)0);
                            if (nulIndex >= 0) break;
                        }
                        if (avail > 4096) throw new CabinetLimitException("The cabinet file name exceeds its limit.");
                        if (logicalPos + avail - fileOffset > 16777216) throw new CabinetLimitException("The cabinet catalog exceeds its byte limit.");
                        if (logicalPos + avail >= length) throw new InvalidDataException("The cabinet name or catalog is truncated.");
                        int before = avail;
                        int after = EnsureBytes(before + 1, remainingFiles);
                        if (after == before) throw new EndOfStreamException("The cabinet file name is truncated.");
                    }

                    if (nulIndex > 4096) throw new CabinetLimitException("The cabinet file name exceeds its limit.");
                    if (logicalPos + nulIndex - fileOffset > 16777216) throw new CabinetLimitException("The cabinet catalog exceeds its byte limit.");
                    if (logicalPos + nulIndex >= length) throw new InvalidDataException("The cabinet name or catalog is truncated.");

                    string text = ((attribs & 0x80) != 0 ? StrictUtf8 : LegacyEncoding).GetString(buf.AsSpan(bufPos, nulIndex));
                    bufPos += nulIndex + 1;
                    logicalPos += nulIndex + 1;

                    if (text.Length == 0 || !names.Add(text)) throw new InvalidDataException("The cabinet contains an empty or ambiguous file name.");
                    if (size > (long)folders[folder].Blocks * 32768 - offset) throw new InvalidDataException("The cabinet file range exceeds its folder capacity.");
                    entries[i] = new CabinetEntry { Name = text, Length = size, FolderIndex = folder, FolderOffset = offset };
                }
            }
            finally
            {
                if (buf != null) ArrayPool<byte>.Shared.Return(buf);
            }

            foreach (Folder folder in folders)
                if (folder.Offset < logicalPos || folder.Offset > length || (long)folder.Blocks * (8 + dataReserve) > length - folder.Offset)
                    throw new InvalidDataException("The cabinet folder data range is invalid.");
            return new Catalog { Length = length, DataReserve = dataReserve, Folders = folders, Entries = entries };
        }

        private static void Inflate(DecodeBuffers buffers, int packedLength, int expected, int historyLength)
        {
            byte[] packed = buffers.Packed, input = buffers.Deflate;
            if (packedLength < 3 || packed[0] != 0x43 || packed[1] != 0x4b) throw new InvalidDataException("The MSZIP CK signature is missing.");
            // DEFLATE has no dictionary API in the standard library. A non-final stored
            // block seeds the same sliding window without reflection into runtime internals.
            int prefix = historyLength == 0 ? 0 : historyLength + 5;
            if (prefix != 0)
            {
                input[0] = 0; // BFINAL=0, BTYPE=stored; the next block starts on a byte boundary.
                input[1] = (byte)historyLength; input[2] = (byte)(historyLength >> 8);
                int inverse = (~historyLength) & 0xffff;
                input[3] = (byte)inverse; input[4] = (byte)(inverse >> 8);
                Buffer.BlockCopy(buffers.History, 0, input, 5, historyLength);
            }
            Buffer.BlockCopy(packed, 2, input, prefix, packedLength - 2);
            using (var source = new StrictInput(input, prefix + packedLength - 2))
            using (var decoder = new DeflateStream(source, CompressionMode.Decompress))
            {
                // The discarded dictionary and actual output can share the same buffer.
                decoder.ReadExactly(buffers.Expanded.AsSpan(0, historyLength));
                decoder.ReadExactly(buffers.Expanded.AsSpan(0, expected));
                if (decoder.ReadByte() != -1) throw new InvalidDataException("The MSZIP block exceeds its declared expanded length.");
            }
        }

        private static int NextHistory(byte[] history, int previousLength, byte[] current, int currentLength)
        {
            int keep = Math.Min(previousLength, 32768 - currentLength);
            if (keep != 0) Buffer.BlockCopy(history, previousLength - keep, history, 0, keep);
            Buffer.BlockCopy(current, 0, history, keep, currentLength);
            return keep + currentLength;
        }

        // Throwing on source exhaustion makes DeflateStream distinguish a missing end
        // marker from a valid stream end, even when the expected output was already read.
        private sealed class StrictInput : MemoryStream
        {
            internal StrictInput(byte[] data, int length) : base(data, 0, length, false) { }
            public override int Read(byte[] buffer, int offset, int count)
            {
                if (count != 0 && Position == Length) throw new EndOfStreamException("The MSZIP data is truncated.");
                return base.Read(buffer, offset, count);
            }
            public override int Read(Span<byte> buffer)
            {
                if (buffer.Length != 0 && Position == Length) throw new EndOfStreamException("The MSZIP data is truncated.");
                return base.Read(buffer);
            }
        }

        private static void ReadInto(Stream stream, Span<byte> buffer, long limit)
        {
            if (stream.Position < 0 || buffer.Length > limit - stream.Position) throw new InvalidDataException("A cabinet record extends beyond its declared range.");
            stream.ReadExactly(buffer);
        }

        private static void Skip(Stream stream, int count, long limit)
        {
            if (count > limit - stream.Position) throw new InvalidDataException("The cabinet reserve extends beyond its declared range.");
            stream.Position += count;
        }

        private static bool IsSupportedCompression(int compression)
        {
            if (compression == 0 || compression == 1) return true;
            if ((compression & 0x0F) == 3)
            {
                int windowBits = (compression >> 8) & 0x1F;
                return windowBits >= 15 && windowBits <= 21 && (compression & ~0x1F0F) == 0;
            }
            return false;
        }

        private static int U16(ReadOnlySpan<byte> bytes, int offset) => BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(offset, 2));
        private static uint U32(ReadOnlySpan<byte> bytes, int offset) => BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(offset, 4));

        /// <summary>
        /// Portable MS-CAB LZX decoder (window bits 15..21, verbatim/aligned/uncompressed blocks,
        /// R0/R1/R2 LRU match offsets, and per-frame Intel E8 call translation).
        /// </summary>
        private sealed class LzxFolderDecoder : IDisposable
        {
            private const int MinMatch = 2;
            private const int NumChars = 256;
            private const int NumPrimaryLengths = 7;
            private const int NumSecondaryLengths = 249;
            private const int PretreeSymbols = 20;
            private const int AlignedSymbols = 8;
            private const int PretreeTableBits = 6;
            private const int MainTableBits = 12;
            private const int LengthTableBits = 12;
            private const int AlignedTableBits = 7;

            private static readonly int[] PositionSlots = { 30, 32, 34, 36, 38, 42, 50 };
            private static readonly byte[] ExtraBits =
            {
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8,
        9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16
      };
            private static readonly uint[] PositionBase = CreatePositionBase();

            private static uint[] CreatePositionBase()
            {
                var table = new uint[50];
                uint sum = 0;
                for (int i = 0; i < table.Length; i++)
                {
                    table[i] = sum;
                    int eb = i >= 36 ? 17 : ExtraBits[i];
                    sum += 1u << eb;
                }
                return table;
            }

            private readonly int _windowSize;
            private readonly int _mainSymbols;
            private byte[] _window;
            private int _windowPos;
            private int _framePos;
            private uint _frame;
            private long _offset;
            private uint _r0 = 1, _r1 = 1, _r2 = 1;
            private int _blockType;
            private uint _blockLength;
            private uint _blockRemaining;
            private bool _headerRead;
            private int _intelFilesize;
            private bool _intelStarted;
            private bool _lengthEmpty;

            private readonly byte[] _pretreeLen = new byte[PretreeSymbols];
            private readonly byte[] _mainLen;
            private readonly byte[] _lengthLen = new byte[NumSecondaryLengths];
            private readonly byte[] _alignedLen = new byte[AlignedSymbols];

            private readonly ushort[] _pretreeTable = new ushort[(1 << PretreeTableBits) + PretreeSymbols * 2];
            private readonly ushort[] _mainTable;
            private readonly ushort[] _lengthTable = new ushort[(1 << LengthTableBits) + NumSecondaryLengths * 2];
            private readonly ushort[] _alignedTable = new ushort[(1 << AlignedTableBits) + AlignedSymbols * 2];

            private byte[] _src;
            private int _srcPos;
            private int _srcEnd;
            private uint _bitBuf;
            private int _bitsLeft;

            internal LzxFolderDecoder(int windowBits)
            {
                if (windowBits < 15 || windowBits > 21)
                    throw new NotSupportedException("Unsupported LZX window size.");
                _windowSize = 1 << windowBits;
                int slots = PositionSlots[windowBits - 15];
                _mainSymbols = NumChars + slots * 8;
                _mainLen = new byte[_mainSymbols];
                _mainTable = new ushort[(1 << MainTableBits) + _mainSymbols * 2];
                _window = ArrayPool<byte>.Shared.Rent(_windowSize);
                Array.Clear(_window, 0, _windowSize);
            }

            public void Dispose()
            {
                if (_window != null)
                {
                    ArrayPool<byte>.Shared.Return(_window);
                    _window = null;
                }
            }

            internal void DecodeFrame(byte[] packed, int packedLength, byte[] destination, int frameSize)
            {
                _src = packed;
                _srcPos = 0;
                _srcEnd = packedLength;
                _bitBuf = 0;
                _bitsLeft = 0;

                if (!_headerRead)
                {
                    uint hasIntel = ReadBits(1);
                    if (hasIntel != 0)
                    {
                        uint hi = ReadBits(16);
                        uint lo = ReadBits(16);
                        _intelFilesize = unchecked((int)((hi << 16) | lo));
                    }
                    _headerRead = true;
                }

                int bytesTodo = frameSize;
                while (bytesTodo > 0)
                {
                    if (_blockRemaining == 0)
                    {
                        if (_blockType == 3 && (_blockLength & 1) != 0)
                        {
                            if (_srcPos < _srcEnd) _srcPos++;
                        }

                        _blockType = (int)ReadBits(3);
                        uint hi = ReadBits(16);
                        uint lo = ReadBits(8);
                        _blockRemaining = _blockLength = (hi << 8) | lo;
                        if (_blockLength == 0) throw new InvalidDataException("An LZX block has zero length.");

                        switch (_blockType)
                        {
                            case 2: // Aligned
                                for (int i = 0; i < AlignedSymbols; i++) _alignedLen[i] = (byte)ReadBits(3);
                                if (!BuildTable(AlignedSymbols, AlignedTableBits, _alignedLen, _alignedTable))
                                    throw new InvalidDataException("Invalid LZX aligned Huffman table.");
                                goto case 1;
                            case 1: // Verbatim
                                ReadCodeLengths(_mainLen, 0, 256);
                                ReadCodeLengths(_mainLen, 256, _mainSymbols);
                                if (!BuildTable(_mainSymbols, MainTableBits, _mainLen, _mainTable))
                                    throw new InvalidDataException("Invalid LZX main Huffman table.");
                                if (_mainLen[0xE8] != 0) _intelStarted = true;
                                ReadCodeLengths(_lengthLen, 0, NumSecondaryLengths);
                                _lengthEmpty = false;
                                if (!BuildTable(NumSecondaryLengths, LengthTableBits, _lengthLen, _lengthTable))
                                {
                                    for (int i = 0; i < NumSecondaryLengths; i++)
                                        if (_lengthLen[i] != 0) throw new InvalidDataException("Invalid LZX length Huffman table.");
                                    _lengthEmpty = true;
                                }
                                break;
                            case 3: // Uncompressed
                                _intelStarted = true;
                                // Align to 16-bit boundary: consume 1..16 bits (if bitsLeft == 0, discard one 16-bit word)
                                if (_bitsLeft == 0) EnsureBits(16);
                                // Rewind any unconsumed full 16-bit words back into _srcPos
                                int extraWords = (_bitsLeft / 16) - 1;
                                if (extraWords > 0) _srcPos -= extraWords * 2;
                                _bitsLeft = 0;
                                _bitBuf = 0;
                                if (_srcEnd - _srcPos < 12) throw new InvalidDataException("Truncated LZX uncompressed block header.");
                                _r0 = BinaryPrimitives.ReadUInt32LittleEndian(_src.AsSpan(_srcPos, 4));
                                _r1 = BinaryPrimitives.ReadUInt32LittleEndian(_src.AsSpan(_srcPos + 4, 4));
                                _r2 = BinaryPrimitives.ReadUInt32LittleEndian(_src.AsSpan(_srcPos + 8, 4));
                                _srcPos += 12;
                                if (_r0 == 0 || _r1 == 0 || _r2 == 0 || _r0 >= (uint)_windowSize || _r1 >= (uint)_windowSize || _r2 >= (uint)_windowSize)
                                    throw new InvalidDataException("Invalid LZX R0/R1/R2 offsets in uncompressed block.");
                                break;
                            default:
                                throw new InvalidDataException("Invalid LZX block type.");
                        }
                    }

                    int thisRun = (int)Math.Min((long)_blockRemaining, bytesTodo);
                    bytesTodo -= thisRun;
                    _blockRemaining -= (uint)thisRun;

                    if (_blockType == 1 || _blockType == 2)
                    {
                        while (thisRun > 0)
                        {
                            int mainElem = ReadHuffSymbol(_mainTable, _mainLen, MainTableBits, _mainSymbols);
                            if (mainElem < NumChars)
                            {
                                _window[_windowPos++] = (byte)mainElem;
                                thisRun--;
                            }
                            else
                            {
                                mainElem -= NumChars;
                                int matchLength = mainElem & NumPrimaryLengths;
                                if (matchLength == NumPrimaryLengths)
                                {
                                    if (_lengthEmpty) throw new InvalidDataException("LZX match references an empty length tree.");
                                    matchLength += ReadHuffSymbol(_lengthTable, _lengthLen, LengthTableBits, NumSecondaryLengths);
                                }
                                matchLength += MinMatch;

                                uint slot = (uint)(mainElem >> 3);
                                uint matchOffset;
                                if (slot == 0) { matchOffset = _r0; }
                                else if (slot == 1) { matchOffset = _r1; _r1 = _r0; _r0 = matchOffset; }
                                else if (slot == 2) { matchOffset = _r2; _r2 = _r0; _r0 = matchOffset; }
                                else
                                {
                                    int extra = slot >= 36 ? 17 : ExtraBits[slot];
                                    matchOffset = PositionBase[slot] - 2;
                                    if (extra >= 3 && _blockType == 2)
                                    {
                                        if (extra > 3) matchOffset += ReadBits(extra - 3) << 3;
                                        matchOffset += (uint)ReadHuffSymbol(_alignedTable, _alignedLen, AlignedTableBits, AlignedSymbols);
                                    }
                                    else if (extra > 0)
                                    {
                                        matchOffset += ReadBits(extra);
                                    }
                                    _r2 = _r1; _r1 = _r0; _r0 = matchOffset;
                                }

                                if (_windowPos + matchLength > _windowSize)
                                    throw new InvalidDataException("LZX match overran window boundary.");
                                if (matchOffset == 0 || matchOffset > (uint)_windowSize || (long)matchOffset > _offset + (_windowPos - _framePos))
                                    throw new InvalidDataException("LZX match offset exceeds decoded history.");

                                int srcIdx = _windowPos - (int)matchOffset;
                                if (srcIdx < 0) srcIdx += _windowSize;
                                for (int k = 0; k < matchLength; k++)
                                {
                                    _window[_windowPos++] = _window[srcIdx++];
                                    if (srcIdx == _windowSize) srcIdx = 0;
                                }
                                thisRun -= matchLength;
                            }
                        }
                    }
                    else // Uncompressed
                    {
                        if (_srcEnd - _srcPos < thisRun) throw new InvalidDataException("Truncated LZX uncompressed block data.");
                        Buffer.BlockCopy(_src, _srcPos, _window, _windowPos, thisRun);
                        _srcPos += thisRun;
                        _windowPos += thisRun;
                    }

                    if (thisRun < 0)
                    {
                        uint overrun = (uint)(-thisRun);
                        if (overrun > _blockRemaining) throw new InvalidDataException("LZX match overran block boundary.");
                        _blockRemaining -= overrun;
                        bytesTodo += thisRun; // adjust remaining bytesTodo for match overrun within frame
                    }
                }

                if (_windowPos - _framePos != frameSize)
                    throw new InvalidDataException("LZX decoded output exceeded the cabinet frame size.");

                // Copy frame output and apply Intel E8 translation on the copy (preserving raw window history).
                Buffer.BlockCopy(_window, _framePos, destination, 0, frameSize);
                if (_intelStarted && _intelFilesize != 0 && _frame < 32768 && frameSize > 10)
                {
                    int curpos = (int)_offset;
                    int filesize = _intelFilesize;
                    int limit = frameSize - 10;
                    int p = 0;
                    while (p < limit)
                    {
                        if (destination[p++] != 0xE8) { curpos++; continue; }
                        int absOff = BinaryPrimitives.ReadInt32LittleEndian(destination.AsSpan(p, 4));
                        if (absOff >= -curpos && absOff < filesize)
                        {
                            int relOff = absOff >= 0 ? absOff - curpos : absOff + filesize;
                            BinaryPrimitives.WriteInt32LittleEndian(destination.AsSpan(p, 4), relOff);
                        }
                        p += 4;
                        curpos += 5;
                    }
                }

                _offset += frameSize;
                _framePos += frameSize;
                _frame++;
                if (_windowPos == _windowSize) _windowPos = 0;
                if (_framePos == _windowSize) _framePos = 0;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private void EnsureBits(int n)
            {
                while (_bitsLeft < n)
                {
                    byte b0 = _srcPos < _srcEnd ? _src[_srcPos++] : (byte)0;
                    byte b1 = _srcPos < _srcEnd ? _src[_srcPos++] : (byte)0;
                    uint word = (uint)((b1 << 8) | b0);
                    _bitBuf |= word << (16 - _bitsLeft);
                    _bitsLeft += 16;
                }
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private uint ReadBits(int n)
            {
                if (n == 0) return 0;
                EnsureBits(n);
                uint val = _bitBuf >> (32 - n);
                _bitBuf <<= n;
                _bitsLeft -= n;
                return val;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private int ReadHuffSymbol(ushort[] table, byte[] lengths, int tableBits, int maxSymbols)
            {
                EnsureBits(16);
                int sym = table[_bitBuf >> (32 - tableBits)];
                if (sym >= maxSymbols)
                {
                    uint mask = 1u << (31 - tableBits);
                    do
                    {
                        sym = table[(sym << 1) | ((_bitBuf & mask) != 0 ? 1 : 0)];
                        mask >>= 1;
                    } while (sym >= maxSymbols && mask != 0);
                    if (sym >= maxSymbols) throw new InvalidDataException("Corrupt LZX Huffman symbol.");
                }
                int len = lengths[sym];
                if (len == 0 || len > _bitsLeft) throw new InvalidDataException("Invalid LZX Huffman code length.");
                _bitBuf <<= len;
                _bitsLeft -= len;
                return sym;
            }

            private void ReadCodeLengths(byte[] lens, int first, int last)
            {
                for (int i = 0; i < PretreeSymbols; i++) _pretreeLen[i] = (byte)ReadBits(4);
                if (!BuildTable(PretreeSymbols, PretreeTableBits, _pretreeLen, _pretreeTable))
                    throw new InvalidDataException("Invalid LZX pretree Huffman table.");

                int x = first;
                while (x < last)
                {
                    int z = ReadHuffSymbol(_pretreeTable, _pretreeLen, PretreeTableBits, PretreeSymbols);
                    if (z == 17)
                    {
                        int run = (int)ReadBits(4) + 4;
                        if (x + run > last) throw new InvalidDataException("LZX code length zero run out of bounds.");
                        while (run-- > 0) lens[x++] = 0;
                    }
                    else if (z == 18)
                    {
                        int run = (int)ReadBits(5) + 20;
                        if (x + run > last) throw new InvalidDataException("LZX code length long zero run out of bounds.");
                        while (run-- > 0) lens[x++] = 0;
                    }
                    else if (z == 19)
                    {
                        int run = (int)ReadBits(1) + 4;
                        if (x + run > last) throw new InvalidDataException("LZX code length repeat run out of bounds.");
                        int sym = ReadHuffSymbol(_pretreeTable, _pretreeLen, PretreeTableBits, PretreeSymbols);
                        int delta = lens[x] - sym;
                        if (delta < 0) delta += 17;
                        byte val = (byte)delta;
                        while (run-- > 0) lens[x++] = val;
                    }
                    else
                    {
                        int delta = lens[x] - z;
                        if (delta < 0) delta += 17;
                        lens[x++] = (byte)delta;
                    }
                }
            }

            private static bool BuildTable(int nsyms, int nbits, byte[] lengths, ushort[] table)
            {
                int tableMask = 1 << nbits;
                int bitNum = 1;
                uint pos = 0;
                uint bitMask = (uint)(tableMask >> 1);
                ushort nextSymbol = (ushort)(tableMask >> 1);

                while (bitNum <= nbits)
                {
                    for (int sym = 0; sym < nsyms; sym++)
                    {
                        if (lengths[sym] != bitNum) continue;
                        uint leaf = pos;
                        if ((pos += bitMask) > (uint)tableMask) return false;
                        uint fill = bitMask;
                        while (fill-- > 0) table[leaf++] = (ushort)sym;
                    }
                    bitMask >>= 1;
                    bitNum++;
                }

                if (pos == (uint)tableMask) return true;

                for (uint sym = pos; sym < (uint)tableMask; sym++) table[sym] = 0xFFFF;
                pos <<= 16;
                tableMask <<= 16;
                bitMask = 1u << 15;

                while (bitNum <= 16)
                {
                    for (int sym = 0; sym < nsyms; sym++)
                    {
                        if (lengths[sym] != bitNum) continue;
                        uint leaf = pos >> 16;
                        for (int fill = 0; fill < bitNum - nbits; fill++)
                        {
                            if (table[leaf] == 0xFFFF)
                            {
                                table[nextSymbol << 1] = 0xFFFF;
                                table[(nextSymbol << 1) + 1] = 0xFFFF;
                                table[leaf] = nextSymbol++;
                            }
                            leaf = (uint)(table[leaf] << 1);
                            if (((pos >> (15 - fill)) & 1) != 0) leaf++;
                        }
                        table[leaf] = (ushort)sym;
                        if ((pos += bitMask) > (uint)tableMask) return false;
                    }
                    bitMask >>= 1;
                    bitNum++;
                }

                if (pos == (uint)tableMask) return true;
                for (int sym = 0; sym < nsyms; sym++)
                    if (lengths[sym] != 0) return false;
                return false;
            }
        }

        // CAB XOR checksums use little-endian words, but reverse the remaining 1-3
        // bytes. Header/reserve and payload are separate checksum regions in MS-CAB.
        private static uint Checksum(ReadOnlySpan<byte> bytes)
        {
            int i = 0;
            int length = bytes.Length;
            uint result = 0;
            if (BitConverter.IsLittleEndian && length >= 16)
            {
                ref byte start = ref MemoryMarshal.GetReference(bytes);
                if (Vector256.IsHardwareAccelerated && length >= 32)
                {
                    Vector256<uint> acc = Vector256<uint>.Zero;
                    int limit32 = length - 32;
                    for (; i <= limit32; i += 32)
                        acc ^= Vector256.LoadUnsafe(ref start, (nuint)i).AsUInt32();
                    Vector128<uint> folded = acc.GetLower() ^ acc.GetUpper();
                    result ^= folded.GetElement(0) ^ folded.GetElement(1) ^ folded.GetElement(2) ^ folded.GetElement(3);
                }
                if (Vector128.IsHardwareAccelerated && length - i >= 16)
                {
                    Vector128<uint> acc = Vector128<uint>.Zero;
                    int limit16 = length - 16;
                    for (; i <= limit16; i += 16)
                        acc ^= Vector128.LoadUnsafe(ref start, (nuint)i).AsUInt32();
                    result ^= acc.GetElement(0) ^ acc.GetElement(1) ^ acc.GetElement(2) ^ acc.GetElement(3);
                }
            }
            else
            {
                uint r0 = 0, r1 = 0, r2 = 0, r3 = 0;
                int limit16 = length - 16;
                while (i <= limit16)
                {
                    r0 ^= BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(i, 4));
                    r1 ^= BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(i + 4, 4));
                    r2 ^= BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(i + 8, 4));
                    r3 ^= BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(i + 12, 4));
                    i += 16;
                }
                result ^= r0 ^ r1 ^ r2 ^ r3;
            }
            while (i + 4 <= length)
            {
                result ^= BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(i, 4));
                i += 4;
            }
            uint tail = 0;
            while (i < length) tail = (tail << 8) | bytes[i++];
            return result ^ tail;
        }
    }
}
