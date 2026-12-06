// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.IO;
using System.Text;

namespace Dumplings.WindowsInstaller.Partial
{
    // PKWARE APPNOTE 4.3.7, 4.3.12 and 4.3.16. Offsets are relative to a standalone ZIP.
    public sealed class MsiZipMember
    {
        private static readonly Encoding ZipUtf8 = new UTF8Encoding(false, true);
        public long Offset { get; private set; }
        public long PackedLength { get; private set; }
        public long Length { get; private set; }
        public uint Crc32 { get; private set; }
        public int Method { get; private set; }
        private static int U16(ReadOnlySpan<byte> b, int p) => BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(p, 2));
        private static uint U32(ReadOnlySpan<byte> b, int p) => BinaryPrimitives.ReadUInt32LittleEndian(b.Slice(p, 4));
        private static void AtInto(Stream s, long offset, Span<byte> destination)
        {
            if (s.Position != offset) s.Position = offset;
            s.ReadExactly(destination);
        }

        public static MsiZipMember Find(Stream s, string path)
        {
            if (!s.CanRead || !s.CanSeek)
                throw new ArgumentException("Expected a readable, seekable ZIP.");
            if (string.IsNullOrWhiteSpace(path) || !path.EndsWith(".msi", StringComparison.OrdinalIgnoreCase) ||
                path.Contains(':') || path.Contains('\\') ||
                Array.Exists(path.Split('/'), p => p.Length == 0 || p == "." || p == ".."))
                throw new ArgumentException("Expected an exact slash-separated relative path to an MSI.", nameof(path));
            long saved = s.Position;
            bool completed = false;
            try
            {
                int n = (int)Math.Min(65557, s.Length);
                int count;
                long size, directory;
                byte[] tailBuf = ArrayPool<byte>.Shared.Rent(Math.Max(1, n));
                try
                {
                    ReadOnlySpan<byte> tail = tailBuf.AsSpan(0, n);
                    AtInto(s, s.Length - n, tailBuf.AsSpan(0, n));
                    ReadOnlySpan<byte> eocdSig = new byte[] { 0x50, 0x4B, 0x05, 0x06 };
                    int end = -1;
                    int searchLen = n - 22 + 4;
                    while (searchLen >= 4)
                    {
                        int found = tail.Slice(0, searchLen).LastIndexOf(eocdSig);
                        if (found < 0) break;
                        if (found + 22 + U16(tail, found + 20) == n) { end = found; break; }
                        searchLen = found + 3;
                    }
                    if (end < 0)
                        throw new InvalidDataException("Missing ZIP end record.");
                    count = U16(tail, end + 10);
                    size = U32(tail, end + 12);
                    directory = U32(tail, end + 16);
                    if (U32(tail, end + 4) != 0 || U16(tail, end + 8) != count || count > 16384 || size > 4 * 1024 * 1024 ||
                        directory + size != s.Length - n + end)
                        throw new InvalidDataException("Expected a bounded single-disk classic ZIP directory.");
                }
                finally { ArrayPool<byte>.Shared.Return(tailBuf); }

                byte[] entriesBuf = ArrayPool<byte>.Shared.Rent(Math.Max(1, (int)size));
                try
                {
                    ReadOnlySpan<byte> entries = entriesBuf.AsSpan(0, (int)size);
                    AtInto(s, directory, entriesBuf.AsSpan(0, (int)size));
                    int pos = 0, selected = -1, selectedNameStart = 0, selectedNameLen = 0;
                    for (int i = 0; i < count; i++)
                    {
                        if (entries.Length - pos < 46 || U32(entries, pos) != 0x02014b50)
                            throw new InvalidDataException("Invalid ZIP directory entry.");
                        int length = U16(entries, pos + 28),
                            next = pos + 46 + length + U16(entries, pos + 30) + U16(entries, pos + 32);
                        if (next > entries.Length)
                            throw new InvalidDataException("Truncated ZIP directory entry.");
                        var name = entries.Slice(pos + 46, length);
                        // No guessed ANSI code page: non-ASCII names need the ZIP UTF-8 flag.
                        if (((U16(entries, pos + 8) & 0x800) != 0 || name.IndexOfAnyInRange((byte)128, (byte)255) < 0)
                            && string.Equals(ZipUtf8.GetString(name), path, StringComparison.OrdinalIgnoreCase))
                        {
                            if (selected >= 0)
                                throw new InvalidDataException("Ambiguous MSI member path.");
                            selected = pos;
                            selectedNameStart = pos + 46;
                            selectedNameLen = length;
                        }
                        pos = next;
                    }
                    if (pos != entries.Length)
                        throw new InvalidDataException("Unexpected data in ZIP directory.");
                    if (selected < 0)
                        throw new FileNotFoundException("MSI member not found.", path);
                    int flags = U16(entries, selected + 8), method = U16(entries, selected + 10);
                    long local = U32(entries, selected + 42), packed = U32(entries, selected + 20),
                         expanded = U32(entries, selected + 24);
                    uint crc = U32(entries, selected + 16);
                    if ((flags & ~0x80e) != 0 || (method != 0 && method != 8) || U16(entries, selected + 34) != 0 ||
                        packed == uint.MaxValue || expanded == uint.MaxValue || (method == 0 && packed != expanded) ||
                        local + 30 > directory)
                        throw new InvalidDataException("Unsupported ZIP member flags, method or size.");
                    Span<byte> header = stackalloc byte[30];
                    AtInto(s, local, header);
                    long data = local + 30 + U16(header, 26) + U16(header, 28);
                    if (U32(header, 0) != 0x04034b50 || U16(header, 6) != flags || U16(header, 8) != method ||
                        U16(header, 26) != selectedNameLen || data + packed > directory ||
                        ((flags & 8) == 0 &&
                         (U32(header, 14) != crc || U32(header, 18) != packed || U32(header, 22) != expanded)))
                        throw new InvalidDataException("ZIP local header disagrees with the directory.");
                    byte[] localNameRented = selectedNameLen > 256 ? ArrayPool<byte>.Shared.Rent(selectedNameLen) : null;
                    try
                    {
                        Span<byte> localName = localNameRented != null ? localNameRented.AsSpan(0, selectedNameLen) : stackalloc byte[selectedNameLen];
                        AtInto(s, local + 30, localName);
                        if (!localName.SequenceEqual(entries.Slice(selectedNameStart, selectedNameLen)))
                            throw new InvalidDataException("ZIP local header disagrees with the directory.");
                    }
                    finally { if (localNameRented != null) ArrayPool<byte>.Shared.Return(localNameRented); }
                    completed = true;
                    return new MsiZipMember { Offset = data, PackedLength = packed, Length = expanded, Crc32 = crc, Method = method };
                }
                finally { ArrayPool<byte>.Shared.Return(entriesBuf); }
            }
            finally
            {
                // A failed HTTP range read can poison the stream. Preserve its first error.
                try
                {
                    if (s.Position != saved) s.Position = saved;
                }
                catch (IOException) when (!completed)
                {
                }
            }
        }
    }
}
