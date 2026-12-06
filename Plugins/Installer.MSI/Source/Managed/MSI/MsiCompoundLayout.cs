// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace Dumplings.WindowsInstaller.Partial
{
    internal sealed partial class MsiCompoundMember
    {
        internal sealed class LayoutEntry
        {
            internal uint Id, Parent, FirstSector;
            internal byte ObjectType;
            internal long Length;
            internal string Name;
            internal Guid Clsid;
        }

        internal static readonly Encoding DirectoryEncoding = new UnicodeEncoding(false, false, true);

        internal Guid RootClsid => new Guid(DirectoryEntry(0).Slice(80, 16));

        internal List<LayoutEntry> ReadDirectoryTree()
        {
            var result = new List<LayoutEntry>();
            var seen = new HashSet<uint> { 0 };
            var names = new Dictionary<uint, HashSet<string>>();
            var pending = new Stack<(uint Id, uint Parent)>();
            pending.Push((U32(DirectoryEntry(0), 76), 0));
            while (pending.TryPop(out var link))
            {
                if (link.Id == Free) continue;
                if (!seen.Add(link.Id)) throw Malformed("The CFB directory contains a cycle or a multiply linked entry.");
                var raw = DirectoryEntry(link.Id);
                byte type = raw[66];
                if (type != 1 && type != 2) throw Malformed("The CFB directory links to an invalid entry type.");
                int bytes = U16(raw, 64);
                if (bytes < 4 || bytes > 64 || (bytes & 1) != 0 || U16(raw, bytes - 2) != 0)
                    throw Malformed("A CFB directory name has an invalid length or terminator.");
                string name = DirectoryEncoding.GetString(raw.Slice(0, bytes - 2));
                if (!names.TryGetValue(link.Parent, out var siblings))
                    names.Add(link.Parent, siblings = new HashSet<string>(DirectoryNameEquality));
                if (name.Contains('\0') || !siblings.Add(name))
                    throw Malformed("A CFB storage contains an invalid or repeated name.");

                result.Add(new LayoutEntry
                {
                    Id = link.Id,
                    Parent = link.Parent,
                    Name = name,
                    ObjectType = type,
                    Clsid = type == 1 ? new Guid(raw.Slice(80, 16)) : Guid.Empty,
                    Length = type == 2 ? StreamLength(raw) : 0,
                    FirstSector = U32(raw, 116)
                });
                pending.Push((U32(raw, 68), link.Parent));
                pending.Push((U32(raw, 72), link.Parent));
                uint child = U32(raw, 76);
                if (type == 1) pending.Push((child, link.Id));
                else if (child != Free) throw Malformed("A CFB stream has a child directory entry.");
            }
            directory.CheckLastLink();
            result.Sort((a, b) => a.Id.CompareTo(b.Id));
            return result;
        }

        internal sealed class WriteLayout
        {
            internal readonly List<uint> Root = new List<uint>(), MiniFat = new List<uint>();
            internal readonly List<uint> Directory = new List<uint>();
            internal readonly Dictionary<LayoutEntry, WriteTarget> Targets = new Dictionary<LayoutEntry, WriteTarget>();
            internal readonly List<LayoutEntry> Added = new List<LayoutEntry>();
            internal readonly HashSet<LayoutEntry> Removed = new HashSet<LayoutEntry>();
            internal List<LayoutEntry> RootChildren;
            internal int DirectorySlots;
            internal long RootEntry;
        }

        internal sealed class WriteTarget
        {
            internal readonly List<uint> Chain = new List<uint>();
            internal long DirectoryOffset;
            internal uint DirectoryId;
            internal long Size;
        }

        // Unlike selective reads, writes must establish exclusive ownership of every live data
        // chain, including streams under nested storages.
        internal WriteLayout GetWriteLayout(List<LayoutEntry> entries, Dictionary<LayoutEntry, long> sizes)
        {
            if (length % sectorSize != 0) throw Malformed("The source is not sector aligned.");
            Span<byte> header = stackalloc byte[512];
            Read(0, header);
            var sectorsUsed = new bool[(int)sectorCount];
            var fatIds = new HashSet<uint>(fatLocations);
            foreach (uint sector in allocationSectors)
            {
                if (FatNext(sector) != (fatIds.Contains(sector) ? Fat : Difat))
                    throw Malformed("A CFB allocation sector has an invalid FAT marker.");
                sectorsUsed[sector] = true;
            }

            var directoryIds = new List<uint>();
            ClaimChain(U32(header, 48), v3 ? null : U32(header, 40), sectorsUsed, FatNext, directoryIds,
                MaxDirectoryEntries / (sectorSize / 128));
            int entryCount = directoryIds.Count * (sectorSize / 128);
            int live = 0;
            for (uint id = 1; id < entryCount; id++)
                if (DirectoryEntry(id)[66] != 0) live++;
            if (live != entries.Count) throw Malformed("The CFB directory contains an unlinked entry.");

            var layout = new WriteLayout { RootEntry = WriteSectorOffset(directoryIds[0]) };
            layout.Directory.AddRange(directoryIds);
            layout.DirectorySlots = entryCount;
            ClaimChain(U32(header, 60), U32(header, 64), sectorsUsed, FatNext, layout.MiniFat, MaxChain);
            ClaimChain(U32(DirectoryEntry(0), 116), SectorSlots(rootMiniLength, sectorSize),
                sectorsUsed, FatNext, layout.Root, MaxChain);
            if (rootMiniLength % MiniSize != 0) throw Malformed("The CFB root mini stream is not mini-sector aligned.");
            var miniUsed = new bool[(int)(rootMiniLength / MiniSize)];
            uint NextMini(uint id)
            {
                if (id / fatWidth >= layout.MiniFat.Count) throw Malformed("A mini sector is outside the CFB miniFAT.");
                return U32(Sector(layout.MiniFat[(int)(id / fatWidth)]), (int)(id % fatWidth) * 4);
            }

            foreach (var entry in entries)
            {
                if (entry.ObjectType != 2) continue;
                bool mini = entry.Length < MiniCutoff;
                int unit = mini ? MiniSize : sectorSize;
                WriteTarget target = null;
                if (sizes.TryGetValue(entry, out long size))
                {
                    int entriesPerSector = sectorSize / 128;
                    target = new WriteTarget
                    {
                        DirectoryOffset = WriteSectorOffset(directoryIds[(int)entry.Id / entriesPerSector]) +
                            (int)entry.Id % entriesPerSector * 128,
                        DirectoryId = entry.Id,
                        Size = size
                    };
                    layout.Targets.Add(entry, target);
                }
                ClaimChain(entry.FirstSector, SectorSlots(entry.Length, unit), mini ? miniUsed : sectorsUsed,
                    mini ? NextMini : FatNext, target?.Chain, int.MaxValue);
            }
            return layout;
        }

        private long WriteSectorOffset(uint id) => ((long)id + 1) * sectorSize;

        internal (long[] Offsets, int Unit) GetWriteLocations(WriteLayout layout, WriteTarget target)
        {
            bool mini = target.Size < MiniCutoff;
            return (target.Chain.ConvertAll(id => mini
                ? WriteSectorOffset(layout.Root[(int)((long)id * MiniSize / sectorSize)]) + (long)id * MiniSize % sectorSize
                : WriteSectorOffset(id)).ToArray(), mini ? MiniSize : sectorSize);
        }

        internal Action<Stream> PlanStreamResizes(WriteLayout layout, long maximumFileSize)
        {
            var fatChanges = new Dictionary<uint, uint>();
            var miniChanges = new Dictionary<uint, uint>();
            int oldMiniFatCount = layout.MiniFat.Count, oldRootCount = layout.Root.Count, oldDirectoryCount = layout.Directory.Count;
            long miniLength = rootMiniLength, outputSectorCount = sectorCount;
            // Preserve existing allocation-sector locations. New FAT/DIFAT sectors append
            // only after every usable entry in the current address space has been visited.
            var outputFat = new List<uint>(fatLocations);
            var outputDifat = new List<uint>();
            Span<byte> header = stackalloc byte[512];
            Read(0, header);
            uint difatId = U32(header, 68);
            for (uint i = 0; i < U32(header, 72); i++)
            {
                outputDifat.Add(difatId);
                difatId = U32(Sector(difatId), sectorSize - 4);
            }
            long fileCapacity = maximumFileSize / sectorSize - 1;
            uint regularCursor = 0, miniCursor = 0;
            if (miniLength / MiniSize > (long)oldMiniFatCount * fatWidth)
                throw Malformed("The CFB miniFAT does not cover the root mini stream.");

            void AppendAllocationSector(uint marker)
            {
                if (outputSectorCount >= fileCapacity) throw Limit("The resize exceeds the MSI file size limit.");
                uint id = (uint)outputSectorCount;
                if (id < (long)fatLocations.Length * fatWidth && FatNext(id) != Free)
                    throw Malformed("A FAT entry beyond the CFB file is not free.");
                if (marker == Fat) outputFat.Add(id);
                else outputDifat.Add(id);
                fatChanges.Add(id, marker);
                outputSectorCount++;
            }

            uint AllocateRegular()
            {
                while (regularCursor < fileCapacity)
                {
                    if (regularCursor == (long)outputFat.Count * fatWidth)
                    {
                        if (outputFat.Count == MaxChain) throw Limit("Too many CFB FAT sectors.");
                        AppendAllocationSector(Fat);
                        if (outputFat.Count > 109L + (long)outputDifat.Count * (fatWidth - 1))
                            AppendAllocationSector(Difat);
                    }
                    uint id = regularCursor++;
                    if (allocationSectors.Contains(id)) continue;
                    bool planned = fatChanges.TryGetValue(id, out uint changed);
                    uint next = planned ? changed :
                        id < (long)fatLocations.Length * fatWidth ? FatNext(id) : Free;
                    if (planned && (next == Fat || next == Difat)) continue;
                    if (id >= sectorCount && next != Free)
                        throw Malformed("A FAT entry beyond the CFB file is not free.");
                    if (next != Free) continue;
                    outputSectorCount = Math.Max(outputSectorCount, (long)id + 1);
                    return id;
                }
                throw Limit("The resize exceeds the MSI file size limit.");
            }

            uint AllocateMini()
            {
                while (true)
                {
                    uint id = miniCursor++;
                    int block = (int)(id / fatWidth);
                    uint next = miniChanges.TryGetValue(id, out uint changed) ? changed : block < oldMiniFatCount
                        ? U32(Sector(layout.MiniFat[block]), (int)(id % fatWidth) * 4) : Free;
                    if ((long)id * MiniSize >= rootMiniLength && next != Free)
                        throw Malformed("A miniFAT entry beyond the CFB root mini stream is not free.");
                    if (next != Free) continue;
                    miniLength = Math.Max(miniLength, ((long)id + 1) * MiniSize);
                    return id;
                }
            }

            foreach (var item in layout.Targets)
            {
                bool oldMini = item.Key.Length < MiniCutoff, newMini = item.Value.Size < MiniCutoff;
                if (oldMini != newMini)
                    ResizeChain(item.Value.Chain, 0, null, oldMini ? miniChanges : fatChanges);
                ResizeChain(item.Value.Chain, (int)SectorSlots(item.Value.Size, newMini ? MiniSize : sectorSize),
                    newMini ? AllocateMini : AllocateRegular, newMini ? miniChanges : fatChanges);
            }
            if (miniLength > rootMiniLength)
            {
                long miniFatCount = SectorSlots(miniLength / MiniSize, fatWidth);
                long rootCount = SectorSlots(miniLength, sectorSize);
                if (miniFatCount > MaxChain || rootCount > MaxChain)
                    throw Limit("The resize exceeds the CFB mini stream traversal limit.");
                ResizeChain(layout.MiniFat, Math.Max(oldMiniFatCount, (int)miniFatCount), AllocateRegular, fatChanges);
                ResizeChain(layout.Root, (int)rootCount, AllocateRegular, fatChanges);
            }
            int neededDirectory = (layout.DirectorySlots + sectorSize / 128 - 1) / (sectorSize / 128);
            ResizeChain(layout.Directory, neededDirectory, AllocateRegular, fatChanges);
            foreach (var target in layout.Targets.Values)
                target.DirectoryOffset = DirectoryWriteOffset(layout, target.DirectoryId);

            return output =>
            {
                if (outputSectorCount > sectorCount) output.SetLength((outputSectorCount + 1) * sectorSize);
                Span<byte> block = stackalloc byte[sectorSize];
                if (layout.Directory.Count > oldDirectoryCount)
                {
                    block.Clear();
                    for (int i = oldDirectoryCount; i < layout.Directory.Count; i++)
                        WriteAt(output, WriteSectorOffset(layout.Directory[i]), block);
                    if (!v3) WriteUInt32(output, 40, (uint)layout.Directory.Count);
                }
                if (outputFat.Count != fatLocations.Length)
                {
                    block.Fill(0xff);
                    for (int i = fatLocations.Length; i < outputFat.Count; i++)
                        WriteAt(output, WriteSectorOffset(outputFat[i]), block);
                    WriteUInt32(output, 44, (uint)outputFat.Count);
                    // The header owns the first 109 FAT locations. Each DIFAT sector
                    // owns fatWidth-1 more, followed by its next-sector pointer.
                    for (int i = 0; i < 109; i++)
                        WriteUInt32(output, 76 + i * 4, i < outputFat.Count ? outputFat[i] : Free);
                    for (int i = 0; i < outputDifat.Count; i++)
                    {
                        block.Fill(0xff);
                        for (int j = 0, first = 109 + i * (fatWidth - 1); j < fatWidth - 1 && first + j < outputFat.Count; j++)
                            BinaryPrimitives.WriteUInt32LittleEndian(block.Slice(j * 4), outputFat[first + j]);
                        BinaryPrimitives.WriteUInt32LittleEndian(block.Slice(sectorSize - 4), i + 1 < outputDifat.Count ? outputDifat[i + 1] : End);
                        WriteAt(output, WriteSectorOffset(outputDifat[i]), block);
                    }
                    WriteUInt32(output, 68, outputDifat.Count == 0 ? End : outputDifat[0]);
                    WriteUInt32(output, 72, (uint)outputDifat.Count);
                }
                if (layout.MiniFat.Count > oldMiniFatCount)
                {
                    block.Fill(0xff);
                    for (int i = oldMiniFatCount; i < layout.MiniFat.Count; i++)
                        WriteAt(output, WriteSectorOffset(layout.MiniFat[i]), block);
                    WriteUInt32(output, 60, layout.MiniFat[0]);
                    WriteUInt32(output, 64, (uint)layout.MiniFat.Count);
                }
                if (miniLength > rootMiniLength)
                {
                    block.Clear();
                    for (int i = oldRootCount; i < layout.Root.Count; i++)
                        WriteAt(output, WriteSectorOffset(layout.Root[i]), block);
                    WriteStreamEntry(output, layout.RootEntry, layout.Root[0], miniLength);
                }
                foreach (var change in fatChanges)
                    WriteUInt32(output, WriteSectorOffset(outputFat[(int)(change.Key / fatWidth)]) + change.Key % fatWidth * 4, change.Value);
                foreach (var change in miniChanges)
                    WriteUInt32(output, WriteSectorOffset(layout.MiniFat[(int)(change.Key / fatWidth)]) + change.Key % fatWidth * 4, change.Value);
                foreach (var item in layout.Targets)
                    if (!layout.Removed.Contains(item.Key) && item.Key.Length != item.Value.Size)
                        WriteStreamEntry(output, item.Value.DirectoryOffset,
                            item.Value.Chain.Count == 0 ? End : item.Value.Chain[0], item.Value.Size);
                WriteDirectoryEdits(output, layout);
            };
        }

        private static void ResizeChain(List<uint> chain, int count, Func<uint> allocate, Dictionary<uint, uint> links)
        {
            int before = chain.Count;
            if (count == before) return;
            for (int i = count; i < before; i++) links[chain[i]] = Free;
            if (count < before) chain.RemoveRange(count, before - count);
            while (chain.Count < count) chain.Add(allocate());
            for (int i = Math.Max(0, Math.Min(count, before) - 1); i < count; i++)
                links[chain[i]] = i + 1 < count ? chain[i + 1] : End;
        }

        private static void WriteStreamEntry(Stream output, long entry, uint first, long size)
        {
            Span<byte> bytes = stackalloc byte[12];
            BinaryPrimitives.WriteUInt32LittleEndian(bytes, first);
            BinaryPrimitives.WriteInt64LittleEndian(bytes.Slice(4), size);
            WriteAt(output, entry + 116, bytes);
        }

        private static void WriteUInt32(Stream output, long offset, uint value)
        {
            Span<byte> bytes = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32LittleEndian(bytes, value);
            WriteAt(output, offset, bytes);
        }

        private static void WriteAt(Stream output, long offset, ReadOnlySpan<byte> bytes)
        {
            output.Position = offset;
            output.Write(bytes);
        }

        private static void ClaimChain(uint id, long? expected, bool[] used, Func<uint, uint> next, List<uint> ids, int limit)
        {
            int count = 0;
            if (expected == 0 && id == Free) return; // Legacy writers also use FREESECT for empty streams.
            while (id != End)
            {
                if (count >= expected) throw Malformed("A CFB chain exceeds its declared length.");
                if (count >= limit) throw Limit("A CFB allocation chain exceeded the write traversal limit.");
                if (id >= used.Length || used[id])
                    throw Malformed("A CFB allocation chain is outside its range, cyclic or shared.");
                used[id] = true;
                ids?.Add(id);
                count++;
                id = next(id);
            }
            if (expected.HasValue && count != expected.Value)
                throw Malformed("A CFB chain is shorter than its declared length.");
        }
    }
}
