// SPDX-License-Identifier: Apache-2.0
// A detached projection of one MST against its base database. No table writes or
// temporary MSI files are needed. This is not the cumulative native temporary table.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using RowKey = Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader.BatchKey;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiTransformViewRow
    {
        public string Table { get; internal set; }
        public string Column { get; internal set; }
        public string Row { get; internal set; }
        public string Data { get; internal set; }
        public string Current { get; internal set; }
    }

    public sealed class MsiTransformViewInfo
    {
        public bool EvidenceOnly => true;
        public bool TransformsApplied => false;
        public MsiTransformReadInfo Transform { get; internal set; }
        public MsiTransformViewRow[] Rows { get; internal set; }
        public long BytesRead { get; internal set; }
    }

    public static class MsiTransformView
    {
        /// <summary>
        /// Project one standalone MST or explicitly selected MSP storage against a complete MSI.
        /// Returns detached _TransformView-shaped evidence, not an applicability decision.
        /// Source files stay unchanged; all table and transform reads retain their bounded contracts.
        /// </summary>
        public static MsiTransformViewInfo Read(string basePath, string transformPath, string storageName = null)
        {
            if (!Path.IsPathFullyQualified(basePath) || !Path.IsPathFullyQualified(transformPath))
                throw new ArgumentException("Use absolute input paths.");
            using var source = File.OpenRead(basePath);
            using var mst = File.OpenRead(transformPath);
            var catalog = MsiTableCatalogReader.Read(source, 0, null, 32 << 20);
            if (catalog.Status != "Complete") throw new InvalidDataException(catalog.Diagnostic);
            var transform = MsiTransformReader.Read(mst, 0, null, 32 << 20, catalog.Tables, storageName);
            if (transform.Status != "Complete") throw new InvalidDataException(transform.Diagnostic);
            var schemas = new Dictionary<string, MsiCatalogTable>(StringComparer.Ordinal);
            foreach (var table in catalog.Tables) schemas.Add(table.Name, table);
            var names = new List<string>();
            foreach (var table in transform.Tables) if (schemas.ContainsKey(table.Name)) names.Add(table.Name);
            var tables = new Dictionary<string, MsiTableData>(StringComparer.Ordinal);
            long read = catalog.BytesRead + transform.BytesRead;
            if (names.Count != 0)
            {
                var basis = MsiTableCatalogReader.ReadData(source, 0, null, 32 << 20, names.ToArray());
                if (basis.Status != "Complete") throw new InvalidDataException(basis.Diagnostic);
                read += basis.BytesRead;
                foreach (var table in basis.Tables) tables.Add(table.Name, table);
            }
            var rows = new List<MsiTransformViewRow>();
            var identities = new HashSet<(string, string, string)>();
            void Add(string table, string column, string row = null, string data = null, string current = null)
            {
                // Native _TransformView merges duplicate keys across applications. This
                // API intentionally reports one unambiguous transform and refuses a lossy
                // merge when a hand-authored MST repeats the same field operation.
                if (!identities.Add((table, column, row))) throw new NotSupportedException("A transform view contains repeated field operations.");
                if (rows.Count >= 262144) throw new InvalidDataException("The transform view exceeds its cell limit.");
                rows.Add(new MsiTransformViewRow { Table = table, Column = column, Row = row, Data = data, Current = current });
            }
            foreach (var change in transform.SchemaChanges)
            {
                if (change.Operation == "Drop") { Add(change.Table, "DROP"); continue; }
                if (change.Operation == "Create") Add(change.Table, "CREATE");
                int start = change.Operation == "Create" ? 0 : schemas[change.Table].Columns.Length;
                for (int c = start; c < change.Columns.Length; c++)
                {
                    var column = change.Columns[c];
                    int definition = column.RawType | (column.StorageType is "String" or "Int16" ? 0x0400 : 0);
                    Add(change.Table, column.Name, data: Text(definition), current: Text(column.Ordinal));
                }
            }
            foreach (var table in transform.Tables)
            {
                var keyColumns = new List<int>();
                for (int c = 0; c < table.Columns.Length; c++) if ((table.Columns[c].RawType & 0x2000) != 0) keyColumns.Add(c);
                var keys = keyColumns.ToArray();
                var index = new Dictionary<RowKey, object[]>();
                if (tables.TryGetValue(table.Name, out var basis))
                    foreach (var row in basis.Rows)
                        if (!index.TryAdd(new RowKey(row, keys), row)) throw new InvalidDataException("The base table has duplicate primary keys.");
                foreach (var row in table.Rows)
                {
                    var values = new string[keys.Length];
                    for (int k = 0; k < keys.Length; k++) values[k] = Text(row.Values[keys[k]]) ?? " ";
                    string key = string.Join('\t', values);
                    if (row.Operation == MsiTransformOperation.Delete) { Add(table.Name, "DELETE", key); continue; }
                    bool inserted = row.Operation == MsiTransformOperation.FullRow;
                    index.TryGetValue(new RowKey(row.Values, keys), out var current);
                    if (inserted) Add(table.Name, "INSERT", key);
                    for (int c = 0; c < table.Columns.Length; c++)
                    {
                        if ((table.Columns[c].RawType & 0x2000) != 0 || (row.PresentColumns & (1U << c)) == 0) continue;
                        Add(table.Name, table.Columns[c].Name, key, Text(row.Values[c]),
                            current == null || c >= current.Length ? null : Text(current[c]));
                    }
                }
            }
            rows.Sort((a, b) =>
            {
                int compare = StringComparer.Ordinal.Compare(a.Table, b.Table);
                if (compare == 0) compare = StringComparer.Ordinal.Compare(a.Column, b.Column);
                return compare == 0 ? StringComparer.Ordinal.Compare(a.Row, b.Row) : compare;
            });
            return new MsiTransformViewInfo { Transform = transform, Rows = rows.ToArray(), BytesRead = read };
        }

        private static string Text(object value) => value is MsiBinaryReference binary ? binary.StreamName :
            value is int number ? number.ToString(CultureInfo.InvariantCulture) : value as string;
    }
}
