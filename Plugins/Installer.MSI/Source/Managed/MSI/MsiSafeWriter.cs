// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers.Binary;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiWriteResult
    {
        public string DestinationPath { get; internal set; }
        public string Target { get; internal set; }
        public long BytesWritten { get; internal set; }
        public string SignatureNotice => "Treat the output MSI as unsigned. Existing signature streams are preserved but the package signature may be invalidated; no signature was verified or regenerated.";
    }

    public static partial class MsiSafeWriter
    {
        private const long MaxPackageBytes = 1L << 30;
        private const long MaxReplacementBytes = 128L << 20;
        private readonly record struct StreamEdit(string Name, long Offset, Stream Payload, bool Replace = false, bool Create = false, bool Delete = false);

        private static StreamEdit PatchToEdit(MsiTableCatalogReader.CellPatch patch) => new StreamEdit(patch.Name, patch.Offset,
            patch.Borrowed?.OpenRead() ?? new MemoryStream(patch.Bytes, writable: false), patch.Replace, patch.Create, patch.Delete);

        public static MsiWriteResult ReplaceStream(string path, string destinationPath, string name, string replacementPath)
            => WriteStreamFile(path, destinationPath, name, replacementPath, create: false);

        /// <summary>Create a new ordinary root stream, including an empty stream, in a new MSI copy.</summary>
        public static MsiWriteResult CreateStream(string path, string destinationPath, string name, string payloadPath)
            => WriteStreamFile(path, destinationPath, name, payloadPath, create: true);

        /// <summary>Remove one ordinary root stream. References from MSI tables are not repaired.</summary>
        public static MsiWriteResult DeleteStream(string path, string destinationPath, string name)
        {
            string encoded = EncodeOrdinaryStreamName(name);
            return WriteCopy(path, destinationPath, name, _ => new[] { new StreamEdit(encoded, 0, Stream.Null, true, Delete: true) });
        }

        private static string EncodeOrdinaryStreamName(string name)
        {
            if (string.IsNullOrEmpty(name) || name.Length > 62)
                throw new ArgumentException("A logical root stream name must contain 1 to 62 characters.", nameof(name));
            foreach (char value in name)
                if (char.IsControl(value) || (value >= '\u3800' && value <= '\u4840'))
                    throw new ArgumentException("Use a logical ordinary MSI stream name, not a property set or an encoded name.", nameof(name));
            string encoded = MsiStringPool.RootStreamName(name);
            if (encoded.Length > 31) throw new ArgumentException("The encoded stream name exceeds 31 UTF-16 characters.", nameof(name));
            MsiCompoundMember.ValidateDirectoryName(encoded);
            return encoded;
        }

        private static MsiWriteResult WriteStreamFile(string path, string destinationPath, string name, string replacementPath, bool create)
        {
            string encoded = EncodeOrdinaryStreamName(name);
            RequireAbsolutePath(replacementPath, nameof(replacementPath));
            using var replacement = File.OpenRead(replacementPath);
            if ((!create && replacement.Length == 0) || replacement.Length > MaxReplacementBytes)
                throw new ArgumentException(create ? "A new stream must contain at most 128 MiB." : "A replacement must contain between 1 byte and 128 MiB.", nameof(replacementPath));
            return WriteCopy(path, destinationPath, name, _ => new[] { new StreamEdit(encoded, 0, replacement, true, Create: create) });
        }

        public static MsiWriteResult SetIntegerCell(string path, string destinationPath, string table, IDictionary key,
            string column, object value) =>
            SetCell(path, destinationPath, table, key, column, value, isString: false);

        /// <summary>
        /// Edits a non-key string cell in a new, unsigned MSI copy. The value must be a nonempty
        /// string representable in the database code page, or null for a nullable column.
        /// </summary>
        public static MsiWriteResult SetStringCell(string path, string destinationPath, string table, IDictionary key,
            string column, object value) =>
            SetCell(path, destinationPath, table, key, column, value, isString: true);

        private static MsiWriteResult SetCell(string path, string destinationPath, string table, IDictionary key,
            string column, object value, bool isString)
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(table);
            ArgumentException.ThrowIfNullOrWhiteSpace(column);
            if (table[0] == '_' || MsiStringPool.TableName(table).Length > 31 || table.IndexOf('\0') >= 0)
                throw new ArgumentException("System tables and invalid table names cannot be edited.", nameof(table));
            if (key == null || key.Count == 0) throw new ArgumentException("Supply the full primary key.", nameof(key));
            return WriteCopy(path, destinationPath, $"{table}.{column}", member =>
            {
                var patches = MsiTableCatalogReader.EncodeCellEdit(member, table, key, column, value, isString);
                return Array.ConvertAll(patches, PatchToEdit);
            });
        }

        private static MsiWriteResult WriteCopy(string path, string destinationPath, string targetName,
            Func<MsiCompoundMember, StreamEdit[]> edit, long maximumReadBytes = 64L << 20)
        {
            RequireAbsolutePath(path, nameof(path));
            RequireAbsolutePath(destinationPath, nameof(destinationPath));
            if (File.Exists(destinationPath) || Directory.Exists(destinationPath))
                throw new IOException("The MSI destination already exists. A new file is required.");
            string temporary = null;
            StreamEdit[] changes = null;
            try
            {
                using (var source = File.OpenRead(path))
                {
                    if (source.Length > MaxPackageBytes) throw new InvalidDataException("The source MSI exceeds the 1 GiB write limit.");
                    var member = new MsiCompoundMember(source, 0, source.Length, maximumReadBytes);
                    member.Open();
                    var entries = member.ReadDirectoryTree();
                    changes = edit(member);
                    var sizes = new Dictionary<LayoutEntry, long>();
                    var added = new List<LayoutEntry>();
                    var removed = new HashSet<LayoutEntry>();
                    var targets = new LayoutEntry[changes.Length];
                    long bytes = 0;
                    bool resizeNeeded = false;
                    for (int i = 0; i < changes.Length; i++)
                    {
                        var change = changes[i];
                        var target = entries.Find(entry => entry.Parent == 0 && entry.ObjectType == 2 && entry.Name == change.Name);
                        if (change.Create)
                        {
                            if (change.Delete || !change.Replace) throw new InvalidDataException("A stream creation must replace its complete payload.");
                            ValidateDirectoryName(change.Name);
                            if (entries.Exists(entry => entry.Parent == 0 && CompareDirectoryNames(entry.Name, change.Name) == 0) ||
                                added.Exists(entry => CompareDirectoryNames(entry.Name, change.Name) == 0))
                                throw new IOException("The new MSI root stream name already exists.");
                            // Native _Streams also exposes literal, noncanonical CFB names.
                            // Do not add an encoded spelling of the same logical key.
                            string logical = MsiStringPool.DecodeRootStreamName(change.Name, requireCanonical: false);
                            if (logical != null && (entries.Exists(entry => entry.Parent == 0 && entry.ObjectType == 2 &&
                                MsiStringPool.DecodeRootStreamName(entry.Name, requireCanonical: false) == logical) ||
                                added.Exists(entry => MsiStringPool.DecodeRootStreamName(entry.Name, requireCanonical: false) == logical)))
                                throw new IOException("The new MSI logical root stream name already exists.");
                            target = new LayoutEntry { Parent = 0, Name = change.Name, ObjectType = 2, FirstSector = End };
                            added.Add(target);
                        }
                        if (target == null) throw new FileNotFoundException($"The target MSI root stream for '{targetName}' was not found.");
                        if (change.Delete) removed.Add(target);
                        long size = change.Replace ? change.Payload.Length : target.Length;
                        if (change.Offset < 0 || change.Offset > size || change.Payload.Length > size - change.Offset)
                            throw new InvalidDataException("The edit exceeds its MSI stream.");
                        targets[i] = target;
                        sizes.Add(target, size);
                        resizeNeeded |= size != target.Length;
                        bytes += change.Payload.Length;
                    }
                    var layout = member.GetWriteLayout(entries, sizes);
                    member.PlanDirectoryEdits(layout, entries, sizes, added, removed);
                    var resize = resizeNeeded || added.Count != 0 || removed.Count != 0 ? member.PlanStreamResizes(layout, MaxPackageBytes) : null;

                    string sibling = Path.Combine(Path.GetDirectoryName(destinationPath), $".dumplings-msi-{Guid.NewGuid():N}.tmp");
                    using (var output = new FileStream(sibling, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    {
                        temporary = sibling;
                        source.Position = 0;
                        source.CopyTo(output);
                        resize?.Invoke(output);
                        for (int i = 0; i < changes.Length; i++)
                        {
                            var locations = member.GetWriteLocations(layout, layout.Targets[targets[i]]);
                            WritePayload(output, changes[i].Payload, locations.Offsets, locations.Unit, changes[i].Offset);
                        }
                        output.Flush(flushToDisk: true);
                    }
                    File.Move(temporary, destinationPath, overwrite: false);
                    temporary = null;
                    return new MsiWriteResult { DestinationPath = destinationPath, Target = targetName, BytesWritten = bytes };
                }
            }
            catch (Exception error)
            {
                if (temporary != null)
                {
                    try { File.Delete(temporary); }
                    catch (Exception cleanup) when (cleanup is IOException or UnauthorizedAccessException)
                    {
                        throw new AggregateException("Unable to remove the incomplete MSI output.", error, cleanup);
                    }
                }
                if (error is PartialReadException read) throw new InvalidDataException($"{read.Reason}: {read.Message}", read);
                if (error is DecoderFallbackException) throw new InvalidDataException("The MSI contains invalid encoded text.", error);
                throw;
            }
            finally
            {
                if (changes != null)
                    foreach (var change in changes) change.Payload.Dispose();
            }
        }

        private static void WritePayload(Stream output, Stream payload, long[] sectors, int unit, long position)
        {
            Span<byte> buffer = stackalloc byte[unit];
            long remaining = payload.Length;
            while (remaining > 0)
            {
                int within = (int)(position % unit);
                int size = (int)Math.Min(unit - within, remaining);
                payload.ReadExactly(buffer.Slice(0, size));
                output.Position = sectors[(int)(position / unit)] + within;
                output.Write(buffer.Slice(0, size));
                position += size;
                remaining -= size;
            }
        }

        private static void RequireAbsolutePath(string path, string parameter)
        {
            if (!Path.IsPathFullyQualified(path)) throw new ArgumentException("Use an absolute filesystem path.", parameter);
        }
    }

    public static partial class MsiTableCatalogReader
    {
        internal readonly record struct CellPatch(string Name, long Offset, byte[] Bytes, bool Replace = false,
            bool Create = false, bool Delete = false, MemberStream Borrowed = null);

        internal static CellPatch[] EncodeCellEdit(MsiCompoundMember member, string table,
            IDictionary key, string column, object value, bool isString)
        {
            string encoded = MsiStringPool.TableName(table);
            var wanted = new List<string>(Required) { encoded };
            var streams = member.FindStreams(wanted.ToArray());
            foreach (string name in wanted)
                if (!streams.ContainsKey(name)) throw Malformed("The MSI table catalog or target stream is missing.");
            var pool = new MsiStringPool(streams[StringPool], streams[StringData]);
            var catalog = Decode(streams[Tables], streams[Columns], pool);
            var schema = Array.Find(catalog, item => item.Name == table)
                ?? throw new ArgumentException($"The MSI catalog does not declare table '{table}'.", nameof(table));

            const int KeyFlag = 0x2000, NullableFlag = 0x1000;
            var keyValues = new Dictionary<string, object>(StringComparer.Ordinal);
            foreach (DictionaryEntry item in key)
                if (item.Key is not string name || !keyValues.TryAdd(name, item.Value))
                    throw new ArgumentException("Primary key names must be unique strings.", nameof(key));
            var keys = new List<(int Column, object Operand)>();
            int editColumn = -1, precedingWidth = 0;
            for (int c = 0; c < schema.Columns.Length; c++)
            {
                var field = schema.Columns[c];
                if ((field.RawType & KeyFlag) != 0)
                {
                    if (!keyValues.Remove(field.Name, out var operand))
                        throw new ArgumentException($"The primary key must include '{field.Name}'.", nameof(key));
                    keys.Add((c, MsiScalar.Operand(field, operand)));
                }
                if (field.Name == column) editColumn = c;
                else if (editColumn == -1) precedingWidth += EditWidth(field, pool.Width);
            }
            if (keys.Count == 0 || keyValues.Count != 0) throw new ArgumentException("Supply exactly the declared primary key columns.", nameof(key));
            if (editColumn < 0) throw new ArgumentException($"Unknown column '{column}'.", nameof(column));
            var target = schema.Columns[editColumn];
            if ((target.RawType & KeyFlag) != 0 || (isString ? target.StorageType != "String" :
                target.StorageType is not ("Int16" or "Int32")))
                throw new ArgumentException(isString ? "Only non-key String columns can be edited." :
                    "Only non-key Int16 and Int32 columns can be edited.", nameof(column));
            if (value == null && (target.RawType & NullableFlag) == 0)
                throw new ArgumentException("Only a nullable MSI column can store NULL.", nameof(value));

            int cellBudget = 1048576;
            var rows = DecodeData(schema, streams[encoded], pool, new Dictionary<int, string>(), ref cellBudget).Rows;
            pool.ValidateDataChain();
            int rowIndex = -1;
            for (int r = 0; r < rows.Length; r++)
            {
                bool matches = true;
                foreach (var item in keys)
                    if (!Equals(rows[r][item.Column], item.Operand)) { matches = false; break; }
                if (!matches) continue;
                if (rowIndex != -1) throw Malformed("Multiple rows match the supplied MSI primary key.");
                rowIndex = r;
            }
            if (rowIndex == -1) throw new ArgumentException("No row matches the supplied MSI primary key.", nameof(key));
            if (isString)
            {
                int offset = precedingWidth * rows.Length + rowIndex * pool.Width;
                return EncodeStringEdit(member, catalog, streams, encoded, target, offset, value, pool,
                    (string)rows[rowIndex][editColumn], table, key);
            }
            bool shortInt = target.StorageType == "Int16";
            int width = shortInt ? 2 : 4;
            byte[] bytes = new byte[width];
            if (value != null)
            {
                int number = MsiScalar.Integer(value);
                if (shortInt)
                {
                    if (number <= short.MinValue || number > short.MaxValue)
                        throw new ArgumentOutOfRangeException(nameof(value), "MSI Int16 stores -32767 through 32767.");
                    BinaryPrimitives.WriteUInt16LittleEndian(bytes, (ushort)(number + 0x8000));
                }
                else
                {
                    if (number == int.MinValue) throw new ArgumentOutOfRangeException(nameof(value), "MSI Int32 reserves its minimum value for NULL.");
                    BinaryPrimitives.WriteUInt32LittleEndian(bytes, unchecked((uint)number) ^ 0x80000000);
                }
            }
            return new[] { new CellPatch(encoded, (long)precedingWidth * rows.Length + (long)rowIndex * width, bytes) };
        }

        private static int EditWidth(MsiCatalogColumn column, int stringWidth) => column.StorageType switch
        {
            "String" => stringWidth,
            "Int16" or "Binary" => 2,
            "Int32" => 4,
            _ => throw new ArgumentException("The table contains an unsupported storage type.")
        };

        private static CellPatch[] EncodeStringEdit(MsiCompoundMember member, MsiCatalogTable[] catalog,
            Dictionary<string, MemberStream> streams, string tableStream, MsiCatalogColumn column, int offset,
            object value, MsiStringPool pool, string current, string table, IDictionary key)
        {
            string next = ValidateWriteString(value, column);
            if (current == next) return Array.Empty<CellPatch>();
            Span<byte> oldCell = stackalloc byte[pool.Width];
            streams[tableStream].Read(offset, oldCell);
            int oldId = pool.Reference(oldCell, 0);
            var edit = EncodeStringReferences(member, catalog, streams, pool, new[] { next }, new[] { oldId });
            if (edit.ReferenceWidth > pool.Width)
                return EncodeTableChanges(member, new[] { new MsiTableChange { Table = table, Operation = "Update", Key = key,
                    Values = new Hashtable(StringComparer.Ordinal) { [column.Name] = value } } });
            int newId = edit.AddedIds[0];
            byte[] cell = new byte[pool.Width];
            BinaryPrimitives.WriteUInt16LittleEndian(cell, unchecked((ushort)newId));
            if (cell.Length == 3) cell[2] = (byte)(newId >> 16);
            var patches = new List<CellPatch> { new CellPatch(tableStream, offset, cell) };
            patches.AddRange(edit.Patches);
            return patches.ToArray();
        }
    }
}
