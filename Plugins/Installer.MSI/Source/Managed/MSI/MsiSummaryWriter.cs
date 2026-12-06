// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers.Binary;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public static partial class MsiSafeWriter
    {
        /// <summary>
        /// Edits named scalar properties in the SummaryInformation stream in a new,
        /// unsigned base MSI copy. Keys use DTF property names without regard to case.
        /// Supply typed text, Int32-compatible integers, UTC DateTime or DateTimeOffset
        /// values. Explicit null deletes a property; omitted properties remain unchanged.
        /// Both input and output property sets are limited to 64 KiB.
        /// </summary>
        public static MsiWriteResult SetSummaryProperties(string path, string destinationPath, IDictionary properties) =>
            SetSummaryProperties(path, destinationPath, properties, null);

        /// <summary>
        /// Requires an explicit code page to create a missing summary stream. For an
        /// existing stream the supplied code page must match; no conversion is performed.
        /// </summary>
        public static MsiWriteResult SetSummaryProperties(string path, string destinationPath, IDictionary properties, int? codePage)
        {
            if (codePage is < 0 or > ushort.MaxValue) throw new ArgumentOutOfRangeException(nameof(codePage));
            var changes = MsiSummaryWriter.ReadChanges(properties);
            const string name = MsiSummaryInformation.StreamName;
            return WriteCopy(path, destinationPath, "SummaryInformation", member =>
            {
                bool create = !member.FindStreams(new[] { name }).TryGetValue(name, out var stream);
                if (create && !codePage.HasValue)
                    throw new FileNotFoundException("The base MSI has no SummaryInformation stream. Supply an explicit CodePage to create it.");
                var output = create ? MsiSummaryWriter.Create(codePage.Value, changes) :
                    MsiSummaryWriter.Edit(stream, changes, codePage);
                return output == null ? Array.Empty<StreamEdit>() :
                    new[] { new StreamEdit(name, 0, new MemoryStream(output, writable: false), true, Create: create) };
            });
        }
    }

    internal static class MsiSummaryWriter
    {
        private const int MaxBytes = 64 * 1024, HeaderSize = 48;
        private const uint CodePage = 1, Security = 19;
        private const uint VtI2 = 2, VtI4 = 3, VtLpstr = 30, VtFileTime = 64;
        private static readonly Guid FormatId = new Guid("f29f85e0-4ff9-1068-ab91-08002b27b3d9");

        private readonly record struct Property(uint Id, uint Type);
        internal readonly record struct Change(string Name, uint Id, uint Type, object Value);
        private static readonly Dictionary<string, Property> Supported = new Dictionary<string, Property>(StringComparer.OrdinalIgnoreCase)
        {
            ["Title"] = new Property(2, VtLpstr),
            ["Subject"] = new Property(3, VtLpstr),
            ["Author"] = new Property(4, VtLpstr),
            ["Keywords"] = new Property(5, VtLpstr),
            ["Comments"] = new Property(6, VtLpstr),
            ["Template"] = new Property(7, VtLpstr),
            ["LastSavedBy"] = new Property(8, VtLpstr),
            ["RevisionNumber"] = new Property(9, VtLpstr),
            ["LastPrintTime"] = new Property(11, VtFileTime),
            ["CreateTime"] = new Property(12, VtFileTime),
            ["LastSaveTime"] = new Property(13, VtFileTime),
            ["PageCount"] = new Property(14, VtI4),
            ["WordCount"] = new Property(15, VtI4),
            ["CreatingApp"] = new Property(18, VtLpstr),
            ["Security"] = new Property(Security, VtI4)
        };

        internal static SortedDictionary<uint, Change> ReadChanges(IDictionary properties)
        {
            if (properties == null || properties.Count == 0 || properties.Count > Supported.Count)
                throw new ArgumentException("Supply one or more supported MSI SummaryInformation property edits.", nameof(properties));
            var changes = new SortedDictionary<uint, Change>();
            foreach (DictionaryEntry item in properties)
            {
                if (item.Key is not string name || !Supported.TryGetValue(name, out var property))
                    throw new ArgumentException($"Unsupported base MSI SummaryInformation property '{item.Key}'.", nameof(properties));
                if (!changes.TryAdd(property.Id, new Change(name, property.Id, property.Type, item.Value)))
                    throw new ArgumentException($"Duplicate MSI SummaryInformation property '{name}'.", nameof(properties));
            }
            return changes;
        }

        // MS-OLEPS simple property set: a 48-byte stream header points to one section.
        // The section contains its size/count, (property ID, section-relative offset)
        // pairs, then the aligned values. Only edited values are serialized here.
        internal static byte[] Create(int codePage, SortedDictionary<uint, Change> changes)
        {
            // Validate the requested encoding even for a summary with no new text.
            var encoding = GetTextEncoding(codePage);
            var header = new byte[HeaderSize];
            BinaryPrimitives.WriteUInt16LittleEndian(header, 0xfffe);
            // Version 0, no system identifier, and GUID_NULL for the property-set CLSID.
            BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(24), 1);
            FormatId.TryWriteBytes(header.AsSpan(28, 16));
            BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(44), HeaderSize);
            var page = new byte[8];
            BinaryPrimitives.WriteUInt32LittleEndian(page, VtI2);
            BinaryPrimitives.WriteUInt16LittleEndian(page.AsSpan(4), (ushort)codePage);

            var values = new List<(uint Id, ReadOnlyMemory<byte> Bytes)>(changes.Count + 1) { (CodePage, page) };
            foreach (var edit in changes.Values)
                if (edit.Value != null) values.Add((edit.Id, EncodeValue(edit, codePage, encoding)));
            return Serialize(header, values, default, default);
        }

        internal static byte[] Edit(MemberStream stream, SortedDictionary<uint, Change> changes, int? expectedCodePage, int? targetCodePage = null)
        {
            byte[] original = stream.ReadAll(MaxBytes);
            if (original.Length < HeaderSize || U16(original, 0) != 0xfffe || U16(original, 2) > 1 ||
                U32(original, 24) != 1 || new Guid(original.AsSpan(28, 16)) != FormatId)
                throw Invalid("invalid property-set header.");

            uint start = U32(original, 44);
            if (start < HeaderSize || (start & 3) != 0 || start > original.Length - 8)
                throw Invalid("invalid section offset.");
            var section = original.AsMemory((int)start);
            uint size = U32(section.Span, 0), count = U32(section.Span, 4);
            if (size < 8 || size > section.Length || (size & 3) != 0 || count == 0 || count > (size - 8) / 8)
                throw Invalid("invalid section size or property count.");
            section = section.Slice(0, (int)size);

            int indexEnd = 8 + (int)count * 8;
            var offsets = new (uint Id, int Offset)[count];
            var seen = new HashSet<uint>();
            for (int i = 0; i < offsets.Length; i++)
            {
                uint id = U32(section.Span, 8 + i * 8), offset = U32(section.Span, 12 + i * 8);
                if (!seen.Add(id) || offset < indexEnd || offset > size - 4 || (offset & 3) != 0)
                    throw Invalid("duplicate property ID or invalid value offset.");
                offsets[i] = (id, (int)offset);
            }
            Array.Sort(offsets, (a, b) => a.Offset.CompareTo(b.Offset));

            var raw = new Dictionary<uint, ReadOnlyMemory<byte>>(offsets.Length);
            for (int i = 0; i < offsets.Length; i++)
            {
                var (id, at) = offsets[i];
                int end = i + 1 == offsets.Length ? section.Length : offsets[i + 1].Offset;
                if (end - at < 4) throw Invalid("overlapping property values.");
                raw.Add(id, section.Slice(at, end - at));
            }
            if (!raw.TryGetValue(CodePage, out var page) || page.Length < 8 || U32(page.Span, 0) != VtI2)
                throw Invalid("missing or invalid VT_I2 code page.");
            int codePage = U16(page.Span, 4);
            bool transcode = targetCodePage.HasValue && targetCodePage.Value != codePage;
            if (expectedCodePage.HasValue && expectedCodePage.Value != codePage)
                throw new NotSupportedException($"The existing MSI SummaryInformation code page is {codePage}, not {expectedCodePage.Value}. Code-page conversion is unsupported.");
            foreach (var property in Supported.Values)
                if (raw.TryGetValue(property.Id, out var value)) ValidateKnownValue(value.Span, property.Type, codePage);
            if (raw.TryGetValue(Security, out var security) && U32(security.Span, 0) == VtI4 && U32(security.Span, 4) == 4)
                throw new NotSupportedException("MSI SummaryInformation enforces read-only editing (Security = 4).");

            var values = new List<(uint Id, ReadOnlyMemory<byte> Bytes)>(offsets.Length + changes.Count);
            bool changed = transcode;
            foreach (var (id, _) in offsets)
            {
                var value = raw[id];
                if (transcode)
                {
                    uint type = U32(value.Span, 0);
                    if (id == CodePage)
                    {
                        var replacement = value.ToArray();
                        BinaryPrimitives.WriteUInt16LittleEndian(replacement.AsSpan(4), (ushort)targetCodePage.Value);
                        value = replacement;
                    }
                    else if (type == VtLpstr)
                    {
                        ValidateKnownValue(value.Span, VtLpstr, codePage);
                        int countBytes = (int)U32(value.Span, 4), terminator = codePage == 1200 ? 2 : 1;
                        string text = countBytes == 0 ? "" : GetTextEncoding(codePage).GetString(value.Span.Slice(8, countBytes - terminator));
                        value = EncodeValue(new Change($"Property{id}", id, VtLpstr, text), targetCodePage.Value);
                    }
                    else if (id == 0 || type is not (0 or VtI2 or VtI4 or 19 or VtFileTime or 31))
                        throw new NotSupportedException("An opaque SummaryInformation value cannot be safely transcoded.");
                }
                if (changes.TryGetValue(id, out var edit))
                {
                    if (edit.Value == null) { changed = true; continue; }
                    var replacement = EncodeValue(edit, transcode ? targetCodePage.Value : codePage);
                    changed |= !value.Span.SequenceEqual(replacement);
                    value = replacement;
                }
                values.Add((id, value));
            }
            foreach (var edit in changes.Values)
            {
                if (edit.Value == null || raw.ContainsKey(edit.Id)) continue;
                values.Add((edit.Id, EncodeValue(edit, transcode ? targetCodePage.Value : codePage)));
                changed = true;
            }
            if (!changed) return null;

            // Preserve the header and padding outside the edited property values. Rebuild
            // offsets in physical order, as required by MS-OLEPS, after any size changes.
            var leading = section.Slice(indexEnd, offsets[0].Offset - indexEnd);
            var trailing = original.AsSpan((int)start + section.Length);
            return Serialize(original.AsSpan(0, (int)start), values, leading.Span, trailing);
        }

        private static byte[] Serialize(ReadOnlySpan<byte> header, List<(uint Id, ReadOnlyMemory<byte> Bytes)> values,
            ReadOnlySpan<byte> leading, ReadOnlySpan<byte> trailing)
        {
            int endOfIndex = 8 + values.Count * 8;
            int newSize = endOfIndex + leading.Length;
            foreach (var value in values) newSize += value.Bytes.Length;
            int outputSize = header.Length + newSize + trailing.Length;
            if (outputSize > MaxBytes) throw Limit("The edited MSI SummaryInformation exceeds 64 KiB.");

            var output = new byte[outputSize];
            header.CopyTo(output);
            var outputSection = output.AsSpan(header.Length, newSize);
            BinaryPrimitives.WriteUInt32LittleEndian(outputSection, (uint)newSize);
            BinaryPrimitives.WriteUInt32LittleEndian(outputSection.Slice(4), (uint)values.Count);
            leading.CopyTo(outputSection.Slice(endOfIndex));
            int position = endOfIndex + leading.Length;
            for (int i = 0; i < values.Count; i++)
            {
                var (id, bytes) = values[i];
                BinaryPrimitives.WriteUInt32LittleEndian(outputSection.Slice(8 + i * 8), id);
                BinaryPrimitives.WriteUInt32LittleEndian(outputSection.Slice(12 + i * 8), (uint)position);
                bytes.Span.CopyTo(outputSection.Slice(position));
                position += bytes.Length;
            }
            trailing.CopyTo(output.AsSpan(header.Length + newSize));
            return output;
        }

        private static void ValidateKnownValue(ReadOnlySpan<byte> value, uint type, int codePage)
        {
            uint observed = U32(value, 0);
            if (observed == 0) return; // Some writers use a VT_EMPTY slot instead of omitting an unset value.
            if (observed != type) throw Invalid("a known property has an unexpected variant type.");
            int minimum = type == VtFileTime ? 12 : 8;
            if (value.Length < minimum) throw Invalid("a typed property is truncated.");
            if (type != VtLpstr) return;
            uint length = U32(value, 4);
            int terminator = codePage == 1200 ? 2 : 1;
            if (length == 0) return;
            if (length > value.Length - 8 || length < terminator || terminator == 2 && (length & 1) != 0 ||
                value[7 + (int)length] != 0 || terminator == 2 && value[6 + (int)length] != 0)
                throw Invalid("an LPSTR length or terminator is outside its value.");
        }

        private static byte[] EncodeValue(Change change, int codePage, Encoding encoding = null)
        {
            if (change.Type == VtLpstr) return EncodeText(change, codePage, encoding);
            var bytes = new byte[change.Type == VtFileTime ? 12 : 8];
            BinaryPrimitives.WriteUInt32LittleEndian(bytes, change.Type);
            if (change.Type == VtFileTime)
            {
                DateTime time = change.Value switch
                {
                    DateTimeOffset value => value.UtcDateTime,
                    DateTime value when value.Kind == DateTimeKind.Utc => value,
                    _ => throw new ArgumentException($"Summary property '{change.Name}' requires a UTC DateTime or DateTimeOffset.")
                };
                BinaryPrimitives.WriteInt64LittleEndian(bytes.AsSpan(4), time.ToFileTimeUtc());
            }
            else
            {
                int number = MsiScalar.Integer(change.Value);
                if (change.Id == Security && number != 0 && number != 2 && number != 4)
                    throw new ArgumentException("MSI SummaryInformation Security must be 0, 2, or 4.");
                BinaryPrimitives.WriteInt32LittleEndian(bytes.AsSpan(4), number);
            }
            return bytes;
        }

        private static Encoding GetTextEncoding(int codePage)
        {
            Encoding encoder = MsiPartialReader.GetEncoding(codePage == 0 ? 20127 : codePage, "MSI SummaryInformation");
            encoder.EncoderFallback = EncoderFallback.ExceptionFallback;
            int terminator = codePage == 1200 ? 2 : 1;
            if (encoder.GetByteCount("\0") != terminator)
                throw new NotSupportedException($"SummaryInformation code page {codePage} does not use the expected string terminator width.");
            return encoder;
        }

        private static byte[] EncodeText(Change change, int codePage, Encoding encoder)
        {
            if (change.Value is not string text || text.IndexOf('\0') >= 0)
                throw new ArgumentException($"Summary property '{change.Name}' requires text without embedded nulls.");
            if (text.Length > MaxBytes) throw Limit("The edited MSI SummaryInformation text exceeds 64 KiB.");
            encoder ??= GetTextEncoding(codePage);
            int terminator = codePage == 1200 ? 2 : 1;
            try
            {
                int length = encoder.GetByteCount(text);
                int padded = (length + terminator + 3) & ~3;
                if (padded > MaxBytes - 8) throw Limit("The edited MSI SummaryInformation text exceeds 64 KiB.");
                var result = new byte[8 + padded];
                BinaryPrimitives.WriteUInt32LittleEndian(result, VtLpstr);
                BinaryPrimitives.WriteUInt32LittleEndian(result.AsSpan(4), (uint)(length + terminator));
                var characters = result.AsSpan(8, length);
                encoder.GetBytes(text.AsSpan(), characters);
                if (encoder.GetString(characters) != text)
                    throw new EncoderFallbackException("The encoded value does not round-trip.");
                return result;
            }
            catch (EncoderFallbackException error)
            {
                throw new ArgumentException($"Summary property '{change.Name}' cannot be encoded losslessly in code page {codePage}.", error);
            }
        }

        private static PartialReadException Invalid(string detail) => Malformed("MSI SummaryInformation: " + detail);
    }
}
