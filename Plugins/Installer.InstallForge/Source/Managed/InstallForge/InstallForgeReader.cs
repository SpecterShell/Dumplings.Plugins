// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using System.Text;
using System.Text.RegularExpressions;
using ArmCrc32 = System.Runtime.Intrinsics.Arm.Crc32;

namespace Dumplings.InstallForge
{
    public sealed class Crc32CountingStream : Stream
    {
        private static readonly uint[] CrcTables = BuildCrcTables();
        private readonly Stream _inner;
        private readonly long _maximumBytes;
        private uint _crc = 0xFFFFFFFFu;
        private long _length;

        public Crc32CountingStream(Stream inner, long maximumBytes)
        {
            _inner = inner ?? throw new ArgumentNullException(nameof(inner));
            _maximumBytes = maximumBytes;
        }

        public uint Crc32 => ~_crc;
        public long BytesRead => _length;

        public override bool CanRead => _inner.CanRead;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position
        {
            get => _length;
            set => throw new NotSupportedException();
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            int n = _inner.Read(buffer, offset, count);
            if (n > 0) Update(buffer.AsSpan(offset, n));
            return n;
        }

        public override int Read(Span<byte> buffer)
        {
            int n = _inner.Read(buffer);
            if (n > 0) Update(buffer.Slice(0, n));
            return n;
        }

        public void DrainToEnd()
        {
            byte[] scratch = ArrayPool<byte>.Shared.Rent(65536);
            try
            {
                while (Read(scratch, 0, scratch.Length) > 0) { }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(scratch);
            }
        }

        private void Update(ReadOnlySpan<byte> data)
        {
            if (data.Length > _maximumBytes - _length)
            {
                throw new InvalidDataException("Stream exceeds the maximum allowed byte limit.");
            }
            _length += data.Length;
            if (data.IsEmpty) return;
            if (Pclmulqdq.IsSupported && Sse41.IsSupported && data.Length >= 64)
                _crc = UpdateCrc32Pclmulqdq(_crc, data);
            else if (ArmCrc32.IsSupported)
                _crc = UpdateCrc32Arm(_crc, data);
            else
                _crc = UpdateCrc32Scalar(_crc, data);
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
            uint[] table = CrcTables;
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

        public override void Flush() => throw new NotSupportedException();
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            if (disposing) _inner.Dispose();
            base.Dispose(disposing);
        }

        private static uint[] BuildCrcTables()
        {
            var tables = new uint[8 * 256];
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
                    tables[curr + i] = tables[c & 0xFF] ^ (c >> 8);
                }
            }
            return tables;
        }
    }

    public sealed class InstallForgeRegistryRow
    {
        public string Root { get; set; }
        public string Key { get; set; }
        public string Name { get; set; }
        public string Value { get; set; }
        public string Type { get; set; }
        public bool RemoveOnUninstall { get; set; }
        public string Source { get; set; }
        public int Index { get; set; }
    }

    public static class InstallForgeReader
    {
        private static readonly SearchValues<char> InvalidFileNameChars = SearchValues.Create(Path.GetInvalidFileNameChars());
        private static readonly SearchValues<char> Base64BodyChars = SearchValues.Create("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/");
        private static readonly byte[] LegacyUninstallAsciiPath = Encoding.ASCII.GetBytes(@"Software\Microsoft\Windows\CurrentVersion\Uninstall");
        private static readonly byte[] LegacyDisplayNameAscii = Encoding.ASCII.GetBytes("DisplayName");
        private static readonly byte[] LegacyUninstallUtf16Path = Encoding.Unicode.GetBytes(@"Software\Microsoft\Windows\CurrentVersion\Uninstall");
        private static readonly byte[] LegacyDisplayNameUtf16 = Encoding.Unicode.GetBytes("DisplayName");
        private static readonly Encoding StrictUtf8 = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);
        private static readonly Encoding CodePage1252 = InitCodePage1252();
        private static readonly Regex ConstantTokenRegex = new Regex(@"<([^<>]+)>|\[([^\[\]]+)\]", RegexOptions.Compiled);

        private static Encoding InitCodePage1252()
        {
            try { return Encoding.GetEncoding(1252); }
            catch { return Encoding.Latin1; }
        }

        public static string DecodePathSegment(string segment)
        {
            if (string.IsNullOrEmpty(segment)) return segment ?? string.Empty;
            if (string.Equals(segment, "empty.empty", StringComparison.OrdinalIgnoreCase)) return segment;
            if ((segment.Length & 3) != 0) return segment;

            int padStart = segment.Length;
            if (segment[segment.Length - 1] == '=') padStart--;
            if (padStart > 0 && segment[padStart - 1] == '=') padStart--;
            if (segment.AsSpan(0, padStart).IndexOfAnyExcept(Base64BodyChars) >= 0) return segment;

            int maxBytes = (segment.Length / 4) * 3;
            byte[] rented = maxBytes > 256 ? ArrayPool<byte>.Shared.Rent(maxBytes) : null;
            Span<byte> buf = rented is not null ? rented.AsSpan(0, maxBytes) : stackalloc byte[maxBytes];
            try
            {
                if (!Convert.TryFromBase64String(segment, buf, out int byteCount)) return segment;
                if (byteCount == 0 || (byteCount & 1) != 0) return segment;

                string decoded = Encoding.Unicode.GetString(buf.Slice(0, byteCount)).TrimEnd('\0');
                if (string.IsNullOrWhiteSpace(decoded)) return segment;
                if (decoded.IndexOf('\0') >= 0 || decoded.AsSpan().IndexOfAny(InvalidFileNameChars) >= 0) return segment;

                string withoutNull = Convert.ToBase64String(Encoding.Unicode.GetBytes(decoded));
                if (string.Equals(segment, withoutNull, StringComparison.Ordinal)) return decoded;
                string withNull = Convert.ToBase64String(Encoding.Unicode.GetBytes(decoded + "\0"));
                if (string.Equals(segment, withNull, StringComparison.Ordinal)) return decoded;
                return segment;
            }
            catch
            {
                return segment;
            }
            finally
            {
                if (rented is not null) ArrayPool<byte>.Shared.Return(rented);
            }
        }

        public static string DecodePath(string path)
        {
            if (string.IsNullOrEmpty(path)) return string.Empty;
            var sb = new StringBuilder(path.Length);
            int start = 0;
            for (int i = 0; i <= path.Length; i++)
            {
                if (i == path.Length || path[i] == '/' || path[i] == '\\')
                {
                    if (sb.Length > 0 || start > 0) sb.Append(Path.DirectorySeparatorChar);
                    if (i > start) sb.Append(DecodePathSegment(path.Substring(start, i - start)));
                    start = i + 1;
                }
            }
            return sb.ToString();
        }

        public static string DecodeTextBytes(byte[] bytes)
        {
            if (bytes is null || bytes.Length == 0) return string.Empty;
            return DecodeTextBytes(bytes.AsSpan());
        }

        public static string DecodeTextBytes(ReadOnlySpan<byte> bytes)
        {
            if (bytes.Length == 0) return string.Empty;
            if (bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF)
            {
                return Encoding.UTF8.GetString(bytes.Slice(3));
            }
            if (bytes.Length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE)
            {
                return Encoding.Unicode.GetString(bytes.Slice(2));
            }
            if (bytes.Length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF)
            {
                return Encoding.BigEndianUnicode.GetString(bytes.Slice(2));
            }
            try
            {
                return StrictUtf8.GetString(bytes);
            }
            catch
            {
                return CodePage1252.GetString(bytes);
            }
        }

        public static InstallForgeRegistryRow[] ReadRegistryTable(byte[] bytes, int maximumEntries)
        {
            if (bytes is null || bytes.Length == 0) return Array.Empty<InstallForgeRegistryRow>();
            var rows = new List<InstallForgeRegistryRow>();
            ReadOnlySpan<byte> span = bytes;
            int pos = 0;

            while (pos < span.Length)
            {
                if (rows.Count >= maximumEntries) throw new InvalidDataException("Registry.dat exceeds the record-count limit.");
                string root = ReadCrlfLine(span, ref pos);
                string key = ReadCrlfLine(span, ref pos);
                string name = ReadCrlfLine(span, ref pos);
                string value = ReadCrlfLine(span, ref pos);
                if (pos + 4 > span.Length) throw new InvalidDataException("Registry.dat ends before its UInt32 removal flag.");
                bool removeOnUninstall = BinaryPrimitives.ReadUInt32LittleEndian(span.Slice(pos, 4)) != 0u;
                pos += 4;
                rows.Add(new InstallForgeRegistryRow
                {
                    Root = root,
                    Key = key,
                    Name = name,
                    Value = value,
                    Type = "String",
                    RemoveOnUninstall = removeOnUninstall,
                    Source = "Registry.dat",
                    Index = rows.Count
                });
            }

            return rows.ToArray();
        }

        private static string ReadCrlfLine(ReadOnlySpan<byte> span, ref int pos)
        {
            ReadOnlySpan<byte> remaining = span.Slice(pos);
            int idx = remaining.IndexOf("\r\n"u8);
            if (idx < 0) throw new InvalidDataException("An InstallForge table text field is not terminated by CRLF.");
            string field = idx == 0 ? string.Empty : DecodeTextBytes(remaining.Slice(0, idx));
            pos += idx + 2;
            return field;
        }

        public static string ResolveConstants(string value, IDictionary constants, int maxPasses = 8)
        {
            if (value is null) return null;
            if (value.Length == 0 || constants is null || constants.Count == 0) return value;
            if (value.IndexOf('<') < 0 && value.IndexOf('[') < 0) return value;

            var lookup = new Dictionary<string, string>(constants.Count, StringComparer.OrdinalIgnoreCase);
            foreach (DictionaryEntry entry in constants)
            {
                if (entry.Key is not null)
                {
                    lookup[entry.Key.ToString()] = entry.Value?.ToString() ?? string.Empty;
                }
            }

            string resolved = value;
            for (int pass = 0; pass < maxPasses; pass++)
            {
                bool changed = false;
                string next = ConstantTokenRegex.Replace(resolved, match =>
                {
                    string key = match.Groups[1].Success ? match.Groups[1].Value : match.Groups[2].Value;
                    if (lookup.TryGetValue(key, out string replacement))
                    {
                        if (!string.Equals(match.Value, replacement, StringComparison.Ordinal)) changed = true;
                        return replacement;
                    }
                    return match.Value;
                });
                resolved = next;
                if (!changed || (resolved.IndexOf('<') < 0 && resolved.IndexOf('[') < 0)) break;
            }

            return resolved;
        }

        public static bool ContainsLegacyArpRuntimeMarkers(Stream stream, long scanLength)
        {
            if (stream is null) throw new ArgumentNullException(nameof(stream));
            long limit = Math.Min(scanLength, stream.Length);
            if (limit <= 0) return false;

            byte[] asciiPath = LegacyUninstallAsciiPath;
            byte[] asciiName = LegacyDisplayNameAscii;
            byte[] utf16Path = LegacyUninstallUtf16Path;
            byte[] utf16Name = LegacyDisplayNameUtf16;

            int overlap = utf16Path.Length - 1;
            bool foundAsciiPath = false, foundAsciiName = false, foundUtf16Path = false, foundUtf16Name = false;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(65536 + overlap);
            try
            {
                stream.Position = 0;
                long pos = 0;
                int carry = 0;
                while (pos < limit)
                {
                    int toRead = (int)Math.Min(65536, limit - pos);
                    int read = 0;
                    while (read < toRead)
                    {
                        int n = stream.Read(buffer, carry + read, toRead - read);
                        if (n <= 0) break;
                        read += n;
                    }
                    if (read == 0) break;

                    int valid = carry + read;
                    ReadOnlySpan<byte> span = buffer.AsSpan(0, valid);

                    if (!foundAsciiPath && span.IndexOf(asciiPath) >= 0) foundAsciiPath = true;
                    if (!foundAsciiName && span.IndexOf(asciiName) >= 0) foundAsciiName = true;
                    if (foundAsciiPath && foundAsciiName) return true;

                    if (!foundUtf16Path && span.IndexOf(utf16Path) >= 0) foundUtf16Path = true;
                    if (!foundUtf16Name && span.IndexOf(utf16Name) >= 0) foundUtf16Name = true;
                    if (foundUtf16Path && foundUtf16Name) return true;

                    pos += read;
                    if (pos >= limit) break;
                    carry = Math.Min(overlap, valid);
                    Buffer.BlockCopy(buffer, valid - carry, buffer, 0, carry);
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }

            return false;
        }
    }
}
