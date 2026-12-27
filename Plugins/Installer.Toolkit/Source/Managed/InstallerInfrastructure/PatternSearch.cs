// SPDX-License-Identifier: MIT
using System;
using System.Buffers;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace Dumplings.InstallerInfrastructure
{
    public static class PatternSearch
    {
        private static int defaultChunkSize = 1024 * 1024;

        /// <summary>Default streaming search window size (bytes), configurable from plugin settings.</summary>
        public static int DefaultChunkSize
        {
            get => defaultChunkSize;
            set
            {
                if (value < 4096 || value > 16 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(value));
                defaultChunkSize = value;
            }
        }

        public static long[] FindFile(string path, byte[] pattern, long start, long length, int maximum, bool reverse, int alignment)
        {
            using FileStream stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            return FindStream(stream, pattern, start, length, maximum, reverse, alignment, false);
        }

        public static long[] FindStream(Stream stream, byte[] pattern, long start, long length, int maximum, bool reverse, int alignment, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The stream must be readable and seekable.", nameof(stream));
            Validate(pattern, maximum, alignment);
            if (start < 0 || start > stream.Length) throw new ArgumentOutOfRangeException(nameof(start));
            long available = stream.Length - start;
            long boundedLength = length <= 0 ? available : Math.Min(length, available);
            if (boundedLength < pattern.Length) return Array.Empty<long>();

            long original = stream.Position;
            List<long> results = new List<long>(Math.Min(maximum, 128));
            int chunkSize = (int)Math.Min(defaultChunkSize, boundedLength);
            byte[] buffer = ArrayPool<byte>.Shared.Rent(chunkSize + pattern.Length - 1);
            ReadOnlySpan<byte> needle = pattern;
            try
            {
                if (reverse)
                {
                    long chunkEnd = start + boundedLength;
                    while (chunkEnd > start && results.Count < maximum)
                    {
                        int primaryLength = (int)Math.Min(chunkSize, chunkEnd - start);
                        long chunkStart = chunkEnd - primaryLength;
                        int suffixLength = (int)Math.Min(pattern.Length - 1L, start + boundedLength - chunkEnd);
                        int windowLength = primaryLength + suffixLength;
                        ReadExactly(stream, chunkStart, buffer, windowLength);
                        FindWindowReverse(buffer.AsSpan(0, windowLength), needle, chunkStart, chunkEnd, results, maximum, alignment);
                        chunkEnd = chunkStart;
                    }
                }
                else
                {
                    int carryLength = 0;
                    long consumed = 0;
                    stream.Position = start;
                    while (consumed < boundedLength)
                    {
                        int requested = (int)Math.Min(chunkSize, boundedLength - consumed);
                        int read = stream.Read(buffer, carryLength, requested);
                        if (read <= 0) break;
                        int windowLength = carryLength + read;
                        long baseOffset = start + consumed - carryLength;
                        FindWindowForward(buffer.AsSpan(0, windowLength), needle, baseOffset, start, start + boundedLength, results, maximum, alignment);
                        if (results.Count >= maximum) break;
                        carryLength = Math.Min(pattern.Length - 1, windowLength);
                        if (carryLength > 0) Buffer.BlockCopy(buffer, windowLength - carryLength, buffer, 0, carryLength);
                        consumed += read;
                    }
                }
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
                ArrayPool<byte>.Shared.Return(buffer);
            }
            return results.ToArray();
        }

        public static long[] FindBuffer(byte[] bytes, byte[] pattern, int start, int length, int maximum, bool reverse, int alignment)
        {
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            Validate(pattern, maximum, alignment);
            if (start < 0 || start > bytes.Length) throw new ArgumentOutOfRangeException(nameof(start));
            int boundedLength = length <= 0 ? bytes.Length - start : Math.Min(length, bytes.Length - start);
            if (boundedLength < pattern.Length) return Array.Empty<long>();

            ReadOnlySpan<byte> window = bytes.AsSpan(start, boundedLength);
            ReadOnlySpan<byte> needle = pattern;
            List<long> results = new List<long>(Math.Min(maximum, 128));
            if (reverse)
            {
                int searchLength = window.Length;
                while (searchLength >= needle.Length && results.Count < maximum)
                {
                    int found = window.Slice(0, searchLength).LastIndexOf(needle);
                    if (found < 0) break;
                    int offset = start + found;
                    if (alignment == 1 || offset % alignment == 0) results.Add(offset);
                    searchLength = found + needle.Length - 1;
                }
            }
            else
            {
                int cursor = 0;
                while (cursor <= window.Length - needle.Length && results.Count < maximum)
                {
                    int found = window.Slice(cursor).IndexOf(needle);
                    if (found < 0) break;
                    int matchIndex = cursor + found;
                    int offset = start + matchIndex;
                    if (alignment == 1 || offset % alignment == 0) results.Add(offset);
                    cursor = matchIndex + 1;
                }
            }
            return results.ToArray();
        }

        /// <summary>
        /// Scan a seekable stream in a single pass for any of the supplied non-empty byte patterns.
        /// Stops immediately once any pattern matches.
        /// </summary>
        public static bool ContainsAnyStream(Stream stream, byte[][] patterns, long start, long length, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The stream must be readable and seekable.", nameof(stream));
            if (patterns == null || patterns.Length == 0) return false;
            int maxPatternLength = 0;
            for (int i = 0; i < patterns.Length; i++)
            {
                if (patterns[i] == null || patterns[i].Length == 0) throw new ArgumentException("Patterns must not be empty.", nameof(patterns));
                if (patterns[i].Length > maxPatternLength) maxPatternLength = patterns[i].Length;
            }
            if (start < 0 || start > stream.Length) throw new ArgumentOutOfRangeException(nameof(start));
            long available = stream.Length - start;
            long boundedLength = length <= 0 ? available : Math.Min(length, available);
            if (boundedLength == 0) return false;

            long original = stream.Position;
            int chunkSize = (int)Math.Min(defaultChunkSize, boundedLength);
            byte[] buffer = ArrayPool<byte>.Shared.Rent(chunkSize + maxPatternLength - 1);

            try
            {
                int carryLength = 0;
                long consumed = 0;
                stream.Position = start;
                while (consumed < boundedLength)
                {
                    int requested = (int)Math.Min(chunkSize, boundedLength - consumed);
                    int read = stream.Read(buffer, carryLength, requested);
                    if (read <= 0) break;
                    int windowLength = carryLength + read;
                    ReadOnlySpan<byte> window = buffer.AsSpan(0, windowLength);
                    // Each chunk is already hot in L2 cache; calling Span.IndexOf per pattern
                    // leverages .NET's vectorized two-byte SIMD search without 1-in-256 scalar stalls.
                    for (int i = 0; i < patterns.Length; i++)
                    {
                        if (window.IndexOf(patterns[i]) >= 0) return true;
                    }
                    carryLength = Math.Min(maxPatternLength - 1, windowLength);
                    if (carryLength > 0) Buffer.BlockCopy(buffer, windowLength - carryLength, buffer, 0, carryLength);
                    consumed += read;
                }
                return false;
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        /// <summary>
        /// Scan a seekable stream in a single pass and return the earliest offset of each supplied
        /// non-empty pattern (-1 if absent). Exits early once every pattern has been located.
        /// </summary>
        public static long[] FindFirstAnyStream(Stream stream, byte[][] patterns, long start, long length, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The stream must be readable and seekable.", nameof(stream));
            if (patterns == null || patterns.Length == 0) return Array.Empty<long>();

            long[] firstOffsets = new long[patterns.Length];
            int maxPatternLength = 0;
            for (int i = 0; i < patterns.Length; i++)
            {
                if (patterns[i] == null || patterns[i].Length == 0) throw new ArgumentException("Patterns must not be empty.", nameof(patterns));
                firstOffsets[i] = -1L;
                if (patterns[i].Length > maxPatternLength) maxPatternLength = patterns[i].Length;
            }
            if (start < 0 || start > stream.Length) throw new ArgumentOutOfRangeException(nameof(start));
            long available = stream.Length - start;
            long boundedLength = length <= 0 ? available : Math.Min(length, available);
            if (boundedLength == 0) return firstOffsets;

            long limitEnd = start + boundedLength;
            long original = stream.Position;
            int chunkSize = (int)Math.Min(defaultChunkSize, boundedLength);
            byte[] buffer = ArrayPool<byte>.Shared.Rent(chunkSize + maxPatternLength - 1);

            try
            {
                int remaining = patterns.Length;
                int carryLength = 0;
                long consumed = 0;
                stream.Position = start;
                while (consumed < boundedLength && remaining > 0)
                {
                    int requested = (int)Math.Min(chunkSize, boundedLength - consumed);
                    int read = stream.Read(buffer, carryLength, requested);
                    if (read <= 0) break;
                    int windowLength = carryLength + read;
                    long baseOffset = start + consumed - carryLength;
                    ReadOnlySpan<byte> window = buffer.AsSpan(0, windowLength);
                    // Read each chunk from disk once, then scan it in L2 cache with .NET's
                    // vectorized two-byte Span.IndexOf per still-unmatched pattern.
                    for (int i = 0; i < patterns.Length; i++)
                    {
                        if (firstOffsets[i] >= 0) continue;
                        byte[] p = patterns[i];
                        int pos = window.IndexOf(p);
                        if (pos >= 0)
                        {
                            long offset = baseOffset + pos;
                            if (offset >= start && offset + p.Length <= limitEnd)
                            {
                                firstOffsets[i] = offset;
                                remaining--;
                            }
                        }
                    }
                    carryLength = Math.Min(maxPatternLength - 1, windowLength);
                    if (carryLength > 0) Buffer.BlockCopy(buffer, windowLength - carryLength, buffer, 0, carryLength);
                    consumed += read;
                }
                return firstOffsets;
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        private static readonly ConcurrentDictionary<string, SearchValues<string>> TextSearchValuesCache =
            new ConcurrentDictionary<string, SearchValues<string>>(StringComparer.Ordinal);

        private static SearchValues<string> GetCachedTextSearchValues(string[] patterns)
        {
            var keyBuilder = new StringBuilder(patterns.Length * 16);
            for (int i = 0; i < patterns.Length; i++)
            {
                string p = patterns[i];
                if (p == null) { keyBuilder.Append("-1;"); }
                else { keyBuilder.Append(p.Length).Append(':').Append(p).Append(';'); }
            }
            string cacheKey = keyBuilder.ToString();
            if (TextSearchValuesCache.TryGetValue(cacheKey, out SearchValues<string> cached))
            {
                return cached;
            }
            var nonEmpty = new List<string>(patterns.Length);
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < patterns.Length; i++)
            {
                string p = patterns[i];
                if (!string.IsNullOrEmpty(p) && seen.Add(p)) nonEmpty.Add(p);
            }
            SearchValues<string> created = SearchValues.Create(CollectionsMarshal.AsSpan(nonEmpty), StringComparison.OrdinalIgnoreCase);
            if (TextSearchValuesCache.Count < 32)
            {
                TextSearchValuesCache.TryAdd(cacheKey, created);
            }
            return created;
        }

        /// <summary>
        /// Scan up to 5 evenly sampled windows within <paramref name="budget"/> bytes of a seekable stream,
        /// matching each supplied string case-insensitively against both ASCII and window-aligned UTF-16LE bytes.
        /// Preserves duplicate/case-variant patterns independently and restores stream position when requested.
        /// </summary>
        public static int[] FindAsciiAndUtf16IgnoreCaseWindows(Stream stream, long budget, string[] patterns, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The stream must be readable and seekable.", nameof(stream));
            if (patterns == null || patterns.Length == 0 || budget <= 0 || stream.Length <= 0) return Array.Empty<int>();

            long fileLength = stream.Length;
            int windowCount = Math.Min(5, Math.Max(1, (int)Math.Ceiling((double)fileLength / Math.Max(1.0, (double)budget / 5.0))));
            long windowSize = Math.Max(2048L, (long)Math.Round((double)budget / windowCount));
            windowSize = Math.Min(windowSize, fileLength);

            var offsets = new SortedSet<long>();
            if (windowCount == 1 || fileLength <= windowSize)
            {
                offsets.Add(0L);
            }
            else
            {
                for (int i = 0; i < windowCount; i++)
                {
                    long off = (long)Math.Round(((double)(fileLength - windowSize) * i) / (windowCount - 1));
                    offsets.Add(off);
                }
            }

            bool[] matched = new bool[patterns.Length];
            int remaining = 0;
            int maxUtf16Bytes = 0;
            for (int i = 0; i < patterns.Length; i++)
            {
                string pat = patterns[i];
                if (string.IsNullOrEmpty(pat))
                {
                    matched[i] = true;
                    continue;
                }
                remaining++;
                int utf16Len = pat.Length * 2;
                if (utf16Len > maxUtf16Bytes) maxUtf16Bytes = utf16Len;
            }
            if (remaining == 0)
            {
                var all = new int[patterns.Length];
                for (int i = 0; i < patterns.Length; i++) all[i] = i;
                return all;
            }

            SearchValues<string> searchValues = GetCachedTextSearchValues(patterns);
            long original = stream.Position;
            int chunkSize = (int)Math.Min(defaultChunkSize, windowSize);
            int carryMax = Math.Max(0, maxUtf16Bytes - 1);
            if ((carryMax & 1) != 0) carryMax++;
            int bufSize = chunkSize + carryMax;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(bufSize);
            char[] charBuffer = ArrayPool<char>.Shared.Rent(bufSize);

            try
            {
                foreach (long windowStart in offsets)
                {
                    if (remaining == 0) break;
                    long windowEvenEnd = windowSize - (windowSize & 1L);
                    long consumed = 0;
                    int carryLength = 0;
                    stream.Position = windowStart;

                    while (consumed < windowSize && remaining > 0)
                    {
                        int requested = (int)Math.Min(chunkSize, windowSize - consumed);
                        int read = stream.Read(buffer, carryLength, requested);
                        if (read <= 0) break;

                        int chunkLen = carryLength + read;
                        long chunkBaseInWindow = consumed - carryLength;

                        // 1) ASCII pass: decode into pooled charBuffer and use hardware-vectorized SearchValues<string>
                        int asciiChars = Encoding.ASCII.GetChars(buffer, 0, chunkLen, charBuffer, 0);
                        ReadOnlySpan<char> asciiSpan = charBuffer.AsSpan(0, asciiChars);
                        int firstAsciiHit = asciiSpan.IndexOfAny(searchValues);
                        if (firstAsciiHit >= 0)
                        {
                            RecordMatchesInCharSpan(asciiSpan.Slice(firstAsciiHit), patterns, matched, ref remaining);
                        }

                        // 2) UTF-16LE pass (even-aligned relative to windowStart): zero-copy cast on little-endian hosts
                        if (remaining > 0)
                        {
                            int utf16Start = ((chunkBaseInWindow & 1L) == 0) ? 0 : 1;
                            long maxEndInChunk = Math.Min(chunkLen, windowEvenEnd - chunkBaseInWindow);
                            int utf16ByteLen = (int)maxEndInChunk - utf16Start;
                            if (utf16ByteLen >= 2)
                            {
                                utf16ByteLen -= (utf16ByteLen & 1);
                                ReadOnlySpan<char> utf16Span;
                                if (BitConverter.IsLittleEndian)
                                {
                                    utf16Span = MemoryMarshal.Cast<byte, char>(buffer.AsSpan(utf16Start, utf16ByteLen));
                                }
                                else
                                {
                                    int uChars = Encoding.Unicode.GetChars(buffer, utf16Start, utf16ByteLen, charBuffer, 0);
                                    utf16Span = charBuffer.AsSpan(0, uChars);
                                }
                                int firstUtf16Hit = utf16Span.IndexOfAny(searchValues);
                                if (firstUtf16Hit >= 0)
                                {
                                    RecordMatchesInCharSpan(utf16Span.Slice(firstUtf16Hit), patterns, matched, ref remaining);
                                }
                            }
                        }

                        consumed += read;
                        carryLength = (int)Math.Min(carryMax, chunkLen);
                        if (carryLength > 0)
                        {
                            Buffer.BlockCopy(buffer, chunkLen - carryLength, buffer, 0, carryLength);
                        }
                    }
                }
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
                ArrayPool<char>.Shared.Return(charBuffer);
                ArrayPool<byte>.Shared.Return(buffer);
            }

            var hits = new List<int>(patterns.Length - remaining);
            for (int i = 0; i < matched.Length; i++)
            {
                if (matched[i]) hits.Add(i);
            }
            return hits.ToArray();
        }

        private static void RecordMatchesInCharSpan(ReadOnlySpan<char> span, string[] patterns, bool[] matched, ref int remaining)
        {
            for (int i = 0; i < patterns.Length && remaining > 0; i++)
            {
                if (matched[i]) continue;
                if (span.IndexOf(patterns[i], StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    matched[i] = true;
                    remaining--;
                }
            }
        }

        private static void FindWindowForward(ReadOnlySpan<byte> window, ReadOnlySpan<byte> pattern, long baseOffset, long minimum, long maximumOffset, List<long> results, int maximum, int alignment)
        {
            int cursor = 0;
            int lastStart = window.Length - pattern.Length;
            while (cursor <= lastStart)
            {
                int found = window.Slice(cursor).IndexOf(pattern);
                if (found < 0) return;
                int candidate = cursor + found;
                long offset = baseOffset + candidate;
                if (offset >= minimum && offset + pattern.Length <= maximumOffset &&
                    (alignment == 1 || offset % alignment == 0) &&
                    (results.Count == 0 || results[results.Count - 1] != offset))
                {
                    results.Add(offset);
                    if (results.Count >= maximum) return;
                }
                cursor = candidate + 1;
            }
        }

        private static void FindWindowReverse(ReadOnlySpan<byte> window, ReadOnlySpan<byte> pattern, long baseOffset, long maximumStartExclusive, List<long> results, int maximum, int alignment)
        {
            int last = Math.Min(window.Length - pattern.Length, checked((int)(maximumStartExclusive - baseOffset - 1)));
            int searchLength = last + pattern.Length;
            while (searchLength >= pattern.Length && results.Count < maximum)
            {
                int found = window.Slice(0, searchLength).LastIndexOf(pattern);
                if (found < 0) return;
                long offset = baseOffset + found;
                if (alignment == 1 || offset % alignment == 0) results.Add(offset);
                searchLength = found + pattern.Length - 1;
            }
        }

        private static void ReadExactly(Stream stream, long offset, byte[] buffer, int count)
        {
            if (stream.Position != offset) stream.Position = offset;
            int total = 0;
            while (total < count)
            {
                int read = stream.Read(buffer, total, count - total);
                if (read <= 0) throw new EndOfStreamException($"Unexpected end of stream at offset {offset + total}.");
                total += read;
            }
        }

        private static void Validate(byte[] pattern, int maximum, int alignment)
        {
            if (pattern == null || pattern.Length == 0) throw new ArgumentException("The pattern must not be empty.", nameof(pattern));
            if (maximum < 1) throw new ArgumentOutOfRangeException(nameof(maximum));
            if (alignment < 1) throw new ArgumentOutOfRangeException(nameof(alignment));
        }
    }
}
