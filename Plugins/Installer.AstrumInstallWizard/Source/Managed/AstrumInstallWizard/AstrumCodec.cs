// SPDX-License-Identifier: Apache-2.0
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

namespace Dumplings.Installers.AstrumInstallWizard
{
    public sealed class AstrumVersionResourceEvidence
    {
        public string FileVersion { get; set; } = string.Empty;
        public int FileMajorPart { get; set; }
        public int FileMinorPart { get; set; }
        public int FileBuildPart { get; set; }
        public int FilePrivatePart { get; set; }
        public int LanguageId { get; set; }
        public int CodePage { get; set; }
        public uint RawTranslation { get; set; }
    }

    public sealed class AstrumInstallationItem
    {
        public int Index { get; set; }
        public string Name { get; set; } = string.Empty;
        public string Description { get; set; } = string.Empty;
        public uint Flags { get; set; }
        public bool Enabled { get; set; }
        public long ExpandedSize { get; set; }
        public long InstalledSize { get; set; }
        public uint[] ObservedValues { get; set; } = Array.Empty<uint>();
    }

    public sealed class AstrumFileRecord
    {
        public int Index { get; set; }
        public int InstallationItemIndex { get; set; }
        public long RecordOffset { get; set; }
        public string Path { get; set; } = string.Empty;
        public long NameOffset { get; set; }
        public long DataOffset { get; set; }
        public long CompressedSize { get; set; }
        public long ExpectedSize { get; set; }
        public string Compression { get; set; } = string.Empty;
        public uint Flags { get; set; }
        public uint Attributes { get; set; }
        public int OverwriteModeCode { get; set; }
        public int RegistrationPriority { get; set; }
        public AstrumVersionResourceEvidence VersionResourceEvidence { get; set; }
        public uint? ObservedDescriptorWord10 { get; set; }
        public uint? ConditionKind { get; set; }
        public long[] VolumeOffsets { get; set; } = Array.Empty<long>();
        public bool IsConditional { get; set; }
        public bool IsResourceFile { get; set; }
    }

    public static class AstrumCodec
    {
        private static readonly byte[] NameDecodeTable = BuildNameDecodeTable();
        private static readonly Encoding Ansi1252 = Encoding.GetEncoding(1252);

        private static byte[] BuildNameDecodeTable()
        {
            var table = new byte[256];
            for (int v = 0; v < 256; v++)
            {
                int part1 = (((v >> 4) & 4) | (v & 0x30)) >> 2;
                int part2 = ((v & 0x0C) | ((v << 4) & 0xFF)) << 2;
                int part3 = (v >> 6) & 2;
                table[v] = (byte)((part1 | part2 | part3) & 0xFF);
            }
            return table;
        }

        public static byte[] DecodeProtectedBlock(byte[] bytes)
        {
            if (bytes == null || bytes.Length < 10)
                throw new InvalidOperationException("The Astrum protected block is truncated.");

            int dataAndKeyLen = bytes.Length - 8;
            Span<byte> checksum = stackalloc byte[8];
            checksum.Clear();
            ref byte srcRef = ref MemoryMarshal.GetArrayDataReference(bytes);
            int i = 0;
            if (Vector256.IsHardwareAccelerated && dataAndKeyLen >= 32)
            {
                Vector256<byte> acc256 = Vector256<byte>.Zero;
                int limit32 = dataAndKeyLen - 32;
                for (; i <= limit32; i += 32)
                    acc256 += Vector256.LoadUnsafe(ref srcRef, (nuint)i);
                Vector128<byte> acc128 = acc256.GetLower() + acc256.GetUpper();
                for (int lane = 0; lane < 8; lane++)
                    checksum[lane] = (byte)(acc128.GetElement(lane) + acc128.GetElement(lane + 8));
            }
            if (Vector128.IsHardwareAccelerated && dataAndKeyLen - i >= 16)
            {
                Vector128<byte> acc128 = Vector128<byte>.Zero;
                int limit16 = dataAndKeyLen - 16;
                for (; i <= limit16; i += 16)
                    acc128 += Vector128.LoadUnsafe(ref srcRef, (nuint)i);
                for (int lane = 0; lane < 8; lane++)
                    checksum[lane] = (byte)(checksum[lane] + acc128.GetElement(lane) + acc128.GetElement(lane + 8));
            }
            for (; i < dataAndKeyLen; i++)
                checksum[i & 7] = (byte)(checksum[i & 7] + bytes[i]);

            for (int c = 0; c < 8; c++)
            {
                if (checksum[c] != bytes[dataAndKeyLen + c])
                    throw new InvalidOperationException("The Astrum protected block checksum is invalid.");
            }

            byte step = bytes[bytes.Length - 10];
            byte acc = bytes[bytes.Length - 9];
            int outLen = bytes.Length - 10;
            byte[] decoded = new byte[outLen];
            ref byte dstRef = ref MemoryMarshal.GetArrayDataReference(decoded);
            int j = 0;
            if (Vector256.IsHardwareAccelerated && outLen >= 32)
            {
                Span<byte> init = stackalloc byte[32];
                for (int k = 0; k < 32; k++) { acc = (byte)(acc + step); init[k] = acc; }
                Vector256<byte> accVec = Vector256.LoadUnsafe(ref MemoryMarshal.GetReference(init));
                Vector256<byte> strideVec = Vector256.Create(unchecked((byte)(32 * step)));
                int limit32 = outLen - 32;
                while (true)
                {
                    Vector256<byte> chunk = Vector256.LoadUnsafe(ref srcRef, (nuint)j);
                    Vector256.StoreUnsafe(chunk - accVec, ref dstRef, (nuint)j);
                    j += 32;
                    if (j > limit32) break;
                    accVec += strideVec;
                }
                acc = unchecked((byte)(bytes[bytes.Length - 9] + j * step));
            }
            if (Vector128.IsHardwareAccelerated && outLen - j >= 16)
            {
                Span<byte> init = stackalloc byte[16];
                for (int k = 0; k < 16; k++) { acc = (byte)(acc + step); init[k] = acc; }
                Vector128<byte> accVec = Vector128.LoadUnsafe(ref MemoryMarshal.GetReference(init));
                Vector128<byte> strideVec = Vector128.Create(unchecked((byte)(16 * step)));
                int limit16 = outLen - 16;
                while (true)
                {
                    Vector128<byte> chunk = Vector128.LoadUnsafe(ref srcRef, (nuint)j);
                    Vector128.StoreUnsafe(chunk - accVec, ref dstRef, (nuint)j);
                    j += 16;
                    if (j > limit16) break;
                    accVec += strideVec;
                }
                acc = unchecked((byte)(bytes[bytes.Length - 9] + j * step));
            }
            for (; j < outLen; j++)
            {
                acc = (byte)(acc + step);
                decoded[j] = (byte)(bytes[j] - acc);
            }
            return decoded;
        }

        public static string DecodeNameBytes(byte[] bytes)
        {
            if (bytes == null || bytes.Length == 0)
                return string.Empty;
            return DecodeNameSpan(bytes.AsSpan());
        }

        private static string DecodeNameSpan(ReadOnlySpan<byte> bytes)
        {
            int len = bytes.Length;
            byte[] table = NameDecodeTable;
            if (len <= 256)
            {
                Span<byte> dst = stackalloc byte[len];
                for (int i = 0; i < len; i++)
                    dst[i] = table[bytes[i]];
                return Ansi1252.GetString(dst);
            }
            byte[] rented = ArrayPool<byte>.Shared.Rent(len);
            try
            {
                Span<byte> dst = rented.AsSpan(0, len);
                for (int i = 0; i < len; i++)
                    dst[i] = table[bytes[i]];
                return Ansi1252.GetString(dst);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(rented);
            }
        }

        private static void ReadExact(Stream stream, long offset, Span<byte> buffer)
        {
            stream.Position = offset;
            int readTotal = 0;
            while (readTotal < buffer.Length)
            {
                int n = stream.Read(buffer.Slice(readTotal));
                if (n <= 0)
                    throw new EndOfStreamException("Unexpected end of Astrum stream.");
                readTotal += n;
            }
        }

        private static uint ReadUInt32At(Stream stream, long offset)
        {
            Span<byte> buf = stackalloc byte[4];
            ReadExact(stream, offset, buf);
            return BinaryPrimitives.ReadUInt32LittleEndian(buf);
        }

        private static bool RangeValid(long offset, long length, long limit)
        {
            return offset >= 0 && length >= 0 && offset <= limit && length <= (limit - offset);
        }

        private static int ReadRawConditionLength(Stream stream, long offset, uint kind, long limit, int maxConfigRecords, int maxStringBytes)
        {
            if (kind == 0)
                return 0;
            long cursor = offset;
            if (!RangeValid(cursor, 4, limit))
                throw new InvalidOperationException("The Astrum file condition extends beyond the catalog.");
            uint count = ReadUInt32At(stream, cursor);
            cursor += 4;
            if (count > (uint)maxConfigRecords)
                throw new InvalidOperationException("The Astrum file condition exceeds its term-count limit.");
            for (uint i = 0; i < count; i++)
            {
                for (int pass = 0; pass < 2; pass++)
                {
                    if (!RangeValid(cursor, 4, limit))
                        throw new InvalidOperationException("The Astrum file condition contains an invalid string range.");
                    uint len = ReadUInt32At(stream, cursor);
                    cursor += 4;
                    if (len > (uint)maxStringBytes || !RangeValid(cursor, len, limit))
                        throw new InvalidOperationException("The Astrum file condition contains an invalid string range.");
                    cursor += len;
                    if (pass == 0)
                        cursor += 4;
                }
            }
            if (cursor > limit)
                throw new InvalidOperationException("The Astrum file condition extends beyond the catalog.");
            return (int)(cursor - offset);
        }

        public static AstrumFileRecord[] ReadFileCatalog(
            Stream stream,
            long fileOffset,
            long footerOffset,
            int fileCount,
            int descriptorSize,
            int conditionWordIndex,
            int maxStringBytes,
            int maxConfigRecords)
        {
            var files = new AstrumFileRecord[fileCount];
            long offset = fileOffset;
            byte[] headerBuf = ArrayPool<byte>.Shared.Rent(descriptorSize);
            int wordCount = descriptorSize / 4;
            uint[] values = new uint[wordCount];
            Span<byte> prefix = stackalloc byte[2];

            try
            {
                Span<byte> headerSpan = headerBuf.AsSpan(0, descriptorSize);
                for (int index = 0; index < fileCount; index++)
                {
                    if (!RangeValid(offset, descriptorSize, footerOffset))
                        throw new InvalidOperationException($"The Astrum file descriptor {index} is truncated.");

                    ReadExact(stream, offset, headerSpan);
                    for (int f = 0; f < wordCount; f++)
                        values[f] = BinaryPrimitives.ReadUInt32LittleEndian(headerSpan.Slice(f * 4, 4));

                    long nameLength = values[11];
                    long volumeCount = values[12];
                    long dataLength = values[13];
                    if (nameLength <= 0 || nameLength > maxStringBytes || volumeCount > 4096)
                        throw new InvalidOperationException($"The Astrum file descriptor {index} has invalid variable fields.");

                    uint? conditionKind = conditionWordIndex >= 0 ? (uint?)values[conditionWordIndex] : null;
                    int conditionLength = conditionWordIndex >= 0
                        ? ReadRawConditionLength(stream, offset + descriptorSize, conditionKind.Value, footerOffset, maxConfigRecords, maxStringBytes)
                        : 0;

                    long nameOffset = offset + descriptorSize + conditionLength;
                    long volumeOffset = nameOffset + nameLength;
                    long dataOffset = volumeOffset + (volumeCount * 4);
                    if (!RangeValid(nameOffset, nameLength, footerOffset) ||
                        !RangeValid(volumeOffset, volumeCount * 4, footerOffset) ||
                        !RangeValid(dataOffset, dataLength, footerOffset))
                    {
                        throw new InvalidOperationException($"The Astrum file record {index} extends beyond the catalog.");
                    }

                    byte[] nameRented = ArrayPool<byte>.Shared.Rent((int)nameLength);
                    string path;
                    try
                    {
                        Span<byte> nameSpan = nameRented.AsSpan(0, (int)nameLength);
                        ReadExact(stream, nameOffset, nameSpan);
                        path = DecodeNameSpan(nameSpan);
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(nameRented);
                    }

                    if (string.IsNullOrWhiteSpace(path))
                        throw new InvalidOperationException($"The Astrum file record {index} has an empty destination path.");

                    long[] volumeOffsets;
                    if (volumeCount == 0)
                    {
                        volumeOffsets = Array.Empty<long>();
                    }
                    else
                    {
                        volumeOffsets = new long[volumeCount];
                        int volBytes = (int)(volumeCount * 4);
                        byte[] volRented = ArrayPool<byte>.Shared.Rent(volBytes);
                        try
                        {
                            Span<byte> volSpan = volRented.AsSpan(0, volBytes);
                            ReadExact(stream, volumeOffset, volSpan);
                            for (int v = 0; v < volumeCount; v++)
                                volumeOffsets[v] = BinaryPrimitives.ReadUInt32LittleEndian(volSpan.Slice(v * 4, 4));
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(volRented);
                        }
                    }

                    bool isGzip = false;
                    if (dataLength >= 2)
                    {
                        ReadExact(stream, dataOffset, prefix);
                        isGzip = prefix[0] == 0x1F && prefix[1] == 0x8B;
                    }
                    string compression = isGzip ? "GZip" : "Stored";
                    long expectedSize = (isGzip && dataLength >= 18)
                        ? ReadUInt32At(stream, dataOffset + dataLength - 4)
                        : dataLength;

                    bool hasVersion = values[8] != uint.MaxValue && values[9] != uint.MaxValue;
                    AstrumVersionResourceEvidence versionEv = null;
                    if (hasVersion)
                    {
                        int maj = (int)(values[8] >> 16);
                        int min = (int)(values[8] & 0xFFFF);
                        int bld = (int)(values[9] >> 16);
                        int prv = (int)(values[9] & 0xFFFF);
                        versionEv = new AstrumVersionResourceEvidence
                        {
                            FileVersion = $"{maj}.{min}.{bld}.{prv}",
                            FileMajorPart = maj,
                            FileMinorPart = min,
                            FileBuildPart = bld,
                            FilePrivatePart = prv,
                            LanguageId = (int)(values[10] & 0xFFFF),
                            CodePage = (int)(values[10] >> 16),
                            RawTranslation = values[10]
                        };
                    }

                    files[index] = new AstrumFileRecord
                    {
                        Index = index,
                        InstallationItemIndex = (int)values[0],
                        RecordOffset = offset,
                        Path = path,
                        NameOffset = nameOffset,
                        DataOffset = dataOffset,
                        CompressedSize = dataLength,
                        ExpectedSize = expectedSize,
                        Compression = compression,
                        Flags = values[2],
                        Attributes = values[3],
                        OverwriteModeCode = (int)((values[2] >> 12) & 0xF),
                        RegistrationPriority = (int)values[14],
                        VersionResourceEvidence = versionEv,
                        ObservedDescriptorWord10 = hasVersion ? (uint?)null : values[10],
                        ConditionKind = conditionKind,
                        VolumeOffsets = volumeOffsets,
                        IsConditional = conditionWordIndex >= 0 && conditionKind.Value != 0,
                        IsResourceFile = path.StartsWith("<ResourceDir>\\", StringComparison.OrdinalIgnoreCase)
                    };

                    offset = dataOffset + dataLength;
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(headerBuf);
            }

            if (offset != footerOffset)
                throw new InvalidOperationException("The Astrum file records do not consume the declared catalog and payload range.");

            return files;
        }

        public static AstrumInstallationItem[] ReadInstallationItems(
            Stream stream,
            long tableOffset,
            long tableSize,
            int itemCount,
            int maxStringBytes)
        {
            if (itemCount == 0)
                return Array.Empty<AstrumInstallationItem>();
            if (tableSize < 0 || tableSize > int.MaxValue)
                throw new InvalidOperationException("The Astrum installation-item table has an invalid size.");

            int byteCount = (int)tableSize;
            byte[] rented = ArrayPool<byte>.Shared.Rent(byteCount);
            try
            {
                Span<byte> bytes = rented.AsSpan(0, byteCount);
                ReadExact(stream, tableOffset, bytes);

                var items = new AstrumInstallationItem[itemCount];
                int offset = 0;
                for (int index = 0; index < itemCount; index++)
                {
                    if (offset > byteCount - 4)
                        throw new InvalidOperationException($"The Astrum UInt32 at offset {offset} is truncated.");
                    int nameLength = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset, 4));
                    offset += 4;
                    if (nameLength < 0 || nameLength > maxStringBytes || nameLength > byteCount - offset)
                        throw new InvalidOperationException("The Astrum installation-item name is truncated.");
                    string name = Ansi1252.GetString(bytes.Slice(offset, nameLength));
                    offset += nameLength;

                    if (offset > byteCount - 8)
                        throw new InvalidOperationException($"The Astrum UInt32 at offset {offset} is truncated.");
                    uint flags = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset, 4));
                    offset += 4;
                    int descLength = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset, 4));
                    offset += 4;
                    if (descLength < 0 || descLength > maxStringBytes || descLength > byteCount - offset)
                        throw new InvalidOperationException("The Astrum installation-item description is truncated.");
                    string description = Ansi1252.GetString(bytes.Slice(offset, descLength));
                    offset += descLength;

                    if (offset > byteCount - 20)
                        throw new InvalidOperationException("The Astrum installation-item totals are truncated.");
                    uint enabled = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset, 4));
                    uint expandedSize = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset + 4, 4));
                    uint observed1 = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset + 8, 4));
                    uint observed2 = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset + 12, 4));
                    uint installedSize = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(offset + 16, 4));
                    offset += 20;

                    items[index] = new AstrumInstallationItem
                    {
                        Index = index,
                        Name = name,
                        Description = description,
                        Flags = flags,
                        Enabled = enabled != 0,
                        ExpandedSize = expandedSize,
                        InstalledSize = installedSize,
                        ObservedValues = new[] { observed1, observed2 }
                    };
                }

                if (offset != byteCount)
                    throw new InvalidOperationException("The Astrum installation-item table contains trailing or unconsumed data.");

                return items;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(rented);
            }
        }

        private sealed class BoundedSliceStream : Stream
        {
            private readonly Stream _inner;
            private long _remaining;

            public BoundedSliceStream(Stream inner, long offset, long length)
            {
                _inner = inner;
                _inner.Position = offset;
                _remaining = length;
            }

            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => throw new NotSupportedException();
            public override long Position
            {
                get => throw new NotSupportedException();
                set => throw new NotSupportedException();
            }

            public override int Read(byte[] buffer, int offset, int count)
            {
                return Read(buffer.AsSpan(offset, count));
            }

            public override int Read(Span<byte> buffer)
            {
                if (_remaining <= 0)
                    return 0;
                int toRead = (int)Math.Min(buffer.Length, _remaining);
                int read = _inner.Read(buffer.Slice(0, toRead));
                _remaining -= read;
                return read;
            }

            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        }

        public static long ExportFileRecord(
            Stream stream,
            long dataOffset,
            long compressedSize,
            long expectedSize,
            bool isGzip,
            string destinationPath,
            long maximumBytes,
            string recordPath)
        {
            if (expectedSize > maximumBytes)
                throw new InvalidOperationException($"Astrum payload '{recordPath}' exceeds the remaining {maximumBytes}-byte output limit.");

            string parent = Path.GetDirectoryName(destinationPath);
            if (!string.IsNullOrEmpty(parent))
                Directory.CreateDirectory(parent);

            byte[] buffer = ArrayPool<byte>.Shared.Rent(65536);
            long written = 0;
            try
            {
                using var output = new FileStream(destinationPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536);
                if (isGzip)
                {
                    using var slice = new BoundedSliceStream(stream, dataOffset, compressedSize);
                    using var gzip = new GZipStream(slice, CompressionMode.Decompress, leaveOpen: true);
                    int n;
                    while ((n = gzip.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        written += n;
                        if (written > maximumBytes)
                            throw new InvalidOperationException($"Astrum payload '{recordPath}' exceeds the remaining {maximumBytes}-byte output limit.");
                        output.Write(buffer, 0, n);
                    }
                }
                else
                {
                    if (compressedSize > maximumBytes)
                        throw new InvalidOperationException($"Astrum payload '{recordPath}' exceeds the remaining {maximumBytes}-byte output limit.");
                    stream.Position = dataOffset;
                    long remaining = compressedSize;
                    while (remaining > 0)
                    {
                        int toRead = (int)Math.Min(buffer.Length, remaining);
                        int n = stream.Read(buffer, 0, toRead);
                        if (n <= 0)
                            throw new EndOfStreamException("Unexpected end of Astrum stream.");
                        output.Write(buffer, 0, n);
                        remaining -= n;
                        written += n;
                    }
                }
            }
            catch
            {
                try { if (File.Exists(destinationPath)) File.Delete(destinationPath); } catch { }
                throw;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }

            return written;
        }
    }
}
