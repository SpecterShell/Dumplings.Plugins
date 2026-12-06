// SPDX-License-Identifier: LGPL-2.1-or-later
#nullable disable

using System.Runtime.CompilerServices;

namespace SharpCompress.Compressors.PPMd.I1;

internal partial class Model
{
    /// <summary>
    /// Retained for source compatibility with unused SharpCompress I1 pointer helpers.
    /// Hot decode paths operate directly on 32-bit uint addresses.
    /// </summary>
    internal struct PpmContext
    {
        public uint _address;
        public byte[] _memory;
        public static readonly PpmContext ZERO = new(0, null);
        public const int SIZE = 12;

        public PpmContext(uint address, byte[] memory)
        {
            _address = address;
            _memory = memory;
        }

        public static implicit operator PpmContext(Pointer pointer) =>
            new(pointer._address, pointer._memory);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void DecodeBinarySymbol(ref byte mem, uint context)
    {
        uint state = FirstState(context);
        ref byte freqRef = ref Freq(ref mem, state);
        int index1 = _probabilities[freqRef - 1];
        int index2 =
            _numberStatisticsToBinarySummaryIndex[NumStats(ref mem, GetSuffix(ref mem, context))]
            + _previousSuccess
            + CtxFlags(ref mem, context)
            + ((_runLength >> 26) & 0x20);
        ref ushort binSum = ref _binarySummary[(index1 << 6) | index2];

        // Avoid a 32-bit division: floor((_code - _low) / r) < binSum iff (_code - _low) < r * binSum.
        // r <= 0x3FFFF and binSum <= 0x4000, so r * binSum <= 0xFFFFC000 < 2^32 (cannot overflow uint).
        uint r = _range >> TOTAL_BIT_COUNT;
        uint curBin = binSum;
        uint threshold = r * curBin;
        if (_code - _low < threshold)
        {
            _foundState = state;
            freqRef += (byte)((freqRef < 196) ? 1 : 0);
            _range = threshold;
            binSum = (ushort)(curBin + INTERVAL - Mean((int)curBin, PERIOD_BIT_COUNT, 2));
            _previousSuccess = 1;
            _runLength++;
        }
        else
        {
            _low += threshold;
            _range = r * (BINARY_SCALE - curBin);
            curBin = (ushort)(curBin - Mean((int)curBin, PERIOD_BIT_COUNT, 2));
            binSum = (ushort)curBin;
            _initialEscape = EXPONENTIAL_ESCAPES[(int)(curBin >> 10)];
            _characterMask[Sym(ref mem, state)] = _escapeCount;
            _previousSuccess = 0;
            _numberMasked = 0;
            _foundState = 0;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void DecodeSymbol1(ref byte mem, uint context)
    {
        uint state = GetStats(ref mem, context);
        uint highCount = Freq(ref mem, state);
        uint scale = GetSumFreq(ref mem, context);
        _scale = scale;

        uint r = _range / scale;
        uint diff = _code - _low;
        uint firstThreshold = highCount * r;
        if (diff < firstThreshold)
        {
            _range = firstThreshold;
            _previousSuccess = (byte)(
                (_gentee ? 2 * highCount > scale : 2 * highCount >= scale) ? 1 : 0
            );
            _foundState = state;
            highCount += 4;
            Freq(ref mem, state) = (byte)highCount;
            SetSumFreq(ref mem, context, (ushort)(scale + 4));
            _runLength += _previousSuccess;
            if (highCount > MAXIMUM_FREQUENCY)
            {
                Rescale(ref mem, context);
            }
            return;
        }

        uint count = diff / r;
        uint index = NumStats(ref mem, context);
        _previousSuccess = 0;
        while ((highCount += Freq(ref mem, state += STATE_SIZE)) <= count)
        {
            if (--index == 0)
            {
                _low += r * highCount;
                _range = r * (scale - highCount);
                byte esc = _escapeCount;
                _characterMask[Sym(ref mem, state)] = esc;
                byte ns = NumStats(ref mem, context);
                _numberMasked = ns;
                index = ns;
                _foundState = 0;
                do
                {
                    state -= STATE_SIZE;
                    _characterMask[Sym(ref mem, state)] = esc;
                } while (--index != 0);
                return;
            }
        }
        uint stateFreq = Freq(ref mem, state);
        _low += r * (highCount - stateFreq);
        _range = r * stateFreq;
        Update1(ref mem, state, context);
    }

    private void DecodeSymbol2(ref byte mem, uint context)
    {
        ref See2Context see2Context = ref MakeEscapeFrequency(ref mem, context);
        uint currentSymbol;
        uint highCount = 0;
        byte ns = NumStats(ref mem, context);
        uint index = (uint)(ns - _numberMasked);
        uint stateIndex = 0;
        uint state = GetStats(ref mem, context) - STATE_SIZE;
        byte esc = _escapeCount;

        do
        {
            do
            {
                state += STATE_SIZE;
                currentSymbol = Sym(ref mem, state);
            } while (_characterMask[currentSymbol] == esc);
            highCount += Freq(ref mem, state);
            _decodeStates[stateIndex++] = state;
        } while (--index != 0);

        uint scale = _scale + highCount;
        uint r = _range / scale;
        uint diff = _code - _low;
        uint totalThreshold = highCount * r;
        stateIndex = 0;
        state = _decodeStates[0];
        if (diff < totalThreshold)
        {
            uint count = diff / r;
            highCount = 0;
            while ((highCount += Freq(ref mem, state)) <= count)
            {
                state = _decodeStates[++stateIndex];
            }
            uint stateFreq = Freq(ref mem, state);
            _low += r * (highCount - stateFreq);
            _range = r * stateFreq;
            see2Context.Update();
            Update2(ref mem, state, context);
        }
        else
        {
            _low += totalThreshold;
            _range = r * (scale - highCount);
            index = (uint)(ns - _numberMasked);
            _numberMasked = ns;
            do
            {
                _characterMask[Sym(ref mem, _decodeStates[stateIndex++])] = esc;
            } while (--index != 0);
            see2Context._summary += (ushort)scale;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void Update1(ref byte mem, uint state, uint context)
    {
        _foundState = state;
        byte newFreq = (byte)(Freq(ref mem, state) + 4);
        Freq(ref mem, state) = newFreq;
        SetSumFreq(ref mem, context, (ushort)(GetSumFreq(ref mem, context) + 4));
        if (newFreq > Freq(ref mem, state - STATE_SIZE))
        {
            SwapState(ref mem, state, state - STATE_SIZE);
            state -= STATE_SIZE;
            _foundState = state;
            if (newFreq > MAXIMUM_FREQUENCY)
            {
                Rescale(ref mem, context);
            }
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void Update2(ref byte mem, uint state, uint context)
    {
        _foundState = state;
        byte newFreq = (byte)(Freq(ref mem, state) + 4);
        Freq(ref mem, state) = newFreq;
        SetSumFreq(ref mem, context, (ushort)(GetSumFreq(ref mem, context) + 4));
        if (newFreq > MAXIMUM_FREQUENCY)
        {
            Rescale(ref mem, context);
        }
        _escapeCount++;
        _runLength = _initialRunLength;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private ref See2Context MakeEscapeFrequency(ref byte mem, uint context)
    {
        byte ns = NumStats(ref mem, context);
        if (ns != 0xff)
        {
            uint suffixNs = NumStats(ref mem, GetSuffix(ref mem, context));
            int index1 = _probabilities[ns + 2] - 3;
            ushort sumFreq = GetSumFreq(ref mem, context);
            int index2 =
                ((_gentee ? sumFreq <= 11 * (ns + 1) : sumFreq > 11 * (ns + 1)) ? 1 : 0)
                + ((2 * ns < suffixNs + _numberMasked) ? 2 : 0)
                + CtxFlags(ref mem, context);
            ref See2Context see2Context = ref _see2Contexts[(index1 << 5) | index2];
            _scale = see2Context.Mean();
            return ref see2Context;
        }

        _scale = 1;
        return ref _emptySee2Context;
    }

    private void Rescale(ref byte mem, uint context)
    {
        uint oldUnitCount;
        int adder;
        uint escapeFrequency;
        uint index = NumStats(ref mem, context);

        byte localSymbol;
        byte localFrequency;
        uint localSuccessor;
        uint p1;
        uint stats = GetStats(ref mem, context);
        uint state;

        for (state = _foundState; state != stats; state -= STATE_SIZE)
        {
            SwapState(ref mem, state, state - STATE_SIZE);
        }

        byte headFreq = (byte)(Freq(ref mem, state) + 4);
        Freq(ref mem, state) = headFreq;
        ushort sumFreq = (ushort)(GetSumFreq(ref mem, context) + 4);
        escapeFrequency = (uint)(sumFreq - headFreq);
        adder = (_orderFall != 0 || _method > ModelRestorationMethod.Freeze) ? 1 : 0;
        headFreq = (byte)((headFreq + adder) >> 1);
        Freq(ref mem, state) = headFreq;
        sumFreq = headFreq;

        do
        {
            state += STATE_SIZE;
            byte f = Freq(ref mem, state);
            escapeFrequency -= f;
            f = (byte)((f + adder) >> 1);
            Freq(ref mem, state) = f;
            sumFreq += f;
            if (f > Freq(ref mem, state - STATE_SIZE))
            {
                p1 = state;
                localSymbol = Sym(ref mem, p1);
                localFrequency = f;
                localSuccessor = GetSucc(ref mem, p1);
                do
                {
                    CopyState(ref mem, p1, p1 - STATE_SIZE);
                    p1 -= STATE_SIZE;
                } while (localFrequency > Freq(ref mem, p1 - STATE_SIZE));
                Sym(ref mem, p1) = localSymbol;
                Freq(ref mem, p1) = localFrequency;
                SetSucc(ref mem, p1, localSuccessor);
            }
        } while (--index != 0);

        SetSumFreq(ref mem, context, sumFreq);

        if (Freq(ref mem, state) == 0)
        {
            do
            {
                index++;
                state -= STATE_SIZE;
            } while (Freq(ref mem, state) == 0);

            escapeFrequency += index;
            byte ns = NumStats(ref mem, context);
            oldUnitCount = (uint)((ns + 2) >> 1);
            ns -= (byte)index;
            NumStats(ref mem, context) = ns;
            if (ns == 0)
            {
                localSymbol = Sym(ref mem, stats);
                localFrequency = Freq(ref mem, stats);
                localSuccessor = GetSucc(ref mem, stats);
                localFrequency = (byte)(
                    ((2 * localFrequency) + escapeFrequency - 1) / escapeFrequency
                );
                if (localFrequency > MAXIMUM_FREQUENCY / 3)
                {
                    localFrequency = (byte)(MAXIMUM_FREQUENCY / 3);
                }
                _allocator.FreeUnits(stats, oldUnitCount);
                Sym(ref mem, context + 2) = localSymbol;
                Freq(ref mem, context + 2) = localFrequency;
                SetStats(ref mem, context, localSuccessor);
                CtxFlags(ref mem, context) = (byte)(
                    (CtxFlags(ref mem, context) & 0x10) + ((localSymbol >= 0x40) ? 0x08 : 0x00)
                );
                _foundState = FirstState(context);
                return;
            }

            stats = _allocator.ShrinkUnits(stats, oldUnitCount, (uint)((ns + 2) >> 1));
            SetStats(ref mem, context, stats);
            byte flags = (byte)(CtxFlags(ref mem, context) & 0xf7);
            index = ns;
            state = stats;
            flags |= (byte)((Sym(ref mem, state) >= 0x40) ? 0x08 : 0x00);
            do
            {
                state += STATE_SIZE;
                flags |= (byte)((Sym(ref mem, state) >= 0x40) ? 0x08 : 0x00);
            } while (--index != 0);
            CtxFlags(ref mem, context) = flags;
        }

        escapeFrequency -= (escapeFrequency >> 1);
        SetSumFreq(ref mem, context, (ushort)(GetSumFreq(ref mem, context) + escapeFrequency));
        CtxFlags(ref mem, context) |= 0x04;
        _foundState = GetStats(ref mem, context);
    }

    private void Refresh(ref byte mem, uint oldUnitCount, bool scale, uint context)
    {
        int index = NumStats(ref mem, context);
        int escapeFrequency;
        int scaleValue = scale ? 1 : 0;

        uint statistics = _allocator.ShrinkUnits(
            GetStats(ref mem, context),
            oldUnitCount,
            (uint)((index + 2) >> 1)
        );
        SetStats(ref mem, context, statistics);
        byte flags = (byte)(
            (CtxFlags(ref mem, context) & (0x10 + (scale ? 0x04 : 0x00)))
            + ((Sym(ref mem, statistics) >= 0x40) ? 0x08 : 0x00)
        );
        byte firstFreq = Freq(ref mem, statistics);
        escapeFrequency = GetSumFreq(ref mem, context) - firstFreq;
        firstFreq = (byte)((firstFreq + scaleValue) >> scaleValue);
        Freq(ref mem, statistics) = firstFreq;
        ushort sumFreq = firstFreq;

        do
        {
            statistics += STATE_SIZE;
            byte f = Freq(ref mem, statistics);
            escapeFrequency -= f;
            f = (byte)((f + scaleValue) >> scaleValue);
            Freq(ref mem, statistics) = f;
            sumFreq += f;
            flags |= (byte)((Sym(ref mem, statistics) >= 0x40) ? 0x08 : 0x00);
        } while (--index != 0);

        CtxFlags(ref mem, context) = flags;
        escapeFrequency = (escapeFrequency + scaleValue) >> scaleValue;
        SetSumFreq(ref mem, context, (ushort)(sumFreq + escapeFrequency));
    }

    private uint CutOff(ref byte mem, int order, uint context)
    {
        int index;
        uint state;

        if (NumStats(ref mem, context) == 0)
        {
            state = FirstState(context);
            uint succ = GetSucc(ref mem, state);
            if (succ >= _allocator._baseUnit)
            {
                if (order < _modelOrder)
                {
                    succ = CutOff(ref mem, order + 1, succ);
                }
                else
                {
                    succ = 0;
                }
                SetSucc(ref mem, state, succ);

                if (succ == 0 && order > ORDER_BOUND)
                {
                    _allocator.SpecialFreeUnits(context);
                    return 0;
                }

                return context;
            }
            _allocator.SpecialFreeUnits(context);
            return 0;
        }

        byte ns = NumStats(ref mem, context);
        uint unitCount = (uint)((ns + 2) >> 1);
        uint stats = _allocator.MoveUnitsUp(GetStats(ref mem, context), unitCount);
        SetStats(ref mem, context, stats);
        index = ns;
        for (state = stats + ((uint)index * STATE_SIZE); state >= stats; state -= STATE_SIZE)
        {
            uint succ = GetSucc(ref mem, state);
            if (succ < _allocator._baseUnit)
            {
                SetSucc(ref mem, state, 0);
                SwapState(ref mem, state, stats + ((uint)(index--) * STATE_SIZE));
            }
            else if (order < _modelOrder)
            {
                SetSucc(ref mem, state, CutOff(ref mem, order + 1, succ));
            }
            else
            {
                SetSucc(ref mem, state, 0);
            }
        }

        if (index != ns && order != 0)
        {
            NumStats(ref mem, context) = (byte)index;
            state = stats;
            if (index < 0)
            {
                _allocator.FreeUnits(state, unitCount);
                _allocator.SpecialFreeUnits(context);
                return 0;
            }
            if (index == 0)
            {
                CtxFlags(ref mem, context) = (byte)(
                    (CtxFlags(ref mem, context) & 0x10) + ((Sym(ref mem, state) >= 0x40) ? 0x08 : 0x00)
                );
                CopyState(ref mem, FirstState(context), state);
                _allocator.FreeUnits(state, unitCount);
                ref byte fsFreq = ref Freq(ref mem, FirstState(context));
                fsFreq = (byte)((fsFreq + 11) >> 3);
            }
            else
            {
                Refresh(ref mem, unitCount, GetSumFreq(ref mem, context) > 16 * index, context);
            }
        }

        return context;
    }

    private uint RemoveBinaryContexts(ref byte mem, int order, uint context)
    {
        if (NumStats(ref mem, context) == 0)
        {
            uint state = FirstState(context);
            uint succ = GetSucc(ref mem, state);
            if (succ >= _allocator._baseUnit && order < _modelOrder)
            {
                succ = RemoveBinaryContexts(ref mem, order + 1, succ);
            }
            else
            {
                succ = 0;
            }
            SetSucc(ref mem, state, succ);
            uint suffix = GetSuffix(ref mem, context);
            if (succ == 0 && (NumStats(ref mem, suffix) == 0 || CtxFlags(ref mem, suffix) == 0xff))
            {
                _allocator.FreeUnits(context, 1);
                return 0;
            }
            return context;
        }

        uint stats = GetStats(ref mem, context);
        for (
            uint state = stats + ((uint)NumStats(ref mem, context) * STATE_SIZE);
            state >= stats;
            state -= STATE_SIZE
        )
        {
            uint succ = GetSucc(ref mem, state);
            if (succ >= _allocator._baseUnit && order < _modelOrder)
            {
                SetSucc(ref mem, state, RemoveBinaryContexts(ref mem, order + 1, succ));
            }
            else
            {
                SetSucc(ref mem, state, 0);
            }
        }

        return context;
    }
}
