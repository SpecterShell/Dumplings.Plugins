// SPDX-License-Identifier: Apache-2.0
// Binary table cells store a two-byte presence marker. The bytes live in an
// ordinary root stream named from the table and typed key values, not in the row.
using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;
using static Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader;

namespace Dumplings.WindowsInstaller.Partial
{
    // Payload values are internal write inputs. Inspection still returns detached references.
    internal abstract class MsiBinaryPayload
    {
        internal abstract void Plan(string encodedName, bool create, List<CellPatch> patches);
    }

    internal sealed class MsiTransformBinaryPayload : MsiBinaryPayload
    {
        private readonly byte[] Bytes;
        internal MsiTransformBinaryPayload(byte[] bytes) { Bytes = bytes; }
        internal override void Plan(string encodedName, bool create, List<CellPatch> patches) =>
            patches.Add(new CellPatch(encodedName, 0, Bytes, true, Create: create));
    }

    // The direct operation owns the open file. Planning records its destination
    // without copying the payload into the byte-backed table patches.
    internal sealed class MsiDirectBinaryPayload : MsiBinaryPayload
    {
        internal bool HasData { get; }
        internal string EncodedName { get; private set; }
        internal bool Create { get; private set; }
        internal MsiDirectBinaryPayload(bool hasData) { HasData = hasData; }
        internal override void Plan(string encodedName, bool create, List<CellPatch> patches)
        {
            EncodedName = encodedName;
            Create = create;
        }
    }

    public static partial class MsiSafeWriter
    {
        /// <summary>Changes one existing non-key binary cell. A null payload path clears a nullable cell.</summary>
        public static MsiWriteResult SetBinaryCell(string path, string destinationPath, string table, IDictionary key,
            string column, string payloadPath)
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(table);
            ArgumentException.ThrowIfNullOrWhiteSpace(column);
            if (key == null || key.Count == 0) throw new ArgumentException("Supply the complete MSI primary key.", nameof(key));
            var value = new MsiDirectBinaryPayload(payloadPath != null);
            var change = new MsiTableChange
            {
                Table = table,
                Operation = "Update",
                Key = key,
                Values = new Hashtable(StringComparer.Ordinal) { { column, value } }
            };
            return WriteBinaryChange(path, destinationPath, column, change, value, payloadPath);
        }

        /// <summary>Inserts one row with typed scalar fields and one binary value read from a file.</summary>
        public static MsiWriteResult InsertBinaryRow(string path, string destinationPath, string table, IDictionary row,
            string column, string payloadPath)
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(table);
            ArgumentException.ThrowIfNullOrWhiteSpace(column);
            ArgumentException.ThrowIfNullOrWhiteSpace(payloadPath);
            ArgumentNullException.ThrowIfNull(row);
            if (row.Count > 31) throw new ArgumentException("Supply at most 31 scalar columns for a binary row.", nameof(row));
            var values = new Hashtable(row, StringComparer.Ordinal);
            if (values.ContainsKey(column)) throw new ArgumentException("Omit the binary column from the row dictionary.", nameof(row));
            var value = new MsiDirectBinaryPayload(true);
            values.Add(column, value);
            var change = new MsiTableChange { Table = table, Operation = "Insert", Values = values };
            return WriteBinaryChange(path, destinationPath, column, change, value, payloadPath);
        }

        private static MsiWriteResult WriteBinaryChange(string path, string destinationPath, string column, MsiTableChange change,
            MsiDirectBinaryPayload value, string payloadPath)
        {
            if (payloadPath != null) RequireAbsolutePath(payloadPath, nameof(payloadPath));
            using var payload = payloadPath == null ? null : File.OpenRead(payloadPath);
            if (payload != null && payload.Length > MaxReplacementBytes)
                throw new ArgumentException("A binary payload must contain at most 128 MiB.", nameof(payloadPath));

            return WriteCopy(path, destinationPath, $"{change.Table}.{column}", member =>
            {
                var patches = EncodeTableChanges(member, new[] { change });
                if (payload != null && value.EncodedName == null)
                    throw new InvalidDataException("The binary payload was not assigned to an MSI stream.");
                var edits = new StreamEdit[patches.Length + (payload != null ? 1 : 0)];
                for (int i = 0; i < patches.Length; i++)
                {
                    var patch = patches[i];
                    edits[i] = PatchToEdit(patch);
                }
                if (payload != null) edits[^1] = new StreamEdit(value.EncodedName, 0, payload, true, Create: value.Create);
                return edits;
            });
        }
    }

    public static partial class MsiTableCatalogReader
    {
        private static void ValidateDirectBinaryEdit(MsiCatalogTable[] catalog, BatchTable table, object[] values, MsiCatalogColumn column)
        {
            if (column.StorageType != "Binary")
                throw new ArgumentException($"Column '{column.Name}' is not a binary column.", nameof(column));
            string name = BinaryStreamName(table.Schema.Name, table.Schema.Columns, values);
            // MSI permits dots in table names as well as key values. The edited
            // table's index cannot prove ownership when another binary schema
            // could derive the same dotted stream name.
            ValidateBinaryStreamOwnership(catalog, name);
        }

        private static void ValidateBinaryStreamOwnership(IEnumerable<MsiCatalogTable> catalog, string name)
        {
            int owners = 0;
            foreach (var table in catalog)
                if (name.StartsWith(table.Name + ".", StringComparison.OrdinalIgnoreCase) &&
                    Array.Exists(table.Columns, column => column.StorageType == "Binary") && ++owners > 1)
                    throw new NotSupportedException("Ambiguous cross-table binary stream names are unsupported.");
        }

        private static CellPatch[] EncodeBinaryChanges(MsiCompoundMember member, IEnumerable<BatchTable> tables, IEnumerable<MsiCatalogTable> catalog)
        {
            var original = new HashSet<string>(StringComparer.Ordinal);
            var retained = new HashSet<string>(StringComparer.Ordinal);
            var before = new Dictionary<string, int>(StringComparer.Ordinal);
            var after = new Dictionary<string, int>(StringComparer.Ordinal);
            var edited = new HashSet<string>(StringComparer.Ordinal);
            var payloads = new Dictionary<string, MsiBinaryPayload>(StringComparer.Ordinal);
            var moved = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var table in tables)
            {
                int binary = Array.FindIndex(table.Schema.Columns, column => column.StorageType == "Binary");
                foreach (var row in table.Original)
                    if (row.OriginalBinaryName != null)
                    {
                        original.Add(row.OriginalBinaryName);
                        before[row.OriginalBinaryName] = before.GetValueOrDefault(row.OriginalBinaryName) + 1;
                        if (row.Deleted || binary < 0 || row.Values[binary] is not MsiBinaryReference ||
                            BinaryStreamName(table.Schema.Name, table.Schema.Columns, row.Values) != row.OriginalBinaryName)
                            edited.Add(row.OriginalBinaryName);
                    }
                if (binary < 0) continue;
                foreach (var row in table.Active.Values)
                {
                    object value = row.Values[binary];
                    if (value == null) continue;
                    string name = BinaryStreamName(table.Schema.Name, table.Schema.Columns, row.Values);
                    retained.Add(name);
                    after[name] = after.GetValueOrDefault(name) + 1;
                    if (value is MsiBinaryPayload payload)
                    {
                        edited.Add(name);
                        payloads.TryAdd(name, payload);
                    }
                    else if (value is MsiBinaryReference reference && reference.StreamName != name)
                    {
                        edited.Add(name);
                        moved.TryAdd(name, reference.StreamName);
                    }
                }
            }
            if (original.Count == 0 && payloads.Count == 0) return Array.Empty<CellPatch>();
            // Dotted composite keys can share a physical stream. Scalar-only edits
            // preserve it. Partial deletion/replacement needs an explicit shared-owner
            // policy; dropping every owner is unambiguous and removes it once.
            foreach (string name in edited)
            {
                // A dotted table name can alias a different table's dotted key. The
                // changed-table index cannot prove ownership of that other table.
                ValidateBinaryStreamOwnership(catalog, name);
                if (after.GetValueOrDefault(name) != 0 && (before.GetValueOrDefault(name) > 1 || after.GetValueOrDefault(name) > 1))
                    throw new NotSupportedException("Ambiguous shared binary payload edits are unsupported.");
            }
            var encoded = new HashSet<string>(StringComparer.Ordinal);
            foreach (string name in original) encoded.Add(MsiStringPool.RootStreamName(name));
            foreach (string name in payloads.Keys) encoded.Add(MsiStringPool.RootStreamName(name));
            foreach (string name in moved.Keys) encoded.Add(MsiStringPool.RootStreamName(name));
            var streams = member.FindStreams(new List<string>(encoded).ToArray());
            foreach (string name in original)
                if (!streams.ContainsKey(MsiStringPool.RootStreamName(name))) throw Malformed("An edited binary table references a missing payload stream.");
            var patches = new List<CellPatch>();
            foreach (string name in original)
                if (!retained.Contains(name))
                    patches.Add(new CellPatch(MsiStringPool.RootStreamName(name), 0, Array.Empty<byte>(), true, Delete: true));
            foreach (var item in payloads)
            {
                string name = MsiStringPool.RootStreamName(item.Key);
                ValidateDirectoryName(name);
                bool create = !streams.ContainsKey(name);
                if (item.Value is MsiDirectBinaryPayload && !create && !original.Contains(item.Key))
                    throw new IOException("The binary stream name is already occupied by an unclaimed root stream.");
                item.Value.Plan(name, create, patches);
            }
            foreach (var item in moved)
            {
                string name = MsiStringPool.RootStreamName(item.Key);
                ValidateDirectoryName(name);
                ValidateBinaryStreamOwnership(catalog, item.Value);
                var source = streams[MsiStringPool.RootStreamName(item.Value)];
                if (source.Length > 128L << 20) throw Limit("A moved binary payload exceeds the 128 MiB write limit.");
                bool create = !streams.ContainsKey(name);
                if (!create && !original.Contains(item.Key)) throw new IOException("The moved binary stream name is occupied by an unclaimed root stream.");
                patches.Add(new CellPatch(name, 0, null, true, Create: create, Borrowed: source));
            }
            return patches.ToArray();
        }
    }
}
