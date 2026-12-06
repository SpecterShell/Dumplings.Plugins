// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.IO;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiStreamCatalogEntry
    {
        public string Name { get; internal set; }
        public long Length { get; internal set; }
    }

    public sealed class MsiStreamCatalogInfo
    {
        public string Status { get; internal set; }
        public string Reason { get; internal set; }
        public string Diagnostic { get; internal set; }
        public bool EvidenceOnly => true;
        public bool WholeFileVerified => false;
        public long BytesRead { get; internal set; }
        public MsiStreamCatalogEntry[] Streams { get; internal set; }
    }

    public static class MsiStreamCatalogReader
    {
        public static MsiStreamCatalogInfo Read(Stream stream, long offset, long? length, int maximumReadBytes)
        {
            ArgumentNullException.ThrowIfNull(stream);
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("MSI stream catalog inspection requires a readable, seekable source.", nameof(stream));
            if (offset < 0) throw new ArgumentOutOfRangeException(nameof(offset));
            if (maximumReadBytes <= 0 || maximumReadBytes > 32 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));

            long? original = null;
            MsiCompoundMember member = null;
            MsiStreamCatalogInfo result = null;
            try
            {
                long streamLength = stream.Length;
                if (offset > streamLength) throw new ArgumentOutOfRangeException(nameof(offset));
                long available = streamLength - offset;
                long memberLength = length ?? available;
                if (memberLength < 0 || memberLength > available)
                    throw new ArgumentOutOfRangeException(nameof(length), "The MSI member must fit within the stream.");

                original = stream.Position;
                member = new MsiCompoundMember(stream, offset, memberLength, maximumReadBytes);
                member.Open();
                var entries = new SortedDictionary<string, MsiStreamCatalogEntry>(StringComparer.Ordinal);
                member.VisitRootStreams(name => name.Length != 0 && name[0] != '\u4840', (name, _, size) =>
                {
                    string logical = MsiStringPool.DecodeExportableRootStreamName(name);
                    if (logical == null) return;
                    if (!entries.TryAdd(logical, new MsiStreamCatalogEntry { Name = logical, Length = size }))
                        throw MsiCompoundMember.Malformed("The MSI root repeats an exportable stream name.");
                });
                var streams = new MsiStreamCatalogEntry[entries.Count];
                entries.Values.CopyTo(streams, 0);
                result = new MsiStreamCatalogInfo { Status = "Complete", Streams = streams, BytesRead = member.BytesRead };
            }
            catch (PartialReadException ex) { result = Failure(ex.Reason, ex.Message, member.BytesRead); }
            catch (IOException ex) { result = Failure("ReadError", ex.Message, member?.BytesRead ?? 0); }
            finally
            {
                if (original.HasValue)
                {
                    try { stream.Position = original.Value; }
                    catch (IOException ex)
                    {
                        if (result?.Streams != null)
                            result = Failure("ReadError", $"Could not restore the MSI source stream position: {ex.Message}", result.BytesRead);
                    }
                }
            }
            return result;
        }

        private static MsiStreamCatalogInfo Failure(string reason, string diagnostic, long bytesRead) => new MsiStreamCatalogInfo
        {
            Status = "Incomplete",
            Reason = reason,
            Diagnostic = diagnostic,
            BytesRead = bytesRead
        };
    }
}
