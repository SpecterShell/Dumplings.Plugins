// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace Dumplings.WindowsInstaller.Partial
{
    internal sealed class PartialReadException : Exception
    {
        internal string Reason { get; }
        internal PartialReadException(string reason, string message) : base(message) => Reason = reason;
    }

    // MS-CFB v3/v4. Work is limited to the root directory and chains needed by the caller.
    internal sealed partial class MsiCompoundMember
    {
        internal const uint End = 0xfffffffe, Free = 0xffffffff, Fat = 0xfffffffd, Difat = 0xfffffffc;
        private const int MiniSize = 64, MiniCutoff = 4096, MaxChain = 131072, MaxDirectoryEntries = 16384;
        private static readonly Guid DatabaseClsid = new Guid("000c1084-0000-0000-c000-000000000046");
        private readonly Stream source;
        private readonly long origin, length, budget;
        private readonly Dictionary<uint, byte[]> sectors = new Dictionary<uint, byte[]>();
        private readonly HashSet<uint> allocationSectors = new HashSet<uint>();
        private int sectorSize, fatWidth;
        private long sectorCount;
        private uint[] fatLocations;
        private byte[][] fatSectorCache;
        private bool[] fatSectorVerified;
        private bool v3;
        private Chain directory, miniFat, rootMini;
        private long rootMiniLength;
        internal long BytesRead { get; private set; }

        // Only the writer may borrow the complete source for preflight evidence.
        // Its outer file handle stays open through planning and publication.
        internal Stream WriterSource => origin == 0 && length == source.Length ? source :
            throw new InvalidOperationException("Writing requires a complete base MSI source.");

        internal MsiCompoundMember(Stream source, long origin, long length, long budget)
        {
            this.source = source;
            this.origin = origin;
            this.length = length;
            this.budget = budget;
        }

        internal static ushort U16(ReadOnlySpan<byte> bytes, int offset) => BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(offset, 2));
        internal static uint U32(ReadOnlySpan<byte> bytes, int offset) => BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(offset, 4));
        internal static PartialReadException Malformed(string message) => new PartialReadException("Malformed", message);
        internal static PartialReadException Limit(string message) => new PartialReadException("LimitExceeded", message);

        private void Read(long offset, Span<byte> destination)
        {
            if (offset < 0 || offset > length || destination.Length > length - offset)
                throw new PartialReadException("Truncated", "A CFB read extends beyond the MSI member.");
            if (destination.Length > budget - BytesRead) throw Limit("The MSI source read budget was exhausted.");
            long target = origin + offset;
            if (source.Position != target) source.Position = target;
            while (!destination.IsEmpty)
            {
                int count = source.Read(destination);
                if (count == 0) throw new PartialReadException("Truncated", "Unexpected end of the MSI member stream.");
                BytesRead += count;
                destination = destination.Slice(count);
            }
        }

        private void CheckSector(uint id)
        {
            if (id >= Difat) throw Malformed("A CFB chain contains a reserved sector marker.");
            if (id >= sectorCount) throw new PartialReadException("Truncated", "A CFB sector is outside the MSI member.");
        }

        private byte[] Sector(uint id)
        {
            CheckSector(id);
            if (!sectors.TryGetValue(id, out var bytes))
            {
                bytes = new byte[sectorSize];
                Read(((long)id + 1) * sectorSize, bytes);
                sectors.Add(id, bytes);
            }
            return bytes;
        }

        private void Reserve(uint id)
        {
            CheckSector(id);
            if (!allocationSectors.Add(id)) throw Malformed("The CFB DIFAT repeats an allocation sector.");
        }

        internal void Open(bool requireBaseDatabase = true)
        {
            Span<byte> header = stackalloc byte[512];
            Read(0, header);
            if (BinaryPrimitives.ReadUInt64LittleEndian(header) != 0xe11ab1a1e011cfd0UL)
                throw new PartialReadException("NotMsi", "The member is not a compound file.");
            int version = U16(header, 26), shift = U16(header, 30);
            v3 = version == 3;
            if ((version != 3 && version != 4) || shift != (v3 ? 9 : 12) ||
                U16(header, 28) != 0xfffe || U16(header, 32) != 6 || U32(header, 56) != MiniCutoff)
                throw Malformed("The CFB header has unsupported sector geometry.");
            sectorSize = 1 << shift;
            fatWidth = sectorSize / 4;
            sectorCount = length / sectorSize - 1;
            uint fatCount = U32(header, 44), difatCount = U32(header, 72);
            long requiredDifat = fatCount <= 109 ? 0 : (fatCount - 109L + fatWidth - 2) / (fatWidth - 1);
            if (fatCount == 0 || sectorCount < 2 || fatCount > sectorCount || difatCount > sectorCount ||
                (long)fatCount * fatWidth < sectorCount || difatCount != requiredDifat)
                throw Malformed("The CFB FAT/DIFAT counts do not cover the member geometry.");
            if (fatCount > MaxChain) throw Limit("Too many CFB FAT sectors.");
            fatLocations = new uint[(int)fatCount];
            fatSectorCache = new byte[(int)fatCount][];
            fatSectorVerified = new bool[(int)fatCount];
            int found = 0;
            for (; found < Math.Min(109, fatLocations.Length); found++)
            {
                uint id = U32(header, 76 + 4 * found);
                Reserve(id);
                fatLocations[found] = id;
            }
            uint difat = U32(header, 68);
            for (uint i = 0; i < difatCount; i++)
            {
                Reserve(difat);
                byte[] block = Sector(difat);
                for (int j = 0; j < fatWidth - 1 && found < fatLocations.Length; j++, found++)
                {
                    uint id = U32(block, j * 4);
                    Reserve(id);
                    fatLocations[found] = id;
                }
                difat = U32(block, sectorSize - 4);
            }
            if (difatCount != 0 && difat != End) throw Malformed("The CFB DIFAT does not terminate at its declared size.");
            uint directoryCount = U32(header, 40);
            if ((v3 && directoryCount != 0) || (!v3 && (directoryCount == 0 || directoryCount > sectorCount)))
                throw Malformed("Invalid CFB directory sector count.");
            directory = new Chain(U32(header, 48), v3 ? sectorCount : directoryCount, FatNext, CheckDataSector);
            var root = DirectoryEntry(0);
            if (root[66] != 5) throw Malformed("The first CFB directory entry is not root storage.");
            if (requireBaseDatabase && new Guid(root.Slice(80, 16)) != DatabaseClsid)
                throw new PartialReadException("NotMsi", "The CFB root is not a base Windows Installer database.");
            uint miniCount = U32(header, 64);
            if (miniCount > sectorCount) throw Malformed("Invalid CFB miniFAT sector count.");
            miniFat = new Chain(U32(header, 60), miniCount, FatNext, CheckDataSector);
            rootMiniLength = StreamLength(root);
            rootMini = new Chain(U32(root, 116), SectorSlots(rootMiniLength, sectorSize), FatNext, CheckDataSector);
        }

        private void CheckDataSector(uint id)
        {
            CheckSector(id);
            if (allocationSectors.Contains(id)) throw Malformed("A CFB data chain references an allocation sector.");
        }

        private uint FatNext(uint id)
        {
            int block = (int)(id / fatWidth);
            byte[] fatSector = fatSectorCache[block];
            if (fatSector == null)
            {
                uint fat = fatLocations[block];
                if (!fatSectorVerified[block])
                {
                    int metaBlock = (int)(fat / fatWidth);
                    byte[] metaSector = fatSectorCache[metaBlock] ?? Sector(fatLocations[metaBlock]);
                    if (U32(metaSector, (int)(fat % fatWidth) * 4) != Fat)
                        throw Malformed("A referenced CFB FAT sector is not marked as FAT.");
                    fatSectorVerified[block] = true;
                }
                fatSector = Sector(fat);
                fatSectorCache[block] = fatSector;
            }
            return U32(fatSector, (int)(id % fatWidth) * 4);
        }

        private uint MiniNext(uint id) => U32(Sector(miniFat.At(id / fatWidth)), (int)(id % fatWidth) * 4);

        private void CheckMiniSector(uint id)
        {
            if (id >= (ulong)rootMiniLength / MiniSize)
                throw Malformed("A CFB mini sector is outside the root mini stream.");
        }

        private long StreamLength(ReadOnlySpan<byte> entry)
        {
            ulong size = v3 ? U32(entry, 120) : BinaryPrimitives.ReadUInt64LittleEndian(entry.Slice(120, 8));
            if (size > (ulong)length) throw new PartialReadException("Truncated", "A CFB stream exceeds the MSI member length.");
            return (long)size;
        }

        private ReadOnlySpan<byte> DirectoryEntry(uint id)
        {
            if (id >= MaxDirectoryEntries) throw Limit("The CFB directory exceeds the entry limit.");
            int entriesPerSector = sectorSize / 128;
            return Sector(directory.At(id / entriesPerSector)).AsSpan((int)(id % entriesPerSector) * 128, 128);
        }

        internal Dictionary<string, MemberStream> FindStreams(string[] names)
        {
            var wanted = new HashSet<string>(names, StringComparer.Ordinal);
            var found = new Dictionary<string, MemberStream>(StringComparer.Ordinal);
            VisitRootStreams(wanted.Contains, (name, start, size) =>
            {
                if (!found.TryAdd(name, new MemberStream(this, start, size)))
                    throw Malformed("The root CFB directory repeats a required MSI stream name.");
            });
            return found;
        }

        internal void VisitRootStreams(Func<string, bool> include, Action<string, uint, long> visit)
        {
            var seen = new HashSet<uint>();
            var pending = new Stack<uint>();
            pending.Push(U32(DirectoryEntry(0), 76));
            while (pending.Count != 0)
            {
                uint id = pending.Pop();
                if (id == Free) continue;
                if (id == 0 || !seen.Add(id)) throw Malformed("The root CFB directory contains a cycle or duplicate entry.");
                var entry = DirectoryEntry(id);
                if (entry[66] != 1 && entry[66] != 2) throw Malformed("The root CFB directory links to an invalid entry type.");
                pending.Push(U32(entry, 68));
                pending.Push(U32(entry, 72));
                if (entry[66] != 2) continue; // Do not follow child links into nested storages.
                int nameBytes = U16(entry, 64);
                if (nameBytes < 2 || nameBytes > 64 || (nameBytes & 1) != 0 || U16(entry, nameBytes - 2) != 0)
                    throw Malformed("A root CFB stream name has an invalid length or terminator.");
                string name = Encoding.Unicode.GetString(entry.Slice(0, nameBytes - 2));
                if (include(name)) visit(name, U32(entry, 116), StreamLength(entry));
            }
            directory.CheckLastLink();
        }

        private static long SectorSlots(long length, int unit) => length / unit + (length % unit == 0 ? 0 : 1);

        private sealed class Chain
        {
            private readonly List<uint> ids = new List<uint>();
            private readonly HashSet<uint> seen = new HashSet<uint>();
            private readonly uint first;
            private readonly long limit;
            private readonly Func<uint, uint> next;
            private readonly Action<uint> check;

            internal Chain(uint first, long limit, Func<uint, uint> next, Action<uint> check)
            {
                this.first = first;
                this.limit = limit;
                this.next = next;
                this.check = check;
            }

            internal uint At(long index, long traversalLimit = MaxChain)
            {
                if (index >= limit) throw Malformed("A CFB sector chain is shorter than the required range.");
                if (index >= traversalLimit) throw Limit("A CFB chain exceeded the traversal limit.");
                while (ids.Count <= index)
                {
                    uint id = ids.Count == 0 ? first : next(ids[ids.Count - 1]);
                    if (id == End || !seen.Add(id)) throw Malformed("A CFB sector chain terminates early or contains a cycle.");
                    check(id);
                    ids.Add(id);
                }
                return ids[(int)index];
            }

            internal void CheckLastLink()
            {
                // Some writers allocate more sectors than the logical stream needs. Check only the
                // next link, not any unrelated tail, before treating the requested bytes as evidence.
                if (ids.Count == 0) return;
                uint after = next(ids[ids.Count - 1]);
                if (after == End) return;
                if (seen.Contains(after)) throw Malformed("A CFB sector chain contains a cycle.");
                check(after);
            }
        }

        internal sealed class MemberStream
        {
            private readonly MsiCompoundMember owner;
            private readonly Chain chain;
            private readonly int unit;
            internal long Length { get; }

            internal MemberStream(MsiCompoundMember owner, uint first, long length)
            {
                this.owner = owner;
                Length = length;
                unit = length < MiniCutoff ? MiniSize : owner.sectorSize;
                chain = unit == MiniSize
                    ? new Chain(first, SectorSlots(length, unit), owner.MiniNext, owner.CheckMiniSector)
                    : new Chain(first, SectorSlots(length, unit), owner.FatNext, owner.CheckDataSector);
            }

            internal byte[] ReadAll(int maximum)
            {
                if (Length > maximum) throw Limit("A requested MSI metadata stream exceeds the size limit.");
                if (Length == 0) { CheckLastLink(); return Array.Empty<byte>(); }
                var bytes = new byte[(int)Length];
                Read(0, bytes, cacheRegularData: false);
                CheckLastLink();
                return bytes;
            }

            internal void ReadAllInto(Span<byte> destination)
            {
                if (destination.Length != Length) throw new ArgumentException("Destination length must match stream length.", nameof(destination));
                if (Length > 0) Read(0, destination, cacheRegularData: false);
                CheckLastLink();
            }

            internal void CheckLastLink()
            {
                chain.CheckLastLink();
                if (unit == MiniSize && Length != 0)
                {
                    owner.miniFat.CheckLastLink();
                    owner.rootMini.CheckLastLink();
                }
            }

            internal void CopyTo(Stream destination)
            {
                if (Length == 0) return;
                const int blockSize = 64 * 1024;
                byte[] buffer = ArrayPool<byte>.Shared.Rent((int)Math.Min(Length, blockSize));
                try
                {
                    for (long offset = 0; offset < Length;)
                    {
                        int count = (int)Math.Min(Length - offset, blockSize);
                        Read(offset, buffer.AsSpan(0, count), cacheRegularData: false);
                        destination.Write(buffer.AsSpan(0, count));
                        offset += count;
                    }
                    CheckLastLink();
                }
                finally { ArrayPool<byte>.Shared.Return(buffer); }
            }

            internal void Read(long offset, Span<byte> destination) => Read(offset, destination, cacheRegularData: true);

            // Writer-owned adapters borrow the existing compound source. Sequential
            // payload reads bypass the metadata sector cache and validate the tail.
            internal Stream OpenRead() => new BorrowedReadStream(this);

            private sealed class BorrowedReadStream : Stream
            {
                private readonly MemberStream member;
                private long position;
                internal BorrowedReadStream(MemberStream member) { this.member = member; }
                public override bool CanRead => true;
                public override bool CanSeek => true;
                public override bool CanWrite => false;
                public override long Length => member.Length;
                public override long Position { get => position; set => Seek(value, SeekOrigin.Begin); }
                public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));
                public override int Read(Span<byte> buffer)
                {
                    int count = (int)Math.Min(buffer.Length, Length - position);
                    member.Read(position, buffer.Slice(0, count), cacheRegularData: false);
                    position += count;
                    if (position == Length) member.CheckLastLink();
                    return count;
                }
                public override long Seek(long offset, SeekOrigin origin)
                {
                    long next = checked((origin == SeekOrigin.Begin ? 0 : origin == SeekOrigin.Current ? position :
                        origin == SeekOrigin.End ? Length : throw new ArgumentOutOfRangeException(nameof(origin))) + offset);
                    if (next < 0 || next > Length) throw new IOException("The requested position is outside the borrowed MSI stream.");
                    return position = next;
                }
                public override void Flush() { }
                public override void SetLength(long value) => throw new NotSupportedException();
                public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
            }

            private void Read(long offset, Span<byte> destination, bool cacheRegularData)
            {
                if (offset < 0 || offset > Length || destination.Length > Length - offset)
                    throw Malformed("An MSI metadata read is outside its CFB stream.");
                // Export and single-pass table reads visit each regular sector once; coalesce
                // contiguous sector runs into single I/O operations while preserving exact BytesRead.
                bool direct = !cacheRegularData && unit != MiniSize;
                long traversalLimit = direct ? SectorSlots(Length, unit) : MaxChain;
                while (!destination.IsEmpty)
                {
                    long chainIndex = offset / unit;
                    uint id = chain.At(chainIndex, traversalLimit);
                    int inside = (int)(offset % unit);
                    int count = Math.Min(unit - inside, destination.Length);
                    if (direct)
                    {
                        int runBytes = count;
                        uint expectedNext = id + 1;
                        long nextIndex = chainIndex + 1;
                        while (runBytes < destination.Length)
                        {
                            uint nextId = chain.At(nextIndex, traversalLimit);
                            if (nextId != expectedNext) break;
                            int add = Math.Min(unit, destination.Length - runBytes);
                            runBytes += add;
                            expectedNext++;
                            nextIndex++;
                        }
                        owner.Read(((long)id + 1) * unit + inside, destination.Slice(0, runBytes));
                        destination = destination.Slice(runBytes);
                        offset += runBytes;
                        continue;
                    }
                    if (unit == MiniSize)
                    {
                        long miniOffset = (long)id * MiniSize;
                        id = owner.rootMini.At(miniOffset / owner.sectorSize);
                        inside += (int)(miniOffset % owner.sectorSize);
                    }
                    owner.Sector(id).AsSpan(inside, count).CopyTo(destination);
                    destination = destination.Slice(count);
                    offset += count;
                }
            }
        }
    }
}
