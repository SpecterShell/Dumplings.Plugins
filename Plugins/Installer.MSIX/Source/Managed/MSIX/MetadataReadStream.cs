// SPDX-License-Identifier: MIT
using System;
using System.IO;

namespace Dumplings.Msix
{
    // Budget bytes read by ZipArchive, not the archive's logical length.
    public sealed class MetadataReadStream : Stream
    {
        private readonly Stream source;
        private readonly long length;
        private readonly long maximumBytes;

        public MetadataReadStream(Stream source, long maximumBytes)
        {
            this.source = source ?? throw new ArgumentNullException(nameof(source));
            if (!source.CanRead || !source.CanSeek) throw new ArgumentException("The archive stream must be readable and seekable.", nameof(source));
            if (maximumBytes <= 0) throw new ArgumentOutOfRangeException(nameof(maximumBytes));
            length = source.Length;
            this.maximumBytes = maximumBytes;
        }

        public long BytesRead { get; private set; }
        public override bool CanRead => true;
        public override bool CanSeek => true;
        public override bool CanWrite => false;
        public override long Length => length;
        public override long Position { get => source.Position; set => Seek(value, SeekOrigin.Begin); }

        public override int Read(byte[] buffer, int offset, int count)
        {
            ArgumentNullException.ThrowIfNull(buffer);
            return Read(buffer.AsSpan(offset, count));
        }

        public override int Read(Span<byte> buffer)
        {
            long available = length - Position;
            if (buffer.IsEmpty || available <= 0) return 0;
            int request = (int)Math.Min(buffer.Length, Math.Min(available, maximumBytes - BytesRead));
            if (request == 0) throw new IOException($"MSIX metadata exceeded the {maximumBytes}-byte archive read budget.");
            int read = source.Read(buffer[..request]);
            BytesRead += read;
            return read;
        }

        public override long Seek(long offset, SeekOrigin origin)
        {
            long target = origin switch
            {
                SeekOrigin.Begin => offset,
                SeekOrigin.Current => checked(Position + offset),
                SeekOrigin.End => checked(length + offset),
                _ => throw new ArgumentOutOfRangeException(nameof(origin))
            };
            if (target < 0 || target > length) throw new IOException("The seek target is outside the MSIX archive.");
            return source.Seek(target, SeekOrigin.Begin);
        }

        public override void Flush() { }
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        // The caller retains ownership of the source.
    }
}
