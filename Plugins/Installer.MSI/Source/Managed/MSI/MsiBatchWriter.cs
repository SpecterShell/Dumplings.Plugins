// SPDX-License-Identifier: Apache-2.0
// Batch edits preserve unchanged schema and widen string references when needed. Decode each
// changed table once into an operation-local row index, apply ordered scalar changes,
// then emit column vectors and a single shared string-pool transaction.
using System;
using System.Buffers.Binary;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiTableChange
    {
        public string Table { get; set; }
        public string Operation { get; set; }
        public IDictionary Key { get; set; }
        public IDictionary Values { get; set; }
    }

    public static partial class MsiSafeWriter
    {
        /// <summary>Preflight an ordered set of scalar table changes, then publish one new MSI copy.</summary>
        public static MsiWriteResult ApplyChanges(string path, string destinationPath, MsiTableChange[] changes)
        {
            if (changes == null || changes.Length == 0 || changes.Length > 65536)
                throw new ArgumentException("Supply 1 through 65,536 table changes.", nameof(changes));
            return WriteCopy(path, destinationPath, changes.Length == 1 ? changes[0]?.Table : "TableChanges", member =>
            {
                var patches = MsiTableCatalogReader.EncodeTableChanges(member, changes);
                return Array.ConvertAll(patches, PatchToEdit);
            }, MaxPackageBytes + (64L << 20));
        }
    }

    public static partial class MsiTableCatalogReader
    {
        private sealed class BatchRow
        {
            internal object[] Values;
            internal uint[] Raw;
            internal int Original;
            internal uint ChangedStrings;
            internal bool Deleted;
            internal string OriginalBinaryName;
        }

        internal readonly struct BatchKey : IEquatable<BatchKey>
        {
            private readonly object[] values;
            private readonly int[] columns;
            internal BatchKey(object[] values, int[] columns) { this.values = values; this.columns = columns; }
            public bool Equals(BatchKey other)
            {
                if (columns.Length != other.columns.Length) return false;
                for (int i = 0; i < columns.Length; i++)
                    if (!Equals(values[columns[i]], other.values[other.columns[i]])) return false;
                return true;
            }
            public override bool Equals(object other) => other is BatchKey key && Equals(key);
            public override int GetHashCode()
            {
                var hash = new HashCode();
                foreach (int c in columns) hash.Add(values[c]);
                return hash.ToHashCode();
            }
        }

        private sealed class BatchTable
        {
            internal MsiCatalogTable Schema;
            internal string EncodedName;
            internal byte[] OriginalBytes;
            internal int[] Widths;
            internal int[] Starts;
            internal int[] Keys;
            internal int RowWidth;
            internal bool SchemaChanged;
            internal List<int> RemovedStrings;
            internal List<BatchRow> Original = new List<BatchRow>();
            internal Dictionary<BatchKey, BatchRow> Active = new Dictionary<BatchKey, BatchRow>();
        }

        internal static CellPatch[] EncodeTableChanges(MsiCompoundMember member, MsiTableChange[] changes,
            MsiTableSchemaChange[] schemaChanges = null, MsiSchemaChange[] authoredSchemaChanges = null)
        {
            if (changes == null || (changes.Length == 0 && (schemaChanges?.Length ?? authoredSchemaChanges?.Length ?? 0) == 0) || changes.Length > 65536)
                throw new ArgumentException("Supply 1 through 65,536 table changes.", nameof(changes));
            var names = new List<string>(Required);
            var requested = new HashSet<string>(StringComparer.Ordinal);
            foreach (var change in changes)
            {
                if (change == null || string.IsNullOrWhiteSpace(change.Table) || change.Table[0] == '_' ||
                    change.Table.Contains('\0') || MsiStringPool.TableName(change.Table).Length > 31)
                    throw new ArgumentException("System tables and invalid table names cannot be edited.", nameof(changes));
                if (change.Operation != "Insert" && change.Operation != "Update" && change.Operation != "Delete" && change.Operation != "Rekey")
                    throw new ArgumentException("Use Insert, Update, Delete or Rekey for each table change.", nameof(changes));
                if (requested.Add(change.Table)) names.Add(MsiStringPool.TableName(change.Table));
            }
            if (requested.Count > 512) throw Limit("The transaction exceeds the changed-table limit.");
            var streams = member.FindStreams(names.ToArray());
            foreach (string name in Required)
                if (!streams.ContainsKey(name)) throw new NotSupportedException("Row editing requires a complete base catalog.");
            var pool = new MsiStringPool(streams[StringPool], streams[StringData]);
            var catalog = Decode(streams[Tables], streams[Columns], pool);
            var schemas = new Dictionary<string, MsiCatalogTable>(StringComparer.Ordinal);
            foreach (var table in catalog) schemas.Add(table.Name, table);
            var originalSchemas = new Dictionary<string, MsiCatalogTable>(schemas, StringComparer.Ordinal);
            if (authoredSchemaChanges != null) schemaChanges = DefineSchemaChanges(schemas, authoredSchemaChanges);
            var schemaPlan = PlanSchemaTransaction(schemas, schemaChanges);
            foreach (var change in changes)
                if (schemaPlan.Dropped.Contains(change.Table)) throw new ArgumentException("Row changes cannot target a dropped table.", nameof(changes));
            if (schemaPlan.Changes.Count != 0)
            {
                var combined = new List<MsiTableChange>(schemaPlan.Changes);
                combined.AddRange(changes);
                if (combined.Count > 65536) throw Limit("The schema and row transaction exceeds its change limit.");
                changes = combined.ToArray();
                foreach (var change in changes) requested.Add(change.Table);
                foreach (var change in schemaChanges) requested.Add(change.Table);
                if (requested.Count > 512) throw Limit("The transaction exceeds the changed-table limit.");
                var extra = new List<string>();
                foreach (string name in requested)
                    if (!streams.ContainsKey(MsiStringPool.TableName(name))) extra.Add(MsiStringPool.TableName(name));
                foreach (var stream in member.FindStreams(extra.ToArray())) streams.TryAdd(stream.Key, stream.Value);
            }
            var tables = new Dictionary<string, BatchTable>(StringComparer.Ordinal);
            int cellBudget = 1048576, liveCells = 0;
            foreach (string name in requested)
            {
                if (!schemas.TryGetValue(name, out var schema)) throw new ArgumentException("The table is not declared in the MSI catalog.", nameof(changes));
                streams.TryGetValue(MsiStringPool.TableName(name), out var sourceTable);
                if (schemaPlan.Created.Contains(name) && sourceTable != null)
                    throw Malformed("A new schema table collides with an existing orphan data stream.");
                var table = LoadBatchTable(originalSchemas.GetValueOrDefault(name) ?? schema, sourceTable, pool, ref cellBudget);
                if (schemaPlan.Appended.Contains(name)) ExpandBatchColumns(table, schema, pool.Width, ref cellBudget);
                if (schemaPlan.Altered.TryGetValue(name, out var alteration)) RewriteBatchColumns(table, alteration, pool.Width, ref cellBudget);
                if (schemaPlan.Dropped.Contains(name))
                {
                    foreach (var row in table.Original) row.Deleted = true;
                    table.Active.Clear();
                }
                liveCells += table.Active.Count * schema.Columns.Length;
                tables.Add(name, table);
            }
            pool.ValidateDataChain();

            // Mutations operate in input order against this transaction's row index.
            // Key fields remain immutable for Update. Delete plus Insert is explicit.
            foreach (var change in changes)
            {
                var table = tables[change.Table];
                int count = table.Schema.Columns.Length;
                if (change.Operation == "Insert")
                {
                    if (change.Key != null) throw new ArgumentException("Insert uses Values, not Key.", nameof(changes));
                    var values = BatchValues(table, change.Values, keysOnly: false);
                    int directBinary = Array.FindIndex(values, value => value is MsiDirectBinaryPayload);
                    if (directBinary >= 0) ValidateDirectBinaryEdit(catalog, table, values, table.Schema.Columns[directBinary]);
                    var key = new BatchKey(values, table.Keys);
                    if (table.Active.ContainsKey(key)) throw new ArgumentException("A row already has the supplied MSI primary key.", nameof(changes));
                    if (table.Active.Count == 65536 || liveCells > 1048576 - count) throw Limit("The edited tables exceed the row or cell limit.");
                    var row = new BatchRow { Values = values, Raw = new uint[count], Original = -1 };
                    for (int c = 0; c < count; c++)
                        if (table.Schema.Columns[c].StorageType != "String") row.Raw[c] = EncodeBatchScalar(table.Schema.Columns[c], values[c], table.Widths[c]);
                    table.Active.Add(key, row);
                    liveCells += count;
                    continue;
                }
                var keyValues = BatchValues(table, change.Key, keysOnly: true);
                var identity = new BatchKey(keyValues, table.Keys);
                if (!table.Active.TryGetValue(identity, out var current)) throw new ArgumentException("No row matches the supplied MSI primary key.", nameof(changes));
                if (change.Operation == "Delete")
                {
                    if (change.Values != null) throw new ArgumentException("Delete uses Key, not Values.", nameof(changes));
                    current.Deleted = true;
                    table.Active.Remove(identity);
                    liveCells -= count;
                    continue;
                }
                var updates = ExactBatchMap(change.Values);
                bool rekey = change.Operation == "Rekey";
                if (updates.Count == 0) throw new ArgumentException("An update requires at least one selected column.", nameof(changes));
                if (rekey)
                {
                    var next = (object[])current.Values.Clone();
                    foreach (var field in updates)
                    {
                        int c = Array.FindIndex(table.Schema.Columns, column => column.Name == field.Key);
                        if (c < 0 || (table.Schema.Columns[c].RawType & 0x2000) == 0)
                            throw new ArgumentException("Rekey accepts only primary-key columns.", nameof(changes));
                        next[c] = BatchValue(table.Schema.Columns[c], field.Value);
                    }
                    var nextKey = new BatchKey(next, table.Keys);
                    if (!identity.Equals(nextKey) && table.Active.ContainsKey(nextKey))
                        throw new ArgumentException("A row already has the requested new primary key.", nameof(changes));
                    table.Active.Remove(identity);
                    current.Values = next;
                    foreach (int c in table.Keys)
                    {
                        if (table.Schema.Columns[c].StorageType == "String") current.ChangedStrings |= 1U << c;
                        else current.Raw[c] = EncodeBatchScalar(table.Schema.Columns[c], next[c], table.Widths[c]);
                    }
                    table.Active.Add(nextKey, current);
                    continue;
                }
                for (int c = 0; c < count; c++)
                {
                    var column = table.Schema.Columns[c];
                    if (!updates.Remove(column.Name, out var value)) continue;
                    if ((column.RawType & 0x2000) != 0) throw new ArgumentException("Update cannot change primary key columns.", nameof(changes));
                    if (value is MsiDirectBinaryPayload direct)
                    {
                        ValidateDirectBinaryEdit(catalog, table, current.Values, column);
                        if (!direct.HasData) value = null;
                    }
                    value = BatchValue(column, value);
                    if (Equals(current.Values[c], value)) continue;
                    // The dictionary key references immutable key cells in this same array.
                    current.Values[c] = value;
                    if (column.StorageType == "String") current.ChangedStrings |= 1U << c;
                    else current.Raw[c] = EncodeBatchScalar(column, value, table.Widths[c]);
                }
                if (updates.Count != 0) throw new ArgumentException("Supply only declared columns.", nameof(changes));
            }

            var added = new List<string>();
            var removed = new List<int>();
            var assignments = new List<(BatchRow Row, int Column)>();
            foreach (var table in tables.Values)
            {
                if (table.RemovedStrings != null) removed.AddRange(table.RemovedStrings);
                for (int c = 0; c < table.Schema.Columns.Length; c++)
                {
                    if (table.Schema.Columns[c].StorageType != "String") continue;
                    if (table.RemovedStrings == null)
                        foreach (var row in table.Original)
                            if (row.Deleted || (row.ChangedStrings & (1U << c)) != 0)
                                removed.Add(pool.Reference(table.OriginalBytes, table.Starts[c] + row.Original * table.Widths[c]));
                    foreach (var row in table.Active.Values)
                        if (row.Original < 0 || (row.ChangedStrings & (1U << c)) != 0)
                        { added.Add((string)row.Values[c]); assignments.Add((row, c)); }
                }
            }
            var strings = EncodeStringReferences(member, catalog, streams, pool, added.ToArray(), removed.ToArray());
            for (int i = 0; i < assignments.Count; i++) assignments[i].Row.Raw[assignments[i].Column] = (uint)strings.AddedIds[i];
            var patches = new List<CellPatch>();
            if (strings.ReferenceWidth > pool.Width)
            {
                patches.AddRange(WidenUnchangedStringVectors(member, catalog, streams, pool, tables.Keys, ref cellBudget));
                foreach (var table in tables.Values)
                {
                    int width = 0;
                    for (int c = 0; c < table.Schema.Columns.Length; c++)
                    {
                        table.Widths[c] = EditWidth(table.Schema.Columns[c], strings.ReferenceWidth);
                        width += table.Widths[c];
                    }
                    table.RowWidth = width;
                    table.SchemaChanged = true;
                }
            }
            foreach (var table in tables.Values)
            {
                if (schemaPlan.Dropped.Contains(table.Schema.Name))
                {
                    if (streams.ContainsKey(table.EncodedName)) patches.Add(new CellPatch(table.EncodedName, 0, Array.Empty<byte>(), true, Delete: true));
                    continue;
                }
                var rows = new List<BatchRow>(table.Active.Values);
                rows.Sort((left, right) => CompareBatchKeys(table, left.Raw, right.Raw));
                if ((long)rows.Count * table.RowWidth > MsiStringPool.MaxTableBytes) throw Limit("The edited MSI table exceeds the write size limit.");
                byte[] output = new byte[rows.Count * table.RowWidth];
                for (int c = 0, start = 0; c < table.Schema.Columns.Length; c++)
                {
                    int width = table.Widths[c];
                    for (int r = 0; r < rows.Count; r++)
                    {
                        var cell = output.AsSpan(start + r * width, width);
                        uint value = rows[r].Raw[c];
                        if (width == 4) BinaryPrimitives.WriteUInt32LittleEndian(cell, value);
                        else
                        {
                            BinaryPrimitives.WriteUInt16LittleEndian(cell, unchecked((ushort)value));
                            if (width == 3) cell[2] = (byte)(value >> 16);
                        }
                    }
                    start += rows.Count * width;
                }
                if (table.SchemaChanged || !output.AsSpan().SequenceEqual(table.OriginalBytes))
                    patches.Add(new CellPatch(table.EncodedName, 0, output, true, Create: !streams.ContainsKey(table.EncodedName)));
            }
            patches.AddRange(strings.Patches);
            patches.AddRange(EncodeBinaryChanges(member, tables.Values, schemas.Values));
            return patches.ToArray();
        }

        private static BatchTable LoadBatchTable(MsiCatalogTable schema, MemberStream stream, MsiStringPool pool, ref int budget)
        {
            int count = schema.Columns.Length;
            if (count == 0 || count > 32) throw Limit("Row editing supports 1 through 32 scalar columns.");
            var table = new BatchTable { Schema = schema, EncodedName = MsiStringPool.TableName(schema.Name), Widths = new int[count], Starts = new int[count] };
            var keys = new List<int>();
            int binaryColumns = 0;
            for (int c = 0; c < count; c++)
            {
                var column = schema.Columns[c];
                if (column.StorageType == "Binary" && (++binaryColumns > 1 || (column.RawType & 0x2000) != 0))
                    throw new NotSupportedException("Writing supports one non-key binary column per table.");
                table.Widths[c] = EditWidth(column, pool.Width);
                if ((column.RawType & 0x2000) != 0) keys.Add(c);
                table.RowWidth += table.Widths[c];
            }
            if (keys.Count == 0) throw Malformed("A writable MSI table must have primary key columns.");
            table.Keys = keys.ToArray();
            var decoded = DecodeData(schema, stream, pool, new Dictionary<int, string>(), ref budget);
            table.OriginalBytes = stream?.ReadAll(MsiStringPool.MaxTableBytes) ?? Array.Empty<byte>();
            for (int c = 0, start = 0; c < count; c++)
            { table.Starts[c] = start; start += decoded.Rows.Length * table.Widths[c]; }
            foreach (var values in decoded.Rows)
            {
                foreach (int c in table.Keys)
                    if (values[c] == null && (schema.Columns[c].RawType & 0x1000) == 0)
                        throw Malformed("An MSI row has a null nonnullable primary key.");
                int r = table.Original.Count;
                var raw = new uint[count];
                for (int c = 0; c < count; c++)
                {
                    int at = table.Starts[c] + r * table.Widths[c];
                    raw[c] = table.Widths[c] == 4 ? U32(table.OriginalBytes, at) : table.Widths[c] == 3 ?
                        (uint)pool.Reference(table.OriginalBytes, at) : U16(table.OriginalBytes, at);
                }
                if (r != 0 && CompareBatchKeys(table, table.Original[r - 1].Raw, raw) >= 0)
                    throw Malformed("The source table's primary-key order is invalid or duplicated.");
                var row = new BatchRow
                {
                    Values = values,
                    Raw = raw,
                    Original = r,
                    OriginalBinaryName = (Array.Find(values, value => value is MsiBinaryReference) as MsiBinaryReference)?.StreamName
                };
                if (!table.Active.TryAdd(new BatchKey(values, table.Keys), row)) throw Malformed("The source table contains duplicate primary key values.");
                table.Original.Add(row);
            }
            return table;
        }

        private static int CompareBatchKeys(BatchTable table, uint[] left, uint[] right)
        {
            foreach (int c in table.Keys) { int comparison = left[c].CompareTo(right[c]); if (comparison != 0) return comparison; }
            return 0;
        }

        private static Dictionary<string, object> ExactBatchMap(IDictionary values)
        {
            if (values == null) throw new ArgumentException("Supply typed row values or a complete primary key.", nameof(values));
            var map = new Dictionary<string, object>(StringComparer.Ordinal);
            foreach (DictionaryEntry pair in values)
                if (pair.Key is not string name || !map.TryAdd(name, pair.Value)) throw new ArgumentException("Column names must be unique strings.", nameof(values));
            return map;
        }

        private static object[] BatchValues(BatchTable table, IDictionary values, bool keysOnly)
        {
            var map = ExactBatchMap(values);
            var row = new object[table.Schema.Columns.Length];
            for (int c = 0; c < row.Length; c++)
            {
                var column = table.Schema.Columns[c];
                if (keysOnly && (column.RawType & 0x2000) == 0) continue;
                bool found = map.Remove(column.Name, out object value);
                // MSI permits nullable key columns. Require the caller to distinguish
                // an explicit NULL key from an accidentally omitted key component.
                if (!found && (column.RawType & 0x3000) == 0x3000)
                    throw new ArgumentException($"Column '{column.Name}' requires an explicit primary-key value, which may be null.", nameof(values));
                row[c] = BatchValue(column, value);
            }
            if (map.Count != 0) throw new ArgumentException(keysOnly ? "A deletion or update accepts exactly the primary key columns." : "Supply only declared columns.", nameof(values));
            return row;
        }

        private static object BatchValue(MsiCatalogColumn column, object value)
        {
            if (value == null)
            {
                if ((column.RawType & 0x1000) == 0)
                    throw new ArgumentException($"Column '{column.Name}' requires a non-null value.", nameof(value));
                return null;
            }
            if (column.StorageType == "String") return ValidateWriteString(value, column);
            if (column.StorageType == "Binary") return value is MsiBinaryPayload ? value :
                throw new ArgumentException("Binary values require an internal transform or file-backed payload.", nameof(value));
            int number = MsiScalar.Integer(value);
            if (column.StorageType == "Int16" && (number <= short.MinValue || number > short.MaxValue) ||
                column.StorageType == "Int32" && number == int.MinValue)
                throw new ArgumentOutOfRangeException(nameof(value), "The integer is outside the MSI column's representable range.");
            return number;
        }

        private static uint EncodeBatchInteger(object value, int width) => value == null ? 0 :
            width == 2 ? (uint)((int)value + 0x8000) : unchecked((uint)(int)value) ^ 0x80000000U;

        private static uint EncodeBatchScalar(MsiCatalogColumn column, object value, int width) =>
            column.StorageType == "Binary" ? value == null ? 0U : 1U : EncodeBatchInteger(value, width);
    }
}
