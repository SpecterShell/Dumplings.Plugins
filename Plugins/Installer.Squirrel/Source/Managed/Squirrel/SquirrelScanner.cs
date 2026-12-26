// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;

namespace Dumplings.Squirrel
{
    public sealed class BundleLocatorHit
    {
        public long SignatureOffset { get; set; }
        public long Offset { get; set; }
        public long Length { get; set; }
        public bool IsVelopackSetup { get; set; }
        public bool HasInstallLocation { get; set; }
        public bool HasLog { get; set; }
    }

    public sealed class NuspecStreamReadResult
    {
        public bool Supported { get; set; }
        public bool MultipleNuspecs { get; set; }
        public bool ExceededEntryLimit { get; set; }
        public bool ExceededStreamLimit { get; set; }
        public string FullName { get; set; }
        public byte[] Bytes { get; set; }
    }

    public static class SquirrelScanner
    {
        private const int ChunkSize = 65536;

        public static BundleLocatorHit[] ScanBundleHeaders(
          Stream stream,
          byte[] signature,
          byte[] setupMarker,
          byte[] installLocationMarker,
          byte[] logMarker,
          int maximumSignatures,
          long maximumLauncherBytes)
        {
            if (stream is null) throw new ArgumentNullException(nameof(stream));
            if (signature is null || signature.Length == 0) throw new ArgumentNullException(nameof(signature));
            if (maximumSignatures <= 0) return Array.Empty<BundleLocatorHit>();

            long streamLength = stream.Length;
            long scanLimit = Math.Min(maximumLauncherBytes, streamLength);
            if (scanLimit < signature.Length) return Array.Empty<BundleLocatorHit>();

            int maxPattern = signature.Length;
            if (setupMarker is not null && setupMarker.Length > maxPattern) maxPattern = setupMarker.Length;
            if (installLocationMarker is not null && installLocationMarker.Length > maxPattern) maxPattern = installLocationMarker.Length;
            if (logMarker is not null && logMarker.Length > maxPattern) maxPattern = logMarker.Length;
            int overlap = maxPattern - 1;

            var sigOffsets = new List<long>(Math.Min(maximumSignatures, 8));
            long firstSetupOffset = -1;
            long firstInstallLocOffset = -1;
            long firstLogOffset = -1;

            byte[] buffer = ArrayPool<byte>.Shared.Rent(ChunkSize + overlap);
            long savedPosition = stream.Position;
            try
            {
                stream.Position = 0;
                long filePos = 0;
                int carry = 0;
                long nextMinSigOffset = 0;

                while (filePos < scanLimit)
                {
                    int toRead = (int)Math.Min(ChunkSize, scanLimit - filePos);
                    int read = ReadUpTo(stream, buffer, carry, toRead);
                    if (read == 0) break;

                    int valid = carry + read;
                    long baseOffset = filePos - carry;
                    ReadOnlySpan<byte> span = buffer.AsSpan(0, valid);

                    if (sigOffsets.Count < maximumSignatures)
                    {
                        int searchStart = nextMinSigOffset > baseOffset ? (int)Math.Min(valid, nextMinSigOffset - baseOffset) : 0;
                        while (searchStart < valid && sigOffsets.Count < maximumSignatures)
                        {
                            int rel = span.Slice(searchStart).IndexOf(signature);
                            if (rel < 0) break;
                            int matchIndex = searchStart + rel;
                            long matchOffset = baseOffset + matchIndex;
                            sigOffsets.Add(matchOffset);
                            searchStart = matchIndex + 1;
                            nextMinSigOffset = matchOffset + 1;
                        }
                    }

                    if (firstSetupOffset < 0 && setupMarker is not null && setupMarker.Length > 0)
                    {
                        int idx = span.IndexOf(setupMarker);
                        if (idx >= 0) firstSetupOffset = baseOffset + idx;
                    }
                    if (firstInstallLocOffset < 0 && installLocationMarker is not null && installLocationMarker.Length > 0)
                    {
                        int idx = span.IndexOf(installLocationMarker);
                        if (idx >= 0) firstInstallLocOffset = baseOffset + idx;
                    }
                    if (firstLogOffset < 0 && logMarker is not null && logMarker.Length > 0)
                    {
                        int idx = span.IndexOf(logMarker);
                        if (idx >= 0) firstLogOffset = baseOffset + idx;
                    }

                    filePos += read;
                    if (filePos >= scanLimit) break;

                    if (overlap > 0)
                    {
                        carry = Math.Min(overlap, valid);
                        Buffer.BlockCopy(buffer, valid - carry, buffer, 0, carry);
                    }
                }

                if (sigOffsets.Count == 0) return Array.Empty<BundleLocatorHit>();

                var seen = new HashSet<string>(StringComparer.Ordinal);
                var validCandidates = new List<(long SigOffset, long Offset, long Length)>(sigOffsets.Count);
                Span<byte> header = stackalloc byte[16];
                long maxNeededMarkerOffset = 0;

                for (int i = 0; i < sigOffsets.Count; i++)
                {
                    long sigOffset = sigOffsets[i];
                    if (sigOffset < 16) continue;
                    stream.Position = sigOffset - 16;
                    if (ReadExact(stream, header) < 16) continue;
                    long offset = BinaryPrimitives.ReadInt64LittleEndian(header.Slice(0, 8));
                    long length = BinaryPrimitives.ReadInt64LittleEndian(header.Slice(8, 8));
                    long locatorEnd = sigOffset + signature.Length;
                    if (offset < locatorEnd || length <= 0 || offset > streamLength || length > streamLength - offset) continue;
                    if (!seen.Add(offset.ToString() + ":" + length.ToString())) continue;
                    validCandidates.Add((sigOffset, offset, length));
                    if (offset > maxNeededMarkerOffset) maxNeededMarkerOffset = offset;
                }

                if (validCandidates.Count == 0) return Array.Empty<BundleLocatorHit>();

                // If any valid candidate payload starts past scanLimit and a marker wasn't found yet, extend scan up to maxNeededMarkerOffset.
                if (maxNeededMarkerOffset > scanLimit && (firstSetupOffset < 0 || firstInstallLocOffset < 0 || firstLogOffset < 0))
                {
                    long extStart = Math.Max(0, scanLimit - overlap);
                    long extLimit = Math.Min(maxNeededMarkerOffset, streamLength);
                    stream.Position = extStart;
                    filePos = extStart;
                    carry = 0;

                    while (filePos < extLimit && (firstSetupOffset < 0 || firstInstallLocOffset < 0 || firstLogOffset < 0))
                    {
                        int toRead = (int)Math.Min(ChunkSize, extLimit - filePos);
                        int read = ReadUpTo(stream, buffer, carry, toRead);
                        if (read == 0) break;
                        int valid = carry + read;
                        long baseOffset = filePos - carry;
                        ReadOnlySpan<byte> span = buffer.AsSpan(0, valid);

                        if (firstSetupOffset < 0 && setupMarker is not null && setupMarker.Length > 0)
                        {
                            int idx = span.IndexOf(setupMarker);
                            if (idx >= 0) firstSetupOffset = baseOffset + idx;
                        }
                        if (firstInstallLocOffset < 0 && installLocationMarker is not null && installLocationMarker.Length > 0)
                        {
                            int idx = span.IndexOf(installLocationMarker);
                            if (idx >= 0) firstInstallLocOffset = baseOffset + idx;
                        }
                        if (firstLogOffset < 0 && logMarker is not null && logMarker.Length > 0)
                        {
                            int idx = span.IndexOf(logMarker);
                            if (idx >= 0) firstLogOffset = baseOffset + idx;
                        }

                        filePos += read;
                        if (filePos >= extLimit) break;
                        if (overlap > 0)
                        {
                            carry = Math.Min(overlap, valid);
                            Buffer.BlockCopy(buffer, valid - carry, buffer, 0, carry);
                        }
                    }
                }

                var hits = new BundleLocatorHit[validCandidates.Count];
                for (int i = 0; i < validCandidates.Count; i++)
                {
                    var c = validCandidates[i];
                    bool isVelopack = firstSetupOffset >= 0 && setupMarker is not null && firstSetupOffset + setupMarker.Length <= c.Offset;
                    bool hasInstallLoc = isVelopack && firstInstallLocOffset >= 0 && installLocationMarker is not null && firstInstallLocOffset + installLocationMarker.Length <= c.Offset;
                    bool hasLog = isVelopack && firstLogOffset >= 0 && logMarker is not null && firstLogOffset + logMarker.Length <= c.Offset;
                    hits[i] = new BundleLocatorHit
                    {
                        SignatureOffset = c.SigOffset,
                        Offset = c.Offset,
                        Length = c.Length,
                        IsVelopackSetup = isVelopack,
                        HasInstallLocation = hasInstallLoc,
                        HasLog = hasLog
                    };
                }

                return hits;
            }
            finally
            {
                stream.Position = savedPosition;
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        public static NuspecStreamReadResult TryReadNuspecFromNupkgStream(Stream entryStream, int maximumNuspecBytes, int maximumEntries) =>
            TryReadNuspecFromNupkgStream(entryStream, maximumNuspecBytes, maximumEntries, 1073741824L);

        public static NuspecStreamReadResult TryReadNuspecFromNupkgStream(Stream entryStream, int maximumNuspecBytes, int maximumEntries, long maximumStreamBytes)
        {
            if (entryStream is null) throw new ArgumentNullException(nameof(entryStream));
            if (maximumStreamBytes < 0) throw new ArgumentOutOfRangeException(nameof(maximumStreamBytes));

            var unsupported = new NuspecStreamReadResult { Supported = false };
            var streamLimitExceeded = new NuspecStreamReadResult { Supported = true, ExceededStreamLimit = true };
            byte[] skipBuffer = ArrayPool<byte>.Shared.Rent(ChunkSize);
            Span<byte> header = stackalloc byte[30];
            int entryCount = 0;
            long totalStreamBytes = 0;
            string foundName = null;
            byte[] foundBytes = null;

            try
            {
                while (true)
                {
                    if (4L > maximumStreamBytes - totalStreamBytes) return streamLimitExceeded;
                    int sigRead = ReadExact(entryStream, header.Slice(0, 4));
                    totalStreamBytes += sigRead;
                    if (sigRead == 0)
                    {
                        // Clean EOF without central directory: fallback to verify ZIP validity.
                        return unsupported;
                    }
                    if (sigRead < 4) return unsupported;

                    uint sig = BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(0, 4));
                    if (sig == 0x02014B50u || sig == 0x06054B50u || sig == 0x06064B50u)
                    {
                        // Reached central directory or end-of-central-directory cleanly.
                        return new NuspecStreamReadResult
                        {
                            Supported = true,
                            FullName = foundName,
                            Bytes = foundBytes
                        };
                    }
                    if (sig != 0x04034B50u) return unsupported;

                    if (26L > maximumStreamBytes - totalStreamBytes) return streamLimitExceeded;
                    int hdrRead = ReadExact(entryStream, header.Slice(4, 26));
                    totalStreamBytes += hdrRead;
                    if (hdrRead < 26) return unsupported;

                    ushort flags = BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(6, 2));
                    ushort method = BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(8, 2));
                    uint compSize = BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(18, 4));
                    uint uncompSize = BinaryPrimitives.ReadUInt32LittleEndian(header.Slice(22, 4));
                    ushort nameLen = BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(26, 2));
                    ushort extraLen = BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(28, 2));

                    // Data descriptor (bit 3), encryption (bit 0/6), ZIP64 sentinel, or unsupported method -> fallback.
                    if ((flags & 0x0049) != 0) return unsupported;
                    if (method != 0 && method != 8) return unsupported;
                    if (compSize == 0xFFFFFFFFu || uncompSize == 0xFFFFFFFFu) return unsupported;
                    if (nameLen == 0) return unsupported;

                    if (nameLen > maximumStreamBytes - totalStreamBytes) return streamLimitExceeded;
                    byte[] nameBuf = nameLen <= skipBuffer.Length ? skipBuffer : new byte[nameLen];
                    int nameRead = ReadExact(entryStream, nameBuf.AsSpan(0, nameLen));
                    totalStreamBytes += nameRead;
                    if (nameRead < nameLen) return unsupported;
                    string rawName = Encoding.UTF8.GetString(nameBuf, 0, nameLen);

                    if (extraLen > 0)
                    {
                        if (extraLen > maximumStreamBytes - totalStreamBytes) return streamLimitExceeded;
                        if (!SkipExact(entryStream, extraLen, skipBuffer)) return unsupported;
                        totalStreamBytes += extraLen;
                    }

                    string normalized = rawName.Replace('\\', '/').TrimStart('/');
                    while (normalized.StartsWith("./", StringComparison.Ordinal)) normalized = normalized.Substring(2);

                    bool isDirectory = normalized.Length == 0 || normalized[normalized.Length - 1] == '/';
                    if (!isDirectory)
                    {
                        if (++entryCount > maximumEntries)
                        {
                            return new NuspecStreamReadResult { Supported = true, ExceededEntryLimit = true };
                        }
                    }

                    bool isTopLevelNuspec = !isDirectory
                      && normalized.IndexOf('/') < 0
                      && normalized.EndsWith(".nuspec", StringComparison.OrdinalIgnoreCase);

                    if (isTopLevelNuspec)
                    {
                        if (foundName is not null)
                        {
                            return new NuspecStreamReadResult { Supported = true, MultipleNuspecs = true };
                        }
                        if (uncompSize > (uint)maximumNuspecBytes || compSize > (uint)Math.Max(maximumNuspecBytes * 2L, 4194304L))
                        {
                            return unsupported;
                        }
                        if (compSize > maximumStreamBytes - totalStreamBytes) return streamLimitExceeded;

                        byte[] compData = new byte[compSize];
                        if (compSize > 0)
                        {
                            int compRead = ReadExact(entryStream, compData);
                            totalStreamBytes += compRead;
                            if (compRead < (int)compSize) return unsupported;
                        }

                        if (method == 0)
                        {
                            foundBytes = compData;
                        }
                        else
                        {
                            using var compMs = new MemoryStream(compData, writable: false);
                            using var deflate = new DeflateStream(compMs, CompressionMode.Decompress);
                            using var outMs = new MemoryStream((int)Math.Min(uncompSize, (uint)maximumNuspecBytes));
                            long total = 0;
                            int n;
                            while ((n = deflate.Read(skipBuffer, 0, skipBuffer.Length)) > 0)
                            {
                                total += n;
                                if (total > maximumNuspecBytes) return unsupported;
                                outMs.Write(skipBuffer, 0, n);
                            }
                            foundBytes = outMs.ToArray();
                        }
                        foundName = rawName;
                    }
                    else
                    {
                        if (compSize > 0)
                        {
                            if (compSize > maximumStreamBytes - totalStreamBytes) return streamLimitExceeded;
                            if (!SkipExact(entryStream, compSize, skipBuffer)) return unsupported;
                            totalStreamBytes += compSize;
                        }
                    }
                }
            }
            catch
            {
                return unsupported;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(skipBuffer);
            }
        }

        private static int ReadUpTo(Stream stream, byte[] buffer, int offset, int count)
        {
            int total = 0;
            while (total < count)
            {
                int n = stream.Read(buffer, offset + total, count - total);
                if (n <= 0) break;
                total += n;
            }
            return total;
        }

        private static int ReadExact(Stream stream, Span<byte> destination)
        {
            int total = 0;
            while (total < destination.Length)
            {
                int n = stream.Read(destination.Slice(total));
                if (n <= 0) break;
                total += n;
            }
            return total;
        }

        private static bool SkipExact(Stream stream, long count, byte[] scratch)
        {
            long remaining = count;
            while (remaining > 0)
            {
                int toRead = (int)Math.Min(scratch.Length, remaining);
                int n = stream.Read(scratch, 0, toRead);
                if (n <= 0) return false;
                remaining -= n;
            }
            return true;
        }
    }
}
