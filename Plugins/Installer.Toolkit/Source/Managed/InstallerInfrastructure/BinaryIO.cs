// SPDX-License-Identifier: MIT
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using ArmCrc32 = System.Runtime.Intrinsics.Arm.Crc32;

namespace Dumplings.InstallerInfrastructure
{
    /// <summary>A cumulative parser-read limit, distinct from malformed input or transport failure.</summary>
    public sealed class ReadBudgetExceededException : IOException
    {
        public long MaximumReadBytes { get; }
        public long BytesRead { get; }
        public long RequestedBytes { get; }
        public ReadBudgetExceededException(long maximumReadBytes, long bytesRead, long requestedBytes)
            : this(maximumReadBytes, bytesRead, requestedBytes, "The bounded stream read budget was exhausted.") { }
        public ReadBudgetExceededException(long maximumReadBytes, long bytesRead, long requestedBytes, string message)
            : base(message)
        {
            MaximumReadBytes = maximumReadBytes;
            BytesRead = bytesRead;
            RequestedBytes = requestedBytes;
        }
    }

    public sealed class BoundedReadStream : Stream
    {
        private readonly Stream source;
        private readonly long start;
        private readonly long length;
        private readonly bool leaveOpen;
        private readonly long maximumReadBytes;
        private long position;
        private bool disposed;

        /// <summary>Cumulative logical source bytes, including rereads of the same range.</summary>
        public long BytesRead { get; private set; }
        public long MaximumReadBytes => maximumReadBytes;

        public BoundedReadStream(Stream source, long offset, long length, bool leaveOpen)
            : this(source, offset, length, leaveOpen, long.MaxValue) { }

        public BoundedReadStream(Stream source, long offset, long length, bool leaveOpen, long maximumReadBytes)
        {
            this.source = source ?? throw new ArgumentNullException(nameof(source));
            if (!source.CanRead || !source.CanSeek) throw new ArgumentException("The source stream must be readable and seekable.", nameof(source));
            if (offset < 0 || length < 0 || offset > source.Length || length > source.Length - offset) throw new ArgumentOutOfRangeException(nameof(length));
            if (maximumReadBytes < 1) throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));
            start = offset;
            this.length = length;
            this.leaveOpen = leaveOpen;
            this.maximumReadBytes = maximumReadBytes;
        }

        public override bool CanRead => !disposed && source.CanRead;
        public override bool CanSeek => !disposed && source.CanSeek;
        public override bool CanWrite => false;
        public override long Length { get { EnsureOpen(); return length; } }
        public override long Position { get { EnsureOpen(); return position; } set => Seek(value, SeekOrigin.Begin); }
        public override void Flush() { }

        public override int Read(byte[] buffer, int offset, int count)
        {
            if (buffer == null) throw new ArgumentNullException(nameof(buffer));
            if (offset < 0 || count < 0 || offset > buffer.Length || count > buffer.Length - offset) throw new ArgumentOutOfRangeException(nameof(count));
            int requested = PrepareRead(count);
            if (requested == 0) return 0;
            int read = source.Read(buffer, offset, requested);
            position += read;
            BytesRead += read;
            return read;
        }

        public override int Read(Span<byte> buffer)
        {
            int requested = PrepareRead(buffer.Length);
            if (requested == 0) return 0;
            int read = source.Read(buffer.Slice(0, requested));
            position += read;
            BytesRead += read;
            return read;
        }

        private int PrepareRead(int count)
        {
            EnsureOpen();
            if (position >= length || count == 0) return 0;
            int requested = (int)Math.Min(count, length - position);
            // Charge every source read, not just distinct offsets. Cached HTTP reads
            // still consume parser work and must not bypass the logical budget.
            if (requested > maximumReadBytes - BytesRead) throw new ReadBudgetExceededException(maximumReadBytes, BytesRead, requested);
            long target = start + position;
            if (source.Position != target) source.Position = target;
            return requested;
        }

        public override int ReadByte()
        {
            Span<byte> value = stackalloc byte[1];
            return Read(value) == 0 ? -1 : value[0];
        }

        public override long Seek(long offset, SeekOrigin origin)
        {
            EnsureOpen();
            long candidate = origin switch
            {
                SeekOrigin.Begin => offset,
                SeekOrigin.Current => position + offset,
                SeekOrigin.End => length + offset,
                _ => throw new ArgumentOutOfRangeException(nameof(origin))
            };
            if (candidate < 0 || candidate > length) throw new IOException("The seek target is outside the bounded stream.");
            position = candidate;
            return position;
        }

        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        protected override void Dispose(bool disposing)
        {
            if (!disposed && disposing && !leaveOpen) source.Dispose();
            disposed = true;
            base.Dispose(disposing);
        }

        private void EnsureOpen()
        {
            if (disposed) throw new ObjectDisposedException(nameof(BoundedReadStream));
        }
    }

    // Some third-party decoder APIs do not expose leave-open ownership. Wrap a caller-owned stream
    // so disposing the decoder releases its own state without closing the underlying source.
    public sealed class NonDisposingStream : Stream
    {
        private readonly Stream source;

        public NonDisposingStream(Stream source)
        {
            this.source = source ?? throw new ArgumentNullException(nameof(source));
        }

        public override bool CanRead => source.CanRead;
        public override bool CanSeek => source.CanSeek;
        public override bool CanWrite => source.CanWrite;
        public override long Length => source.Length;
        public override long Position { get => source.Position; set => source.Position = value; }
        public override void Flush() => source.Flush();
        public override int Read(byte[] buffer, int offset, int count) => source.Read(buffer, offset, count);
        public override int Read(Span<byte> buffer) => source.Read(buffer);
        public override long Seek(long offset, SeekOrigin origin) => source.Seek(offset, origin);
        public override void SetLength(long value) => source.SetLength(value);
        public override void Write(byte[] buffer, int offset, int count) => source.Write(buffer, offset, count);
        public override void Write(ReadOnlySpan<byte> buffer) => source.Write(buffer);

        protected override void Dispose(bool disposing)
        {
            // Ownership remains with the caller by design.
            base.Dispose(disposing);
        }
    }

    public sealed class SeekableStreamContext : IDisposable
    {
        private readonly bool ownsStream;
        private bool disposed;
        public Stream Stream { get; }
        public long Length => Stream.Length;
        public string TemporaryPath { get; }

        private SeekableStreamContext(Stream stream, bool ownsStream, string temporaryPath)
        {
            Stream = stream;
            this.ownsStream = ownsStream;
            TemporaryPath = temporaryPath;
        }

        public static SeekableStreamContext Create(Stream source, long maximumBytes, long memoryThresholdBytes)
        {
            if (source == null) throw new ArgumentNullException(nameof(source));
            if (!source.CanRead) throw new ArgumentException("The source stream must be readable.", nameof(source));
            if (maximumBytes < 1) throw new ArgumentOutOfRangeException(nameof(maximumBytes));
            if (memoryThresholdBytes < 0) throw new ArgumentOutOfRangeException(nameof(memoryThresholdBytes));
            memoryThresholdBytes = Math.Min(memoryThresholdBytes, maximumBytes);
            if (source.CanSeek)
            {
                long remaining = source.Length - source.Position;
                if (remaining > maximumBytes) throw new InvalidDataException($"The stream exceeds the {maximumBytes}-byte spool limit.");
                return new SeekableStreamContext(new BoundedReadStream(source, source.Position, remaining, true), true, null);
            }

            int chunkSize = (int)Math.Min(BinaryIO.DefaultCopyBufferBytes, Math.Max(4096L, maximumBytes));
            MemoryStream memory = new MemoryStream();
            FileStream file = null;
            string path = null;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(chunkSize);
            long total = 0;
            try
            {
                int read;
                while ((read = source.Read(buffer, 0, Math.Min(buffer.Length, chunkSize))) > 0)
                {
                    total += read;
                    if (total > maximumBytes) throw new InvalidDataException($"The stream exceeds the {maximumBytes}-byte spool limit.");
                    if (file == null && total > memoryThresholdBytes)
                    {
                        path = Path.Combine(Path.GetTempPath(), $"Dumplings-Seekable-{Guid.NewGuid():N}.tmp");
                        file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.Read);
                        memory.Position = 0;
                        memory.CopyTo(file);
                        memory.Dispose();
                        memory = null;
                    }
                    (file ?? (Stream)memory).Write(buffer, 0, read);
                }
                Stream result = file ?? (Stream)memory;
                result.Position = 0;
                return new SeekableStreamContext(result, true, path);
            }
            catch
            {
                file?.Dispose();
                memory?.Dispose();
                if (path != null) try { File.Delete(path); } catch { }
                throw;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        public void Dispose()
        {
            if (disposed) return;
            disposed = true;
            if (ownsStream) Stream.Dispose();
            if (TemporaryPath != null) try { File.Delete(TemporaryPath); } catch { }
        }
    }

    public sealed class Crc32Result
    {
        public uint Checksum { get; }
        public long Length { get; }

        public Crc32Result(uint checksum, long length)
        {
            Checksum = checksum;
            Length = length;
        }
    }

    public sealed class Crc32ProbeResult
    {
        public bool Completed { get; }
        public bool ExceededLimit { get; }
        public uint Checksum { get; }
        public long BytesRead { get; }
        public long ChargedBytes { get; }
        public string ErrorMessage { get; }

        public Crc32ProbeResult(bool completed, bool exceededLimit, uint checksum, long bytesRead, long chargedBytes, string errorMessage)
        {
            Completed = completed;
            ExceededLimit = exceededLimit;
            Checksum = checksum;
            BytesRead = bytesRead;
            ChargedBytes = chargedBytes;
            ErrorMessage = errorMessage;
        }
    }

    public static class BinaryIO
    {
        private static readonly uint[] CrcTables = CreateSlicingBy8CrcTables();
        private static int defaultCopyBufferBytes = 1024 * 1024;

        /// <summary>Default pooled streaming buffer size (bytes), configurable from plugin settings.</summary>
        public static int DefaultCopyBufferBytes
        {
            get => defaultCopyBufferBytes;
            set
            {
                if (value < 4096 || value > 16 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(value));
                defaultCopyBufferBytes = value;
            }
        }

        // Read directly from caller-owned storage. Slicing allocates no temporary byte array and
        // subtraction-based bounds remain safe even when the supplied offset is Int64.MaxValue.
        public static object ReadInteger(byte[] bytes, long offset, int size, bool bigEndian, bool signed)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            if (size != 1 && size != 2 && size != 4 && size != 8) throw new ArgumentOutOfRangeException(nameof(size));
            if (offset < 0 || offset > bytes.LongLength - size) throw new EndOfStreamException("Binary integer read is outside the buffer.");
            return DecodeInteger(bytes.AsSpan((int)offset, size), size, bigEndian, signed);
        }

        public static object ReadInteger(Stream stream, long offset, int size, bool bigEndian, bool signed, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The stream must be readable and seekable.", nameof(stream));
            if (size != 1 && size != 2 && size != 4 && size != 8) throw new ArgumentOutOfRangeException(nameof(size));
            if (offset < 0 || offset > stream.Length - size) throw new EndOfStreamException("The requested binary range is outside the stream.");
            long original = stream.Position;
            Span<byte> data = stackalloc byte[8];
            Span<byte> slice = data.Slice(0, size);
            try
            {
                if (stream.Position != offset) stream.Position = offset;
                int total = 0;
                while (total < size)
                {
                    int read = stream.Read(slice.Slice(total));
                    if (read <= 0) throw new EndOfStreamException($"Unexpected end of stream at offset {offset + total}.");
                    total += read;
                }
                return DecodeInteger(slice, size, bigEndian, signed);
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }

        public static object ReadSequentialInteger(Stream stream, int size, bool bigEndian, bool signed)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead) throw new ArgumentException("The stream must be readable.", nameof(stream));
            if (size != 1 && size != 2 && size != 4 && size != 8) throw new ArgumentOutOfRangeException(nameof(size));
            Span<byte> data = stackalloc byte[8];
            Span<byte> slice = data.Slice(0, size);
            int total = 0;
            while (total < size)
            {
                int read = stream.Read(slice.Slice(total));
                if (read <= 0) throw new EndOfStreamException("Unexpected end of stream while reading an integer.");
                total += read;
            }
            return DecodeInteger(slice, size, bigEndian, signed);
        }

        private static object DecodeInteger(ReadOnlySpan<byte> data, int size, bool bigEndian, bool signed)
        {
            // Return each CLR type separately. Numeric conditional expressions
            // can widen values or change signedness before boxing.
            switch (size)
            {
                case 1:
                    if (signed) return unchecked((sbyte)data[0]);
                    return data[0];
                case 2:
                    if (signed) return bigEndian ? BinaryPrimitives.ReadInt16BigEndian(data) : BinaryPrimitives.ReadInt16LittleEndian(data);
                    return bigEndian ? BinaryPrimitives.ReadUInt16BigEndian(data) : BinaryPrimitives.ReadUInt16LittleEndian(data);
                case 4:
                    if (signed) return bigEndian ? BinaryPrimitives.ReadInt32BigEndian(data) : BinaryPrimitives.ReadInt32LittleEndian(data);
                    return bigEndian ? BinaryPrimitives.ReadUInt32BigEndian(data) : BinaryPrimitives.ReadUInt32LittleEndian(data);
                default:
                    if (signed) return bigEndian ? BinaryPrimitives.ReadInt64BigEndian(data) : BinaryPrimitives.ReadInt64LittleEndian(data);
                    return bigEndian ? BinaryPrimitives.ReadUInt64BigEndian(data) : BinaryPrimitives.ReadUInt64LittleEndian(data);
            }
        }

        public static byte[] ReadExactly(Stream stream, long offset, int count, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The stream must be readable and seekable.", nameof(stream));
            if (offset < 0 || count < 0 || offset > stream.Length || count > stream.Length - offset) throw new EndOfStreamException("The requested binary range is outside the stream.");
            if (count == 0) return Array.Empty<byte>();
            long original = stream.Position;
            byte[] result = new byte[count];
            try
            {
                if (stream.Position != offset) stream.Position = offset;
                int total = 0;
                while (total < count)
                {
                    int read = stream.Read(result, total, count - total);
                    if (read <= 0) throw new EndOfStreamException($"Unexpected end of stream at offset {offset + total}.");
                    total += read;
                }
                return result;
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }

        public static void ReadExactlyInto(Stream stream, long offset, Span<byte> destination, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The stream must be readable and seekable.", nameof(stream));
            if (offset < 0 || offset > stream.Length || destination.Length > stream.Length - offset)
                throw new EndOfStreamException("The requested binary range is outside the stream.");
            if (destination.IsEmpty) return;
            long original = stream.Position;
            try
            {
                if (stream.Position != offset) stream.Position = offset;
                int total = 0;
                while (total < destination.Length)
                {
                    int read = stream.Read(destination.Slice(total));
                    if (read <= 0) throw new EndOfStreamException($"Unexpected end of stream at offset {offset + total}.");
                    total += read;
                }
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }

        public static long CopyBounded(Stream source, Stream destination, long maximumBytes, long expectedBytes)
        {
            if (source == null) throw new ArgumentNullException(nameof(source));
            if (destination == null) throw new ArgumentNullException(nameof(destination));
            if (!source.CanRead || !destination.CanWrite) throw new ArgumentException("Source must be readable and destination must be writable.");
            if (maximumBytes < 0 || expectedBytes < -1 || expectedBytes > maximumBytes) throw new ArgumentOutOfRangeException(nameof(maximumBytes));
            if (expectedBytes == 0) return 0;
            int rentSize = (int)Math.Min(defaultCopyBufferBytes, expectedBytes > 0 ? Math.Max(4096L, expectedBytes) : Math.Max(4096L, Math.Min(maximumBytes + 1, defaultCopyBufferBytes)));
            byte[] buffer = ArrayPool<byte>.Shared.Rent(rentSize);
            long total = 0;
            try
            {
                int maxChunk = Math.Min(buffer.Length, defaultCopyBufferBytes);
                while (expectedBytes < 0 || total < expectedBytes)
                {
                    int request = (int)Math.Min(maxChunk, expectedBytes < 0 ? maximumBytes - total + 1 : expectedBytes - total);
                    if (request <= 0)
                    {
                        if (expectedBytes < 0 && source.ReadByte() >= 0) throw new InvalidDataException($"The stream exceeds the {maximumBytes}-byte limit.");
                        break;
                    }
                    int read = source.Read(buffer, 0, request);
                    if (read <= 0)
                    {
                        if (expectedBytes >= 0) throw new EndOfStreamException($"The stream ended after {total} bytes; expected {expectedBytes}.");
                        break;
                    }
                    total += read;
                    if (total > maximumBytes) throw new InvalidDataException($"The stream exceeds the {maximumBytes}-byte limit.");
                    destination.Write(buffer, 0, read);
                }
            }
            finally { ArrayPool<byte>.Shared.Return(buffer); }
            return total;
        }

        public static byte[] ReadBounded(Stream source, int maximumBytes, long expectedBytes)
        {
            if (source == null) throw new ArgumentNullException(nameof(source));
            if (!source.CanRead) throw new ArgumentException("The source stream must be readable.", nameof(source));
            if (maximumBytes < 0 || expectedBytes < -1 || expectedBytes > maximumBytes || expectedBytes > int.MaxValue) throw new ArgumentOutOfRangeException(nameof(maximumBytes));
            if (expectedBytes >= 0)
            {
                byte[] result = expectedBytes == 0 ? Array.Empty<byte>() : new byte[(int)expectedBytes];
                int total = 0;
                while (total < result.Length)
                {
                    int read = source.Read(result, total, result.Length - total);
                    if (read <= 0) throw new EndOfStreamException($"The stream ended after {total} bytes; expected {expectedBytes}.");
                    total += read;
                }
                if (source.ReadByte() >= 0) throw new InvalidDataException($"The stream exceeds its declared {expectedBytes}-byte length.");
                return result;
            }

            // The decoded size is unknown. Rent pooled segments until EOF to avoid
            // allocating twice the decoded size on the managed heap.
            var segments = new List<(byte[] Buffer, int Used)>();
            int length = 0, nextSize = 4096;
            try
            {
                while (length < maximumBytes)
                {
                    int target = Math.Min(nextSize, maximumBytes - length);
                    byte[] segment = ArrayPool<byte>.Shared.Rent(target);
                    int used = 0;
                    try
                    {
                        while (used < target)
                        {
                            int read = source.Read(segment, used, target - used);
                            if (read == 0) break;
                            used += read;
                        }
                    }
                    catch
                    {
                        ArrayPool<byte>.Shared.Return(segment);
                        throw;
                    }
                    if (used != 0) segments.Add((segment, used));
                    else ArrayPool<byte>.Shared.Return(segment);
                    length += used;
                    if (used < target) break;
                    nextSize = Math.Min(nextSize * 2, 256 * 1024);
                }
                if (length == maximumBytes && source.ReadByte() >= 0)
                    throw new InvalidDataException($"The stream exceeds the {maximumBytes}-byte limit.");
                if (length == 0) return Array.Empty<byte>();
                byte[] bytes = new byte[length];
                int offset = 0;
                for (int i = 0; i < segments.Count; i++)
                {
                    var (segment, used) = segments[i];
                    Buffer.BlockCopy(segment, 0, bytes, offset, used);
                    offset += used;
                }
                return bytes;
            }
            finally
            {
                for (int i = 0; i < segments.Count; i++)
                    ArrayPool<byte>.Shared.Return(segments[i].Buffer);
            }
        }

        public static long CopyXor(Stream source, Stream destination, byte key, long expectedBytes)
        {
            if (source == null) throw new ArgumentNullException(nameof(source));
            if (destination == null) throw new ArgumentNullException(nameof(destination));
            if (!source.CanRead || !destination.CanWrite) throw new ArgumentException("Source must be readable and destination must be writable.");
            if (expectedBytes < 0) throw new ArgumentOutOfRangeException(nameof(expectedBytes));
            if (expectedBytes == 0) return 0;
            int rentSize = (int)Math.Min(defaultCopyBufferBytes, Math.Max(4096L, expectedBytes));
            byte[] buffer = ArrayPool<byte>.Shared.Rent(rentSize);
            long total = 0;
            try
            {
                int maxChunk = Math.Min(buffer.Length, defaultCopyBufferBytes);
                while (total < expectedBytes)
                {
                    int request = (int)Math.Min(maxChunk, expectedBytes - total);
                    int read = source.Read(buffer, 0, request);
                    if (read <= 0) throw new EndOfStreamException($"The stream ended after {total} bytes; expected {expectedBytes}.");
                    if (key != 0) XorInPlace(buffer.AsSpan(0, read), key);
                    destination.Write(buffer, 0, read);
                    total += read;
                }
            }
            finally { ArrayPool<byte>.Shared.Return(buffer); }
            return total;
        }

        /// <summary>Active hardware-accelerated or scalar IEEE CRC-32 backend.</summary>
        public static string ActiveCrc32Backend =>
            Pclmulqdq.IsSupported && Sse41.IsSupported ? "Pclmulqdq" :
            ArmCrc32.IsSupported ? "ArmCrc32" : "Scalar";

        /// <summary>XOR every byte in <paramref name="span"/> with <paramref name="key"/> using AVX2/SSE2/NEON vectors when available.</summary>
        public static void XorInPlace(Span<byte> span, byte key)
        {
            if (key == 0 || span.IsEmpty) return;
            int i = 0;
            int length = span.Length;
            ref byte start = ref MemoryMarshal.GetReference(span);
            if (Vector256.IsHardwareAccelerated && length >= Vector256<byte>.Count)
            {
                Vector256<byte> mask = Vector256.Create(key);
                int limit = length - Vector256<byte>.Count;
                for (; i <= limit; i += Vector256<byte>.Count)
                {
                    Vector256<byte> chunk = Vector256.LoadUnsafe(ref start, (nuint)i);
                    Vector256.StoreUnsafe(chunk ^ mask, ref start, (nuint)i);
                }
            }
            if (Vector128.IsHardwareAccelerated && length - i >= Vector128<byte>.Count)
            {
                Vector128<byte> mask = Vector128.Create(key);
                int limit = length - Vector128<byte>.Count;
                for (; i <= limit; i += Vector128<byte>.Count)
                {
                    Vector128<byte> chunk = Vector128.LoadUnsafe(ref start, (nuint)i);
                    Vector128.StoreUnsafe(chunk ^ mask, ref start, (nuint)i);
                }
            }
            for (; i < length; i++) Unsafe.Add(ref start, i) ^= key;
        }

        /// <summary>Scalar reference implementation of <see cref="XorInPlace"/> for parity tests.</summary>
        public static void XorInPlaceScalar(Span<byte> span, byte key)
        {
            if (key == 0) return;
            for (int i = 0; i < span.Length; i++) span[i] ^= key;
        }

        /// <summary>
        /// Swap high and low nibbles of every byte in <paramref name="span"/> and XOR with <paramref name="key"/>
        /// using portable Vector256/Vector128 bit shifts (AVX2 on x64, SSE2/NEON on 128-bit targets).
        /// </summary>
        public static void NibbleSwapXorInPlace(Span<byte> span, byte key)
        {
            if (span.IsEmpty) return;
            int i = 0;
            int length = span.Length;
            ref byte start = ref MemoryMarshal.GetReference(span);
            if (Vector256.IsHardwareAccelerated && length >= Vector256<byte>.Count)
            {
                Vector256<byte> highMask = Vector256.Create((byte)0xF0);
                Vector256<byte> lowMask = Vector256.Create((byte)0x0F);
                Vector256<byte> keyMask = Vector256.Create(key);
                int limit = length - Vector256<byte>.Count;
                for (; i <= limit; i += Vector256<byte>.Count)
                {
                    Vector256<byte> v = Vector256.LoadUnsafe(ref start, (nuint)i);
                    Vector256<ushort> u = v.AsUInt16();
                    Vector256<byte> swapped = ((u << 4).AsByte() & highMask) | ((u >> 4).AsByte() & lowMask);
                    Vector256.StoreUnsafe(swapped ^ keyMask, ref start, (nuint)i);
                }
            }
            if (Vector128.IsHardwareAccelerated && length - i >= Vector128<byte>.Count)
            {
                Vector128<byte> highMask = Vector128.Create((byte)0xF0);
                Vector128<byte> lowMask = Vector128.Create((byte)0x0F);
                Vector128<byte> keyMask = Vector128.Create(key);
                int limit = length - Vector128<byte>.Count;
                for (; i <= limit; i += Vector128<byte>.Count)
                {
                    Vector128<byte> v = Vector128.LoadUnsafe(ref start, (nuint)i);
                    Vector128<ushort> u = v.AsUInt16();
                    Vector128<byte> swapped = ((u << 4).AsByte() & highMask) | ((u >> 4).AsByte() & lowMask);
                    Vector128.StoreUnsafe(swapped ^ keyMask, ref start, (nuint)i);
                }
            }
            for (; i < length; i++)
            {
                byte b = Unsafe.Add(ref start, i);
                Unsafe.Add(ref start, i) = (byte)(((b << 4) | (b >> 4)) ^ key);
            }
        }

        /// <summary>Scalar reference implementation of <see cref="NibbleSwapXorInPlace"/> for parity tests.</summary>
        public static void NibbleSwapXorInPlaceScalar(Span<byte> span, byte key)
        {
            for (int i = 0; i < span.Length; i++)
            {
                byte b = span[i];
                span[i] = (byte)(((b << 4) | (b >> 4)) ^ key);
            }
        }

        /// <summary>
        /// Swap nibbles of every byte in <paramref name="span"/> and XOR with a repeating key starting at <paramref name="keyOffset"/>.
        /// Tiles short keys up to 32/16 bytes to process with Vector256/Vector128 without lookup-table misses.
        /// </summary>
        public static void NibbleSwapXorRepeatingKeyInPlace(Span<byte> span, ReadOnlySpan<byte> key, long keyOffset = 0)
        {
            if (span.IsEmpty || key.IsEmpty) return;
            int keyLen = key.Length;
            int kPos = (int)(keyOffset % keyLen);
            if (kPos < 0) kPos += keyLen;
            int i = 0;
            int length = span.Length;
            ref byte start = ref MemoryMarshal.GetReference(span);

            // Fast vectorized path when keyLen is small enough to tile across a 32-byte or 16-byte register (up to 64B keys).
            if (length >= 32 && keyLen <= 64)
            {
                // Build a cyclic tile of length keyLen + 32 so any phase offset can load a full Vector256/Vector128 directly.
                int tileLen = keyLen + 32;
                Span<byte> tile = stackalloc byte[96];
                for (int t = 0; t < tileLen; t++) tile[t] = key[t % keyLen];
                ref byte tileRef = ref MemoryMarshal.GetReference(tile);

                if (Vector256.IsHardwareAccelerated)
                {
                    Vector256<byte> highMask = Vector256.Create((byte)0xF0);
                    Vector256<byte> lowMask = Vector256.Create((byte)0x0F);
                    int limit = length - 32;
                    for (; i <= limit; i += 32)
                    {
                        Vector256<byte> v = Vector256.LoadUnsafe(ref start, (nuint)i);
                        Vector256<byte> k = Vector256.LoadUnsafe(ref tileRef, (nuint)kPos);
                        Vector256<ushort> u = v.AsUInt16();
                        Vector256<byte> swapped = ((u << 4).AsByte() & highMask) | ((u >> 4).AsByte() & lowMask);
                        Vector256.StoreUnsafe(swapped ^ k, ref start, (nuint)i);
                        kPos += 32;
                        if (kPos >= keyLen) kPos %= keyLen;
                    }
                }
                if (Vector128.IsHardwareAccelerated && length - i >= 16)
                {
                    Vector128<byte> highMask = Vector128.Create((byte)0xF0);
                    Vector128<byte> lowMask = Vector128.Create((byte)0x0F);
                    int limit = length - 16;
                    for (; i <= limit; i += 16)
                    {
                        Vector128<byte> v = Vector128.LoadUnsafe(ref start, (nuint)i);
                        Vector128<byte> k = Vector128.LoadUnsafe(ref tileRef, (nuint)kPos);
                        Vector128<ushort> u = v.AsUInt16();
                        Vector128<byte> swapped = ((u << 4).AsByte() & highMask) | ((u >> 4).AsByte() & lowMask);
                        Vector128.StoreUnsafe(swapped ^ k, ref start, (nuint)i);
                        kPos += 16;
                        if (kPos >= keyLen) kPos %= keyLen;
                    }
                }
            }
            for (; i < length; i++)
            {
                byte b = Unsafe.Add(ref start, i);
                Unsafe.Add(ref start, i) = (byte)(((b << 4) | (b >> 4)) ^ key[kPos]);
                if (++kPos == keyLen) kPos = 0;
            }
        }

        public static bool SequenceEqual(byte[] left, byte[] right)
        {
            if (ReferenceEquals(left, right)) return true;
            if (left == null || right == null) return false;
            return left.AsSpan().SequenceEqual(right);
        }

        public static uint Crc32(byte[] bytes)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            return Crc32(bytes, 0, bytes.Length);
        }

        public static uint Crc32(byte[] bytes, int offset, int count)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            if (offset < 0 || count < 0 || offset > bytes.Length || count > bytes.Length - offset) throw new ArgumentOutOfRangeException(nameof(count));
            return UpdateCrc32(uint.MaxValue, bytes.AsSpan(offset, count)) ^ uint.MaxValue;
        }

        public static uint Crc32Scalar(byte[] bytes, int offset, int count)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            if (offset < 0 || count < 0 || offset > bytes.Length || count > bytes.Length - offset) throw new ArgumentOutOfRangeException(nameof(count));
            return UpdateCrc32Scalar(uint.MaxValue, bytes.AsSpan(offset, count)) ^ uint.MaxValue;
        }

        public static uint Crc32(Stream stream, bool restorePosition, long maximumBytes)
        {
            return Crc32(stream, restorePosition, maximumBytes, null);
        }

        public static uint Crc32(Stream stream, bool restorePosition, long maximumBytes, byte[] suffix)
        {
            return Crc32WithLength(stream, restorePosition, maximumBytes, suffix).Checksum;
        }

        public static Crc32Result Crc32WithLength(Stream stream, bool restorePosition, long maximumBytes, byte[] suffix)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead) throw new ArgumentException("The stream must be readable.", nameof(stream));
            if (maximumBytes < 0) throw new ArgumentOutOfRangeException(nameof(maximumBytes));
            long original = stream.CanSeek ? stream.Position : 0;
            uint crc = uint.MaxValue;
            long total = 0;
            int chunkSize = defaultCopyBufferBytes;
            if (stream.CanSeek)
            {
                long remaining = Math.Max(0, stream.Length - original);
                if (remaining < chunkSize) chunkSize = (int)Math.Max(4096L, remaining);
            }
            byte[] buffer = ArrayPool<byte>.Shared.Rent(chunkSize);
            try
            {
                int maxRead = Math.Min(buffer.Length, chunkSize);
                int read;
                while ((read = stream.Read(buffer, 0, maxRead)) > 0)
                {
                    total += read;
                    if (total > maximumBytes) throw new InvalidDataException($"The stream exceeds the {maximumBytes}-byte CRC limit.");
                    crc = UpdateCrc32(crc, buffer.AsSpan(0, read));
                }
                if (suffix != null && suffix.Length > 0)
                    crc = UpdateCrc32(crc, suffix);
                return new Crc32Result(crc ^ uint.MaxValue, total + (suffix?.Length ?? 0));
            }
            finally
            {
                if (restorePosition && stream.CanSeek && stream.Position != original) stream.Position = original;
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        public static Crc32ProbeResult TryMeasureCrc32(Stream stream, long maximumBytes)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead) throw new ArgumentException("The stream must be readable.", nameof(stream));
            if (maximumBytes < 0) throw new ArgumentOutOfRangeException(nameof(maximumBytes));

            uint crc = uint.MaxValue;
            long total = 0;
            int lastReadAttempt = 0;
            int chunkSize = (int)Math.Min(defaultCopyBufferBytes, Math.Max(4096L, Math.Min(maximumBytes, (long)defaultCopyBufferBytes - 1L) + 1L));
            byte[] buffer = ArrayPool<byte>.Shared.Rent(chunkSize);
            try
            {
                int maxRead = Math.Min(buffer.Length, chunkSize);
                while (true)
                {
                    long remaining = maximumBytes - total;
                    int toRead = remaining >= maxRead ? maxRead : (int)(remaining + 1L);
                    lastReadAttempt = toRead;
                    int read = stream.Read(buffer, 0, toRead);
                    if (read <= 0)
                        return new Crc32ProbeResult(true, false, crc ^ uint.MaxValue, total, total, null);
                    total += read;
                    if (total > maximumBytes)
                        return new Crc32ProbeResult(false, true, 0u, total, total, $"The stream exceeds the {maximumBytes}-byte CRC limit.");
                    crc = UpdateCrc32(crc, buffer.AsSpan(0, read));
                }
            }
            catch (InvalidDataException ex)
            {
                long failedCharge = Math.Min(maximumBytes, total + Math.Max(1, lastReadAttempt));
                return new Crc32ProbeResult(false, false, 0u, total, Math.Max(total, failedCharge), ex.Message);
            }
            catch (IOException ex)
            {
                long failedCharge = Math.Min(maximumBytes, total + Math.Max(1, lastReadAttempt));
                return new Crc32ProbeResult(false, false, 0u, total, Math.Max(total, failedCharge), ex.Message);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        public static void XorInPlace(byte[] bytes, int offset, int count, byte key) => XorInPlace(bytes.AsSpan(offset, count), key);
        public static void XorInPlaceScalar(byte[] bytes, int offset, int count, byte key) => XorInPlaceScalar(bytes.AsSpan(offset, count), key);
        public static void NibbleSwapXorInPlace(byte[] bytes, int offset, int count, byte key) => NibbleSwapXorInPlace(bytes.AsSpan(offset, count), key);
        public static void NibbleSwapXorInPlaceScalar(byte[] bytes, int offset, int count, byte key) => NibbleSwapXorInPlaceScalar(bytes.AsSpan(offset, count), key);
        public static void NibbleSwapXorRepeatingKeyInPlace(byte[] bytes, int offset, int count, byte[] key, long keyOffset = 0) => NibbleSwapXorRepeatingKeyInPlace(bytes.AsSpan(offset, count), key, keyOffset);

        public static uint ComputeCrc32(ReadOnlySpan<byte> data)
        {
            return UpdateCrc32(uint.MaxValue, data) ^ uint.MaxValue;
        }

        public static uint UpdateCrc32(uint crc, ReadOnlySpan<byte> data)
        {
            if (data.IsEmpty) return crc;
            if (Pclmulqdq.IsSupported && Sse41.IsSupported && data.Length >= 64)
                return UpdateCrc32Pclmulqdq(crc, data);
            if (ArmCrc32.IsSupported)
                return UpdateCrc32Arm(crc, data);
            return UpdateCrc32Scalar(crc, data);
        }

        /// <summary>
        /// Hardware-accelerated 64-byte folded IEEE 802.3 CRC-32 using x64 PCLMULQDQ + SSE4.1
        /// (Intel carryless-multiply reduction for reflected polynomial 0xEDB88320).
        /// </summary>
        private static uint UpdateCrc32Pclmulqdq(uint crc, ReadOnlySpan<byte> data)
        {
            int length = data.Length;
            ref byte start = ref MemoryMarshal.GetReference(data);

            // Fold constants for reflected IEEE 802.3 polynomial (0xEDB88320):
            // k1 = rev(x^544 mod P) << 1, k2 = rev(x^480 mod P) << 1
            // k3 = rev(x^160 mod P) << 1, k4 = rev(x^96  mod P) << 1
            // k5 = rev(x^64  mod P) << 1, mu = rev(floor(x^64 / P)), poly = (0xEDB88320 << 1) | 1
            Vector128<ulong> k1k2 = Vector128.Create(0x154442BD4UL, 0x1C6E41596UL);
            Vector128<ulong> k3k4 = Vector128.Create(0x1751997D0UL, 0x0CCAA009EUL);

            Vector128<ulong> x0 = Vector128.LoadUnsafe(ref start, 0).AsUInt64();
            Vector128<ulong> x1 = Vector128.LoadUnsafe(ref start, 16).AsUInt64();
            Vector128<ulong> x2 = Vector128.LoadUnsafe(ref start, 32).AsUInt64();
            Vector128<ulong> x3 = Vector128.LoadUnsafe(ref start, 48).AsUInt64();
            x0 = Sse2.Xor(x0, Vector128.CreateScalar(crc).AsUInt64());

            int offset = 64;
            int limit64 = length - 64;
            while (offset <= limit64)
            {
                Vector128<ulong> y0 = Vector128.LoadUnsafe(ref start, (nuint)offset).AsUInt64();
                Vector128<ulong> y1 = Vector128.LoadUnsafe(ref start, (nuint)(offset + 16)).AsUInt64();
                Vector128<ulong> y2 = Vector128.LoadUnsafe(ref start, (nuint)(offset + 32)).AsUInt64();
                Vector128<ulong> y3 = Vector128.LoadUnsafe(ref start, (nuint)(offset + 48)).AsUInt64();

                x0 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x0, k1k2, 0x00), Pclmulqdq.CarrylessMultiply(x0, k1k2, 0x11)), y0);
                x1 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x1, k1k2, 0x00), Pclmulqdq.CarrylessMultiply(x1, k1k2, 0x11)), y1);
                x2 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x2, k1k2, 0x00), Pclmulqdq.CarrylessMultiply(x2, k1k2, 0x11)), y2);
                x3 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x3, k1k2, 0x00), Pclmulqdq.CarrylessMultiply(x3, k1k2, 0x11)), y3);
                offset += 64;
            }

            // Fold 4 vectors -> 1 vector using k3k4 (128-bit step).
            x1 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x0, k3k4, 0x00), Pclmulqdq.CarrylessMultiply(x0, k3k4, 0x11)), x1);
            x2 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x1, k3k4, 0x00), Pclmulqdq.CarrylessMultiply(x1, k3k4, 0x11)), x2);
            x3 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x2, k3k4, 0x00), Pclmulqdq.CarrylessMultiply(x2, k3k4, 0x11)), x3);

            // Fold any remaining 16-byte blocks into x3.
            int limit16 = length - 16;
            while (offset <= limit16)
            {
                Vector128<ulong> y = Vector128.LoadUnsafe(ref start, (nuint)offset).AsUInt64();
                x3 = Sse2.Xor(Sse2.Xor(Pclmulqdq.CarrylessMultiply(x3, k3k4, 0x00), Pclmulqdq.CarrylessMultiply(x3, k3k4, 0x11)), y);
                offset += 16;
            }

            // Fold 128 bits -> 64 bits: low 64 bits * k4 XOR high 64 bits, then top 32 bits * k5 XOR lower 64 bits.
            Vector128<ulong> k5Mask = Vector128.Create(0x163CD6124UL, 0x00000000FFFFFFFFUL);
            Vector128<ulong> mask32 = Vector128.Create(0x00000000FFFFFFFFUL, 0UL);
            Vector128<ulong> folded = Sse2.Xor(
                Pclmulqdq.CarrylessMultiply(x3, k3k4, 0x10),
                Sse2.ShiftRightLogical128BitLane(x3.AsByte(), 8).AsUInt64());
            folded = Sse2.Xor(
                Pclmulqdq.CarrylessMultiply(Sse2.And(folded, mask32), k5Mask, 0x00),
                Sse2.ShiftRightLogical128BitLane(folded.AsByte(), 4).AsUInt64());

            // Barrett reduction 64 bits -> 32 bits.
            Vector128<ulong> muPoly = Vector128.Create(0x1F7011641UL, 0x1DB710641UL);
            Vector128<ulong> q = Pclmulqdq.CarrylessMultiply(Sse2.And(folded, mask32), muPoly, 0x00);
            Vector128<ulong> p = Pclmulqdq.CarrylessMultiply(Sse2.And(q, mask32), muPoly, 0x10);
            uint result = Sse2.Xor(folded, p).AsUInt32().GetElement(1);

            if (offset < length)
                result = UpdateCrc32Scalar(result, data.Slice(offset));
            return result;
        }

        /// <summary>Hardware-accelerated IEEE 802.3 CRC-32 using ARM64/ARM CRC32 instructions.</summary>
        private static uint UpdateCrc32Arm(uint crc, ReadOnlySpan<byte> data)
        {
            int i = 0;
            int length = data.Length;
            ref byte start = ref MemoryMarshal.GetReference(data);
            if (ArmCrc32.Arm64.IsSupported)
            {
                int limit8 = length - 8;
                while (i <= limit8)
                {
                    crc = ArmCrc32.Arm64.ComputeCrc32(crc, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref start, i)));
                    i += 8;
                }
            }
            int limit4 = length - 4;
            while (i <= limit4)
            {
                crc = ArmCrc32.ComputeCrc32(crc, Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref start, i)));
                i += 4;
            }
            if (i <= length - 2)
            {
                crc = ArmCrc32.ComputeCrc32(crc, Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref start, i)));
                i += 2;
            }
            if (i < length)
                crc = ArmCrc32.ComputeCrc32(crc, Unsafe.Add(ref start, i));
            return crc;
        }

        /// <summary>Slicing-by-8 scalar IEEE 802.3 CRC-32 fallback and reference implementation.</summary>
        public static uint UpdateCrc32Scalar(uint crc, ReadOnlySpan<byte> data)
        {
            uint[] table = CrcTables;
            int i = 0;
            int limit = data.Length - 8;
            while (i <= limit)
            {
                uint lo = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(i, 4)) ^ crc;
                uint hi = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(i + 4, 4));
                crc = table[(7 * 256) + (lo & 0xFF)] ^
                      table[(6 * 256) + ((lo >> 8) & 0xFF)] ^
                      table[(5 * 256) + ((lo >> 16) & 0xFF)] ^
                      table[(4 * 256) + (lo >> 24)] ^
                      table[(3 * 256) + (hi & 0xFF)] ^
                      table[(2 * 256) + ((hi >> 8) & 0xFF)] ^
                      table[(1 * 256) + ((hi >> 16) & 0xFF)] ^
                      table[hi >> 24];
                i += 8;
            }
            for (; i < data.Length; i++)
                crc = table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
            return crc;
        }

        private static uint[] CreateSlicingBy8CrcTables()
        {
            uint[] tables = new uint[8 * 256];
            for (uint i = 0; i < 256; i++)
            {
                uint crc = i;
                for (int bit = 0; bit < 8; bit++) crc = (crc & 1) != 0 ? 0xEDB88320U ^ (crc >> 1) : crc >> 1;
                tables[i] = crc;
            }
            for (int t = 1; t < 8; t++)
            {
                int prev = (t - 1) * 256;
                int curr = t * 256;
                for (int i = 0; i < 256; i++)
                {
                    uint crc = tables[prev + i];
                    tables[curr + i] = tables[crc & 0xFF] ^ (crc >> 8);
                }
            }
            return tables;
        }
    }
}
