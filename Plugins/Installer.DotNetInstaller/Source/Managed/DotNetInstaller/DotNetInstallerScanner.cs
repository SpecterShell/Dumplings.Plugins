// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers;
using System.IO;
using System.Text;

namespace Dumplings.DotNetInstaller
{
    public static class DotNetInstallerScanner
    {
        private const int ChunkSize = 65536;

        public static bool[] ScanNullTerminatedTokens(Stream stream, long[] sectionOffsets, long[] sectionSizes, string[] tokens)
        {
            if (stream is null) throw new ArgumentNullException(nameof(stream));
            if (sectionOffsets is null) throw new ArgumentNullException(nameof(sectionOffsets));
            if (sectionSizes is null) throw new ArgumentNullException(nameof(sectionSizes));
            if (tokens is null) throw new ArgumentNullException(nameof(tokens));
            if (sectionOffsets.Length != sectionSizes.Length) throw new ArgumentException("Section offset and size counts must match.");

            var found = new bool[tokens.Length];
            if (tokens.Length == 0 || sectionOffsets.Length == 0) return found;

            var utf16Patterns = new byte[tokens.Length][];
            var asciiPatterns = new byte[tokens.Length][];
            int maxPatternLength = 0;
            int remaining = 0;

            for (int i = 0; i < tokens.Length; i++)
            {
                string token = tokens[i];
                if (string.IsNullOrEmpty(token)) continue;
                string withNull = token + "\0";
                byte[] u = Encoding.Unicode.GetBytes(withNull);
                byte[] a = Encoding.ASCII.GetBytes(withNull);
                utf16Patterns[i] = u;
                asciiPatterns[i] = a;
                if (u.Length > maxPatternLength) maxPatternLength = u.Length;
                if (a.Length > maxPatternLength) maxPatternLength = a.Length;
                remaining++;
            }

            if (remaining == 0 || maxPatternLength == 0) return found;

            int overlap = maxPatternLength - 1;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(ChunkSize + overlap);
            try
            {
                long streamLength = stream.Length;
                for (int s = 0; s < sectionOffsets.Length && remaining > 0; s++)
                {
                    long start = sectionOffsets[s];
                    long size = sectionSizes[s];
                    if (start < 0 || size <= 0 || start >= streamLength) continue;
                    long end = start + Math.Min(size, streamLength - start);

                    stream.Position = start;
                    long position = start;
                    int carry = 0;

                    while (position < end && remaining > 0)
                    {
                        int toRead = (int)Math.Min(ChunkSize, end - position);
                        int read = 0;
                        while (read < toRead)
                        {
                            int n = stream.Read(buffer, carry + read, toRead - read);
                            if (n <= 0) break;
                            read += n;
                        }
                        if (read == 0) break;

                        int validLength = carry + read;
                        ReadOnlySpan<byte> span = buffer.AsSpan(0, validLength);

                        for (int t = 0; t < tokens.Length; t++)
                        {
                            if (found[t]) continue;
                            byte[] u = utf16Patterns[t];
                            if (u is null) continue;
                            if (span.IndexOf(u) >= 0 || span.IndexOf(asciiPatterns[t]) >= 0)
                            {
                                found[t] = true;
                                remaining--;
                            }
                        }

                        position += read;
                        if (remaining == 0 || position >= end) break;

                        if (overlap > 0)
                        {
                            carry = Math.Min(overlap, validLength);
                            Buffer.BlockCopy(buffer, validLength - carry, buffer, 0, carry);
                        }
                    }
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }

            return found;
        }
    }
}
