// SPDX-License-Identifier: GPL-3.0-or-later
using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Text;

namespace Dumplings.InstallerParsers.NSIS
{
    // Walk one NUL-terminated operand in the caller's decompressed string table.
    // No copy of the table or token list is retained by the simulator.
    public sealed class NsisStringReader
    {
        private readonly byte[] block;
        private readonly Encoding ansi;
        private readonly int width, end, firstControl;
        private static readonly string[] LegacyKinds = { "Skip", "Var", "Shell", "Lang" };
        private static readonly string[] ModernKinds = { "Lang", "Shell", "Var", "Skip" };
        private readonly string[] kinds;
        private readonly bool contiguousNumber;
        private int position;

        public sealed class ControlCounts
        {
            public int Nsis2 { get; internal set; }
            public int Nsis3 { get; internal set; }
            public int Park { get; internal set; }
            public bool StrongNsis3 { get; internal set; }
        }

        // Keep the format detector's low-byte boundary heuristic distinct from
        // the literal reader, which requires a complete NUL code unit.
        public static ControlCounts CountLayoutControls(byte[] table, bool unicode)
        {
            var counts = new ControlCounts();
            int step = unicode ? 2 : 1;
            for (int i = unicode ? 2 : 0; i <= table.Length - 2 * step; i += step)
            {
                if (table[i] != 0) continue;
                int code = unicode ? BinaryPrimitives.ReadUInt16LittleEndian(table.AsSpan(i + 2, 2)) : table[i + 1];
                if (code >= 1 && code <= 4)
                {
                    counts.Nsis3++;
                    if (code == 3 && i <= table.Length - 3 * step)
                    {
                        int operand = unicode ? BinaryPrimitives.ReadUInt16LittleEndian(table.AsSpan(i + 4, 2)) : table[i + 2];
                        int mask = unicode ? 0x8080 : 0x80;
                        if ((operand & mask) == mask) counts.StrongNsis3 = true;
                    }
                }
                else if (code >= 252 && code <= 255) counts.Nsis2++;
                else if (code >= 0xE000 && code <= 0xE003) counts.Park++;
            }
            return counts;
        }

        // Feature detection uses decoded text (including the encoding's
        // replacement fallback), unlike the raw code units of opcode operands.
        public static HashSet<string> CollectTerminatedStrings(byte[] table, bool unicode, Encoding encoding)
        {
            var strings = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int step = unicode ? 2 : 1;
            int start = 0;
            for (int i = 0; i <= table.Length - step; i += step)
            {
                if (table[i] != 0 || (unicode && table[i + 1] != 0)) continue;
                if (i > start)
                {
                    string text = encoding.GetString(table, start, i - start).Trim();
                    if (text.Length != 0) strings.Add(text);
                }
                start = i + step;
            }
            return strings;
        }

        public NsisStringReader(byte[] block, int offset, bool unicode, string route, Encoding ansi)
        {
            this.block = block;
            this.ansi = ansi;
            width = unicode ? 2 : 1;
            end = block.Length - block.Length % width;
            position = offset >= 0 && offset < end / width ? offset * width : end;
            // Park ANSI uses ordinary NSIS 2 strings despite its different command ABI.
            switch (route)
            {
                case "nsis2-ansi": firstControl = 252; kinds = LegacyKinds; break;
                case "park-unicode": firstControl = 0xE000; kinds = LegacyKinds; contiguousNumber = true; break;
                case "nsis3-ansi":
                case "nsis3-unicode": firstControl = 1; kinds = ModernKinds; break;
                default: throw new ArgumentException("Unknown NSIS string layout: " + route, nameof(route));
            }
        }

        private int Peek() => position == end ? 0 : width == 1 ? block[position]
            : BinaryPrimitives.ReadUInt16LittleEndian(block.AsSpan(position, 2));

        private void SkipLiteral()
        {
            for (int ch; (ch = Peek()) != 0 && (uint)(ch - firstControl) >= kinds.Length; position += width) { }
        }

        public string ReadLiteral()
        {
            int start = position;
            SkipLiteral();
            return DecodeLiteral(start, position - start);
        }

        // The caller handles negative language references, invalid offsets and controls.
        public string ReadPlainLiteralAt(int offset)
        {
            if (offset < 0 || offset >= end / width) return null;
            int start = position = offset * width;
            SkipLiteral();
            return Peek() == 0 ? DecodeLiteral(start, position - start) : null;
        }

        private string DecodeLiteral(int start, int length)
        {
            if (length == 0) return string.Empty;
            if (width == 1) return ansi.GetString(block, start, length);

            // Preserve raw UTF-16 code units, including unpaired surrogates, as
            // the old char-by-char builder did. A decoding fallback would alter them.
            return string.Create(length / 2, (block, start), (chars, src) =>
            {
                for (int i = 0; i < chars.Length; i++)
                    chars[i] = (char)BinaryPrimitives.ReadUInt16LittleEndian(src.block.AsSpan(src.start + 2 * i, 2));
            });
        }

        public ushort Payload { get; private set; }
        public int Number => contiguousNumber ? Payload & 0x7FFF : (Payload & 0x7F) | ((Payload & 0x7F00) >> 1);

        public string EscapedLiteral(bool symbolic) => symbolic || width == 2
            ? ((char)Payload).ToString() : ansi.GetString(new byte[] { (byte)Payload });

        public int[] ReadVariableIndices()
        {
            HashSet<int> indices = null;
            while (true)
            {
                SkipLiteral();
                string kind = ReadControl();
                if (kind == null) break;
                if (kind == "Var") (indices ??= new HashSet<int>()).Add(Number);
            }
            if (indices == null) return Array.Empty<int>();
            int[] result = new int[indices.Count];
            indices.CopyTo(result);
            return result;
        }

        // Called after ReadLiteral. A missing or NUL payload terminates the
        // operand, even when bytes for another string follow in the table.
        public string ReadControl()
        {
            int index = Peek() - firstControl;
            if ((uint)index >= kinds.Length) return null;
            position += width;
            int value = Peek();
            if (value == 0) return null;
            position += width;
            string kind = kinds[index];
            if (width == 1 && kind != "Skip")
            {
                int high = Peek();
                if (high == 0) return null;
                position++;
                value |= high << 8;
            }
            Payload = (ushort)value;
            return kind;
        }
    }
}
