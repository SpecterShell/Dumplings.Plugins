// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    internal static class MsiScalar
    {
        internal static int Integer(object value) => value switch
        {
            int n => n,
            short n => n,
            ushort n => n,
            byte n => n,
            sbyte n => n,
            uint n when n <= int.MaxValue => (int)n,
            long n when n >= int.MinValue && n <= int.MaxValue => (int)n,
            ulong n when n <= int.MaxValue => (int)n,
            _ => throw new ArgumentException("An MSI integer operand must be an integral value representable as Int32.")
        };

        internal static object Operand(MsiCatalogColumn column, object value) => column.StorageType switch
        {
            "String" when value is string text => text,
            "String" => throw new ArgumentException($"Column '{column.Name}' requires a string operand."),
            "Int16" or "Int32" => Integer(value),
            _ => throw new ArgumentException($"Column '{column.Name}' does not support scalar comparisons.")
        };

        internal static int Compare(object left, object right)
        {
            if (left == null) return right == null ? 0 : -1;
            if (right == null) return 1;
            return left is string text ? StringComparer.Ordinal.Compare(text, (string)right) : ((int)left).CompareTo((int)right);
        }
    }

    public static class MsiQueryReader
    {
        internal const int MaxRows = 65536, MaxCriteria = 64;
        internal enum FilterOperator { Eq, Ne, Lt, Le, Gt, Ge, IsNull, IsNotNull }
        internal readonly record struct NamedFilter(string Column, FilterOperator Operator, object Value);
        internal readonly record struct NamedSortKey(string Column, bool Descending);
        private readonly record struct BoundFilter(int Column, FilterOperator Operator, object Value, int IntValue, string StringValue);
        private readonly record struct BoundSortKey(int Column, bool Descending);

        public static MsiTableDataInfo Read(Stream stream, long offset, long? length, int maximumReadBytes, string table,
            string[] columns, IDictionary[] filters, IDictionary[] orderBy, int limit)
        {
            if (limit < 0 || limit > MaxRows) throw new ArgumentOutOfRangeException(nameof(limit));
            if (filters?.Length > MaxCriteria || orderBy?.Length > MaxCriteria)
                throw new ArgumentException("At most 64 filters and 64 sort keys are supported.");

            return MsiTableCatalogReader.ReadSingleTableQuery(stream, offset, length, maximumReadBytes, table, (schema, pool, tableStream) =>
            {
                int cellBudget = 1048576;
                var (widths, starts, rows) = MsiTableCatalogReader.PrepareTableLayout(schema, tableStream, pool, ref cellBudget);
                var ordinals = ColumnOrdinals(schema);
                var projection = BindProjection(ordinals, columns);
                var predicates = Array.ConvertAll(filters ?? Array.Empty<IDictionary>(), filter =>
                {
                    var entries = ReadOptions(filter, "Column", "Operator", "Value");
                    int c = ResolveColumn(ordinals, entries.GetValueOrDefault("Column"));
                    var op = ParseOperator(entries.GetValueOrDefault("Operator") as string);
                    if (IsNullCheck(op) && entries.ContainsKey("Value"))
                        throw new ArgumentException($"The {op} filter takes no Value.");
                    return BindFilter(schema, c, op, entries.GetValueOrDefault("Value"));
                });
                var sortKeys = Array.ConvertAll(orderBy ?? Array.Empty<IDictionary>(), sort =>
                {
                    var entries = ReadOptions(sort, "Column", "Descending");
                    int c = ResolveSortColumn(schema, ordinals, entries.GetValueOrDefault("Column"));
                    if (entries.TryGetValue("Descending", out object direction) && direction is not bool)
                        throw new ArgumentException("Descending must be a Boolean.");
                    return new BoundSortKey(c, direction is true);
                });
                return EvaluateRaw(schema, pool, tableStream, widths, starts, rows, projection, predicates, sortKeys, 0, limit);
            });
        }

        internal static MsiTableDataInfo ReadPlan(Stream stream, long offset, long? length, int maximumReadBytes, string table,
            string[] columns, NamedFilter[] filters, NamedSortKey[] orderBy, int skip, int limit)
        {
            return MsiTableCatalogReader.ReadSingleTableQuery(stream, offset, length, maximumReadBytes, table, (schema, pool, tableStream) =>
            {
                int cellBudget = 1048576;
                var (widths, starts, rows) = MsiTableCatalogReader.PrepareTableLayout(schema, tableStream, pool, ref cellBudget);
                var ordinals = ColumnOrdinals(schema);
                var projection = BindProjection(ordinals, columns);
                var predicates = Array.ConvertAll(filters, f => BindFilter(schema, ResolveColumn(ordinals, f.Column), f.Operator, f.Value));
                var sortKeys = Array.ConvertAll(orderBy, k => new BoundSortKey(ResolveSortColumn(schema, ordinals, k.Column), k.Descending));
                return EvaluateRaw(schema, pool, tableStream, widths, starts, rows, projection, predicates, sortKeys, skip, limit);
            });
        }

        private static MsiTableData EvaluateRaw(
            MsiCatalogTable schema, MsiStringPool pool, MemberStream tableStream,
            int[] widths, int[] starts, int rows,
            int[] projection, BoundFilter[] predicates, BoundSortKey[] sortKeys, int skip, int limit)
        {
            var projectedColumns = projection == null ? schema.Columns : Array.ConvertAll(projection, c => schema.Columns[c]);
            int size = (int)(tableStream?.Length ?? 0);
            if (rows == 0)
            {
                if (tableStream != null) tableStream.CheckLastLink();
                return new MsiTableData { Name = schema.Name, Columns = projectedColumns, Rows = Array.Empty<object[]>() };
            }

            byte[] rented = ArrayPool<byte>.Shared.Rent(size);
            try
            {
                ReadOnlySpan<byte> bytes = rented.AsSpan(0, size);
                tableStream.ReadAllInto(rented.AsSpan(0, size));

                // Validate binary markers and string reference bounds across the table so malformed
                // tables fail atomically even for Take(0) or filtered-out rows.
                for (int c = 0; c < schema.Columns.Length; c++)
                {
                    string kind = schema.Columns[c].StorageType;
                    int start = starts[c];
                    if (kind == "Binary")
                    {
                        for (int r = 0; r < rows; r++)
                        {
                            uint raw = U16(bytes, start + r * 2);
                            if (raw > 1) throw Malformed("A binary column contains a noncanonical stream marker.");
                        }
                    }
                    else if (kind == "String")
                    {
                        int width = widths[c];
                        for (int r = 0; r < rows; r++)
                        {
                            int raw = pool.Reference(bytes, start + r * width);
                            if (raw != 0 && !pool.IsDefined(raw))
                                throw Malformed("An MSI table references a missing string.");
                        }
                    }
                }

                if (limit == 0)
                    return new MsiTableData { Name = schema.Name, Columns = projectedColumns, Rows = Array.Empty<object[]>() };

                var strings = new Dictionary<int, string>();
                string DecodeString(int id)
                {
                    if (!strings.TryGetValue(id, out string text))
                    {
                        text = pool.Decode(id, MsiStringPool.MaxTableBytes);
                        strings.Add(id, text);
                    }
                    return text;
                }

                bool ordered = sortKeys.Length != 0;
                var selected = new List<int>(Math.Min(rows, ordered ? rows : limit));
                for (int r = 0; r < rows; r++)
                {
                    bool match = true;
                    for (int p = 0; p < predicates.Length; p++)
                    {
                        if (!MatchesRaw(bytes, schema, pool, widths, starts, r, predicates[p], DecodeString))
                        {
                            match = false;
                            break;
                        }
                    }
                    if (!match) continue;
                    if (!ordered && skip > 0) { skip--; continue; }
                    selected.Add(r);
                    if (!ordered && selected.Count == limit) break;
                }

                if (ordered && selected.Count > 1)
                {
                    // Pre-decode sort key values once per matching row to keep Sort O(M log M) with zero repeated decoding.
                    var keyValues = new object[sortKeys.Length][];
                    for (int k = 0; k < sortKeys.Length; k++)
                    {
                        int col = sortKeys[k].Column;
                        var colVals = new object[selected.Count];
                        string kind = schema.Columns[col].StorageType;
                        int start = starts[col], width = widths[col];
                        for (int i = 0; i < selected.Count; i++)
                            colVals[i] = ReadCell(bytes, pool, kind, start, width, selected[i], DecodeString);
                        keyValues[k] = colVals;
                    }
                    int[] positions = new int[selected.Count];
                    for (int i = 0; i < positions.Length; i++) positions[i] = i;
                    Array.Sort(positions, (ia, ib) =>
                    {
                        for (int k = 0; k < sortKeys.Length; k++)
                        {
                            var left = keyValues[k][ia];
                            var right = keyValues[k][ib];
                            int order = sortKeys[k].Descending ? MsiScalar.Compare(right, left) : MsiScalar.Compare(left, right);
                            if (order != 0) return order;
                        }
                        return selected[ia].CompareTo(selected[ib]);
                    });
                    var sortedRows = new List<int>(selected.Count);
                    for (int i = 0; i < positions.Length; i++) sortedRows.Add(selected[positions[i]]);
                    selected = sortedRows;
                }

                int startIdx = ordered ? Math.Min(skip, selected.Count) : 0;
                int outCount = Math.Min(selected.Count - startIdx, limit);
                int outCols = projection == null ? schema.Columns.Length : projection.Length;
                var resultRows = new object[outCount][];
                for (int i = 0; i < outCount; i++)
                {
                    int rowIdx = selected[startIdx + i];
                    var outRow = new object[outCols];
                    string cachedBinaryStreamName = null;
                    for (int j = 0; j < outCols; j++)
                    {
                        int col = projection == null ? j : projection[j];
                        string kind = schema.Columns[col].StorageType;
                        if (kind == "Binary")
                        {
                            uint raw = U16(bytes, starts[col] + rowIdx * 2);
                            if (raw != 0)
                            {
                                if (cachedBinaryStreamName == null)
                                    cachedBinaryStreamName = ComputeBinaryStreamNameRaw(bytes, schema, pool, widths, starts, rowIdx, DecodeString);
                                outRow[j] = new MsiBinaryReference { StreamName = cachedBinaryStreamName };
                            }
                        }
                        else
                        {
                            outRow[j] = ReadCell(bytes, pool, kind, starts[col], widths[col], rowIdx, DecodeString);
                        }
                    }
                    resultRows[i] = outRow;
                }

                return new MsiTableData { Name = schema.Name, Columns = projectedColumns, Rows = resultRows };
            }
            finally { ArrayPool<byte>.Shared.Return(rented); }
        }

        private static bool MatchesRaw(
            ReadOnlySpan<byte> bytes, MsiCatalogTable schema, MsiStringPool pool,
            int[] widths, int[] starts, int row, BoundFilter filter, Func<int, string> decodeString)
        {
            int col = filter.Column;
            string kind = schema.Columns[col].StorageType;
            int at = starts[col] + row * widths[col];
            uint raw = widths[col] == 4 ? U32(bytes, at) : kind == "String" ? (uint)pool.Reference(bytes, at) : U16(bytes, at);

            if (filter.Operator == FilterOperator.IsNull) return raw == 0;
            if (filter.Operator == FilterOperator.IsNotNull) return raw != 0;
            if (raw == 0) return false;

            int order;
            if (kind == "String")
            {
                string left = decodeString((int)raw);
                order = StringComparer.Ordinal.Compare(left, filter.StringValue);
            }
            else
            {
                int left = kind == "Int16" ? (int)raw - 0x8000 : unchecked((int)(raw ^ 0x80000000));
                order = left.CompareTo(filter.IntValue);
            }
            return filter.Operator switch
            {
                FilterOperator.Eq => order == 0,
                FilterOperator.Ne => order != 0,
                FilterOperator.Lt => order < 0,
                FilterOperator.Le => order <= 0,
                FilterOperator.Gt => order > 0,
                FilterOperator.Ge => order >= 0,
                _ => throw new InvalidOperationException()
            };
        }

        private static object ReadCell(ReadOnlySpan<byte> bytes, MsiStringPool pool, string kind, int start, int width, int row, Func<int, string> decodeString)
        {
            int at = start + row * width;
            if (kind == "String")
            {
                int raw = pool.Reference(bytes, at);
                return raw == 0 ? null : decodeString(raw);
            }
            if (kind == "Int16")
            {
                uint raw = U16(bytes, at);
                return raw == 0 ? null : (object)((int)raw - 0x8000);
            }
            uint raw32 = U32(bytes, at);
            return raw32 == 0 ? null : (object)unchecked((int)(raw32 ^ 0x80000000));
        }

        private static string ComputeBinaryStreamNameRaw(
            ReadOnlySpan<byte> bytes, MsiCatalogTable schema, MsiStringPool pool,
            int[] widths, int[] starts, int row, Func<int, string> decodeString)
        {
            if (string.IsNullOrEmpty(schema.Name) || schema.Name.Length > MsiTableCatalogReader.MaxLogicalBinaryStreamNameLength)
                throw Malformed("An MSI binary stream name exceeds the 62-character logical limit.");
            var name = new StringBuilder(schema.Name);
            bool key = false;
            for (int k = 0; k < schema.Columns.Length; k++)
            {
                if ((schema.Columns[k].RawType & 0x2000) == 0) continue;
                string kind = schema.Columns[k].StorageType;
                if (kind == "Binary") throw Malformed("An MSI binary stream has an invalid row key.");
                object val = ReadCell(bytes, pool, kind, starts[k], widths[k], row, decodeString);
                if (val == null && (schema.Columns[k].RawType & 0x1000) == 0)
                    throw Malformed("An MSI binary stream has an invalid row key.");
                MsiTableCatalogReader.AppendBoundedBinaryStreamSegment(name, Convert.ToString(val, CultureInfo.InvariantCulture));
                key = true;
            }
            if (!key) throw Malformed("An MSI binary stream has no row key.");
            return name.ToString();
        }

        private static Dictionary<string, int> ColumnOrdinals(MsiCatalogTable schema)
        {
            var ordinals = new Dictionary<string, int>(schema.Columns.Length, StringComparer.Ordinal);
            for (int c = 0; c < schema.Columns.Length; c++) ordinals.Add(schema.Columns[c].Name, c);
            return ordinals;
        }

        private static int ResolveColumn(Dictionary<string, int> ordinals, object name)
        {
            if (name is string text && ordinals.TryGetValue(text, out int ordinal)) return ordinal;
            throw new ArgumentException($"Unknown MSI query column '{name}'. Column names are case-sensitive.");
        }

        private static int[] BindProjection(Dictionary<string, int> ordinals, string[] columns)
        {
            if (columns == null) return null;
            var projection = Array.ConvertAll(columns, name => ResolveColumn(ordinals, name));
            if (projection.Length == 0 || new HashSet<int>(projection).Count != projection.Length)
                throw new ArgumentException("Projection must contain at least one column and no duplicates.", nameof(columns));
            return projection;
        }

        private static int ResolveSortColumn(MsiCatalogTable schema, Dictionary<string, int> ordinals, object name)
        {
            int column = ResolveColumn(ordinals, name);
            if (schema.Columns[column].StorageType == "Binary")
                throw new ArgumentException($"Binary column '{schema.Columns[column].Name}' does not support sorting.");
            return column;
        }

        internal static FilterOperator ParseOperator(string value) => value switch
        {
            "Eq" => FilterOperator.Eq,
            "Ne" => FilterOperator.Ne,
            "Lt" => FilterOperator.Lt,
            "Le" => FilterOperator.Le,
            "Gt" => FilterOperator.Gt,
            "Ge" => FilterOperator.Ge,
            "IsNull" => FilterOperator.IsNull,
            "IsNotNull" => FilterOperator.IsNotNull,
            _ => throw new ArgumentException("Unsupported MSI filter operator. Use Eq, Ne, Lt, Le, Gt, Ge, IsNull or IsNotNull.")
        };

        internal static bool IsNullCheck(FilterOperator op) => op is FilterOperator.IsNull or FilterOperator.IsNotNull;

        private static BoundFilter BindFilter(MsiCatalogTable schema, int column, FilterOperator op, object value)
        {
            if (IsNullCheck(op)) return new BoundFilter(column, op, null, 0, null);
            object operand = MsiScalar.Operand(schema.Columns[column], value);
            if (operand is string s) return new BoundFilter(column, op, operand, 0, s);
            return new BoundFilter(column, op, operand, (int)operand, null);
        }

        private static Dictionary<string, object> ReadOptions(IDictionary source, params string[] allowed)
        {
            if (source == null) throw new ArgumentException("A query criterion cannot be null.");
            var options = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
            foreach (DictionaryEntry entry in source)
            {
                if (entry.Key is not string key || !Array.Exists(allowed, name => StringComparer.OrdinalIgnoreCase.Equals(name, key)) ||
                    !options.TryAdd(key, entry.Value))
                    throw new ArgumentException($"Unknown or duplicate MSI query option '{entry.Key}'.");
            }
            return options;
        }
    }
}
