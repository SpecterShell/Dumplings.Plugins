// SPDX-License-Identifier: LGPL-2.1-or-later
#nullable disable

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace SharpCompress.Compressors.PPMd.I1;

/// <summary>
/// Allocate a single large byte array and hand out 32-bit offsets into it for PPMd contexts,
/// states, and text history. Uses direct unaligned loads/stores on uint addresses to avoid
/// fat struct copies and GC write barriers on the hot decode path.
/// </summary>
internal sealed class Allocator
{
    private const uint UNIT_SIZE = 12;
    private const uint LOCAL_OFFSET = 4; // reserve the first four bytes for null address 0
    private const uint NODE_OFFSET = LOCAL_OFFSET + UNIT_SIZE;
    private const uint N1 = 4;
    private const uint N2 = 4;
    private const uint N3 = 4;
    private const uint N4 = (128 + 3 - (1 * N1) - (2 * N2) - (3 * N3)) / 4;
    private const uint INDEX_COUNT = N1 + N2 + N3 + N4;
    private const uint HEAP_OFFSET = NODE_OFFSET + (INDEX_COUNT * UNIT_SIZE);

    private static readonly byte[] INDEX_TO_UNITS;
    private static readonly byte[] UNITS_TO_INDEX;

    public uint _allocatorSize;
    public uint _glueCount;
    public uint _baseUnit;
    public uint _lowUnit;
    public uint _highUnit;
    public uint _text;
    public uint _heap;

    public byte[] _memory;
    private readonly bool _gentee;

    static Allocator()
    {
        uint index;
        uint unitCount;

        INDEX_TO_UNITS = new byte[INDEX_COUNT];

        for (index = 0, unitCount = 1; index < N1; index++, unitCount += 1)
        {
            INDEX_TO_UNITS[index] = (byte)unitCount;
        }

        for (unitCount++; index < N1 + N2; index++, unitCount += 2)
        {
            INDEX_TO_UNITS[index] = (byte)unitCount;
        }

        for (unitCount++; index < N1 + N2 + N3; index++, unitCount += 3)
        {
            INDEX_TO_UNITS[index] = (byte)unitCount;
        }

        for (unitCount++; index < N1 + N2 + N3 + N4; index++, unitCount += 4)
        {
            INDEX_TO_UNITS[index] = (byte)unitCount;
        }

        UNITS_TO_INDEX = new byte[128];

        for (unitCount = index = 0; unitCount < 128; unitCount++)
        {
            index += (uint)((INDEX_TO_UNITS[index] < unitCount + 1) ? 1 : 0);
            UNITS_TO_INDEX[unitCount] = (byte)index;
        }
    }

    public Allocator(bool gentee = false)
    {
        _gentee = gentee;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint NodeAddr(uint index) => NODE_OFFSET + (index * UNIT_SIZE);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint GetStamp(ref byte mem, uint addr) =>
        Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)addr));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void SetStamp(ref byte mem, uint addr, uint value) =>
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)addr), value);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint GetNext(ref byte mem, uint addr) =>
        Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)(addr + 4)));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void SetNext(ref byte mem, uint addr, uint value) =>
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)(addr + 4)), value);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint GetUnitCount(ref byte mem, uint addr) =>
        Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)(addr + 8)));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void SetUnitCount(ref byte mem, uint addr, uint value) =>
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)(addr + 8)), value);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void InsertNode(ref byte mem, uint head, uint node, uint unitCount)
    {
        SetNext(ref mem, node, GetNext(ref mem, head));
        SetNext(ref mem, head, node);
        SetStamp(ref mem, node, uint.MaxValue);
        SetUnitCount(ref mem, node, unitCount);
        SetStamp(ref mem, head, GetStamp(ref mem, head) + 1);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint RemoveNode(ref byte mem, uint head)
    {
        var next = GetNext(ref mem, head);
        SetNext(ref mem, head, GetNext(ref mem, next));
        SetStamp(ref mem, head, GetStamp(ref mem, head) - 1);
        return next;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public uint GetNode1Stamp()
    {
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        return GetStamp(ref mem, NODE_OFFSET + UNIT_SIZE);
    }

    public void Initialize()
    {
        Array.Clear(_memory, (int)NODE_OFFSET, (int)(INDEX_COUNT * UNIT_SIZE));

        _text = _heap;

        var difference = UNIT_SIZE * (_allocatorSize / 8 / UNIT_SIZE * 7);

        _highUnit = _heap + _allocatorSize;
        _lowUnit = _highUnit - difference;
        _baseUnit = _highUnit - difference;

        _glueCount = 0;
    }

    public void Start(int allocatorSize)
    {
        var size = (uint)allocatorSize;
        if (_allocatorSize != size)
        {
            Stop();
            // Add 16 zero-padded guard bytes at the tail so GlueFreeBlocks's adjacent-stamp
            // probe at _highUnit never reads past the array end.
            _memory = new byte[HEAP_OFFSET + size + 16];
            _heap = HEAP_OFFSET;
            _allocatorSize = size;
        }
    }

    public void Stop()
    {
        if (_allocatorSize != 0)
        {
            _allocatorSize = 0;
            _memory = null;
            _heap = 0;
        }
    }

    public uint GetMemoryUsed()
    {
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        var memoryUsed = _allocatorSize - (_highUnit - _lowUnit) - (_baseUnit - _text);
        for (uint index = 0; index < INDEX_COUNT; index++)
        {
            memoryUsed -= UNIT_SIZE * INDEX_TO_UNITS[index] * GetStamp(ref mem, NodeAddr(index));
        }
        return memoryUsed;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public uint AllocateUnits(uint unitCount)
    {
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        uint index = UNITS_TO_INDEX[unitCount - 1];
        uint head = NodeAddr(index);
        if (GetNext(ref mem, head) != 0)
        {
            return RemoveNode(ref mem, head);
        }

        var allocatedBlock = _lowUnit;
        _lowUnit += INDEX_TO_UNITS[index] * UNIT_SIZE;
        if (_lowUnit <= _highUnit)
        {
            return allocatedBlock;
        }

        _lowUnit -= INDEX_TO_UNITS[index] * UNIT_SIZE;
        return AllocateUnitsRare(index);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public uint AllocateContext()
    {
        if (_highUnit != _lowUnit)
        {
            return _highUnit -= UNIT_SIZE;
        }
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        if (GetNext(ref mem, NODE_OFFSET) != 0)
        {
            return RemoveNode(ref mem, NODE_OFFSET);
        }
        return AllocateUnitsRare(0);
    }

    public uint ExpandUnits(uint oldPointer, uint oldUnitCount)
    {
        uint oldIndex = UNITS_TO_INDEX[oldUnitCount - 1];
        uint newIndex = UNITS_TO_INDEX[oldUnitCount];

        if (oldIndex == newIndex)
        {
            return oldPointer;
        }

        var pointer = AllocateUnits(oldUnitCount + 1);

        if (pointer != 0)
        {
            ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
            CopyUnits(ref mem, pointer, oldPointer, oldUnitCount);
            InsertNode(ref mem, NodeAddr(oldIndex), oldPointer, oldUnitCount);
        }

        return pointer;
    }

    public uint ShrinkUnits(uint oldPointer, uint oldUnitCount, uint newUnitCount)
    {
        uint oldIndex = UNITS_TO_INDEX[oldUnitCount - 1];
        uint newIndex = UNITS_TO_INDEX[newUnitCount - 1];

        if (oldIndex == newIndex)
        {
            return oldPointer;
        }

        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        uint newHead = NodeAddr(newIndex);
        if (GetNext(ref mem, newHead) != 0)
        {
            var pointer = RemoveNode(ref mem, newHead);
            CopyUnits(ref mem, pointer, oldPointer, newUnitCount);
            InsertNode(ref mem, NodeAddr(oldIndex), oldPointer, INDEX_TO_UNITS[oldIndex]);
            return pointer;
        }
        SplitBlock(ref mem, oldPointer, oldIndex, newIndex);
        return oldPointer;
    }

    public void FreeUnits(uint pointer, uint unitCount)
    {
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        uint index = UNITS_TO_INDEX[unitCount - 1];
        InsertNode(ref mem, NodeAddr(index), pointer, INDEX_TO_UNITS[index]);
    }

    public void SpecialFreeUnits(uint pointer)
    {
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        if (pointer != _baseUnit)
        {
            InsertNode(ref mem, NODE_OFFSET, pointer, 1);
        }
        else
        {
            SetStamp(ref mem, pointer, uint.MaxValue);
            _baseUnit += UNIT_SIZE;
        }
    }

    public uint MoveUnitsUp(uint oldPointer, uint unitCount)
    {
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        uint index = UNITS_TO_INDEX[unitCount - 1];
        uint head = NodeAddr(index);

        if (oldPointer > _baseUnit + (16 * 1024) || oldPointer > GetNext(ref mem, head))
        {
            return oldPointer;
        }

        var pointer = RemoveNode(ref mem, head);
        CopyUnits(ref mem, pointer, oldPointer, unitCount);
        unitCount = INDEX_TO_UNITS[index];

        if (oldPointer != _baseUnit)
        {
            InsertNode(ref mem, head, oldPointer, unitCount);
        }
        else
        {
            _baseUnit += unitCount * UNIT_SIZE;
        }

        return pointer;
    }

    public void ExpandText()
    {
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        Span<uint> counts = stackalloc uint[(int)INDEX_COUNT];
        counts.Clear();

        uint memoryNode;
        while (GetStamp(ref mem, memoryNode = _baseUnit) == uint.MaxValue)
        {
            uint uc = GetUnitCount(ref mem, memoryNode);
            _baseUnit = memoryNode + (uc * UNIT_SIZE);
            counts[UNITS_TO_INDEX[uc - 1]]++;
            SetStamp(ref mem, memoryNode, 0);
        }

        for (uint index = 0; index < INDEX_COUNT; index++)
        {
            if (counts[(int)index] == 0)
            {
                continue;
            }
            uint head = NodeAddr(index);
            for (memoryNode = head; counts[(int)index] != 0; memoryNode = GetNext(ref mem, memoryNode))
            {
                uint next;
                while (GetStamp(ref mem, next = GetNext(ref mem, memoryNode)) == 0)
                {
                    SetNext(ref mem, memoryNode, GetNext(ref mem, next));
                    SetStamp(ref mem, head, GetStamp(ref mem, head) - 1);
                    if (--counts[(int)index] == 0)
                    {
                        break;
                    }
                }
            }
        }
    }

    private uint AllocateUnitsRare(uint index)
    {
        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_memory);
        uint head = NodeAddr(index);
        if (_glueCount == 0)
        {
            GlueFreeBlocks(ref mem);
            if (GetNext(ref mem, head) != 0)
            {
                return RemoveNode(ref mem, head);
            }
        }

        var oldIndex = index;
        do
        {
            if (++oldIndex == INDEX_COUNT)
            {
                _glueCount--;
                oldIndex = INDEX_TO_UNITS[index] * UNIT_SIZE;
                return (_baseUnit - _text > oldIndex) ? (_baseUnit -= oldIndex) : 0;
            }
        } while (GetNext(ref mem, NodeAddr(oldIndex)) == 0);

        var allocatedBlock = RemoveNode(ref mem, NodeAddr(oldIndex));
        SplitBlock(ref mem, allocatedBlock, oldIndex, index);
        return allocatedBlock;
    }

    private static void SplitBlock(ref byte mem, uint pointer, uint oldIndex, uint newIndex)
    {
        var unitCountDifference = (uint)(INDEX_TO_UNITS[oldIndex] - INDEX_TO_UNITS[newIndex]);
        var newPointer = pointer + (INDEX_TO_UNITS[newIndex] * UNIT_SIZE);

        uint index = UNITS_TO_INDEX[unitCountDifference - 1];
        if (INDEX_TO_UNITS[index] != unitCountDifference)
        {
            uint unitCount = INDEX_TO_UNITS[--index];
            InsertNode(ref mem, NodeAddr(index), newPointer, unitCount);
            newPointer += unitCount * UNIT_SIZE;
            unitCountDifference -= unitCount;
        }

        InsertNode(ref mem, NodeAddr(UNITS_TO_INDEX[unitCountDifference - 1]), newPointer, unitCountDifference);
    }

    private void GlueFreeBlocks(ref byte mem)
    {
        const uint head = LOCAL_OFFSET;
        SetStamp(ref mem, head, 0);
        SetNext(ref mem, head, 0);
        SetUnitCount(ref mem, head, 0);

        if (_lowUnit != _highUnit)
        {
            Unsafe.Add(ref mem, (nuint)_lowUnit) = 0;
        }

        uint node1 = head;
        for (uint index = 0; index < INDEX_COUNT; index++)
        {
            uint bucket = NodeAddr(index);
            while (GetNext(ref mem, bucket) != 0)
            {
                uint node0 = RemoveNode(ref mem, bucket);
                uint uc = GetUnitCount(ref mem, node0);
                if (uc != 0)
                {
                    uint node2;
                    while (GetStamp(ref mem, node2 = node0 + (uc * UNIT_SIZE)) == uint.MaxValue)
                    {
                        uc += GetUnitCount(ref mem, node2);
                        SetUnitCount(ref mem, node0, uc);
                        SetUnitCount(ref mem, node2, 0);
                    }
                    SetNext(ref mem, node0, GetNext(ref mem, node1));
                    SetNext(ref mem, node1, node0);
                    node1 = node0;
                }
            }
        }

        while (GetNext(ref mem, head) != 0)
        {
            uint node0 = RemoveNode(ref mem, head);
            var unitCount = GetUnitCount(ref mem, node0);
            if (unitCount != 0)
            {
                for (; unitCount > 128; unitCount -= 128, node0 += 128 * UNIT_SIZE)
                {
                    InsertNode(ref mem, NodeAddr(INDEX_COUNT - 1), node0, 128);
                }

                uint index = UNITS_TO_INDEX[unitCount - 1];
                if (INDEX_TO_UNITS[index] != unitCount)
                {
                    var unitCountDifference = unitCount - INDEX_TO_UNITS[--index];
                    InsertNode(
                        ref mem,
                        NodeAddr(unitCountDifference - 1),
                        node0 + ((unitCount - unitCountDifference) * UNIT_SIZE),
                        unitCountDifference
                    );
                }

                InsertNode(ref mem, NodeAddr(index), node0, INDEX_TO_UNITS[index]);
            }
        }

        _glueCount = _gentee ? 255u : 1u << 13;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void CopyUnits(ref byte mem, uint target, uint source, uint unitCount) =>
        Unsafe.CopyBlockUnaligned(
            ref Unsafe.Add(ref mem, (nuint)target),
            ref Unsafe.Add(ref mem, (nuint)source),
            unitCount * UNIT_SIZE
        );
}
