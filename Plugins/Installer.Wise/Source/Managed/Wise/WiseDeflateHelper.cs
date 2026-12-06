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
using System.Runtime.Intrinsics.X86;
using System.Text;
using ArmCrc32 = System.Runtime.Intrinsics.Arm.Crc32;

namespace Dumplings.Installers.Wise
{
    public sealed class WiseDeflateResult
    {
        public long InflatedSize { get; set; }
        public uint Crc32 { get; set; }
        public byte[] Bytes { get; set; }
    }

    public sealed class WiseOverlayHeader
    {
        public long Offset { get; set; }
        public long HeaderLength { get; set; }
        public long CompressedDataOffset { get; set; }
        public string DllName { get; set; }
        public uint? DllSize { get; set; }
        public uint Flags { get; set; }
        public byte[] GraphicsData { get; set; } = Array.Empty<byte>();
        public uint WiseScriptExitEventOffset { get; set; }
        public uint WiseScriptCancelEventOffset { get; set; }
        public uint WiseScriptInflatedSize { get; set; }
        public uint WiseScriptDeflatedSize { get; set; }
        public uint WiseDllDeflatedSize { get; set; }
        public uint Ctl3d32DeflatedSize { get; set; }
        public uint SomeData4DeflatedSize { get; set; }
        public uint RegToolDeflatedSize { get; set; }
        public uint ProgressDllDeflatedSize { get; set; }
        public uint SomeData7DeflatedSize { get; set; }
        public uint SomeData8DeflatedSize { get; set; }
        public uint SomeData9DeflatedSize { get; set; }
        public uint SomeData10DeflatedSize { get; set; }
        public uint FinalFileDeflatedSize { get; set; }
        public uint FinalFileInflatedSize { get; set; }
        public uint DeclaredEof { get; set; }
        public uint DibDeflatedSize { get; set; }
        public uint DibInflatedSize { get; set; }
        public uint? InstallScriptDeflatedSize { get; set; }
        public uint? CharacterSet { get; set; }
        public string Endianness { get; set; } = "0x0000";
        public string InitText { get; set; } = string.Empty;
    }

    public sealed class WiseInstallScriptSource
    {
        public bool IsWse { get; set; }
        public int TextLength { get; set; }
        public string Version { get; set; }
        public string Title { get; set; }
        public string RequestedExecutionLevel { get; set; }
        public Dictionary<string, string> Variables { get; set; }
    }

    public sealed class WiseFileEntry
    {
        public int Index { get; set; }
        public ushort Flags { get; set; }
        public long DeflateStart { get; set; }
        public long DeflateEnd { get; set; }
        public long CompressedSize { get; set; }
        public long InflatedSize { get; set; }
        public uint Crc32 { get; set; }
        public string DestinationPathname { get; set; } = string.Empty;
        public string ResolvedDestinationPath { get; set; } = string.Empty;
    }

    public sealed class WiseRegistryWriteEntry
    {
        public ushort FlagsAndRoot { get; set; }
        public byte DataType { get; set; }
        public string Key { get; set; } = string.Empty;
        public string ValueName { get; set; } = string.Empty;
        public string Value { get; set; } = string.Empty;
    }

    public sealed class WiseArpEntry
    {
        public string ProductCode { get; set; } = string.Empty;
        public string Scope { get; set; } = string.Empty;
        public string RegistryHive { get; set; } = string.Empty;
        public string RegistryPath { get; set; } = string.Empty;
        public string DisplayName { get; set; }
        public string DisplayVersion { get; set; }
        public string Publisher { get; set; }
        public string InstallLocation { get; set; }
        public string UninstallString { get; set; }
        public string QuietUninstallString { get; set; }
        public string DisplayIcon { get; set; }
        public string SystemComponent { get; set; }
        public Dictionary<string, string> Values { get; set; } = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
    }

    public sealed class WiseArpResult
    {
        public WiseArpEntry[] Entries { get; set; } = Array.Empty<WiseArpEntry>();
        public WiseArpEntry Unique { get; set; }
    }

    public static class WiseDeflateHelper
    {
        private static readonly uint[] Crc32Tables = BuildCrc32Tables();

        private static uint[] BuildCrc32Tables()
        {
            var tables = new uint[8 * 256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int bit = 0; bit < 8; bit++)
                    c = (c & 1) != 0 ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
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

            int offset = 64;
            int limit64 = length - 64;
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
                crc = table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
            return crc;
        }

        public static WiseDeflateResult DecompressAndCrc32(
            Stream compressedStream,
            long expectedInflatedSize,
            long maximumBytes,
            bool capture)
        {
            if (expectedInflatedSize > maximumBytes)
                throw new InvalidOperationException($"The Wise Deflate member exceeds the {maximumBytes}-byte output limit.");

            MemoryStream output = null;
            if (capture)
            {
                int initialCapacity = (expectedInflatedSize > 0 && expectedInflatedSize <= int.MaxValue)
                    ? (int)expectedInflatedSize
                    : 4096;
                output = new MemoryStream(initialCapacity);
            }

            byte[] buffer = ArrayPool<byte>.Shared.Rent(65536);
            long totalWritten = 0;
            uint crc = 0xFFFFFFFFu;
            try
            {
                using var deflate = new DeflateStream(compressedStream, CompressionMode.Decompress, leaveOpen: true);
                int read;
                while ((read = deflate.Read(buffer, 0, buffer.Length)) > 0)
                {
                    totalWritten += read;
                    if (totalWritten > maximumBytes)
                        throw new InvalidOperationException($"The Wise Deflate member exceeds the {maximumBytes}-byte output limit.");
                    crc = UpdateCrc32(crc, buffer.AsSpan(0, read));
                    output?.Write(buffer, 0, read);
                }
                if (expectedInflatedSize >= 0 && totalWritten != expectedInflatedSize)
                    throw new InvalidOperationException($"The Wise Deflate member expanded to {totalWritten} bytes instead of {expectedInflatedSize}.");

                byte[] capturedBytes = null;
                if (output != null)
                {
                    if (output.TryGetBuffer(out ArraySegment<byte> seg) && seg.Offset == 0 && seg.Count == seg.Array.Length)
                        capturedBytes = seg.Array;
                    else
                        capturedBytes = output.ToArray();
                }

                return new WiseDeflateResult
                {
                    InflatedSize = totalWritten,
                    Crc32 = crc ^ 0xFFFFFFFFu,
                    Bytes = capturedBytes
                };
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
                output?.Dispose();
            }
        }

        public static uint DecompressToStreamAndCrc32(
            Stream compressedStream,
            Stream destinationStream,
            long expectedInflatedSize,
            long maximumBytes)
        {
            if (expectedInflatedSize > maximumBytes)
                throw new InvalidOperationException($"The Wise Deflate member exceeds the {maximumBytes}-byte output limit.");

            byte[] buffer = ArrayPool<byte>.Shared.Rent(65536);
            long totalWritten = 0;
            uint crc = 0xFFFFFFFFu;
            try
            {
                using var deflate = new DeflateStream(compressedStream, CompressionMode.Decompress, leaveOpen: true);
                int read;
                while ((read = deflate.Read(buffer, 0, buffer.Length)) > 0)
                {
                    totalWritten += read;
                    if (totalWritten > maximumBytes)
                        throw new InvalidOperationException($"The Wise Deflate member exceeds the {maximumBytes}-byte output limit.");
                    crc = UpdateCrc32(crc, buffer.AsSpan(0, read));
                    destinationStream.Write(buffer, 0, read);
                }
                if (expectedInflatedSize >= 0 && totalWritten != expectedInflatedSize)
                    throw new InvalidOperationException($"The Wise Deflate member expanded to {totalWritten} bytes instead of {expectedInflatedSize}.");

                return crc ^ 0xFFFFFFFFu;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        private static readonly Encoding Ansi1252 = Encoding.GetEncoding(1252);
        private const string UninstallKeyPrefix = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\";

        public static uint ComputeRangeCrc32(Stream stream, long offset, long length)
        {
            if (offset < 0 || length < 0 || offset > stream.Length || length > stream.Length - offset)
                throw new InvalidOperationException("The Wise byte range is outside the containing stream.");

            stream.Position = offset;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(131072);
            uint crc = 0xFFFFFFFFu;
            long remaining = length;
            try
            {
                while (remaining > 0)
                {
                    int toRead = (int)Math.Min(buffer.Length, remaining);
                    int read = stream.Read(buffer, 0, toRead);
                    if (read <= 0)
                        throw new EndOfStreamException("Unexpected end of Wise stream.");
                    crc = UpdateCrc32(crc, buffer.AsSpan(0, read));
                    remaining -= read;
                }
                return crc ^ 0xFFFFFFFFu;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        public static void CopyRangeAndVerifyCrc32(
            Stream stream,
            long offset,
            long length,
            string destinationPath,
            uint expectedCrc32)
        {
            if (offset < 0 || length < 0 || offset > stream.Length || length > stream.Length - offset)
                throw new InvalidOperationException("The .WISE MSI record exceeds its containing section.");

            stream.Position = offset;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(131072);
            uint crc = 0xFFFFFFFFu;
            long remaining = length;
            bool verified = false;
            try
            {
                using (var output = new FileStream(destinationPath, FileMode.Create, FileAccess.Write, FileShare.None, 131072))
                {
                    while (remaining > 0)
                    {
                        int toRead = (int)Math.Min(buffer.Length, remaining);
                        int read = stream.Read(buffer, 0, toRead);
                        if (read <= 0)
                            throw new EndOfStreamException("Unexpected end of Wise stream.");
                        crc = UpdateCrc32(crc, buffer.AsSpan(0, read));
                        output.Write(buffer, 0, read);
                        remaining -= read;
                    }
                }

                uint actualCrc = crc ^ 0xFFFFFFFFu;
                if (actualCrc != expectedCrc32)
                    throw new InvalidOperationException($"The .WISE MSI CRC32 is invalid: expected {expectedCrc32:X8}, calculated {actualCrc:X8}.");
                verified = true;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
                if (!verified)
                {
                    try { if (File.Exists(destinationPath)) File.Delete(destinationPath); } catch { }
                }
            }
        }

        public static WiseOverlayHeader ReadOverlayHeader(Stream stream, long offset, long maxScriptBytes)
        {
            long streamLen = stream.Length;
            if (offset < 0 || offset + 81 > streamLen)
                return null;

            long rangeLen = streamLen - offset;
            int readLen = (int)Math.Min(rangeLen, 512L);
            Span<byte> buf = stackalloc byte[512];
            Span<byte> data = buf.Slice(0, readLen);

            stream.Position = offset;
            int totalRead = 0;
            while (totalRead < readLen)
            {
                int n = stream.Read(data.Slice(totalRead));
                if (n <= 0)
                    return null;
                totalRead += n;
            }

            int pos = 0;
            int dllNameLen = data[pos++];
            if (dllNameLen > 128)
                return null;

            string dllName = null;
            uint? dllSize = null;
            if (dllNameLen > 0)
            {
                if (pos + dllNameLen + 4 > readLen)
                    return null;
                dllName = Encoding.ASCII.GetString(data.Slice(pos, dllNameLen));
                pos += dllNameLen;
                dllSize = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4));
                pos += 4;
            }

            if (pos + 84 > readLen)
                return null;

            uint flags = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            byte[] graphicsData = data.Slice(pos, 12).ToArray(); pos += 12;
            uint exitOffset = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint cancelOffset = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;

            uint wiseScriptInflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint wiseScriptDeflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint wiseDllDeflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint ctl3d32Deflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint someData4Deflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint regToolDeflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint progressDllDeflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint someData7Deflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint someData8Deflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint someData9Deflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint someData10Deflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint finalFileDeflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint finalFileInflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint declaredEof = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;

            uint dibDeflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
            uint dibInflated;
            uint? installScriptDeflated = null;
            uint? characterSet = null;
            ushort endianness;
            string initText;

            if (dibDeflated > rangeLen || dibDeflated > rangeLen - pos)
            {
                pos -= 4;
                dibDeflated = 0;
                dibInflated = 0;
                endianness = 0;
                initText = string.Empty;
            }
            else
            {
                if (pos + 6 > readLen)
                    return null;
                dibInflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
                ushort peek = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(pos, 2));
                if (peek == 0x0008 || peek == 0x0800)
                {
                    endianness = peek;
                    pos += 2;
                }
                else
                {
                    if (pos + 10 > readLen)
                        return null;
                    installScriptDeflated = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
                    characterSet = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)); pos += 4;
                    endianness = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(pos, 2)); pos += 2;
                }
                if (endianness != 0x0008 && endianness != 0x0800)
                    return null;
                if (pos >= readLen)
                    return null;
                int initTextLen = data[pos++];
                if (pos + initTextLen > rangeLen || pos + initTextLen > readLen)
                    return null;
                initText = initTextLen > 0
                    ? Encoding.ASCII.GetString(data.Slice(pos, initTextLen)).TrimEnd('\0')
                    : string.Empty;
                pos += initTextLen;
            }

            if (wiseScriptDeflated < 5 || wiseScriptInflated < 1 || wiseScriptInflated > maxScriptBytes)
                return null;
            if (wiseScriptDeflated > rangeLen || dibDeflated > rangeLen || finalFileDeflated > rangeLen)
                return null;

            return new WiseOverlayHeader
            {
                Offset = offset,
                HeaderLength = pos,
                CompressedDataOffset = offset + pos,
                DllName = dllName,
                DllSize = dllSize,
                Flags = flags,
                GraphicsData = graphicsData,
                WiseScriptExitEventOffset = exitOffset,
                WiseScriptCancelEventOffset = cancelOffset,
                WiseScriptInflatedSize = wiseScriptInflated,
                WiseScriptDeflatedSize = wiseScriptDeflated,
                WiseDllDeflatedSize = wiseDllDeflated,
                Ctl3d32DeflatedSize = ctl3d32Deflated,
                SomeData4DeflatedSize = someData4Deflated,
                RegToolDeflatedSize = regToolDeflated,
                ProgressDllDeflatedSize = progressDllDeflated,
                SomeData7DeflatedSize = someData7Deflated,
                SomeData8DeflatedSize = someData8Deflated,
                SomeData9DeflatedSize = someData9Deflated,
                SomeData10DeflatedSize = someData10Deflated,
                FinalFileDeflatedSize = finalFileDeflated,
                FinalFileInflatedSize = finalFileInflated,
                DeclaredEof = declaredEof,
                DibDeflatedSize = dibDeflated,
                DibInflatedSize = dibInflated,
                InstallScriptDeflatedSize = installScriptDeflated,
                CharacterSet = characterSet,
                Endianness = $"0x{endianness:X4}",
                InitText = initText
            };
        }

        public static WiseInstallScriptSource ParseWseInstallScript(byte[] bytes)
        {
            if (bytes == null || bytes.Length == 0)
                return null;

            string text = Ansi1252.GetString(bytes).TrimEnd('\0');
            if (!text.StartsWith("Document Type: WSE", StringComparison.Ordinal))
                return null;

            int len = text.Length;
            int pos = 0;
            bool inGlobal = false;
            bool foundGlobal = false;
            var properties = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            var varNameOrder = new List<(string Index, string Name)>();

            while (pos < len)
            {
                int nl = text.IndexOf('\n', pos);
                int lineEnd = nl >= 0 ? nl : len;
                int contentEnd = lineEnd;
                if (contentEnd > pos && text[contentEnd - 1] == '\r')
                    contentEnd--;

                ReadOnlySpan<char> line = text.AsSpan(pos, contentEnd - pos);
                pos = nl >= 0 ? nl + 1 : len;

                if (!inGlobal)
                {
                    if (line.SequenceEqual("item: Global"))
                    {
                        inGlobal = true;
                        foundGlobal = true;
                    }
                    continue;
                }

                if (line.StartsWith("end", StringComparison.Ordinal) && line.Slice(3).Trim().IsEmpty)
                    break;

                if (line.Length > 2 && line[0] == ' ' && line[1] == ' ')
                {
                    ReadOnlySpan<char> rest = line.Slice(2);
                    int eq = rest.IndexOf('=');
                    if (eq > 0)
                    {
                        string key = rest.Slice(0, eq).ToString();
                        string val = rest.Slice(eq + 1).TrimEnd().ToString();
                        properties[key] = val;
                        if (key.StartsWith("Variable Name", StringComparison.Ordinal))
                        {
                            string suffix = key.Substring(13);
                            bool allDigits = suffix.Length > 0;
                            for (int d = 0; d < suffix.Length; d++)
                            {
                                if (suffix[d] < '0' || suffix[d] > '9') { allDigits = false; break; }
                            }
                            if (allDigits)
                                varNameOrder.Add((suffix, val));
                        }
                    }
                }
            }

            if (!foundGlobal)
            {
                return new WiseInstallScriptSource
                {
                    IsWse = true,
                    TextLength = text.Length,
                    Variables = null
                };
            }

            var variables = new Dictionary<string, string>(varNameOrder.Count, StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < varNameOrder.Count; i++)
            {
                var (idx, name) = varNameOrder[i];
                string defVal = string.Empty;
                if (properties.TryGetValue("Variable Default" + idx, out string dv))
                    defVal = dv;
                variables[name] = defVal;
            }

            properties.TryGetValue("Version", out string version);
            properties.TryGetValue("Title", out string title);
            properties.TryGetValue("Requested Execution Level", out string reqExec);

            return new WiseInstallScriptSource
            {
                IsWse = true,
                TextLength = text.Length,
                Version = version,
                Title = title,
                RequestedExecutionLevel = reqExec,
                Variables = variables
            };
        }

        public static string ResolveVariableText(string value, IDictionary<string, string> variables)
        {
            if (value == null)
                return null;
            if (value.Length < 3 || value.IndexOf('%') < 0 || variables == null || variables.Count == 0)
                return value;

            string resolved = value;
            StringBuilder sb = null;
            for (int depth = 0; depth < 16; depth++)
            {
                if (resolved.IndexOf('%') < 0)
                    break;

                bool changed = false;
                if (sb == null)
                    sb = new StringBuilder(resolved.Length + 32);
                else
                    sb.Clear();

                int pos = 0;
                int len = resolved.Length;
                while (pos < len)
                {
                    int open = resolved.IndexOf('%', pos);
                    if (open < 0)
                    {
                        sb.Append(resolved, pos, len - pos);
                        break;
                    }
                    if (open > pos)
                        sb.Append(resolved, pos, open - pos);

                    int close = resolved.IndexOf('%', open + 1);
                    if (close > open + 1)
                    {
                        string name = resolved.Substring(open + 1, close - open - 1);
                        string token = resolved.Substring(open, close - open + 1);
                        if (variables.TryGetValue(name, out string replacement) &&
                            replacement != null &&
                            replacement.IndexOf(token, StringComparison.OrdinalIgnoreCase) < 0)
                        {
                            sb.Append(replacement);
                            changed = true;
                            pos = close + 1;
                            continue;
                        }
                        sb.Append(resolved, open, close - open + 1);
                        pos = close + 1;
                    }
                    else
                    {
                        sb.Append('%');
                        pos = open + 1;
                    }
                }

                if (!changed)
                    break;
                resolved = sb.ToString();
            }

            return resolved;
        }

        public static WiseArpResult ProjectArpEvidence(
            WiseRegistryWriteEntry[] registryWrites,
            IDictionary<string, string> variables)
        {
            if (registryWrites == null || registryWrites.Length == 0)
                return new WiseArpResult { Entries = Array.Empty<WiseArpEntry>(), Unique = null };

            var groupIndex = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            var groups = new List<(int Root, string Key, string ProductCode, Dictionary<string, string> Values)>();

            for (int i = 0; i < registryWrites.Length; i++)
            {
                var w = registryWrites[i];
                if (w == null)
                    continue;
                int root = w.FlagsAndRoot & 0x1F;
                if ((root != 1 && root != 2) || (w.FlagsAndRoot & 0x40) != 0)
                    continue;

                string key = ResolveVariableText(w.Key, variables);
                if (string.IsNullOrEmpty(key) ||
                    key.IndexOf('%') >= 0 ||
                    !key.StartsWith(UninstallKeyPrefix, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                string code = key.Substring(UninstallKeyPrefix.Length);
                if (code.Length == 0)
                    continue;

                string valueName = ResolveVariableText(w.ValueName, variables);
                string value = ResolveVariableText(w.Value, variables);

                string identity = root == 1 ? "1|" + key : "2|" + key;
                if (!groupIndex.TryGetValue(identity, out int idx))
                {
                    idx = groups.Count;
                    groupIndex[identity] = idx;
                    groups.Add((root, key, code, new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)));
                }
                if (!string.IsNullOrWhiteSpace(valueName))
                    groups[idx].Values[valueName] = value ?? string.Empty;
            }

            if (groups.Count == 0)
                return new WiseArpResult { Entries = Array.Empty<WiseArpEntry>(), Unique = null };

            var entries = new WiseArpEntry[groups.Count];
            for (int i = 0; i < groups.Count; i++)
            {
                var (root, key, code, values) = groups[i];
                values.TryGetValue("DisplayName", out string displayName);
                values.TryGetValue("DisplayVersion", out string displayVersion);
                values.TryGetValue("Publisher", out string publisher);
                values.TryGetValue("InstallLocation", out string installLoc);
                values.TryGetValue("UninstallString", out string uninstallStr);
                values.TryGetValue("QuietUninstallString", out string quietUninstallStr);
                values.TryGetValue("DisplayIcon", out string displayIcon);
                values.TryGetValue("SystemComponent", out string systemComponent);

                entries[i] = new WiseArpEntry
                {
                    ProductCode = code,
                    Scope = root == 1 ? "user" : "machine",
                    RegistryHive = root == 1 ? "HKCU" : "HKLM",
                    RegistryPath = key,
                    DisplayName = displayName,
                    DisplayVersion = displayVersion,
                    Publisher = publisher,
                    InstallLocation = installLoc,
                    UninstallString = uninstallStr,
                    QuietUninstallString = quietUninstallStr,
                    DisplayIcon = displayIcon,
                    SystemComponent = systemComponent,
                    Values = values
                };
            }

            return new WiseArpResult
            {
                Entries = entries,
                Unique = entries.Length == 1 ? entries[0] : null
            };
        }
    }
}
