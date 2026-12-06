// SPDX-License-Identifier: Apache-2.0
// Fresh CFB layout (v3: 512-byte sectors; v4: 4096-byte sectors):
// header | regular payloads | root mini stream | miniFAT | directory | FAT | DIFAT
// Small streams use 64-byte mini sectors. All chains are planned before writing.
// Source payloads remain streams; directory/allocation metadata is bounded in RAM.
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public static partial class MsiSafeWriter
    {
        /// <summary>Create an empty or explicitly authored MSI database without a template or native API.</summary>
        public static MsiWriteResult CreateDatabase(string destinationPath, int codePage, MsiSchemaChange[] schemaChanges = null,
            MsiTableChange[] changes = null, int sectorSize = 512)
        {
            RequireAbsolutePath(destinationPath, nameof(destinationPath));
            if (codePage < 0 || codePage > ushort.MaxValue) throw new ArgumentOutOfRangeException(nameof(codePage));
            _ = MsiPartialReader.GetEncoding(codePage == 0 ? 20127 : codePage);
            if (File.Exists(destinationPath) || Directory.Exists(destinationPath)) throw new IOException("The MSI destination already exists.");
            string seed = Path.Combine(Path.GetDirectoryName(destinationPath), $".dumplings-msi-seed-{Guid.NewGuid():N}.tmp");
            var header = new byte[4]; BinaryPrimitives.WriteUInt32LittleEndian(header, (uint)codePage);
            var streams = new List<MsiCompoundWriter.Entry>();
            foreach (string name in new[] { "_StringPool", "_StringData", "_Tables", "_Columns" })
                streams.Add(new MsiCompoundWriter.Entry
                {
                    Name = MsiStringPool.TableName(name),
                    Payload = new MemoryStream(name == "_StringPool" ? header : Array.Empty<byte>(), writable: false)
                });
            try
            {
                MsiCompoundWriter.WriteNew(seed, new Guid("000c1084-0000-0000-c000-000000000046"), streams, sectorSize);
                if ((schemaChanges?.Length ?? 0) != 0) ApplySchemaChanges(seed, destinationPath, schemaChanges, changes);
                else if ((changes?.Length ?? 0) != 0) ApplyChanges(seed, destinationPath, changes);
                else File.Move(seed, destinationPath, overwrite: false);
                return new MsiWriteResult { DestinationPath = destinationPath, Target = "NewDatabase", BytesWritten = new FileInfo(destinationPath).Length };
            }
            finally
            {
                foreach (var stream in streams) stream.Payload.Dispose();
                File.Delete(seed);
            }
        }

        /// <summary>Repack all live MSI streams and storages, preserving logical data and directory metadata.</summary>
        public static MsiWriteResult Compact(string path, string destinationPath)
        {
            RequireAbsolutePath(path, nameof(path)); RequireAbsolutePath(destinationPath, nameof(destinationPath));
            using var source = File.OpenRead(path);
            if (source.Length > MaxPackageBytes) throw new InvalidDataException("The source exceeds the 1 GiB compaction limit.");
            try
            {
                var member = new MsiCompoundMember(source, 0, source.Length, MaxPackageBytes + (64L << 20));
                member.Open();
                long size = member.WriteCompacted(destinationPath);
                return new MsiWriteResult { DestinationPath = destinationPath, Target = "Compaction", BytesWritten = size };
            }
            catch (PartialReadException error) { throw new InvalidDataException($"{error.Reason}: {error.Message}", error); }
        }
    }

    internal static class MsiCompoundWriter
    {
        internal sealed class Entry
        {
            internal string Name;
            internal uint Parent;
            internal byte Type = 2;
            internal Stream Payload;
            internal byte[] Metadata;
            internal long Size;
            internal uint First = End;
        }

        internal static long WriteNew(string path, Guid clsid, List<Entry> entries, int sectorSize = 512,
            byte[] rootMetadata = null, byte[] originalHeader = null, long maximumBytes = 1L << 30)
        {
            if (!Path.IsPathFullyQualified(path)) throw new ArgumentException("Use an absolute destination path.", nameof(path));
            if (File.Exists(path) || Directory.Exists(path)) throw new IOException("The MSI destination already exists.");
            if (sectorSize != 512 && sectorSize != 4096 || entries.Count >= 16384) throw new ArgumentException("Unsupported CFB sector size or entry count.");
            var groups = new Dictionary<uint, List<LayoutEntry>>();
            long regular = 0, mini = 0;
            for (int i = 0; i < entries.Count; i++)
            {
                var entry = entries[i];
                ValidateDirectoryName(entry.Name);
                if (entry.Type != 1 && entry.Type != 2 || entry.Parent > entries.Count || entry.Parent != 0 && entries[(int)entry.Parent - 1].Type != 1)
                    throw new ArgumentException("A compound entry has an invalid type or parent.");
                if (!groups.TryGetValue(entry.Parent, out var children)) groups.Add(entry.Parent, children = new List<LayoutEntry>());
                children.Add(new LayoutEntry { Id = (uint)i + 1, Name = entry.Name });
                if (entry.Type == 1) continue;
                if (entry.Payload == null || !entry.Payload.CanRead || !entry.Payload.CanSeek) throw new ArgumentException("CFB payloads must be readable and seekable.");
                entry.Size = entry.Payload.Length;
                if (entry.Size < 0 || entry.Size > 1L << 30) throw new InvalidDataException("A CFB stream exceeds 1 GiB.");
                if (entry.Size >= 4096) { entry.First = (uint)regular; regular += Slots(entry.Size, sectorSize); }
                else if (entry.Size != 0) { entry.First = (uint)mini; mini += Slots(entry.Size, 64); }
            }
            foreach (var children in groups.Values)
            {
                children.Sort((a, b) => CompareDirectoryNames(a.Name, b.Name));
                for (int i = 1; i < children.Count; i++)
                    if (CompareDirectoryNames(children[i - 1].Name, children[i].Name) == 0) throw new ArgumentException("A CFB storage has colliding entry names.");
            }
            var pending = new Queue<uint>(); pending.Enqueue(0);
            int reached = 0;
            while (pending.TryDequeue(out uint parent))
                if (groups.TryGetValue(parent, out var children))
                    foreach (var child in children)
                    {
                        if (++reached > entries.Count) throw new ArgumentException("The compound directory contains a cycle.");
                        if (entries[(int)child.Id - 1].Type == 1) pending.Enqueue(child.Id);
                    }
            if (reached != entries.Count) throw new ArgumentException("The compound directory contains unreachable entries.");

            int perFat = sectorSize / 4;
            long rootCount = Slots(mini * 64, sectorSize), miniFatCount = Slots(mini * 4, sectorSize);
            long directoryCount = Slots((entries.Count + 1L) * 128, sectorSize);
            long rootFirst = regular, miniFatFirst = rootFirst + rootCount, directoryFirst = miniFatFirst + miniFatCount;
            long dataCount = directoryFirst + directoryCount, fatCount = 0, difatCount = 0;
            while (true)
            {
                long nextFat = Slots(dataCount + fatCount + difatCount, perFat);
                long nextDifat = Slots(Math.Max(0, nextFat - 109), perFat - 1);
                if (nextFat == fatCount && nextDifat == difatCount) break;
                fatCount = nextFat; difatCount = nextDifat;
            }
            long length = checked((dataCount + fatCount + difatCount + 1) * sectorSize);
            if (length > maximumBytes) throw new InvalidDataException("The rebuilt CFB exceeds its output byte limit.");
            var fat = new uint[checked((int)(fatCount * perFat))]; Array.Fill(fat, Free);
            var miniFat = new uint[checked((int)(miniFatCount * perFat))]; Array.Fill(miniFat, Free);
            void Link(uint[] vector, long first, long count)
            {
                for (long i = 0; i < count; i++) vector[(int)(first + i)] = i + 1 == count ? End : (uint)(first + i + 1);
            }
            foreach (var entry in entries)
                if (entry.Size != 0) Link(entry.Size < 4096 ? miniFat : fat, entry.First, Slots(entry.Size, entry.Size < 4096 ? 64 : sectorSize));
            Link(fat, rootFirst, rootCount); Link(fat, miniFatFirst, miniFatCount); Link(fat, directoryFirst, directoryCount);
            for (long i = 0; i < fatCount; i++) fat[(int)(dataCount + i)] = Fat;
            for (long i = 0; i < difatCount; i++) fat[(int)(dataCount + fatCount + i)] = Difat;

            var directory = new byte[checked((int)(directoryCount * sectorSize))];
            void Record(uint id, string name, byte type, byte[] metadata, uint first, long size)
            {
                var record = directory.AsSpan((int)id * 128, 128);
                if (metadata != null) metadata.AsSpan(0, 128).CopyTo(record);
                record.Slice(0, 64).Clear();
                DirectoryEncoding.GetBytes(name, record.Slice(0, 64));
                BinaryPrimitives.WriteUInt16LittleEndian(record.Slice(64), (ushort)((name.Length + 1) * 2));
                record[66] = type; record[67] = 1;
                foreach (int offset in new[] { 68, 72, 76 }) BinaryPrimitives.WriteUInt32LittleEndian(record.Slice(offset), Free);
                BinaryPrimitives.WriteUInt32LittleEndian(record.Slice(116), first);
                BinaryPrimitives.WriteInt64LittleEndian(record.Slice(120), size);
            }
            Record(0, "Root Entry", 5, rootMetadata, rootCount == 0 ? End : (uint)rootFirst, mini * 64);
            clsid.TryWriteBytes(directory.AsSpan(80, 16));
            for (int i = 0; i < entries.Count; i++)
            {
                var entry = entries[i];
                Record((uint)i + 1, entry.Name, entry.Type, entry.Metadata, entry.Type == 1 ? 0 : entry.First, entry.Size);
            }
            foreach (var group in groups)
            {
                uint child = BuildSiblingTree(group.Value, (id, color, left, right) =>
                {
                    var record = directory.AsSpan((int)id * 128, 128);
                    record[67] = color;
                    BinaryPrimitives.WriteUInt32LittleEndian(record.Slice(68), left);
                    BinaryPrimitives.WriteUInt32LittleEndian(record.Slice(72), right);
                });
                BinaryPrimitives.WriteUInt32LittleEndian(directory.AsSpan((int)group.Key * 128 + 76), child);
            }
            var header = new byte[sectorSize];
            if (originalHeader != null) originalHeader.AsSpan(0, 512).CopyTo(header);
            Convert.FromHexString("D0CF11E0A1B11AE1").CopyTo(header, 0);
            BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(24), 0x3e);
            BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(26), sectorSize == 512 ? (ushort)3 : (ushort)4);
            BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(28), 0xfffe);
            BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(30), sectorSize == 512 ? (ushort)9 : (ushort)12);
            BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(32), 6);
            void H(int offset, long value) => BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(offset), (uint)value);
            H(40, sectorSize == 512 ? 0 : directoryCount); H(44, fatCount); H(48, directoryFirst); H(56, 4096);
            H(60, miniFatCount == 0 ? End : miniFatFirst); H(64, miniFatCount);
            H(68, difatCount == 0 ? End : dataCount + fatCount); H(72, difatCount);
            for (int i = 0; i < 109; i++) H(76 + 4 * i, i < fatCount ? dataCount + i : Free);

            string temporary = null;
            try
            {
                string candidate = Path.Combine(Path.GetDirectoryName(path), $".dumplings-msi-{Guid.NewGuid():N}.tmp");
                using (var output = new FileStream(candidate, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    temporary = candidate; output.SetLength(length); output.Write(header);
                    byte[] buffer = ArrayPool<byte>.Shared.Rent(64 * 1024);
                    try
                    {
                        foreach (var entry in entries)
                        {
                            if (entry.Type != 2 || entry.Size == 0) continue;
                            output.Position = entry.Size < 4096 ? (rootFirst + 1) * sectorSize + entry.First * 64L : (entry.First + 1L) * sectorSize;
                            entry.Payload.Position = 0;
                            long remaining = entry.Size;
                            while (remaining != 0)
                            {
                                int count = (int)Math.Min(remaining, buffer.Length);
                                entry.Payload.ReadExactly(buffer.AsSpan(0, count));
                                output.Write(buffer.AsSpan(0, count)); remaining -= count;
                            }
                        }
                    }
                    finally { ArrayPool<byte>.Shared.Return(buffer); }
                    output.Position = (directoryFirst + 1) * sectorSize; output.Write(directory);
                    WriteVector(output, (miniFatFirst + 1) * sectorSize, miniFat, sectorSize);
                    WriteVector(output, (dataCount + 1) * sectorSize, fat, sectorSize);
                    var difat = new byte[sectorSize];
                    for (int d = 0; d < difatCount; d++)
                    {
                        for (int i = 0; i < perFat - 1; i++)
                        {
                            long index = 109 + (long)d * (perFat - 1) + i;
                            BinaryPrimitives.WriteUInt32LittleEndian(difat.AsSpan(i * 4), index < fatCount ? (uint)(dataCount + index) : Free);
                        }
                        BinaryPrimitives.WriteUInt32LittleEndian(difat.AsSpan(sectorSize - 4), d + 1 == difatCount ? End : (uint)(dataCount + fatCount + d + 1));
                        output.Position = (dataCount + fatCount + d + 1) * sectorSize; output.Write(difat);
                    }
                    output.Flush(true);
                }
                File.Move(temporary, path, overwrite: false); temporary = null;
                return length;
            }
            catch (Exception error)
            {
                if (temporary != null)
                    try { File.Delete(temporary); }
                    catch (Exception cleanup) when (cleanup is IOException or UnauthorizedAccessException)
                    { throw new AggregateException("Unable to remove the incomplete rebuilt CFB.", error, cleanup); }
                throw;
            }
        }

        private static long Slots(long size, int unit) => (size + unit - 1) / unit;
        private static void WriteVector(Stream output, long position, uint[] values, int sectorSize)
        {
            output.Position = position;
            var buffer = new byte[sectorSize];
            for (int offset = 0; offset < values.Length; offset += sectorSize / 4)
            {
                for (int i = 0; i < sectorSize / 4; i++) BinaryPrimitives.WriteUInt32LittleEndian(buffer.AsSpan(i * 4), values[offset + i]);
                output.Write(buffer);
            }
        }
    }

    internal sealed partial class MsiCompoundMember
    {
        internal long WriteCompacted(string destination)
        {
            var entries = ReadDirectoryTree();
            _ = GetWriteLayout(entries, new Dictionary<LayoutEntry, long>()); // Prove exclusive chain ownership before copying.
            var ids = new Dictionary<uint, uint> { [0] = 0 };
            for (int i = 0; i < entries.Count; i++) ids.Add(entries[i].Id, (uint)i + 1);
            var output = new List<MsiCompoundWriter.Entry>();
            try
            {
                foreach (var entry in entries)
                    output.Add(new MsiCompoundWriter.Entry
                    {
                        Name = entry.Name,
                        Parent = ids[entry.Parent],
                        Type = entry.ObjectType,
                        Metadata = DirectoryEntry(entry.Id).ToArray(),
                        Payload = entry.ObjectType == 2 ? new MemberStream(this, entry.FirstSector, entry.Length).OpenRead() : null
                    });
                var header = new byte[512]; Read(0, header);
                return MsiCompoundWriter.WriteNew(destination, RootClsid, output, sectorSize, DirectoryEntry(0).ToArray(), header);
            }
            finally { foreach (var entry in output) entry.Payload?.Dispose(); }
        }
    }
}
