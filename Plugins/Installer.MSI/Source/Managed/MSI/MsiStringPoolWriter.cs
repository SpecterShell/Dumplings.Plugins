// SPDX-License-Identifier: Apache-2.0
// _StringPool: uint32 code-page/width flags, followed by (uint16 length, uint16 refs).
// An extended-length entry occupies two records but one ID. _StringData concatenates
// the bytes in ID order. Zeroed entries retain their IDs and contribute no data bytes.
using System;
using System.Buffers.Binary;
using System.Buffers;
using System.Collections.Generic;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public static partial class MsiSafeWriter
    {
        /// <summary>Losslessly transcode all string-pool records, optionally including SummaryInformation, in a new copy.</summary>
        public static MsiWriteResult SetDatabaseCodePage(string path, string destinationPath, int codePage, bool includeSummary = false)
        {
            if (codePage < 0 || codePage > ushort.MaxValue) throw new ArgumentOutOfRangeException(nameof(codePage));
            return WriteCopy(path, destinationPath, "CodePage", member =>
            {
                var patches = new List<MsiTableCatalogReader.CellPatch>(MsiTableCatalogReader.EncodeCodePage(member, codePage));
                string name = MsiSummaryInformation.StreamName;
                if (includeSummary)
                {
                    if (!member.FindStreams(new[] { name }).TryGetValue(name, out var summary))
                        throw new FileNotFoundException("IncludeSummaryInformation requires an existing summary stream.");
                    var bytes = MsiSummaryWriter.Edit(summary, new SortedDictionary<uint, MsiSummaryWriter.Change>(), null, codePage);
                    if (bytes != null) patches.Add(new MsiTableCatalogReader.CellPatch(name, 0, bytes, true));
                }
                return Array.ConvertAll(patches.ToArray(), PatchToEdit);
            });
        }
    }

    public static partial class MsiTableCatalogReader
    {
        private readonly record struct WritableString(int PoolOffset, int DataOffset, int Size, int References, bool Extended);
        private readonly record struct PoolChanges(int[] AddedIds, CellPatch[] Patches, int ReferenceWidth = 0);

        private sealed class StringBytesComparer : IEqualityComparer<ReadOnlyMemory<byte>>
        {
            public bool Equals(ReadOnlyMemory<byte> left, ReadOnlyMemory<byte> right) => left.Span.SequenceEqual(right.Span);

            public int GetHashCode(ReadOnlyMemory<byte> value)
            {
                var hash = new HashCode();
                hash.AddBytes(value.Span);
                return hash.ToHashCode();
            }
        }

        // Transcoding keeps logical IDs and reference counts. It never reinterprets
        // the old bytes under the new code page or silently substitutes characters.
        internal static CellPatch[] EncodeCodePage(MsiCompoundMember member, int codePage)
        {
            var streams = member.FindStreams(new[] { StringPool, StringData });
            if (!streams.TryGetValue(StringPool, out var pool) || !streams.TryGetValue(StringData, out var data))
                throw Malformed("The database string streams are missing.");
            byte[] index = pool.ReadAll(MsiStringPool.MaxTableBytes), source = data.ReadAll(MsiStringPool.MaxTableBytes);
            if (index.Length < 4 || index.Length % 4 != 0) throw Malformed("The MSI string-pool header is malformed.");
            uint flags = U32(index, 0);
            int originalPage = (int)(flags & 0x7fffffff);
            var encoder = MsiPartialReader.GetEncoding(codePage == 0 ? 20127 : codePage);
            encoder.EncoderFallback = EncoderFallback.ExceptionFallback;
            if (codePage == originalPage) return Array.Empty<CellPatch>();
            var decoder = MsiPartialReader.GetEncoding(originalPage == 0 ? 20127 : originalPage);
            var records = new List<(int Size, ushort References)>();
            var output = new ArrayBufferWriter<byte>(Math.Max(1, source.Length));
            int position = 0;
            for (int at = 4; at < index.Length;)
            {
                int length = U16(index, at);
                ushort references = U16(index, at + 2);
                at += 4;
                if (length == 0 && references != 0)
                {
                    if (at > index.Length - 4) throw Malformed("An extended string record is truncated.");
                    uint size = U32(index, at); at += 4;
                    if (size <= ushort.MaxValue || size > source.Length) throw Malformed("An extended string length is invalid.");
                    length = (int)size;
                }
                if (length > source.Length - position) throw Malformed("The string pool extends outside string data.");
                string text = decoder.GetString(source, position, length);
                if (text.Contains('\0')) throw Malformed("A transcoded MSI string contains NUL.");
                int count;
                try
                {
                    count = encoder.GetByteCount(text);
                    if (count > MsiStringPool.MaxTableBytes - output.WrittenCount) throw Limit("The transcoded string data exceeds 2 MiB.");
                    var destination = output.GetSpan(count).Slice(0, count);
                    encoder.GetBytes(text.AsSpan(), destination);
                    if (encoder.GetString(destination) != text) throw new EncoderFallbackException("The transcoded value does not round-trip.");
                    output.Advance(count);
                }
                catch (EncoderFallbackException error) { throw new ArgumentException("An MSI string cannot be transcoded losslessly into the requested code page.", error); }
                records.Add((count, references));
                if (count > ushort.MaxValue && references == 0)
                    throw new NotSupportedException("An unreferenced string cannot become an extended string record.");
                position += length;
            }
            if (position != source.Length) throw Malformed("The string pool does not account for string data.");
            int total = 4;
            foreach (var record in records) total += record.Size > ushort.MaxValue ? 8 : 4;
            if (total > MsiStringPool.MaxTableBytes) throw Limit("The transcoded string pool exceeds 2 MiB.");
            var result = new byte[total];
            BinaryPrimitives.WriteUInt32LittleEndian(result, (flags & 0x80000000) | (uint)codePage);
            int offset = 4;
            foreach (var record in records)
            {
                bool extended = record.Size > ushort.MaxValue;
                BinaryPrimitives.WriteUInt16LittleEndian(result.AsSpan(offset), extended ? (ushort)0 : (ushort)record.Size);
                BinaryPrimitives.WriteUInt16LittleEndian(result.AsSpan(offset + 2), record.References);
                if (extended) BinaryPrimitives.WriteUInt32LittleEndian(result.AsSpan(offset + 4), (uint)record.Size);
                offset += extended ? 8 : 4;
            }
            return new[] { new CellPatch(StringPool, 0, result, true), new CellPatch(StringData, 0, output.WrittenSpan.ToArray(), true) };
        }

        private static string ValidateWriteString(object value, MsiCatalogColumn column)
        {
            if (value == null) return null;
            if (value is not string text || text.Length == 0 || text.Contains('\0'))
                throw new ArgumentException("Use nonempty text without NUL, or explicit null.", nameof(value));
            if (text.Length > MsiStringPool.MaxTableBytes || (column.DeclaredWidth != 0 && text.Length > column.DeclaredWidth))
                throw new ArgumentException("The value exceeds the MSI string column length limit.", nameof(value));
            return text;
        }

        private const int MaxCensusCells = 1048576;

        // Plan all reference changes together. IDs never move and holes are not reused.
        // Normal last-use removals verify their exact count; zero-ref, saturated (0xFFFF),
        // and newly saturating IDs trigger a bounded full census across persistent tables.
        private static PoolChanges EncodeStringReferences(MsiCompoundMember member, MsiCatalogTable[] catalog,
            Dictionary<string, MemberStream> streams, MsiStringPool pool, string[] added, int[] removed)
        {
            if (!Array.Exists(added, text => text != null) && !Array.Exists(removed, id => id != 0))
                return new PoolChanges(new int[added.Length], Array.Empty<CellPatch>());
            byte[] index = streams[StringPool].ReadAll(MsiStringPool.MaxTableBytes);
            byte[] data = streams[StringData].ReadAll(MsiStringPool.MaxTableBytes);
            int codePage = (int)(U32(index, 0) & 0x7fffffff);
            Encoding encoding = MsiPartialReader.GetEncoding(codePage == 0 ? 20127 : codePage);
            encoding.EncoderFallback = EncoderFallback.ExceptionFallback;
            var records = new List<WritableString> { default };
            for (int at = 4, start = 0; at < index.Length;)
            {
                int size = U16(index, at), refs = U16(index, at + 2);
                bool extended = size == 0 && refs != 0;
                if (extended) size = checked((int)U32(index, at + 4));
                records.Add(new WritableString(at, start, size, refs, extended));
                at += extended ? 8 : 4;
                start += size;
            }

            var changes = new Dictionary<int, int>();
            var removedCounts = new Dictionary<int, int>();
            void Change(int id, int delta)
            {
                if (id == 0) return;
                changes[id] = changes.GetValueOrDefault(id) + delta;
            }
            foreach (int id in removed)
            {
                if (id == 0) continue;
                if (id < 0 || id >= records.Count) throw Malformed("An MSI table references a missing string.");
                Change(id, -1);
                removedCounts[id] = removedCounts.GetValueOrDefault(id) + 1;
            }
            var appended = new List<byte[]>();
            var resolved = new Dictionary<string, int>(StringComparer.Ordinal);
            bool matchDecoded = codePage != 0 && !encoding.IsSingleByte && codePage != 65001;
            // A single distinct value (including a repeated batch value) scans only once
            // without an index. The scan below can otherwise reuse the visited prefix.
            string firstText = null;
            bool indexMatches = false;
            foreach (string text in added)
            {
                if (text == null) continue;
                if (firstText == null) firstText = text;
                else if (text != firstText) { indexMatches = true; break; }
            }
            var byteMatches = indexMatches && !matchDecoded
                ? new Dictionary<ReadOnlyMemory<byte>, int>(new StringBytesComparer()) : null;
            var textMatches = indexMatches && matchDecoded
                ? new Dictionary<string, int>(StringComparer.Ordinal) : null;
            int nextCandidate = 1;
            int FindExisting(string text, byte[] bytes)
            {
                if (byteMatches != null && byteMatches.TryGetValue(bytes, out int byteId)) return byteId;
                if (textMatches != null && textMatches.TryGetValue(text, out int textId)) return textId;
                // Index only the prefix a lookup actually visits, in ID order. A malformed
                // DBCS record after an earlier match should not invalidate that lookup.
                while (nextCandidate < records.Count)
                {
                    int candidate = nextCandidate++;
                    var entry = records[candidate];
                    if (entry.Size == 0) continue;
                    var stored = data.AsMemory(entry.DataOffset, entry.Size);
                    if (matchDecoded)
                    {
                        // The input already round-tripped, so a byte match also decodes
                        // to this text. Decode the loaded buffer once, including aliases.
                        string decoded = encoding.GetString(stored.Span);
                        if (decoded.Contains('\0')) throw Malformed("An MSI table string contains a NUL.");
                        textMatches?.TryAdd(decoded, candidate);
                        if (decoded == text) return candidate;
                    }
                    else
                    {
                        byteMatches?.TryAdd(stored, candidate);
                        if (stored.Span.SequenceEqual(bytes)) return candidate;
                    }
                }
                return 0;
            }

            int[] ids = new int[added.Length];
            for (int i = 0; i < added.Length; i++)
            {
                string text = added[i];
                if (text == null) continue;
                if (!resolved.TryGetValue(text, out int id))
                {
                    byte[] bytes;
                    try
                    {
                        if (encoding.GetByteCount(text) > MsiStringPool.MaxTableBytes)
                            throw new ArgumentException("The encoded value exceeds the 2 MiB string-data write limit.");
                        bytes = encoding.GetBytes(text);
                        if (encoding.GetString(bytes) != text)
                            throw new ArgumentException("The value cannot round-trip in the MSI code page.");
                    }
                    catch (EncoderFallbackException error)
                    {
                        throw new ArgumentException("The value cannot be encoded in the MSI code page.", nameof(added), error);
                    }
                    id = FindExisting(text, bytes);
                    if (id == 0)
                    {
                        id = records.Count + appended.Count;
                        if (id > 0xFFFFFF) throw Limit("The edit exceeds the MSI 24-bit string-ID limit.");
                        appended.Add(bytes);
                    }
                    resolved.Add(text, id);
                }
                ids[i] = id;
                Change(id, 1);
            }

            var verifyZero = new Dictionary<int, int>();
            var recompute = new HashSet<int>();
            var removedIds = new HashSet<int>();
            var finalRefs = new Dictionary<int, ushort>();
            bool poolChanged = appended.Count != 0;
            foreach (var pair in changes)
            {
                int id = pair.Key;
                if (id >= records.Count) continue;
                var entry = records[id];
                if (entry.Size == 0) throw Malformed("An MSI table references a missing string.");
                // An unchanged count needs no rewrite, even for extended or saturated
                // records. A nonempty record with a zero count still needs a census repair.
                if (pair.Value == 0 && entry.References != 0) continue;
                if (entry.References == 0 || entry.References == ushort.MaxValue)
                {
                    recompute.Add(id);
                    continue;
                }
                long count = (long)entry.References + pair.Value;
                if (count < 0) throw Malformed("The MSI string reference count understates its use by the edited row.");
                if (count >= ushort.MaxValue)
                {
                    recompute.Add(id);
                    continue;
                }
                poolChanged = true;
                if (count == 0)
                {
                    verifyZero.Add(id, entry.References);
                    removedIds.Add(id);
                }
                else finalRefs[id] = (ushort)count;
            }
            if (verifyZero.Count != 0 || recompute.Count != 0)
            {
                var found = CountStringReferences(member, catalog, streams, pool, verifyZero, recompute);
                foreach (int id in recompute)
                {
                    int sourceCount = found.GetValueOrDefault(id);
                    int removedCount = removedCounts.GetValueOrDefault(id);
                    if (sourceCount < removedCount)
                        throw Malformed("The MSI string reference count understates its use by the edited row.");
                    long nextCount = (long)sourceCount + changes[id];
                    if (nextCount < 0)
                        throw Malformed("The MSI string reference count understates its use by the edited row.");
                    if (nextCount == 0)
                    {
                        removedIds.Add(id);
                        poolChanged = true;
                    }
                    else
                    {
                        ushort stored = (ushort)Math.Min(nextCount, ushort.MaxValue);
                        finalRefs[id] = stored;
                        if (stored != records[id].References) poolChanged = true;
                    }
                }
            }
            if (!poolChanged) return new PoolChanges(ids, Array.Empty<CellPatch>());

            // Rebuild physical records while retaining logical IDs. Removing an extended
            // string leaves one four-byte hole, not two holes that would shift later IDs.
            int indexBytes = 4;
            for (int id = 1; id < records.Count; id++)
                indexBytes += records[id].Extended && !removedIds.Contains(id) ? 8 : 4;
            foreach (var bytes in appended) indexBytes += bytes.Length > ushort.MaxValue ? 8 : 4;
            if (indexBytes > MsiStringPool.MaxTableBytes) throw Limit("The edited MSI string pool exceeds the write limit.");
            var rewritten = new byte[indexBytes];
            index.AsSpan(0, 4).CopyTo(rewritten);
            bool widen = pool.Width == 2 && records.Count + appended.Count - 1 > ushort.MaxValue;
            if (widen) rewritten[3] |= 0x80;
            int nextIndex = 4;
            int outputSize = data.Length;
            for (int id = 1; id < records.Count; id++)
            {
                var entry = records[id];
                if (removedIds.Contains(id)) { outputSize -= entry.Size; nextIndex += 4; continue; }
                int size = entry.Extended ? 8 : 4;
                index.AsSpan(entry.PoolOffset, size).CopyTo(rewritten.AsSpan(nextIndex));
                ushort storedRefs = finalRefs.TryGetValue(id, out ushort updated) ? updated : (ushort)entry.References;
                BinaryPrimitives.WriteUInt16LittleEndian(rewritten.AsSpan(nextIndex + 2), storedRefs);
                nextIndex += size;
            }
            for (int i = 0; i < appended.Count; i++)
            {
                var bytes = appended[i];
                int count = changes[records.Count + i];
                ushort storedRefs = (ushort)Math.Min(count, ushort.MaxValue);
                bool extended = bytes.Length > ushort.MaxValue;
                BinaryPrimitives.WriteUInt16LittleEndian(rewritten.AsSpan(nextIndex), extended ? (ushort)0 : (ushort)bytes.Length);
                BinaryPrimitives.WriteUInt16LittleEndian(rewritten.AsSpan(nextIndex + 2), storedRefs);
                if (extended) BinaryPrimitives.WriteUInt32LittleEndian(rewritten.AsSpan(nextIndex + 4), (uint)bytes.Length);
                nextIndex += extended ? 8 : 4;
                outputSize = checked(outputSize + bytes.Length);
            }
            if (outputSize > MsiStringPool.MaxTableBytes) throw Limit("The edited MSI string data exceeds the write limit.");
            if (removedIds.Count == 0 && appended.Count == 0)
                return new PoolChanges(ids, new[] { new CellPatch(StringPool, 0, rewritten, true) }, widen ? 3 : pool.Width);
            byte[] output = new byte[outputSize];
            int next = 0;
            for (int i = 1; i < records.Count; i++)
            {
                var entry = records[i];
                if (removedIds.Contains(i)) continue;
                data.AsSpan(entry.DataOffset, entry.Size).CopyTo(output.AsSpan(next));
                next += entry.Size;
            }
            foreach (var bytes in appended) { bytes.CopyTo(output, next); next += bytes.Length; }
            return new PoolChanges(ids, new[] { new CellPatch(StringPool, 0, rewritten, true), new CellPatch(StringData, 0, output, true) }, widen ? 3 : pool.Width);
        }

        // Width belongs to the entire database. Rewrite every untouched string vector
        // together with the edited tables and header; integer/binary vectors stay raw.
        private static CellPatch[] WidenUnchangedStringVectors(MsiCompoundMember member, MsiCatalogTable[] catalog,
            Dictionary<string, MemberStream> streams, MsiStringPool pool, IEnumerable<string> changed, ref int cellBudget)
        {
            var skip = new HashSet<string>(changed, StringComparer.Ordinal);
            var schemas = new List<MsiCatalogTable>(catalog) { MsiTransformReader.TablesSchema, MsiTransformReader.ColumnsSchema() };
            var names = new List<string>();
            foreach (var schema in schemas)
                if (!skip.Contains(schema.Name)) names.Add(MsiStringPool.TableName(schema.Name));
            var sources = member.FindStreams(names.ToArray());
            var patches = new List<CellPatch>();
            foreach (var schema in schemas)
            {
                string name = MsiStringPool.TableName(schema.Name);
                if (skip.Contains(schema.Name) || !sources.TryGetValue(name, out var source) || source.Length == 0) continue;
                int before = 0, after = 0;
                foreach (var column in schema.Columns) { before += EditWidth(column, 2); after += EditWidth(column, 3); }
                if (before == 0) throw Malformed("A nonempty table has no columns while widening string references.");
                byte[] raw = ReadRows(source, schema.Name, before, 65536);
                int rows = raw.Length / before;
                if ((long)rows * schema.Columns.Length > cellBudget) throw Limit("String-ID widening exceeds the transaction cell limit.");
                cellBudget -= rows * schema.Columns.Length;
                if ((long)rows * after > MsiStringPool.MaxTableBytes) throw Limit("A widened table exceeds the 2 MiB write limit.");
                if (before == after) continue;
                var output = new byte[rows * after];
                int start = 0, next = 0;
                foreach (var column in schema.Columns)
                {
                    int width = EditWidth(column, 2);
                    if (column.StorageType == "String")
                    {
                        for (int r = 0; r < rows; r++)
                        {
                            int id = pool.Reference(raw, start + 2 * r);
                            if (id != 0 && !pool.IsDefined(id)) throw Malformed("A widened table references a missing string.");
                            BinaryPrimitives.WriteUInt16LittleEndian(output.AsSpan(next + 3 * r), (ushort)id);
                        }
                        next += rows * 3;
                    }
                    else { raw.AsSpan(start, rows * width).CopyTo(output.AsSpan(next)); next += rows * width; }
                    start += rows * width;
                }
                patches.Add(new CellPatch(name, 0, output, true));
            }
            return patches.ToArray();
        }

        private static Dictionary<int, int> CountStringReferences(MsiCompoundMember member, MsiCatalogTable[] catalog,
            Dictionary<string, MemberStream> streams, MsiStringPool pool, Dictionary<int, int> verifyZero, HashSet<int> recompute)
        {
            var found = new Dictionary<int, int>();
            int width = pool.Width;
            int cellBudget = MaxCensusCells;
            void ConsumeCells(long rows, int columns)
            {
                long cells = checked(rows * columns);
                if (cells > cellBudget) throw Limit("The MSI string-reference census exceeds the database cell limit.");
                cellBudget -= (int)cells;
            }
            void Count(ReadOnlySpan<byte> raw, int start, int rows)
            {
                for (int r = 0; r < rows; r++)
                {
                    int id = pool.Reference(raw, start + r * width);
                    if (id == 0) continue;
                    if (!pool.IsDefined(id)) throw Malformed("An MSI table references a missing string.");
                    if (verifyZero.TryGetValue(id, out int limit))
                    {
                        int count = found.GetValueOrDefault(id) + 1;
                        if (count > limit) throw Malformed("The MSI string reference count understates its use by persistent tables.");
                        found[id] = count;
                    }
                    else if (recompute.Contains(id))
                    {
                        found[id] = checked(found.GetValueOrDefault(id) + 1);
                    }
                }
            }
            byte[] tables = ReadRows(streams[Tables], "_Tables", width, MaxTables);
            int tableRows = tables.Length / width;
            ConsumeCells(tableRows, 1);
            Count(tables, 0, tableRows);
            byte[] columns = ReadRows(streams[Columns], "_Columns", 2 * width + 4, MaxColumns);
            int columnRows = columns.Length / (2 * width + 4);
            ConsumeCells(columnRows, 4);
            Count(columns, 0, columnRows);
            Count(columns, columnRows * (width + 2), columnRows);
            var names = Array.ConvertAll(catalog, table => MsiStringPool.TableName(table.Name));
            var sources = member.FindStreams(names);
            for (int i = 0; i < catalog.Length; i++)
            {
                if (names[i] == Tables || names[i] == Columns || !sources.TryGetValue(names[i], out var stream) || stream.Length == 0) continue;
                var schema = catalog[i];
                int rowWidth = 0;
                bool hasString = false;
                for (int c = 0; c < schema.Columns.Length; c++)
                {
                    var column = schema.Columns[c];
                    if (column.Ordinal != c + 1) throw Malformed("MSI column ordinals are not contiguous.");
                    if (column.StorageType == "String") hasString = true;
                    rowWidth = checked(rowWidth + EditWidth(column, width));
                }
                if (rowWidth == 0) throw Malformed("A nonempty MSI table has no columns.");
                if (stream.Length % rowWidth != 0) throw Malformed($"The MSI {schema.Name} table has an invalid row width.");
                long rowCount = stream.Length / rowWidth;
                if (rowCount > 65536) throw Limit($"The MSI {schema.Name} table exceeds the row limit.");
                if (stream.Length > MsiStringPool.MaxTableBytes) throw Limit($"The MSI {schema.Name} table exceeds the size limit.");
                ConsumeCells(rowCount, schema.Columns.Length);
                if (!hasString) { stream.CheckLastLink(); continue; }
                int length = (int)stream.Length;
                int rows = (int)rowCount;
                byte[] rented = ArrayPool<byte>.Shared.Rent(length);
                try
                {
                    ReadOnlySpan<byte> raw = rented.AsSpan(0, length);
                    stream.ReadAllInto(rented.AsSpan(0, length));
                    for (int c = 0, at = 0; c < schema.Columns.Length; c++)
                    {
                        var column = schema.Columns[c];
                        if (column.StorageType == "String") Count(raw, at, rows);
                        at += EditWidth(column, width) * rows;
                    }
                }
                finally { ArrayPool<byte>.Shared.Return(rented); }
            }
            foreach (var pair in verifyZero)
                if (found.GetValueOrDefault(pair.Key) != pair.Value) throw Malformed("The MSI string reference could not be verified.");
            return found;
        }
    }
}
