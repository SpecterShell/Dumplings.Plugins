// SPDX-License-Identifier: Apache-2.0
// CFB directory records are 128 bytes. Names occupy 64 UTF-16LE bytes, followed
// by name length/type/color, sibling IDs, child ID, CLSID/state/times, start/size.
// A changed root sibling tree is rebuilt by CFB name order. Nested trees retain
// their existing directory IDs, child links and metadata.
using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;

namespace Dumplings.WindowsInstaller.Partial
{
    internal sealed partial class MsiCompoundMember
    {
        internal static readonly IEqualityComparer<string> DirectoryNameEquality = new CfbNameEquality();

        private sealed class CfbNameEquality : IEqualityComparer<string>
        {
            public bool Equals(string left, string right) => left == right || left != null && right != null && CompareDirectoryNames(left, right) == 0;
            public int GetHashCode(string name)
            {
                var hash = new HashCode();
                hash.Add(name.Length);
                foreach (char value in name) hash.Add(MsiCfbCaseMapping.Uppercase(value));
                return hash.ToHashCode();
            }
        }

        internal static void ValidateDirectoryName(string name)
        {
            if (string.IsNullOrEmpty(name) || name.Length > 31 || name.IndexOfAny(new[] { '\0', '/', '\\', ':', '!' }) >= 0)
                throw new ArgumentException("A CFB name must contain 1 to 31 UTF-16 units without NUL, slash, backslash, colon or exclamation mark.", nameof(name));
            try { DirectoryEncoding.GetByteCount(name); }
            catch (System.Text.EncoderFallbackException error) { throw new ArgumentException("A CFB name must be valid UTF-16.", nameof(name), error); }
        }

        // Use the Windows CFB mapping, not the host's newer Unicode tables.
        // Compare length first, then UTF-16 units without combining surrogates.
        internal static int CompareDirectoryNames(string left, string right)
        {
            int order = left.Length.CompareTo(right.Length);
            if (order != 0) return order;
            for (int i = 0; i < left.Length; i++)
            {
                order = MsiCfbCaseMapping.Uppercase(left[i]).CompareTo(MsiCfbCaseMapping.Uppercase(right[i]));
                if (order != 0) return order;
            }
            return 0;
        }

        internal void PlanDirectoryEdits(WriteLayout layout, List<LayoutEntry> existing,
            Dictionary<LayoutEntry, long> sizes, List<LayoutEntry> added, HashSet<LayoutEntry> removed)
        {
            if (added.Count == 0 && removed.Count == 0) return;
            layout.Removed.UnionWith(removed);
            var free = new Queue<uint>();
            for (uint id = 1; id < layout.DirectorySlots; id++)
                if (DirectoryEntry(id)[66] == 0) free.Enqueue(id);
            // Reuse unallocated records, not records deleted in this transaction.
            // Keeping those IDs distinct makes clearing and publication unambiguous.
            foreach (var entry in added)
            {
                uint id = free.Count != 0 ? free.Dequeue() : (uint)layout.DirectorySlots++;
                if (id >= MaxDirectoryEntries) throw Limit("The CFB directory exceeds the entry limit.");
                entry.Id = id;
                layout.Added.Add(entry);
                layout.Targets.Add(entry, new WriteTarget { DirectoryId = id, Size = sizes[entry] });
            }
            layout.RootChildren = existing.FindAll(entry => entry.Parent == 0 && !removed.Contains(entry));
            layout.RootChildren.AddRange(added);
            layout.RootChildren.Sort((left, right) => CompareDirectoryNames(left.Name, right.Name));
            for (int i = 1; i < layout.RootChildren.Count; i++)
                if (CompareDirectoryNames(layout.RootChildren[i - 1].Name, layout.RootChildren[i].Name) == 0)
                    throw Malformed("The root CFB directory contains duplicate names under its sorting rules.");
        }

        private long DirectoryWriteOffset(WriteLayout layout, uint id) =>
            WriteSectorOffset(layout.Directory[(int)id / (sectorSize / 128)]) + id % (sectorSize / 128) * 128L;

        private void WriteDirectoryEdits(Stream output, WriteLayout layout)
        {
            if (layout.RootChildren == null) return;
            Span<byte> record = stackalloc byte[128];
            foreach (var entry in layout.Removed)
            {
                record.Clear();
                WriteAt(output, DirectoryWriteOffset(layout, entry.Id), record);
            }
            foreach (var entry in layout.Added)
            {
                record.Clear();
                DirectoryEncoding.GetBytes(entry.Name, record.Slice(0, 64));
                BinaryPrimitives.WriteUInt16LittleEndian(record.Slice(64), (ushort)((entry.Name.Length + 1) * 2));
                record[66] = 2;
                BinaryPrimitives.WriteUInt32LittleEndian(record.Slice(68), Free);
                BinaryPrimitives.WriteUInt32LittleEndian(record.Slice(72), Free);
                BinaryPrimitives.WriteUInt32LittleEndian(record.Slice(76), Free);
                var target = layout.Targets[entry];
                BinaryPrimitives.WriteUInt32LittleEndian(record.Slice(116), target.Chain.Count == 0 ? End : target.Chain[0]);
                BinaryPrimitives.WriteInt64LittleEndian(record.Slice(120), target.Size);
                WriteAt(output, DirectoryWriteOffset(layout, entry.Id), record);
            }

            // A median-split tree has at most two leaf depths. Coloring the
            // incomplete bottom level red equalizes black height without red parents.
            uint root = BuildSiblingTree(layout.RootChildren, (id, color, left, right) =>
            {
                Span<byte> links = stackalloc byte[9];
                links[0] = color;
                BinaryPrimitives.WriteUInt32LittleEndian(links.Slice(1), left);
                BinaryPrimitives.WriteUInt32LittleEndian(links.Slice(5), right);
                WriteAt(output, DirectoryWriteOffset(layout, id) + 67, links);
            });
            WriteUInt32(output, layout.RootEntry + 76, root);
        }

        internal static uint BuildSiblingTree(List<LayoutEntry> entries, Action<uint, byte, uint, uint> write)
        {
            int redLevel = 0;
            for (int size = entries.Count + 1; size > 1; size >>= 1) redLevel++;
            uint Build(int first, int count, int depth)
            {
                if (count == 0) return Free;
                int middle = first + count / 2;
                var entry = entries[middle];
                uint left = Build(first, middle - first, depth + 1);
                uint right = Build(middle + 1, first + count - middle - 1, depth + 1);
                write(entry.Id, depth == redLevel ? (byte)0 : (byte)1, left, right);
                return entry.Id;
            }
            return Build(0, entries.Count, 0);
        }
    }
}
