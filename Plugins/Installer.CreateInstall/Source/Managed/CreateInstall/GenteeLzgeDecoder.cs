// SPDX-License-Identifier: MIT
// Copyright (c) 2006-2009 The Gentee Group.
// C# adaptation of the MIT-licensed Gentee 3.6.1 LZGE decoder.

using System;
using System.Buffers;
using System.Buffers.Binary;
using System.IO;
using System.Numerics;
using System.Runtime.CompilerServices;

namespace Dumplings.Gentee
{
    public static class LzgeDecoder
    {
        private const int HuffmanBlockSize = 10000;
        private const int LiteralAlphabet = 256;
        private const int MatchLength = 2;
        private const int MinimumOffset = 2;
        private const int LengthSlotCount = 18;
        private const int PretreeAlphabet = 20;
        private const int PretreeMaximumCode = 15;
        private const int FastBits = 10;
        private const int FastTableSize = 1 << FastBits;

        private static readonly int[] OffsetBits = {
            0, 0, 0, 1, 1, 2, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7,
            7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14,
            15, 15, 16, 16, 17, 17, 17, 17, 17, 17, 17, 17, 17, 17,
            17, 17, 17, 17
        };

        private static readonly int[] BaseLengthBits = {
            0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 21
        };

        private static readonly byte[] ReverseByteTable = BuildReverseByteTable();

        private static byte[] BuildReverseByteTable()
        {
            byte[] table = new byte[256];
            for (int i = 0; i < 256; i++)
            {
                int b = i;
                int r = 0;
                for (int bit = 0; bit < 8; bit++)
                {
                    r = (r << 1) | (b & 1);
                    b >>= 1;
                }
                table[i] = (byte)r;
            }
            return table;
        }

        public static byte[] Decode(byte[] input, int outputSize)
        {
            return Decode(input, outputSize, null);
        }

        public static byte[] Decode(byte[] input, int outputSize, byte[] solidPrefix)
        {
            if (input == null) throw new ArgumentNullException(nameof(input));
            if (outputSize < 0) throw new ArgumentOutOfRangeException(nameof(outputSize));
            int prefixLength = solidPrefix == null ? 0 : solidPrefix.Length;
            if ((long)prefixLength + outputSize > int.MaxValue) throw new InvalidDataException("LZGE output exceeds Int32 limits.");
            if (outputSize == 0) return Array.Empty<byte>();

            if (prefixLength == 0)
            {
                byte[] output = new byte[outputSize];
                DecodeInto(input.AsSpan(), output.AsSpan(), 0, outputSize);
                return output;
            }

            int totalSize = prefixLength + outputSize;
            byte[] workspace = ArrayPool<byte>.Shared.Rent(totalSize);
            try
            {
                Buffer.BlockCopy(solidPrefix, 0, workspace, 0, prefixLength);
                DecodeInto(input.AsSpan(), workspace.AsSpan(0, totalSize), prefixLength, outputSize);
                byte[] result = new byte[outputSize];
                Buffer.BlockCopy(workspace, prefixLength, result, 0, outputSize);
                return result;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(workspace);
            }
        }

        public static void DecodeInto(byte[] input, int inputOffset, int inputLength, byte[] buffer, int solidPrefixLength, int outputSize)
        {
            if (input == null) throw new ArgumentNullException(nameof(input));
            if (buffer == null) throw new ArgumentNullException(nameof(buffer));
            if (inputOffset < 0 || inputLength < 0 || inputOffset > input.Length - inputLength)
                throw new ArgumentOutOfRangeException(nameof(inputOffset));
            if (solidPrefixLength < 0 || outputSize < 0 || (long)solidPrefixLength + outputSize > buffer.Length)
                throw new ArgumentOutOfRangeException(nameof(outputSize));
            DecodeInto(input.AsSpan(inputOffset, inputLength), buffer.AsSpan(0, solidPrefixLength + outputSize), solidPrefixLength, outputSize);
        }

        public static void DecodeInto(ReadOnlySpan<byte> input, Span<byte> output, int solidPrefixLength, int outputSize)
        {
            if (solidPrefixLength < 0 || outputSize < 0) throw new ArgumentOutOfRangeException(nameof(outputSize));
            if ((long)solidPrefixLength + outputSize > output.Length) throw new ArgumentOutOfRangeException(nameof(outputSize));
            if (outputSize == 0) return;

            int totalSize = solidPrefixLength + outputSize;
            // Gentee 3.6.1 delzge.c passes maxoff = (1 << min(21, lzge_bits(size))) - 1 into lzge_ranges,
            // which sets lzge->maxbit = lzge_bits(maxoff) = min(21, lzge_bits(size)) for both length slot 18 and offset.
            int maxBit = Math.Min(21, Bits(totalSize));
            int maxOffset = (1 << maxBit) - 1;

            Span<int> rangeMinimum = stackalloc int[OffsetBits.Length];
            int range = MinimumOffset;
            int numberOfOffsets = 3;
            while (numberOfOffsets < OffsetBits.Length)
            {
                rangeMinimum[numberOfOffsets] = range;
                range += 1 << OffsetBits[numberOfOffsets];
                if (range - 1 >= maxOffset) { numberOfOffsets++; break; }
                numberOfOffsets++;
            }

            Span<int> lengthBits = stackalloc int[BaseLengthBits.Length];
            BaseLengthBits.AsSpan().CopyTo(lengthBits);
            lengthBits[lengthBits.Length - 1] = maxBit;
            Span<int> lengthMinimum = stackalloc int[BaseLengthBits.Length];
            int lengthBase = MatchLength;
            for (int i = 0; i < lengthBits.Length; i++)
            {
                lengthMinimum[i] = lengthBase;
                lengthBase += 1 << lengthBits[i];
            }

            int mainSymbolCount = LiteralAlphabet + LengthSlotCount * numberOfOffsets + 1;
            int longMatchCode = LengthSlotCount * numberOfOffsets;
            BitReader reader = new BitReader(input);
            HuffmanTree tree = new HuffmanTree(mainSymbolCount);
            try
            {
                int recent0 = 3;
                int recent1 = 4;
                int recent2 = 5;
                int outputPosition = solidPrefixLength;
                int outputEnd = totalSize;

                while (outputPosition < outputEnd)
                {
                    tree.ReadTree(ref reader);
                    int blockItems = 0;
                    while (blockItems < HuffmanBlockSize && outputPosition < outputEnd)
                    {
                        int value = tree.ReadSymbol(ref reader);
                        if (value < LiteralAlphabet)
                        {
                            output[outputPosition++] = (byte)value;
                        }
                        else
                        {
                            value -= LiteralAlphabet;
                            int footer;
                            int lengthFooter;
                            if (value == longMatchCode)
                            {
                                footer = 0;
                                lengthFooter = LengthSlotCount;
                            }
                            else
                            {
                                footer = value / LengthSlotCount;
                                lengthFooter = value - footer * LengthSlotCount;
                            }
                            if ((uint)lengthFooter >= (uint)lengthBits.Length)
                                throw new InvalidDataException("Invalid LZGE length slot.");
                            int length = reader.ReadBits(lengthBits[lengthFooter]) + lengthMinimum[lengthFooter];
                            int offset;
                            if (lengthFooter == LengthSlotCount)
                            {
                                offset = reader.ReadBits(maxBit);
                            }
                            else
                            {
                                if ((uint)footer >= (uint)numberOfOffsets)
                                    throw new InvalidDataException("Invalid LZGE offset slot.");
                                offset = reader.ReadBits(OffsetBits[footer]) + rangeMinimum[footer];
                                if (footer == 0)
                                {
                                    offset = recent0;
                                }
                                else if (footer == 1)
                                {
                                    offset = recent1;
                                    recent1 = recent0;
                                    recent0 = offset;
                                }
                                else
                                {
                                    if (footer == 2) offset = recent2;
                                    recent2 = recent1;
                                    recent1 = recent0;
                                    recent0 = offset;
                                }
                            }
                            if (offset <= 0 || offset > outputPosition || length < 0 || length > outputEnd - outputPosition)
                                throw new InvalidDataException("Invalid LZGE match range.");

                            if (offset >= length)
                            {
                                output.Slice(outputPosition - offset, length).CopyTo(output.Slice(outputPosition, length));
                            }
                            else if (offset == 1)
                            {
                                output.Slice(outputPosition, length).Fill(output[outputPosition - 1]);
                            }
                            else
                            {
                                int src = outputPosition - offset;
                                int dst = outputPosition;
                                int end = outputPosition + length;
                                while (dst < end)
                                {
                                    output[dst++] = output[src++];
                                }
                            }
                            outputPosition += length;
                        }
                        blockItems++;
                    }
                }
            }
            finally
            {
                tree.Dispose();
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private static int Bits(int value)
        {
            uint unsignedValue = unchecked((uint)value);
            return unsignedValue <= 1u ? 1 : BitOperations.Log2(unsignedValue) + 1;
        }

        private ref struct BitReader
        {
            private readonly ReadOnlySpan<byte> data;
            private int byteOffset;
            internal ulong BitBuf;
            internal int BitsInBuf;

            internal BitReader(ReadOnlySpan<byte> data)
            {
                this.data = data;
                byteOffset = 0;
                BitBuf = 0;
                BitsInBuf = 0;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            internal void Refill()
            {
                int offset = byteOffset;
                int len = data.Length;
                int bits = BitsInBuf;
                ulong buf = BitBuf;
                if (bits <= 32 && offset + 4 <= len)
                {
                    uint next = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(offset, 4));
                    buf |= (ulong)next << (32 - bits);
                    bits += 32;
                    offset += 4;
                }
                while (bits <= 56 && offset < len)
                {
                    buf |= (ulong)data[offset++] << (56 - bits);
                    bits += 8;
                }
                byteOffset = offset;
                BitsInBuf = bits;
                BitBuf = buf;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            internal void Consume(int count)
            {
                BitBuf <<= count;
                BitsInBuf -= count;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            internal int ReadBit()
            {
                if (BitsInBuf == 0)
                {
                    Refill();
                    if (BitsInBuf == 0) throw new EndOfStreamException("The LZGE stream is truncated.");
                }
                int bit = (int)(BitBuf >> 63);
                BitBuf <<= 1;
                BitsInBuf--;
                return bit;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            internal int ReadBits(int count)
            {
                if (count == 0) return 0;
                if ((uint)count > 31u) throw new InvalidDataException("Invalid LZGE bit count.");
                if (BitsInBuf < count)
                {
                    Refill();
                    if (BitsInBuf < count) throw new EndOfStreamException("The LZGE stream is truncated.");
                }
                int result;
                if (count <= 8)
                {
                    result = ReverseByteTable[(byte)(BitBuf >> 56)] & ((1 << count) - 1);
                }
                else
                {
                    uint top32 = (uint)(BitBuf >> 32);
                    uint rev = ((uint)ReverseByteTable[top32 & 0xFF] << 24)
                             | ((uint)ReverseByteTable[(top32 >> 8) & 0xFF] << 16)
                             | ((uint)ReverseByteTable[(top32 >> 16) & 0xFF] << 8)
                             | ReverseByteTable[top32 >> 24];
                    result = (int)(rev & ((1u << count) - 1u));
                }
                BitBuf <<= count;
                BitsInBuf -= count;
                return result;
            }
        }

        private struct Node
        {
            internal int Frequency;
            internal int Left;
            internal int Right;
        }

        private struct HuffmanTree : IDisposable
        {
            private const int PretreeZero2 = 16;
            private const int PretreeZero4 = 17;
            private const int PretreeZero6 = 18;
            private const int PretreeBig = 19;
            private const int PretreeOffset1 = 4;
            private const int PretreeOffset2 = 8;
            private const int PretreeOffset3 = 24;

            private readonly int symbolCount;
            private byte[] previousLength;
            private Node[] nodes;
            private int[] frequencies;
            private int[] previous;
            private int[] fastTable;
            private int root;

            internal HuffmanTree(int symbolCount)
            {
                this.symbolCount = symbolCount;
                int prevSize = Math.Max(2048, symbolCount);
                int nodeCount = Math.Max(symbolCount * 2 + 4, 4096);
                previousLength = ArrayPool<byte>.Shared.Rent(prevSize);
                Array.Clear(previousLength, 0, symbolCount);
                nodes = ArrayPool<Node>.Shared.Rent(nodeCount);
                frequencies = ArrayPool<int>.Shared.Rent(symbolCount);
                previous = ArrayPool<int>.Shared.Rent(2048);
                fastTable = ArrayPool<int>.Shared.Rent(FastTableSize);
                root = 0;
            }

            public void Dispose()
            {
                if (previousLength != null) { ArrayPool<byte>.Shared.Return(previousLength); previousLength = null; }
                if (nodes != null) { ArrayPool<Node>.Shared.Return(nodes); nodes = null; }
                if (frequencies != null) { ArrayPool<int>.Shared.Return(frequencies); frequencies = null; }
                if (previous != null) { ArrayPool<int>.Shared.Return(previous); previous = null; }
                if (fastTable != null) { ArrayPool<int>.Shared.Return(fastTable); fastTable = null; }
            }

            internal void ReadTree(ref BitReader reader)
            {
                int bits = reader.ReadBits(symbolCount < 32 ? 2 : 3) + 1;
                int minimum = reader.ReadBits(bits);
                reader.ReadBits(bits); // Maximum-minus-minimum is not needed for decoding.

                // Decode the 20-symbol fixed pretree entirely on the stack without heap allocations.
                Span<Node> preNodes = stackalloc Node[48];
                int preRoot = ReadFixedPretree(ref reader, preNodes);

                int[] freq = frequencies;
                int i = 0;
                while (i < symbolCount)
                {
                    int value = ReadTreeSymbol(ref reader, preNodes, preRoot, PretreeAlphabet);
                    freq[i] = value;
                    if (value > PretreeMaximumCode)
                    {
                        int count;
                        switch (value)
                        {
                            case PretreeZero2: count = reader.ReadBits(2) + PretreeOffset1; break;
                            case PretreeZero4: count = reader.ReadBits(4) + PretreeOffset2; break;
                            case PretreeZero6: count = reader.ReadBits(6) + PretreeOffset3; break;
                            case PretreeBig: count = reader.ReadBits(bits); break;
                            default: throw new InvalidDataException("Invalid LZGE pretree symbol.");
                        }
                        if (value == PretreeBig)
                        {
                            freq[i] = count;
                        }
                        else
                        {
                            if (count <= 0 || count > symbolCount - i) throw new InvalidDataException("Invalid LZGE zero run.");
                            Array.Clear(freq, i, count);
                            i += count;
                            continue;
                        }
                    }
                    i++;
                }

                byte[] prevLen = previousLength;
                int maxDepth = 0;
                for (int s = 0; s < symbolCount; s++)
                {
                    int oldLength = prevLen[s];
                    prevLen[s] = 0;
                    int f = freq[s];
                    if (f <= PretreeMaximumCode)
                    {
                        f = (f + oldLength) & PretreeMaximumCode;
                        prevLen[s] = (byte)f;
                    }
                    if (f != 0)
                    {
                        f += minimum - 1;
                        if (f > maxDepth) maxDepth = f;
                    }
                    freq[s] = f;
                }

                root = BuildNormalizedTree(nodes.AsSpan(0, Math.Max(symbolCount * 2 + 4, 4096)), freq.AsSpan(0, symbolCount), previous.AsSpan(0, 2048), symbolCount, maxDepth);
                BuildFastTable();
            }

            private static int ReadFixedPretree(ref BitReader reader, scoped Span<Node> preNodes)
            {
                int bits = reader.ReadBits(2) + 1;
                int minimum = reader.ReadBits(bits);
                reader.ReadBits(bits);
                Span<int> preFreq = stackalloc int[PretreeAlphabet];
                int maxDepth = 0;
                for (int i = 0; i < PretreeAlphabet; i++)
                {
                    int f = reader.ReadBits(bits);
                    if (f != 0)
                    {
                        f += minimum - 1;
                        if (f > maxDepth) maxDepth = f;
                    }
                    preFreq[i] = f;
                }
                int prevLen = Math.Max(32, maxDepth + 2);
                if (prevLen > 2048) throw new InvalidDataException("LZGE Huffman depth exceeds limits.");
                Span<int> prev = stackalloc int[prevLen];
                return BuildNormalizedTree(preNodes, preFreq, prev, PretreeAlphabet, maxDepth);
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            private static int ReadTreeSymbol(ref BitReader reader, scoped ReadOnlySpan<Node> treeNodes, int treeRoot, int alphabet)
            {
                int current = treeRoot;
                while (treeNodes[current].Left >= 0)
                {
                    int bit = reader.ReadBit();
                    current = bit == 0 ? treeNodes[current].Left : treeNodes[current].Right;
                    if ((uint)current >= (uint)treeNodes.Length) throw new InvalidDataException("Invalid LZGE Huffman path.");
                }
                if (current >= alphabet) throw new InvalidDataException("Invalid LZGE Huffman symbol.");
                return current;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            internal int ReadSymbol(ref BitReader reader)
            {
                if (reader.BitsInBuf < FastBits) reader.Refill();
                int idx = (int)(reader.BitBuf >> (64 - FastBits));
                int entry = fastTable[idx];
                if (entry >= 0)
                {
                    int len = entry & 31;
                    if (reader.BitsInBuf < len) throw new EndOfStreamException("The LZGE stream is truncated.");
                    reader.Consume(len);
                    return entry >> 5;
                }
                if (entry != int.MinValue && reader.BitsInBuf >= FastBits)
                {
                    reader.Consume(FastBits);
                    int current = ~entry;
                    Node[] treeNodes = nodes;
                    while (treeNodes[current].Left >= 0)
                    {
                        int bit = reader.ReadBit();
                        current = bit == 0 ? treeNodes[current].Left : treeNodes[current].Right;
                        if ((uint)current >= (uint)treeNodes.Length) throw new InvalidDataException("Invalid LZGE Huffman path.");
                    }
                    if (current >= symbolCount) throw new InvalidDataException("Invalid LZGE Huffman symbol.");
                    return current;
                }
                return ReadTreeSymbol(ref reader, nodes, root, symbolCount);
            }

            private void BuildFastTable()
            {
                int[] table = fastTable;
                Node[] treeNodes = nodes;
                Span<int> stackNode = stackalloc int[32];
                Span<int> stackCode = stackalloc int[32];
                Span<int> stackDepth = stackalloc int[32];
                int sp = 0;
                stackNode[sp] = root;
                stackCode[sp] = 0;
                stackDepth[sp] = 0;
                sp++;

                while (sp > 0)
                {
                    sp--;
                    int node = stackNode[sp];
                    int code = stackCode[sp];
                    int depth = stackDepth[sp];
                    int left = treeNodes[node].Left;
                    if (left < 0)
                    {
                        int shift = FastBits - depth;
                        int baseIdx = code << shift;
                        int count = 1 << shift;
                        int packed = node < symbolCount ? ((node << 5) | depth) : int.MinValue;
                        table.AsSpan(baseIdx, count).Fill(packed);
                    }
                    else if (depth == FastBits)
                    {
                        table[code] = ~node;
                    }
                    else
                    {
                        int nextDepth = depth + 1;
                        int right = treeNodes[node].Right;
                        if (right >= 0)
                        {
                            stackNode[sp] = right;
                            stackCode[sp] = (code << 1) | 1;
                            stackDepth[sp] = nextDepth;
                            sp++;
                        }
                        else
                        {
                            int shift = FastBits - nextDepth;
                            int baseIdx = ((code << 1) | 1) << shift;
                            table.AsSpan(baseIdx, 1 << shift).Fill(int.MinValue);
                        }
                        stackNode[sp] = left;
                        stackCode[sp] = code << 1;
                        stackDepth[sp] = nextDepth;
                        sp++;
                    }
                }
            }

            private static int BuildNormalizedTree(scoped Span<Node> treeNodes, scoped ReadOnlySpan<int> freq, scoped Span<int> previous, int alphabet, int maxDepth)
            {
                if (maxDepth >= previous.Length) throw new InvalidDataException("LZGE Huffman depth exceeds limits.");
                int clearLimit = Math.Min(previous.Length, maxDepth + 2);
                previous.Slice(0, clearLimit).Fill(-1);

                for (int i = 0; i < alphabet; i++)
                {
                    treeNodes[i].Frequency = freq[i];
                    treeNodes[i].Left = -1;
                    treeNodes[i].Right = -1;
                }

                int codes = alphabet;
                int nodeIndex = -1;
                while (true)
                {
                    int count = 0;
                    for (int current = 0; current < codes; current++)
                    {
                        int frequency = treeNodes[current].Frequency;
                        if (frequency == 0) continue;
                        if ((uint)frequency >= (uint)previous.Length) throw new InvalidDataException("LZGE Huffman depth exceeds limits.");
                        count++;
                        int prev = previous[frequency];
                        if (prev >= 0)
                        {
                            if (codes >= treeNodes.Length) throw new InvalidDataException("LZGE Huffman tree exceeds limits.");
                            nodeIndex = codes++;
                            treeNodes[nodeIndex].Frequency = frequency - 1;
                            treeNodes[nodeIndex].Left = prev;
                            treeNodes[nodeIndex].Right = current;
                            previous[frequency] = -1;
                            treeNodes[current].Frequency = 0;
                            if (treeNodes[nodeIndex].Frequency == 0) break;
                        }
                        else
                        {
                            previous[frequency] = current;
                            treeNodes[current].Frequency = 0;
                        }
                    }
                    if (count == 1)
                    {
                        if (codes >= treeNodes.Length || previous[1] < 0) throw new InvalidDataException("Invalid single-symbol LZGE Huffman tree.");
                        nodeIndex = codes;
                        treeNodes[nodeIndex].Frequency = 0;
                        treeNodes[nodeIndex].Left = previous[1];
                        treeNodes[nodeIndex].Right = -1;
                    }
                    if (nodeIndex < 0) throw new InvalidDataException("Empty LZGE Huffman tree.");
                    if (treeNodes[nodeIndex].Frequency == 0) break;
                }
                return nodeIndex;
            }
        }
    }
}
