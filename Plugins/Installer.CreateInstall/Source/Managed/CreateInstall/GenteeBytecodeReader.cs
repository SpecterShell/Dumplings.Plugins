// SPDX-License-Identifier: Apache-2.0
// Bounded GE4 bytecode records. All offsets are decoded-program-relative, with an
// exclusive record end. BWD integers frame descriptors and commands:
// return-variable | parameter-count | parameter-variables | local-group-count |
// local-group-sizes | local-variables | opcode/operand records through record end.
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.IO;
using System.Text;

namespace Dumplings.Gentee
{
    public sealed class GenteeRecordInfo
    {
        public int? Id { get; init; }
        public int Type { get; init; }
        public uint Flags { get; init; }
        public string Name { get; init; }
        public int Offset { get; init; }
        public int PayloadOffset { get; init; }
        public int EndOffset { get; init; }
        public int Size { get; init; }
    }

    public sealed class GenteeFunctionInfo
    {
        private readonly byte[] _bytes;
        private readonly int _payloadOffset;
        private readonly int _endOffset;
        private string _literalText;

        public object Record { get; }
        public uint ParameterCount { get; }
        public BytecodeCommand[] Commands { get; }
        public string[] StringLiterals { get; }
        public object[] ExternalCalls { get; }
        public HashSet<string> ExternalCallNames { get; }

        public string LiteralText => _literalText ??= Encoding.ASCII.GetString(_bytes, _payloadOffset, _endOffset - _payloadOffset);

        internal GenteeFunctionInfo(
            object record,
            uint parameterCount,
            BytecodeCommand[] commands,
            string[] stringLiterals,
            object[] externalCalls,
            HashSet<string> externalCallNames,
            byte[] bytes,
            int payloadOffset,
            int endOffset)
        {
            Record = record;
            ParameterCount = parameterCount;
            Commands = commands;
            StringLiterals = stringLiterals;
            ExternalCalls = externalCalls;
            ExternalCallNames = externalCallNames;
            _bytes = bytes;
            _payloadOffset = payloadOffset;
            _endOffset = endOffset;
        }

        public bool ContainsAscii(string needle, bool ignoreCase)
        {
            if (string.IsNullOrEmpty(needle)) return true;
            int needleLen = needle.Length;
            int sliceLen = _endOffset - _payloadOffset;
            if (needleLen > sliceLen) return false;

            ReadOnlySpan<byte> haystack = _bytes.AsSpan(_payloadOffset, sliceLen);
            if (!ignoreCase)
            {
                byte first = (byte)needle[0];
                int pos = 0;
                while (pos <= sliceLen - needleLen)
                {
                    int idx = haystack.Slice(pos, sliceLen - needleLen - pos + 1).IndexOf(first);
                    if (idx < 0) return false;
                    pos += idx;
                    bool match = true;
                    for (int j = 1; j < needleLen; j++)
                    {
                        if (haystack[pos + j] != (byte)needle[j])
                        {
                            match = false;
                            break;
                        }
                    }
                    if (match) return true;
                    pos++;
                }
                return false;
            }
            else
            {
                byte firstLower = ToAsciiLower((byte)needle[0]);
                for (int i = 0; i <= sliceLen - needleLen; i++)
                {
                    if (ToAsciiLower(haystack[i]) != firstLower) continue;
                    bool match = true;
                    for (int j = 1; j < needleLen; j++)
                    {
                        if (ToAsciiLower(haystack[i + j]) != ToAsciiLower((byte)needle[j]))
                        {
                            match = false;
                            break;
                        }
                    }
                    if (match) return true;
                }
                return false;
            }
        }

        private static byte ToAsciiLower(byte b) => (b >= (byte)'A' && b <= (byte)'Z') ? (byte)(b | 0x20) : b;
    }

    public sealed class GenteeCallSiteMatch
    {
        public uint CallerId { get; init; }
        public uint RoutineId { get; init; }
        public int CommandIndex { get; init; }
        public int CallOffset { get; init; }
        public int WindowStart { get; init; }
        public BytecodeCommand[] Commands { get; init; }
    }

    public sealed class GenteeMacroResult
    {
        public string Value { get; init; }
        public string[] UnresolvedMacros { get; init; }
    }

    public sealed class GenteeExternalFunctionInfo
    {
        public uint Id { get; init; }
        public string Name { get; init; }
        public uint ParameterCount { get; init; }
        public uint ImportId { get; init; }
        public string Library { get; init; }
    }

    public sealed class GenteeMainVarCandidate
    {
        public int? BufferObjectId { get; init; }
        public uint Offset { get; init; }
        public OrderedDictionary Variables { get; init; }
        public int Count { get; init; }
        public byte[] BufferData { get; init; }
    }

    public sealed class GenteeProgramIndex
    {
        private readonly struct CallSiteRef
        {
            public readonly int FunctionOrder;
            public readonly uint CallerId;
            public readonly uint RoutineId;
            public readonly int CommandIndex;
            public readonly int CallOffset;

            public CallSiteRef(int functionOrder, uint callerId, uint routineId, int commandIndex, int callOffset)
            {
                FunctionOrder = functionOrder;
                CallerId = callerId;
                RoutineId = routineId;
                CommandIndex = commandIndex;
                CallOffset = callOffset;
            }
        }

        public Dictionary<uint, object> Functions { get; }
        private readonly Dictionary<uint, BytecodeCommand[]> _commandsByFunction;
        private readonly Dictionary<uint, List<CallSiteRef>> _callSitesByCallee;
        private readonly List<(int Order, uint CallerId, BytecodeCommand[] Commands)> _orderedFunctions;

        private GenteeProgramIndex(
            Dictionary<uint, object> functions,
            Dictionary<uint, BytecodeCommand[]> commandsByFunction,
            Dictionary<uint, List<CallSiteRef>> callSitesByCallee,
            List<(int Order, uint CallerId, BytecodeCommand[] Commands)> orderedFunctions)
        {
            Functions = functions;
            _commandsByFunction = commandsByFunction;
            _callSitesByCallee = callSitesByCallee;
            _orderedFunctions = orderedFunctions;
        }

        public static GenteeProgramIndex Build(
            byte[] bytes,
            GenteeRecordInfo[] records,
            byte[] shifts,
            Dictionary<uint, object> externalFunctions,
            Dictionary<uint, string> externalFunctionNames,
            Dictionary<uint, object> commandCache)
        {
            var functions = new Dictionary<uint, object>();
            var commandsByFunction = new Dictionary<uint, BytecodeCommand[]>();
            var callSitesByCallee = new Dictionary<uint, List<CallSiteRef>>();
            var orderedFunctions = new List<(int Order, uint CallerId, BytecodeCommand[] Commands)>();

            int order = 0;
            for (int r = 0; r < records.Length; r++)
            {
                GenteeRecordInfo record = records[r];
                if (record.Type != 3 || !record.Id.HasValue) continue;
                uint callerId = (uint)record.Id.Value;

                BytecodeCommand[] commands;
                if (commandCache != null && commandCache.TryGetValue(callerId, out object cached) && cached is BytecodeCommand[] cachedCommands)
                {
                    commands = cachedCommands;
                }
                else
                {
                    int start = BytecodeCommand.FindCommands(bytes, record.PayloadOffset, record.EndOffset);
                    commands = BytecodeCommand.Decode(bytes, start, record.EndOffset, shifts);
                    if (commandCache != null) commandCache[callerId] = commands;
                }

                uint paramCount = BytecodeCommand.ReadParameterCount(bytes, record.PayloadOffset, record.EndOffset);

                var strings = new List<string>();
                var calls = new List<object>();
                HashSet<string> callNames = null;
                for (int i = 0; i < commands.Length; i++)
                {
                    BytecodeCommand cmd = commands[i];
                    uint op = cmd.Command;
                    if (op == 34)
                    {
                        strings.Add((string)cmd.Operand);
                    }
                    else if (op >= 236)
                    {
                        if (!callSitesByCallee.TryGetValue(op, out List<CallSiteRef> siteList))
                        {
                            siteList = new List<CallSiteRef>(4);
                            callSitesByCallee[op] = siteList;
                        }
                        siteList.Add(new CallSiteRef(order, callerId, op, i, cmd.Offset));

                        if (externalFunctions != null && externalFunctions.TryGetValue(op, out object extObj))
                        {
                            calls.Add(extObj);
                            if (externalFunctionNames != null && externalFunctionNames.TryGetValue(op, out string extName) && extName != null)
                            {
                                callNames ??= new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                                callNames.Add(extName);
                            }
                        }
                    }
                }

                var info = new GenteeFunctionInfo(
                    record,
                    paramCount,
                    commands,
                    strings.ToArray(),
                    calls.ToArray(),
                    callNames,
                    bytes,
                    record.PayloadOffset,
                    record.EndOffset);

                functions[callerId] = info;
                commandsByFunction[callerId] = commands;
                orderedFunctions.Add((order, callerId, commands));
                order++;
            }

            return new GenteeProgramIndex(functions, commandsByFunction, callSitesByCallee, orderedFunctions);
        }

        public bool HasAnyCallTo(uint calleeId) => _callSitesByCallee.ContainsKey(calleeId);

        public GenteeFunctionInfo[] FindFunctions(
            int requiredParamCount,
            string[] requiredAscii,
            string[] forbiddenAscii,
            bool ignoreCase,
            string[] requiredLiteralFragments,
            string[] exactStringLiterals,
            string[] requiredExternals,
            string[] forbiddenExternals)
        {
            var matched = new List<GenteeFunctionInfo>();
            for (int f = 0; f < _orderedFunctions.Count; f++)
            {
                if (!Functions.TryGetValue(_orderedFunctions[f].CallerId, out object obj) || obj is not GenteeFunctionInfo fn)
                    continue;
                if (requiredParamCount >= 0 && fn.ParameterCount != (uint)requiredParamCount)
                    continue;

                if (requiredAscii != null)
                {
                    bool ok = true;
                    for (int i = 0; i < requiredAscii.Length; i++)
                    {
                        if (!fn.ContainsAscii(requiredAscii[i], ignoreCase)) { ok = false; break; }
                    }
                    if (!ok) continue;
                }
                if (forbiddenAscii != null)
                {
                    bool ok = true;
                    for (int i = 0; i < forbiddenAscii.Length; i++)
                    {
                        if (fn.ContainsAscii(forbiddenAscii[i], ignoreCase)) { ok = false; break; }
                    }
                    if (!ok) continue;
                }
                if (requiredLiteralFragments != null)
                {
                    string[] lits = fn.StringLiterals;
                    bool ok = true;
                    for (int i = 0; i < requiredLiteralFragments.Length; i++)
                    {
                        string frag = requiredLiteralFragments[i];
                        bool found = false;
                        for (int j = 0; j < lits.Length; j++)
                        {
                            if (lits[j].Contains(frag, StringComparison.OrdinalIgnoreCase)) { found = true; break; }
                        }
                        if (!found) { ok = false; break; }
                    }
                    if (!ok) continue;
                }
                if (exactStringLiterals != null)
                {
                    string[] lits = fn.StringLiterals;
                    if (lits.Length != exactStringLiterals.Length) continue;
                    bool ok = true;
                    for (int i = 0; i < exactStringLiterals.Length; i++)
                    {
                        if (!string.Equals(lits[i], exactStringLiterals[i], StringComparison.Ordinal)) { ok = false; break; }
                    }
                    if (!ok) continue;
                }
                if (requiredExternals != null)
                {
                    HashSet<string> ext = fn.ExternalCallNames;
                    if (ext == null) continue;
                    bool ok = true;
                    for (int i = 0; i < requiredExternals.Length; i++)
                    {
                        if (!ext.Contains(requiredExternals[i])) { ok = false; break; }
                    }
                    if (!ok) continue;
                }
                if (forbiddenExternals != null && fn.ExternalCallNames != null)
                {
                    HashSet<string> ext = fn.ExternalCallNames;
                    bool ok = true;
                    for (int i = 0; i < forbiddenExternals.Length; i++)
                    {
                        if (ext.Contains(forbiddenExternals[i])) { ok = false; break; }
                    }
                    if (!ok) continue;
                }

                matched.Add(fn);
            }
            return matched.ToArray();
        }

        public GenteeCallSiteMatch[] FindCallSites(uint[] targetIds, int minCommandIndex, int maxLookback, bool stopAtPreviousSameTarget)
        {
            if (targetIds == null || targetIds.Length == 0) return Array.Empty<GenteeCallSiteMatch>();

            var collected = new List<CallSiteRef>();
            bool hasLowOpcode = false;
            var seenTargets = new HashSet<uint>();
            for (int i = 0; i < targetIds.Length; i++)
            {
                uint id = targetIds[i];
                if (!seenTargets.Add(id)) continue;
                if (id < 236)
                {
                    hasLowOpcode = true;
                    continue;
                }
                if (_callSitesByCallee.TryGetValue(id, out List<CallSiteRef> list))
                {
                    for (int j = 0; j < list.Count; j++)
                    {
                        if (list[j].CommandIndex >= minCommandIndex) collected.Add(list[j]);
                    }
                }
            }

            if (hasLowOpcode)
            {
                for (int f = 0; f < _orderedFunctions.Count; f++)
                {
                    var fn = _orderedFunctions[f];
                    BytecodeCommand[] cmds = fn.Commands;
                    for (int c = minCommandIndex; c < cmds.Length; c++)
                    {
                        uint op = cmds[c].Command;
                        if (op < 236 && seenTargets.Contains(op))
                        {
                            collected.Add(new CallSiteRef(fn.Order, fn.CallerId, op, c, cmds[c].Offset));
                        }
                    }
                }
            }

            if (collected.Count == 0) return Array.Empty<GenteeCallSiteMatch>();

            if (seenTargets.Count > 1 || hasLowOpcode)
            {
                collected.Sort((a, b) =>
                {
                    int cmp = a.FunctionOrder.CompareTo(b.FunctionOrder);
                    return cmp != 0 ? cmp : a.CommandIndex.CompareTo(b.CommandIndex);
                });
            }

            var results = new GenteeCallSiteMatch[collected.Count];
            Dictionary<(uint CallerId, uint RoutineId), int> prevByPair = stopAtPreviousSameTarget
                ? new Dictionary<(uint, uint), int>()
                : null;

            for (int i = 0; i < collected.Count; i++)
            {
                CallSiteRef site = collected[i];
                int start = maxLookback >= 0 ? Math.Max(0, site.CommandIndex - maxLookback) : 0;
                if (stopAtPreviousSameTarget)
                {
                    var key = (site.CallerId, site.RoutineId);
                    if (prevByPair.TryGetValue(key, out int prevIdx))
                    {
                        start = Math.Max(start, prevIdx + 1);
                    }
                    prevByPair[key] = site.CommandIndex;
                }
                results[i] = new GenteeCallSiteMatch
                {
                    CallerId = site.CallerId,
                    RoutineId = site.RoutineId,
                    CommandIndex = site.CommandIndex,
                    CallOffset = site.CallOffset,
                    WindowStart = start,
                    Commands = _commandsByFunction[site.CallerId],
                };
            }
            return results;
        }
    }

    public sealed class BytecodeProjection
    {
        public string[] StringLiterals { get; }
        public object[] ExternalCalls { get; }

        internal BytecodeProjection(string[] strings, object[] calls)
        {
            StringLiterals = strings;
            ExternalCalls = calls;
        }
    }

    public sealed class BytecodeCommand
    {
        public int Index { get; }
        public int Offset { get; }
        public uint Command { get; }
        public object Operand { get; }

        private BytecodeCommand(int index, int offset, uint command, object operand)
        {
            Index = index;
            Offset = offset;
            Command = command;
            Operand = operand;
        }

        public static GenteeRecordInfo[] ReadRecords(byte[] bytes, int headerSize, int programSize, int maxEntries)
        {
            var records = new List<GenteeRecordInfo>();
            int offset = headerSize;
            int nextObjectId = 1024;
            while (offset < programSize)
            {
                if (records.Count >= maxEntries || offset + 6 > programSize)
                    throw new InvalidDataException("The Gentee object table is truncated or excessive");
                int type = bytes[offset];
                uint flags = BitConverter.ToUInt32(bytes, offset + 1);
                int cursor = offset + 5;
                uint recordSize = ReadBwd(bytes, ref cursor, programSize);
                if (recordSize < (uint)(cursor - offset) || recordSize > (uint)(programSize - offset))
                    throw new InvalidDataException("A Gentee object record exceeds the GE program");
                int endOffset = offset + (int)recordSize;
                string name = null;
                if ((flags & 0x0001u) != 0)
                {
                    if (cursor < 0 || cursor >= endOffset || endOffset > bytes.Length)
                        throw new InvalidDataException("The Gentee string is outside its record");
                    int end = Array.IndexOf(bytes, (byte)0, cursor, endOffset - cursor);
                    if (end < 0)
                        throw new InvalidDataException("The Gentee object contains an unterminated string");
                    name = Encoding.UTF8.GetString(bytes, cursor, end - cursor);
                    cursor = end + 1;
                }
                int? objectId = type == 9 ? (int?)null : nextObjectId++;
                records.Add(new GenteeRecordInfo
                {
                    Id = objectId,
                    Type = type,
                    Flags = flags,
                    Name = name,
                    Offset = offset,
                    PayloadOffset = cursor,
                    EndOffset = endOffset,
                    Size = (int)recordSize,
                });
                offset = endOffset;
            }
            if (offset != programSize)
                throw new InvalidDataException("The Gentee object records do not end at the declared program size");
            return records.ToArray();
        }

        public static Dictionary<uint, object> ReadExternalFunctions(byte[] bytes, GenteeRecordInfo[] records)
        {
            var imports = new Dictionary<uint, string>();
            for (int r = 0; r < records.Length; r++)
            {
                GenteeRecordInfo rec = records[r];
                if (rec.Type != 8 || !rec.Id.HasValue) continue;
                int cursor = rec.PayloadOffset;
                int limit = rec.EndOffset;
                string filename = ReadUtf8String(bytes, ref cursor, limit);
                if ((rec.Flags & 0x0100u) != 0)
                {
                    if (cursor + 4 > limit)
                        throw new InvalidDataException("A linked Gentee import has a truncated size");
                    uint linkedSize = BitConverter.ToUInt32(bytes, cursor);
                    cursor += 4;
                    if (linkedSize > (uint)(limit - cursor))
                        throw new InvalidDataException("A linked Gentee import body exceeds its object record");
                    cursor += (int)linkedSize;
                }
                if (cursor != limit)
                    throw new InvalidDataException("A Gentee import record contains trailing data");
                imports[(uint)rec.Id.Value] = filename;
            }

            var externals = new Dictionary<uint, object>();
            for (int r = 0; r < records.Length; r++)
            {
                GenteeRecordInfo rec = records[r];
                if (rec.Type != 4 || !rec.Id.HasValue) continue;
                int cursor = rec.PayloadOffset;
                int limit = rec.EndOffset;
                SkipVariable(bytes, ref cursor, limit);
                uint paramCount = ReadBwd(bytes, ref cursor, limit);
                for (uint i = 0; i < paramCount; i++) SkipVariable(bytes, ref cursor, limit);
                if ((rec.Flags & 0x080000u) == 0) continue;
                uint importId = ReadBwd(bytes, ref cursor, limit);
                string originalName = ReadUtf8String(bytes, ref cursor, limit);
                if (cursor != limit)
                    throw new InvalidDataException("An imported Gentee function record contains trailing data");
                imports.TryGetValue(importId, out string lib);
                externals[(uint)rec.Id.Value] = new GenteeExternalFunctionInfo
                {
                    Id = (uint)rec.Id.Value,
                    Name = originalName,
                    ParameterCount = paramCount,
                    ImportId = importId,
                    Library = lib,
                };
            }
            return externals;
        }

        public static GenteeMainVarCandidate[] FindMainVarCandidates(
            byte[] bytes,
            GenteeRecordInfo[] records,
            HashSet<uint> referencedOffsets,
            string[] requiredNames,
            int maxEntries)
        {
            var buffers = new List<(int? Id, int DataOffset, int DataLength)>();
            for (int r = 0; r < records.Length; r++)
            {
                GenteeRecordInfo rec = records[r];
                if (rec.Type != 6) continue;
                int cursor = rec.PayloadOffset;
                int limit = rec.EndOffset;
                uint type = ReadBwd(bytes, ref cursor, limit);
                byte flags = bytes[Take(ref cursor, limit, 1, "The Gentee variable flags are truncated")];
                if ((flags & 1) != 0) SkipString(bytes, ref cursor, limit);
                if ((flags & 2) != 0) ReadBwd(bytes, ref cursor, limit);
                if ((flags & 4) != 0)
                {
                    int dims = bytes[Take(ref cursor, limit, 1, "The Gentee variable dimensions are truncated")];
                    for (int i = 0; i < dims; i++) ReadBwd(bytes, ref cursor, limit);
                }
                int dataOffset = -1;
                int dataLength = 0;
                if ((flags & 0x20) != 0)
                {
                    if (type == 13)
                    {
                        SkipString(bytes, ref cursor, limit);
                    }
                    else
                    {
                        uint size = type switch
                        {
                            1 or 2 or 7 or 11 => 4,
                            3 or 4 => 1,
                            5 or 6 => 2,
                            8 or 9 or 10 => 8,
                            _ => ReadBwd(bytes, ref cursor, limit),
                        };
                        if (size > (uint)(limit - cursor))
                            throw new InvalidDataException("The Gentee variable data exceeds its record");
                        dataOffset = cursor;
                        dataLength = (int)size;
                        cursor += dataLength;
                    }
                }
                if (cursor != limit)
                    throw new InvalidDataException("A Gentee global record contains trailing data");
                if (type == 12 && dataOffset >= 0 && dataLength >= 4)
                {
                    buffers.Add((rec.Id, dataOffset, dataLength));
                }
            }

            var candidates = new List<GenteeMainVarCandidate>();
            for (int b = 0; b < buffers.Count; b++)
            {
                var buf = buffers[b];
                byte[] bufferCopy = null;
                foreach (uint relOffset in referencedOffsets)
                {
                    if (relOffset > (uint)(buf.DataLength - 4)) continue;
                    int absStart = buf.DataOffset + (int)relOffset;
                    uint rowCount = BitConverter.ToUInt32(bytes, absStart);
                    if (rowCount < (uint)requiredNames.Length || rowCount > (uint)maxEntries || rowCount > (uint)((buf.DataLength - (int)relOffset - 4) / 2))
                        continue;

                    int cursor = absStart + 4;
                    int endLimit = buf.DataOffset + buf.DataLength;
                    var variables = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                    bool valid = true;
                    for (uint row = 0; row < rowCount; row++)
                    {
                        if (cursor >= endLimit) { valid = false; break; }
                        int nameEnd = Array.IndexOf(bytes, (byte)0, cursor, endLimit - cursor);
                        if (nameEnd < 0) { valid = false; break; }
                        int valStart = nameEnd + 1;
                        if (valStart >= endLimit) { valid = false; break; }
                        int valEnd = Array.IndexOf(bytes, (byte)0, valStart, endLimit - valStart);
                        if (valEnd < 0) { valid = false; break; }

                        string name = Encoding.UTF8.GetString(bytes, cursor, nameEnd - cursor);
                        if (string.IsNullOrWhiteSpace(name)) { valid = false; break; }
                        string val = Encoding.UTF8.GetString(bytes, valStart, valEnd - valStart);
                        variables[name] = val;
                        cursor = valEnd + 1;
                    }
                    if (!valid) continue;

                    bool hasAllRequired = true;
                    for (int req = 0; req < requiredNames.Length; req++)
                    {
                        if (!variables.Contains(requiredNames[req])) { hasAllRequired = false; break; }
                    }
                    if (!hasAllRequired) continue;

                    if (bufferCopy == null)
                    {
                        bufferCopy = new byte[buf.DataLength];
                        Buffer.BlockCopy(bytes, buf.DataOffset, bufferCopy, 0, buf.DataLength);
                    }
                    candidates.Add(new GenteeMainVarCandidate
                    {
                        BufferObjectId = buf.Id,
                        Offset = relOffset,
                        Variables = variables,
                        Count = (int)rowCount,
                        BufferData = bufferCopy,
                    });
                }
            }
            return candidates.ToArray();
        }

        private static string ReadUtf8String(byte[] bytes, ref int offset, int limit)
        {
            if (offset < 0 || offset >= limit || limit > bytes.Length)
                throw new InvalidDataException("The Gentee string is outside its record");
            int end = Array.IndexOf(bytes, (byte)0, offset, limit - offset);
            if (end < 0)
                throw new InvalidDataException("The Gentee object contains an unterminated string");
            string value = Encoding.UTF8.GetString(bytes, offset, end - offset);
            offset = end + 1;
            return value;
        }

        public static BytecodeCommand[] GetLastStrings(BytecodeCommand[] commands, int start, int endExclusive, int maxCount)
        {
            if (commands == null || start >= endExclusive || maxCount <= 0) return Array.Empty<BytecodeCommand>();
            if (start < 0) start = 0;
            if (endExclusive > commands.Length) endExclusive = commands.Length;
            var found = new List<BytecodeCommand>(maxCount);
            for (int i = endExclusive - 1; i >= start && found.Count < maxCount; i--)
            {
                if (commands[i].Command == 34) found.Add(commands[i]);
            }
            if (found.Count == 0) return Array.Empty<BytecodeCommand>();
            found.Reverse();
            return found.ToArray();
        }

        public static BytecodeCommand[] GetLastIntegers(BytecodeCommand[] commands, int start, int endExclusive, int maxCount)
        {
            if (commands == null || start >= endExclusive || maxCount <= 0) return Array.Empty<BytecodeCommand>();
            if (start < 0) start = 0;
            if (endExclusive > commands.Length) endExclusive = commands.Length;
            var found = new List<BytecodeCommand>(maxCount);
            for (int i = endExclusive - 1; i >= start && found.Count < maxCount; i--)
            {
                uint op = commands[i].Command;
                if (op >= 25 && op <= 27 && commands[i].Operand is ValueType) found.Add(commands[i]);
            }
            if (found.Count == 0) return Array.Empty<BytecodeCommand>();
            found.Reverse();
            return found.ToArray();
        }

        public static BytecodeCommand[] GetIntegersInRange(BytecodeCommand[] commands, int start, int endInclusive)
        {
            if (commands == null || start > endInclusive) return Array.Empty<BytecodeCommand>();
            if (start < 0) start = 0;
            if (endInclusive >= commands.Length) endInclusive = commands.Length - 1;
            var found = new List<BytecodeCommand>(4);
            for (int i = start; i <= endInclusive; i++)
            {
                uint op = commands[i].Command;
                if (op >= 25 && op <= 27 && commands[i].Operand is ValueType) found.Add(commands[i]);
            }
            return found.Count == 0 ? Array.Empty<BytecodeCommand>() : found.ToArray();
        }

        public static BytecodeCommand GetLastRegistryRoot(BytecodeCommand[] commands, int start, int endInclusive)
        {
            if (commands == null || start > endInclusive) return null;
            if (start < 0) start = 0;
            if (endInclusive >= commands.Length) endInclusive = commands.Length - 1;
            for (int i = endInclusive; i >= start; i--)
            {
                uint op = commands[i].Command;
                if (op == 27 || op == 30)
                {
                    uint val = op == 27 ? (uint)commands[i].Operand : unchecked((uint)(ulong)commands[i].Operand);
                    if (val == 2147483648u || val == 2147483649u || val == 2147483650u || val == 2147483651u || val == 2147483653u)
                    {
                        return commands[i];
                    }
                }
            }
            return null;
        }

        public static GenteeMacroResult ResolveMacro(string value, IDictionary variables, IDictionary baseMacros)
        {
            if (value == null)
                return new GenteeMacroResult { Value = null, UnresolvedMacros = Array.Empty<string>() };
            if (value.IndexOf('#') < 0)
                return new GenteeMacroResult { Value = value, UnresolvedMacros = Array.Empty<string>() };

            string resolved = value;
            for (int depth = 0; depth < 16; depth++)
            {
                int firstHash = resolved.IndexOf('#');
                if (firstHash < 0) break;
                int secondHash = resolved.IndexOf('#', firstHash + 1);
                if (secondHash < 0) break;

                var sb = new StringBuilder(resolved.Length);
                int pos = 0;
                bool changed = false;
                while (pos < resolved.Length)
                {
                    int open = resolved.IndexOf('#', pos);
                    if (open < 0 || open + 1 >= resolved.Length)
                    {
                        sb.Append(resolved, pos, resolved.Length - pos);
                        break;
                    }
                    int close = resolved.IndexOf('#', open + 1);
                    if (close < 0)
                    {
                        sb.Append(resolved, pos, resolved.Length - pos);
                        break;
                    }
                    sb.Append(resolved, pos, open - pos);
                    if (close == open + 1)
                    {
                        sb.Append('#');
                        pos = open + 1;
                        continue;
                    }
                    string name = resolved.Substring(open + 1, close - open - 1);
                    if (TryLookupMacro(baseMacros, variables, name, out string replacement))
                    {
                        sb.Append(replacement);
                        changed = true;
                    }
                    else
                    {
                        sb.Append(resolved, open, close - open + 1);
                    }
                    pos = close + 1;
                }
                if (!changed) break;
                string next = sb.ToString();
                if (string.Equals(next, resolved, StringComparison.Ordinal)) break;
                resolved = next;
            }

            if (resolved.IndexOf('#') < 0)
                return new GenteeMacroResult { Value = resolved, UnresolvedMacros = Array.Empty<string>() };

            var unresolved = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int p = 0;
            while (p < resolved.Length)
            {
                int open = resolved.IndexOf('#', p);
                if (open < 0 || open + 1 >= resolved.Length) break;
                int close = resolved.IndexOf('#', open + 1);
                if (close < 0) break;
                if (close == open + 1)
                {
                    p = open + 1;
                    continue;
                }
                unresolved.Add(resolved.Substring(open + 1, close - open - 1));
                p = close + 1;
            }
            if (unresolved.Count == 0)
                return new GenteeMacroResult { Value = resolved, UnresolvedMacros = Array.Empty<string>() };

            var arr = new string[unresolved.Count];
            unresolved.CopyTo(arr);
            Array.Sort(arr, StringComparer.OrdinalIgnoreCase);
            return new GenteeMacroResult { Value = resolved, UnresolvedMacros = arr };
        }

        private static bool TryLookupMacro(IDictionary baseMacros, IDictionary variables, string name, out string value)
        {
            if (baseMacros != null && baseMacros.Contains(name))
            {
                value = baseMacros[name]?.ToString() ?? string.Empty;
                return true;
            }
            if (variables != null)
            {
                if (variables.Contains(name))
                {
                    value = variables[name]?.ToString() ?? string.Empty;
                    return true;
                }
                // Fallback for case-sensitive IDictionary instances passed by synthetic tests.
                if (variables is not Hashtable && variables is not Dictionary<string, string>)
                {
                    foreach (DictionaryEntry entry in variables)
                    {
                        if (entry.Key is string key && string.Equals(key, name, StringComparison.OrdinalIgnoreCase))
                        {
                            value = entry.Value?.ToString() ?? string.Empty;
                            return true;
                        }
                    }
                }
            }
            value = null;
            return false;
        }

        public static GenteeMacroResult ResolveMacro(string value, Dictionary<string, string> known)
        {
            if (value == null)
                return new GenteeMacroResult { Value = null, UnresolvedMacros = Array.Empty<string>() };
            if (value.IndexOf('#') < 0)
                return new GenteeMacroResult { Value = value, UnresolvedMacros = Array.Empty<string>() };

            string resolved = value;
            for (int depth = 0; depth < 16; depth++)
            {
                int firstHash = resolved.IndexOf('#');
                if (firstHash < 0) break;
                int secondHash = resolved.IndexOf('#', firstHash + 1);
                if (secondHash < 0) break;

                var sb = new StringBuilder(resolved.Length);
                int pos = 0;
                bool changed = false;
                while (pos < resolved.Length)
                {
                    int open = resolved.IndexOf('#', pos);
                    if (open < 0 || open + 1 >= resolved.Length)
                    {
                        sb.Append(resolved, pos, resolved.Length - pos);
                        break;
                    }
                    int close = resolved.IndexOf('#', open + 1);
                    if (close < 0)
                    {
                        sb.Append(resolved, pos, resolved.Length - pos);
                        break;
                    }
                    sb.Append(resolved, pos, open - pos);
                    if (close == open + 1)
                    {
                        // "##" is not matched by '#(?<Name>[^#]+)#'
                        sb.Append('#');
                        pos = open + 1;
                        continue;
                    }
                    string name = resolved.Substring(open + 1, close - open - 1);
                    if (known.TryGetValue(name, out string replacement))
                    {
                        sb.Append(replacement);
                        changed = true;
                    }
                    else
                    {
                        sb.Append(resolved, open, close - open + 1);
                    }
                    pos = close + 1;
                }
                if (!changed) break;
                string next = sb.ToString();
                if (string.Equals(next, resolved, StringComparison.Ordinal)) break;
                resolved = next;
            }

            if (resolved.IndexOf('#') < 0)
                return new GenteeMacroResult { Value = resolved, UnresolvedMacros = Array.Empty<string>() };

            var unresolved = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int p = 0;
            while (p < resolved.Length)
            {
                int open = resolved.IndexOf('#', p);
                if (open < 0 || open + 1 >= resolved.Length) break;
                int close = resolved.IndexOf('#', open + 1);
                if (close < 0) break;
                if (close == open + 1)
                {
                    p = open + 1;
                    continue;
                }
                unresolved.Add(resolved.Substring(open + 1, close - open - 1));
                p = close + 1;
            }
            if (unresolved.Count == 0)
                return new GenteeMacroResult { Value = resolved, UnresolvedMacros = Array.Empty<string>() };

            string[] sorted = new string[unresolved.Count];
            unresolved.CopyTo(sorted);
            Array.Sort(sorted, StringComparer.OrdinalIgnoreCase);
            return new GenteeMacroResult { Value = resolved, UnresolvedMacros = sorted };
        }

        public static uint ReadBwd(byte[] bytes, ref int offset, int limit)
        {
            if (offset < 0 || offset >= limit || limit > bytes.Length)
                throw new InvalidDataException("The Gentee BWD value is outside its record");
            uint lead = bytes[offset++];
            if (lead <= 187)
                return lead;
            return lead switch
            {
                254 => BitConverter.ToUInt16(bytes, Take(ref offset, limit, 2, "The Gentee BWD uint16 is truncated")),
                255 => BitConverter.ToUInt32(bytes, Take(ref offset, limit, 4, "The Gentee BWD uint32 is truncated")),
                _ => 255 * (lead - 188) + bytes[Take(ref offset, limit, 1, "The Gentee two-byte BWD value is truncated")],
            };
        }

        // Decode within the already framed record. The PowerShell index keeps the original operand types.
        public static BytecodeCommand[] Decode(byte[] bytes, int offset, int limit, byte[] shifts)
        {
            if (offset < 0 || offset > limit || limit > bytes.Length)
                throw new InvalidDataException("The Gentee BWD value is outside its record");
            var commands = new List<BytecodeCommand>();
            while (offset < limit)
            {
                int start = offset;
                uint command = ReadBwd(bytes, ref offset, limit);
                object operand = null;
                if (command >= 18 && command < 236)
                {
                    switch (command)
                    {
                        case 25:
                            operand = (uint)bytes[Take(ref offset, limit, 1, "A Gentee byte literal is truncated")];
                            break;
                        case 26:
                            operand = (uint)BitConverter.ToUInt16(bytes, Take(ref offset, limit, 2, "A Gentee ushort literal is truncated"));
                            break;
                        case 27:
                            operand = BitConverter.ToUInt32(bytes, Take(ref offset, limit, 4, "A Gentee uint literal is truncated"));
                            break;
                        case 30:
                            operand = BitConverter.ToUInt64(bytes, Take(ref offset, limit, 8, "A Gentee ulong literal is truncated"));
                            break;
                        case 31:
                        case 93:
                            uint count = ReadBwd(bytes, ref offset, limit);
                            if (count > (uint)((limit - offset) / 4))
                                throw new InvalidDataException(command == 31 ? "A Gentee command-list literal is truncated" : "A Gentee assembler block is truncated");
                            offset += (int)count * 4;
                            operand = count;
                            break;
                        case 34:
                            uint length = ReadBwd(bytes, ref offset, limit);
                            if (length > (uint)(limit - offset))
                                throw new InvalidDataException("A Gentee data literal exceeds its bytecode record");
                            operand = Encoding.UTF8.GetString(bytes, offset, (int)length);
                            offset += (int)length;
                            break;
                        default:
                            // Opcodes 28, 29 and 85 use the one-BWD form in the shift table.
                            byte shift = shifts[command - 18];
                            if (shift == 7 || shift == 11)
                                operand = new object[] { ReadBwd(bytes, ref offset, limit), ReadBwd(bytes, ref offset, limit) };
                            else if (shift == 3 || shift == 5 || shift == 8)
                                operand = ReadBwd(bytes, ref offset, limit);
                            break;
                    }
                }
                commands.Add(new BytecodeCommand(commands.Count, start, command, operand));
            }
            return commands.ToArray();
        }

        // Signature fields contain variable descriptors, never executable instructions.
        // Skip their bounded serialized values without allocating unused runtime values.
        public static uint ReadParameterCount(byte[] bytes, int offset, int limit)
        {
            SkipVariable(bytes, ref offset, limit);
            return ReadBwd(bytes, ref offset, limit);
        }

        public static int FindCommands(byte[] bytes, int offset, int limit)
        {
            SkipVariable(bytes, ref offset, limit);
            uint parameters = ReadBwd(bytes, ref offset, limit);
            for (uint i = 0; i < parameters; i++)
                SkipVariable(bytes, ref offset, limit);
            uint groups = ReadBwd(bytes, ref offset, limit);
            long locals = 0;
            for (uint i = 0; i < groups; i++)
            {
                locals += ReadBwd(bytes, ref offset, limit);
                if (locals > 1000000)
                    throw new InvalidDataException("The Gentee bytecode declares excessive local variables");
            }
            for (long i = 0; i < locals; i++)
                SkipVariable(bytes, ref offset, limit);
            return offset;
        }

        public static BytecodeProjection Project(BytecodeCommand[] commands, Dictionary<uint, object> externalFunctions)
        {
            var strings = new List<string>();
            var calls = new List<object>();
            foreach (var command in commands)
            {
                if (command.Command == 34)
                    strings.Add((string)command.Operand);
                if (externalFunctions.TryGetValue(command.Command, out var external))
                    calls.Add(external);
            }
            return new BytecodeProjection(strings.ToArray(), calls.ToArray());
        }

        // Resume at the caller's inclusive array index. Only matching commands cross into
        // PowerShell; window boundaries and argument interpretation stay with the operation.
        public static IEnumerable<int> FindOpcodes(BytecodeCommand[] commands, int start, uint opcode)
        {
            for (int i = start; i < commands.Length; i++)
                if (commands[i].Command == opcode)
                    yield return i;
        }

        public static IEnumerable<int> FindOpcodes(BytecodeCommand[] commands, int start, HashSet<uint> opcodes, HashSet<uint> other = null)
        {
            if (opcodes.Count == 0 && (other == null || other.Count == 0))
                yield break;
            for (int i = start; i < commands.Length; i++)
            {
                uint opcode = commands[i].Command;
                if (opcodes.Contains(opcode) || (other != null && other.Contains(opcode)))
                    yield return i;
            }
        }

        // The decoder stores all three unsigned integer literal widths as uint. Append in
        // bytecode order so the caller's first matching MAINVAR candidate does not change.
        public static void AddIntegerLiterals(BytecodeCommand[] commands, HashSet<uint> values)
        {
            foreach (var command in commands)
                if (command.Command >= 25 && command.Command <= 27)
                    values.Add((uint)command.Operand);
        }

        // A g_list starts with the row count followed by NUL-terminated UTF-8 fields.
        // Finish decoding before any rows escape. MAINVAR probes may land in unrelated data.
        public static List<string[]> ReadList(byte[] bytes, int offset, int fieldCount, int maximumRows)
        {
            if (offset < 0 || offset > bytes.Length - 4)
                throw new InvalidDataException("The Gentee list offset is outside g_list");
            uint count = BitConverter.ToUInt32(bytes, offset);
            if (count > maximumRows)
                throw new InvalidDataException("The Gentee list exceeds the configured row-count limit");

            int cursor = offset + 4;
            var rows = new List<string[]>();
            for (int i = 0; i < count; i++)
            {
                var fields = new string[fieldCount];
                for (int j = 0; j < fieldCount; j++)
                {
                    if (cursor >= bytes.Length)
                        throw new InvalidDataException("The Gentee list is truncated");
                    int end = Array.IndexOf(bytes, (byte)0, cursor);
                    if (end < 0)
                        throw new InvalidDataException("The Gentee list contains an unterminated UTF-8 field");
                    fields[j] = Encoding.UTF8.GetString(bytes, cursor, end - cursor);
                    cursor = end + 1;
                }
                rows.Add(fields);
            }
            return rows;
        }

        private static void SkipVariable(byte[] bytes, ref int offset, int limit)
        {
            uint type = ReadBwd(bytes, ref offset, limit);
            byte flags = bytes[Take(ref offset, limit, 1, "The Gentee variable flags are truncated")];
            if ((flags & 1) != 0)
                SkipString(bytes, ref offset, limit);
            if ((flags & 2) != 0)
                ReadBwd(bytes, ref offset, limit);
            if ((flags & 4) != 0)
            {
                int dimensions = bytes[Take(ref offset, limit, 1, "The Gentee variable dimensions are truncated")];
                for (int i = 0; i < dimensions; i++)
                    ReadBwd(bytes, ref offset, limit);
            }
            if ((flags & 0x20) == 0)
                return;
            if (type == 13)
            {
                SkipString(bytes, ref offset, limit);
                return;
            }
            uint size = type switch
            {
                1 or 2 or 7 or 11 => 4,
                3 or 4 => 1,
                5 or 6 => 2,
                8 or 9 or 10 => 8,
                _ => ReadBwd(bytes, ref offset, limit),
            };
            if (size > (uint)(limit - offset))
                throw new InvalidDataException("The Gentee variable data exceeds its record");
            offset += (int)size;
        }

        private static void SkipString(byte[] bytes, ref int offset, int limit)
        {
            int end = Array.IndexOf(bytes, (byte)0, offset, limit - offset);
            if (end < 0)
                throw new InvalidDataException("The Gentee program contains an unterminated string");
            offset = end + 1;
        }

        private static int Take(ref int offset, int limit, int count, string error)
        {
            if (count > limit - offset)
                throw new InvalidDataException(error);
            int start = offset;
            offset += count;
            return start;
        }
    }
}
