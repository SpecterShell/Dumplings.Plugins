// SPDX-License-Identifier: GPL-2.0-or-later
using System;
using System.IO;

namespace Dumplings.AdvancedInstaller
{
    // The source is already a bounded view of a single catalog record.
    public sealed class PrefixXorStream : Stream
    {
        private readonly Stream source;
        private readonly int prefixLength;

        public PrefixXorStream(Stream source, int prefixLength)
        {
            ArgumentNullException.ThrowIfNull(source);
            if (!source.CanRead || !source.CanSeek) throw new ArgumentException("A readable, seekable source is required.", nameof(source));
            if (prefixLength < 0 || prefixLength > source.Length) throw new ArgumentOutOfRangeException(nameof(prefixLength));
            this.source = source;
            this.prefixLength = prefixLength;
        }

        public override bool CanRead => source.CanRead;
        public override bool CanSeek => source.CanSeek;
        public override bool CanWrite => false;
        public override long Length => source.Length;
        public override long Position { get => source.Position; set => source.Position = value; }
        public override long Seek(long offset, SeekOrigin origin) => source.Seek(offset, origin);
        public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

        public override int Read(Span<byte> buffer)
        {
            long start = source.Position;
            int read = source.Read(buffer);
            int transformed = (int)Math.Clamp(prefixLength - start, 0, read);
            for (int i = 0; i < transformed; i++) buffer[i] ^= 0xff;
            return read;
        }

        public override void Flush() { }
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            if (disposing) source.Dispose();
            base.Dispose(disposing);
        }
    }
}
