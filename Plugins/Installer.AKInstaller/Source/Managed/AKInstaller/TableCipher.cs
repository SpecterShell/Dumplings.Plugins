// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Text;

namespace Dumplings.Installers.AKInstaller
{
    public sealed class ParsedTableRecord
    {
        public string Name { get; set; } = string.Empty;
        public object Value { get; set; }
        public int Type { get; set; }
        public int Offset { get; set; }
        public int NextOffset { get; set; }
    }

    public sealed class ParsedMalformedRecord
    {
        public string Name { get; set; } = string.Empty;
        public int Offset { get; set; }
        public string Error { get; set; } = string.Empty;
    }

    public sealed class ParsedDuplicateRecord
    {
        public string Name { get; set; } = string.Empty;
        public int FirstOffset { get; set; }
        public int DuplicateOffset { get; set; }
    }

    public sealed class ParsedFileRow
    {
        public string Class { get; set; } = string.Empty;
        public int Index { get; set; }
        public string FileName { get; set; } = string.Empty;
        public string ArchiveKey { get; set; } = string.Empty;
        public string Destination { get; set; } = string.Empty;
        public string Condition { get; set; }
        public uint UnpackedSize { get; set; }
        public string DescriptorName { get; set; } = string.Empty;
    }

    public sealed class ParsedRegistryRow
    {
        public int Index { get; set; }
        public string Path { get; set; } = string.Empty;
        public object Value { get; set; }
        public int? TypeCode { get; set; }
        public bool? Create { get; set; }
        public bool? RemoveOnUninstall { get; set; }
        public bool? OnlyIfNotExists { get; set; }
        public bool? IgnoreErrors { get; set; }
        public bool? NoTrailingSlash { get; set; }
        public byte[] Flags { get; set; } = Array.Empty<byte>();
        public object ConditionValue { get; set; }
        public OrderedDictionary Fields { get; set; }
    }

    public sealed class ParsedProjectTable
    {
        public int FormatVersion { get; set; }
        public uint EngineVersion { get; set; }
        public string StringProfile { get; set; } = string.Empty;
        public OrderedDictionary Records { get; set; }
        public ParsedFileRow[] Files { get; set; } = Array.Empty<ParsedFileRow>();
        public ParsedRegistryRow[] RegistryRows { get; set; } = Array.Empty<ParsedRegistryRow>();
        public ParsedMalformedRecord[] MalformedRecords { get; set; } = Array.Empty<ParsedMalformedRecord>();
        public ParsedDuplicateRecord[] DuplicateRecords { get; set; } = Array.Empty<ParsedDuplicateRecord>();
    }

    public static class TableCipher
    {
        // The native loader resets RC4 for each A01 string cell with this fixed key.
        // Share only the finished permutation. Each decode permutes its own copy.
        private static readonly byte[] InitialState = CreateInitialState();
        private static readonly Encoding Cp1252 = Encoding.GetEncoding(1252);

        private static byte[] CreateInitialState()
        {
            var key = Convert.FromHexString("808086C78577053E7E2D7FDFCA442CC3");
            var state = new byte[256];
            for (int i = 0; i < state.Length; i++)
                state[i] = (byte)i;

            int j = 0;
            for (int i = 0; i < state.Length; i++)
            {
                j = (j + state[i] + key[i % key.Length]) & 255;
                (state[i], state[j]) = (state[j], state[i]);
            }
            return state;
        }

        /// <summary>Apply the A01 cell keystream to caller-owned bytes, in place.</summary>
        public static void DecodeCell(byte[] cell)
        {
            DecodeCellSpan(cell.AsSpan());
        }

        private static void DecodeCellSpan(Span<byte> cell)
        {
            Span<byte> state = stackalloc byte[256];
            InitialState.AsSpan().CopyTo(state);
            int i = 0, j = 0;
            for (int offset = 0; offset < cell.Length; offset++)
            {
                i = (i + 1) & 255;
                j = (j + state[i]) & 255;
                (state[i], state[j]) = (state[j], state[i]);
                cell[offset] ^= state[(state[i] + state[j]) & 255];
            }
        }

        private static string DecodeTableString(ReadOnlySpan<byte> data, bool isLegacyXor)
        {
            if (data.Length == 0)
                return string.Empty;

            if (isLegacyXor)
                return Cp1252.GetString(data).TrimEnd('\0');

            bool looksUnicode = (data.Length & 1) == 0;
            if (looksUnicode)
            {
                for (int i = 1; i < data.Length; i += 2)
                {
                    if (data[i] != 0)
                    {
                        looksUnicode = false;
                        break;
                    }
                }
            }
            return (looksUnicode ? Encoding.Unicode : Encoding.UTF8).GetString(data).TrimEnd('\0');
        }

        private static bool TryReadCell(
            byte[] bytes,
            int offset,
            bool isLegacyXor,
            int maxTableBytes,
            out int type,
            out object value,
            out int nextOffset,
            out string error)
        {
            type = 0;
            value = null;
            nextOffset = offset;
            error = null;

            if (offset + 5 > bytes.Length)
            {
                error = "The AKInstaller table cell header is truncated.";
                return false;
            }

            type = bytes[offset];
            uint field = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset + 1, 4));
            switch (type)
            {
                case 1:
                case 2:
                case 5:
                    {
                        if (field > (uint)maxTableBytes || (long)offset + 5L + field + 1L > bytes.Length)
                        {
                            error = "The AKInstaller table string range is malformed.";
                            return false;
                        }
                        int len = (int)field;
                        if (type == 5)
                        {
                            byte[] raw = len == 0 ? Array.Empty<byte>() : new byte[len];
                            if (len > 0)
                                Buffer.BlockCopy(bytes, offset + 5, raw, 0, len);
                            value = raw;
                        }
                        else if (len == 0)
                        {
                            value = string.Empty;
                        }
                        else
                        {
                            byte[] rented = ArrayPool<byte>.Shared.Rent(len);
                            try
                            {
                                Span<byte> span = rented.AsSpan(0, len);
                                bytes.AsSpan(offset + 5, len).CopyTo(span);
                                if (isLegacyXor)
                                {
                                    byte mask = type == 1 ? (byte)0x7B : (byte)0x6E;
                                    for (int k = 0; k < len; k++)
                                        span[k] ^= mask;
                                }
                                else
                                {
                                    DecodeCellSpan(span);
                                }
                                value = DecodeTableString(span, isLegacyXor);
                            }
                            finally
                            {
                                ArrayPool<byte>.Shared.Return(rented);
                            }
                        }
                        nextOffset = offset + 6 + len;
                        return true;
                    }
                case 3:
                case 4:
                    value = field;
                    nextOffset = offset + 5;
                    return true;
                case 6:
                    {
                        if (field > 1048576u || (long)offset + 5L + (4L * field) + 1L > bytes.Length)
                        {
                            error = "The AKInstaller table integer-array range is malformed.";
                            return false;
                        }
                        int count = (int)field;
                        uint[] values = new uint[count];
                        for (int k = 0; k < count; k++)
                            values[k] = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset + 5 + (k * 4), 4));
                        value = values;
                        nextOffset = offset + 6 + (4 * count);
                        return true;
                    }
                default:
                    error = "Unsupported AKInstaller table value type " + type + ".";
                    return false;
            }
        }

        private static bool IsAsciiAlphaNum(byte b)
        {
            return (uint)(b - '0') <= 9u || (uint)(b - 'A') <= 25u || (uint)(b - 'a') <= 25u;
        }

        private static bool IsAsciiDigit(byte b)
        {
            return (uint)(b - '0') <= 9u;
        }

        public static ParsedProjectTable ParseProjectTable(byte[] bytes, string tableProfile, int maxTableBytes)
        {
            if (bytes == null || bytes.Length < 20 || bytes.Length > maxTableBytes)
                throw new InvalidOperationException("The AKInstaller A01 table header is invalid.");

            ReadOnlySpan<byte> header = bytes.AsSpan(0, 15);
            if (!header.SequenceEqual("STPSETUPVERSION"u8))
                throw new InvalidOperationException("The AKInstaller A01 table header is invalid.");

            bool isLegacyXor = string.Equals(tableProfile, "LegacyXor", StringComparison.Ordinal);
            var records = new OrderedDictionary(StringComparer.Ordinal);
            var malformed = new List<ParsedMalformedRecord>();
            var duplicates = new List<ParsedDuplicateRecord>();

            // Pass 1: STP[A-Za-z0-9]{4,40} typed records
            int consumedEnd = 0;
            int n = bytes.Length;
            int pos = 0;
            while (pos <= n - 7)
            {
                int idx = bytes.AsSpan(pos).IndexOf("STP"u8);
                if (idx < 0)
                    break;
                pos += idx;
                if (pos < consumedEnd)
                {
                    pos++;
                    continue;
                }

                int end = pos + 3;
                int maxEnd = Math.Min(n, pos + 43);
                while (end < maxEnd && IsAsciiAlphaNum(bytes[end]))
                    end++;

                int nameLen = end - pos;
                if (nameLen >= 7)
                {
                    if (end < n)
                    {
                        byte tag = bytes[end];
                        if (tag >= 1 && tag <= 6)
                        {
                            string name = Encoding.ASCII.GetString(bytes, pos, nameLen);
                            if (TryReadCell(bytes, end, isLegacyXor, maxTableBytes, out int type, out object val, out int nextOff, out string err))
                            {
                                if (records.Contains(name))
                                {
                                    var existing = (ParsedTableRecord)records[name];
                                    duplicates.Add(new ParsedDuplicateRecord
                                    {
                                        Name = name,
                                        FirstOffset = existing.Offset,
                                        DuplicateOffset = pos
                                    });
                                }
                                else
                                {
                                    records[name] = new ParsedTableRecord
                                    {
                                        Name = name,
                                        Value = val,
                                        Type = type,
                                        Offset = pos,
                                        NextOffset = nextOff
                                    };
                                    consumedEnd = nextOff;
                                }
                            }
                            else
                            {
                                malformed.Add(new ParsedMalformedRecord
                                {
                                    Name = name,
                                    Offset = pos,
                                    Error = err
                                });
                            }
                        }
                    }
                    pos = end;
                }
                else
                {
                    pos += 3;
                }
            }

            // Pass 2: STPL[BC]\d+BBBB file rows
            var files = new List<ParsedFileRow>();
            pos = 0;
            while (pos <= n - 10)
            {
                int idx = bytes.AsSpan(pos).IndexOf("STPL"u8);
                if (idx < 0)
                    break;
                pos += idx;
                byte clsByte = bytes[pos + 4];
                if (clsByte != (byte)'B' && clsByte != (byte)'C')
                {
                    pos += 4;
                    continue;
                }
                int dStart = pos + 5;
                int dEnd = dStart;
                while (dEnd < n && IsAsciiDigit(bytes[dEnd]))
                    dEnd++;
                if (dEnd == dStart || dEnd + 4 > n || !bytes.AsSpan(dEnd, 4).SequenceEqual("BBBB"u8))
                {
                    pos += 4;
                    continue;
                }

                int rowEnd = dEnd + 4;
                string descriptorName = Encoding.ASCII.GetString(bytes, pos, rowEnd - pos);
                int rowIndex = 0;
                for (int d = dStart; d < dEnd; d++)
                    rowIndex = (rowIndex * 10) + (bytes[d] - '0');

                int cursor = rowEnd;
                string fName = null, aKey = null, dest = null, cond = null;
                uint unpackedSize = 0;
                string rowErr = null;

                for (int cellIdx = 0; cellIdx < 3; cellIdx++)
                {
                    if (!TryReadCell(bytes, cursor, isLegacyXor, maxTableBytes, out _, out object cVal, out int nextOff, out rowErr))
                        break;
                    string sVal = cVal?.ToString() ?? string.Empty;
                    if (cellIdx == 0) fName = sVal;
                    else if (cellIdx == 1) aKey = sVal;
                    else dest = sVal;
                    cursor = nextOff;
                }

                if (rowErr == null)
                {
                    if (isLegacyXor)
                    {
                        if (cursor + 4 > n)
                            rowErr = "The AKInstaller classic file row size is truncated.";
                        else
                        {
                            unpackedSize = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(cursor, 4));
                            cursor += 4;
                        }
                    }
                    else if (cursor < n && bytes[cursor] >= 1 && bytes[cursor] <= 6)
                    {
                        if (TryReadCell(bytes, cursor, isLegacyXor, maxTableBytes, out _, out object condVal, out int nextOff, out rowErr))
                        {
                            cond = condVal?.ToString() ?? string.Empty;
                            cursor = nextOff;
                            if (cursor + 4 > n)
                                rowErr = "The AKInstaller file row size is truncated.";
                            else
                            {
                                unpackedSize = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(cursor, 4));
                                cursor += 4;
                            }
                        }
                    }
                    else
                    {
                        rowErr = "The AKInstaller file row condition field is malformed.";
                    }
                }

                if (rowErr != null)
                {
                    malformed.Add(new ParsedMalformedRecord
                    {
                        Name = descriptorName,
                        Offset = pos,
                        Error = rowErr
                    });
                }
                else
                {
                    files.Add(new ParsedFileRow
                    {
                        Class = clsByte == (byte)'C' ? "Installed" : "Temporary",
                        Index = rowIndex,
                        FileName = fName ?? string.Empty,
                        ArchiveKey = aKey ?? string.Empty,
                        Destination = dest ?? string.Empty,
                        Condition = cond,
                        UnpackedSize = unpackedSize,
                        DescriptorName = descriptorName
                    });
                }
                pos = rowEnd;
            }

            files.Sort((a, b) =>
            {
                int c = StringComparer.OrdinalIgnoreCase.Compare(a.Class, b.Class);
                return c != 0 ? c : a.Index.CompareTo(b.Index);
            });

            // Pass 3: single-pass STPLD<Index>C<Field>C grouping
            var regMap = new SortedDictionary<int, OrderedDictionary>();
            var regHas01 = new HashSet<int>();
            foreach (System.Collections.DictionaryEntry entry in records)
            {
                string key = (string)entry.Key;
                if (key.Length < 10 || !key.StartsWith("STPLD", StringComparison.Ordinal) || key[key.Length - 1] != 'C')
                    continue;
                int cPos = key.IndexOf('C', 5);
                if (cPos <= 5 || cPos >= key.Length - 1)
                    continue;
                int regIdx = 0;
                bool ok = true;
                for (int k = 5; k < cPos; k++)
                {
                    char ch = key[k];
                    if (ch < '0' || ch > '9') { ok = false; break; }
                    regIdx = (regIdx * 10) + (ch - '0');
                }
                if (!ok) continue;
                for (int k = cPos + 1; k < key.Length - 1; k++)
                {
                    char ch = key[k];
                    if (ch < '0' || ch > '9') { ok = false; break; }
                }
                if (!ok) continue;
                string fieldNum = key.Substring(cPos + 1, key.Length - cPos - 2);
                if (!regMap.TryGetValue(regIdx, out var fieldDict))
                {
                    fieldDict = new OrderedDictionary(StringComparer.Ordinal);
                    regMap[regIdx] = fieldDict;
                }
                fieldDict[fieldNum] = ((ParsedTableRecord)entry.Value).Value;
                if (fieldNum == "01")
                    regHas01.Add(regIdx);
            }

            var registryRows = new List<ParsedRegistryRow>(regHas01.Count);
            foreach (var kvp in regMap)
            {
                if (!regHas01.Contains(kvp.Key))
                    continue;
                OrderedDictionary fDict = kvp.Value;
                byte[] flags = fDict.Contains("04") && fDict["04"] is byte[] fb ? fb : Array.Empty<byte>();
                registryRows.Add(new ParsedRegistryRow
                {
                    Index = kvp.Key,
                    Path = fDict.Contains("01") ? (fDict["01"]?.ToString() ?? string.Empty) : string.Empty,
                    Value = fDict.Contains("02") ? fDict["02"] : null,
                    TypeCode = flags.Length > 0 ? (int?)flags[0] : null,
                    Create = flags.Length > 1 ? (bool?)(flags[1] != 0) : null,
                    RemoveOnUninstall = flags.Length > 2 ? (bool?)(flags[2] != 0) : null,
                    OnlyIfNotExists = flags.Length > 3 ? (bool?)(flags[3] != 0) : null,
                    IgnoreErrors = flags.Length > 4 ? (bool?)(flags[4] != 0) : null,
                    NoTrailingSlash = flags.Length > 5 ? (bool?)(flags[5] != 0) : null,
                    Flags = flags,
                    ConditionValue = fDict.Contains("06") ? fDict["06"] : null,
                    Fields = fDict
                });
            }

            return new ParsedProjectTable
            {
                FormatVersion = bytes[15],
                EngineVersion = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(16, 4)),
                StringProfile = tableProfile,
                Records = records,
                Files = files.ToArray(),
                RegistryRows = registryRows.ToArray(),
                MalformedRecords = malformed.ToArray(),
                DuplicateRecords = duplicates.ToArray()
            };
        }
    }
}
