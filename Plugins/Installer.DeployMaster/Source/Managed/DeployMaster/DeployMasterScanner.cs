// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Text;

namespace Dumplings.DeployMaster
{
    public sealed class DeployMasterFileTableCandidate
    {
        public string TableKind { get; set; }
        public int TableOffset { get; set; }
        public int TableEndOffset { get; set; }
        public int EmbeddedCount { get; set; }
        public long[] Offsets { get; set; }
        public long[] RawSizes { get; set; }
        public long[] StoredSizes { get; set; }
        public ulong[] TimestampValues { get; set; }
        public ulong[] AttributeValues { get; set; }
        public uint[] Crc32Values { get; set; }
    }

    public static class DeployMasterScanner
    {
        public static bool[] ScanUtf16Switches(byte[] buffer, int length, string[] switches)
        {
            if (buffer is null) throw new ArgumentNullException(nameof(buffer));
            if (switches is null) throw new ArgumentNullException(nameof(switches));
            int validLen = Math.Min(Math.Max(0, length), buffer.Length);
            ReadOnlySpan<byte> span = buffer.AsSpan(0, validLen);
            var results = new bool[switches.Length];
            for (int i = 0; i < switches.Length; i++)
            {
                string sw = switches[i];
                if (string.IsNullOrEmpty(sw)) continue;
                byte[] pat = Encoding.Unicode.GetBytes(sw);
                results[i] = span.IndexOf(pat) >= 0;
            }
            return results;
        }

        public static int[] FindNameBlockCandidateOffsets(byte[] metadata, int catalogIndex, int maximumPaddingBytes)
        {
            if (metadata is null) throw new ArgumentNullException(nameof(metadata));
            if (catalogIndex > metadata.Length) throw new ArgumentOutOfRangeException(nameof(catalogIndex));

            ReadOnlySpan<byte> span = metadata;
            int searchStart = Math.Max(0, catalogIndex - 1048576);
            var offsets = new List<int>();

            for (int index = searchStart; index + 4 <= catalogIndex; index++)
            {
                long size = BinaryPrimitives.ReadInt32LittleEndian(span.Slice(index, 4));
                if (size == 0 || size == int.MinValue) continue;
                long endIndex;
                if (size < 0)
                {
                    endIndex = index + 4L - size;
                }
                else
                {
                    if (index + 8 > catalogIndex || size > 1048576) continue;
                    long storedSize = BinaryPrimitives.ReadInt32LittleEndian(span.Slice(index + 4, 4));
                    if (storedSize <= 0) continue;
                    endIndex = index + 8L + storedSize;
                }
                if (endIndex > catalogIndex || (catalogIndex - endIndex) > maximumPaddingBytes) continue;
                offsets.Add(index);
            }

            return offsets.ToArray();
        }

        public static DeployMasterFileTableCandidate[] FindFileTableCandidates(
          byte[] metadata,
          long identityEnd,
          long packageDataOffset,
          long streamLength,
          string tableKind,
          int maximumEntries)
        {
            if (metadata is null) throw new ArgumentNullException(nameof(metadata));

            ReadOnlySpan<byte> span = metadata;
            ulong identityEndU = (ulong)identityEnd;
            ulong streamLenU = (ulong)streamLength;
            var candidates = new List<DeployMasterFileTableCandidate>();
            var boundaries = new List<long>(64);
            Span<byte> headerPattern = stackalloc byte[8];
            int minEmbedded = string.Equals(tableKind, "Legacy", StringComparison.OrdinalIgnoreCase) ? 1 : 0;

            for (int index = 0; index + 48 <= span.Length; index++)
            {
                ulong firstOffset = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(index, 8));
                if (firstOffset < identityEndU || firstOffset >= streamLenU) continue;
                ulong secondOffset = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(index + 8, 8));
                if (secondOffset <= firstOffset || secondOffset >= streamLenU) continue;

                if (index >= 8)
                {
                    ulong prevOffset = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(index - 8, 8));
                    if (prevOffset >= identityEndU && prevOffset < firstOffset) continue;
                }

                boundaries.Clear();
                int cursor = index;
                bool hasPackageDataOffset = false;
                while (boundaries.Count < maximumEntries && cursor + 8 <= span.Length)
                {
                    ulong val = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(cursor, 8));
                    if (val < identityEndU || val >= streamLenU) break;
                    if (boundaries.Count > 0 && val <= (ulong)boundaries[boundaries.Count - 1]) break;
                    long signedVal = (long)val;
                    if (signedVal == packageDataOffset) hasPackageDataOffset = true;
                    boundaries.Add(signedVal);
                    cursor += 8;
                }

                if (boundaries.Count < 2 || !hasPackageDataOffset) continue;

                int maxEmbedded = Math.Min(32, maximumEntries - boundaries.Count);
                for (int embeddedCount = minEmbedded; embeddedCount <= maxEmbedded; embeddedCount++)
                {
                    int entryCount = boundaries.Count + embeddedCount;
                    long serializedSize = (8L * boundaries.Count) + (36L * entryCount);
                    if (entryCount > maximumEntries || index + serializedSize > span.Length) break;

                    var rawSizes = new long[entryCount];
                    bool valid = true;
                    for (int e = 0; e < entryCount; e++)
                    {
                        ulong v = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(cursor + (8 * e), 8));
                        if (v == 0 || v > (ulong)long.MaxValue) { valid = false; break; }
                        rawSizes[e] = (long)v;
                    }
                    if (!valid) continue;

                    int storedSizeOffset = cursor + (8 * entryCount);
                    var storedSizes = new long[entryCount];
                    for (int e = 0; e < entryCount; e++)
                    {
                        ulong v = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(storedSizeOffset + (8 * e), 8));
                        if (v == 0 || v > (ulong)rawSizes[e]) { valid = false; break; }
                        storedSizes[e] = (long)v;
                    }
                    if (!valid) continue;

                    var offsets = new long[entryCount];
                    int embeddedSearchOffset = 0;
                    for (int e = 0; e < embeddedCount; e++)
                    {
                        if (rawSizes[e] > uint.MaxValue || storedSizes[e] > uint.MaxValue) { valid = false; break; }
                        BinaryPrimitives.WriteUInt32LittleEndian(headerPattern.Slice(0, 4), (uint)storedSizes[e]);
                        BinaryPrimitives.WriteUInt32LittleEndian(headerPattern.Slice(4, 4), (uint)rawSizes[e]);

                        int searchLimit = index - embeddedSearchOffset;
                        int matchOffset = -1;
                        int matchCount = 0;
                        int scanPos = embeddedSearchOffset;
                        while (scanPos < index)
                        {
                            int rel = span.Slice(scanPos, index - scanPos).IndexOf(headerPattern);
                            if (rel < 0) break;
                            int foundAt = scanPos + rel;
                            if (foundAt + 8L + storedSizes[e] <= index)
                            {
                                matchOffset = foundAt;
                                matchCount++;
                                if (matchCount > 1) break;
                            }
                            scanPos = foundAt + 1;
                        }
                        if (matchCount != 1) { valid = false; break; }
                        offsets[e] = identityEnd + matchOffset + 8L;
                        embeddedSearchOffset = matchOffset + 8 + (int)storedSizes[e];
                    }
                    if (!valid) continue;

                    for (int b = 0; b < boundaries.Count; b++)
                    {
                        offsets[embeddedCount + b] = boundaries[b];
                    }

                    for (int e = 0; e < entryCount; e++)
                    {
                        if (offsets[e] + storedSizes[e] > streamLength) { valid = false; break; }
                        if (e >= embeddedCount && e + 1 < entryCount && offsets[e] + storedSizes[e] > offsets[e + 1])
                        {
                            valid = false;
                            break;
                        }
                    }
                    if (!valid) continue;

                    int timestampOffset = storedSizeOffset + (8 * entryCount);
                    int attributeOffset = timestampOffset + (8 * entryCount);
                    int crcOffset = attributeOffset + (8 * entryCount);
                    var timestamps = new ulong[entryCount];
                    var attributes = new ulong[entryCount];
                    var crc32s = new uint[entryCount];
                    for (int e = 0; e < entryCount; e++)
                    {
                        timestamps[e] = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(timestampOffset + (8 * e), 8));
                        attributes[e] = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(attributeOffset + (8 * e), 8));
                        crc32s[e] = BinaryPrimitives.ReadUInt32LittleEndian(span.Slice(crcOffset + (4 * e), 4));
                    }

                    candidates.Add(new DeployMasterFileTableCandidate
                    {
                        TableKind = tableKind,
                        TableOffset = index,
                        TableEndOffset = crcOffset + (4 * entryCount),
                        EmbeddedCount = embeddedCount,
                        Offsets = offsets,
                        RawSizes = rawSizes,
                        StoredSizes = storedSizes,
                        TimestampValues = timestamps,
                        AttributeValues = attributes,
                        Crc32Values = crc32s
                    });
                }
            }

            return candidates.ToArray();
        }
    }
}
