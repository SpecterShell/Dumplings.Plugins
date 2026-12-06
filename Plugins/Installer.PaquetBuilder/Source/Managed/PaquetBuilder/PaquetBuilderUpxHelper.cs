// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers.Binary;
using System.IO;

namespace Dumplings.PaquetBuilder
{
    public static class PaquetBuilderUpxHelper
    {
        private const uint AdlerMod = 65521u;
        private const int AdlerNMax = 5552;

        public static uint ComputeAdler32(byte[] bytes)
        {
            if (bytes is null) throw new ArgumentNullException(nameof(bytes));
            uint s1 = 1u;
            uint s2 = 0u;
            int index = 0;
            int len = bytes.Length;

            while (len > 0)
            {
                int chunk = len < AdlerNMax ? len : AdlerNMax;
                int end = index + chunk;
                for (; index < end; index++)
                {
                    s1 += bytes[index];
                    s2 += s1;
                }
                s1 %= AdlerMod;
                s2 %= AdlerMod;
                len -= chunk;
            }

            return (s2 << 16) | s1;
        }

        public static void UnfilterCallJmp26(byte[] expandedBytes, int codeOffset, int sizeOfCode, byte filterMarker)
        {
            if (expandedBytes is null) throw new ArgumentNullException(nameof(expandedBytes));
            uint markerPrefix = (uint)filterMarker << 24;
            int codeEnd = codeOffset + sizeOfCode - 5;
            Span<byte> span = expandedBytes;

            for (int cursor = codeOffset; cursor < codeEnd; cursor++)
            {
                byte op = span[cursor];
                if ((op != 0xE8 && op != 0xE9) || span[cursor + 1] != filterMarker) continue;
                uint encodedTarget = BinaryPrimitives.ReadUInt32BigEndian(span.Slice(cursor + 1, 4));
                uint relativeTarget = unchecked((uint)((long)encodedTarget - (cursor - codeOffset) - 1 - codeOffset - markerPrefix));
                BinaryPrimitives.WriteUInt32LittleEndian(span.Slice(cursor + 1, 4), relativeTarget);
                cursor += 4;
            }
        }

        public static void ApplyUpxRelocations(
          byte[] expandedBytes,
          int compressedRelocationOffset,
          int originalHeaderOffset,
          bool is64Bit,
          ulong imageBase,
          ulong firstSectionVirtualAddress)
        {
            if (expandedBytes is null) throw new ArgumentNullException(nameof(expandedBytes));
            Span<byte> span = expandedBytes;
            int cursor = compressedRelocationOffset;
            long relocationTarget = -4;
            int count = 0;
            int pointerSize = is64Bit ? 8 : 4;

            while (true)
            {
                if (cursor >= originalHeaderOffset) throw new InvalidDataException("The Paquet Builder UPX relocation stream is unterminated.");
                int deltaPrefix = span[cursor++];
                if (deltaPrefix == 0) break;

                long delta;
                if (deltaPrefix < 0xF0)
                {
                    delta = deltaPrefix;
                }
                else
                {
                    if (cursor + 2 > originalHeaderOffset) throw new InvalidDataException("The Paquet Builder UPX relocation delta is truncated.");
                    delta = ((long)(deltaPrefix & 0x0F) << 16) + BinaryPrimitives.ReadUInt16LittleEndian(span.Slice(cursor, 2));
                    cursor += 2;
                    if (delta == 0)
                    {
                        if (cursor + 4 > originalHeaderOffset) throw new InvalidDataException("The Paquet Builder UPX extended relocation delta is truncated.");
                        delta = BinaryPrimitives.ReadUInt32LittleEndian(span.Slice(cursor, 4));
                        cursor += 4;
                    }
                }

                if (delta < 4) throw new InvalidDataException("The Paquet Builder UPX relocation stream contains overlapping fixups.");
                relocationTarget += delta;
                if (relocationTarget < 0 || relocationTarget + pointerSize > originalHeaderOffset)
                {
                    throw new InvalidDataException("A Paquet Builder UPX relocation points outside the expanded image.");
                }

                int targetIdx = (int)relocationTarget;
                if (pointerSize == 4)
                {
                    uint relPtr = BinaryPrimitives.ReadUInt32BigEndian(span.Slice(targetIdx, 4));
                    uint absPtr = unchecked((uint)(relPtr + imageBase + firstSectionVirtualAddress));
                    BinaryPrimitives.WriteUInt32LittleEndian(span.Slice(targetIdx, 4), absPtr);
                }
                else
                {
                    ulong relPtr64 = BinaryPrimitives.ReadUInt64BigEndian(span.Slice(targetIdx, 8));
                    ulong absPtr64 = unchecked(relPtr64 + imageBase + firstSectionVirtualAddress);
                    BinaryPrimitives.WriteUInt64LittleEndian(span.Slice(targetIdx, 8), absPtr64);
                }

                if (++count > 1048576) throw new InvalidDataException("The Paquet Builder UPX relocation count exceeds the parser limit.");
            }
        }
    }
}
