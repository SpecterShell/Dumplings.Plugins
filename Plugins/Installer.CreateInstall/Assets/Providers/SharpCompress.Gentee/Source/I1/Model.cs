// SPDX-License-Identifier: LGPL-2.1-or-later
#nullable disable

using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

// This is a port of Dmitry Shkarin's PPMd Variant I Revision 1.
// Ported by Michael Bone (mjbone03@yahoo.com.au).
// Adapted for Gentee GEA streams and optimized with flat uint heap addressing
// and buffer-backed range decoding.

namespace SharpCompress.Compressors.PPMd.I1;

/// <summary>
/// The PPMd-I1 statistical model.
/// </summary>
internal partial class Model : IDisposable
{
    public const uint SIGNATURE = 0x84acaf8fU;
    public const char VARIANT = 'I';
    public const int MAXIMUM_ORDER = 16;

    private const byte UPPER_FREQUENCY = 5;
    private const byte INTERVAL_BIT_COUNT = 7;
    private const byte PERIOD_BIT_COUNT = 7;
    private const byte TOTAL_BIT_COUNT = INTERVAL_BIT_COUNT + PERIOD_BIT_COUNT;
    private const uint INTERVAL = 1 << INTERVAL_BIT_COUNT;
    private const uint BINARY_SCALE = 1 << TOTAL_BIT_COUNT;
    private const uint MAXIMUM_FREQUENCY = 124;
    private const uint ORDER_BOUND = 9;
    private const uint STATE_SIZE = 6;
    private const uint RANGE_TOP = 1u << 24;
    private const uint RANGE_BOTTOM = 1u << 15;

    private readonly See2Context[] _see2Contexts = new See2Context[24 * 32];
    private See2Context _emptySee2Context;
    private uint _maximumContext;
    private readonly ushort[] _binarySummary = new ushort[25 * 64];
    private readonly byte[] _numberStatisticsToBinarySummaryIndex = new byte[256];
    private readonly byte[] _probabilities = new byte[260];
    private readonly byte[] _characterMask = new byte[256];
    private byte _escapeCount;
    private int _modelOrder;
    private int _orderFall;
    private int _initialEscape;
    private int _initialRunLength;
    private int _runLength;
    private byte _previousSuccess;
    private byte _numberMasked;
    private ModelRestorationMethod _method;
    private uint _foundState;

    private Allocator _allocator;
    private uint _minimumContext;
    private byte _numberStatistics;
    private readonly uint[] _decodeStates = new uint[256];
    private readonly bool _gentee;

    // Inline range decoder state (avoids per-block Coder allocation and indirection).
    private uint _low;
    private uint _code;
    private uint _range;
    private uint _scale;

    private static readonly ushort[] INITIAL_BINARY_ESCAPES =
    {
        0x3CDD,
        0x1F3F,
        0x59BF,
        0x48F3,
        0x64A1,
        0x5ABC,
        0x6632,
        0x6051,
    };

    private static ReadOnlySpan<byte> EXPONENTIAL_ESCAPES =>
        new byte[] { 25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2 };

    public Model()
    {
        _numberStatisticsToBinarySummaryIndex[0] = 2 * 0;
        _numberStatisticsToBinarySummaryIndex[1] = 2 * 1;
        for (var index = 2; index < 11; index++)
        {
            _numberStatisticsToBinarySummaryIndex[index] = 2 * 2;
        }
        for (var index = 11; index < 256; index++)
        {
            _numberStatisticsToBinarySummaryIndex[index] = 2 * 3;
        }

        uint count = 1;
        uint step = 1;
        uint probability = UPPER_FREQUENCY;

        for (var index = 0; index < UPPER_FREQUENCY; index++)
        {
            _probabilities[index] = (byte)index;
        }

        for (int index = UPPER_FREQUENCY; index < 260; index++)
        {
            _probabilities[index] = (byte)probability;
            count--;
            if (count == 0)
            {
                step++;
                count = step;
                probability++;
            }
        }

        _emptySee2Context._summary = (ushort)(SIGNATURE & 0x0000ffff);
        _emptySee2Context._shift = (byte)((SIGNATURE >> 16) & 0x000000ff);
        _emptySee2Context._count = (byte)(SIGNATURE >> 24);
    }

    internal Model(bool gentee)
        : this() => _gentee = gentee;

    public void Dispose()
    {
        _allocator?.Stop();
        _allocator = null;
        _maximumContext = 0;
        _minimumContext = 0;
        _foundState = 0;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ref byte NumStats(ref byte mem, uint ctx) =>
        ref Unsafe.Add(ref mem, (nuint)ctx);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ref byte CtxFlags(ref byte mem, uint ctx) =>
        ref Unsafe.Add(ref mem, (nuint)(ctx + 1));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ushort GetSumFreq(ref byte mem, uint ctx) =>
        Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref mem, (nuint)(ctx + 2)));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void SetSumFreq(ref byte mem, uint ctx, ushort value) =>
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)(ctx + 2)), value);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint GetStats(ref byte mem, uint ctx) =>
        Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)(ctx + 4)));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void SetStats(ref byte mem, uint ctx, uint value) =>
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)(ctx + 4)), value);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint GetSuffix(ref byte mem, uint ctx) =>
        Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)(ctx + 8)));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void SetSuffix(ref byte mem, uint ctx, uint value) =>
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)(ctx + 8)), value);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint FirstState(uint ctx) => ctx + 2;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ref byte Sym(ref byte mem, uint state) =>
        ref Unsafe.Add(ref mem, (nuint)state);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ref byte Freq(ref byte mem, uint state) =>
        ref Unsafe.Add(ref mem, (nuint)(state + 1));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint GetSucc(ref byte mem, uint state) =>
        Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)(state + 2)));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void SetSucc(ref byte mem, uint state, uint value) =>
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)(state + 2)), value);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void SwapState(ref byte mem, uint s1, uint s2)
    {
        ushort sf1 = Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref mem, (nuint)s1));
        uint su1 = Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)(s1 + 2)));
        Unsafe.WriteUnaligned(
            ref Unsafe.Add(ref mem, (nuint)s1),
            Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref mem, (nuint)s2))
        );
        Unsafe.WriteUnaligned(
            ref Unsafe.Add(ref mem, (nuint)(s1 + 2)),
            Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)(s2 + 2)))
        );
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)s2), sf1);
        Unsafe.WriteUnaligned(ref Unsafe.Add(ref mem, (nuint)(s2 + 2)), su1);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void CopyState(ref byte mem, uint dst, uint src)
    {
        Unsafe.WriteUnaligned(
            ref Unsafe.Add(ref mem, (nuint)dst),
            Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref mem, (nuint)src))
        );
        Unsafe.WriteUnaligned(
            ref Unsafe.Add(ref mem, (nuint)(dst + 2)),
            Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref mem, (nuint)(src + 2)))
        );
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void RangeDecoderNormalize(ref byte srcBase, int srcLen, ref int srcPos)
    {
        uint low = _low;
        uint range = _range;
        uint code = _code;
        while (
            (low ^ (low + range)) < RANGE_TOP
            || (range < RANGE_BOTTOM && ((range = (uint)-low & (RANGE_BOTTOM - 1)) != 0 || true))
        )
        {
            if (srcPos >= srcLen)
            {
                throw new EndOfStreamException("The Gentee PPMd block is truncated.");
            }
            code = (code << 8) | Unsafe.Add(ref srcBase, srcPos++);
            range <<= 8;
            low <<= 8;
        }
        _low = low;
        _range = range;
        _code = code;
    }

    internal int DecodeGenteeBlock(
        ReadOnlySpan<byte> source,
        Span<byte> output,
        int modelOrder,
        int allocatorSize
    )
    {
        if (!_gentee)
        {
            throw new InvalidOperationException("The model is not configured for Gentee PPMd.");
        }
        if (_allocator is null)
        {
            _allocator = new Allocator(gentee: true);
            _allocator.Start(allocatorSize);
        }

        ref byte mem = ref MemoryMarshal.GetArrayDataReference(_allocator._memory);

        if (modelOrder > 1)
        {
            StartModel(ref mem, modelOrder, ModelRestorationMethod.Restart);
        }
        else
        {
            if (_maximumContext == 0)
            {
                throw new InvalidOperationException("A Gentee continuation block has no initialized model.");
            }
            Array.Clear(_characterMask, 0, _characterMask.Length);
            _escapeCount = 1;
            _numberMasked = 0;
            uint context = _maximumContext;
            _orderFall = _modelOrder;
            uint suffix;
            while ((suffix = GetSuffix(ref mem, context)) != 0)
            {
                context = suffix;
                _orderFall--;
            }
            _foundState = GetStats(ref mem, context);
            _minimumContext = _maximumContext;
        }

        _minimumContext = _maximumContext;
        _numberStatistics = NumStats(ref mem, _minimumContext);

        ref byte srcBase = ref MemoryMarshal.GetReference(source);
        int srcLen = source.Length;
        int srcPos = 0;

        _low = 0;
        _code = 0;
        _range = uint.MaxValue;
        for (int index = 0; index < 4; index++)
        {
            if (srcPos >= srcLen)
            {
                throw new EndOfStreamException("The Gentee PPMd block is truncated.");
            }
            _code = (_code << 8) | Unsafe.Add(ref srcBase, srcPos++);
        }

        int read = DecodeSpan(ref mem, ref srcBase, srcLen, ref srcPos, output);
        if (read != output.Length)
        {
            throw new InvalidDataException(
                $"The Gentee PPMd block ended after {read} of {output.Length} output bytes."
            );
        }

        Span<byte> eofProbe = stackalloc byte[1];
        if (DecodeSpan(ref mem, ref srcBase, srcLen, ref srcPos, eofProbe) != 0)
        {
            throw new InvalidDataException("The Gentee PPMd block has data after its declared output.");
        }

        return srcPos;
    }

    private int DecodeSpan(
        ref byte mem,
        ref byte srcBase,
        int srcLen,
        ref int srcPos,
        Span<byte> buffer
    )
    {
        if (_minimumContext == 0)
        {
            return 0;
        }

        ref byte outBase = ref MemoryMarshal.GetReference(buffer);
        int count = buffer.Length;
        int total = 0;
        uint baseUnit = _allocator._baseUnit;

        while (total < count)
        {
            if (_numberStatistics != 0)
            {
                DecodeSymbol1(ref mem, _minimumContext);
            }
            else
            {
                DecodeBinarySymbol(ref mem, _minimumContext);
            }

            while (_foundState == 0)
            {
                RangeDecoderNormalize(ref srcBase, srcLen, ref srcPos);
                do
                {
                    _orderFall++;
                    _minimumContext = GetSuffix(ref mem, _minimumContext);
                    if (_minimumContext == 0)
                    {
                        goto StopDecoding;
                    }
                } while (NumStats(ref mem, _minimumContext) == _numberMasked);
                DecodeSymbol2(ref mem, _minimumContext);
            }

            Unsafe.Add(ref outBase, total++) = Sym(ref mem, _foundState);

            uint foundSucc = GetSucc(ref mem, _foundState);
            if (_orderFall == 0 && foundSucc >= baseUnit)
            {
                _maximumContext = foundSucc;
            }
            else
            {
                UpdateModel(ref mem, _minimumContext);
                baseUnit = _allocator._baseUnit;
                if (_escapeCount == 0)
                {
                    ClearMask();
                }
            }

            _minimumContext = _maximumContext;
            _numberStatistics = NumStats(ref mem, _minimumContext);
            RangeDecoderNormalize(ref srcBase, srcLen, ref srcPos);
        }

    StopDecoding:
        return total;
    }

    private void StartModel(ref byte mem, int modelOrder, ModelRestorationMethod modelRestorationMethod)
    {
        Array.Clear(_characterMask, 0, _characterMask.Length);
        _escapeCount = 1;

        if (modelOrder < 2)
        {
            _orderFall = _modelOrder;
            for (
                uint context = _maximumContext;
                GetSuffix(ref mem, context) != 0;
                context = GetSuffix(ref mem, context)
            )
            {
                _orderFall--;
            }
            return;
        }

        _modelOrder = modelOrder;
        _orderFall = modelOrder;
        _method = modelRestorationMethod;
        _allocator.Initialize();
        _initialRunLength = -((modelOrder < 12) ? modelOrder : 12) - 1;
        _runLength = _initialRunLength;

        _maximumContext = _allocator.AllocateContext();
        SetSuffix(ref mem, _maximumContext, 0);
        NumStats(ref mem, _maximumContext) = 255;
        SetSumFreq(ref mem, _maximumContext, 257);
        uint rootStats = _allocator.AllocateUnits(256 / 2);
        SetStats(ref mem, _maximumContext, rootStats);

        _previousSuccess = 0;
        uint state = rootStats;
        for (int index = 0; index < 256; index++, state += STATE_SIZE)
        {
            Sym(ref mem, state) = (byte)index;
            Freq(ref mem, state) = 1;
            SetSucc(ref mem, state, 0);
        }

        uint probability = 0;
        for (int index1 = 0; probability < 25; probability++)
        {
            while (
                _probabilities[index1] == probability
                && (!_gentee || probability != 24 || index1 < 196)
            )
            {
                index1++;
            }
            int rowBase = (int)probability << 6;
            for (int index2 = 0; index2 < 8; index2++)
            {
                _binarySummary[rowBase + index2] = (ushort)(
                    BINARY_SCALE - (INITIAL_BINARY_ESCAPES[index2] / (index1 + 1))
                );
            }
            for (int index2 = 8; index2 < 64; index2 += 8)
            {
                for (int index3 = 0; index3 < 8; index3++)
                {
                    _binarySummary[rowBase + index2 + index3] = _binarySummary[rowBase + index3];
                }
            }
        }

        probability = 0;
        for (uint index1 = 0; probability < 24; probability++)
        {
            while (_probabilities[index1 + 3] == probability + 3)
            {
                index1++;
            }
            int rowBase = (int)probability << 5;
            uint initVal = (2 * index1) + 5;
            for (int index2 = 0; index2 < 32; index2++)
            {
                _see2Contexts[rowBase + index2].Initialize(initVal);
            }
        }
    }

    private void UpdateModel(ref byte mem, uint minimumContext)
    {
        uint state = 0;
        uint successor;
        uint currentContext = _maximumContext;
        uint numberStatistics;
        uint ns1;
        uint cf;
        uint sf;
        uint s0;
        uint foundStateFrequency = Freq(ref mem, _foundState);
        byte foundStateSymbol = Sym(ref mem, _foundState);
        byte symbol;
        byte flag;

        uint foundStateSuccessor = GetSucc(ref mem, _foundState);
        uint context = GetSuffix(ref mem, minimumContext);

        if ((foundStateFrequency < MAXIMUM_FREQUENCY / 4) && (context != 0))
        {
            if (NumStats(ref mem, context) != 0)
            {
                state = GetStats(ref mem, context);
                if (Sym(ref mem, state) != foundStateSymbol)
                {
                    do
                    {
                        state += STATE_SIZE;
                        symbol = Sym(ref mem, state);
                    } while (symbol != foundStateSymbol);
                    if (Freq(ref mem, state) >= Freq(ref mem, state - STATE_SIZE))
                    {
                        SwapState(ref mem, state, state - STATE_SIZE);
                        state -= STATE_SIZE;
                    }
                }
                cf = (uint)((Freq(ref mem, state) < MAXIMUM_FREQUENCY - 9) ? 2 : 0);
                Freq(ref mem, state) += (byte)cf;
                SetSumFreq(ref mem, context, (ushort)(GetSumFreq(ref mem, context) + cf));
            }
            else
            {
                state = FirstState(context);
                ref byte freqRef = ref Freq(ref mem, state);
                freqRef += (byte)((freqRef < 32) ? 1 : 0);
            }
        }

        if (_orderFall == 0 && (_gentee || foundStateSuccessor != 0))
        {
            uint created = CreateSuccessors(ref mem, true, state, minimumContext);
            SetSucc(ref mem, _foundState, created);
            if (created == 0)
            {
                goto RestartModel;
            }
            _maximumContext = created;
            return;
        }

        Unsafe.Add(ref mem, (nuint)_allocator._text) = foundStateSymbol;
        _allocator._text++;
        successor = _allocator._text;

        if (_allocator._text >= _allocator._baseUnit)
        {
            goto RestartModel;
        }

        if (foundStateSuccessor != 0)
        {
            if (foundStateSuccessor < _allocator._baseUnit)
            {
                foundStateSuccessor = CreateSuccessors(ref mem, false, state, minimumContext);
            }

            if (foundStateSuccessor == 0)
            {
                goto RestartModel;
            }

            if (--_orderFall == 0)
            {
                successor = foundStateSuccessor;
                _allocator._text -= (_maximumContext != minimumContext) ? 1u : 0u;
            }
        }
        else
        {
            if (_gentee)
            {
                SetSucc(ref mem, _foundState, successor);
                foundStateSuccessor = minimumContext;
            }
            else
            {
                foundStateSuccessor = ReduceOrder(ref mem, state, minimumContext);
                if (foundStateSuccessor == 0)
                {
                    goto RestartModel;
                }
                if (--_orderFall == 0)
                {
                    successor = foundStateSuccessor;
                    _allocator._text -= (_maximumContext != minimumContext) ? 1u : 0u;
                }
            }
        }

        if (!_gentee && _orderFall != 0 && _method > ModelRestorationMethod.Freeze)
        {
            successor = foundStateSuccessor;
            _allocator._text = _allocator._heap;
            _orderFall = 0;
        }

        numberStatistics = NumStats(ref mem, minimumContext);
        s0 = GetSumFreq(ref mem, minimumContext) - numberStatistics - foundStateFrequency;
        flag = (byte)((foundStateSymbol >= 0x40) ? 0x08 : 0x00);
        for (; currentContext != minimumContext; currentContext = GetSuffix(ref mem, currentContext))
        {
            ns1 = NumStats(ref mem, currentContext);
            if (ns1 != 0)
            {
                if ((ns1 & 1) != 0)
                {
                    state = _allocator.ExpandUnits(GetStats(ref mem, currentContext), (ns1 + 1) >> 1);
                    if (state == 0)
                    {
                        goto RestartModel;
                    }
                    SetStats(ref mem, currentContext, state);
                }
                SetSumFreq(
                    ref mem,
                    currentContext,
                    (ushort)(GetSumFreq(ref mem, currentContext) + (((3 * ns1) + 1 < numberStatistics) ? 1 : 0))
                );
            }
            else
            {
                state = _allocator.AllocateUnits(1);
                if (state == 0)
                {
                    goto RestartModel;
                }
                CopyState(ref mem, state, FirstState(currentContext));
                SetStats(ref mem, currentContext, state);
                ref byte sfRef = ref Freq(ref mem, state);
                if (sfRef < (MAXIMUM_FREQUENCY / 4) - 1)
                {
                    sfRef += sfRef;
                }
                else
                {
                    sfRef = (byte)(MAXIMUM_FREQUENCY - 4);
                }
                SetSumFreq(
                    ref mem,
                    currentContext,
                    (ushort)(sfRef + _initialEscape + ((numberStatistics > 2) ? 1 : 0))
                );
            }

            ushort curSumFreq = GetSumFreq(ref mem, currentContext);
            cf = (uint)(2 * foundStateFrequency * (curSumFreq + 6));
            sf = s0 + curSumFreq;

            if (cf < 6 * sf)
            {
                cf = (uint)(1 + ((cf > sf) ? 1 : 0) + ((cf >= 4 * sf) ? 1 : 0));
                SetSumFreq(ref mem, currentContext, (ushort)(curSumFreq + 4));
            }
            else
            {
                cf = (uint)(
                    4
                    + ((cf > 9 * sf) ? 1 : 0)
                    + ((cf > 12 * sf) ? 1 : 0)
                    + ((cf > 15 * sf) ? 1 : 0)
                );
                SetSumFreq(ref mem, currentContext, (ushort)(curSumFreq + cf));
            }

            byte nextNs = (byte)(NumStats(ref mem, currentContext) + 1);
            NumStats(ref mem, currentContext) = nextNs;
            state = GetStats(ref mem, currentContext) + ((uint)nextNs * STATE_SIZE);
            SetSucc(ref mem, state, successor);
            Sym(ref mem, state) = foundStateSymbol;
            Freq(ref mem, state) = (byte)cf;
            CtxFlags(ref mem, currentContext) |= flag;
        }

        _maximumContext = foundStateSuccessor;
        return;

    RestartModel:
        RestoreModel(ref mem, currentContext, minimumContext, foundStateSuccessor);
    }

    private uint CreateSuccessors(ref byte mem, bool skip, uint state, uint context)
    {
        uint upBranch = GetSucc(ref mem, _foundState);
        Span<uint> states = stackalloc uint[MAXIMUM_ORDER];
        int stateIndex = 0;
        byte symbol = Sym(ref mem, _foundState);

        if (!skip)
        {
            states[stateIndex++] = _foundState;
            if (GetSuffix(ref mem, context) == 0)
            {
                goto NoLoop;
            }
        }

        bool gotoLoopEntry = false;
        if (state != 0)
        {
            context = GetSuffix(ref mem, context);
            gotoLoopEntry = true;
        }

        do
        {
            if (gotoLoopEntry)
            {
                gotoLoopEntry = false;
                goto LoopEntry;
            }

            context = GetSuffix(ref mem, context);
            if (NumStats(ref mem, context) != 0)
            {
                byte temporary;
                state = GetStats(ref mem, context);
                if (Sym(ref mem, state) != symbol)
                {
                    do
                    {
                        state += STATE_SIZE;
                        temporary = Sym(ref mem, state);
                    } while (temporary != symbol);
                }
                if (!_gentee)
                {
                    temporary = (byte)((Freq(ref mem, state) < MAXIMUM_FREQUENCY - 9) ? 1 : 0);
                    Freq(ref mem, state) += temporary;
                    SetSumFreq(ref mem, context, (ushort)(GetSumFreq(ref mem, context) + temporary));
                }
            }
            else
            {
                state = FirstState(context);
                if (!_gentee)
                {
                    ref byte freqRef = ref Freq(ref mem, state);
                    freqRef += (byte)(
                        ((NumStats(ref mem, GetSuffix(ref mem, context)) == 0) ? 1 : 0)
                        & ((freqRef < 24) ? 1 : 0)
                    );
                }
            }

        LoopEntry:
            uint stateSucc = GetSucc(ref mem, state);
            if (stateSucc != upBranch)
            {
                context = stateSucc;
                break;
            }
            states[stateIndex++] = state;
        } while (GetSuffix(ref mem, context) != 0);

    NoLoop:
        if (stateIndex == 0)
        {
            return context;
        }

        byte localNumberStatistics = 0;
        byte localFlags = (byte)((symbol >= 0x40) ? 0x10 : 0x00);
        symbol = NumStats(ref mem, upBranch);
        byte localSymbol = symbol;
        byte localFrequency;
        uint localSuccessor = upBranch + 1;
        localFlags |= (byte)((symbol >= 0x40) ? 0x08 : 0x00);

        if (NumStats(ref mem, context) != 0)
        {
            state = GetStats(ref mem, context);
            if (Sym(ref mem, state) != symbol)
            {
                byte temporary;
                do
                {
                    state += STATE_SIZE;
                    temporary = Sym(ref mem, state);
                } while (temporary != symbol);
            }
            uint cf = (uint)(Freq(ref mem, state) - 1);
            uint s0 = (uint)(GetSumFreq(ref mem, context) - NumStats(ref mem, context) - cf);
            localFrequency = (byte)(
                1 + ((2 * cf <= s0) ? (uint)((5 * cf > s0) ? 1 : 0) : ((cf + (2 * s0) - 3) / s0))
            );
        }
        else
        {
            localFrequency = Freq(ref mem, FirstState(context));
        }

        do
        {
            uint currentContext = _allocator.AllocateContext();
            if (currentContext == 0)
            {
                return 0;
            }
            NumStats(ref mem, currentContext) = localNumberStatistics;
            CtxFlags(ref mem, currentContext) = localFlags;
            Sym(ref mem, currentContext + 2) = localSymbol;
            Freq(ref mem, currentContext + 2) = localFrequency;
            SetStats(ref mem, currentContext, localSuccessor);
            SetSuffix(ref mem, currentContext, context);
            context = currentContext;
            SetSucc(ref mem, states[--stateIndex], context);
        } while (stateIndex != 0);

        return context;
    }

    private uint ReduceOrder(ref byte mem, uint state, uint context)
    {
        uint currentState;
        Span<uint> states = stackalloc uint[MAXIMUM_ORDER];
        int stateIndex = 0;
        uint currentContext = context;
        uint upBranch = _allocator._text;
        byte temporary;
        byte symbol = Sym(ref mem, _foundState);

        states[stateIndex++] = _foundState;
        SetSucc(ref mem, _foundState, upBranch);
        _orderFall++;

        bool gotoLoopEntry = false;
        if (state != 0)
        {
            context = GetSuffix(ref mem, context);
            gotoLoopEntry = true;
        }

        while (true)
        {
            if (gotoLoopEntry)
            {
                gotoLoopEntry = false;
                goto LoopEntry;
            }

            if (GetSuffix(ref mem, context) == 0)
            {
                if (_method > ModelRestorationMethod.Freeze)
                {
                    do
                    {
                        SetSucc(ref mem, states[--stateIndex], context);
                    } while (stateIndex != 0);
                    _allocator._text = _allocator._heap + 1;
                    _orderFall = 1;
                }
                return context;
            }

            context = GetSuffix(ref mem, context);
            if (NumStats(ref mem, context) != 0)
            {
                state = GetStats(ref mem, context);
                if (Sym(ref mem, state) != symbol)
                {
                    do
                    {
                        state += STATE_SIZE;
                        temporary = Sym(ref mem, state);
                    } while (temporary != symbol);
                }
                temporary = (byte)((Freq(ref mem, state) < MAXIMUM_FREQUENCY - 9) ? 2 : 0);
                Freq(ref mem, state) += temporary;
                SetSumFreq(ref mem, context, (ushort)(GetSumFreq(ref mem, context) + temporary));
            }
            else
            {
                state = FirstState(context);
                ref byte freqRef = ref Freq(ref mem, state);
                freqRef += (byte)((freqRef < 32) ? 1 : 0);
            }

        LoopEntry:
            if (GetSucc(ref mem, state) != 0)
            {
                break;
            }
            states[stateIndex++] = state;
            SetSucc(ref mem, state, upBranch);
            _orderFall++;
        }

        if (_method > ModelRestorationMethod.Freeze)
        {
            context = GetSucc(ref mem, state);
            do
            {
                SetSucc(ref mem, states[--stateIndex], context);
            } while (stateIndex != 0);
            _allocator._text = _allocator._heap + 1;
            _orderFall = 1;
            return context;
        }
        if (GetSucc(ref mem, state) <= upBranch)
        {
            currentState = _foundState;
            _foundState = state;
            SetSucc(ref mem, state, CreateSuccessors(ref mem, false, 0, context));
            _foundState = currentState;
        }

        uint finalSucc = GetSucc(ref mem, state);
        if (_orderFall == 1 && currentContext == _maximumContext)
        {
            SetSucc(ref mem, _foundState, finalSucc);
            _allocator._text--;
        }

        return finalSucc;
    }

    private void RestoreModel(
        ref byte mem,
        uint context,
        uint minimumContext,
        uint foundStateSuccessor
    )
    {
        uint currentContext;

        _allocator._text = _allocator._heap;
        for (
            currentContext = _maximumContext;
            currentContext != context;
            currentContext = GetSuffix(ref mem, currentContext)
        )
        {
            byte newNs = (byte)(NumStats(ref mem, currentContext) - 1);
            NumStats(ref mem, currentContext) = newNs;
            if (newNs == 0)
            {
                uint state = GetStats(ref mem, currentContext);
                CtxFlags(ref mem, currentContext) = (byte)(
                    (CtxFlags(ref mem, currentContext) & 0x10)
                    + ((Sym(ref mem, state) >= 0x40) ? 0x08 : 0x00)
                );
                CopyState(ref mem, FirstState(currentContext), state);
                _allocator.SpecialFreeUnits(state);
                ref byte fsFreq = ref Freq(ref mem, FirstState(currentContext));
                fsFreq = (byte)((fsFreq + 11) >> 3);
            }
            else
            {
                Refresh(ref mem, (uint)((newNs + 3) >> 1), false, currentContext);
            }
        }

        for (; currentContext != minimumContext; currentContext = GetSuffix(ref mem, currentContext))
        {
            byte ns = NumStats(ref mem, currentContext);
            if (ns == 0)
            {
                ref byte fsFreq = ref Freq(ref mem, FirstState(currentContext));
                fsFreq -= (byte)(fsFreq >> 1);
            }
            else
            {
                ushort nextSum = (ushort)(GetSumFreq(ref mem, currentContext) + 4);
                SetSumFreq(ref mem, currentContext, nextSum);
                if (nextSum > 128 + (4 * ns))
                {
                    Refresh(ref mem, (uint)((ns + 2) >> 1), true, currentContext);
                }
            }
        }

        if (_method > ModelRestorationMethod.Freeze)
        {
            _maximumContext = foundStateSuccessor;
            _allocator._glueCount += (uint)(((_allocator.GetNode1Stamp() & 1) == 0) ? 1 : 0);
        }
        else if (_method == ModelRestorationMethod.Freeze)
        {
            while (GetSuffix(ref mem, _maximumContext) != 0)
            {
                _maximumContext = GetSuffix(ref mem, _maximumContext);
            }

            RemoveBinaryContexts(ref mem, 0, _maximumContext);
            _method++;
            _allocator._glueCount = 0;
            _orderFall = _modelOrder;
        }
        else if (
            _method == ModelRestorationMethod.Restart
            || _allocator.GetMemoryUsed() < (_allocator._allocatorSize >> 1)
        )
        {
            StartModel(ref mem, _modelOrder, _method);
            _escapeCount = 0;
        }
        else
        {
            while (GetSuffix(ref mem, _maximumContext) != 0)
            {
                _maximumContext = GetSuffix(ref mem, _maximumContext);
            }

            do
            {
                CutOff(ref mem, 0, _maximumContext);
                _allocator.ExpandText();
            } while (_allocator.GetMemoryUsed() > 3 * (_allocator._allocatorSize >> 2));

            _allocator._glueCount = 0;
            _orderFall = _modelOrder;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static int Mean(int sum, int shift, int round) =>
        (sum + (1 << (shift - round))) >> shift;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void ClearMask()
    {
        _escapeCount = 1;
        Array.Clear(_characterMask, 0, _characterMask.Length);
    }
}
