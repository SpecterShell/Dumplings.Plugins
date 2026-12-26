// SPDX-License-Identifier: MIT
using System;
using System.Buffers;
using System.Collections.Generic;
using System.IO;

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
