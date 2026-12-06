// SPDX-License-Identifier: Apache-2.0
using System;
using System.IO;

namespace Dumplings.WindowsInstaller.Partial
{
    public static class MsiStreamExporter
    {
        private const int MaximumPayload = 128 * 1024 * 1024;
        private const int MaximumBudget = 160 * 1024 * 1024;

        public static string Export(Stream source, string name, string destinationPath, long offset, long? length,
            int maximumBytes, int maximumReadBytes, bool allowMissing)
        {
            ArgumentNullException.ThrowIfNull(source);
            if (!source.CanRead || !source.CanSeek) throw new ArgumentException("The MSI source must be readable and seekable.", nameof(source));
            if (offset < 0) throw new ArgumentOutOfRangeException(nameof(offset));
            if (maximumBytes <= 0 || maximumBytes > MaximumPayload) throw new ArgumentOutOfRangeException(nameof(maximumBytes));
            if (maximumReadBytes <= 0 || maximumReadBytes > MaximumBudget) throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));
            if (!Path.IsPathFullyQualified(destinationPath)) throw new ArgumentException("The destination must be an absolute filesystem path.", nameof(destinationPath));
            if (string.IsNullOrEmpty(name) || name.Length > 62 || name.IndexOf('\0') >= 0)
                throw new ArgumentException("The logical MSI stream name is empty, too long or contains NUL.", nameof(name));
            if (name[0] != '\u0005')
                foreach (char c in name)
                    if (c >= '\u3800' && c <= '\u4840')
                        throw new ArgumentException("Use a logical MSI stream name, not reserved encoded name characters.", nameof(name));
            string encoded = MsiStringPool.RootStreamName(name);
            if (encoded.Length > 31) throw new ArgumentException("The encoded MSI stream name exceeds 31 UTF-16 characters.", nameof(name));

            long? saved = null;
            bool created = false, completed = false;
            try
            {
                try
                {
                    long sourceLength = source.Length;
                    if (offset > sourceLength || length < 0 || length > sourceLength - offset)
                        throw new ArgumentOutOfRangeException(nameof(length));
                    saved = source.Position;
                    var member = new MsiCompoundMember(source, offset, length ?? (sourceLength - offset), maximumReadBytes);
                    member.Open();
                    if (!member.FindStreams(new[] { encoded }).TryGetValue(encoded, out var target))
                    {
                        if (!allowMissing) throw new FileNotFoundException($"MSI root stream '{name}' was not found.");
                        completed = true;
                        return null;
                    }
                    if (target.Length > maximumBytes)
                        throw MsiCompoundMember.Limit("The MSI stream exceeds the maximum output size.");
                    using (var output = new FileStream(destinationPath, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    {
                        created = true;
                        target.CopyTo(output);
                    }
                    completed = true;
                    return destinationPath;
                }
                finally
                {
                    if (saved.HasValue)
                    {
                        try { source.Position = saved.Value; }
                        catch (IOException) when (!completed) { } // Preserve an earlier read/write failure.
                    }
                }
            }
            catch (Exception error)
            {
                if (created)
                {
                    try { File.Delete(destinationPath); }
                    catch (Exception cleanup) when (cleanup is IOException or UnauthorizedAccessException)
                    {
                        throw new AggregateException("Unable to remove the incomplete MSI stream export.", error, cleanup);
                    }
                }
                if (error is PartialReadException read)
                    throw new InvalidDataException($"{read.Reason}: {read.Message}", read);
                throw;
            }
        }
    }
}
