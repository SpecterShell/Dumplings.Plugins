// SPDX-License-Identifier: Apache-2.0
using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;

namespace Dumplings.InstallerInfrastructure
{
    /// <summary>Read-only streaming view that applies the InstallShield nibble/XOR transform.</summary>
    public sealed class InstallShieldDecodedStream : Stream
    {
        private static readonly byte[] NibbleSwap = BuildNibbleSwapTable();
        private readonly Stream source;
        private readonly long blockSize;
        private readonly byte[] keyNot;
        private readonly bool streamMode;
        private readonly bool leaveOpen;
        private readonly bool requireDecoderEnd;
        private long position;

        private static byte[] BuildNibbleSwapTable()
        {
            var table = new byte[256];
            for (int index = 0; index < 256; index++)
                table[index] = (byte)(((index << 4) | (index >> 4)) & 0xff);
            return table;
        }

        public InstallShieldDecodedStream(Stream source, long blockSize, byte[] seed, byte[] magic, bool streamMode, bool leaveOpen)
            : this(source, blockSize, seed, magic, streamMode, leaveOpen, false) { }

        public InstallShieldDecodedStream(Stream source, long blockSize, byte[] seed, byte[] magic, bool streamMode, bool leaveOpen, bool requireDecoderEnd)
        {
            this.source = source ?? throw new ArgumentNullException(nameof(source));
            if (!source.CanRead) throw new ArgumentException("The source stream must be readable.", nameof(source));
            if (blockSize <= 0) throw new ArgumentOutOfRangeException(nameof(blockSize));
            if (seed == null || seed.Length == 0) throw new ArgumentException("A decode seed is required.", nameof(seed));
            if (magic == null || magic.Length == 0) throw new ArgumentException("A decode magic sequence is required.", nameof(magic));

            this.blockSize = blockSize;
            this.streamMode = streamMode;
            this.leaveOpen = leaveOpen;
            this.requireDecoderEnd = requireDecoderEnd;
            position = source.CanSeek ? source.Position : 0;
            // ~(key ^ swapped) == (~key) ^ swapped, so precomputing ~key removes a bitwise NOT per byte.
            keyNot = new byte[seed.Length];
            for (int index = 0; index < seed.Length; index++)
                keyNot[index] = (byte)(~(seed[index] ^ magic[index % magic.Length]) & 0xff);
        }

        public override bool CanRead => true;
        public override bool CanSeek => source.CanSeek;
        public override bool CanWrite => false;
        public override long Length => source.Length;
        public override long Position
        {
            get => source.CanSeek ? source.Position : position;
            set
            {
                if (!source.CanSeek) throw new NotSupportedException();
                source.Position = value;
                position = value;
            }
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            if (buffer == null) throw new ArgumentNullException(nameof(buffer));
            if (offset < 0 || count < 0 || offset > buffer.Length - count) throw new ArgumentOutOfRangeException(nameof(count));
            return Read(buffer.AsSpan(offset, count));
        }

        public override int Read(Span<byte> buffer)
        {
            long start = Position;
            int read = source.Read(buffer);
            // A zlib member must reach its own end marker, not the end of its input range.
            if (requireDecoderEnd && !buffer.IsEmpty && read == 0)
                throw new EndOfStreamException("The InstallShield zlib member ended before its decoder finished.");
            if (read > 0)
            {
                TransformInPlace(buffer.Slice(0, read), start);
                position = start + read;
            }
            return read;
        }

        private void TransformInPlace(Span<byte> span, long start)
        {
            var swap = NibbleSwap;
            var key = keyNot;
            int keyLength = key.Length;
            long blkSize = blockSize;
            bool isStream = streamMode;
            int done = 0;
            int total = span.Length;
            Span<byte> keyTile = keyLength <= 64 ? stackalloc byte[keyLength + 32] : Span<byte>.Empty;
            if (!keyTile.IsEmpty)
            {
                for (int t = 0; t < keyTile.Length; t++) keyTile[t] = key[t % keyLength];
            }
            while (done < total)
            {
                long absolute = start + done;
                long blockOffset = absolute % blkSize;
                long blockStart = absolute - blockOffset;
                long keyOffset = isStream ? (blockStart & 1023L) : 0L;
                int keyIndex = (int)((blockOffset + keyOffset) % keyLength);
                int blockLength = (int)Math.Min(total - done, blkSize - blockOffset);
                var slice = span.Slice(done, blockLength);
                int index = 0;
                if (!keyTile.IsEmpty && blockLength >= 16)
                {
                    ref byte sliceRef = ref MemoryMarshal.GetReference(slice);
                    ref byte tileRef = ref MemoryMarshal.GetReference(keyTile);
                    if (Vector256.IsHardwareAccelerated && blockLength >= 32)
                    {
                        Vector256<byte> highMask = Vector256.Create((byte)0xF0);
                        Vector256<byte> lowMask = Vector256.Create((byte)0x0F);
                        int limit32 = blockLength - 32;
                        for (; index <= limit32; index += 32)
                        {
                            Vector256<byte> v = Vector256.LoadUnsafe(ref sliceRef, (nuint)index);
                            Vector256<byte> k = Vector256.LoadUnsafe(ref tileRef, (nuint)keyIndex);
                            Vector256<ushort> u = v.AsUInt16();
                            Vector256<byte> swapped = ((u << 4).AsByte() & highMask) | ((u >> 4).AsByte() & lowMask);
                            Vector256.StoreUnsafe(swapped ^ k, ref sliceRef, (nuint)index);
                            keyIndex += 32;
                            if (keyIndex >= keyLength) keyIndex %= keyLength;
                        }
                    }
                    if (Vector128.IsHardwareAccelerated && blockLength - index >= 16)
                    {
                        Vector128<byte> highMask = Vector128.Create((byte)0xF0);
                        Vector128<byte> lowMask = Vector128.Create((byte)0x0F);
                        int limit16 = blockLength - 16;
                        for (; index <= limit16; index += 16)
                        {
                            Vector128<byte> v = Vector128.LoadUnsafe(ref sliceRef, (nuint)index);
                            Vector128<byte> k = Vector128.LoadUnsafe(ref tileRef, (nuint)keyIndex);
                            Vector128<ushort> u = v.AsUInt16();
                            Vector128<byte> swapped = ((u << 4).AsByte() & highMask) | ((u >> 4).AsByte() & lowMask);
                            Vector128.StoreUnsafe(swapped ^ k, ref sliceRef, (nuint)index);
                            keyIndex += 16;
                            if (keyIndex >= keyLength) keyIndex %= keyLength;
                        }
                    }
                }
                for (; index < slice.Length; index++)
                {
                    slice[index] = (byte)(swap[slice[index]] ^ key[keyIndex]);
                    if (++keyIndex == keyLength) keyIndex = 0;
                }
                done += blockLength;
            }
        }

        public override long Seek(long offset, SeekOrigin origin)
        {
            if (!source.CanSeek) throw new NotSupportedException();
            position = source.Seek(offset, origin);
            return position;
        }

        public override void Flush() { }
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            if (disposing && !leaveOpen) source.Dispose();
            base.Dispose(disposing);
        }
    }
}
