// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;

namespace Dumplings.Installers.AKInstaller
{
    public sealed class AKZipEntry
    {
        public string Key { get; init; } = string.Empty;
        public long Length { get; init; }
        public long CompressedLength { get; init; }
        internal long LocalHeaderOffset { get; init; }
        internal ushort Flags { get; init; }
        internal ushort Method { get; init; }
        internal ushort DosTime { get; init; }
        internal uint Crc32 { get; init; }
        internal bool IsEncrypted => (Flags & 1) != 0;
    }

    public sealed class AKZipArchive : IDisposable
    {
        private const uint EocdSignature = 0x06054B50u;
        private const uint CentralHeaderSignature = 0x02014B50u;
        private const uint LegacyAkiCentralSignature = 0x02494B41u;
        private const uint LocalHeaderSignature = 0x04034B50u;

        private static readonly uint[] CrcTable0;
        private static readonly uint[] CrcTable1;
        private static readonly uint[] CrcTable2;
        private static readonly uint[] CrcTable3;
        private static readonly uint[] CrcTable4;
        private static readonly uint[] CrcTable5;
        private static readonly uint[] CrcTable6;
        private static readonly uint[] CrcTable7;
        private static readonly Encoding Cp437 = CreateCp437();

        private readonly FileStream _stream;
        private readonly long _archiveOffset;
        private readonly long _archiveEnd;
        private readonly long _baseOffset;
        private readonly byte[] _passwordBytes;
        private readonly bool _hasPassword;
        private bool _disposed;

        public AKZipEntry[] Entries { get; }
        public long ArchiveOffset => _archiveOffset;
        public long ArchiveLength => _archiveEnd - _archiveOffset;

        static AKZipArchive()
        {
            CrcTable0 = new uint[256];
            CrcTable1 = new uint[256];
            CrcTable2 = new uint[256];
            CrcTable3 = new uint[256];
            CrcTable4 = new uint[256];
            CrcTable5 = new uint[256];
            CrcTable6 = new uint[256];
            CrcTable7 = new uint[256];

            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int k = 0; k < 8; k++)
                    c = (c & 1u) != 0 ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
                CrcTable0[i] = c;
            }
            for (uint i = 0; i < 256; i++)
            {
                uint c = CrcTable0[i];
                CrcTable1[i] = (c >> 8) ^ CrcTable0[c & 0xFF];
                c = CrcTable1[i];
                CrcTable2[i] = (c >> 8) ^ CrcTable0[c & 0xFF];
                c = CrcTable2[i];
                CrcTable3[i] = (c >> 8) ^ CrcTable0[c & 0xFF];
                c = CrcTable3[i];
                CrcTable4[i] = (c >> 8) ^ CrcTable0[c & 0xFF];
                c = CrcTable4[i];
                CrcTable5[i] = (c >> 8) ^ CrcTable0[c & 0xFF];
                c = CrcTable5[i];
                CrcTable6[i] = (c >> 8) ^ CrcTable0[c & 0xFF];
                c = CrcTable6[i];
                CrcTable7[i] = (c >> 8) ^ CrcTable0[c & 0xFF];
            }
        }

        private static Encoding CreateCp437()
        {
            try
            {
                Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
                return Encoding.GetEncoding(437);
            }
            catch
            {
                return Encoding.UTF8;
            }
        }

        private AKZipArchive(
            FileStream stream,
            long archiveOffset,
            long archiveEnd,
            long baseOffset,
            byte[] passwordBytes,
            bool hasPassword,
            AKZipEntry[] entries)
        {
            _stream = stream;
            _archiveOffset = archiveOffset;
            _archiveEnd = archiveEnd;
            _baseOffset = baseOffset;
            _passwordBytes = passwordBytes;
            _hasPassword = hasPassword;
            Entries = entries;
        }

        /// <summary>
        /// Try to open a bounded single-disk standard ZIP range (Store/Deflate + optional ZipCrypto).
        /// Returns null when the archive uses ZIP64, spanned media, AES, or unsupported methods so
        /// the caller can fall back to SharpCompress.
        /// </summary>
        public static AKZipArchive TryOpen(
            string path,
            long offset,
            long length,
            string password,
            int maxEntries)
        {
            if (string.IsNullOrEmpty(path) || offset < 0 || length < 22)
                return null;

            FileStream stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            try
            {
                long archiveEnd = offset + length;
                if (archiveEnd > stream.Length)
                {
                    stream.Dispose();
                    return null;
                }

                int searchLen = (int)Math.Min(length, 65557L);
                long searchStart = archiveEnd - searchLen;
                byte[] tail = ArrayPool<byte>.Shared.Rent(searchLen);
                int eocdPos = -1;
                ushort entryCount = 0;
                uint cdSize = 0;
                uint cdOffset = 0;
                try
                {
                    ReadExact(stream, searchStart, tail.AsSpan(0, searchLen));
                    for (int i = searchLen - 22; i >= 0; i--)
                    {
                        if (BinaryPrimitives.ReadUInt32LittleEndian(tail.AsSpan(i, 4)) != EocdSignature)
                            continue;
                        ushort commentLen = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 20, 2));
                        if (i + 22 + commentLen != searchLen)
                            continue;
                        ushort diskNum = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 4, 2));
                        ushort cdDisk = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 6, 2));
                        ushort diskEntries = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 8, 2));
                        ushort totalEntries = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 10, 2));
                        uint size = BinaryPrimitives.ReadUInt32LittleEndian(tail.AsSpan(i + 12, 4));
                        uint off = BinaryPrimitives.ReadUInt32LittleEndian(tail.AsSpan(i + 16, 4));
                        if (diskNum != 0 || cdDisk != 0 || diskEntries != totalEntries
                            || totalEntries == 0xFFFF || size == 0xFFFFFFFFu || off == 0xFFFFFFFFu)
                        {
                            stream.Dispose();
                            return null;
                        }
                        eocdPos = i;
                        entryCount = totalEntries;
                        cdSize = size;
                        cdOffset = off;
                        break;
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(tail);
                }

                if (eocdPos < 0 || entryCount == 0 || entryCount > maxEntries)
                {
                    stream.Dispose();
                    return null;
                }

                long eocdAbs = searchStart + eocdPos;
                long cdAbsStart = eocdAbs - cdSize;
                if (cdAbsStart < offset || cdAbsStart + cdSize != eocdAbs)
                {
                    stream.Dispose();
                    return null;
                }
                if (cdSize == 0 || cdSize > MaxCentralDirectoryBytes || (long)entryCount * 46L > cdSize)
                {
                    stream.Dispose();
                    return null;
                }

                long baseOffset = (cdAbsStart - offset) - cdOffset;
                if (baseOffset < 0)
                {
                    stream.Dispose();
                    return null;
                }

                AKZipEntry[] entries = ParseCentralDirectory(
                    stream,
                    cdAbsStart,
                    (int)cdSize,
                    entryCount,
                    CentralHeaderSignature,
                    throwOnInvalid: false);
                if (entries == null)
                {
                    stream.Dispose();
                    return null;
                }

                byte[] pwBytes = password != null ? Encoding.UTF8.GetBytes(password) : Array.Empty<byte>();
                return new AKZipArchive(stream, offset, archiveEnd, baseOffset, pwBytes, password != null, entries);
            }
            catch
            {
                stream.Dispose();
                throw;
            }
        }

        /// <summary>
        /// Open an AKInstallerMSI historical AKI central-directory archive directly from the source PE
        /// without copying the archive to a temporary file. Throws InvalidDataException on malformed
        /// AKI records; returns null if no AKI central directory precedes archiveEnd.
        /// </summary>
        public static AKZipArchive OpenLegacyAki(
            string path,
            long archiveEnd,
            string password,
            int maxEntries,
            long maxArchiveLength)
        {
            if (string.IsNullOrEmpty(path) || archiveEnd < 22)
                return null;

            FileStream stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            try
            {
                if (archiveEnd > stream.Length)
                {
                    stream.Dispose();
                    return null;
                }

                int searchLen = (int)Math.Min(archiveEnd, 65557L);
                long searchStart = archiveEnd - searchLen;
                byte[] tail = ArrayPool<byte>.Shared.Rent(searchLen);
                long eocdAbs = -1;
                ushort entryCount = 0;
                uint cdSize = 0;
                uint cdOffset = 0;
                try
                {
                    ReadExact(stream, searchStart, tail.AsSpan(0, searchLen));
                    for (int i = searchLen - 22; i >= 0; i--)
                    {
                        if (BinaryPrimitives.ReadUInt32LittleEndian(tail.AsSpan(i, 4)) != EocdSignature)
                            continue;
                        ushort commentLen = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 20, 2));
                        if (i + 22 + commentLen != searchLen)
                            continue;
                        ushort diskNum = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 4, 2));
                        ushort cdDisk = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 6, 2));
                        if (diskNum != 0 || cdDisk != 0)
                            throw new InvalidDataException("Spanned AKInstallerMSI ZIP media is unsupported.");
                        ushort diskEntries = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 8, 2));
                        ushort totalEntries = BinaryPrimitives.ReadUInt16LittleEndian(tail.AsSpan(i + 10, 2));
                        if (totalEntries == 0 || totalEntries > maxEntries || diskEntries != totalEntries)
                            throw new InvalidDataException("The AKInstallerMSI ZIP entry count is invalid.");
                        cdSize = BinaryPrimitives.ReadUInt32LittleEndian(tail.AsSpan(i + 12, 4));
                        cdOffset = BinaryPrimitives.ReadUInt32LittleEndian(tail.AsSpan(i + 16, 4));
                        eocdAbs = searchStart + i;
                        entryCount = totalEntries;
                        break;
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(tail);
                }

                if (eocdAbs < 0)
                {
                    stream.Dispose();
                    return null;
                }

                long archiveOffset = eocdAbs - (long)cdSize - (long)cdOffset;
                long archiveLength = archiveEnd - archiveOffset;
                if (archiveOffset < 0 || archiveLength <= 0 || archiveLength > maxArchiveLength)
                    throw new InvalidDataException("The AKInstallerMSI historical ZIP range is invalid.");

                long cdAbsStart = archiveOffset + cdOffset;
                if (cdAbsStart < archiveOffset || cdAbsStart + cdSize != eocdAbs)
                    throw new InvalidDataException("The AKInstallerMSI historical central-directory range is inconsistent.");

                Span<byte> sig = stackalloc byte[4];
                ReadExact(stream, cdAbsStart, sig);
                if (BinaryPrimitives.ReadUInt32LittleEndian(sig) != LegacyAkiCentralSignature)
                {
                    stream.Dispose();
                    return null;
                }

                if (cdSize > MaxCentralDirectoryBytes)
                    throw new InvalidDataException("The AKInstallerMSI historical central directory exceeds the supported size limit.");
                if ((long)entryCount * 46L > cdSize)
                    throw new InvalidDataException("The AKInstallerMSI historical central-directory record is truncated.");

                AKZipEntry[] entries = ParseCentralDirectory(
                    stream,
                    cdAbsStart,
                    (int)cdSize,
                    entryCount,
                    LegacyAkiCentralSignature,
                    throwOnInvalid: true);

                byte[] pwBytes = password != null ? Encoding.UTF8.GetBytes(password) : Array.Empty<byte>();
                return new AKZipArchive(stream, archiveOffset, archiveEnd, 0, pwBytes, password != null, entries);
            }
            catch
            {
                stream.Dispose();
                throw;
            }
        }

        private const uint MaxCentralDirectoryBytes = 16u * 1024u * 1024u;

        private static AKZipEntry[] ParseCentralDirectory(
            FileStream stream,
            long cdAbsStart,
            int cdSize,
            int entryCount,
            uint expectedSignature,
            bool throwOnInvalid)
        {
            byte[] cdBuf = ArrayPool<byte>.Shared.Rent(cdSize);
            try
            {
                ReadExact(stream, cdAbsStart, cdBuf.AsSpan(0, cdSize));
                var entries = new List<AKZipEntry>(entryCount);
                int cursor = 0;

                for (int i = 0; i < entryCount; i++)
                {
                    if (cursor + 46 > cdSize)
                    {
                        if (throwOnInvalid)
                            throw new InvalidDataException("The AKInstallerMSI historical central-directory record is truncated.");
                        return null;
                    }

                    ReadOnlySpan<byte> hdr = cdBuf.AsSpan(cursor, 46);
                    if (BinaryPrimitives.ReadUInt32LittleEndian(hdr) != expectedSignature)
                    {
                        if (throwOnInvalid)
                            throw new InvalidDataException("The AKInstallerMSI historical central-directory signature is invalid.");
                        return null;
                    }

                    ushort flags = BinaryPrimitives.ReadUInt16LittleEndian(hdr.Slice(8, 2));
                    ushort method = BinaryPrimitives.ReadUInt16LittleEndian(hdr.Slice(10, 2));
                    ushort dosTime = BinaryPrimitives.ReadUInt16LittleEndian(hdr.Slice(12, 2));
                    uint crc32 = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(16, 4));
                    uint compSize = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(20, 4));
                    uint uncompSize = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(24, 4));
                    ushort nameLen = BinaryPrimitives.ReadUInt16LittleEndian(hdr.Slice(28, 2));
                    ushort extraLen = BinaryPrimitives.ReadUInt16LittleEndian(hdr.Slice(30, 2));
                    ushort commentLen = BinaryPrimitives.ReadUInt16LittleEndian(hdr.Slice(32, 2));
                    uint localOffset = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(42, 4));

                    if (cursor + 46 + nameLen + extraLen + commentLen > cdSize)
                    {
                        if (throwOnInvalid)
                            throw new InvalidDataException("The AKInstallerMSI historical central-directory record is truncated.");
                        return null;
                    }

                    if ((flags & 0x0040) != 0 || (method != 0 && method != 8)
                        || compSize == 0xFFFFFFFFu || uncompSize == 0xFFFFFFFFu || localOffset == 0xFFFFFFFFu)
                    {
                        if (throwOnInvalid)
                            throw new InvalidDataException("Unsupported compression or ZIP64 entry in AKInstaller archive.");
                        return null;
                    }

                    Encoding nameEnc = (flags & 0x0800) != 0 ? Encoding.UTF8 : Cp437;
                    string key = nameEnc.GetString(cdBuf, cursor + 46, nameLen);
                    cursor += 46 + nameLen + extraLen + commentLen;

                    if (uncompSize == 0 && (key.EndsWith('/') || key.EndsWith('\\')))
                        continue;

                    entries.Add(new AKZipEntry
                    {
                        Key = key,
                        Length = uncompSize,
                        CompressedLength = compSize,
                        LocalHeaderOffset = localOffset,
                        Flags = flags,
                        Method = method,
                        DosTime = dosTime,
                        Crc32 = crc32
                    });
                }

                if (cursor != cdSize)
                {
                    if (throwOnInvalid)
                        throw new InvalidDataException("The AKInstallerMSI historical central-directory records do not consume the declared range.");
                    return null;
                }

                return entries.ToArray();
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(cdBuf);
            }
        }

        public byte[] ReadEntryBytes(AKZipEntry entry, long maxBytes)
        {
            ThrowIfDisposed();
            if (entry == null) throw new ArgumentNullException(nameof(entry));
            if (entry.Length > maxBytes)
                throw new InvalidDataException($"The archive entry '{entry.Key}' exceeds the {maxBytes}-byte output limit.");
            using var ms = new MemoryStream((int)Math.Min(entry.Length, int.MaxValue));
            DecodeEntryToStream(entry, ms, maxBytes);
            return ms.ToArray();
        }

        public string ReadEntryText(AKZipEntry entry, long maxBytes, Encoding encoding)
        {
            byte[] bytes = ReadEntryBytes(entry, maxBytes);
            using var ms = new MemoryStream(bytes, writable: false);
            using var reader = new StreamReader(ms, encoding ?? Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
            return reader.ReadToEnd();
        }

        public long ExtractEntryToFile(AKZipEntry entry, string destinationPath, long maxBytes)
        {
            ThrowIfDisposed();
            if (entry == null) throw new ArgumentNullException(nameof(entry));
            if (entry.Length > maxBytes)
                throw new InvalidDataException($"The archive entry '{entry.Key}' exceeds the {maxBytes}-byte output limit.");

            string parent = Path.GetDirectoryName(destinationPath);
            if (!string.IsNullOrEmpty(parent))
                Directory.CreateDirectory(parent);

            FileStream output = null;
            try
            {
                output = new FileStream(destinationPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536);
                long written = DecodeEntryToStream(entry, output, maxBytes);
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
        }

        private long DecodeEntryToStream(AKZipEntry entry, Stream output, long maxBytes)
        {
            long localAbs = _archiveOffset + _baseOffset + entry.LocalHeaderOffset;
            if (localAbs < _archiveOffset || localAbs + 30 > _archiveEnd)
                throw new InvalidDataException($"The local header for '{entry.Key}' is outside the archive range.");

            Span<byte> localHdr = stackalloc byte[30];
            ReadExact(_stream, localAbs, localHdr);
            if (BinaryPrimitives.ReadUInt32LittleEndian(localHdr) != LocalHeaderSignature)
                throw new InvalidDataException($"The local header signature for '{entry.Key}' is invalid.");

            ushort nameLen = BinaryPrimitives.ReadUInt16LittleEndian(localHdr.Slice(26, 2));
            ushort extraLen = BinaryPrimitives.ReadUInt16LittleEndian(localHdr.Slice(28, 2));
            long dataOffset = localAbs + 30L + nameLen + extraLen;
            if (dataOffset + entry.CompressedLength > _archiveEnd)
                throw new InvalidDataException($"The payload range for '{entry.Key}' exceeds the archive bounds.");

            long payloadOffset = dataOffset;
            long payloadLength = entry.CompressedLength;
            uint k0 = 0, k1 = 0, k2 = 0;

            if (entry.IsEncrypted)
            {
                if (!_hasPassword)
                    throw new InvalidDataException($"The encrypted entry '{entry.Key}' requires a password.");
                if (payloadLength < 12)
                    throw new InvalidDataException($"The encrypted entry '{entry.Key}' is truncated.");

                InitZipCryptoKeys(_passwordBytes, out k0, out k1, out k2);
                Span<byte> encHeader = stackalloc byte[12];
                ReadExact(_stream, payloadOffset, encHeader);
                DecryptZipCrypto(encHeader, ref k0, ref k1, ref k2);

                byte expectedCheck = (entry.Flags & 8) != 0
                    ? (byte)(entry.DosTime >> 8)
                    : (byte)(entry.Crc32 >> 24);
                if (encHeader[11] != expectedCheck)
                    throw new InvalidDataException($"The password check failed for '{entry.Key}'.");

                payloadOffset += 12;
                payloadLength -= 12;
            }

            _stream.Seek(payloadOffset, SeekOrigin.Begin);
            byte[] buf = ArrayPool<byte>.Shared.Rent(65536);
            try
            {
                uint crc = 0xFFFFFFFFu;
                long totalWritten = 0;

                if (entry.Method == 0)
                {
                    if (payloadLength != entry.Length)
                        throw new InvalidDataException($"Stored entry '{entry.Key}' length does not match its declared size.");
                    long remaining = payloadLength;
                    while (remaining > 0)
                    {
                        int toRead = (int)Math.Min(buf.Length, remaining);
                        int read = _stream.Read(buf, 0, toRead);
                        if (read == 0)
                            throw new EndOfStreamException($"Archive entry '{entry.Key}' is truncated.");
                        Span<byte> chunk = buf.AsSpan(0, read);
                        if (entry.IsEncrypted)
                            DecryptZipCrypto(chunk, ref k0, ref k1, ref k2);
                        totalWritten += read;
                        if (totalWritten > maxBytes)
                            throw new InvalidDataException($"Archive entry '{entry.Key}' exceeds the {maxBytes}-byte output limit.");
                        crc = UpdateCrc32(crc, chunk);
                        output.Write(chunk);
                        remaining -= read;
                    }
                }
                else
                {
                    using Stream sourceStream = entry.IsEncrypted
                        ? new ZipCryptoRangeStream(_stream, payloadLength, k0, k1, k2)
                        : new BoundedSliceStream(_stream, payloadLength);
                    using var deflate = new DeflateStream(sourceStream, CompressionMode.Decompress, leaveOpen: true);
                    int read;
                    while ((read = deflate.Read(buf, 0, buf.Length)) > 0)
                    {
                        totalWritten += read;
                        if (totalWritten > maxBytes)
                            throw new InvalidDataException($"Archive entry '{entry.Key}' exceeds the {maxBytes}-byte output limit.");
                        ReadOnlySpan<byte> chunk = buf.AsSpan(0, read);
                        crc = UpdateCrc32(crc, chunk);
                        output.Write(chunk);
                    }
                }

                if (totalWritten != entry.Length)
                    throw new InvalidDataException($"Archive entry '{entry.Key}' expanded to {totalWritten} bytes instead of {entry.Length}.");
                uint actualCrc = ~crc;
                if (actualCrc != entry.Crc32)
                    throw new InvalidDataException($"Archive entry '{entry.Key}' failed its CRC32 check.");
                return totalWritten;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buf);
            }
        }

        private static void InitZipCryptoKeys(byte[] password, out uint k0, out uint k1, out uint k2)
        {
            k0 = 0x12345678u;
            k1 = 0x23456789u;
            k2 = 0x34567890u;
            for (int i = 0; i < password.Length; i++)
            {
                byte b = password[i];
                k0 = CrcTable0[(k0 ^ b) & 0xFF] ^ (k0 >> 8);
                k1 = (k1 + (k0 & 0xFF)) * 134775813u + 1u;
                k2 = CrcTable0[(k2 ^ (k1 >> 24)) & 0xFF] ^ (k2 >> 8);
            }
        }

        internal static void DecryptZipCrypto(Span<byte> data, ref uint k0, ref uint k1, ref uint k2)
        {
            uint[] t0 = CrcTable0;
            uint key0 = k0;
            uint key1 = k1;
            uint key2 = k2;
            for (int i = 0; i < data.Length; i++)
            {
                uint temp = (key2 | 2u) & 0xFFFFu;
                byte b = (byte)(data[i] ^ (byte)((temp * (temp ^ 1u)) >> 8));
                data[i] = b;
                key0 = t0[(key0 ^ b) & 0xFF] ^ (key0 >> 8);
                key1 = (key1 + (key0 & 0xFF)) * 134775813u + 1u;
                key2 = t0[(key2 ^ (key1 >> 24)) & 0xFF] ^ (key2 >> 8);
            }
            k0 = key0;
            k1 = key1;
            k2 = key2;
        }

        private static uint UpdateCrc32(uint crc, ReadOnlySpan<byte> data)
        {
            int i = 0;
            int len = data.Length;
            uint[] t0 = CrcTable0, t1 = CrcTable1, t2 = CrcTable2, t3 = CrcTable3;
            uint[] t4 = CrcTable4, t5 = CrcTable5, t6 = CrcTable6, t7 = CrcTable7;

            while (i + 8 <= len)
            {
                uint one = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(i, 4)) ^ crc;
                uint two = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(i + 4, 4));
                crc = t7[one & 0xFF]
                    ^ t6[(one >> 8) & 0xFF]
                    ^ t5[(one >> 16) & 0xFF]
                    ^ t4[one >> 24]
                    ^ t3[two & 0xFF]
                    ^ t2[(two >> 8) & 0xFF]
                    ^ t1[(two >> 16) & 0xFF]
                    ^ t0[two >> 24];
                i += 8;
            }
            while (i < len)
            {
                crc = t0[(crc ^ data[i++]) & 0xFF] ^ (crc >> 8);
            }
            return crc;
        }

        private static void ReadExact(FileStream stream, long offset, Span<byte> destination)
        {
            stream.Seek(offset, SeekOrigin.Begin);
            int total = 0;
            while (total < destination.Length)
            {
                int read = stream.Read(destination.Slice(total));
                if (read == 0)
                    throw new EndOfStreamException("Unexpected end of archive stream.");
                total += read;
            }
        }

        private void ThrowIfDisposed()
        {
            if (_disposed)
                throw new ObjectDisposedException(nameof(AKZipArchive));
        }

        public void Dispose()
        {
            if (!_disposed)
            {
                _disposed = true;
                _stream.Dispose();
            }
        }

        private sealed class BoundedSliceStream : Stream
        {
            private readonly Stream _inner;
            private long _remaining;

            public BoundedSliceStream(Stream inner, long length)
            {
                _inner = inner;
                _remaining = length;
            }

            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => throw new NotSupportedException();
            public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

            public override int Read(byte[] buffer, int offset, int count)
            {
                if (_remaining <= 0) return 0;
                int allowed = (int)Math.Min(count, _remaining);
                int read = _inner.Read(buffer, offset, allowed);
                _remaining -= read;
                return read;
            }

            public override int Read(Span<byte> buffer)
            {
                if (_remaining <= 0) return 0;
                int allowed = (int)Math.Min(buffer.Length, _remaining);
                int read = _inner.Read(buffer.Slice(0, allowed));
                _remaining -= read;
                return read;
            }

            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        }

        private sealed class ZipCryptoRangeStream : Stream
        {
            private readonly Stream _inner;
            private long _remaining;
            private uint _k0;
            private uint _k1;
            private uint _k2;

            public ZipCryptoRangeStream(Stream inner, long length, uint k0, uint k1, uint k2)
            {
                _inner = inner;
                _remaining = length;
                _k0 = k0;
                _k1 = k1;
                _k2 = k2;
            }

            public override bool CanRead => true;
            public override bool CanSeek => false;
            public override bool CanWrite => false;
            public override long Length => throw new NotSupportedException();
            public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

            public override int Read(byte[] buffer, int offset, int count)
            {
                if (_remaining <= 0) return 0;
                int allowed = (int)Math.Min(count, _remaining);
                int read = _inner.Read(buffer, offset, allowed);
                if (read > 0)
                {
                    _remaining -= read;
                    DecryptZipCrypto(buffer.AsSpan(offset, read), ref _k0, ref _k1, ref _k2);
                }
                return read;
            }

            public override int Read(Span<byte> buffer)
            {
                if (_remaining <= 0) return 0;
                int allowed = (int)Math.Min(buffer.Length, _remaining);
                int read = _inner.Read(buffer.Slice(0, allowed));
                if (read > 0)
                {
                    _remaining -= read;
                    DecryptZipCrypto(buffer.Slice(0, read), ref _k0, ref _k1, ref _k2);
                }
                return read;
            }

            public override void Flush() { }
            public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
            public override void SetLength(long value) => throw new NotSupportedException();
            public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        }
    }
}
