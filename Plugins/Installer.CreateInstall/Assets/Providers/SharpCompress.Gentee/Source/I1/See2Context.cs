// SPDX-License-Identifier: LGPL-2.1-or-later

using System.Runtime.CompilerServices;

namespace SharpCompress.Compressors.PPMd.I1;

/// <summary>
/// SEE2 (secondary escape estimation) contexts for PPM contexts with masked symbols.
/// Stored as a 4-byte value type inside a contiguous flat array and mutated by ref.
/// </summary>
internal struct See2Context
{
    private const byte PERIOD_BIT_COUNT = 7;

    public ushort _summary;
    public byte _shift;
    public byte _count;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void Initialize(uint initialValue)
    {
        _shift = PERIOD_BIT_COUNT - 4;
        _summary = (ushort)(initialValue << _shift);
        _count = 7;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public uint Mean()
    {
        var value = (uint)(_summary >> _shift);
        _summary = (ushort)(_summary - value);
        return (uint)(value + ((value == 0) ? 1 : 0));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void Update()
    {
        if (_shift < PERIOD_BIT_COUNT && --_count == 0)
        {
            _summary += _summary;
            _count = (byte)(3 << _shift++);
        }
    }
}
