// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace Dumplings.InstallerPE
{
    public sealed class DotNetBundleEntry
    {
        public string RelativePath { get; set; }
        public long Offset { get; set; }
        public long Size { get; set; }
        public long CompressedSize { get; set; }
        public byte Type { get; set; }
    }

    public sealed class DotNetBundleHeader
    {
        public long HeaderOffset { get; set; }
        public long SignatureOffset { get; set; }
        public uint MajorVersion { get; set; }
        public uint MinorVersion { get; set; }
        public int EmbeddedFileCount { get; set; }
        public string BundleId { get; set; }
        public long DepsJsonOffset { get; set; }
        public long DepsJsonSize { get; set; }
        public long RuntimeConfigJsonOffset { get; set; }
        public long RuntimeConfigJsonSize { get; set; }
        public string RuntimeConfigJson { get; set; }
        public ulong Flags { get; set; }
        public bool IsNetCoreApp3CompatMode { get; set; }
        public DotNetBundleEntry[] Entries { get; set; }
    }

    public sealed class DotNetAppHostScanResult
    {
        public long? PlaceholderOffset { get; set; }
        public long[] BundleSignatureOffsets { get; set; }
        public string[] CandidateBoundAssemblyPaths { get; set; }
        public bool HasAppHostStringEvidence { get; set; }
    }

    public static class DotNetAppHostReader
    {
        private static readonly byte[] DllNeedle = Encoding.ASCII.GetBytes(".dll");
        private static readonly byte[] HostFxrAscii = Encoding.ASCII.GetBytes("hostfxr");
        private static readonly byte[] HostFxrUtf16 = Encoding.Unicode.GetBytes("hostfxr");
        private static readonly byte[] RuntimeConfigAscii = Encoding.ASCII.GetBytes(".runtimeconfig.json");
        private static readonly byte[] RuntimeConfigUtf16 = Encoding.Unicode.GetBytes(".runtimeconfig.json");
        private static readonly SearchValues<byte> InvalidPathBytes = CreateInvalidPathBytes();

        private static SearchValues<byte> CreateInvalidPathBytes()
        {
            // Control chars 0x00..0x1F plus '<', '>', ':', '"', '|', '?', '*'.
            byte[] invalid = new byte[32 + 7];
            for (int i = 0; i < 32; i++) invalid[i] = (byte)i;
            invalid[32] = (byte)'<';
            invalid[33] = (byte)'>';
            invalid[34] = (byte)':';
            invalid[35] = (byte)'"';
            invalid[36] = (byte)'|';
            invalid[37] = (byte)'?';
            invalid[38] = (byte)'*';
            return SearchValues.Create(invalid);
        }

        /// <summary>
        /// Scan a native executable in a single streaming pass for .NET apphost placeholder,
        /// bundle signature offsets, .dll binding candidates, and hostfxr/runtimeconfig markers.
        /// </summary>
        public static DotNetAppHostScanResult ScanHost(
            Stream stream,
            byte[] placeholderBytes,
            byte[] bundleSignature,
            int maxBindingLength,
            int maxDllHits,
            bool scanStringMarkers,
            long maxStringEvidenceFileLength,
            bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The stream must be readable and seekable.", nameof(stream));

            long original = stream.Position;
            long streamLength = stream.Length;
            long? placeholderOffset = null;
            var bundleOffsets = new List<long>(4);
            var candidates = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int dllHitCount = 0;
            bool hasStringEvidence = false;
            bool checkStringMarkers = scanStringMarkers && streamLength <= maxStringEvidenceFileLength;

            int chunkSize = (int)Math.Min(1024 * 1024L, Math.Max(4096L, streamLength));
            int padBefore = Math.Max(maxBindingLength, Math.Max(placeholderBytes.Length, Math.Max(bundleSignature.Length, RuntimeConfigUtf16.Length)));
            int rentSize = padBefore + chunkSize + maxBindingLength + 16;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(rentSize);

            try
            {
                stream.Position = 0;
                int carry = 0;
                long consumed = 0;

                while (consumed < streamLength)
                {
                    int toRead = (int)Math.Min(chunkSize, streamLength - consumed);
                    int read = stream.Read(buffer, carry, toRead);
                    if (read <= 0) break;

                    int windowLen = carry + read;
                    long baseOffset = consumed - carry;
                    ReadOnlySpan<byte> window = buffer.AsSpan(0, windowLen);

                    if (!placeholderOffset.HasValue && placeholderBytes.Length > 0)
                    {
                        int hit = window.IndexOf(placeholderBytes);
                        if (hit >= 0) placeholderOffset = baseOffset + hit;
                    }

                    if (bundleOffsets.Count < 16 && bundleSignature.Length > 0)
                    {
                        int cursor = 0;
                        while (cursor <= windowLen - bundleSignature.Length && bundleOffsets.Count < 16)
                        {
                            int found = window.Slice(cursor).IndexOf(bundleSignature);
                            if (found < 0) break;
                            int idx = cursor + found;
                            long abs = baseOffset + idx;
                            if (bundleOffsets.Count == 0 || bundleOffsets[bundleOffsets.Count - 1] != abs)
                                bundleOffsets.Add(abs);
                            cursor = idx + 1;
                        }
                    }

                    if (checkStringMarkers && !hasStringEvidence)
                    {
                        if (window.IndexOf(HostFxrAscii) >= 0 ||
                            window.IndexOf(HostFxrUtf16) >= 0 ||
                            window.IndexOf(RuntimeConfigAscii) >= 0 ||
                            window.IndexOf(RuntimeConfigUtf16) >= 0)
                        {
                            hasStringEvidence = true;
                        }
                    }

                    if (dllHitCount < maxDllHits)
                    {
                        // Only process .dll matches whose start falls inside the newly read portion (avoid duplicates from carry)
                        // except on the final chunk where trailing context ends at EOF.
                        int scanStart = Math.Max(0, carry - DllNeedle.Length + 1);
                        int scanLimit = (consumed + read < streamLength)
                            ? Math.Max(scanStart, windowLen - maxBindingLength)
                            : windowLen;
                        int cursor = scanStart;
                        while (cursor <= scanLimit - DllNeedle.Length && dllHitCount < maxDllHits)
                        {
                            int found = window.Slice(cursor, scanLimit - cursor).IndexOf(DllNeedle);
                            if (found < 0) break;
                            int idx = cursor + found;
                            long abs = baseOffset + idx;
                            if (abs >= consumed - (DllNeedle.Length - 1) || consumed == 0)
                            {
                                dllHitCount++;
                                ExtractBindingCandidate(window, idx, maxBindingLength, candidates);
                            }
                            cursor = idx + 1;
                        }
                    }

                    consumed += read;
                    if (consumed < streamLength)
                    {
                        int keep = Math.Min(padBefore + maxBindingLength, windowLen);
                        if (keep > 0) Buffer.BlockCopy(buffer, windowLen - keep, buffer, 0, keep);
                        carry = keep;
                    }
                }

                string[] sorted = new string[candidates.Count];
                candidates.CopyTo(sorted);
                Array.Sort(sorted, StringComparer.OrdinalIgnoreCase);

                return new DotNetAppHostScanResult
                {
                    PlaceholderOffset = placeholderOffset,
                    BundleSignatureOffsets = bundleOffsets.ToArray(),
                    CandidateBoundAssemblyPaths = sorted,
                    HasAppHostStringEvidence = hasStringEvidence
                };
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }

        public static string[] FindBindingCandidatesFromBuffer(byte[] bytes, int maxBindingLength)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            var candidates = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            ReadOnlySpan<byte> window = bytes;
            int cursor = 0;
            while (cursor <= window.Length - DllNeedle.Length)
            {
                int found = window.Slice(cursor).IndexOf(DllNeedle);
                if (found < 0) break;
                int idx = cursor + found;
                ExtractBindingCandidate(window, idx, maxBindingLength, candidates);
                cursor = idx + 1;
            }
            string[] sorted = new string[candidates.Count];
            candidates.CopyTo(sorted);
            Array.Sort(sorted, StringComparer.OrdinalIgnoreCase);
            return sorted;
        }

        private static void ExtractBindingCandidate(ReadOnlySpan<byte> window, int dllIndex, int maxBindingLength, HashSet<string> candidates)
        {
            int backMin = Math.Max(0, dllIndex - maxBindingLength);
            int prevNul = window.Slice(backMin, dllIndex - backMin).LastIndexOf((byte)0);
            int start = prevNul >= 0 ? backMin + prevNul + 1 : backMin;

            int afterDll = dllIndex + DllNeedle.Length;
            int fwdMax = Math.Min(window.Length, start + maxBindingLength);
            int nextNul = afterDll < fwdMax ? window.Slice(afterDll, fwdMax - afterDll).IndexOf((byte)0) : -1;
            int end = nextNul >= 0 ? afterDll + nextNul : fwdMax;
            int len = end - start;
            if (len <= 4 || len > maxBindingLength) return;

            ReadOnlySpan<byte> slice = window.Slice(start, len);
            // Must end with .dll (case-insensitive)
            if (slice[len - 4] != (byte)'.' ||
                (slice[len - 3] | 0x20) != 'd' ||
                (slice[len - 2] | 0x20) != 'l' ||
                (slice[len - 1] | 0x20) != 'l') return;

            // Reject control chars, invalid Windows path chars, leading backslash, or drive-letter rooted paths.
            if (slice[0] == (byte)'\\') return;
            if (len >= 3 && slice[1] == (byte)':' && (slice[2] == (byte)'\\' || slice[2] == (byte)'/') &&
                ((uint)((slice[0] | 0x20) - 'a') <= ('z' - 'a'))) return;
            if (slice.IndexOfAny(InvalidPathBytes) >= 0) return;

            string candidate = Encoding.UTF8.GetString(slice);
            candidates.Add(candidate);
        }

        public static DotNetBundleHeader ReadBundleFromSignatureOffsets(
            Stream stream,
            long[] signatureOffsets,
            int maxEntries,
            long maxRuntimeConfigBytes,
            bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (signatureOffsets == null || signatureOffsets.Length == 0) return null;
            long original = stream.Position;
            DotNetBundleHeader latest = null;
            Span<byte> offsetBuf = stackalloc byte[8];
            try
            {
                foreach (long sigOffset in signatureOffsets)
                {
                    if (sigOffset < 8) continue;
                    stream.Position = sigOffset - 8;
                    if (ReadExact(stream, offsetBuf) < 8) continue;
                    long headerOffset = BinaryPrimitives.ReadInt64LittleEndian(offsetBuf);
                    if (headerOffset <= 0 || headerOffset + 60 > stream.Length) continue;
                    try
                    {
                        DotNetBundleHeader parsed = ReadSingleBundle(stream, headerOffset, sigOffset, maxEntries, maxRuntimeConfigBytes);
                        if (parsed != null && (latest == null || parsed.HeaderOffset > latest.HeaderOffset))
                            latest = parsed;
                    }
                    catch { continue; }
                }
                return latest;
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }

        public static DotNetBundleEntry[] ReadBundleEntries(Stream stream, long headerOffset, int maxEntries, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            long original = stream.Position;
            try
            {
                DotNetBundleHeader parsed = ReadSingleBundle(stream, headerOffset, 0, maxEntries, 0);
                return parsed.Entries;
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }

        private static DotNetBundleHeader ReadSingleBundle(Stream stream, long headerOffset, long sigOffset, int maxEntries, long maxRuntimeConfigBytes)
        {
            stream.Position = headerOffset;
            using var reader = new BinaryReader(stream, Encoding.UTF8, leaveOpen: true);
            uint major = reader.ReadUInt32();
            uint minor = reader.ReadUInt32();
            int count = reader.ReadInt32();
            if (!((major == 2 || major == 6) && minor == 0))
                throw new InvalidDataException($"Unsupported .NET bundle manifest version {major}.{minor}.");
            if (count <= 0 || count > maxEntries)
                throw new InvalidDataException($"The .NET bundle embedded-file count '{count}' is outside the parser limit.");

            string bundleId = Read7BitString(reader, 32768);
            if (string.IsNullOrEmpty(bundleId)) throw new InvalidDataException("Empty .NET bundle ID.");
            long depsOffset = reader.ReadInt64();
            long depsSize = reader.ReadInt64();
            long rcOffset = reader.ReadInt64();
            long rcSize = reader.ReadInt64();
            ulong flags = reader.ReadUInt64();

            var entries = new DotNetBundleEntry[count];
            long streamLength = stream.Length;
            for (int i = 0; i < count; i++)
            {
                long offset = reader.ReadInt64();
                long size = reader.ReadInt64();
                long compSize = major >= 6 ? reader.ReadInt64() : 0;
                byte type = reader.ReadByte();
                string relPath = Read7BitString(reader, 32768);
                long storedSize = compSize > 0 ? compSize : size;
                if (offset < 0 || size < 0 || compSize < 0 || storedSize > streamLength || offset > streamLength - storedSize)
                    throw new InvalidDataException($"The .NET bundle entry '{relPath}' points outside the file.");
                entries[i] = new DotNetBundleEntry
                {
                    RelativePath = relPath.Replace('\\', '/'),
                    Offset = offset,
                    Size = size,
                    CompressedSize = compSize,
                    Type = type
                };
            }

            string rcJson = null;
            if (maxRuntimeConfigBytes > 0 && rcOffset > 0 && rcSize > 0 && rcSize < maxRuntimeConfigBytes && rcOffset + rcSize <= streamLength)
            {
                int rcLen = (int)rcSize;
                byte[] rcBuf = ArrayPool<byte>.Shared.Rent(rcLen);
                try
                {
                    stream.Position = rcOffset;
                    stream.ReadExactly(rcBuf.AsSpan(0, rcLen));
                    rcJson = Encoding.UTF8.GetString(rcBuf.AsSpan(0, rcLen));
                }
                finally { ArrayPool<byte>.Shared.Return(rcBuf); }
            }

            return new DotNetBundleHeader
            {
                HeaderOffset = headerOffset,
                SignatureOffset = sigOffset,
                MajorVersion = major,
                MinorVersion = minor,
                EmbeddedFileCount = count,
                BundleId = bundleId,
                DepsJsonOffset = depsOffset,
                DepsJsonSize = depsSize,
                RuntimeConfigJsonOffset = rcOffset,
                RuntimeConfigJsonSize = rcSize,
                RuntimeConfigJson = rcJson,
                Flags = flags,
                IsNetCoreApp3CompatMode = (flags & 1UL) != 0,
                Entries = entries
            };
        }

        private static string Read7BitString(BinaryReader reader, int maxBytes)
        {
            int length = 0;
            int shift = 0;
            bool terminated = false;
            for (int i = 0; i < 5; i++)
            {
                byte value = reader.ReadByte();
                length |= (value & 0x7F) << shift;
                if ((value & 0x80) == 0) { terminated = true; break; }
                shift += 7;
            }
            if (!terminated || length < 0 || length > maxBytes)
                throw new InvalidDataException("The .NET bundle contains an invalid string length.");
            if (length == 0) return string.Empty;
            byte[] rented = length > 256 ? ArrayPool<byte>.Shared.Rent(length) : null;
            try
            {
                Span<byte> buf = rented != null ? rented.AsSpan(0, length) : stackalloc byte[length];
                int read = reader.Read(buf);
                if (read != length) throw new InvalidDataException("The .NET bundle string is truncated.");
                return Encoding.UTF8.GetString(buf);
            }
            finally { if (rented != null) ArrayPool<byte>.Shared.Return(rented); }
        }

        private static int ReadExact(Stream stream, Span<byte> destination)
        {
            int total = 0;
            while (total < destination.Length)
            {
                int read = stream.Read(destination.Slice(total));
                if (read <= 0) break;
                total += read;
            }
            return total;
        }
    }
}
