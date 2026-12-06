// SPDX-License-Identifier: Apache-2.0
// Schema changes join the ordinary row transaction. Catalog rows, migrated table
// vectors, payload removals and shared string references publish as one copy.
using System;
using System.Collections.Generic;
using System.IO;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    /// <summary>A persistent column declaration. Width is the SQL string limit, not its on-disk reference size.</summary>
    public sealed class MsiColumnDefinition
    {
        public string Name { get; set; }
        public string SourceName { get; set; }
        public string StorageType { get; set; }
        public int Width { get; set; }
        public bool Nullable { get; set; } = true;
        public bool PrimaryKey { get; set; }
        public bool Localizable { get; set; }
    }

    /// <summary>Create/Alter supply the full schema; Append supplies new trailing columns; Drop has no columns.</summary>
    public sealed class MsiSchemaChange
    {
        public string Table { get; set; }
        public string Operation { get; set; }
        public MsiColumnDefinition[] Columns { get; set; }
    }

    public static partial class MsiSafeWriter
    {
        /// <summary>Publish validated persistent DDL and optional row edits together in one new, unsigned copy.</summary>
        public static MsiWriteResult ApplySchemaChanges(string path, string destinationPath,
            MsiSchemaChange[] schemaChanges, MsiTableChange[] changes = null)
        {
            if (schemaChanges == null || schemaChanges.Length == 0 || schemaChanges.Length > 512)
                throw new ArgumentException("Supply 1 through 512 schema changes.", nameof(schemaChanges));
            return WriteCopy(path, destinationPath, "SchemaChanges", member =>
            {
                var patches = MsiTableCatalogReader.EncodeTableChanges(member, changes ?? Array.Empty<MsiTableChange>(),
                    authoredSchemaChanges: schemaChanges);
                return Array.ConvertAll(patches, PatchToEdit);
            }, MaxPackageBytes + (64L << 20));
        }
    }

    public static partial class MsiTableCatalogReader
    {
        // Normalize public declarations into the same schema transaction used by MSTs.
        // Each table has one DDL operation, avoiding contradictory create/drop sequences.
        private static MsiTableSchemaChange[] DefineSchemaChanges(Dictionary<string, MsiCatalogTable> schemas,
            MsiSchemaChange[] changes)
        {
            var result = new MsiTableSchemaChange[changes.Length];
            var names = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 0; i < changes.Length; i++)
            {
                var change = changes[i];
                string name = change?.Table;
                if (string.IsNullOrWhiteSpace(name) || name[0] == '_' || name.Length > 64 || name.Contains('\0'))
                    throw new ArgumentException("Supply a non-system MSI table name.", nameof(changes));
                ValidateDirectoryName(MsiStringPool.TableName(name));
                if (!names.Add(name)) throw new ArgumentException("Supply only one schema change per table.", nameof(changes));
                bool exists = schemas.TryGetValue(name, out var original);
                if (change.Operation == "Drop")
                {
                    if (!exists || (change.Columns?.Length ?? 0) != 0)
                        throw new ArgumentException("Drop requires an existing table and no column definitions.", nameof(changes));
                    result[i] = new MsiTableSchemaChange { Table = name, Operation = "Drop", Columns = Array.Empty<MsiCatalogColumn>() };
                    continue;
                }
                bool append = change.Operation == "Append", alter = change.Operation == "Alter";
                if ((!append && !alter && change.Operation != "Create") || (append || alter) != exists)
                    throw new ArgumentException("Create requires an absent table; Append and Alter require an existing table.", nameof(changes));
                int before = append ? original.Columns.Length : 0;
                if (change.Columns == null || change.Columns.Length == 0 || change.Columns.Length > 32 - before)
                    throw new ArgumentException("The resulting table requires 1 through 32 columns.", nameof(changes));
                var columns = new MsiCatalogColumn[before + change.Columns.Length];
                if (append) original.Columns.CopyTo(columns, 0);
                var columnNames = new HashSet<string>(StringComparer.Ordinal);
                int binaries = 0;
                foreach (var column in columns)
                    if (column != null) { columnNames.Add(column.Name); if (column.StorageType == "Binary") binaries++; }
                for (int c = 0; c < change.Columns.Length; c++)
                {
                    var field = change.Columns[c];
                    if (field == null || string.IsNullOrEmpty(field.Name) || field.Name.Length > 64 ||
                        field.Name.Contains('\0') || !columnNames.Add(field.Name))
                        throw new ArgumentException("Supply unique nonempty column names of at most 64 characters.", nameof(changes));
                    if (!alter && field.SourceName != null)
                        throw new ArgumentException("SourceName is available only for Alter.", nameof(changes));
                    int type = field.StorageType switch
                    {
                        "Int16" => 0x0502,
                        "Int32" => 0x0104,
                        "String" => 0x0d00,
                        "Binary" => 0x0900,
                        _ => 0
                    };
                    if (type == 0 || field.Width < 0 || field.Width > 255 ||
                        (field.StorageType != "String" && (field.Width != 0 || field.Localizable)))
                        throw new ArgumentException("Use Int16, Int32, String or Binary; only strings accept Width and Localizable.", nameof(changes));
                    if (field.StorageType == "Binary" && (++binaries > 1 || field.PrimaryKey))
                        throw new ArgumentException("A table supports one non-key binary column.", nameof(changes));
                    if (append && (!field.Nullable || field.PrimaryKey))
                        throw new ArgumentException("Append supports only nullable non-key columns.", nameof(changes));
                    // Preserve native SHORT/LONG/CHAR/OBJECT declaration flags. In
                    // particular LONG and OBJECT do not carry the SHORT/CHAR 0x0400 bit.
                    if (field.StorageType == "String") type |= field.Width;
                    if (field.Nullable) type |= 0x1000;
                    if (field.PrimaryKey) type |= 0x2000;
                    if (field.Localizable) type |= 0x0200;
                    columns[before + c] = new MsiCatalogColumn { Name = field.Name, Ordinal = before + c + 1, RawType = (ushort)type };
                }
                if (!Array.Exists(columns, column => (column.RawType & 0x2000) != 0))
                    throw new ArgumentException("A persistent table requires a primary key.", nameof(changes));
                string[] sources = null;
                if (alter)
                {
                    sources = new string[columns.Length];
                    var used = new HashSet<string>(StringComparer.Ordinal);
                    for (int c = 0; c < columns.Length; c++)
                    {
                        var field = change.Columns[c];
                        string source = field.SourceName ?? field.Name;
                        var previous = Array.Find(original.Columns, column => column.Name == source);
                        if (previous == null)
                        {
                            if (field.SourceName != null) throw new ArgumentException("An explicit SourceName must identify an existing column.", nameof(changes));
                            continue; // New column: existing rows receive NULL, subject to its constraint.
                        }
                        if (!used.Add(source)) throw new ArgumentException("An Alter source column may be selected only once.", nameof(changes));
                        bool numbers = (previous.StorageType is "Int16" or "Int32") && (columns[c].StorageType is "Int16" or "Int32");
                        if (previous.StorageType != columns[c].StorageType && !numbers)
                            throw new NotSupportedException("Alter supports integer-width changes, not conversion between text, integers and binary data.");
                        sources[c] = source;
                    }
                }
                result[i] = new MsiTableSchemaChange { Table = name, Operation = change.Operation, Columns = columns, ColumnSources = sources };
            }
            return result;
        }

        private sealed class SchemaTransaction
        {
            internal readonly List<MsiTableChange> Changes = new List<MsiTableChange>();
            internal readonly HashSet<string> Created = new HashSet<string>(StringComparer.Ordinal);
            internal readonly HashSet<string> Dropped = new HashSet<string>(StringComparer.Ordinal);
            internal readonly HashSet<string> Appended = new HashSet<string>(StringComparer.Ordinal);
            internal readonly Dictionary<string, MsiTableSchemaChange> Altered = new Dictionary<string, MsiTableSchemaChange>(StringComparer.Ordinal);
        }

        private static SchemaTransaction PlanSchemaTransaction(Dictionary<string, MsiCatalogTable> schemas, MsiTableSchemaChange[] changes)
        {
            var plan = new SchemaTransaction();
            if (changes == null || changes.Length == 0) return plan;
            schemas.Add("_Tables", MsiTransformReader.TablesSchema);
            schemas.Add("_Columns", MsiTransformReader.ColumnsSchema());
            void Column(string table, MsiCatalogColumn column, string operation)
            {
                var key = new Dictionary<string, object> { ["Table"] = table, ["Number"] = column.Ordinal };
                plan.Changes.Add(operation == "Delete" ? new MsiTableChange { Table = "_Columns", Operation = operation, Key = key } :
                    new MsiTableChange
                    {
                        Table = "_Columns",
                        Operation = "Insert",
                        Values = new Dictionary<string, object>
                        {
                            ["Table"] = table,
                            ["Number"] = column.Ordinal,
                            ["Name"] = column.Name,
                            ["Type"] = (int)column.RawType
                        }
                    });
            }
            foreach (var change in changes)
            {
                if (change.Operation == "Create")
                {
                    if (schemas.ContainsKey(change.Table)) throw new ArgumentException("The transform creates an existing table.");
                    plan.Created.Add(change.Table);
                    schemas.Add(change.Table, new MsiCatalogTable { Name = change.Table, Columns = change.Columns });
                    plan.Changes.Add(new MsiTableChange { Table = "_Tables", Operation = "Insert", Values = new Dictionary<string, object> { ["Name"] = change.Table } });
                    foreach (var column in change.Columns) Column(change.Table, column, "Insert");
                }
                else
                {
                    if (!schemas.TryGetValue(change.Table, out var original)) throw new ArgumentException("The transform changes an undeclared table.");
                    if (change.Operation == "Drop")
                    {
                        plan.Dropped.Add(change.Table);
                        plan.Changes.Add(new MsiTableChange { Table = "_Tables", Operation = "Delete", Key = new Dictionary<string, object> { ["Name"] = change.Table } });
                        foreach (var column in original.Columns) Column(change.Table, column, "Delete");
                    }
                    else if (change.Operation == "Append")
                    {
                        plan.Appended.Add(change.Table);
                        for (int i = original.Columns.Length; i < change.Columns.Length; i++) Column(change.Table, change.Columns[i], "Insert");
                        schemas[change.Table] = new MsiCatalogTable { Name = change.Table, Columns = change.Columns };
                    }
                    else if (change.Operation == "Alter")
                    {
                        plan.Altered.Add(change.Table, change);
                        foreach (var column in original.Columns) Column(change.Table, column, "Delete");
                        foreach (var column in change.Columns) Column(change.Table, column, "Insert");
                        schemas[change.Table] = new MsiCatalogTable { Name = change.Table, Columns = change.Columns };
                    }
                    else throw new ArgumentException("Unknown MSI schema change.");
                }
            }
            if (schemas.Count - 2 - plan.Dropped.Count > MaxTables) throw Limit("The edited MSI catalog exceeds its table limit.");
            int columnCount = 0;
            foreach (var table in schemas.Values)
                if (table.Name != "_Tables" && table.Name != "_Columns" && !plan.Dropped.Contains(table.Name)) columnCount += table.Columns.Length;
            if (columnCount > MaxColumns) throw Limit("The edited MSI catalog exceeds its column limit.");
            return plan;
        }

        private static void ExpandBatchColumns(BatchTable table, MsiCatalogTable schema, int stringWidth, ref int cellBudget)
        {
            int before = table.Schema.Columns.Length, count = schema.Columns.Length, rows = table.Original.Count;
            int width = table.RowWidth;
            if ((long)rows * (count - before) > cellBudget) throw Limit("The migrated MSI table exceeds its cell limit.");
            cellBudget -= rows * (count - before);
            Array.Resize(ref table.Widths, count);
            Array.Resize(ref table.Starts, count);
            for (int c = before; c < count; c++)
            {
                table.Widths[c] = EditWidth(schema.Columns[c], stringWidth);
                width += table.Widths[c];
            }
            if ((long)rows * width > MsiStringPool.MaxTableBytes) throw Limit("The migrated MSI table exceeds its byte limit.");
            var original = new byte[rows * width];
            table.OriginalBytes.CopyTo(original, 0);
            for (int c = 0, at = 0; c < count; c++) { table.Starts[c] = at; at += rows * table.Widths[c]; }
            foreach (var row in table.Original)
            {
                Array.Resize(ref row.Values, count);
                Array.Resize(ref row.Raw, count);
            }
            table.Schema = schema;
            table.RowWidth = width;
            table.OriginalBytes = original;
            table.SchemaChanged = true;
        }

        // Preserve old string IDs for the pool census before replacing the row vectors.
        // Binary references stay lazy; the shared payload planner moves them if keys change.
        private static void RewriteBatchColumns(BatchTable table, MsiTableSchemaChange change, int stringWidth, ref int cellBudget)
        {
            int count = change.Columns.Length, rows = table.Original.Count, width = 0;
            long extra = (long)rows * Math.Max(0, count - table.Schema.Columns.Length);
            if (extra > cellBudget) throw Limit("The altered MSI table exceeds its cell limit.");
            cellBudget -= (int)extra;
            var widths = new int[count];
            var keys = new List<int>();
            var mapping = new int[count];
            for (int c = 0; c < count; c++)
            {
                widths[c] = EditWidth(change.Columns[c], stringWidth);
                width += widths[c];
                if ((change.Columns[c].RawType & 0x2000) != 0) keys.Add(c);
                mapping[c] = Array.FindIndex(table.Schema.Columns, column => column.Name == change.ColumnSources[c]);
            }
            if ((long)rows * width > MsiStringPool.MaxTableBytes) throw Limit("The altered MSI table exceeds its byte limit.");
            table.RemovedStrings = new List<int>();
            foreach (var row in table.Original)
                for (int c = 0; c < table.Schema.Columns.Length; c++)
                    if (table.Schema.Columns[c].StorageType == "String") table.RemovedStrings.Add((int)row.Raw[c]);
            table.Active.Clear();
            var keyColumns = keys.ToArray();
            foreach (var row in table.Original)
            {
                var values = new object[count];
                var raw = new uint[count];
                for (int c = 0; c < count; c++)
                {
                    var column = change.Columns[c];
                    object value = mapping[c] < 0 ? null : row.Values[mapping[c]];
                    values[c] = column.StorageType == "Binary" && value is MsiBinaryReference ? value : BatchValue(column, value);
                    if (column.StorageType != "String") raw[c] = EncodeBatchScalar(column, values[c], widths[c]);
                }
                row.Values = values; row.Raw = raw; row.Original = -1;
                if (!table.Active.TryAdd(new BatchKey(values, keyColumns), row))
                    throw new ArgumentException("The altered schema produces duplicate primary keys.");
            }
            table.Schema = new MsiCatalogTable { Name = table.Schema.Name, Columns = change.Columns };
            table.Keys = keyColumns; table.Widths = widths; table.RowWidth = width;
            table.SchemaChanged = true;
        }
    }
}
