// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.IO;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    // PID_CHARCOUNT's lower word uses the documented MsiDatabaseApplyTransform error masks.
    [Flags]
    internal enum MsiTransformError : ushort
    {
        None = 0, AddExistingRow = 0x0001, DeleteMissingRow = 0x0002,
        AddExistingTable = 0x0004, DeleteMissingTable = 0x0008, UpdateMissingRow = 0x0010,
        Supported = AddExistingRow | DeleteMissingRow | AddExistingTable | DeleteMissingTable | UpdateMissingRow
    }

    public static partial class MsiSafeWriter
    {
        private const int TransformWriteReadLimit = 32 * 1024 * 1024;
        private static readonly Guid StandaloneTransformClsid = new Guid("000c1082-0000-0000-c000-000000000046");
        private static readonly Guid PatchClsid = new Guid("000c1086-0000-0000-c000-000000000046");

        /// <summary>
        /// Applies a standalone MST or one explicitly selected MSP transform to a new MSI copy.
        /// Requires absolute paths, a new destination, proven authored applicability, and a
        /// matching database code page. Authored row-conflict flags can skip the matching
        /// conflicting record. This never selects a patch sequence or applies file deltas.
        /// </summary>
        public static MsiWriteResult ApplyTransform(string path, string destinationPath, string transformPath, string storageName = null)
        {
            RequireAbsolutePath(transformPath, nameof(transformPath));
            if (storageName != null) ValidateDirectoryName(storageName);
            return WriteCopy(path, destinationPath, storageName == null ? "MST" : $"Transform:{storageName}", member =>
            {
                var patches = PlanTransform(member, transformPath, storageName);
                return Array.ConvertAll(patches, PatchToEdit);
            });
        }

        private static MsiTableCatalogReader.CellPatch[] PlanTransform(MsiCompoundMember member, string transformPath, string storageName)
        {
            var source = member.WriterSource;
            long originalPosition = source.Position;
            using var transform = File.OpenRead(transformPath);
            try
            {
                // Both readers borrow the writer's already opened source and restore its position.
                var context = ValidateTransformStorage(member, transform, storageName);
                var basis = MsiPartialReader.Read(source, 0, source.Length, TransformWriteReadLimit);
                if (basis.Status != "Complete")
                    throw new InvalidDataException($"Cannot read the base MSI for MST validation: {basis.Reason}: {basis.Diagnostic}");
                var catalog = MsiTableCatalogReader.Read(source, 0, source.Length, TransformWriteReadLimit);
                if (catalog.Status != "Complete")
                    throw new InvalidDataException($"Cannot read the base MSI catalog for MST validation: {catalog.Reason}: {catalog.Diagnostic}");

                var decoded = MsiTransformReader.ReadSelectedTransform(context.Member, context.Entries, catalog.Tables, storageName);
                var applicability = MsiTransformApplicability.Evaluate(decoded, basis);
                if (applicability.Status != MsiApplicabilityStatus.Applicable || applicability.UnsupportedFlags != 0)
                {
                    var conditions = Array.FindAll(applicability.Evidence, condition => condition.Status != MsiApplicabilityCheck.Match);
                    string detail = string.Join(", ", Array.ConvertAll(conditions, condition => $"{condition.Name}: {condition.Status}"));
                    throw new InvalidDataException($"MST applicability is {applicability.Status}: {detail}.");
                }
                if (decoded.Summary.ErrorFlags is not ushort flags)
                    throw new NotSupportedException("MST application requires an explicit error-suppression mask.");
                var errorPolicy = (MsiTransformError)flags;
                var unsupported = errorPolicy & ~MsiTransformError.Supported;
                if (unsupported != MsiTransformError.None)
                    throw new NotSupportedException($"Unsupported MST error-suppression flags: 0x{(ushort)unsupported:X4}.");

                var payloads = ReadTransformPayloads(context.Member, context.Entries, decoded.Tables);
                return MsiTableCatalogReader.EncodeTransformChanges(member, decoded.Tables, errorPolicy, payloads, decoded.SchemaChanges);
            }
            finally { source.Position = originalPosition; }
        }

        // The inspection reader can ignore opaque entries. Applying a transform must not
        // silently omit binary payloads, system table edits, or compound substorages.
        private static (MsiCompoundMember Member, Dictionary<string, LayoutEntry> Entries) ValidateTransformStorage(
            MsiCompoundMember basis, FileStream transform, string storageName)
        {
            if (transform.Length > (storageName == null ? TransformWriteReadLimit : MaxPackageBytes))
                throw new InvalidDataException(storageName == null ? "The standalone MST exceeds the 32 MiB write input limit." : "The MSP container exceeds the 1 GiB write input limit.");
            var member = new MsiCompoundMember(transform, 0, transform.Length, TransformWriteReadLimit);
            member.Open(requireBaseDatabase: false);
            string poolName = MsiStringPool.TableName("_StringPool");
            string dataName = MsiStringPool.TableName("_StringData");
            LayoutEntry pool = null;
            var entries = new Dictionary<string, LayoutEntry>(DirectoryNameEquality);
            foreach (var entry in SelectTransformEntries(member, storageName))
            {
                entries.Add(entry.Name, entry);
                if (entry.ObjectType != 2)
                    throw new NotSupportedException("MST application does not support compound substorages.");
                // Ordinary root streams must be claimed by binary row evidence below.
                if (entry.Name[0] != '\u4840' && entry.Name != MsiSummaryInformation.StreamName) continue;
                if (entry.Name == poolName) { pool = entry; continue; }
                if (entry.Name == dataName || entry.Name == MsiSummaryInformation.StreamName) continue;
                var name = entry.Name.Length == 1 ? null : MsiStringPool.DecodeExportableRootStreamName(entry.Name.Substring(1));
                if (name == null || MsiStringPool.TableName(name) != entry.Name)
                    throw new InvalidDataException("The MST contains a noncanonical table stream name.");
                if (name[0] == '_' && name != "_Tables" && name != "_Columns")
                    throw new NotSupportedException($"MST application does not support schema or system table changes ('{name}').");
            }
            if (pool == null || pool.Length < 4)
                throw new InvalidDataException("The MST string pool header is missing.");
            if (!basis.FindStreams(new[] { poolName }).TryGetValue(poolName, out var basePool) || basePool.Length < 4)
                throw new InvalidDataException("The base MSI string pool header is missing.");
            Span<byte> header = stackalloc byte[4];
            basePool.Read(0, header);
            uint baseCodePage = U32(header, 0) & 0x7fffffff;
            new MemberStream(member, pool.FirstSector, pool.Length).Read(0, header);
            if ((U32(header, 0) & 0x7fffffff) != baseCodePage)
                throw new NotSupportedException("MST application requires the same transform and base MSI string-pool code page.");
            return (member, entries);
        }

        private static Dictionary<string, MsiTransformBinaryPayload> ReadTransformPayloads(MsiCompoundMember member,
            Dictionary<string, LayoutEntry> selected, MsiTransformTable[] tables)
        {
            var entries = new Dictionary<string, LayoutEntry>(StringComparer.Ordinal);
            foreach (var entry in selected.Values)
                if (entry.ObjectType == 2 && entry.Name[0] != '\u4840' && entry.Name != MsiSummaryInformation.StreamName)
                    entries.Add(entry.Name, entry);
            var result = new Dictionary<string, MsiTransformBinaryPayload>(StringComparer.Ordinal);
            foreach (var table in tables)
                foreach (var row in table.Rows)
                    foreach (object value in row.Values)
                        if (value is MsiBinaryReference reference && !result.ContainsKey(reference.StreamName))
                        {
                            string encoded = MsiStringPool.RootStreamName(reference.StreamName);
                            if (!entries.Remove(encoded, out var entry)) throw Malformed("An MST binary row references a missing or noncanonical payload stream.");
                            var stream = new MemberStream(member, entry.FirstSector, entry.Length);
                            result.Add(reference.StreamName, new MsiTransformBinaryPayload(stream.ReadAll(TransformWriteReadLimit)));
                        }
            if (entries.Count != 0) throw new NotSupportedException("MST application does not support unclaimed non-table streams.");
            return result;
        }

        // An explicit MSP selector chooses one direct MST storage. This is a
        // database transform operation, not patch target selection or servicing.
        private static List<LayoutEntry> SelectTransformEntries(MsiCompoundMember member, string storageName)
        {
            var entries = member.ReadDirectoryTree();
            uint parent = 0;
            if (storageName == null)
            {
                if (member.RootClsid != StandaloneTransformClsid) throw new InvalidDataException("The input is not a standalone MST. Supply StorageName to select a transform in an MSP.");
            }
            else
            {
                if (member.RootClsid != PatchClsid) throw new InvalidDataException("StorageName requires an MSP container.");
                var storage = entries.Find(entry => entry.Parent == 0 && entry.ObjectType == 1 && DirectoryNameEquality.Equals(entry.Name, storageName));
                if (storage == null || storage.Clsid != StandaloneTransformClsid) throw new InvalidDataException("The MSP has no matching direct MST storage.");
                parent = storage.Id;
            }
            return entries.FindAll(entry => entry.Parent == parent);
        }
    }

    public static partial class MsiTableCatalogReader
    {
        internal static CellPatch[] EncodeTransformChanges(MsiCompoundMember member, MsiTransformTable[] tables,
            MsiTransformError errorPolicy, Dictionary<string, MsiTransformBinaryPayload> payloads, MsiTableSchemaChange[] schemaChanges)
        {
            if (tables.Length == 0 && schemaChanges.Length == 0) throw new NotSupportedException("The standalone MST contains no supported changes.");
            schemaChanges = Array.FindAll(schemaChanges, change => !change.Suppressed);

            Dictionary<string, MemberStream> streams = null;
            Dictionary<string, MsiCatalogTable> sourceSchemas = null;
            MsiStringPool pool = null;
            int cellBudget = 1048576;
            const MsiTransformError rowPolicies = MsiTransformError.AddExistingRow | MsiTransformError.DeleteMissingRow | MsiTransformError.UpdateMissingRow;
            if ((errorPolicy & rowPolicies) != MsiTransformError.None)
            {
                var names = new List<string>(Required);
                foreach (var table in tables) names.Add(MsiStringPool.TableName(table.Name));
                streams = member.FindStreams(names.ToArray());
                foreach (string name in new[] { StringPool, StringData })
                    if (!streams.ContainsKey(name)) throw new NotSupportedException("Row editing requires a complete base catalog.");
                pool = new MsiStringPool(streams[StringPool], streams[StringData]);
                pool.ValidateDataChain();
                sourceSchemas = new Dictionary<string, MsiCatalogTable>(StringComparer.Ordinal);
                foreach (var schema in Decode(streams[Tables], streams[Columns], pool)) sourceSchemas.Add(schema.Name, schema);
            }

            var changes = new List<MsiTableChange>();
            foreach (var table in tables)
            {
                uint keys = 0;
                for (int c = 0; c < table.Columns.Length; c++)
                {
                    var column = table.Columns[c];
                    if ((column.RawType & 0x2000) != 0) keys |= 1U << c;
                }

                // With no suppression, the batch writer already checks every key. Otherwise,
                // reuse its row index and replay key membership in MST record order so a later
                // record sees the effect of an earlier insert or delete in the same table.
                BatchTable index = streams == null ? null : LoadBatchTable(
                    sourceSchemas.GetValueOrDefault(table.Name) ?? new MsiCatalogTable { Name = table.Name, Columns = table.Columns },
                    streams.GetValueOrDefault(MsiStringPool.TableName(table.Name)), pool, ref cellBudget);
                foreach (var row in table.Rows)
                {
                    if (index != null && SkipTransformConflict(index, row, errorPolicy)) continue;
                    bool insert = row.Operation == MsiTransformOperation.FullRow;
                    var key = insert ? null : new Dictionary<string, object>(StringComparer.Ordinal);
                    var values = row.Operation == MsiTransformOperation.Delete ? null : new Dictionary<string, object>(StringComparer.Ordinal);
                    for (int c = 0; c < table.Columns.Length; c++)
                    {
                        uint bit = 1U << c;
                        if ((row.PresentColumns & bit) == 0) continue; // Omitted; a present null must still be written.
                        string column = table.Columns[c].Name;
                        if (!insert && (keys & bit) != 0) key.Add(column, row.Values[c]);
                        else values?.Add(column, row.Values[c] is MsiBinaryReference reference ? payloads[reference.StreamName] : row.Values[c]);
                    }
                    changes.Add(new MsiTableChange
                    {
                        Table = table.Name,
                        Operation = insert ? "Insert" : row.Operation == MsiTransformOperation.Update ? "Update" : "Delete",
                        Key = key,
                        Values = values
                    });
                }
            }
            return changes.Count == 0 && schemaChanges.Length == 0 ? Array.Empty<CellPatch>() : EncodeTableChanges(member, changes.ToArray(), schemaChanges);
        }

        private static bool SkipTransformConflict(BatchTable index, MsiTransformRow row, MsiTransformError errorPolicy)
        {
            var key = new BatchKey(row.Values, index.Keys);
            var conflict = MsiTransformError.None;
            switch (row.Operation)
            {
                case MsiTransformOperation.FullRow:
                    if (!index.Active.TryAdd(key, null)) conflict = MsiTransformError.AddExistingRow;
                    break;
                case MsiTransformOperation.Delete:
                    if (!index.Active.Remove(key)) conflict = MsiTransformError.DeleteMissingRow;
                    break;
                case MsiTransformOperation.Update:
                    if (!index.Active.ContainsKey(key)) conflict = MsiTransformError.UpdateMissingRow;
                    break;
            }
            // Native Windows Installer skips the whole conflicting record. A duplicate insert
            // does not replace values, and a missing masked update does not create a row.
            if (conflict == MsiTransformError.None) return false;
            if ((errorPolicy & conflict) != 0) return true;
            throw new ArgumentException(conflict == MsiTransformError.AddExistingRow
                ? "A row already has the supplied MSI primary key."
                : "No row matches the supplied MSI primary key.");
        }
    }
}
