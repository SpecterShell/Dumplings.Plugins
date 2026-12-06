// SPDX-License-Identifier: Apache-2.0
// Independently implemented from binary observations and public InstallShield documentation.

namespace Dumplings.InstallShield.InstallScript
{
    using System;
    using System.Buffers.Binary;
    using System.Collections.Generic;
    using System.IO;
    using System.Runtime.CompilerServices;
    using System.Runtime.InteropServices;
    using System.Runtime.Intrinsics;
    using System.Text;
    using System.Text.RegularExpressions;

    public sealed class InstallScriptDecodedStreamResult
    {
        internal InstallScriptDecodedStreamResult(
            string path,
            byte[] bytes,
            bool wasScrambled,
            uint checksum,
            ushort headerValue,
            int markerOffset,
            string copyrightMarker,
            string headerKind,
            string supportStatus)
        {
            Path = path;
            Bytes = bytes;
            WasScrambled = wasScrambled;
            Checksum = checksum;
            HeaderValue = headerValue;
            MarkerOffset = markerOffset;
            CopyrightMarker = copyrightMarker;
            HeaderKind = headerKind;
            SupportStatus = supportStatus;
        }

        public string Path { get; private set; }
        public byte[] Bytes { get; private set; }
        public bool WasScrambled { get; private set; }
        public uint Checksum { get; private set; }
        public ushort HeaderValue { get; private set; }
        public int MarkerOffset { get; private set; }
        public string CopyrightMarker { get; private set; }
        public string HeaderKind { get; private set; }
        public string SupportStatus { get; private set; }
        public string Format { get { return HeaderKind; } }
    }

    public sealed class InstallScriptStringScanResult
    {
        internal InstallScriptStringScanResult(
            string[] strings,
            string[] symbols,
            string[] installOperations,
            string[] responseReferences,
            string[] arpRuntimeEvidence)
        {
            Strings = strings;
            Symbols = symbols;
            InstallOperations = installOperations;
            ResponseReferences = responseReferences;
            ArpRuntimeEvidence = arpRuntimeEvidence;
        }

        public string[] Strings { get; private set; }
        public string[] Symbols { get; private set; }
        public string[] InstallOperations { get; private set; }
        public string[] ResponseReferences { get; private set; }
        public string[] ArpRuntimeEvidence { get; private set; }
    }

    /// <summary>
    /// High-throughput InstallScript descrambling, header classification, and
    /// bounded string-evidence extraction using Span&lt;T&gt; without per-byte allocations.
    /// </summary>
    public static class InstallScriptScanner
    {
        private static readonly byte[] DescrambleTable = BuildDescrambleTable();
        private static readonly byte[] Mod71Tile = BuildMod71Tile();

        private static byte[] BuildMod71Tile()
        {
            var tile = new byte[71 + 32];
            for (var i = 0; i < tile.Length; i++) tile[i] = (byte)(i % 71);
            return tile;
        }
        private static readonly string[] CopyrightMarkers = new[]
        {
            "Copyright (c) 1990-2002 InstallShield Software Corp. All Rights Reserved.",
            "Copyright (c) 1990-1999 Stirling Technologies, Ltd. All Rights Reserved."
        };
        private static readonly char[] SymbolTrimChars = new[] { '?', '!', ';', ':' };
        private static readonly Regex InstallOperationRegex = new Regex(
            @"^(?:FeatureTransferData|ComponentMoveData|CopyFile|XCopyFile|LaunchApp(?:AndWait)?|RegDBSet|AddFolderIcon|CreateDir)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);
        private static readonly Regex ResponseReferenceRegex = new Regex(
            @"(?:setup\.iss|response file|ResponseResult|InstallShield Silent)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);
        private static readonly HashSet<string> ArpRuntimeSymbols = new HashSet<string>(StringComparer.Ordinal)
        {
            "MaintenanceStart", "DeinstallStart", "OnMoveData", "OnCustomizeUninstInfo",
            "ProductGuid", "DisplayName", "DisplayVersion", "Publisher", "UninstallKey"
        };
        private const string UninstallRegistryPrefix = @"Software\Microsoft\Windows\CurrentVersion\Uninstall";

        private static byte[] BuildDescrambleTable()
        {
            var table = new byte[256];
            for (var index = 0; index < 256; index++)
            {
                var value = index ^ 0xF1;
                table[index] = (byte)(((value >> 2) | (value << 6)) & 0xFF);
            }
            return table;
        }

        public static void DescrambleInPlace(Span<byte> bytes)
        {
            DescrambleSpan(bytes, bytes);
        }

        public static byte[] DescrambleCopy(byte[] bytes)
        {
            if (bytes == null) throw new ArgumentNullException("bytes");
            var output = new byte[bytes.Length];
            DescrambleSpan(bytes, output);
            return output;
        }

        private static void DescrambleSpan(ReadOnlySpan<byte> src, Span<byte> dst)
        {
            int length = src.Length;
            int index = 0;
            int mod71 = 0;
            if (length >= 16)
            {
                ref byte srcRef = ref MemoryMarshal.GetReference(src);
                ref byte dstRef = ref MemoryMarshal.GetReference(dst);
                ref byte tileRef = ref MemoryMarshal.GetArrayDataReference(Mod71Tile);
                if (Vector256.IsHardwareAccelerated && length >= 32)
                {
                    Vector256<byte> xorMask = Vector256.Create((byte)0xF1);
                    Vector256<byte> loMask = Vector256.Create((byte)0x3F);
                    Vector256<byte> hiMask = Vector256.Create((byte)0xC0);
                    int limit32 = length - 32;
                    for (; index <= limit32; index += 32)
                    {
                        Vector256<byte> x = Vector256.LoadUnsafe(ref srcRef, (nuint)index) ^ xorMask;
                        Vector256<ushort> u = x.AsUInt16();
                        Vector256<byte> rot = ((u >> 2).AsByte() & loMask) | ((u << 6).AsByte() & hiMask);
                        Vector256<byte> m = Vector256.LoadUnsafe(ref tileRef, (nuint)mod71);
                        Vector256.StoreUnsafe(rot - m, ref dstRef, (nuint)index);
                        mod71 += 32;
                        if (mod71 >= 71) mod71 -= 71;
                    }
                }
                if (Vector128.IsHardwareAccelerated && length - index >= 16)
                {
                    Vector128<byte> xorMask = Vector128.Create((byte)0xF1);
                    Vector128<byte> loMask = Vector128.Create((byte)0x3F);
                    Vector128<byte> hiMask = Vector128.Create((byte)0xC0);
                    int limit16 = length - 16;
                    for (; index <= limit16; index += 16)
                    {
                        Vector128<byte> x = Vector128.LoadUnsafe(ref srcRef, (nuint)index) ^ xorMask;
                        Vector128<ushort> u = x.AsUInt16();
                        Vector128<byte> rot = ((u >> 2).AsByte() & loMask) | ((u << 6).AsByte() & hiMask);
                        Vector128<byte> m = Vector128.LoadUnsafe(ref tileRef, (nuint)mod71);
                        Vector128.StoreUnsafe(rot - m, ref dstRef, (nuint)index);
                        mod71 += 16;
                        if (mod71 >= 71) mod71 -= 71;
                    }
                }
            }
            var table = DescrambleTable;
            for (; index < length; index++)
            {
                dst[index] = unchecked((byte)(table[src[index]] - mod71));
                if (++mod71 == 71) mod71 = 0;
            }
        }

        public static InstallScriptDecodedStreamResult DecodeFile(string path, int maximumBytes)
        {
            if (string.IsNullOrWhiteSpace(path)) throw new ArgumentException("A compiled InstallScript path is required.", "path");
            if (maximumBytes < 4) throw new ArgumentOutOfRangeException("maximumBytes");

            var fullPath = Path.GetFullPath(path);
            byte[] bytes;
            using (var stream = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            {
                if (stream.Length < 4) throw new InvalidDataException("The compiled InstallScript file is truncated.");
                if (stream.Length > maximumBytes)
                    throw new InvalidDataException("The compiled InstallScript file exceeds the 32 MiB analysis limit.");
                var length = checked((int)stream.Length);
                bytes = new byte[length];
                var readTotal = 0;
                while (readTotal < length)
                {
                    var read = stream.Read(bytes, readTotal, length - readTotal);
                    if (read <= 0) throw new EndOfStreamException("The compiled InstallScript file ended unexpectedly.");
                    readTotal += read;
                }
            }

            var headerKind = ClassifyHeader(bytes);
            var headerLength = Math.Min(512, bytes.Length);
            var headerText = Encoding.ASCII.GetString(bytes, 0, headerLength);
            var copyrightMarker = FindCopyrightMarker(headerText);
            var wasScrambled = false;

            if (copyrightMarker == null && headerKind == null)
            {
                DescrambleInPlace(bytes);
                headerText = Encoding.ASCII.GetString(bytes, 0, headerLength);
                copyrightMarker = FindCopyrightMarker(headerText);
                if (copyrightMarker == null)
                    throw new InvalidDataException("The file does not contain a supported decoded or scrambled InstallScript header.");
                wasScrambled = true;
                headerKind = ClassifyHeader(bytes);
            }

            var markerOffset = copyrightMarker != null
                ? headerText.IndexOf(copyrightMarker, StringComparison.Ordinal)
                : -1;
            if (copyrightMarker != null && (markerOffset < 4 || markerOffset + copyrightMarker.Length > headerLength))
                throw new InvalidDataException("The InstallScript copyright marker is outside the validated header range.");

            string supportStatus;
            if (headerKind == null)
            {
                headerKind = fullPath.EndsWith(".ins", StringComparison.OrdinalIgnoreCase) ? "INS-Old" : "INX";
                supportStatus = "Partial";
            }
            else
            {
                supportStatus = "Supported";
            }

            var checksum = BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(0, 4));
            var headerValue = BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(4, 2));
            return new InstallScriptDecodedStreamResult(
                fullPath,
                bytes,
                wasScrambled,
                checksum,
                headerValue,
                markerOffset,
                copyrightMarker,
                headerKind,
                supportStatus);
        }

        public static string[] ExtractStringEvidence(byte[] bytes, int maximumStrings)
        {
            if (bytes == null) throw new ArgumentNullException("bytes");
            if (maximumStrings <= 0) return Array.Empty<string>();

            var seen = new HashSet<string>(StringComparer.Ordinal);
            var values = new List<string>(Math.Min(maximumStrings, 1024));
            Span<char> buffer = stackalloc char[1024];

            // Pass 1: ASCII decode parity with Encoding.ASCII.GetString + [\x20-\x7E]{4,}.
            // Encoding.ASCII maps bytes >= 0x80 to '?' (0x3F), which is printable.
            var length = bytes.Length;
            var index = 0;
            while (index < length)
            {
                var start = index;
                while (index < length)
                {
                    var value = bytes[index];
                    if (value < 0x20 || value == 0x7F) break;
                    index++;
                }

                if (index - start >= 4)
                {
                    var trimmedStart = start;
                    var trimmedEnd = index;
                    while (trimmedStart < trimmedEnd && bytes[trimmedStart] == 0x20) trimmedStart++;
                    while (trimmedEnd > trimmedStart && bytes[trimmedEnd - 1] == 0x20) trimmedEnd--;
                    var trimmedLength = trimmedEnd - trimmedStart;
                    if (trimmedLength <= 1024)
                    {
                        string text;
                        if (trimmedLength == 0)
                        {
                            text = string.Empty;
                        }
                        else
                        {
                            for (var offset = 0; offset < trimmedLength; offset++)
                            {
                                var b = bytes[trimmedStart + offset];
                                buffer[offset] = b >= 0x80 ? '?' : (char)b;
                            }
                            text = new string(buffer.Slice(0, trimmedLength));
                        }
                        if (seen.Add(text))
                        {
                            values.Add(text);
                            if (values.Count >= maximumStrings) return values.ToArray();
                        }
                    }
                }
                index++;
            }

            // Pass 2: UTF-16LE decode parity with Encoding.Unicode.GetString + [\x20-\x7E]{4,}.
            var pairLimit = length & ~1;
            index = 0;
            while (index < pairLimit)
            {
                var start = index;
                while (index < pairLimit)
                {
                    var lo = bytes[index];
                    var hi = bytes[index + 1];
                    if (hi != 0 || lo < 0x20 || lo > 0x7E) break;
                    index += 2;
                }

                var charCount = (index - start) >> 1;
                if (charCount >= 4)
                {
                    var trimmedStart = start;
                    var trimmedEnd = index;
                    while (trimmedStart < trimmedEnd && bytes[trimmedStart] == 0x20) trimmedStart += 2;
                    while (trimmedEnd > trimmedStart && bytes[trimmedEnd - 2] == 0x20) trimmedEnd -= 2;
                    var trimmedLength = (trimmedEnd - trimmedStart) >> 1;
                    if (trimmedLength <= 1024)
                    {
                        string text;
                        if (trimmedLength == 0)
                        {
                            text = string.Empty;
                        }
                        else
                        {
                            for (var offset = 0; offset < trimmedLength; offset++)
                                buffer[offset] = (char)bytes[trimmedStart + (offset << 1)];
                            text = new string(buffer.Slice(0, trimmedLength));
                        }
                        if (seen.Add(text))
                        {
                            values.Add(text);
                            if (values.Count >= maximumStrings) return values.ToArray();
                        }
                    }
                }
                index += 2;
            }

            return values.ToArray();
        }

        public static InstallScriptStringScanResult ScanStringEvidence(byte[] bytes, int maximumStrings)
        {
            var strings = ExtractStringEvidence(bytes, maximumStrings);
            // Match PowerShell Sort-Object -Unique (current-culture case-insensitive ordering)
            // for Symbols, ResponseReferences, and ArpRuntimeEvidence.
            var symbolSet = new HashSet<string>(StringComparer.CurrentCultureIgnoreCase);
            var symbolList = new List<string>();
            var responseSet = new HashSet<string>(StringComparer.CurrentCultureIgnoreCase);
            var responseList = new List<string>();

            for (var index = 0; index < strings.Length; index++)
            {
                var value = strings[index];
                if (value.Length <= 128)
                {
                    var trimmed = value.TrimEnd(SymbolTrimChars);
                    if (symbolSet.Add(trimmed)) symbolList.Add(trimmed);
                }
                if (ResponseReferenceRegex.IsMatch(value) && responseSet.Add(value))
                    responseList.Add(value);
            }

            symbolList.Sort(StringComparer.CurrentCultureIgnoreCase);
            responseList.Sort(StringComparer.CurrentCultureIgnoreCase);

            var installOps = new List<string>();
            var arpList = new List<string>();
            for (var index = 0; index < symbolList.Count; index++)
            {
                var symbol = symbolList[index];
                if (InstallOperationRegex.IsMatch(symbol)) installOps.Add(symbol);
                if (ArpRuntimeSymbols.Contains(symbol) ||
                    symbol.StartsWith(UninstallRegistryPrefix, StringComparison.OrdinalIgnoreCase))
                {
                    arpList.Add(symbol);
                }
            }

            return new InstallScriptStringScanResult(
                strings,
                symbolList.ToArray(),
                installOps.ToArray(),
                responseList.ToArray(),
                arpList.ToArray());
        }

        public static Dictionary<string, string[]> ReadStringTables(string[] paths, long maximumFileBytes, long maximumTotalBytes)
        {
            var result = new Dictionary<string, string[]>(StringComparer.Ordinal);
            if (paths == null || paths.Length == 0) return result;

            var values = new Dictionary<string, HashSet<string>>(StringComparer.Ordinal);
            long totalBytes = 0;
            for (var index = 0; index < paths.Length; index++)
            {
                var candidate = paths[index];
                if (string.IsNullOrWhiteSpace(candidate)) continue;
                var fullPath = Path.GetFullPath(candidate);
                var info = new FileInfo(fullPath);
                if (!info.Exists) throw new FileNotFoundException("The InstallScript string table does not exist.", fullPath);
                if (info.Length > maximumFileBytes)
                    throw new InvalidDataException("InstallScript string table '" + info.Name + "' exceeds the 4 MiB limit.");
                if (info.Length > maximumTotalBytes - totalBytes)
                    throw new InvalidDataException("InstallScript string tables exceed the 32 MiB aggregate limit.");
                totalBytes += info.Length;

                using (var reader = new StreamReader(fullPath, Encoding.UTF8, true))
                {
                    string line;
                    while ((line = reader.ReadLine()) != null)
                    {
                        if (string.IsNullOrWhiteSpace(line) || line[0] == ';' || line[0] == '[') continue;
                        var separator = line.IndexOf('=');
                        if (separator <= 0) continue;
                        var key = line.Substring(0, separator).Trim();
                        var value = line.Substring(separator + 1);
                        HashSet<string> set;
                        if (!values.TryGetValue(key, out set))
                        {
                            set = new HashSet<string>(StringComparer.Ordinal);
                            values.Add(key, set);
                        }
                        set.Add(value);
                    }
                }
            }

            result = new Dictionary<string, string[]>(values.Count, StringComparer.Ordinal);
            foreach (var pair in values)
            {
                var items = new string[pair.Value.Count];
                pair.Value.CopyTo(items);
                if (items.Length > 1) Array.Sort(items, StringComparer.CurrentCultureIgnoreCase);
                result.Add(pair.Key, items);
            }
            return result;
        }

        private static string ClassifyHeader(byte[] bytes)
        {
            if (bytes.Length < 4) return null;
            var b0 = bytes[0];
            var b1 = bytes[1];
            var b2 = bytes[2];
            var b3 = bytes[3];
            if (b0 == 0x48 && b1 == 0x4F && b2 == 0xF3 && b3 == 0xC9) return "OBS";
            if (b0 == (byte)'p' && b1 == (byte)'O' && b2 == (byte)'d' && b3 == (byte)'A') return "OBL";
            if (b0 == (byte)'a' && b1 == (byte)'L' && b2 == (byte)'u' && b3 == (byte)'Z') return "aLuZ";
            if (b0 == (byte)'k' && b1 == (byte)'U' && b2 == (byte)'t' && b3 == (byte)'Z') return "kUtZ";
            if (b0 == 0xB8 && b1 == 0xC9 && b2 == 0x0C && b3 == 0x00) return "INS-Old";
            return null;
        }

        private static string FindCopyrightMarker(string headerText)
        {
            for (var index = 0; index < CopyrightMarkers.Length; index++)
            {
                if (headerText.Contains(CopyrightMarkers[index], StringComparison.Ordinal))
                    return CopyrightMarkers[index];
            }
            return null;
        }
    }
}
