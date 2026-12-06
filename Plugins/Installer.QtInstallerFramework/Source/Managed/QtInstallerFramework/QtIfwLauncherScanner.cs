// SPDX-License-Identifier: GPL-3.0-or-later
#nullable enable
using System;
using System.Buffers;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace Dumplings.InstallerParsers.QtInstallerFramework
{
    public sealed class QtIfwLauncherScanResult
    {
        public string? FrameworkVersion { get; set; }
        public string? QtRuntimeVersion { get; set; }
        public string? MatchedText { get; set; }
        public string[] FoundCliMarkers { get; set; } = Array.Empty<string>();
        public bool CliMarkersScanned { get; set; }
        public long ScanLength { get; set; }
        public bool ScanWasLimited { get; set; }
    }

    public static class QtIfwLauncherScanner
    {
        private const int ChunkSize = 65536;
        private const int CarrySize = 512;

        private static readonly byte[] IfwVersionPrefixLower = Encoding.ASCII.GetBytes("ifw version:");
        private static readonly byte[] BuiltWithPrefixLower = Encoding.ASCII.GetBytes("built with qt installer framework");

        private static readonly Regex IfwVersionRegex = new Regex(
            @"^IFW Version:\s*""?(?<ifw>[0-9]+(?:\.[0-9]+){1,3}(?:[-+][0-9A-Za-z.-]+)?)""?(?:,\s*built with Qt\s+(?<qt>[0-9]+(?:\.[0-9]+){1,3}(?:[-+][0-9A-Za-z.-]+)?))?",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);

        private static readonly Regex BuiltWithRegex = new Regex(
            @"^Built with Qt Installer Framework\s+(?<ifw>[0-9]+(?:\.[0-9]+){1,3}(?:[-+][0-9A-Za-z.-]+)?)",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);

        private static bool EqualsAsciiIgnoreCase(ReadOnlySpan<byte> slice, ReadOnlySpan<byte> lowerPattern)
        {
            if (slice.Length < lowerPattern.Length) return false;
            for (int i = 0; i < lowerPattern.Length; i++)
            {
                byte b = slice[i];
                if ((uint)(b - 'A') <= ('Z' - 'A')) b = (byte)(b | 0x20);
                if (b != lowerPattern[i]) return false;
            }
            return true;
        }

        private static bool TryMatchVersionInWindow(
            ReadOnlySpan<byte> window,
            ReadOnlySpan<byte> lowerPrefix,
            Regex regex,
            bool isFinalChunk,
            out string? frameworkVersion,
            out string? qtRuntimeVersion,
            out string? matchedText)
        {
            byte firstLower = lowerPrefix[0];
            byte firstUpper = (byte)(firstLower & ~0x20);
            int offset = 0;
            // Defer matches within the trailing 256 bytes until the next chunk's carry window
            // so optional suffixes (e.g. ", built with Qt X.Y.Z") cannot be split across reads.
            int safeEnd = isFinalChunk ? window.Length : Math.Max(0, window.Length - 256);
            int limit = Math.Min(safeEnd - 1, window.Length - lowerPrefix.Length);
            while (offset <= limit)
            {
                int rel = window.Slice(offset, limit - offset + 1).IndexOfAny(firstLower, firstUpper);
                if (rel < 0) break;
                int pos = offset + rel;
                if (EqualsAsciiIgnoreCase(window.Slice(pos), lowerPrefix))
                {
                    int sliceLen = Math.Min(256, window.Length - pos);
                    string candidate = Encoding.Latin1.GetString(window.Slice(pos, sliceLen));
                    Match m = regex.Match(candidate);
                    if (m.Success)
                    {
                        frameworkVersion = m.Groups["ifw"].Value;
                        qtRuntimeVersion = m.Groups["qt"].Success ? m.Groups["qt"].Value : null;
                        matchedText = m.Value;
                        return true;
                    }
                }
                offset = pos + 1;
            }
            frameworkVersion = null;
            qtRuntimeVersion = null;
            matchedText = null;
            return false;
        }

        private static int ParseMajorVersion(string? version)
        {
            if (string.IsNullOrEmpty(version)) return -1;
            int dot = version.IndexOf('.');
            ReadOnlySpan<char> majorSpan = dot > 0 ? version.AsSpan(0, dot) : version.AsSpan();
            return int.TryParse(majorSpan, out int major) ? major : -1;
        }

        public static QtIfwLauncherScanResult ScanLauncher(
            Stream stream,
            long endOfExecutable,
            long maxScanBytes,
            string[]? cliMarkers,
            bool scanCliMarkers)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));

            long scanLength = Math.Min(Math.Max(0L, endOfExecutable), maxScanBytes);
            bool scanWasLimited = endOfExecutable > scanLength;
            bool shouldScanCli = scanCliMarkers && cliMarkers != null && cliMarkers.Length > 0 && endOfExecutable > 0 && endOfExecutable <= maxScanBytes;

            byte[][]? markerBytes = null;
            bool[]? markerFound = null;
            SearchValues<byte>? cliFirstBytes = null;
            int foundCount = 0;
            int markerCount = 0;
            if (shouldScanCli)
            {
                markerCount = cliMarkers!.Length;
                markerBytes = new byte[markerCount][];
                markerFound = new bool[markerCount];
                byte[] firstBytes = new byte[markerCount];
                bool canFilter = markerCount >= 2;
                for (int i = 0; i < markerCount; i++)
                {
                    byte[] encoded = Encoding.Latin1.GetBytes(cliMarkers[i]);
                    markerBytes[i] = encoded;
                    if (canFilter)
                    {
                        if (encoded.Length == 0 || encoded[0] == 0 || encoded[0] == 0xFF) canFilter = false;
                        else firstBytes[i] = encoded[0];
                    }
                }
                if (canFilter) cliFirstBytes = SearchValues.Create(firstBytes);
            }

            string? frameworkVersion = null;
            string? qtRuntimeVersion = null;
            string? matchedText = null;
            bool needVersion = true;

            long originalPosition = stream.Position;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(CarrySize + ChunkSize);
            try
            {
                stream.Position = 0;
                long remaining = scanLength;
                int carryLen = 0;

                while (remaining > 0)
                {
                    int toRead = (int)Math.Min(ChunkSize, remaining);
                    int read = stream.Read(buffer, carryLen, toRead);
                    if (read <= 0) break;

                    int windowLen = carryLen + read;
                    bool isFinalChunk = read >= remaining;
                    ReadOnlySpan<byte> window = buffer.AsSpan(0, windowLen);

                    if (needVersion)
                    {
                        if (TryMatchVersionInWindow(window, IfwVersionPrefixLower, IfwVersionRegex, isFinalChunk, out frameworkVersion, out qtRuntimeVersion, out matchedText) ||
                            TryMatchVersionInWindow(window, BuiltWithPrefixLower, BuiltWithRegex, isFinalChunk, out frameworkVersion, out qtRuntimeVersion, out matchedText))
                        {
                            needVersion = false;
                            if (shouldScanCli)
                            {
                                // Pre-4.0 launchers use gui-launcher-v1 and never inspect CLI markers.
                                int major = ParseMajorVersion(frameworkVersion);
                                if (major >= 0 && major < 4)
                                {
                                    shouldScanCli = false;
                                }
                            }
                        }
                    }

                    if (shouldScanCli && foundCount < markerCount)
                    {
                        if (cliFirstBytes != null)
                        {
                            int cursor = 0;
                            while (cursor < window.Length && foundCount < markerCount)
                            {
                                int rel = window.Slice(cursor).IndexOfAny(cliFirstBytes);
                                if (rel < 0) break;
                                int pos = cursor + rel;
                                byte lead = window[pos];
                                ReadOnlySpan<byte> tail = window.Slice(pos);
                                for (int i = 0; i < markerCount; i++)
                                {
                                    if (!markerFound![i] && markerBytes![i][0] == lead && tail.StartsWith(markerBytes[i]))
                                    {
                                        markerFound[i] = true;
                                        foundCount++;
                                    }
                                }
                                cursor = pos + 1;
                            }
                        }
                        else
                        {
                            for (int i = 0; i < markerCount; i++)
                            {
                                if (!markerFound![i] && window.IndexOf(markerBytes![i]) >= 0)
                                {
                                    markerFound[i] = true;
                                    foundCount++;
                                }
                            }
                        }
                    }

                    if (!needVersion && (!shouldScanCli || foundCount >= markerCount))
                    {
                        break;
                    }

                    carryLen = Math.Min(CarrySize, windowLen);
                    if (carryLen > 0)
                    {
                        Buffer.BlockCopy(buffer, windowLen - carryLen, buffer, 0, carryLen);
                    }
                    remaining -= read;
                }

                var foundList = new List<string>(foundCount);
                if (shouldScanCli && markerFound != null && cliMarkers != null)
                {
                    for (int i = 0; i < markerCount; i++)
                    {
                        if (markerFound[i]) foundList.Add(cliMarkers[i]);
                    }
                }

                return new QtIfwLauncherScanResult
                {
                    FrameworkVersion = frameworkVersion,
                    QtRuntimeVersion = qtRuntimeVersion,
                    MatchedText = matchedText,
                    FoundCliMarkers = foundList.ToArray(),
                    CliMarkersScanned = shouldScanCli,
                    ScanLength = scanLength,
                    ScanWasLimited = scanWasLimited
                };
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
                stream.Position = originalPosition;
            }
        }

        public static string[] FindAsciiMarkers(Stream stream, long length, string[] markers)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (markers == null || markers.Length == 0 || length <= 0) return Array.Empty<string>();

            int markerCount = markers.Length;
            byte[][] markerBytes = new byte[markerCount][];
            bool[] found = new bool[markerCount];
            int maxMarkerLen = 0;
            for (int i = 0; i < markerCount; i++)
            {
                markerBytes[i] = Encoding.Latin1.GetBytes(markers[i]);
                if (markerBytes[i].Length > maxMarkerLen) maxMarkerLen = markerBytes[i].Length;
            }

            int carryCap = Math.Max(0, maxMarkerLen - 1);
            int foundCount = 0;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(carryCap + ChunkSize);
            try
            {
                stream.Position = 0;
                long remaining = length;
                int carryLen = 0;
                while (remaining > 0 && foundCount < markerCount)
                {
                    int toRead = (int)Math.Min(ChunkSize, remaining);
                    int read = stream.Read(buffer, carryLen, toRead);
                    if (read <= 0)
                    {
                        throw new InvalidDataException("The Qt IFW executable prefix is truncated");
                    }

                    int windowLen = carryLen + read;
                    ReadOnlySpan<byte> window = buffer.AsSpan(0, windowLen);
                    for (int i = 0; i < markerCount; i++)
                    {
                        if (!found[i] && window.IndexOf(markerBytes[i]) >= 0)
                        {
                            found[i] = true;
                            foundCount++;
                        }
                    }

                    if (foundCount >= markerCount) break;
                    carryLen = Math.Min(carryCap, windowLen);
                    if (carryLen > 0)
                    {
                        Buffer.BlockCopy(buffer, windowLen - carryLen, buffer, 0, carryLen);
                    }
                    remaining -= read;
                }

                var result = new List<string>(foundCount);
                for (int i = 0; i < markerCount; i++)
                {
                    if (found[i]) result.Add(markers[i]);
                }
                return result.ToArray();
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }
    }
}
