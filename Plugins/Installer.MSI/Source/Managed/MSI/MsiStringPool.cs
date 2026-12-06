// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Collections.Generic;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    internal sealed class MsiStringPool
    {
        private const string NameAlphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._";
        private static readonly sbyte[] NameAlphabetIndex = CreateNameAlphabetIndex();

        private static sbyte[] CreateNameAlphabetIndex()
        {
            sbyte[] map = new sbyte[128];
            Array.Fill(map, (sbyte)-1);
            for (int i = 0; i < NameAlphabet.Length; i++) map[NameAlphabet[i]] = (sbyte)i;
            return map;
        }

        private static int GetAlphabetIndex(char c) => c < 128 ? NameAlphabetIndex[c] : -1;
        internal const int MaxTableBytes = 2 * 1024 * 1024;
        private readonly MemberStream data;
        private readonly Encoding encoding;
        private readonly List<(long Offset, uint Length)> strings;
        internal int Width { get; }

        internal MsiStringPool(MemberStream poolStream, MemberStream data)
        {
            this.data = data;
            if (poolStream.Length > MaxTableBytes) throw Limit("A requested MSI metadata stream exceeds the size limit.");
            int poolLen = (int)poolStream.Length;
            if (poolLen < 4 || poolLen % 4 != 0) throw Malformed("The MSI string pool has an invalid length.");
            byte[] rented = ArrayPool<byte>.Shared.Rent(poolLen);
            try
            {
                ReadOnlySpan<byte> pool = rented.AsSpan(0, poolLen);
                poolStream.ReadAllInto(rented.AsSpan(0, poolLen));
                uint flags = U32(pool, 0);
                Width = (flags & 0x80000000) == 0 ? 2 : 3;
                encoding = MsiPartialReader.GetEncoding((int)(flags & 0x7fffffff));

                strings = new List<(long, uint)>(poolLen / 4) { (0, 0) };
                // Index offsets without reading unreferenced strings from _StringData.
                long offset = 0;
                for (int i = 4; i < poolLen; i += 4)
                {
                    uint length = U16(pool, i);
                    if (length == 0 && U16(pool, i + 2) != 0)
                    {
                        i += 4;
                        if (i == poolLen) throw Malformed("The MSI string pool has a truncated extended length.");
                        length = U32(pool, i);
                        if (length <= ushort.MaxValue) throw Malformed("Invalid MSI extended string length.");
                    }
                    if (length > data.Length - offset) throw Malformed("The MSI string pool points outside _StringData.");
                    strings.Add((offset, length));
                    offset += length;
                }
                if (offset != data.Length) throw Malformed("The MSI string pool does not account for _StringData length.");
            }
            finally { ArrayPool<byte>.Shared.Return(rented); }
        }

        internal int Reference(ReadOnlySpan<byte> table, int offset) =>
            U16(table, offset) | (Width == 3 ? table[offset + 2] << 16 : 0);

        internal bool IsDefined(int index) => index > 0 && index < strings.Count && strings[index].Length != 0;

        internal string Decode(int index, int maximum, string source = "MSI table")
        {
            if (!IsDefined(index)) throw Malformed("An MSI table references a missing string.");
            var value = strings[index];
            if (value.Length > maximum) throw Limit($"An {source} string exceeds the size limit.");
            int byteLen = (int)value.Length;
            byte[] rented = byteLen > 256 ? ArrayPool<byte>.Shared.Rent(byteLen) : null;
            try
            {
                Span<byte> buffer = rented != null ? rented.AsSpan(0, byteLen) : stackalloc byte[byteLen];
                data.Read(value.Offset, buffer);
                string text = encoding.GetString(buffer);
                if (text.IndexOf('\0') >= 0) throw Malformed($"An {source} string contains a NUL.");
                return text;
            }
            finally
            {
                if (rented != null) ArrayPool<byte>.Shared.Return(rented);
            }
        }

        internal void ValidateDataChain() => data.CheckLastLink();

        internal static string TableName(string name) => EncodeName(name, table: true);

        internal static string RootStreamName(string name) =>
            name[0] == '\u0005' ? name : EncodeName(name, table: false); // OLE property sets use literal names.

        internal static string DecodeExportableRootStreamName(string encoded)
            => DecodeRootStreamName(encoded, requireCanonical: true);

        internal static string DecodeRootStreamName(string encoded, bool requireCanonical)
        {
            if (encoded.IndexOf('\0') >= 0) return null;
            if (encoded[0] == '\u0005') return encoded;
            Span<char> decoded = stackalloc char[2 * encoded.Length];
            int count = 0;
            foreach (char value in encoded)
            {
                if (value >= '\u3800' && value < '\u4800')
                {
                    int packed = value - '\u3800';
                    decoded[count++] = NameAlphabet[packed & 63];
                    decoded[count++] = NameAlphabet[packed >> 6];
                }
                else if (value >= '\u4800' && value < '\u4840') decoded[count++] = NameAlphabet[value - '\u4800'];
                else if (value == '\u4840') return null;
                else decoded[count++] = value;
            }
            string name = new string(decoded.Slice(0, count));
            // A noncanonical directory name cannot be selected by the logical-name exporter.
            return !requireCanonical || string.Equals(RootStreamName(name), encoded, StringComparison.Ordinal) ? name : null;
        }

        private static string EncodeName(string name, bool table)
        {
            int maxChars = name.Length + (table ? 1 : 0);
            if (maxChars <= 256)
            {
                Span<char> buf = stackalloc char[maxChars];
                int pos = 0;
                if (table) buf[pos++] = '\u4840';
                for (int i = 0; i < name.Length; i++)
                {
                    int one = GetAlphabetIndex(name[i]);
                    if (one < 0) { buf[pos++] = name[i]; continue; }
                    int two = i + 1 < name.Length ? GetAlphabetIndex(name[i + 1]) : -1;
                    if (two < 0) buf[pos++] = (char)(0x4800 + one);
                    else { buf[pos++] = (char)(0x3800 + one + (two << 6)); i++; }
                }
                return new string(buf.Slice(0, pos));
            }
            var encoded = new StringBuilder(maxChars);
            if (table) encoded.Append('\u4840');
            for (int i = 0; i < name.Length; i++)
            {
                int one = GetAlphabetIndex(name[i]);
                if (one < 0) { encoded.Append(name[i]); continue; }
                int two = i + 1 < name.Length ? GetAlphabetIndex(name[i + 1]) : -1;
                if (two < 0) encoded.Append((char)(0x4800 + one));
                else { encoded.Append((char)(0x3800 + one + (two << 6))); i++; }
            }
            return encoded.ToString();
        }
    }
}
