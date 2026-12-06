// SPDX-License-Identifier: GPL-3.0-or-later

using System;
using System.Buffers.Binary;
using System.IO;
using System.Text;

namespace Dumplings.InstallerParsers
{
    // A bounded cursor over one Setup Factory 6 CFileInfo record. The caller owns the
    // decompressed buffer and supplies the field order; Position is an absolute byte offset.
    public sealed class SetupFactory6RecordReader
    {
        private static readonly Encoding Utf8 = new UTF8Encoding(false, true);
        private readonly byte[] bytes;

        public SetupFactory6RecordReader(byte[] bytes, long offset)
        {
            this.bytes = bytes ?? throw new ArgumentNullException(nameof(bytes));
            Position = offset;
        }

        public long Position { get; private set; }

        public long ReadByte() => bytes[TakeInteger(1)];

        public long ReadUInt16() => BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(TakeInteger(2), 2));

        public long ReadUInt32() => BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(TakeInteger(4), 4));

        public bool ReadBoolean(string fieldName)
        {
            long value = ReadByte();
            if (value > 1)
                throw new InvalidDataException($"The Setup Factory {fieldName} field has unsupported serialized Boolean value {value}");
            return value != 0;
        }

        public string ReadSmallString()
        {
            int count = (int)ReadByte();
            if (count == 0)
                return string.Empty;
            if (count > bytes.LongLength - Position)
                throw new InvalidDataException("The Setup Factory project string is truncated");

            string value;
            try { value = Utf8.GetString(bytes, (int)Position, count); }
            catch (DecoderFallbackException) { value = Encoding.GetEncoding(1252).GetString(bytes, (int)Position, count); }

            Position += count;
            int terminator = value.IndexOf('\0');
            return terminator < 0 ? value : value.Substring(0, terminator);
        }

        public string[] ReadSmallStringList(int maximumCount, string fieldName)
        {
            int count = (int)ReadUInt16();
            if (count > maximumCount)
                throw new InvalidDataException($"The Setup Factory {fieldName} count exceeds the configured limit");

            var values = new string[count];
            for (int index = 0; index < count; index++)
                values[index] = ReadSmallString();
            return values;
        }

        private int TakeInteger(int size)
        {
            if (Position < 0 || Position > bytes.LongLength - size)
                throw new InvalidDataException("The Setup Factory project integer is truncated");
            int offset = (int)Position;
            Position += size;
            return offset;
        }
    }
}
