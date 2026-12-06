// SPDX-License-Identifier: Apache-2.0
// Schema MSTs precede data records: _Tables creates/drops tables, and _Columns
// supplies definitions. A NULL Number in a new table's full record appends the
// next column. Existing-table additions must preserve the old ordinal prefix.
using System;
using System.Collections.Generic;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiTableSchemaChange
    {
        public string Operation { get; internal set; }
        public string Table { get; internal set; }
        public MsiCatalogColumn[] Columns { get; internal set; }
        // Authored DDL retained as evidence but omitted by an explicit table-conflict policy.
        public bool Suppressed { get; internal set; }
        internal string[] ColumnSources;
    }

    public static partial class MsiTransformReader
    {
        internal static MsiCatalogTable TablesSchema => new MsiCatalogTable
        {
            Name = "_Tables",
            Columns = new[] {
            new MsiCatalogColumn { Name = "Name", Ordinal = 1, RawType = 0x2940 }
        }
        };

        internal static MsiCatalogTable ColumnsSchema(bool nullableOrdinal = false) => new MsiCatalogTable
        {
            Name = "_Columns",
            Columns = new[] {
            new MsiCatalogColumn { Name = "Table", Ordinal = 1, RawType = 0x2940 },
            new MsiCatalogColumn { Name = "Number", Ordinal = 2, RawType = nullableOrdinal ? (ushort)0x3102 : (ushort)0x2102 },
            new MsiCatalogColumn { Name = "Name", Ordinal = 3, RawType = 0x0940 },
            new MsiCatalogColumn { Name = "Type", Ordinal = 4, RawType = 0x0102 }
        }
        };

        private static MsiTableSchemaChange[] DecodeSchemaChanges(MsiCompoundMember member,
            Dictionary<string, LayoutEntry> entries, Dictionary<string, MsiCatalogTable> schemas,
            MsiStringPool pool, Dictionary<int, string> strings, MsiTransformError errorPolicy,
            ref int rows, ref int cells, ref int text)
        {
            var changes = new Dictionary<string, MsiTableSchemaChange>(StringComparer.Ordinal);
            var existing = new Dictionary<string, MsiCatalogTable>(StringComparer.Ordinal);
            MsiTransformTable Read(MsiCatalogTable definition, ref int rowBudget, ref int cellBudget, ref int textBudget)
            {
                if (!entries.TryGetValue(MsiStringPool.TableName(definition.Name), out var entry)) return null;
                return DecodeTable(definition, new MemberStream(member, entry.FirstSector, entry.Length).ReadAll(MsiStringPool.MaxTableBytes),
                    pool, strings, ref rowBudget, ref cellBudget, ref textBudget);
            }
            var tableRecords = Read(TablesSchema, ref rows, ref cells, ref text);
            if (tableRecords != null)
                foreach (var row in tableRecords.Rows)
                {
                    string name = (string)row.Values[0];
                    if (string.IsNullOrWhiteSpace(name) || name[0] == '_' || name.Length > 64)
                        throw Malformed("An MST schema record has an invalid or reserved table name.");
                    try { ValidateDirectoryName(MsiStringPool.TableName(name)); }
                    catch (ArgumentException) { throw Malformed("An MST table name cannot be stored in a CFB directory record."); }
                    if (changes.ContainsKey(name)) throw Malformed("The MST changes a table's existence more than once.");
                    if (row.Operation == MsiTransformOperation.FullRow)
                    {
                        bool suppressed = schemas.TryGetValue(name, out var original);
                        if (suppressed && (errorPolicy & MsiTransformError.AddExistingTable) == 0)
                            throw new PartialReadException("UnsupportedSchemaChanges", "Creating an existing table requires the AddExistingTable conflict policy.");
                        if (suppressed) existing.Add(name, original);
                        // Decode incoming rows with the authored column layout, independently of
                        // any compatible trailing columns retained in the existing target table.
                        schemas[name] = new MsiCatalogTable { Name = name, Columns = Array.Empty<MsiCatalogColumn>() };
                        changes.Add(name, new MsiTableSchemaChange { Operation = "Create", Table = name, Suppressed = suppressed });
                    }
                    else if (row.Operation == MsiTransformOperation.Delete)
                    {
                        bool suppressed = !schemas.Remove(name);
                        if (suppressed && (errorPolicy & MsiTransformError.DeleteMissingTable) == 0)
                            throw new PartialReadException("UnsupportedSchemaChanges", "Dropping a missing table requires the DelMissingTable conflict policy.");
                        changes.Add(name, new MsiTableSchemaChange { Operation = "Drop", Table = name, Columns = Array.Empty<MsiCatalogColumn>(), Suppressed = suppressed });
                    }
                    else throw new PartialReadException("UnsupportedSchemaChanges", "Updating a table's identity is unsupported.");
                }
            var columnRecords = Read(ColumnsSchema(nullableOrdinal: true), ref rows, ref cells, ref text);
            if (columnRecords != null)
                foreach (var row in columnRecords.Rows)
                {
                    if (row.Operation != MsiTransformOperation.FullRow)
                        throw new PartialReadException("UnsupportedSchemaChanges", "Removing or changing existing column definitions is unsupported.");
                    string name = (string)row.Values[0], columnName = (string)row.Values[2];
                    if (!schemas.TryGetValue(name, out var table))
                        throw Malformed("An MST column references an undeclared or dropped table.");
                    int ordinal = row.Values[1] is int number ? number : table.Columns.Length + 1;
                    if (ordinal != table.Columns.Length + 1 || ordinal > 32 || string.IsNullOrEmpty(columnName) || columnName.Length > 64 ||
                        Array.Exists(table.Columns, column => column.Name == columnName))
                        throw new PartialReadException("UnsupportedSchemaChanges", "Only contiguous new columns with unique names are supported.");
                    if (row.Values[3] is not int type || type < 0 || type > 0x3fff)
                        throw Malformed("An MST column has an invalid storage type.");
                    var column = new MsiCatalogColumn { Name = columnName, Ordinal = ordinal, RawType = (ushort)type };
                    if (column.StorageType == "Unknown") throw new PartialReadException("UnsupportedColumnType", "An MST column uses an unsupported storage type.");
                    bool created = changes.TryGetValue(name, out var change) && change.Operation == "Create";
                    if (!created && ((column.RawType & 0x1000) == 0 || (column.RawType & 0x2000) != 0))
                        throw new PartialReadException("UnsupportedSchemaChanges", "Existing tables support only nullable non-key column additions.");
                    if (!created && change == null) changes.Add(name, change = new MsiTableSchemaChange { Operation = "Append", Table = name });
                    var columns = new MsiCatalogColumn[ordinal];
                    table.Columns.CopyTo(columns, 0);
                    columns[ordinal - 1] = column;
                    int binaryColumns = 0;
                    foreach (var field in columns)
                        if (field.StorageType == "Binary" && (++binaryColumns > 1 || (field.RawType & 0x2000) != 0))
                            throw new PartialReadException("UnsupportedSchemaChanges", "Schema writing supports one non-key binary column per table.");
                    schemas[name] = new MsiCatalogTable { Name = name, Columns = columns };
                    change.Columns = columns;
                }
            foreach (var change in changes.Values)
            {
                if (change.Operation != "Drop" && (change.Columns == null || change.Columns.Length == 0 ||
                    !Array.Exists(change.Columns, column => (column.RawType & 0x2000) != 0)))
                    throw Malformed("An MST table definition is incomplete or has no primary key.");
                if (existing.TryGetValue(change.Table, out var original))
                {
                    // AddExistingTable retains the target schema, while incoming rows use
                    // authored column framing. Text width, nullability and localization do
                    // not change string-reference layout. The batch writer validates each
                    // applied value against the retained target's width and nullability.
                    if (change.Columns.Length > original.Columns.Length)
                        throw new PartialReadException("UnsupportedSchemaChanges", "The existing table is missing columns authored by the transform.");
                    for (int i = 0; i < original.Columns.Length; i++)
                    {
                        var target = original.Columns[i];
                        if (i < change.Columns.Length)
                        {
                            var authored = change.Columns[i];
                            int ignored = target.StorageType == "String" && authored.StorageType == "String" ? 0x13ff : 0x0100;
                            if (target.Name != authored.Name || (target.RawType & ~ignored) != (authored.RawType & ~ignored))
                                throw new PartialReadException("UnsupportedSchemaChanges", "The existing table does not match the transform's authored column layout.");
                        }
                        else if ((target.RawType & 0x3000) != 0x1000)
                            throw new PartialReadException("UnsupportedSchemaChanges", "Existing target-only columns must be nullable and non-key.");
                    }
                }
            }
            return new List<MsiTableSchemaChange>(changes.Values).ToArray();
        }
    }
}
