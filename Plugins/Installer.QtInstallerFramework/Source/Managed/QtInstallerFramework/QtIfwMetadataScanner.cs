// SPDX-License-Identifier: GPL-3.0-or-later
#nullable enable
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml;

namespace Dumplings.InstallerParsers.QtInstallerFramework
{
    public sealed class QtIfwRccEntry
    {
        public string Name { get; }
        public string Path { get; }
        public bool Compressed { get; }
        public byte[] Data { get; }

        public QtIfwRccEntry(string name, string path, bool compressed, byte[] data)
        {
            Name = name;
            Path = path;
            Compressed = compressed;
            Data = data;
        }
    }

    public sealed class QtIfwXmlMatch
    {
        public string Source { get; }
        public string Root { get; }
        public XmlDocument Xml { get; }

        public QtIfwXmlMatch(string source, string root, XmlDocument xml)
        {
            Source = source;
            Root = root;
            Xml = xml;
        }
    }

    public sealed class QtIfwTextEvidence
    {
        public string Source { get; }
        public string Kind { get; }
        public string? Text { get; }
        public bool? OfflineOnly { get; }

        public QtIfwTextEvidence(string source, string kind, string? text, bool? offlineOnly)
        {
            Source = source;
            Kind = kind;
            Text = text;
            OfflineOnly = offlineOnly;
        }
    }

    public sealed class QtIfwMetadataScanResult
    {
        public QtIfwXmlMatch[] XmlResources { get; }
        public QtIfwTextEvidence[] TextResources { get; }

        public QtIfwMetadataScanResult(QtIfwXmlMatch[] xmlResources, QtIfwTextEvidence[] textResources)
        {
            XmlResources = xmlResources;
            TextResources = textResources;
        }
    }

    public sealed class QtIfwExtraResourceInput
    {
        public string Source { get; }
        public long Start { get; }
        public long Length { get; }

        public QtIfwExtraResourceInput(string source, long start, long length)
        {
            Source = source;
            Start = start;
            Length = length;
        }
    }

    public sealed class QtIfwJavaScriptAssignment
    {
        public string Name { get; }
        public string DeclarationKind { get; }
        public string Expression { get; }
        public bool IsResolved { get; }
        public object? Value { get; }
        public string? ValueType { get; }
        public string? ResolutionSource { get; }
        public int Line { get; }

        public QtIfwJavaScriptAssignment(
            string name,
            string declarationKind,
            string expression,
            bool isResolved,
            object? value,
            string? valueType,
            string? resolutionSource,
            int line)
        {
            Name = name;
            DeclarationKind = declarationKind;
            Expression = expression;
            IsResolved = isResolved;
            Value = value;
            ValueType = valueType;
            ResolutionSource = resolutionSource;
            Line = line;
        }
    }

    public static class QtIfwRccReader
    {
        private const int NodeSize = 14;
        private const int FlagCompressed = 0x01;
        private const int FlagDirectory = 0x02;

        public static bool HasRccMagic(ReadOnlySpan<byte> bytes)
        {
            return bytes.Length >= 20 &&
                   bytes[0] == (byte)'q' &&
                   bytes[1] == (byte)'r' &&
                   bytes[2] == (byte)'e' &&
                   bytes[3] == (byte)'s';
        }

        public static byte[] DecompressQCompress(byte[] data, int maxByteArrayLength)
        {
            if (data == null) throw new ArgumentNullException(nameof(data));
            return DecompressQCompress(data.AsSpan(), maxByteArrayLength);
        }

        public static byte[] DecompressQCompress(ReadOnlySpan<byte> data, int maxByteArrayLength)
        {
            if (data.Length < 4) throw new InvalidDataException("The compressed Qt RCC payload is truncated");
            uint expectedLength = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(0, 4));
            if (expectedLength > (uint)maxByteArrayLength)
            {
                throw new InvalidDataException($"The compressed Qt RCC payload expands too large: {expectedLength} bytes");
            }

            int payloadLen = data.Length - 4;
            byte[] rentedIn = ArrayPool<byte>.Shared.Rent(payloadLen);
            try
            {
                data.Slice(4).CopyTo(rentedIn);
                using var input = new MemoryStream(rentedIn, 0, payloadLen, writable: false);
                using var zlib = new ZLibStream(input, CompressionMode.Decompress, leaveOpen: true);

                if (expectedLength > 0)
                {
                    int targetLen = (int)expectedLength;
                    byte[] output = new byte[targetLen];
                    int total = 0;
                    while (total < targetLen)
                    {
                        int read = zlib.Read(output, total, targetLen - total);
                        if (read <= 0) break;
                        total += read;
                    }
                    if (total != targetLen)
                    {
                        throw new InvalidDataException($"The compressed Qt RCC payload expanded to {total} bytes, expected {expectedLength}");
                    }
                    if (zlib.ReadByte() >= 0)
                    {
                        throw new InvalidDataException($"The decompressed stream exceeds its declared {expectedLength}-byte length.");
                    }
                    return output;
                }
                else
                {
                    using var output = new MemoryStream();
                    byte[] chunk = ArrayPool<byte>.Shared.Rent(16384);
                    try
                    {
                        int total = 0;
                        int read;
                        while ((read = zlib.Read(chunk, 0, 16384)) > 0)
                        {
                            total += read;
                            if (total > maxByteArrayLength)
                            {
                                throw new InvalidDataException($"The compressed Qt RCC payload expands too large: {total} bytes");
                            }
                            output.Write(chunk, 0, read);
                        }
                        return output.ToArray();
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(chunk);
                    }
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(rentedIn);
            }
        }

        internal static bool TryDecompressQCompressPooled(
            ReadOnlySpan<byte> data,
            int maxByteArrayLength,
            out byte[] rentedBuffer,
            out int actualLength)
        {
            rentedBuffer = Array.Empty<byte>();
            actualLength = 0;
            if (data.Length < 4) return false;

            uint expectedLength = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(0, 4));
            if (expectedLength > (uint)maxByteArrayLength) return false;

            int payloadLen = data.Length - 4;
            byte[] rentedIn = ArrayPool<byte>.Shared.Rent(payloadLen);
            try
            {
                data.Slice(4).CopyTo(rentedIn);
                using var input = new MemoryStream(rentedIn, 0, payloadLen, writable: false);
                using var zlib = new ZLibStream(input, CompressionMode.Decompress, leaveOpen: true);

                if (expectedLength > 0)
                {
                    int targetLen = (int)expectedLength;
                    byte[] outBuf = ArrayPool<byte>.Shared.Rent(targetLen);
                    try
                    {
                        int total = 0;
                        while (total < targetLen)
                        {
                            int read = zlib.Read(outBuf, total, targetLen - total);
                            if (read <= 0) break;
                            total += read;
                        }
                        if (total != targetLen || zlib.ReadByte() >= 0)
                        {
                            ArrayPool<byte>.Shared.Return(outBuf);
                            return false;
                        }
                        rentedBuffer = outBuf;
                        actualLength = targetLen;
                        return true;
                    }
                    catch
                    {
                        ArrayPool<byte>.Shared.Return(outBuf);
                        return false;
                    }
                }
                else
                {
                    using var output = new MemoryStream();
                    byte[] chunk = ArrayPool<byte>.Shared.Rent(16384);
                    try
                    {
                        int total = 0;
                        int read;
                        while ((read = zlib.Read(chunk, 0, 16384)) > 0)
                        {
                            total += read;
                            if (total > maxByteArrayLength) return false;
                            output.Write(chunk, 0, read);
                        }
                        byte[] outBuf = ArrayPool<byte>.Shared.Rent(Math.Max(1, total));
                        if (total > 0)
                        {
                            Buffer.BlockCopy(output.GetBuffer(), 0, outBuf, 0, total);
                        }
                        rentedBuffer = outBuf;
                        actualLength = total;
                        return true;
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(chunk);
                    }
                }
            }
            catch
            {
                return false;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(rentedIn);
            }
        }

        private static string ReadRccName(ReadOnlySpan<byte> bytes, int namesOffset, uint nameOffset)
        {
            long offsetLong = (long)namesOffset + nameOffset;
            if (offsetLong < 0 || offsetLong + 6 > bytes.Length)
            {
                throw new InvalidDataException("The Qt RCC name is truncated");
            }
            int offset = (int)offsetLong;
            ushort length = BinaryPrimitives.ReadUInt16BigEndian(bytes.Slice(offset, 2));
            int stringOffset = offset + 6;
            int byteLength = length * 2;
            if (stringOffset + byteLength > bytes.Length)
            {
                throw new InvalidDataException("The Qt RCC name is truncated");
            }
            return Encoding.BigEndianUnicode.GetString(bytes.Slice(stringOffset, byteLength));
        }

        public static QtIfwRccEntry[] ParseRcc(byte[] bytes, int maxResourceCount, int maxByteArrayLength)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            return ParseRcc(bytes.AsSpan(), maxResourceCount, maxByteArrayLength);
        }

        public static QtIfwRccEntry[] ParseRcc(ReadOnlySpan<byte> bytes, int maxResourceCount, int maxByteArrayLength)
        {
            if (bytes.Length < 20) throw new InvalidDataException("The Qt RCC resource is too short");
            if (!HasRccMagic(bytes)) throw new InvalidDataException("The Qt RCC resource does not start with qres");

            uint version = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(4, 4));
            int treeOffset = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(8, 4));
            int dataOffset = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(12, 4));
            int namesOffset = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(16, 4));
            if (version != 1) throw new InvalidDataException($"Unsupported Qt RCC version: {version}");
            if (treeOffset < 0 || dataOffset < 0 || namesOffset < 0 ||
                treeOffset >= bytes.Length || dataOffset >= bytes.Length || namesOffset >= bytes.Length)
            {
                throw new InvalidDataException("The Qt RCC section offsets are invalid");
            }

            long maxTreeNodes = (bytes.Length - treeOffset) / NodeSize;
            var resources = new List<QtIfwRccEntry>();
            var visited = new HashSet<int> { 0 };
            var queue = new Queue<(int Index, string Path)>();
            queue.Enqueue((0, ":"));

            while (queue.Count > 0)
            {
                var current = queue.Dequeue();
                long nodeOffsetLong = (long)treeOffset + ((long)current.Index * NodeSize);
                if (nodeOffsetLong < 0 || nodeOffsetLong + NodeSize > bytes.Length)
                {
                    throw new InvalidDataException("The Qt RCC node table is truncated");
                }
                int nodeOffset = (int)nodeOffsetLong;

                uint nameOffset = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(nodeOffset, 4));
                ushort flags = BinaryPrimitives.ReadUInt16BigEndian(bytes.Slice(nodeOffset + 4, 2));
                bool isRoot = current.Index == 0 && current.Path == ":";
                string name = isRoot ? string.Empty : ReadRccName(bytes, namesOffset, nameOffset);
                string path = isRoot ? ":" : (current.Path == ":" ? $":/{name}" : $"{current.Path}/{name}");

                if ((flags & FlagDirectory) != 0)
                {
                    int childCount = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(nodeOffset + 6, 4));
                    int childOffset = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(nodeOffset + 10, 4));
                    if (childCount < 0 || childCount > maxResourceCount)
                    {
                        throw new InvalidDataException($"Invalid Qt RCC child count: {childCount}");
                    }
                    if (childOffset < 0 || (long)childOffset + childCount > maxTreeNodes)
                    {
                        throw new InvalidDataException("The Qt RCC child range exceeds the node table");
                    }
                    for (int i = 0; i < childCount; i++)
                    {
                        int childIndex = childOffset + i;
                        if (!visited.Add(childIndex))
                        {
                            throw new InvalidDataException($"Cyclic or duplicate Qt RCC node index: {childIndex}");
                        }
                        if (visited.Count - 1 > maxResourceCount)
                        {
                            throw new InvalidDataException($"Qt RCC node count exceeds the limit: {maxResourceCount}");
                        }
                        queue.Enqueue((childIndex, path));
                    }
                }
                else
                {
                    long blobOffsetLong = (long)dataOffset + BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(nodeOffset + 10, 4));
                    if (blobOffsetLong < 0 || blobOffsetLong + 4 > bytes.Length)
                    {
                        throw new InvalidDataException("The Qt RCC payload is truncated");
                    }
                    int blobOffset = (int)blobOffsetLong;
                    int dataLength = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(blobOffset, 4));
                    int payloadOffset = blobOffset + 4;
                    if (dataLength < 0 || dataLength > bytes.Length - payloadOffset)
                    {
                        throw new InvalidDataException("The Qt RCC payload is truncated");
                    }

                    bool compressed = (flags & FlagCompressed) != 0;
                    byte[] payload;
                    if (compressed)
                    {
                        payload = DecompressQCompress(bytes.Slice(payloadOffset, dataLength), maxByteArrayLength);
                    }
                    else
                    {
                        payload = new byte[dataLength];
                        bytes.Slice(payloadOffset, dataLength).CopyTo(payload);
                    }
                    resources.Add(new QtIfwRccEntry(name, path, compressed, payload));
                }
            }

            return resources.ToArray();
        }

        internal delegate void RccLeafVisitor(string path, ReadOnlySpan<byte> data);

        internal static bool TryWalkRccPooled(
            ReadOnlySpan<byte> bytes,
            int maxResourceCount,
            int maxByteArrayLength,
            RccLeafVisitor visitor,
            out int leafCount)
        {
            leafCount = 0;
            if (!HasRccMagic(bytes)) return false;

            uint version = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(4, 4));
            int treeOffset = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(8, 4));
            int dataOffset = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(12, 4));
            int namesOffset = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(16, 4));
            if (version != 1 || treeOffset < 0 || dataOffset < 0 || namesOffset < 0 ||
                treeOffset >= bytes.Length || dataOffset >= bytes.Length || namesOffset >= bytes.Length)
            {
                return false;
            }

            long maxTreeNodes = (bytes.Length - treeOffset) / NodeSize;
            var leaves = new List<(string Path, int PayloadOffset, int DataLength, bool Compressed)>();
            var visited = new HashSet<int> { 0 };
            var queue = new Queue<(int Index, string Path)>();
            queue.Enqueue((0, ":"));

            try
            {
                while (queue.Count > 0)
                {
                    var current = queue.Dequeue();
                    long nodeOffsetLong = (long)treeOffset + ((long)current.Index * NodeSize);
                    if (nodeOffsetLong < 0 || nodeOffsetLong + NodeSize > bytes.Length) return false;
                    int nodeOffset = (int)nodeOffsetLong;

                    uint nameOffset = BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(nodeOffset, 4));
                    ushort flags = BinaryPrimitives.ReadUInt16BigEndian(bytes.Slice(nodeOffset + 4, 2));
                    bool isRoot = current.Index == 0 && current.Path == ":";
                    string name = isRoot ? string.Empty : ReadRccName(bytes, namesOffset, nameOffset);
                    string path = isRoot ? ":" : (current.Path == ":" ? $":/{name}" : $"{current.Path}/{name}");

                    if ((flags & FlagDirectory) != 0)
                    {
                        int childCount = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(nodeOffset + 6, 4));
                        int childOffset = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(nodeOffset + 10, 4));
                        if (childCount < 0 || childCount > maxResourceCount) return false;
                        if (childOffset < 0 || (long)childOffset + childCount > maxTreeNodes) return false;
                        for (int i = 0; i < childCount; i++)
                        {
                            int childIndex = childOffset + i;
                            if (!visited.Add(childIndex) || visited.Count - 1 > maxResourceCount) return false;
                            queue.Enqueue((childIndex, path));
                        }
                    }
                    else
                    {
                        long blobOffsetLong = (long)dataOffset + BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(nodeOffset + 10, 4));
                        if (blobOffsetLong < 0 || blobOffsetLong + 4 > bytes.Length) return false;
                        int blobOffset = (int)blobOffsetLong;
                        int dataLength = (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.Slice(blobOffset, 4));
                        int payloadOffset = blobOffset + 4;
                        if (dataLength < 0 || dataLength > bytes.Length - payloadOffset) return false;
                        leaves.Add((path, payloadOffset, dataLength, (flags & FlagCompressed) != 0));
                    }
                }
            }
            catch
            {
                return false;
            }

            // Validate and visit leaves sequentially; decompress compressed leaves into pooled buffers.
            for (int i = 0; i < leaves.Count; i++)
            {
                var leaf = leaves[i];
                ReadOnlySpan<byte> raw = bytes.Slice(leaf.PayloadOffset, leaf.DataLength);
                if (leaf.Compressed)
                {
                    if (!TryDecompressQCompressPooled(raw, maxByteArrayLength, out byte[] rented, out int actualLen))
                    {
                        return false;
                    }
                    try
                    {
                        leafCount++;
                        visitor(leaf.Path, rented.AsSpan(0, actualLen));
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(rented);
                    }
                }
                else
                {
                    leafCount++;
                    visitor(leaf.Path, raw);
                }
            }

            return true;
        }
    }

    public static class QtIfwMetadataScanner
    {
        private static readonly byte[] TagInstallerLower = Encoding.ASCII.GetBytes("<installer");
        private static readonly byte[] TagUpdatesLower = Encoding.ASCII.GetBytes("<updates");
        private static readonly byte[] TagPackageLower = Encoding.ASCII.GetBytes("<package");
        private static readonly byte[] TagPackageUpdateLower = Encoding.ASCII.GetBytes("<packageupdate");

        private static readonly Regex[] XmlPatterns =
        {
            new Regex(@"<Installer\b[\s\S]*?</Installer>", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled),
            new Regex(@"<Updates\b[\s\S]*?</Updates>", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled),
            new Regex(@"<Package\b[\s\S]*?</Package>", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled),
            new Regex(@"<PackageUpdate\b[\s\S]*?</PackageUpdate>", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled)
        };

        private static readonly byte[][] XmlTagPrefixes =
        {
            TagInstallerLower,
            TagUpdatesLower,
            TagPackageLower,
            TagPackageUpdateLower
        };

        private static readonly byte[][] TextKeywordPrefixesLower =
        {
            Encoding.ASCII.GetBytes("function"),
            Encoding.ASCII.GetBytes("allusers"),
            Encoding.ASCII.GetBytes("disablecommandlineinterface"),
            Encoding.ASCII.GetBytes("requiresadminrights"),
            Encoding.ASCII.GetBytes("admintargetdir"),
            Encoding.ASCII.GetBytes("targetdir"),
            Encoding.ASCII.GetBytes("productuuid")
        };

        private static readonly Regex JsExtensionRegex = new Regex(@"\.(?:js|qs)$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);
        private static readonly Regex JsFunctionRegex = new Regex(@"^\s*function\s+(?:Controller|Component)\s*\(", RegexOptions.Multiline | RegexOptions.CultureInvariant | RegexOptions.Compiled);
        private static readonly Regex TextEvidenceRegex = new Regex(@"\b(AllUsers|DisableCommandLineInterface|RequiresAdminRights|AdminTargetDir|TargetDir|ProductUUID)\b", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);
        private static readonly Regex IniSectionRegex = new Regex(@"^[ \t]*\[([^\r\n]+)\][ \t]*\r?$", RegexOptions.Multiline | RegexOptions.CultureInvariant | RegexOptions.Compiled);
        private static readonly Regex IniOfflineOnlyRegex = new Regex(@"^[ \t]*offlineOnly[ \t]*=[ \t]*([^\r\n]+)\r?$", RegexOptions.Multiline | RegexOptions.CultureInvariant | RegexOptions.Compiled);

        private static bool ContainsAsciiIgnoreCase(ReadOnlySpan<byte> haystack, ReadOnlySpan<byte> lowerNeedle)
        {
            if (haystack.Length < lowerNeedle.Length) return false;
            byte firstLower = lowerNeedle[0];
            bool isLetter = firstLower >= (byte)'a' && firstLower <= (byte)'z';
            byte firstUpper = isLetter ? (byte)(firstLower & ~0x20) : firstLower;

            int offset = 0;
            int limit = haystack.Length - lowerNeedle.Length;
            while (offset <= limit)
            {
                int rel = isLetter
                    ? haystack.Slice(offset, limit - offset + 1).IndexOfAny(firstLower, firstUpper)
                    : haystack.Slice(offset, limit - offset + 1).IndexOf(firstLower);
                if (rel < 0) return false;
                int pos = offset + rel;
                bool match = true;
                for (int i = 1; i < lowerNeedle.Length; i++)
                {
                    byte b = haystack[pos + i];
                    if ((uint)(b - 'A') <= ('Z' - 'A')) b = (byte)(b | 0x20);
                    if (b != lowerNeedle[i])
                    {
                        match = false;
                        break;
                    }
                }
                if (match) return true;
                offset = pos + 1;
            }
            return false;
        }

        private static void ExtractXmlMatches(ReadOnlySpan<byte> bytes, string source, int maxXmlScanBytes, List<QtIfwXmlMatch> output)
        {
            if (bytes.Length > maxXmlScanBytes || bytes.Length < 10) return;

            int hitMask = 0;
            for (int i = 0; i < XmlTagPrefixes.Length; i++)
            {
                if (ContainsAsciiIgnoreCase(bytes, XmlTagPrefixes[i]))
                {
                    hitMask |= (1 << i);
                }
            }
            if (hitMask == 0) return;

            string text = Encoding.UTF8.GetString(bytes);
            var settings = new XmlReaderSettings
            {
                DtdProcessing = DtdProcessing.Prohibit,
                XmlResolver = null,
                MaxCharactersInDocument = maxXmlScanBytes
            };

            for (int i = 0; i < XmlPatterns.Length; i++)
            {
                if ((hitMask & (1 << i)) == 0) continue;
                MatchCollection matches = XmlPatterns[i].Matches(text);
                for (int m = 0; m < matches.Count; m++)
                {
                    try
                    {
                        using var sr = new StringReader(matches[m].Value);
                        using var xr = XmlReader.Create(sr, settings);
                        var doc = new XmlDocument { XmlResolver = null };
                        doc.Load(xr);
                        if (doc.DocumentElement != null)
                        {
                            output.Add(new QtIfwXmlMatch(source, doc.DocumentElement.LocalName, doc));
                        }
                    }
                    catch
                    {
                        // Ignore XML-looking byte sequences that are not complete XML documents.
                    }
                }
            }
        }

        private static void ExtractTextEvidence(ReadOnlySpan<byte> bytes, string source, int maxTextEvidenceBytes, List<QtIfwTextEvidence> output)
        {
            if (bytes.Length > maxTextEvidenceBytes) return;

            if (string.Equals(source, ":/config/config-internal.ini", StringComparison.Ordinal))
            {
                string iniText = Encoding.UTF8.GetString(bytes);
                MatchCollection sections = IniSectionRegex.Matches(iniText);
                MatchCollection modes = IniOfflineOnlyRegex.Matches(iniText);
                string? mode = modes.Count == 1 ? modes[0].Groups[1].Value.Trim() : null;
                if ((string.Equals(mode, "true", StringComparison.Ordinal) || string.Equals(mode, "false", StringComparison.Ordinal)) &&
                    sections.Count == 1 &&
                    string.Equals(sections[0].Groups[1].Value, "General", StringComparison.Ordinal) &&
                    sections[0].Index < modes[0].Index)
                {
                    output.Add(new QtIfwTextEvidence(source, "BuilderOfflineMode", null, string.Equals(mode, "true", StringComparison.Ordinal)));
                }
                return;
            }

            bool isJsByName = JsExtensionRegex.IsMatch(source);
            if (!isJsByName)
            {
                bool anyKeyword = false;
                for (int i = 0; i < TextKeywordPrefixesLower.Length; i++)
                {
                    if (ContainsAsciiIgnoreCase(bytes, TextKeywordPrefixesLower[i]))
                    {
                        anyKeyword = true;
                        break;
                    }
                }
                if (!anyKeyword) return;
            }

            string text = Encoding.UTF8.GetString(bytes);
            bool isJs = isJsByName || JsFunctionRegex.IsMatch(text);
            if (isJs || TextEvidenceRegex.IsMatch(text))
            {
                output.Add(new QtIfwTextEvidence(source, isJs ? "JavaScript" : "TextEvidence", text, null));
            }
        }

        private const int MaxRccNestingDepth = 16;

        private static void ScanBufferCombined(
            ReadOnlySpan<byte> bytes,
            string source,
            bool collectXml,
            bool collectText,
            int maxResourceCount,
            int maxByteArrayLength,
            int maxXmlScanBytes,
            int maxTextEvidenceBytes,
            List<QtIfwXmlMatch> xmlOutput,
            List<QtIfwTextEvidence> textOutput,
            int rccDepth = 0)
        {
            bool allowXml = collectXml && bytes.Length <= maxXmlScanBytes;
            bool allowText = collectText && bytes.Length <= maxTextEvidenceBytes;
            if (!allowXml && !allowText) return;

            int rccLeafCount = 0;
            bool parsedRcc = false;
            if (rccDepth < MaxRccNestingDepth && QtIfwRccReader.HasRccMagic(bytes))
            {
                int xmlMark = xmlOutput.Count;
                int textMark = textOutput.Count;
                parsedRcc = QtIfwRccReader.TryWalkRccPooled(
                    bytes,
                    maxResourceCount,
                    maxByteArrayLength,
                    (leafPath, leafData) =>
                    {
                        ScanBufferCombined(
                            leafData,
                            leafPath,
                            allowXml,
                            allowText,
                            maxResourceCount,
                            maxByteArrayLength,
                            maxXmlScanBytes,
                            maxTextEvidenceBytes,
                            xmlOutput,
                            textOutput,
                            rccDepth + 1);
                    },
                    out rccLeafCount);
                if (!parsedRcc)
                {
                    if (xmlOutput.Count > xmlMark) xmlOutput.RemoveRange(xmlMark, xmlOutput.Count - xmlMark);
                    if (textOutput.Count > textMark) textOutput.RemoveRange(textMark, textOutput.Count - textMark);
                    rccLeafCount = 0;
                }
            }

            if (allowXml)
            {
                ExtractXmlMatches(bytes, source, maxXmlScanBytes, xmlOutput);
            }

            if (allowText && !(parsedRcc && rccLeafCount > 0))
            {
                ExtractTextEvidence(bytes, source, maxTextEvidenceBytes, textOutput);
            }
        }

        public static QtIfwXmlMatch[] ScanXmlBytes(byte[] bytes, string source, int maxResourceCount, int maxByteArrayLength, int maxXmlScanBytes)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            var xmlOutput = new List<QtIfwXmlMatch>();
            var textOutput = new List<QtIfwTextEvidence>();
            ScanBufferCombined(bytes, source, true, false, maxResourceCount, maxByteArrayLength, maxXmlScanBytes, 0, xmlOutput, textOutput);
            return xmlOutput.ToArray();
        }

        public static QtIfwTextEvidence[] ScanTextBytes(byte[] bytes, string source, int maxResourceCount, int maxByteArrayLength, int maxTextEvidenceBytes)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            var xmlOutput = new List<QtIfwXmlMatch>();
            var textOutput = new List<QtIfwTextEvidence>();
            ScanBufferCombined(bytes, source, false, true, maxResourceCount, maxByteArrayLength, 0, maxTextEvidenceBytes, xmlOutput, textOutput);
            return textOutput.ToArray();
        }

        public static QtIfwMetadataScanResult ScanAll(
            Stream stream,
            QtIfwRange[]? metaSegments,
            QtIfwExtraResourceInput[]? extraResources,
            bool collectXml,
            bool collectText,
            int maxResourceCount,
            int maxByteArrayLength,
            int maxXmlScanBytes,
            int maxTextEvidenceBytes)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));

            long originalPosition = stream.Position;
            var xmlOutput = new List<QtIfwXmlMatch>();
            var textOutput = new List<QtIfwTextEvidence>();
            try
            {
                if (metaSegments != null)
                {
                    for (int i = 0; i < metaSegments.Length; i++)
                    {
                        QtIfwRange seg = metaSegments[i];
                        if (seg.Length > maxByteArrayLength)
                        {
                            throw new InvalidDataException($"Qt Installer Framework read range is too large: {seg.Length} bytes");
                        }
                        int len = (int)seg.Length;
                        byte[] rented = ArrayPool<byte>.Shared.Rent(Math.Max(1, len));
                        try
                        {
                            if (len > 0) QtIfwBinaryReader.ReadExactAt(stream, seg.Start, rented, len);
                            ScanBufferCombined(
                                rented.AsSpan(0, len),
                                $"MetaResource[{i}]",
                                collectXml,
                                collectText,
                                maxResourceCount,
                                maxByteArrayLength,
                                maxXmlScanBytes,
                                maxTextEvidenceBytes,
                                xmlOutput,
                                textOutput);
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(rented);
                        }
                    }
                }

                if (extraResources != null)
                {
                    for (int i = 0; i < extraResources.Length; i++)
                    {
                        QtIfwExtraResourceInput extra = extraResources[i];
                        bool doXml = collectXml && extra.Length <= maxXmlScanBytes;
                        bool doText = collectText && extra.Length <= maxTextEvidenceBytes;
                        if (!doXml && !doText) continue;
                        if (extra.Length > maxByteArrayLength)
                        {
                            throw new InvalidDataException($"Qt Installer Framework read range is too large: {extra.Length} bytes");
                        }
                        int len = (int)extra.Length;
                        byte[] rented = ArrayPool<byte>.Shared.Rent(Math.Max(1, len));
                        try
                        {
                            if (len > 0) QtIfwBinaryReader.ReadExactAt(stream, extra.Start, rented, len);
                            ScanBufferCombined(
                                rented.AsSpan(0, len),
                                extra.Source,
                                doXml,
                                doText,
                                maxResourceCount,
                                maxByteArrayLength,
                                maxXmlScanBytes,
                                maxTextEvidenceBytes,
                                xmlOutput,
                                textOutput);
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(rented);
                        }
                    }
                }

                return new QtIfwMetadataScanResult(xmlOutput.ToArray(), textOutput.ToArray());
            }
            finally
            {
                stream.Position = originalPosition;
            }
        }
    }

    public static class QtIfwJavaScriptAnalyzer
    {
        private static readonly Regex AssignmentRegex = new Regex(
            @"^[\t ]*(?:(?<declaration>var|let|const)\s+)?(?<name>(?:this\.)?[A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*)\s*=(?!=|>)\s*(?<expression>[^\r\n;]+)\s*;?",
            RegexOptions.Multiline | RegexOptions.CultureInvariant | RegexOptions.Compiled);

        private static readonly Regex HexNumberRegex = new Regex(@"^[+-]?0[xX](?<hex>[0-9A-Fa-f]+)$", RegexOptions.CultureInvariant | RegexOptions.Compiled);
        private static readonly Regex DecimalNumberRegex = new Regex(@"^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$", RegexOptions.CultureInvariant | RegexOptions.Compiled);
        private static readonly Regex IntegerRegex = new Regex(@"^[+-]?\d+$", RegexOptions.CultureInvariant | RegexOptions.Compiled);
        private static readonly Regex ValueCallRegex = new Regex(@"^(?<receiver>installer|component)\.value\(\s*(?<name>[""'][^""']*[""'])\s*\)$", RegexOptions.CultureInvariant | RegexOptions.Compiled);
        private static readonly Regex IdentifierRegex = new Regex(@"^(?:this\.)?[A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*$", RegexOptions.CultureInvariant | RegexOptions.Compiled);

        private static bool IsHexDigit(char c) =>
            (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');

        private static bool TryDecodeStringLiteral(string expression, out string? value)
        {
            value = null;
            if (expression.Length < 2) return false;
            char quote = expression[0];
            if ((quote != '\'' && quote != '"') || expression[expression.Length - 1] != quote) return false;

            var sb = new StringBuilder(expression.Length - 2);
            int end = expression.Length - 1;
            for (int i = 1; i < end; i++)
            {
                char ch = expression[i];
                if (ch != '\\')
                {
                    if (ch == quote) return false;
                    sb.Append(ch);
                    continue;
                }

                i++;
                if (i >= end) return false;
                char esc = expression[i];
                switch (esc)
                {
                    case '\'': sb.Append('\''); break;
                    case '"': sb.Append('"'); break;
                    case '\\': sb.Append('\\'); break;
                    case 'b': sb.Append('\b'); break;
                    case 'f': sb.Append('\f'); break;
                    case 'n': sb.Append('\n'); break;
                    case 'r': sb.Append('\r'); break;
                    case 't': sb.Append('\t'); break;
                    case 'v': sb.Append('\v'); break;
                    case '0':
                        if (i + 1 < end && char.IsDigit(expression[i + 1])) return false;
                        sb.Append('\0');
                        break;
                    case 'x':
                        if (i + 2 >= end || !IsHexDigit(expression[i + 1]) || !IsHexDigit(expression[i + 2])) return false;
                        sb.Append((char)Convert.ToUInt16(expression.Substring(i + 1, 2), 16));
                        i += 2;
                        break;
                    case 'u':
                        if (i + 4 >= end ||
                            !IsHexDigit(expression[i + 1]) || !IsHexDigit(expression[i + 2]) ||
                            !IsHexDigit(expression[i + 3]) || !IsHexDigit(expression[i + 4])) return false;
                        sb.Append((char)Convert.ToUInt16(expression.Substring(i + 1, 4), 16));
                        i += 4;
                        break;
                    default:
                        return false;
                }
            }

            value = sb.ToString();
            return true;
        }

        private static (bool IsResolved, object? Value, string? ValueType, string? ResolutionSource) ResolveValue(
            string expression,
            Dictionary<string, QtIfwJavaScriptAssignment> variableState,
            IDictionary installerValues)
        {
            string candidate = expression.Trim();
            if (candidate.Length >= 2 && (candidate[0] == '\'' || candidate[0] == '"'))
            {
                if (TryDecodeStringLiteral(candidate, out string? strVal))
                {
                    return (true, strVal, "String", "Literal");
                }
            }
            if (string.Equals(candidate, "true", StringComparison.Ordinal) || string.Equals(candidate, "false", StringComparison.Ordinal))
            {
                return (true, string.Equals(candidate, "true", StringComparison.Ordinal), "Boolean", "Literal");
            }
            if (string.Equals(candidate, "null", StringComparison.Ordinal))
            {
                return (true, null, "Null", "Literal");
            }

            Match hexMatch = HexNumberRegex.Match(candidate);
            if (hexMatch.Success)
            {
                try
                {
                    long hexVal = Convert.ToInt64(hexMatch.Groups["hex"].Value, 16);
                    if (candidate[0] == '-') hexVal = -hexVal;
                    return (true, hexVal, "Number", "Literal");
                }
                catch
                {
                    // Oversized numeric literals remain unresolved.
                }
            }

            if (DecimalNumberRegex.IsMatch(candidate))
            {
                if (IntegerRegex.IsMatch(candidate) &&
                    long.TryParse(candidate, NumberStyles.Integer, CultureInfo.InvariantCulture, out long intVal))
                {
                    return (true, intVal, "Number", "Literal");
                }
                if (double.TryParse(candidate, NumberStyles.Float, CultureInfo.InvariantCulture, out double dblVal))
                {
                    return (true, dblVal, "Number", "Literal");
                }
            }

            Match valueCall = ValueCallRegex.Match(candidate);
            if (valueCall.Success)
            {
                if (TryDecodeStringLiteral(valueCall.Groups["name"].Value, out string? keyName) &&
                    keyName != null &&
                    installerValues.Contains(keyName))
                {
                    return (true, installerValues[keyName], "String", $"{valueCall.Groups["receiver"].Value}.value/config.xml");
                }
            }

            if (IdentifierRegex.IsMatch(candidate) && variableState.TryGetValue(candidate, out QtIfwJavaScriptAssignment? prior) && prior.IsResolved)
            {
                return (true, prior.Value, prior.ValueType, $"Variable:{candidate}");
            }

            return (false, null, null, null);
        }

        public static QtIfwJavaScriptAssignment[] GetVariableAssignments(string text, IDictionary installerValues, int maxAssignmentCount)
        {
            if (text == null) throw new ArgumentNullException(nameof(text));
            if (installerValues == null) throw new ArgumentNullException(nameof(installerValues));
            if (text.Length == 0) return Array.Empty<QtIfwJavaScriptAssignment>();

            char[] mask = ArrayPool<char>.Shared.Rent(text.Length);
            string maskedText;
            try
            {
                text.CopyTo(0, mask, 0, text.Length);
                int len = text.Length;
                int state = 0; // 0=Code, 1=LineComment, 2=BlockComment, 3=Template, 4=SingleQuote, 5=DoubleQuote
                bool escaped = false;

                for (int i = 0; i < len; i++)
                {
                    char ch = mask[i];
                    char next = (i + 1) < len ? mask[i + 1] : '\0';

                    switch (state)
                    {
                        case 1: // LineComment
                            if (ch == '\r' || ch == '\n') state = 0;
                            else mask[i] = ' ';
                            continue;
                        case 2: // BlockComment
                            if (ch == '*' && next == '/')
                            {
                                mask[i] = ' ';
                                mask[i + 1] = ' ';
                                i++;
                                state = 0;
                            }
                            else if (ch != '\r' && ch != '\n')
                            {
                                mask[i] = ' ';
                            }
                            continue;
                        case 3: // Template
                            if (ch != '\r' && ch != '\n') mask[i] = 'x';
                            if (escaped) escaped = false;
                            else if (ch == '\\') escaped = true;
                            else if (ch == '`') state = 0;
                            continue;
                        case 4: // SingleQuote
                            if (escaped) escaped = false;
                            else if (ch == '\\') escaped = true;
                            else if (ch == '\'') state = 0;
                            if (state != 0 && ch != '\r' && ch != '\n') mask[i] = 'x';
                            continue;
                        case 5: // DoubleQuote
                            if (escaped) escaped = false;
                            else if (ch == '\\') escaped = true;
                            else if (ch == '"') state = 0;
                            if (state != 0 && ch != '\r' && ch != '\n') mask[i] = 'x';
                            continue;
                    }

                    if (ch == '/' && next == '/')
                    {
                        mask[i] = ' ';
                        mask[i + 1] = ' ';
                        i++;
                        state = 1;
                    }
                    else if (ch == '/' && next == '*')
                    {
                        mask[i] = ' ';
                        mask[i + 1] = ' ';
                        i++;
                        state = 2;
                    }
                    else if (ch == '\'')
                    {
                        state = 4;
                    }
                    else if (ch == '"')
                    {
                        state = 5;
                    }
                    else if (ch == '`')
                    {
                        mask[i] = 'x';
                        state = 3;
                    }
                }

                maskedText = new string(mask, 0, len);
            }
            finally
            {
                ArrayPool<char>.Shared.Return(mask);
            }

            MatchCollection matches = AssignmentRegex.Matches(maskedText);
            if (matches.Count > maxAssignmentCount)
            {
                throw new InvalidDataException($"The Qt Installer Framework JavaScript contains more than {maxAssignmentCount} indexed assignments");
            }

            var assignments = new QtIfwJavaScriptAssignment[matches.Count];
            var variableState = new Dictionary<string, QtIfwJavaScriptAssignment>(StringComparer.Ordinal);
            int line = 1;
            int lineScanOffset = 0;

            for (int m = 0; m < matches.Count; m++)
            {
                Match match = matches[m];
                int nl;
                while ((nl = text.IndexOf('\n', lineScanOffset)) >= 0 && nl < match.Index)
                {
                    line++;
                    lineScanOffset = nl + 1;
                }

                string name = match.Groups["name"].Value;
                Group exprGroup = match.Groups["expression"];
                string maskedExpr = exprGroup.Value;
                int leadingWs = maskedExpr.Length - maskedExpr.TrimStart().Length;
                int exprLen = maskedExpr.Trim().Length;
                string expression = exprLen > 0 ? text.Substring(exprGroup.Index + leadingWs, exprLen) : string.Empty;

                var resolved = ResolveValue(expression, variableState, installerValues);
                string declKind = match.Groups["declaration"].Success ? match.Groups["declaration"].Value : "Assignment";
                var assignment = new QtIfwJavaScriptAssignment(
                    name,
                    declKind,
                    expression,
                    resolved.IsResolved,
                    resolved.Value,
                    resolved.ValueType,
                    resolved.ResolutionSource,
                    line);

                assignments[m] = assignment;
                variableState[name] = assignment;
            }

            return assignments;
        }
    }
}
