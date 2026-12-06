// SPDX-License-Identifier: Apache-2.0
// An MST contains row records, not MSI column vectors:
// uint16 mask | primary-key fields | selected fields, all in column order.
// Mask 0 deletes; bit 0 plus (column count << 8) inserts a full row.
// Schema records precede data logically, regardless of CFB directory ordering.
using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;
using RowKey = Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader.BatchKey;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiTransformWriteResult
    {
        public string DestinationPath { get; internal set; }
        public bool HasChanges { get; internal set; }
        public int ChangedTables { get; internal set; }
        public int RecordCount { get; internal set; }
        public long BytesWritten { get; internal set; }
        public string SummaryNotice => "MSTs do not change the base SummaryInformation or embedded cabinet contents.";
    }

    public static partial class MsiSafeWriter
    {
        /// <summary>
        /// Generate a bounded standalone MST from two complete MSI databases without native APIs.
        /// SummaryInformation differences are excluded by the MST format. Other unrepresentable
        /// changes fail before publication. An identical pair returns HasChanges=false and no file.
        /// </summary>
        public static MsiTransformWriteResult GenerateTransform(string basePath, string updatedPath, string destinationPath)
        {
            RequireAbsolutePath(basePath, nameof(basePath)); RequireAbsolutePath(updatedPath, nameof(updatedPath));
            RequireAbsolutePath(destinationPath, nameof(destinationPath));
            if (File.Exists(destinationPath) || Directory.Exists(destinationPath)) throw new IOException("The MST destination already exists.");
            try
            {
                using var basis = new MsiTransformGenerator.Snapshot(basePath);
                using var updated = new MsiTransformGenerator.Snapshot(updatedPath);
                return new MsiTransformGenerator(basis, updated).Write(destinationPath);
            }
            catch (PartialReadException error) { throw new InvalidDataException($"{error.Reason}: {error.Message}", error); }
        }
    }

    internal sealed class MsiTransformGenerator
    {
        private const int MaxTableBytes = 2 << 20, MaxTransformBytes = 32 << 20;
        private readonly Snapshot basis, updated;
        private readonly SortedDictionary<string, Records> changes = new SortedDictionary<string, Records>(StringComparer.Ordinal);
        private readonly Dictionary<string, string> binary = new Dictionary<string, string>(StringComparer.Ordinal);
        private readonly HashSet<string> claimedBase = new HashSet<string>(StringComparer.Ordinal);
        private readonly HashSet<string> claimedUpdated = new HashSet<string>(StringComparer.Ordinal);
        private int recordCount, cellCount;

        internal MsiTransformGenerator(Snapshot basis, Snapshot updated) { this.basis = basis; this.updated = updated; }

        internal sealed class Snapshot : IDisposable
        {
            internal readonly FileStream Source;
            internal readonly MsiCompoundMember Member;
            internal readonly Dictionary<string, MsiTableData> Tables = new Dictionary<string, MsiTableData>(StringComparer.Ordinal);
            internal readonly Dictionary<string, LayoutEntry> Root = new Dictionary<string, LayoutEntry>(StringComparer.Ordinal);
            internal readonly List<LayoutEntry> Directory;
            internal readonly int CodePage;
            internal readonly Dictionary<string, string> Hashes = new Dictionary<string, string>(StringComparer.Ordinal);

            internal Snapshot(string path)
            {
                Source = File.OpenRead(path);
                try
                {
                    if (Source.Length > 1L << 30) throw new InvalidDataException("An MSI input exceeds the 1 GiB generation limit.");
                    Member = new MsiCompoundMember(Source, 0, Source.Length, (1L << 30) + (64L << 20));
                    Member.Open(); Directory = Member.ReadDirectoryTree();
                    foreach (var entry in Directory) if (entry.Parent == 0) Root.Add(entry.Name, entry);
                    var pool = Open(MsiStringPool.TableName("_StringPool"));
                    Span<byte> header = stackalloc byte[4]; pool.Read(0, header);
                    CodePage = (int)(BinaryPrimitives.ReadUInt32LittleEndian(header) & 0x7fffffff);
                    var catalog = MsiTableCatalogReader.Read(Source, 0, null, 32 << 20);
                    if (catalog.Status != "Complete") throw new InvalidDataException(catalog.Diagnostic);
                    if (catalog.Tables.Length > 512) throw new NotSupportedException("MST generation supports at most 512 persistent tables.");
                    var names = Array.ConvertAll(catalog.Tables, table => table.Name);
                    if (names.Length != 0)
                    {
                        var data = MsiTableCatalogReader.ReadData(Source, 0, null, 32 << 20, names);
                        if (data.Status != "Complete") throw new InvalidDataException(data.Diagnostic);
                        foreach (var table in data.Tables) Tables.Add(table.Name, table);
                    }
                }
                catch { Source.Dispose(); throw; }
            }

            internal MemberStream Open(string name)
            {
                if (!Root.TryGetValue(name, out var entry) || entry.ObjectType != 2)
                    throw new InvalidDataException("A referenced MSI stream is absent: " + name);
                return new MemberStream(Member, entry.FirstSector, entry.Length);
            }

            internal string Hash(string name)
            {
                if (!Hashes.TryGetValue(name, out var hash))
                {
                    using var source = Open(name).OpenRead();
                    hash = Convert.ToHexString(SHA256.HashData(source)); Hashes.Add(name, hash);
                }
                return hash;
            }

            internal string Property(string name, bool required = true)
            {
                if (Tables.TryGetValue("Property", out var table))
                    foreach (var row in table.Rows) if (row[0] as string == name) return row[1] as string;
                if (required) throw new InvalidDataException("Transform summary requires Property." + name);
                return "";
            }

            public void Dispose() => Source.Dispose();
        }

        private sealed class Records
        {
            internal MsiCatalogColumn[] Columns;
            internal readonly List<(ushort Mask, object[] Values)> Rows = new List<(ushort, object[])>();
        }

        private void Add(string name, MsiCatalogColumn[] columns, ushort mask, object[] row)
        {
            if (++recordCount > 65536 || (cellCount += columns.Length) > 262144)
                throw new InvalidDataException("The generated MST exceeds its row or cell limit.");
            if (!changes.TryGetValue(name, out var records)) changes.Add(name, records = new Records { Columns = columns });
            records.Rows.Add((mask, row));
        }

        internal MsiTransformWriteResult Write(string path)
        {
            if (basis.CodePage != updated.CodePage) throw new NotSupportedException("MST generation requires identical database code pages.");
            var names = new SortedSet<string>(basis.Tables.Keys, StringComparer.Ordinal); names.UnionWith(updated.Tables.Keys);
            foreach (string name in names)
            {
                basis.Tables.TryGetValue(name, out var oldTable); updated.Tables.TryGetValue(name, out var newTable);
                ClaimBinary(oldTable, claimedBase); ClaimBinary(newTable, claimedUpdated);
                CompareTable(name, oldTable, newTable);
            }
            ValidateOpaqueEntries();
            if (changes.Count == 0) return new MsiTransformWriteResult { DestinationPath = path };

            var pool = new TransformPool(basis.CodePage);
            foreach (var table in changes.Values)
                foreach (var row in table.Rows)
                    for (int c = 0; c < table.Columns.Length; c++)
                        if (IsPresent(table.Columns[c], row.Mask, c) && table.Columns[c].StorageType == "String" && row.Values[c] is string text) pool.Add(text);
            var streams = new List<MsiCompoundWriter.Entry>();
            try
            {
                void Bytes(string name, byte[] data) => streams.Add(new MsiCompoundWriter.Entry { Name = name, Payload = new MemoryStream(data, writable: false) });
                Bytes(MsiStringPool.TableName("_StringPool"), pool.Pool()); Bytes(MsiStringPool.TableName("_StringData"), pool.Data());
                foreach (var change in changes)
                    Bytes(MsiStringPool.TableName(change.Key), Encode(change.Value, pool));
                foreach (var payload in binary)
                    streams.Add(new MsiCompoundWriter.Entry { Name = MsiStringPool.RootStreamName(payload.Key), Payload = updated.Open(payload.Value).OpenRead() });
                Bytes(MsiSummaryInformation.StreamName, Summary());
                long written = MsiCompoundWriter.WriteNew(path, new Guid("000c1082-0000-0000-c000-000000000046"), streams, maximumBytes: MaxTransformBytes);
                return new MsiTransformWriteResult { DestinationPath = path, HasChanges = true, ChangedTables = changes.Count, RecordCount = recordCount, BytesWritten = written };
            }
            finally { foreach (var entry in streams) entry.Payload.Dispose(); }
        }

        private void CompareTable(string name, MsiTableData oldTable, MsiTableData newTable)
        {
            if (name[0] == '_') throw new NotSupportedException("MST generation cannot edit authored system tables.");
            var columns = newTable?.Columns ?? oldTable.Columns;
            if (columns.Length == 0 || columns.Length > 32) throw new NotSupportedException("MST tables require 1 through 32 columns.");
            if (oldTable == null)
            {
                Add("_Tables", MsiTransformReader.TablesSchema.Columns, 0x0101, new object[] { name });
                foreach (var column in columns) AddColumn(name, column, true);
            }
            else if (newTable == null)
            {
                Add("_Tables", MsiTransformReader.TablesSchema.Columns, 0, new object[] { name }); return;
            }
            else
            {
                if (columns.Length < oldTable.Columns.Length) throw new NotSupportedException("An MST cannot remove existing columns.");
                for (int c = 0; c < columns.Length; c++)
                    if (c < oldTable.Columns.Length)
                    {
                        var old = oldTable.Columns[c];
                        if (old.Name != columns[c].Name || (old.RawType & ~0x0100) != (columns[c].RawType & ~0x0100))
                            throw new NotSupportedException("An MST cannot change existing column definitions.");
                    }
                    else
                    {
                        if ((columns[c].RawType & 0x3000) != 0x1000) throw new NotSupportedException("MST appended columns must be nullable and non-key.");
                        AddColumn(name, columns[c], false);
                    }
            }

            var oldRows = Index(oldTable); var newRows = Index(newTable);
            foreach (var old in oldRows)
                if (!newRows.ContainsKey(old.Key)) Add(name, columns, 0, Extend(old.Value, columns.Length));
            foreach (var next in newRows)
            {
                if (!oldRows.TryGetValue(next.Key, out var old))
                {
                    IncludeBinary(next.Value); Add(name, columns, (ushort)((columns.Length << 8) | 1), next.Value); continue;
                }
                uint mask = 0;
                for (int c = 0; c < columns.Length; c++)
                {
                    object previous = c < old.Length ? old[c] : null, value = next.Value[c];
                    bool equal = previous is MsiBinaryReference oldBinary && value is MsiBinaryReference newBinary
                        ? basis.Hash(MsiStringPool.RootStreamName(oldBinary.StreamName)) == updated.Hash(MsiStringPool.RootStreamName(newBinary.StreamName))
                        : Equals(previous, value);
                    if (!equal) mask |= 1U << c;
                }
                if (mask == 0) continue;
                // The 16-bit masked form cannot address later columns or column zero.
                // A delete followed by a full insert expresses the same keyed-row change.
                if ((mask & 0xffff0001U) != 0)
                {
                    Add(name, columns, 0, Extend(old, columns.Length));
                    IncludeBinary(next.Value); Add(name, columns, (ushort)((columns.Length << 8) | 1), next.Value);
                }
                else
                {
                    IncludeBinary(next.Value, mask); Add(name, columns, (ushort)mask, next.Value);
                }
            }
        }

        private void AddColumn(string table, MsiCatalogColumn column, bool created) =>
            Add("_Columns", MsiTransformReader.ColumnsSchema(true).Columns, 0x0401,
                new object[] { table, created ? null : (object)column.Ordinal, column.Name, (int)column.RawType });

        private static object[] Extend(object[] row, int count)
        {
            if (row.Length == count) return row;
            var copy = new object[count]; row.CopyTo(copy, 0); return copy;
        }

        private static Dictionary<RowKey, object[]> Index(MsiTableData table)
        {
            var index = new Dictionary<RowKey, object[]>();
            if (table == null) return index;
            var keys = new List<int>();
            for (int c = 0; c < table.Columns.Length; c++) if ((table.Columns[c].RawType & 0x2000) != 0) keys.Add(c);
            if (keys.Count == 0) throw new InvalidDataException("An MSI table has no primary key.");
            int[] positions = keys.ToArray();
            foreach (var row in table.Rows)
                if (!index.TryAdd(new RowKey(row, positions), row)) throw new InvalidDataException("An MSI table has duplicate primary keys.");
            return index;
        }

        private static void ClaimBinary(MsiTableData table, HashSet<string> claimed)
        {
            if (table != null) foreach (var row in table.Rows) foreach (object value in row)
                if (value is MsiBinaryReference reference) claimed.Add(MsiStringPool.RootStreamName(reference.StreamName));
        }

        private void IncludeBinary(object[] row, uint mask = uint.MaxValue)
        {
            for (int c = 0; c < row.Length; c++)
                if ((mask & (1U << c)) != 0 && row[c] is MsiBinaryReference reference)
                {
                    string encoded = MsiStringPool.RootStreamName(reference.StreamName);
                    if (updated.Open(encoded).Length > 128L << 20) throw new InvalidDataException("An MST binary exceeds 128 MiB.");
                    binary.TryAdd(reference.StreamName, encoded);
                }
        }

        private void ValidateOpaqueEntries()
        {
            Dictionary<string, string> Opaque(Snapshot snapshot, HashSet<string> claimed)
            {
                var result = new Dictionary<string, string>(StringComparer.Ordinal);
                var paths = new Dictionary<uint, string> { [0] = "" };
                int pathCharacters = 0;
                var tableNames = new HashSet<string>(StringComparer.Ordinal) {
                    MsiStringPool.TableName("_Tables"), MsiStringPool.TableName("_Columns"),
                    MsiStringPool.TableName("_StringPool"), MsiStringPool.TableName("_StringData")
                };
                foreach (string name in snapshot.Tables.Keys) tableNames.Add(MsiStringPool.TableName(name));
                var pending = new List<LayoutEntry>(snapshot.Directory);
                while (pending.Count != 0)
                {
                    bool advanced = false;
                    for (int i = pending.Count - 1; i >= 0; i--)
                    {
                        var entry = pending[i];
                        if (!paths.TryGetValue(entry.Parent, out string parent)) continue;
                        int pathLength = checked(parent.Length + 1 + entry.Name.Length);
                        if (pathLength > 4096 || (pathCharacters += pathLength) > 4 << 20)
                            throw new InvalidDataException("The opaque storage paths exceed the generation metadata limit.");
                        string path = parent + '\0' + entry.Name;
                        if (entry.ObjectType == 1) { paths.Add(entry.Id, path); result.Add(path, "Storage:" + entry.Clsid); }
                        else if (entry.Parent != 0 || entry.Name != MsiSummaryInformation.StreamName &&
                            !tableNames.Contains(entry.Name) && !claimed.Contains(entry.Name))
                        {
                            using var stream = new MemberStream(snapshot.Member, entry.FirstSector, entry.Length).OpenRead();
                            result.Add(path, Convert.ToHexString(SHA256.HashData(stream)));
                        }
                        pending.RemoveAt(i); advanced = true;
                    }
                    if (!advanced) throw new InvalidDataException("The MSI storage tree is not reachable.");
                }
                return result;
            }
            // Binary markers must always point to actual bytes, including unchanged rows.
            foreach (string name in claimedBase) _ = basis.Open(name);
            foreach (string name in claimedUpdated) _ = updated.Open(name);
            var old = Opaque(basis, claimedBase); var next = Opaque(updated, claimedUpdated);
            if (old.Count != next.Count) throw new NotSupportedException("An MST cannot represent changed opaque streams or nested storages.");
            foreach (var entry in old)
                if (!next.TryGetValue(entry.Key, out string hash) || hash != entry.Value)
                    throw new NotSupportedException("An MST cannot represent changed opaque streams or nested storages.");
        }

        private byte[] Summary()
        {
            string oldCode = basis.Property("ProductCode"), newCode = updated.Property("ProductCode"), upgrade = basis.Property("UpgradeCode", required: false);
            if (!MsiTransformApplicability.IsMsiGuid(oldCode) || !MsiTransformApplicability.IsMsiGuid(newCode) || upgrade.Length != 0 && !MsiTransformApplicability.IsMsiGuid(upgrade))
                throw new InvalidDataException("MST summary identities must be braced GUIDs.");
            string Version(Snapshot snapshot)
            {
                string text = snapshot.Property("ProductVersion");
                if (!MsiTransformApplicability.TryVersion(text, out _)) throw new InvalidDataException("An MSI product version is malformed or out of range.");
                return text;
            }
            string Language(Snapshot snapshot)
            {
                if (!ushort.TryParse(snapshot.Property("ProductLanguage"), NumberStyles.None, CultureInfo.InvariantCulture, out ushort language))
                    throw new InvalidDataException("An MSI product language is malformed.");
                // A neutral platform leaves platform validation disabled. Language is the
                // database's ProductLanguage, as required by transform summary validation.
                return ";" + language.ToString(CultureInfo.InvariantCulture);
            }
            var edits = new SortedDictionary<uint, MsiSummaryWriter.Change>
            {
                [7] = new MsiSummaryWriter.Change("Template", 7, 30, Language(basis)),
                [8] = new MsiSummaryWriter.Change("LastSavedBy", 8, 30, Language(updated)),
                [9] = new MsiSummaryWriter.Change("RevisionNumber", 9, 30, oldCode + Version(basis) + ";" + newCode + Version(updated) + ";" + upgrade),
                [16] = new MsiSummaryWriter.Change("CharacterCount", 16, 3, upgrade.Length == 0 ? 0x01230000 : 0x09230000)
            };
            return MsiSummaryWriter.Create(basis.CodePage, edits);
        }

        private static bool IsPresent(MsiCatalogColumn column, ushort mask, int ordinal) =>
            (mask & 1) != 0 || (column.RawType & 0x2000) != 0 || ((uint)mask & (1U << ordinal)) != 0;

        private static byte[] Encode(Records records, TransformPool pool)
        {
            using var output = new MemoryStream();
            Span<byte> buffer = stackalloc byte[4];
            if (pool.Width == 3 && Array.Exists(records.Columns, column => column.StorageType == "String"))
            {
                // Switching at the start is valid even when the first IDs fit in two
                // bytes. Native writers may delay this marker until the first long ID.
                BinaryPrimitives.WriteUInt16LittleEndian(buffer, 3); output.Write(buffer.Slice(0, 2));
            }
            foreach (var row in records.Rows)
            {
                BinaryPrimitives.WriteUInt16LittleEndian(buffer, row.Mask); output.Write(buffer.Slice(0, 2));
                for (int c = 0; c < records.Columns.Length; c++)
                {
                    if (!IsPresent(records.Columns[c], row.Mask, c)) continue;
                    object value = row.Values[c];
                    string type = records.Columns[c].StorageType;
                    int width = type == "String" ? pool.Width : type == "Int32" ? 4 : 2;
                    uint raw = value == null ? 0 : type switch
                    {
                        "String" => (uint)pool.Id((string)value),
                        "Binary" => 1,
                        "Int16" => (uint)((int)value + 0x8000),
                        "Int32" => unchecked((uint)(int)value ^ 0x80000000U),
                        _ => throw new NotSupportedException("Unsupported MST field storage.")
                    };
                    BinaryPrimitives.WriteUInt32LittleEndian(buffer, raw); output.Write(buffer.Slice(0, width));
                }
                if (output.Length > MaxTableBytes) throw new InvalidDataException("A generated MST table exceeds 2 MiB.");
            }
            return output.ToArray();
        }

        private sealed class TransformPool
        {
            private readonly Encoding encoding;
            private readonly int codePage;
            private readonly Dictionary<string, int> ids = new Dictionary<string, int>(StringComparer.Ordinal);
            private readonly List<(byte[] Bytes, int References)> values = new List<(byte[], int)>();
            private int bytes;
            internal int Width => values.Count > ushort.MaxValue ? 3 : 2;
            internal TransformPool(int page) { codePage = page; encoding = MsiPartialReader.GetEncoding(page == 0 ? 20127 : page); }
            internal int Id(string text) => ids[text];
            internal void Add(string text)
            {
                if (ids.TryGetValue(text, out int id)) { var old = values[id - 1]; values[id - 1] = (old.Bytes, Math.Min(old.References + 1, ushort.MaxValue)); return; }
                if (text.Length == 0 || text.Contains('\0')) throw new InvalidDataException("An MST string is empty or contains NUL.");
                byte[] encoded = encoding.GetBytes(text);
                if (encoded.Length > 256 << 10 || (bytes += encoded.Length) > MaxTableBytes || encoding.GetString(encoded) != text)
                    throw new InvalidDataException("An MST string exceeds its encoding or size limit.");
                ids.Add(text, values.Count + 1); values.Add((encoded, 1));
            }
            internal byte[] Data()
            {
                var output = new byte[bytes]; int at = 0;
                foreach (var value in values) { value.Bytes.CopyTo(output, at); at += value.Bytes.Length; }
                return output;
            }
            internal byte[] Pool()
            {
                int size = 4;
                foreach (var value in values) size += value.Bytes.Length > ushort.MaxValue ? 8 : 4;
                if (size > MaxTableBytes) throw new InvalidDataException("The generated MST pool exceeds 2 MiB.");
                var output = new byte[size]; BinaryPrimitives.WriteUInt32LittleEndian(output, (uint)codePage | (Width == 3 ? 0x80000000U : 0));
                int at = 4;
                foreach (var value in values)
                {
                    if (value.Bytes.Length > ushort.MaxValue)
                    {
                        BinaryPrimitives.WriteUInt16LittleEndian(output.AsSpan(at + 2), (ushort)value.References);
                        BinaryPrimitives.WriteUInt32LittleEndian(output.AsSpan(at + 4), (uint)value.Bytes.Length); at += 8;
                    }
                    else
                    {
                        BinaryPrimitives.WriteUInt16LittleEndian(output.AsSpan(at), (ushort)value.Bytes.Length);
                        BinaryPrimitives.WriteUInt16LittleEndian(output.AsSpan(at + 2), (ushort)value.References); at += 4;
                    }
                }
                return output;
            }
        }
    }
}
