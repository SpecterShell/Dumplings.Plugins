// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.IO;
using System.Text;
using System.Text.Unicode;

namespace Dumplings.InstallerInfrastructure
{
    // PKWARE APPNOTE 4.3.7, 4.3.9, 4.3.12, 4.3.14-16 and 4.5.3.
    public sealed class ZipStoredMember
    {
        private const int LocalSize = 30, CentralSize = 46, EndSize = 22, LocatorSize = 20, Zip64EndSize = 56;
        private const int MaximumEntries = 16384, MaximumDirectoryBytes = 4 * 1024 * 1024;
        private const int DescriptorFlag = 0x0008, Utf8Flag = 0x0800;
        private static readonly Encoding NameEncoding = new UTF8Encoding(false, true);

        public string Name { get; private set; }
        public long Offset { get; private set; }
        public long Length { get; private set; }
        public uint Crc32 { get; private set; }
        public bool UsesZip64Footer { get; private set; }

        private static ushort U16(ReadOnlySpan<byte> b, int p) => BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(p, 2));
        private static uint U32(ReadOnlySpan<byte> b, int p) => BinaryPrimitives.ReadUInt32LittleEndian(b.Slice(p, 4));
        private static ulong U64(ReadOnlySpan<byte> b, int p) => BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(p, 8));

        private static void ReadAtInto(Stream source, long offset, Span<byte> destination)
        {
            if (offset < 0 || destination.Length > source.Length - offset)
                throw new InvalidDataException("A ZIP record exceeds the source range.");
            if (source.Position != offset) source.Position = offset;
            source.ReadExactly(destination);
        }

        private static (long Offset, int Size, int Count, bool Zip64) ReadDirectoryLocation(Stream source)
        {
            int tailSize = (int)Math.Min(EndSize + ushort.MaxValue, source.Length);
            long tailOffset = source.Length - tailSize;
            byte[] tailBuf = ArrayPool<byte>.Shared.Rent(Math.Max(1, tailSize));
            try
            {
                ReadOnlySpan<byte> tail = tailBuf.AsSpan(0, tailSize);
                ReadAtInto(source, tailOffset, tailBuf.AsSpan(0, tailSize));
                ReadOnlySpan<byte> eocdSig = new byte[] { 0x50, 0x4B, 0x05, 0x06 };
                int end = -1;
                int searchLen = tailSize - EndSize + 4;
                while (searchLen >= 4)
                {
                    int found = tail.Slice(0, searchLen).LastIndexOf(eocdSig);
                    if (found < 0) break;
                    if (found + EndSize + U16(tail, found + 20) == tailSize)
                    {
                        if (end >= 0)
                            throw new InvalidDataException("Ambiguous ZIP end record.");
                        end = found;
                    }
                    searchLen = found + 3;
                }
                if (end < 0)
                    throw new InvalidDataException("Missing ZIP end record.");

                ushort disk = U16(tail, end + 4), startDisk = U16(tail, end + 6);
                ushort diskCount = U16(tail, end + 8), totalCount = U16(tail, end + 10);
                uint size32 = U32(tail, end + 12), offset32 = U32(tail, end + 16);
                long directoryEnd = tailOffset + end;
                ulong count = totalCount, size = size32, offset = offset32;
                bool sentinel = disk == ushort.MaxValue || startDisk == ushort.MaxValue ||
                    diskCount == ushort.MaxValue || totalCount == ushort.MaxValue || size32 == uint.MaxValue || offset32 == uint.MaxValue;
                bool zip64 = false;
                Span<byte> locator = stackalloc byte[LocatorSize];
                Span<byte> record = stackalloc byte[Zip64EndSize];
                // A classic directory that ends exactly at the EOCD cannot contain a ZIP64 footer.
                // Otherwise only accept a locator immediately preceding the classic EOCD.
                if (sentinel || offset + size != (ulong)directoryEnd)
                {
                    long locatorOffset = directoryEnd - LocatorSize;
                    if (locatorOffset < 0)
                        throw new InvalidDataException("Missing ZIP64 locator or inconsistent ZIP directory end.");
                    if (end >= LocatorSize) tail.Slice(end - LocatorSize, LocatorSize).CopyTo(locator);
                    else ReadAtInto(source, locatorOffset, locator);
                    if (U32(locator, 0) != 0x07064b50)
                        throw new InvalidDataException("Missing ZIP64 locator or inconsistent ZIP directory end.");
                    if (U32(locator, 4) != 0 || U32(locator, 16) != 1 ||
                        (disk != 0 && disk != ushort.MaxValue) || (startDisk != 0 && startDisk != ushort.MaxValue))
                        throw new NotSupportedException("Split ZIP archives are not supported.");
                    ulong zip64Offset = U64(locator, 8);
                    if (locatorOffset < Zip64EndSize || zip64Offset > (ulong)(locatorOffset - Zip64EndSize))
                        throw new InvalidDataException("The ZIP64 end record is outside the footer range.");
                    if (zip64Offset >= (ulong)tailOffset) tail.Slice((int)(zip64Offset - (ulong)tailOffset), Zip64EndSize).CopyTo(record);
                    else ReadAtInto(source, (long)zip64Offset, record);
                    if (U32(record, 0) != 0x06064b50 || U64(record, 4) != (ulong)locatorOffset - zip64Offset - 12)
                        throw new InvalidDataException("Invalid ZIP64 end record or length.");
                    if (U64(record, 4) != Zip64EndSize - 12)
                        throw new NotSupportedException("ZIP64 extensible footer data is not supported.");
                    if (U32(record, 16) != 0 || U32(record, 20) != 0 || U64(record, 24) != U64(record, 32))
                        throw new NotSupportedException("Split ZIP archives are not supported.");
                    count = U64(record, 32);
                    size = U64(record, 40);
                    offset = U64(record, 48);
                    if ((diskCount != ushort.MaxValue && diskCount != count) || (totalCount != ushort.MaxValue && totalCount != count) ||
                        (size32 != uint.MaxValue && size32 != size) || (offset32 != uint.MaxValue && offset32 != offset))
                        throw new InvalidDataException("The classic and ZIP64 end records disagree.");
                    directoryEnd = (long)zip64Offset;
                    zip64 = true;
                }
                else if (disk != 0 || startDisk != 0 || diskCount != totalCount)
                    throw new NotSupportedException("Split ZIP archives are not supported.");

                if (offset > (ulong)directoryEnd || size != (ulong)directoryEnd - offset)
                    throw new InvalidDataException("The ZIP directory does not end at the footer.");
                if (count > MaximumEntries || size > MaximumDirectoryBytes)
                    throw new NotSupportedException("The ZIP directory exceeds the entry or byte limit.");
                if (size < count * CentralSize)
                    throw new InvalidDataException("The ZIP directory is too short for its entry count.");
                return ((long)offset, (int)size, (int)count, zip64);
            }
            finally { ArrayPool<byte>.Shared.Return(tailBuf); }
        }

        private static void CheckExtra(ReadOnlySpan<byte> extra)
        {
            while (!extra.IsEmpty)
            {
                if (extra.Length < 4 || U16(extra, 2) > extra.Length - 4)
                    throw new InvalidDataException("Truncated ZIP extra field.");
                if (U16(extra, 0) == 1)
                    throw new NotSupportedException("ZIP64 member fields are not supported.");
                if (U16(extra, 0) == 0x7075)
                    throw new NotSupportedException("Alternate Unicode ZIP paths are not supported.");
                extra = extra.Slice(4 + U16(extra, 2));
            }
        }

        private static bool DescriptorMatches(ReadOnlySpan<byte> b, bool zip64, uint crc, uint length) =>
            U32(b, 0) == crc && (zip64 ? U64(b, 4) == length && U64(b, 12) == length
                                      : U32(b, 4) == length && U32(b, 8) == length);

        public static ZipStoredMember Find(Stream source, string name)
        {
            if (!source.CanRead || !source.CanSeek)
                throw new ArgumentException("Expected a readable, seekable ZIP.", nameof(source));
            if (string.IsNullOrWhiteSpace(name) || name.Contains('\\') || name.Contains(':') || name.Contains('\0') ||
                Array.Exists(name.Split('/'), part => part.Length == 0 || part == "." || part == ".."))
                throw new ArgumentException("Expected an exact relative ZIP file path separated by slashes.", nameof(name));

            var directory = ReadDirectoryLocation(source);
            byte[] dirBuf = ArrayPool<byte>.Shared.Rent(Math.Max(1, directory.Size));
            long[] offsets = ArrayPool<long>.Shared.Rent(Math.Max(1, directory.Count));
            try
            {
                ReadAtInto(source, directory.Offset, dirBuf.AsSpan(0, directory.Size));
                ReadOnlySpan<byte> bytes = dirBuf.AsSpan(0, directory.Size);
                ReadOnlySpan<byte> selected = default;
                int aliases = 0;
                bool targetIsAscii = true;
                for (int c = 0; c < name.Length; c++)
                    if (name[c] > 0x7F) { targetIsAscii = false; break; }
                byte[] targetUtf8 = NameEncoding.GetBytes(name);

                for (int i = 0; i < directory.Count; i++)
                {
                    if (bytes.Length < CentralSize || U32(bytes, 0) != 0x02014b50)
                        throw new InvalidDataException("Invalid ZIP directory entry.");
                    int nameSize = U16(bytes, 28), extraSize = U16(bytes, 30);
                    int recordSize = CentralSize + nameSize + extraSize + U16(bytes, 32);
                    if (nameSize == 0 || recordSize > bytes.Length)
                        throw new InvalidDataException("Invalid ZIP directory entry length.");
                    long local = U32(bytes, 42);
                    if (local == uint.MaxValue || U32(bytes, 20) == uint.MaxValue || U32(bytes, 24) == uint.MaxValue || U16(bytes, 34) == ushort.MaxValue)
                        throw new NotSupportedException("ZIP64 member fields are not supported.");
                    if (U16(bytes, 34) != 0)
                        throw new NotSupportedException("Split ZIP archives are not supported.");
                    if (local > directory.Offset - LocalSize)
                        throw new InvalidDataException("A ZIP local header exceeds the file area.");
                    offsets[i] = local;
                    ReadOnlySpan<byte> entryName = bytes.Slice(CentralSize, nameSize);
                    CheckExtra(bytes.Slice(CentralSize + nameSize, extraSize));
                    bool hasNonAscii = entryName.IndexOfAnyInRange((byte)128, (byte)255) >= 0;
                    if ((U16(bytes, 8) & Utf8Flag) == 0 && hasNonAscii)
                        throw new NotSupportedException("Non-ASCII ZIP names require the UTF-8 flag.");
                    if (entryName.Contains((byte)0))
                        throw new InvalidDataException("A ZIP directory name contains a NUL.");
                    if (hasNonAscii && !Utf8.IsValid(entryName))
                        throw new InvalidDataException("A ZIP directory name is not valid UTF-8.");

                    if (targetIsAscii && !hasNonAscii)
                    {
                        // Fast zero-allocation ASCII comparison.
                        if (entryName.Length == targetUtf8.Length)
                        {
                            if (entryName.SequenceEqual(targetUtf8))
                            {
                                if (++aliases > 1) throw new InvalidDataException("Ambiguous ZIP member path.");
                                selected = bytes.Slice(0, recordSize);
                            }
                            else if (EqualsAsciiIgnoreCase(entryName, targetUtf8))
                            {
                                if (++aliases > 1) throw new InvalidDataException("Ambiguous ZIP member path.");
                            }
                        }
                    }
                    else
                    {
                        string candidate;
                        try { candidate = NameEncoding.GetString(entryName); }
                        catch (DecoderFallbackException e) { throw new InvalidDataException("A ZIP directory name is not valid UTF-8.", e); }
                        if (string.Equals(candidate, name, StringComparison.OrdinalIgnoreCase) && ++aliases > 1)
                            throw new InvalidDataException("Ambiguous ZIP member path.");
                        if (string.Equals(candidate, name, StringComparison.Ordinal))
                            selected = bytes.Slice(0, recordSize);
                    }
                    bytes = bytes.Slice(recordSize);
                }
                if (!bytes.IsEmpty)
                    throw new InvalidDataException("Unexpected data in ZIP directory.");
                if (selected.IsEmpty)
                    throw new FileNotFoundException("Exact ZIP member not found.", name);

                return ReadMember(source, name, directory.Offset, directory.Zip64, selected, offsets.AsSpan(0, directory.Count));
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(dirBuf);
                ArrayPool<long>.Shared.Return(offsets);
            }
        }

        private static bool EqualsAsciiIgnoreCase(ReadOnlySpan<byte> left, ReadOnlySpan<byte> right)
        {
            if (left.Length != right.Length) return false;
            for (int i = 0; i < left.Length; i++)
            {
                byte a = left[i], b = right[i];
                if (a == b) continue;
                if ((a | 0x20) == (b | 0x20) && ((uint)((a | 0x20) - 'a') <= ('z' - 'a'))) continue;
                return false;
            }
            return true;
        }

        private static ZipStoredMember ReadMember(Stream source, string name, long directory, bool zip64, ReadOnlySpan<byte> selected, ReadOnlySpan<long> offsets)
        {
            int flags = U16(selected, 8);
            if (U16(selected, 10) != 0 || (flags & ~(Utf8Flag | DescriptorFlag)) != 0)
                throw new NotSupportedException("Only unencrypted stored ZIP members are supported.");
            uint crc = U32(selected, 16), length = U32(selected, 20);
            if (length != U32(selected, 24))
                throw new InvalidDataException("Stored ZIP member sizes disagree.");
            long local = U32(selected, 42), boundary = directory;
            int references = 0;
            for (int i = 0; i < offsets.Length; i++)
            {
                long p = offsets[i];
                if (p == local && ++references > 1)
                    throw new InvalidDataException("Multiple ZIP entries point to the selected local header.");
                if (p > local && p < boundary)
                    boundary = p;
            }
            if (local > boundary - LocalSize)
                throw new InvalidDataException("The selected ZIP local header overlaps another member.");
            Span<byte> header = stackalloc byte[LocalSize];
            ReadAtInto(source, local, header);
            int nameSize = U16(header, 26), extraSize = U16(header, 28);
            long data = local + LocalSize + nameSize + extraSize;
            if (U32(header, 0) != 0x04034b50 || U16(header, 6) != flags || U16(header, 8) != 0 ||
                nameSize != U16(selected, 28) || data > boundary || length > boundary - data)
                throw new InvalidDataException("The ZIP local header or member range disagrees with the directory.");
            int variableSize = nameSize + extraSize;
            byte[] varRented = variableSize > 512 ? ArrayPool<byte>.Shared.Rent(variableSize) : null;
            try
            {
                Span<byte> variable = varRented != null ? varRented.AsSpan(0, variableSize) : stackalloc byte[variableSize];
                ReadAtInto(source, local + LocalSize, variable);
                if (!variable.Slice(0, nameSize).SequenceEqual(selected.Slice(CentralSize, nameSize)))
                    throw new InvalidDataException("The ZIP local name disagrees with the directory.");
                CheckExtra(variable.Slice(nameSize));
            }
            finally { if (varRented != null) ArrayPool<byte>.Shared.Return(varRented); }

            if ((flags & DescriptorFlag) == 0)
            {
                if (U32(header, 14) != crc || U32(header, 18) != length || U32(header, 22) != length)
                    throw new InvalidDataException("The ZIP local CRC or sizes disagree with the directory.");
            }
            else
            {
                if (U32(header, 14) != 0 || U32(header, 18) != 0 || U32(header, 22) != 0)
                    throw new InvalidDataException("A streaming ZIP member must defer its local CRC and sizes.");
                long remaining = boundary - data - length;
                int descriptorSize = zip64 ? 20 : 12;
                if (remaining < descriptorSize)
                    throw new InvalidDataException("The ZIP data descriptor exceeds the member range.");
                int readLen = (int)Math.Min(remaining, descriptorSize + 4);
                Span<byte> descriptor = stackalloc byte[readLen];
                ReadAtInto(source, data + length, descriptor);
                bool bare = DescriptorMatches(descriptor, zip64, crc, length);
                bool signed = descriptor.Length == descriptorSize + 4 && U32(descriptor, 0) == 0x08074b50 &&
                    DescriptorMatches(descriptor.Slice(4), zip64, crc, length);
                if (bare == signed)
                    throw new InvalidDataException("The ZIP data descriptor is ambiguous or disagrees with the directory.");
            }
            return new ZipStoredMember { Name = name, Offset = data, Length = length, Crc32 = crc, UsesZip64Footer = zip64 };
        }
    }
}
