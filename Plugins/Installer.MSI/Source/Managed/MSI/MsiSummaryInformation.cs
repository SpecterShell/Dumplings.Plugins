// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiSummaryEvidence
    {
        public string Template { get; internal set; }
        public string Architecture { get; internal set; }
        public string RevisionNumber { get; internal set; }
        public string PackageCode { get; internal set; }
        public string CreatingApplication { get; internal set; }
        public bool CreatingApplicationDecodingLossy { get; internal set; }
    }

    public sealed class MsiSnapshotSummary
    {
        public string Template { get; internal set; }
        public string CreatingApp { get; internal set; }
        public string Comments { get; internal set; }
        public int WordCount { get; internal set; }
        public string RevisionNumber { get; internal set; }
        public string PackageCode { get; internal set; }
    }

    internal static class MsiSummaryInformation
    {
        internal const string StreamName = "\u0005SummaryInformation";
        private const int MaxBytes = 64 * 1024;
        private const uint CodePage = 1, Comments = 6, Template = 7, Revision = 9, WordCount = 15, CreatingApp = 18;
        private const uint VtI2 = 2, VtI4 = 3, VtLpstr = 30;
        private static readonly Guid FormatId = new Guid("f29f85e0-4ff9-1068-ab91-08002b27b3d9");

        internal static MsiSummaryEvidence Read(MemberStream stream) => Parse(stream.ReadAll(MaxBytes));

        internal static MsiSummaryEvidence Parse(byte[] data)
        {
            var values = ParseValues(data, snapshot: false);
            return new MsiSummaryEvidence
            {
                Template = values.Template,
                Architecture = Architecture(values.Template),
                RevisionNumber = values.Revision,
                PackageCode = PackageCode(values.Revision),
                CreatingApplication = values.Application,
                CreatingApplicationDecodingLossy = values.Lossy
            };
        }

        internal static MsiSnapshotSummary ReadSnapshot(MemberStream stream) => ParseSnapshot(stream.ReadAll(MaxBytes));

        internal static MsiSnapshotSummary ParseSnapshot(byte[] data)
        {
            var values = ParseValues(data, snapshot: true);
            return new MsiSnapshotSummary
            {
                Template = values.Template,
                CreatingApp = values.Application,
                Comments = values.Comments,
                WordCount = values.WordCount,
                RevisionNumber = values.Revision,
                PackageCode = PackageCode(values.Revision)
            };
        }

        private static (string Template, string Revision, string Application, bool Lossy, string Comments, int WordCount)
            ParseValues(byte[] data, bool snapshot)
        {
            // MS-OLEPS: one property set with the SummaryInformation FMTID. Section offsets
            // are stream-relative, while property offsets are relative to the section itself.
            const int headerSize = 48;
            if (data.Length < headerSize || U16(data, 0) != 0xfffe || U16(data, 2) > 1 ||
                U32(data, 24) != 1 || new Guid(data.AsSpan(28, 16)) != FormatId)
                throw Invalid("invalid property-set header.");

            uint start = U32(data, 44);
            if (start < headerSize || (start & 3) != 0 || start > data.Length - 8)
                throw Invalid("property-set offset is outside the stream or unaligned.");
            ReadOnlySpan<byte> section = data.AsSpan((int)start);
            uint size = U32(section, 0), count = U32(section, 4);
            if (size < 8 || size > section.Length || count > (size - 8) / 8)
                throw Invalid("property-set size or index count is outside the section.");
            section = section.Slice(0, (int)size);

            int indexEnd = 8 + (int)count * 8;
            var offsets = new Dictionary<uint, int>((int)count);
            var order = new List<int>((int)count);
            for (int i = 8; i < indexEnd; i += 8)
            {
                uint offset = U32(section, i + 4);
                if (offset < indexEnd || (offset & 3) != 0 || offset > size - 4)
                    throw Invalid("a property offset is outside the value area or unaligned.");
                if (!offsets.TryAdd(U32(section, i), (int)offset)) throw Invalid("duplicate property ID.");
                order.Add((int)offset);
            }
            order.Sort();
            for (int i = 1; i < order.Count; i++)
                if (order[i] == order[i - 1]) throw Invalid("duplicate property offset.");

            var codePageValue = Property(section, offsets, order, CodePage);
            if (codePageValue.Length < 8 || U32(codePageValue, 0) != VtI2)
                throw Invalid("missing or invalid VT_I2 code page.");
            int codePage = U16(codePageValue, 4);
            Encoding encoding = MsiPartialReader.GetEncoding(codePage, "MSI SummaryInformation");
            string template = ReadString(Property(section, offsets, order, Template), encoding);
            string revision = ReadString(Property(section, offsets, order, Revision), encoding);
            string comments = snapshot ? ReadString(Property(section, offsets, order, Comments), encoding) : null;
            int words = snapshot ? ReadWordCount(Property(section, offsets, order, WordCount)) : 0;
            var applicationValue = Property(section, offsets, order, CreatingApp);
            string application;
            bool lossy = false;
            try { application = ReadString(applicationValue, encoding); }
            catch (DecoderFallbackException) when (codePage == 0)
            {
                // Windows Installer replaces undecodable bytes in legacy ANSI creating-app labels.
                encoding.DecoderFallback = new DecoderReplacementFallback("\uFFFD");
                application = ReadString(applicationValue, encoding);
                lossy = true;
            }
            return (template, revision, application, lossy, comments, words);
        }

        private static ReadOnlySpan<byte> Property(ReadOnlySpan<byte> section, Dictionary<uint, int> offsets, List<int> order, uint id)
        {
            if (!offsets.TryGetValue(id, out int start)) return default;
            int next = order.BinarySearch(start) + 1;
            int end = next < order.Count ? order[next] : section.Length;
            return section.Slice(start, end - start);
        }

        private static string ReadString(ReadOnlySpan<byte> property, Encoding encoding)
        {
            if (property.IsEmpty) return null;
            if (property.Length < 8 || U32(property, 0) != VtLpstr) throw Invalid("expected VT_LPSTR for a requested value.");
            uint size = U32(property, 4);
            bool unicode = encoding.CodePage == 1200;
            if (size > property.Length - 8 || (unicode && (size & 1) != 0))
                throw Invalid("string length crosses the next property or is unaligned for UTF-16.");
            if (size == 0) return string.Empty;
            var characters = property.Slice(8, (int)size);
            if (characters[characters.Length - 1] != 0 || (unicode && characters[characters.Length - 2] != 0))
                throw Invalid("string lacks its declared null terminator.");
            // Real property sets can count multiple trailing NULs in Size. They are not content.
            return encoding.GetString(characters).TrimEnd('\0');
        }

        private static int ReadWordCount(ReadOnlySpan<byte> property)
        {
            if (property.IsEmpty) return 0;
            if (property.Length < 8 || U32(property, 0) != VtI4)
                throw Invalid("expected a complete VT_I4 WordCount.");
            return unchecked((int)U32(property, 4));
        }

        private static string PackageCode(string revision) =>
            Guid.TryParseExact(revision, "B", out var code) ? code.ToString("B").ToUpperInvariant() : null;

        private static string Architecture(string template)
        {
            if (template == null) return null;
            int separator = template.IndexOf(';');
            string platform = (separator < 0 ? template : template.Substring(0, separator)).Trim();
            switch (platform.ToUpperInvariant())
            {
                case "": // Windows Installer defaults an empty platform field to Intel.
                case "INTEL": return "x86";
                case "X64":
                case "AMD64": return "x64";
                case "INTEL64": return "ia64";
                case "ARM": return "arm";
                case "ARM64": return "arm64";
                default: return null;
            }
        }

        private static PartialReadException Invalid(string detail) => Malformed("MSI SummaryInformation: " + detail);
    }
}
