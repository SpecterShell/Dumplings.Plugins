// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiTransformReadInfo
    {
        public string Status { get; internal set; }
        public string Reason { get; internal set; }
        public string Diagnostic { get; internal set; }
        public string Kind { get; internal set; }
        public string StorageName { get; internal set; }
        public long BytesRead { get; internal set; }
        public bool EvidenceOnly => true;
        public string Applicability => "NotEvaluated";
        public bool TransformsApplied => false;
        public bool PatchApplied => false;
        public MsiTransformSummary Summary { get; internal set; }
        public MsiEmbeddedTransform[] EmbeddedTransforms { get; internal set; }
        public MsiTransformTable[] Tables { get; internal set; }
        public MsiTableSchemaChange[] SchemaChanges { get; internal set; } = Array.Empty<MsiTableSchemaChange>();
    }

    public sealed class MsiEmbeddedTransform
    {
        public string StorageName { get; internal set; }
        public MsiTransformSummary Summary { get; internal set; }
    }

    public sealed class MsiTransformTable
    {
        public string Name { get; internal set; }
        public MsiCatalogColumn[] Columns { get; internal set; }
        public MsiTransformRow[] Rows { get; internal set; }
    }

    public enum MsiTransformOperation { Delete, Update, FullRow }

    public sealed class MsiTransformRow
    {
        public MsiTransformOperation Operation { get; internal set; }
        public int RecordOffset { get; internal set; }
        public ushort RawMask { get; internal set; }
        // Bit zero represents the first column. A present null is distinct from an omitted column.
        public uint PresentColumns { get; internal set; }
        public object[] Values { get; internal set; }
    }

    /// <summary>
    /// Reads scalar row evidence against the intended base MSI's schema, or reads patch summary
    /// evidence without a base. Neither operation tests applicability or applies any changes.
    /// </summary>
    public static partial class MsiTransformReader
    {
        private static readonly Guid Transform = new Guid("000c1082-0000-0000-c000-000000000046");
        private static readonly Guid Patch = new Guid("000c1086-0000-0000-c000-000000000046");
        private static readonly string PoolName = MsiStringPool.TableName("_StringPool");
        private static readonly string DataName = MsiStringPool.TableName("_StringData");

        /// <summary>
        /// Decodes a standalone MST, or a named direct MST substorage of an MSP. Offset and
        /// length bound the enclosing CFB relative to the source, not the current position.
        /// The read budget counts source bytes. The source stays open and its position is restored.
        /// </summary>
        public static MsiTransformReadInfo Read(Stream stream, long offset, long? length, int maximumReadBytes,
            MsiCatalogTable[] baseSchema, string storageName = null)
        {
            ArgumentNullException.ThrowIfNull(baseSchema);
            if (storageName != null && (storageName.Length == 0 || storageName.Length > 31 || storageName.Contains('\0')))
                throw new ArgumentException("Provide the literal CFB storage name without a selector prefix.", nameof(storageName));
            return ReadCore(stream, offset, length, maximumReadBytes, baseSchema, storageName);
        }

        /// <summary>Reads only the MSP summary and the summaries of its listed direct transform substorages.</summary>
        public static MsiTransformReadInfo ReadPatchMetadata(Stream stream, long offset, long? length, int maximumReadBytes) =>
            ReadCore(stream, offset, length, maximumReadBytes, null, null);

        private static MsiTransformReadInfo ReadCore(Stream stream, long offset, long? length, int maximumReadBytes,
            MsiCatalogTable[] schema, string storageName)
        {
            ArgumentNullException.ThrowIfNull(stream);
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The source must be readable and seekable.", nameof(stream));
            if (maximumReadBytes <= 0 || maximumReadBytes > 32 * 1024 * 1024)
                throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));
            long available = stream.Length;
            if (offset < 0 || offset > available) throw new ArgumentOutOfRangeException(nameof(offset));
            if (length < 0 || length > available - offset) throw new ArgumentOutOfRangeException(nameof(length));

            long saved = stream.Position;
            var member = new MsiCompoundMember(stream, offset, length ?? available - offset, maximumReadBytes);
            MsiTransformReadInfo result = null;
            try
            {
                member.Open(requireBaseDatabase: false);
                bool patch = schema == null || storageName != null;
                if (member.RootClsid != (patch ? Patch : Transform))
                    throw new PartialReadException(patch ? "NotMsp" : "NotMst", "The CFB root does not match the requested operation.");

                var children = IndexChildren(member.ReadDirectoryTree());
                children.TryGetValue(0, out var root);
                if (schema == null)
                    result = DecodePatch(member, children, root);
                else
                {
                    var entries = root;
                    if (storageName != null)
                    {
                        var storage = FindTransformStorage(root, storageName);
                        storageName = storage.Name;
                        children.TryGetValue(storage.Id, out entries);
                    }
                    result = ReadSelectedTransform(member, entries, schema, storageName);
                }
                result.Status = "Complete";
                result.BytesRead = member.BytesRead;
            }
            catch (PartialReadException ex) { result = Failure(ex.Reason == "NotMsi" ? "NotCompoundFile" : ex.Reason, ex.Message, member.BytesRead); }
            catch (DecoderFallbackException) { result = Failure("Malformed", "An MST or MSP contains invalid encoded text.", member.BytesRead); }
            catch (IOException ex) { result = Failure("ReadError", ex.Message, member.BytesRead); }
            finally
            {
                try { stream.Position = saved; }
                catch (IOException ex)
                {
                    if (result?.Status == "Complete")
                        result = Failure("ReadError", $"Could not restore the source stream position: {ex.Message}", member.BytesRead);
                }
            }
            return result;
        }

        // The copy writer shares its already validated container and selected directory
        // with row and payload reads. All reads consume the same member budget.
        internal static MsiTransformReadInfo ReadSelectedTransform(MsiCompoundMember member,
            Dictionary<string, LayoutEntry> entries, MsiCatalogTable[] schema, string storageName)
        {
            var summary = ReadSummary(member, entries, required: false);
            var tables = DecodeTables(member, entries, schema, (MsiTransformError)(summary?.ErrorFlags ?? 0), out var schemaChanges);
            return new MsiTransformReadInfo
            {
                Status = "Complete",
                Kind = "MST",
                StorageName = storageName,
                Summary = summary,
                Tables = tables,
                SchemaChanges = schemaChanges,
                BytesRead = member.BytesRead
            };
        }

        private static MsiTransformReadInfo DecodePatch(MsiCompoundMember member,
            Dictionary<uint, Dictionary<string, LayoutEntry>> children, Dictionary<string, LayoutEntry> root)
        {
            var summary = ReadSummary(member, root, required: true);
            if (string.IsNullOrEmpty(summary.LastSavedBy))
                throw new PartialReadException("MissingTransformList", "The MSP summary does not list its transform substorages.");
            string[] names = summary.LastSavedBy.Split(';');
            if (names.Length > 256) throw Limit("The MSP transform list exceeds the entry limit.");
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var transforms = new MsiEmbeddedTransform[names.Length];
            for (int i = 0; i < names.Length; i++)
            {
                // Preserve authoring order, including the distinct # companion transform.
                string name = names[i].StartsWith(':') ? names[i].Substring(1) : names[i];
                if (name.Length == 0 || !seen.Add(name)) throw Malformed("The MSP transform list has an empty or duplicate name.");
                var storage = FindTransformStorage(root, name);
                children.TryGetValue(storage.Id, out var entries);
                transforms[i] = new MsiEmbeddedTransform
                {
                    StorageName = storage.Name,
                    Summary = ReadSummary(member, entries, required: true)
                };
            }
            return new MsiTransformReadInfo { Kind = "MSP", Summary = summary, EmbeddedTransforms = transforms };
        }

        private static LayoutEntry FindTransformStorage(Dictionary<string, LayoutEntry> entries, string name)
        {
            if (entries != null && entries.TryGetValue(name, out var entry) && entry.ObjectType == 1 && entry.Clsid == Transform)
                return entry;
            throw new PartialReadException("MissingTransformStorage", $"No direct MST substorage matches '{name}'.");
        }

        private static MsiTransformSummary ReadSummary(MsiCompoundMember member, Dictionary<string, LayoutEntry> entries, bool required)
        {
            if (entries != null && entries.TryGetValue(MsiSummaryInformation.StreamName, out var entry))
            {
                if (entry.ObjectType != 2) throw Malformed("The SummaryInformation entry is not a stream.");
                return MsiTransformSummaryReader.Read(new MemberStream(member, entry.FirstSector, entry.Length));
            }
            if (required) throw new PartialReadException("MissingSummaryInformation", "The patch or a listed transform has no summary stream.");
            return null; // The row framing can be read even when a transform lacks validation metadata.
        }

        private static MsiTransformTable[] DecodeTables(MsiCompoundMember member, Dictionary<string, LayoutEntry> entries,
            MsiCatalogTable[] schema, MsiTransformError errorPolicy, out MsiTableSchemaChange[] schemaChanges)
        {
            schemaChanges = Array.Empty<MsiTableSchemaChange>();
            if (schema.Length > 4096) throw Limit("The supplied base schema exceeds the MSI table limit.");
            var byName = new Dictionary<string, MsiCatalogTable>(StringComparer.Ordinal);
            foreach (var table in schema)
                if (string.IsNullOrEmpty(table?.Name) || !byName.TryAdd(table.Name, table))
                    throw new ArgumentException("The base schema must have unique, nonempty table names.", nameof(schema));

            var tableEntries = new List<(string Name, LayoutEntry Entry)>();
            if (entries != null)
                foreach (var entry in entries.Values)
                {
                    if (entry.ObjectType != 2 || entry.Name[0] != '\u4840' || entry.Name == PoolName || entry.Name == DataName) continue;
                    if (entry.Name.Length == 1) throw Malformed("An MST table has no name.");
                    string name = MsiStringPool.DecodeExportableRootStreamName(entry.Name.Substring(1));
                    if (name == null || MsiStringPool.TableName(name) != entry.Name)
                        throw Malformed("An MST table has a noncanonical stream name.");
                    if (entry.Length == 0) continue;
                    tableEntries.Add((name, entry));
                }
            if (tableEntries.Count == 0) return Array.Empty<MsiTransformTable>();
            if (tableEntries.Count > 512) throw Limit("The MST exceeds the transform table limit.");
            var pool = new MsiStringPool(RequiredStream(member, entries, PoolName), RequiredStream(member, entries, DataName));
            tableEntries.Sort((a, b) => StringComparer.Ordinal.Compare(a.Name, b.Name));
            var strings = new Dictionary<int, string>();
            int rowBudget = 65536, cellBudget = 262144, textBudget = 4 * 1024 * 1024;
            schemaChanges = DecodeSchemaChanges(member, entries, byName, pool, strings, errorPolicy,
                ref rowBudget, ref cellBudget, ref textBudget);
            tableEntries.RemoveAll(table => table.Name == "_Tables" || table.Name == "_Columns");
            var tables = new MsiTransformTable[tableEntries.Count];
            for (int i = 0; i < tables.Length; i++)
            {
                var table = tableEntries[i];
                if (!byName.TryGetValue(table.Name, out var definition))
                    throw new PartialReadException("MissingTableSchema", $"The supplied base schema does not declare MST table '{table.Name}'.");
                var stream = new MemberStream(member, table.Entry.FirstSector, table.Entry.Length);
                tables[i] = DecodeTable(definition, stream.ReadAll(MsiStringPool.MaxTableBytes), pool, strings,
                    ref rowBudget, ref cellBudget, ref textBudget);
            }
            pool.ValidateDataChain();
            return tables;
        }

        private static MemberStream RequiredStream(MsiCompoundMember member, Dictionary<string, LayoutEntry> entries, string name)
        {
            if (!entries.TryGetValue(name, out var entry) || entry.ObjectType != 2)
                throw new PartialReadException("MissingStringTable", "The MST string pool or string data stream is missing.");
            return new MemberStream(member, entry.FirstSector, entry.Length);
        }

        // Format reference only (no copied implementation): Wine 10.0 dlls/msi/table.c,
        // get_transform_record and msi_table_load_transform. Unlike MSI's column vectors,
        // MST tables are sequential variable-width records with a little-endian 16-bit mask.
        private static MsiTransformTable DecodeTable(MsiCatalogTable table, byte[] bytes, MsiStringPool pool,
            Dictionary<int, string> strings, ref int rowBudget, ref int cellBudget, ref int textBudget)
        {
            var columns = table.Columns;
            int count = columns?.Length ?? 0;
            if (count == 0 || count > 32) throw Malformed($"Invalid base column count for MST table '{table.Name}'.");
            uint all = uint.MaxValue >> (32 - count), keys = 0;
            var names = new HashSet<string>(StringComparer.Ordinal);
            var widths = new int[count];
            for (int c = 0; c < count; c++)
            {
                var column = columns[c];
                if (column == null || column.Ordinal != c + 1 || string.IsNullOrEmpty(column.Name) || !names.Add(column.Name))
                    throw Malformed($"Invalid base column layout for MST table '{table.Name}'.");
                if ((column.RawType & 0x2000) != 0) keys |= 1U << c;
                widths[c] = column.StorageType switch
                {
                    "String" => 2,
                    "Int16" or "Binary" => 2,
                    "Int32" => 4,
                    _ => throw new PartialReadException("UnsupportedColumnType", $"Unsupported base column type in MST table '{table.Name}'.")
                };
            }
            if (keys == 0) throw Malformed($"MST table '{table.Name}' has no base primary key.");

            var rows = new List<MsiTransformRow>();
            bool wideStrings = false;
            for (int at = 0; at < bytes.Length;)
            {
                int record = at;
                if (bytes.Length - at < 2) throw Malformed($"Truncated row mask in MST table '{table.Name}' at byte {at}.");
                ushort mask = U16(bytes, at);
                at += 2;
                // Native-generated MSTs begin each table with short references even
                // when the pool has the long-ID flag. Record 0x0003 switches the
                // remaining records in that table to three-byte string references.
                // It is a framing record, not a row or a zero-column full insert.
                if (mask == 3)
                {
                    if (pool.Width != 3 || wideStrings || at == bytes.Length)
                        throw new PartialReadException("UnsupportedRowMask", "Invalid or repeated MST long-string framing record.");
                    wideStrings = true;
                    for (int c = 0; c < count; c++) if (columns[c].StorageType == "String") widths[c] = 3;
                    continue;
                }
                if (--rowBudget < 0 || (cellBudget -= count) < 0) throw Limit("The MST row or cell limit was exceeded.");
                bool full = (mask & 1) != 0;
                if (full && ((mask & 0x00fe) != 0 || (mask >> 8) != count))
                    throw new PartialReadException("UnsupportedRowMask", $"An MST full record does not match the base column count or mask form in '{table.Name}'.");
                if (!full && (((uint)mask & ~all) != 0 || (mask != 0 && ((uint)mask & ~keys) == 0)))
                    throw Malformed($"An invalid masked update in MST table '{table.Name}' at byte {record}.");
                uint present = full ? all : keys | mask;
                var values = new object[count];
                for (int c = 0; c < count; c++)
                {
                    uint bit = 1U << c;
                    if ((present & bit) == 0) continue;
                    int width = widths[c];
                    if (bytes.Length - at < width) throw Malformed($"Truncated field in MST table '{table.Name}' at byte {at}.");
                    var column = columns[c];
                    bool isString = column.StorageType == "String";
                    uint raw = isString ? (uint)(U16(bytes, at) | (width == 3 ? bytes[at + 2] << 16 : 0)) : width == 4 ? U32(bytes, at) : U16(bytes, at);
                    at += width;
                    if (raw == 0)
                    {
                        // All key columns are present in the record. A zero field is an
                        // explicit NULL key part when the base column permits it.
                        if ((keys & bit) != 0 && (column.RawType & 0x1000) == 0)
                            throw Malformed($"A row in MST table '{table.Name}' contains a null primary key in nonnullable column '{column.Name}'.");
                    }
                    else if (column.StorageType == "Binary")
                    {
                        if (raw != 1) throw Malformed("An MST binary field contains a noncanonical stream marker.");
                        values[c] = new MsiBinaryReference();
                    }
                    else if (isString)
                    {
                        if (!strings.TryGetValue((int)raw, out string value))
                        {
                            value = pool.Decode((int)raw, Math.Min(256 * 1024, textBudget), "MST row");
                            textBudget -= value.Length;
                            strings.Add((int)raw, value);
                        }
                        values[c] = value;
                    }
                    else values[c] = width == 4 ? unchecked((int)(raw ^ 0x80000000U)) : (int)raw - 0x8000;
                }
                foreach (object value in values)
                    if (value is MsiBinaryReference reference)
                        reference.StreamName = MsiTableCatalogReader.BinaryStreamName(table.Name, columns, values);
                // A full row can add or replace a row depending on the target and error policy.
                rows.Add(new MsiTransformRow
                {
                    RawMask = mask,
                    RecordOffset = record,
                    PresentColumns = present,
                    Operation = full ? MsiTransformOperation.FullRow : mask == 0 ? MsiTransformOperation.Delete : MsiTransformOperation.Update,
                    Values = values
                });
            }
            return new MsiTransformTable { Name = table.Name, Columns = (MsiCatalogColumn[])columns.Clone(), Rows = rows.ToArray() };
        }

        private static MsiTransformReadInfo Failure(string reason, string diagnostic, long bytes) =>
            new MsiTransformReadInfo { Status = "Incomplete", Reason = reason, Diagnostic = diagnostic, BytesRead = bytes };

        private static Dictionary<uint, Dictionary<string, LayoutEntry>> IndexChildren(List<LayoutEntry> entries)
        {
            var result = new Dictionary<uint, Dictionary<string, LayoutEntry>>();
            foreach (var entry in entries)
            {
                if (!result.TryGetValue(entry.Parent, out var children))
                    result.Add(entry.Parent, children = new Dictionary<string, LayoutEntry>(DirectoryNameEquality));
                children.Add(entry.Name, entry);
            }
            return result;
        }
    }
}
