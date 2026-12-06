// SPDX-License-Identifier: Apache-2.0

namespace Dumplings.InstallShield
{
    using System;
    using System.Buffers;
    using System.Buffers.Binary;
    using System.IO;
    using System.IO.Compression;
    using System.Text;
    using Dumplings.InstallerInfrastructure;

    public sealed class InstallShieldPftwCabinetInfo
    {
        internal InstallShieldPftwCabinetInfo(
            long offset,
            long length,
            long fileTableOffset,
            int versionMajor,
            int versionMinor,
            int folderCount,
            int fileCount,
            int flags)
        {
            Offset = offset;
            Length = length;
            FileTableOffset = fileTableOffset;
            VersionMajor = versionMajor;
            VersionMinor = versionMinor;
            FolderCount = folderCount;
            FileCount = fileCount;
            Flags = flags;
        }

        public long Offset { get; private set; }
        public long Length { get; private set; }
        public long FileTableOffset { get; private set; }
        public int VersionMajor { get; private set; }
        public int VersionMinor { get; private set; }
        public int FolderCount { get; private set; }
        public int FileCount { get; private set; }
        public int Flags { get; private set; }
    }

    public sealed class InstallShieldPlainRecordInfo
    {
        internal InstallShieldPlainRecordInfo(
            string fileName,
            string destinationName,
            string version,
            uint fileLength,
            long dataOffset)
        {
            FileName = fileName;
            DestinationName = destinationName;
            Version = version;
            FileLength = fileLength;
            DataOffset = dataOffset;
        }

        public string FileName { get; private set; }
        public string DestinationName { get; private set; }
        public string Version { get; private set; }
        public uint FileLength { get; private set; }
        public long DataOffset { get; private set; }
    }

    /// <summary>
    /// Bounded, pooled streaming helpers for InstallShield PE overlays,
    /// PackageForTheWeb cabinets, and plain/encoded record decoding.
    /// </summary>
    public static class InstallShieldOverlayExtractor
    {
        private const int CopyBufferSize = 65536;
        private const int OldAttributeSize = 0x138;
        private static readonly byte[] MscfMagic = new byte[] { 0x4D, 0x53, 0x43, 0x46 };
        private static readonly byte[] InstallShieldSig = Encoding.ASCII.GetBytes("InstallShield");
        private static readonly byte[] ISSetupStreamSig = Encoding.ASCII.GetBytes("ISSetupStream");

        /// <summary>
        /// Locate and validate a PackageForTheWeb Microsoft Cabinet ending at EOF within a bounded scan range.
        /// Restores the caller-owned stream position before returning.
        /// </summary>
        public static InstallShieldPftwCabinetInfo FindPackageForTheWebCabinet(
            Stream stream,
            long overlayOffset,
            long maxScanBytes,
            int maxEntries)
        {
            if (stream == null || !stream.CanSeek || overlayOffset < 0 || overlayOffset >= stream.Length)
                return null;

            long savedPosition = stream.Position;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(CopyBufferSize);
            try
            {
                long streamLength = stream.Length;
                long scanEnd = overlayOffset + Math.Min(maxScanBytes, streamLength - overlayOffset);
                long filePos = overlayOffset;
                int overlap = 0;
                int candidatesChecked = 0;
                Span<byte> header = stackalloc byte[36];

                while (filePos < scanEnd && candidatesChecked < 32)
                {
                    int toRead = (int)Math.Min(buffer.Length - overlap, scanEnd - filePos);
                    if (toRead <= 0) break;
                    stream.Position = filePos;
                    int read = ReadAvailable(stream, buffer, overlap, toRead);
                    if (read <= 0) break;

                    int total = overlap + read;
                    long chunkStartOffset = filePos - overlap;
                    var span = buffer.AsSpan(0, total);
                    int searchOffset = 0;
                    while (searchOffset <= span.Length - 4 && candidatesChecked < 32)
                    {
                        int hit = span.Slice(searchOffset).IndexOf(MscfMagic);
                        if (hit < 0) break;
                        long candidateOffset = chunkStartOffset + searchOffset + hit;
                        candidatesChecked++;
                        searchOffset += hit + 1;

                        if (candidateOffset + 36 > streamLength) continue;
                        int localOffset = (int)(candidateOffset - chunkStartOffset);
                        if (localOffset >= 0 && localOffset + 36 <= total)
                        {
                            buffer.AsSpan(localOffset, 36).CopyTo(header);
                        }
                        else
                        {
                            stream.Position = candidateOffset;
                            if (ReadAvailable(stream, header) < 36) continue;
                        }

                        uint cabinetLength = BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(8, 4));
                        uint fileTableOffset = BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(16, 4));
                        byte versionMinor = header[24];
                        byte versionMajor = header[25];
                        ushort folderCount = BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(26, 2));
                        ushort fileCount = BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(28, 2));
                        ushort flags = BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(30, 2));

                        if (cabinetLength < 36 || cabinetLength > streamLength - candidateOffset) continue;
                        if (candidateOffset + cabinetLength != streamLength) continue;
                        if (fileTableOffset < 36 || fileTableOffset >= cabinetLength) continue;
                        if (versionMajor != 1 || versionMinor != 3) continue;
                        if (folderCount == 0 || folderCount > 4096) continue;
                        if (fileCount == 0 || fileCount > maxEntries) continue;
                        if ((flags & 0x0003) != 0) continue;

                        return new InstallShieldPftwCabinetInfo(
                            candidateOffset,
                            cabinetLength,
                            fileTableOffset,
                            versionMajor,
                            versionMinor,
                            folderCount,
                            fileCount,
                            flags);
                    }

                    filePos += read;
                    if (total >= 3)
                    {
                        buffer[0] = buffer[total - 3];
                        buffer[1] = buffer[total - 2];
                        buffer[2] = buffer[total - 1];
                        overlap = 3;
                    }
                    else
                    {
                        overlap = total;
                    }
                }
                return null;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
                stream.Position = savedPosition;
            }
        }

        /// <summary>
        /// Stream and decode one bounded InstallShield overlay record directly to disk using pooled buffers.
        /// Deletes partial output on error and restores caller stream position.
        /// </summary>
        public static long ExportDecodedFile(
            Stream source,
            long dataOffset,
            long fileLength,
            byte[] seed,
            byte[] magic,
            uint encodedFlags,
            ushort isUnicodeLauncher,
            bool streamMode,
            string outputPath,
            long maximumBytes)
        {
            if (source == null) throw new ArgumentNullException(nameof(source));
            if (string.IsNullOrWhiteSpace(outputPath)) throw new ArgumentException("An output path is required.", nameof(outputPath));
            if (dataOffset < 0 || fileLength < 0 || dataOffset > source.Length || fileLength > source.Length - dataOffset)
                throw new InvalidDataException("The InstallShield overlay record range is outside the source stream.");
            if (maximumBytes <= 0) throw new ArgumentOutOfRangeException(nameof(maximumBytes));

            long savedPosition = source.Position;
            bool succeeded = false;
            byte[] copyBuffer = ArrayPool<byte>.Shared.Rent(CopyBufferSize);
            try
            {
                var range = new BoundedSliceStream(source, dataOffset, fileLength);
                Stream payloadStream = range;
                try
                {
                    if ((encodedFlags & 6) != 0)
                    {
                        long blockSize = (encodedFlags & 4) != 0 ? 1024L : fileLength;
                        payloadStream = new InstallShieldDecodedStream(range, blockSize, seed, magic, streamMode, true, false);
                    }

                    bool isZlib = false;
                    if (isUnicodeLauncher != 0 && fileLength >= 2)
                    {
                        Span<byte> hdr = stackalloc byte[2];
                        payloadStream.Position = 0;
                        if (ReadAvailable(payloadStream, hdr) == 2)
                        {
                            int val = (hdr[0] << 8) | hdr[1];
                            isZlib = (hdr[0] & 0x0F) == 8 && (hdr[0] >> 4) <= 7 && (val % 31) == 0;
                        }
                        payloadStream.Position = 0;
                    }

                    long written = 0;
                    using (var output = new FileStream(outputPath, FileMode.Create, FileAccess.Write, FileShare.None, CopyBufferSize))
                    {
                        if (isZlib)
                        {
                            using (var zlib = new ZLibStream(payloadStream, CompressionMode.Decompress, true))
                            {
                                int read;
                                while ((read = zlib.Read(copyBuffer, 0, copyBuffer.Length)) > 0)
                                {
                                    if (read > maximumBytes - written)
                                        throw new InvalidDataException("Decoded InstallShield payload exceeds the configured byte limit.");
                                    output.Write(copyBuffer, 0, read);
                                    written += read;
                                }
                            }
                        }
                        else
                        {
                            if (fileLength > maximumBytes)
                                throw new InvalidDataException("InstallShield payload exceeds the configured byte limit.");
                            int read;
                            while ((read = payloadStream.Read(copyBuffer, 0, copyBuffer.Length)) > 0)
                            {
                                if (read > maximumBytes - written)
                                    throw new InvalidDataException("InstallShield payload exceeds the configured byte limit.");
                                output.Write(copyBuffer, 0, read);
                                written += read;
                            }
                            if (written != fileLength)
                                throw new EndOfStreamException("InstallShield payload stream ended before its expected length.");
                        }
                    }

                    succeeded = true;
                    return written;
                }
                finally
                {
                    if (!ReferenceEquals(payloadStream, range)) payloadStream.Dispose();
                    range.Dispose();
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(copyBuffer);
                source.Position = savedPosition;
                if (!succeeded)
                {
                    try { File.Delete(outputPath); } catch { }
                }
            }
        }

        /// <summary>
        /// Decode one plain ANSI or UTF-16LE InstallShield record from a bounded buffer without byte-by-byte stream calls.
        /// </summary>
        public static InstallShieldPlainRecordInfo ReadPlainRecord(Stream stream, long offset, bool unicode)
        {
            if (stream == null || !stream.CanSeek || offset < 0 || offset >= stream.Length) return null;

            long savedPosition = stream.Position;
            try
            {
                long cursor = offset;
                string fileName = ReadTextToken(stream, ref cursor, unicode, 260);
                string destinationName = ReadTextToken(stream, ref cursor, unicode, 260);
                string version = ReadTextToken(stream, ref cursor, unicode, 32);
                string lengthText = ReadTextToken(stream, ref cursor, unicode, 32);

                uint length;
                if (string.IsNullOrWhiteSpace(fileName) ||
                    string.IsNullOrWhiteSpace(destinationName) ||
                    !uint.TryParse(lengthText, out length))
                {
                    return null;
                }
                if (length > stream.Length - cursor) return null;
                return new InstallShieldPlainRecordInfo(fileName, destinationName, version, length, cursor);
            }
            finally
            {
                stream.Position = savedPosition;
            }
        }

        /// <summary>
        /// Fast structural probe for modern InstallShield overlays (PackageForTheWeb, encoded, or plain records)
        /// without extracting any payload bytes to disk.
        /// </summary>
        public static bool ProbeOverlay(Stream stream, long overlayOffset, long maxPftwScanBytes, int maxPftwEntries)
        {
            if (stream == null || !stream.CanSeek || overlayOffset <= 0 || overlayOffset >= stream.Length)
                return false;

            long savedPosition = stream.Position;
            try
            {
                long candidateOffset = SkipNb10Prefix(stream, overlayOffset);

                // Fast-path check: an authenticated encoded InstallShield/ISSetupStream catalog at overlay start
                // avoids scanning up to 16 MiB for a PackageForTheWeb cabinet on modern overlays.
                if (ProbeEncodedCatalog(stream, candidateOffset)) return true;

                // PackageForTheWeb cabinet check
                if (FindPackageForTheWebCabinet(stream, overlayOffset, maxPftwScanBytes, maxPftwEntries) != null)
                    return true;

                // Plain Unicode and ANSI record fallbacks
                if (candidateOffset + 4 < stream.Length && ReadPlainRecord(stream, candidateOffset + 4, true) != null)
                    return true;
                if (ReadPlainRecord(stream, candidateOffset, false) != null)
                    return true;

                return false;
            }
            finally
            {
                stream.Position = savedPosition;
            }
        }

        private static long SkipNb10Prefix(Stream stream, long offset)
        {
            if (offset + 4 > stream.Length) return offset;
            Span<byte> prefix = stackalloc byte[4];
            stream.Position = offset;
            if (ReadAvailable(stream, prefix) < 4) return offset;
            if (prefix[0] != (byte)'N' || prefix[1] != (byte)'B' || prefix[2] != (byte)'1' || prefix[3] != (byte)'0')
                return offset;

            long searchStart = offset + 4;
            int searchLength = (int)Math.Min(1024L, stream.Length - searchStart);
            if (searchLength <= 0) return offset;
            Span<byte> window = stackalloc byte[searchLength];
            stream.Position = searchStart;
            int read = ReadAvailable(stream, window);
            if (read <= 0) return offset;
            var slice = window.Slice(0, read);

            long bestCandidate = long.MaxValue;
            FindHeaderCandidateInWindow(stream, slice, searchStart, InstallShieldSig, ref bestCandidate);
            FindHeaderCandidateInWindow(stream, slice, searchStart, ISSetupStreamSig, ref bestCandidate);
            return bestCandidate < long.MaxValue ? bestCandidate : offset;
        }

        private static void FindHeaderCandidateInWindow(Stream stream, ReadOnlySpan<byte> window, long searchStart, byte[] sig, ref long bestCandidate)
        {
            int pos = 0;
            int checkedCount = 0;
            while (pos <= window.Length - sig.Length && checkedCount < 8)
            {
                int hit = window.Slice(pos).IndexOf(sig);
                if (hit < 0) break;
                long candidate = searchStart + pos + hit;
                checkedCount++;
                pos += hit + 1;
                if (candidate >= bestCandidate) continue;
                ushort numFiles;
                uint type;
                bool isSetupStream;
                if (TryReadHeader(stream, candidate, out numFiles, out type, out isSetupStream) && numFiles > 0)
                    bestCandidate = candidate;
            }
        }

        private static bool TryReadHeader(Stream stream, long offset, out ushort numFiles, out uint type, out bool isSetupStream)
        {
            numFiles = 0;
            type = 0;
            isSetupStream = false;
            if (offset + 46 > stream.Length) return false;
            Span<byte> hdr = stackalloc byte[46];
            stream.Position = offset;
            if (ReadAvailable(stream, hdr) < 46) return false;
            var sigSpan = hdr.Slice(0, 14);
            int nul = sigSpan.IndexOf((byte)0);
            var trimmed = nul >= 0 ? sigSpan.Slice(0, nul) : sigSpan;
            if (trimmed.SequenceEqual(ISSetupStreamSig)) isSetupStream = true;
            else if (trimmed.SequenceEqual(InstallShieldSig)) isSetupStream = false;
            else return false;

            type = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(16, 4));
            if (type > 4) return false;
            numFiles = BinaryPrimitives.ReadUInt16LittleEndian(hdr.Slice(14, 2));
            return true;
        }

        private static bool ProbeEncodedCatalog(Stream stream, long offset)
        {
            ushort numFiles;
            uint type;
            bool isSetupStream;
            if (!TryReadHeader(stream, offset, out numFiles, out type, out isSetupStream) || numFiles == 0)
                return false;

            long cursor = offset + 46;
            if (isSetupStream)
            {
                if (cursor + 24 > stream.Length) return false;
                Span<byte> prefix = stackalloc byte[24];
                stream.Position = cursor;
                if (ReadAvailable(stream, prefix) < 24) return false;
                uint nameLen = BinaryPrimitives.ReadUInt32LittleEndian(prefix.Slice(0, 4));
                if (nameLen == 0 || nameLen > 520) return false;
                long nameOffset = cursor + 24;
                if (type == 4)
                {
                    nameOffset += 24;
                }
                else if (type == 3 && nameOffset + 24 <= stream.Length)
                {
                    Span<byte> ft = stackalloc byte[24];
                    stream.Position = nameOffset;
                    if (ReadAvailable(stream, ft) == 24 && IsFileTimeBlock(ft)) nameOffset += 24;
                }
                if (nameOffset + nameLen > stream.Length) return false;
                Span<byte> nameBytes = stackalloc byte[(int)nameLen];
                stream.Position = nameOffset;
                if (ReadAvailable(stream, nameBytes) < (int)nameLen) return false;
                string fileName = Encoding.Unicode.GetString(nameBytes).TrimEnd('\0');
                long dataOffset = nameOffset + nameLen;
                uint fileLength = BinaryPrimitives.ReadUInt32LittleEndian(prefix.Slice(10, 4));
                return !string.IsNullOrWhiteSpace(fileName) && fileLength <= stream.Length - dataOffset;
            }
            else
            {
                if (cursor + OldAttributeSize > stream.Length) return false;
                Span<byte> attr = stackalloc byte[OldAttributeSize];
                stream.Position = cursor;
                if (ReadAvailable(stream, attr) < OldAttributeSize) return false;
                var nameSpan = attr.Slice(0, 260);
                int nul = nameSpan.IndexOf((byte)0);
                if (nul >= 0) nameSpan = nameSpan.Slice(0, nul);
                string fileName = Encoding.Default.GetString(nameSpan).TrimEnd('\0');
                uint fileLength = BinaryPrimitives.ReadUInt32LittleEndian(attr.Slice(268, 4));
                long dataOffset = cursor + OldAttributeSize;
                return !string.IsNullOrWhiteSpace(fileName) && fileLength <= stream.Length - dataOffset;
            }
        }

        private static bool IsFileTimeBlock(ReadOnlySpan<byte> bytes)
        {
            if (bytes.Length != 24) return false;
            for (int offset = 0; offset < 24; offset += 8)
            {
                long raw = BinaryPrimitives.ReadInt64LittleEndian(bytes.Slice(offset, 8));
                if (raw < 0) return false;
                try
                {
                    var dt = DateTime.FromFileTimeUtc(raw);
                    if (dt.Year < 1980 || dt.Year > 3000) return false;
                }
                catch
                {
                    return false;
                }
            }
            return true;
        }

        private static string ReadTextToken(Stream stream, ref long cursor, bool unicode, int maxCharacters)
        {
            int maxBytes = maxCharacters * (unicode ? 2 : 1);
            Span<byte> tokenBytes = stackalloc byte[maxBytes];
            int tokenLen = 0;
            Span<byte> chunk = stackalloc byte[256];

            long pos = cursor;
            long streamLen = stream.Length;
            bool doneToken = false;
            while (pos < streamLen && tokenLen < maxBytes && !doneToken)
            {
                int toRead = (int)Math.Min(chunk.Length, streamLen - pos);
                if (unicode && (toRead & 1) != 0 && toRead > 1) toRead--;
                stream.Position = pos;
                int read = ReadAvailable(stream, chunk.Slice(0, toRead));
                if (read <= 0) break;

                int consumed = 0;
                if (!unicode)
                {
                    while (consumed < read && tokenLen < maxBytes)
                    {
                        byte b = chunk[consumed++];
                        if (b >= 0x20 && b <= 0xFE)
                        {
                            tokenBytes[tokenLen++] = b;
                        }
                        else if (tokenLen > 0)
                        {
                            doneToken = true;
                            break;
                        }
                    }
                }
                else
                {
                    while (consumed + 1 < read && tokenLen < maxBytes)
                    {
                        byte b1 = chunk[consumed];
                        byte b2 = chunk[consumed + 1];
                        consumed += 2;
                        if ((b1 != 0 || b2 != 0) && !(b1 < 0x20 && b2 == 0))
                        {
                            tokenBytes[tokenLen++] = b1;
                            tokenBytes[tokenLen++] = b2;
                        }
                        else if (tokenLen > 0)
                        {
                            doneToken = true;
                            break;
                        }
                    }
                    if (!doneToken && consumed < read)
                    {
                        // Trailing single byte at EOF stops UTF-16 token loop
                        consumed = read;
                        doneToken = true;
                    }
                }
                pos += consumed;
            }

            // Skip separator/padding bytes
            while (pos < streamLen)
            {
                int toRead = (int)Math.Min(chunk.Length, streamLen - pos);
                if (unicode && (toRead & 1) != 0 && toRead > 1) toRead--;
                stream.Position = pos;
                int read = ReadAvailable(stream, chunk.Slice(0, toRead));
                if (read <= 0) break;

                int skipped = 0;
                bool foundPrintable = false;
                if (!unicode)
                {
                    while (skipped < read)
                    {
                        byte b = chunk[skipped];
                        if (b >= 0x20 && b <= 0xFE) { foundPrintable = true; break; }
                        skipped++;
                    }
                }
                else
                {
                    while (skipped < read)
                    {
                        byte b1 = chunk[skipped];
                        if (skipped + 1 >= read)
                        {
                            // Match original: ReadByte for b2 returns -1 (0 != -1), so break without advancing
                            foundPrintable = true;
                            break;
                        }
                        byte b2 = chunk[skipped + 1];
                        if (b1 >= 0x20 || b2 != 0) { foundPrintable = true; break; }
                        skipped += 2;
                    }
                }
                pos += skipped;
                if (foundPrintable) break;
            }

            cursor = pos;
            var collected = tokenBytes.Slice(0, tokenLen);
            if (unicode)
                return Encoding.Unicode.GetString(collected).TrimEnd('\0');
            int nul = collected.IndexOf((byte)0);
            if (nul >= 0) collected = collected.Slice(0, nul);
            return Encoding.Default.GetString(collected).TrimEnd('\0');
        }

        private static int ReadAvailable(Stream stream, byte[] buffer, int offset, int count)
        {
            int total = 0;
            while (total < count)
            {
                int read = stream.Read(buffer, offset + total, count - total);
                if (read <= 0) break;
                total += read;
            }
            return total;
        }

        private static int ReadAvailable(Stream stream, Span<byte> buffer)
        {
            int total = 0;
            while (total < buffer.Length)
            {
                int read = stream.Read(buffer.Slice(total));
                if (read <= 0) break;
                total += read;
            }
            return total;
        }

        private sealed class BoundedSliceStream : Stream
        {
            private readonly Stream source;
            private readonly long startOffset;
            private readonly long length;
            private long position;

            internal BoundedSliceStream(Stream source, long startOffset, long length)
            {
                this.source = source;
                this.startOffset = startOffset;
                this.length = length;
                position = 0;
            }

            public override bool CanRead => true;
            public override bool CanSeek => true;
            public override bool CanWrite => false;
            public override long Length => length;
            public override long Position
            {
                get => position;
                set
                {
                    if (value < 0 || value > length) throw new ArgumentOutOfRangeException(nameof(value));
                    position = value;
                }
            }

            public override int Read(byte[] buffer, int offset, int count)
            {
                return Read(buffer.AsSpan(offset, count));
            }

            public override int Read(Span<byte> buffer)
            {
                long remaining = length - position;
                if (remaining <= 0 || buffer.IsEmpty) return 0;
                int toRead = (int)Math.Min(buffer.Length, remaining);
                source.Position = startOffset + position;
                int read = source.Read(buffer.Slice(0, toRead));
                position += read;
                return read;
            }

            public override long Seek(long offset, SeekOrigin origin)
            {
                long target = origin == SeekOrigin.Begin ? offset :
                    origin == SeekOrigin.Current ? position + offset : length + offset;
                if (target < 0 || target > length) throw new IOException("Seek target is outside the bounded slice.");
                position = target;
                return position;
            }

            public override void Flush() { }
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        }
    }
}
