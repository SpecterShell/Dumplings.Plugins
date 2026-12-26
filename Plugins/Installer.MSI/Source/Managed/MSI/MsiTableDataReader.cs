// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public class MsiTableDataInfo
    {
        public string Status { get; internal set; }
        public string Reason { get; internal set; }
        public string Diagnostic { get; internal set; }
        public bool EvidenceOnly => true;
        public long BytesRead { get; internal set; }
        public MsiTableData[] Tables { get; internal set; }
    }

    public sealed class MsiSnapshotInputInfo : MsiTableDataInfo
    {
        public string[] Catalog { get; internal set; }
        public MsiSnapshotSummary SummaryInfo { get; internal set; }
    }

    public sealed class MsiPatchTableDataInfo : MsiTableDataInfo
    {
        public string EvidenceScope => "PatchTables";
        public bool TransformsApplied => false;
        public bool PatchApplied => false;
    }

    public sealed class MsiTableData
    {
        private Dictionary<string, int> columnOrdinals;
        public string Name { get; internal set; }
        public MsiCatalogColumn[] Columns { get; internal set; }
        public object[][] Rows { get; internal set; }

        // Consumers project by schema name rather than hardcoding vendor column positions.
        public object GetValue(int row, string column)
        {
            if ((uint)row >= (uint)Rows.Length) throw new ArgumentOutOfRangeException(nameof(row));
            if (columnOrdinals == null)
            {
                var map = new Dictionary<string, int>(Columns.Length, StringComparer.Ordinal);
                for (int c = 0; c < Columns.Length; c++) map[Columns[c].Name] = c;
                columnOrdinals = map;
            }
            if (columnOrdinals.TryGetValue(column, out int idx)) return Rows[row][idx];
            throw new ArgumentException("The requested column is not declared by this table.", nameof(column));
        }
    }

    public sealed class MsiBinaryReference
    {
        public string StreamName { get; internal set; }
    }

    public static partial class MsiTableCatalogReader
    {
        // MSI rows are stored as adjacent column vectors, not interleaved records.
        // A binary column has a two-byte marker; the stream name comes from the row keys.
        // Format references: MS-MSI database tables and Wine's table.c (reference only).
        public static MsiTableDataInfo ReadData(Stream stream, long offset, long? length, int maximumReadBytes, string[] names)
            => ReadDataCore(stream, offset, length, maximumReadBytes, names, false);

        public static MsiTableDataInfo ReadSnapshotData(Stream stream, long offset, long? length, int maximumReadBytes, string[] names)
            => ReadDataCore(stream, offset, length, maximumReadBytes, names, true);

        /// <summary>Reads authored root MSP tables without applying, sequencing or opening embedded transforms.</summary>
        public static MsiPatchTableDataInfo ReadPatchData(Stream stream, long offset, long? length, int maximumReadBytes, string[] names)
        {
            var data = ReadDataCore(stream, offset, length, maximumReadBytes, names, false, patch: true);
            return new MsiPatchTableDataInfo
            {
                Status = data.Status,
                Reason = data.Reason,
                Diagnostic = data.Diagnostic,
                BytesRead = data.BytesRead,
                Tables = data.Tables
            };
        }

        internal static MsiTableDataInfo ReadSingleTableQuery(
            Stream stream, long offset, long? length, int maximumReadBytes, string tableName,
            Func<MsiCatalogTable, MsiStringPool, MemberStream, MsiTableData> evaluator)
        {
            ArgumentNullException.ThrowIfNull(stream);
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("MSI table inspection requires a readable, seekable stream.", nameof(stream));
            if (offset < 0) throw new ArgumentOutOfRangeException(nameof(offset));
            if (maximumReadBytes <= 0 || maximumReadBytes > 32 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));
            if (string.IsNullOrWhiteSpace(tableName)) throw new ArgumentException("Table names must be nonempty and unique.", nameof(tableName));

            long? saved = null;
            MsiCompoundMember member = null;
            MsiTableDataInfo result = null;
            try
            {
                long sourceLength = stream.Length;
                if (offset > sourceLength || length < 0 || length > sourceLength - offset) throw new ArgumentOutOfRangeException(nameof(length));
                saved = stream.Position;
                member = new MsiCompoundMember(stream, offset, length ?? (sourceLength - offset), maximumReadBytes);
                member.Open(requireBaseDatabase: true);
                string encodedTable = MsiStringPool.TableName(tableName);
                var required = new string[Required.Length + 1];
                Array.Copy(Required, required, Required.Length);
                required[Required.Length] = encodedTable;
                var streams = member.FindStreams(required);
                foreach (string name in Required)
                    if (!streams.ContainsKey(name)) throw new PartialReadException("MissingCatalogTable", "The MSI table catalog or string streams are missing.");
                var pool = new MsiStringPool(streams[StringPool], streams[StringData]);
                var catalog = Decode(streams[Tables], streams[Columns], pool);
                MsiCatalogTable schema = null;
                for (int i = 0; i < catalog.Length; i++)
                    if (string.Equals(catalog[i].Name, tableName, StringComparison.Ordinal)) { schema = catalog[i]; break; }
                if (schema == null)
                    throw new PartialReadException("MissingTable", $"The MSI catalog does not declare table '{tableName}'.");
                streams.TryGetValue(encodedTable, out var tableStream);
                MsiTableData tableData = evaluator(schema, pool, tableStream);
                pool.ValidateDataChain();
                result = new MsiTableDataInfo { Status = "Complete", Tables = new[] { tableData }, BytesRead = member.BytesRead };
            }
            catch (PartialReadException ex) { result = DataFailure(ex.Reason, ex.Message, member?.BytesRead ?? 0); }
            catch (DecoderFallbackException) { result = DataFailure("Malformed", "An MSI table contains an invalid encoded string.", member?.BytesRead ?? 0); }
            catch (IOException ex) { result = DataFailure("ReadError", ex.Message, member?.BytesRead ?? 0); }
            finally
            {
                if (saved.HasValue)
                {
                    try { stream.Position = saved.Value; }
                    catch (IOException ex)
                    {
                        if (result?.Status != "Incomplete")
                            result = DataFailure("ReadError", $"Could not restore the MSI stream position: {ex.Message}", member?.BytesRead ?? 0);
                    }
                }
            }
            return result;
        }

        private static MsiTableDataInfo ReadDataCore(Stream stream, long offset, long? length, int maximumReadBytes, string[] names, bool snapshot, bool patch = false)
        {
            ArgumentNullException.ThrowIfNull(stream);
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("MSI table inspection requires a readable, seekable stream.", nameof(stream));
            if (offset < 0) throw new ArgumentOutOfRangeException(nameof(offset));
            if (maximumReadBytes <= 0 || maximumReadBytes > 32 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));
            if (names == null || names.Length == 0 || names.Length > MaxTables) throw new ArgumentException("Request at least one table, up to the catalog limit.", nameof(names));
            var unique = new HashSet<string>(StringComparer.Ordinal);
            foreach (string name in names)
                if (string.IsNullOrWhiteSpace(name) || !unique.Add(name)) throw new ArgumentException("Table names must be nonempty and unique.", nameof(names));
            long? saved = null;
            MsiCompoundMember member = null;
            MsiTableDataInfo result = null;
            try
            {
                long sourceLength = stream.Length;
                if (offset > sourceLength || length < 0 || length > sourceLength - offset) throw new ArgumentOutOfRangeException(nameof(length));
                saved = stream.Position;
                member = new MsiCompoundMember(stream, offset, length ?? (sourceLength - offset), maximumReadBytes);
                member.Open(requireBaseDatabase: !patch);
                if (patch && member.RootClsid != new Guid("000c1086-0000-0000-c000-000000000046"))
                    throw new PartialReadException("NotMsp", "The CFB root is not a Windows Installer patch.");
                var required = new List<string>(Required.Length + names.Length + (snapshot ? 1 : 0));
                required.AddRange(Required);
                foreach (string name in names) required.Add(MsiStringPool.TableName(name));
                if (snapshot) required.Add(MsiSummaryInformation.StreamName);
                var streams = member.FindStreams(required.ToArray());
                foreach (string name in Required)
                    if (!streams.ContainsKey(name)) throw new PartialReadException("MissingCatalogTable", "The MSI table catalog or string streams are missing.");
                var pool = new MsiStringPool(streams[StringPool], streams[StringData]);
                var catalog = Decode(streams[Tables], streams[Columns], pool);
                var lookup = new Dictionary<string, MsiCatalogTable>(catalog.Length, StringComparer.Ordinal);
                foreach (var table in catalog) lookup.Add(table.Name, table);
                var values = new List<MsiTableData>(names.Length);
                var decoded = new Dictionary<int, string>();
                int cellBudget = 1048576;
                for (int i = 0; i < names.Length; i++)
                {
                    if (!lookup.TryGetValue(names[i], out var schema))
                    {
                        if (snapshot) continue; // Optional analysis tables need not be authored.
                        throw new PartialReadException("MissingTable", $"The MSI catalog does not declare table '{names[i]}'.");
                    }
                    streams.TryGetValue(MsiStringPool.TableName(names[i]), out var tableStream);
                    values.Add(DecodeData(schema, tableStream, pool, decoded, ref cellBudget));
                }
                pool.ValidateDataChain();
                if (snapshot)
                {
                    if (!streams.TryGetValue(MsiSummaryInformation.StreamName, out var summary))
                        throw new PartialReadException("MissingSummaryInformation", "The base MSI has no SummaryInformation stream.");
                    var summaryInfo = MsiSummaryInformation.ReadSnapshot(summary);
                    var tableNames = new string[catalog.Length];
                    for (int i = 0; i < catalog.Length; i++) tableNames[i] = catalog[i].Name;
                    result = new MsiSnapshotInputInfo { Status = "Complete", Tables = values.ToArray(), Catalog = tableNames, SummaryInfo = summaryInfo, BytesRead = member.BytesRead };
                }
                else result = new MsiTableDataInfo { Status = "Complete", Tables = values.ToArray(), BytesRead = member.BytesRead };
            }
            catch (PartialReadException ex) { result = DataFailure(ex.Reason, ex.Message, member?.BytesRead ?? 0); }
            catch (DecoderFallbackException) { result = DataFailure("Malformed", "An MSI table contains an invalid encoded string.", member?.BytesRead ?? 0); }
            catch (IOException ex) { result = DataFailure("ReadError", ex.Message, member?.BytesRead ?? 0); }
            finally
            {
                if (saved.HasValue)
                {
                    try { stream.Position = saved.Value; }
                    catch (IOException ex)
                    {
                        // Keep the first transport failure; cleanup on a poisoned stream adds no evidence.
                        if (result?.Status != "Incomplete")
                            result = DataFailure("ReadError", $"Could not restore the MSI stream position: {ex.Message}", member?.BytesRead ?? 0);
                    }
                }
            }
            return result;
        }

        private static MsiTableDataInfo DataFailure(string reason, string message, long bytes) =>
            new MsiTableDataInfo { Status = "Incomplete", Reason = reason, Diagnostic = message, BytesRead = bytes };

        internal static (int[] Widths, int[] ColumnStarts, int Rows) PrepareTableLayout(
            MsiCatalogTable schema, MemberStream stream, MsiStringPool pool, ref int cellBudget)
        {
            int count = schema.Columns.Length;
            if (count == 0) throw Malformed("A requested MSI table has no columns.");
            var widths = new int[count];
            int rowWidth = 0;
            for (int c = 0; c < count; c++)
            {
                var column = schema.Columns[c];
                if (column.Ordinal != c + 1) throw Malformed("MSI column ordinals are not contiguous.");
                widths[c] = column.StorageType switch
                {
                    "String" => pool.Width,
                    "Int16" => 2,
                    "Int32" => 4,
                    "Binary" => 2,
                    _ => throw new PartialReadException("UnsupportedColumnType", "A requested MSI column has an unsupported storage type.")
                };
                rowWidth = checked(rowWidth + widths[c]);
            }
            // Persistent empty tables can have no corresponding stream at all.
            long size = stream?.Length ?? 0;
            if (size % rowWidth != 0) throw Malformed("An MSI table stream does not contain complete column vectors.");
            long rowCount = size / rowWidth;
            if (rowCount > 65536 || rowCount * count > cellBudget) throw Limit("Requested MSI rows exceed the row or cell limit.");
            cellBudget -= (int)rowCount * count;
            if (size > MsiStringPool.MaxTableBytes) throw Limit("A requested MSI metadata stream exceeds the size limit.");
            int rows = (int)rowCount;
            var starts = new int[count];
            int start = 0;
            for (int c = 0; c < count; c++) { starts[c] = start; start += rows * widths[c]; }
            return (widths, starts, rows);
        }

        private static MsiTableData DecodeData(MsiCatalogTable schema, MemberStream stream, MsiStringPool pool,
            Dictionary<int, string> strings, ref int cellBudget)
        {
            int count = schema.Columns.Length;
            var (widths, starts, rows) = PrepareTableLayout(schema, stream, pool, ref cellBudget);
            int size = (int)(stream?.Length ?? 0);
            if (rows == 0)
            {
                if (stream != null) stream.CheckLastLink();
                return new MsiTableData { Name = schema.Name, Columns = schema.Columns, Rows = Array.Empty<object[]>() };
            }

            byte[] rented = ArrayPool<byte>.Shared.Rent(size);
            try
            {
                ReadOnlySpan<byte> bytes = rented.AsSpan(0, size);
                stream.ReadAllInto(rented.AsSpan(0, size));
                var values = new object[rows][];
                for (int r = 0; r < rows; r++) values[r] = new object[count];
                bool hasBinary = false;
                for (int c = 0; c < count; c++)
                {
                    string kind = schema.Columns[c].StorageType;
                    int width = widths[c];
                    int start = starts[c];
                    if (kind == "String")
                    {
                        for (int r = 0; r < rows; r++)
                        {
                            int raw = pool.Reference(bytes, start + r * width);
                            if (raw == 0) continue;
                            if (!strings.TryGetValue(raw, out string text))
                            {
                                text = pool.Decode(raw, MsiStringPool.MaxTableBytes);
                                strings.Add(raw, text);
                            }
                            values[r][c] = text;
                        }
                    }
                    else if (kind == "Int16")
                    {
                        for (int r = 0; r < rows; r++)
                        {
                            uint raw = U16(bytes, start + r * 2);
                            if (raw != 0) values[r][c] = (int)raw - 0x8000;
                        }
                    }
                    else if (kind == "Int32")
                    {
                        for (int r = 0; r < rows; r++)
                        {
                            uint raw = U32(bytes, start + r * 4);
                            if (raw != 0) values[r][c] = unchecked((int)(raw ^ 0x80000000));
                        }
                    }
                    else
                    {
                        hasBinary = true;
                        for (int r = 0; r < rows; r++)
                        {
                            uint raw = U16(bytes, start + r * 2);
                            if (raw == 0) continue;
                            if (raw != 1) throw Malformed("A binary column contains a noncanonical stream marker.");
                            values[r][c] = new MsiBinaryReference();
                        }
                    }
                }
                if (hasBinary)
                {
                    foreach (object[] row in values)
                    {
                        string streamName = null;
                        for (int c = 0; c < count; c++)
                        {
                            if (row[c] is not MsiBinaryReference reference) continue;
                            if (streamName == null)
                                streamName = BinaryStreamName(schema.Name, schema.Columns, row);
                            reference.StreamName = streamName;
                        }
                    }
                }
                return new MsiTableData { Name = schema.Name, Columns = schema.Columns, Rows = values };
            }
            finally { ArrayPool<byte>.Shared.Return(rented); }
        }

        internal const int MaxLogicalBinaryStreamNameLength = 62;

        internal static void AppendBoundedBinaryStreamSegment(StringBuilder name, string segment)
        {
            string part = segment ?? string.Empty;
            if (part.Length > MaxLogicalBinaryStreamNameLength - 1 - name.Length)
                throw Malformed("An MSI binary stream name exceeds the 62-character logical limit.");
            name.Append('.').Append(part);
        }

        internal static string BinaryStreamName(string table, MsiCatalogColumn[] columns, object[] row)
        {
            if (string.IsNullOrEmpty(table) || table.Length > MaxLogicalBinaryStreamNameLength)
                throw Malformed("An MSI binary stream name exceeds the 62-character logical limit.");
            var name = new StringBuilder(table);
            bool key = false;
            for (int k = 0; k < columns.Length; k++)
                if ((columns[k].RawType & 0x2000) != 0)
                {
                    if (row[k] is MsiBinaryReference || row[k] == null && (columns[k].RawType & 0x1000) == 0)
                        throw Malformed("An MSI binary stream has an invalid row key.");
                    // Native Windows Installer retains an empty segment for a nullable
                    // key part: (NULL, 1) in Blob addresses the stream Blob..1.
                    AppendBoundedBinaryStreamSegment(name, Convert.ToString(row[k], CultureInfo.InvariantCulture));
                    key = true;
                }
            if (!key) throw Malformed("An MSI binary stream has no row key.");
            return name.ToString();
        }
    }
}
