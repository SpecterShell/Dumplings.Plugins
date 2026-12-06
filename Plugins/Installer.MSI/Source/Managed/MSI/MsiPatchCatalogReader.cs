// SPDX-License-Identifier: Apache-2.0
using System;
using System.IO;
using System.Text;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiPatchCatalogEntry
    {
        public uint Id { get; internal set; }
        public uint ParentId { get; internal set; }
        public string Kind { get; internal set; }
        public string Name { get; internal set; }
        public string EncodedName { get; internal set; }
        public Guid? Clsid { get; internal set; }
        public long? Length { get; internal set; }
    }

    public sealed class MsiPatchCatalogInfo
    {
        public string Status { get; internal set; }
        public string Reason { get; internal set; }
        public string Diagnostic { get; internal set; }
        public string Kind { get; internal set; }
        public Guid? RootClsid { get; internal set; }
        public long BytesRead { get; internal set; }
        public bool EvidenceOnly => true;
        public bool TransformsApplied => false;
        public bool PatchApplied => false;
        public MsiPatchCatalogEntry[] Entries { get; internal set; }
    }

    public static class MsiPatchCatalogReader
    {
        private static readonly Guid Transform = new Guid("000c1082-0000-0000-c000-000000000046");
        private static readonly Guid Patch = new Guid("000c1086-0000-0000-c000-000000000046");

        public static MsiPatchCatalogInfo Read(Stream stream, long offset, long? length, int maximumReadBytes)
        {
            ArgumentNullException.ThrowIfNull(stream);
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The source must be readable and seekable.", nameof(stream));
            if (maximumReadBytes <= 0 || maximumReadBytes > 32 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));
            long sourceLength = stream.Length;
            if (offset < 0 || offset > sourceLength) throw new ArgumentOutOfRangeException(nameof(offset));
            long available = sourceLength - offset;
            if (length < 0 || length > available) throw new ArgumentOutOfRangeException(nameof(length));

            long saved = stream.Position;
            var member = new MsiCompoundMember(stream, offset, length ?? available, maximumReadBytes);
            MsiPatchCatalogInfo result = null;
            try
            {
                member.Open(requireBaseDatabase: false);
                Guid clsid = member.RootClsid;
                string kind = clsid == Transform ? "MST" : clsid == Patch ? "MSP" : null;
                if (kind == null) throw new PartialReadException("NotMstOrMsp", "The CFB root is neither a Windows Installer transform nor a patch.");
                var entries = member.ReadDirectoryTree().ConvertAll(Project).ToArray();
                result = new MsiPatchCatalogInfo
                {
                    Status = "Complete",
                    Kind = kind,
                    RootClsid = clsid,
                    Entries = entries,
                    BytesRead = member.BytesRead
                };
            }
            catch (PartialReadException ex) { result = Failure(ex.Reason == "NotMsi" ? "NotMstOrMsp" : ex.Reason, ex.Message, member.BytesRead); }
            catch (DecoderFallbackException ex) { result = Failure("Malformed", ex.Message, member.BytesRead); }
            catch (IOException ex) { result = Failure("ReadError", ex.Message, member.BytesRead); }
            finally
            {
                try { stream.Position = saved; }
                catch (IOException ex)
                {
                    if (result?.Status == "Complete")
                        result = Failure("ReadError", $"Could not restore the source stream position: {ex.Message}", member.BytesRead);
                }
            }
            return result;
        }

        private static MsiPatchCatalogEntry Project(MsiCompoundMember.LayoutEntry entry)
        {
            bool storage = entry.ObjectType == 1;
            bool table = !storage && entry.Name[0] == '\u4840';
            string name = entry.Name;
            if (!storage)
            {
                string encoded = table ? entry.Name.Substring(1) : entry.Name;
                if (encoded.Length > 0)
                    name = MsiStringPool.DecodeExportableRootStreamName(encoded) ?? entry.Name;
            }
            return new MsiPatchCatalogEntry
            {
                Id = entry.Id,
                ParentId = entry.Parent,
                Name = name,
                EncodedName = entry.Name,
                Kind = storage ? (entry.Clsid == Transform ? "TransformStorage" : "Storage") : table ? "TableStream" : "Stream",
                Clsid = storage ? entry.Clsid : (Guid?)null,
                Length = storage ? null : entry.Length
            };
        }

        private static MsiPatchCatalogInfo Failure(string reason, string diagnostic, long bytes) =>
            new MsiPatchCatalogInfo { Status = "Incomplete", Reason = reason, Diagnostic = diagnostic, BytesRead = bytes };
    }
}
