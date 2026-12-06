// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    // These are authored conditions, not validated identities or effective installer properties.
    public sealed class MsiTransformSummary
    {
        public string Template { get; internal set; }
        public string LastSavedBy { get; internal set; }
        public string RevisionNumber { get; internal set; }
        public ushort? ValidationFlags { get; internal set; }
        public ushort? ErrorFlags { get; internal set; }
    }

    internal static class MsiTransformSummaryReader
    {
        private static readonly Guid SummaryFormat = new Guid("f29f85e0-4ff9-1068-ab91-08002b27b3d9");

        // MS-OLEPS property framing and Microsoft Windows Installer's Summary Information
        // Stream Property Set. PID 8, 9 and 16 differ from the base MSI interpretation.
        internal static MsiTransformSummary Read(MemberStream stream)
        {
            byte[] data = stream.ReadAll(64 * 1024);
            if (data.Length < 48 || U16(data, 0) != 0xfffe || U16(data, 2) > 1 ||
                U32(data, 24) != 1 || new Guid(data.AsSpan(28, 16)) != SummaryFormat)
                throw Invalid("invalid property-set header.");
            uint start = U32(data, 44);
            if (start < 48 || start > data.Length - 8 || (start & 3) != 0)
                throw Invalid("invalid section offset.");
            var section = data.AsSpan((int)start);
            uint size = U32(section, 0), count = U32(section, 4);
            if (size < 8 || size > section.Length || count > (size - 8) / 8)
                throw Invalid("invalid section size or property count.");
            section = section.Slice(0, (int)size);

            int indexEnd = 8 + (int)count * 8;
            var index = new (int Offset, uint Id)[count];
            var seen = new HashSet<uint>();
            for (int i = 0; i < index.Length; i++)
            {
                uint id = U32(section, 8 + i * 8), offset = U32(section, 12 + i * 8);
                if (!seen.Add(id) || offset < indexEnd || offset > size - 4 || (offset & 3) != 0)
                    throw Invalid("invalid property ID or value offset.");
                index[i] = ((int)offset, id);
            }
            Array.Sort(index, (a, b) => a.Offset.CompareTo(b.Offset));
            var codePage = Property(section, index, 1);
            if (codePage.Length < 8 || U32(codePage, 0) != 2) throw Invalid("missing or invalid VT_I2 code page.");
            Encoding encoding = MsiPartialReader.GetEncoding(U16(codePage, 4), "MST/MSP SummaryInformation");
            var result = new MsiTransformSummary
            {
                Template = ReadString(Property(section, index, 7), encoding),
                LastSavedBy = ReadString(Property(section, index, 8), encoding),
                RevisionNumber = ReadString(Property(section, index, 9), encoding)
            };
            var flags = Property(section, index, 16);
            if (!flags.IsEmpty)
            {
                if (flags.Length < 8 || U32(flags, 0) != 3) throw Invalid("invalid VT_I4 Character Count.");
                uint word = U32(flags, 4);
                result.ValidationFlags = (ushort)(word >> 16);
                result.ErrorFlags = (ushort)word;
            }
            return result;
        }

        private static ReadOnlySpan<byte> Property(ReadOnlySpan<byte> section, (int Offset, uint Id)[] index, uint id)
        {
            ReadOnlySpan<byte> value = default;
            for (int i = 0; i < index.Length; i++)
            {
                int end = i + 1 < index.Length ? index[i + 1].Offset : section.Length;
                int start = index[i].Offset;
                if (end - start < 4) throw Invalid("overlapping property values.");
                if (index[i].Id == id) value = section.Slice(start, end - start);
            }
            return value;
        }

        private static string ReadString(ReadOnlySpan<byte> value, Encoding encoding)
        {
            if (value.IsEmpty) return null;
            if (value.Length < 8 || U32(value, 0) != 30) throw Invalid("expected VT_LPSTR.");
            uint size = U32(value, 4);
            if (size > value.Length - 8 || (encoding.CodePage == 1200 && (size & 1) != 0))
                throw Invalid("string length crosses the property boundary or is unaligned.");
            if (size == 0) return string.Empty;
            string text = encoding.GetString(value.Slice(8, (int)size));
            if (text.Length == 0 || text[text.Length - 1] != '\0') throw Invalid("unterminated string.");
            text = text.TrimEnd('\0');
            if (text.Contains('\0')) throw Invalid("embedded string terminator.");
            return text;
        }

        private static PartialReadException Invalid(string detail) => Malformed("MST/MSP SummaryInformation: " + detail);
    }
}
