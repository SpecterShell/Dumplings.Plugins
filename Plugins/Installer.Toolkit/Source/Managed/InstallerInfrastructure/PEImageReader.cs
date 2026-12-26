// SPDX-License-Identifier: MIT
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Text;
using System.Text.RegularExpressions;

namespace Dumplings.InstallerInfrastructure
{
    public sealed class PeSectionData
    {
        public string Name { get; set; }
        public uint VirtualAddress { get; set; }
        public uint VirtualSize { get; set; }
        public uint RawOffset { get; set; }
        public uint RawSize { get; set; }
        public uint Characteristics { get; set; }
    }

    public sealed class PeDirectoryData
    {
        public int Index { get; set; }
        public string Name { get; set; }
        public uint Rva { get; set; }
        public uint Size { get; set; }
        public long Offset { get; set; }
    }

    public sealed class PeLayoutData
    {
        public int PeOffset { get; set; }
        public ushort Machine { get; set; }
        public ushort Characteristics { get; set; }
        public ushort OptionalHeaderMagic { get; set; }
        public string OptionalHeaderFormat { get; set; }
        public int OptionalHeaderSize { get; set; }
        public ushort Subsystem { get; set; }
        public ulong ImageBase { get; set; }
        public uint SizeOfHeaders { get; set; }
        public Dictionary<string, PeDirectoryData> DataDirectories { get; } = new Dictionary<string, PeDirectoryData>(StringComparer.OrdinalIgnoreCase);
        public List<PeSectionData> Sections { get; } = new List<PeSectionData>();
        public uint ResourceRva { get; set; }
        public uint ResourceSize { get; set; }
        public long ResourceOffset { get; set; }
    }

    public sealed class PeResourceData
    {
        public string TypeName { get; set; }
        public uint? TypeId { get; set; }
        public string Name { get; set; }
        public uint? Id { get; set; }
        public uint? LanguageId { get; set; }
        public uint CodePage { get; set; }
        public long Offset { get; set; }
        public long Size { get; set; }
    }

    public sealed class PeManagedResourceData
    {
        public string Name { get; set; }
        public ManifestResourceAttributes Attributes { get; set; }
        public long Offset { get; set; }
        public long Size { get; set; }
        public long ResourceDirectoryOffset { get; set; }
        public long RelativeOffset { get; set; }
    }

    public sealed class PeVersionNotice
    {
        public string Id { get; set; }
        public string Key { get; set; }
        public long ResourceOffset { get; set; }
        public int BlockOffset { get; set; }
        public ushort DeclaredValueLength { get; set; }
    }

    public sealed class PeVersionStringEntry
    {
        public string Key { get; set; }
        public string Value { get; set; }
    }

    public sealed class PeVersionStringResult
    {
        public List<PeVersionStringEntry> Entries { get; } = new List<PeVersionStringEntry>();
        public List<PeVersionNotice> Notices { get; } = new List<PeVersionNotice>();
    }

    public sealed class PeImportData
    {
        public string Name { get; set; }
        public bool IsDelayLoad { get; set; }
    }

    public sealed class PeClrData
    {
        public uint HeaderSize { get; set; }
        public ushort MajorRuntimeVersion { get; set; }
        public ushort MinorRuntimeVersion { get; set; }
        public uint MetaDataRva { get; set; }
        public uint MetaDataSize { get; set; }
        public uint Flags { get; set; }
        public uint EntryPointToken { get; set; }
    }

    public sealed class PeFrameworkData
    {
        public string FrameworkName { get; set; }
        public string Version { get; set; }
        public string RawValue { get; set; }
    }

    public sealed class PeResourceLimitException : IOException
    {
        public PeResourceLimitException(string message) : base(message) { }
    }

    public static class PEImageReader
    {
        private static readonly string[] DirectoryNames = {
            "Export", "Import", "Resource", "Exception", "Certificate", "BaseRelocation", "Debug", "Architecture",
            "GlobalPointer", "Tls", "LoadConfig", "BoundImport", "ImportAddressTable", "DelayImport", "ClrRuntimeHeader", "Reserved"
        };

        private static readonly Regex ExecutionLevelRegex = new Regex(
            @"requestedExecutionLevel[^>]+level\s*=\s*[""'](?<Level>asInvoker|highestAvailable|requireAdministrator)[""']",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        /// <summary>
        /// Returns the largest stream range that PEReader can address from the
        /// current position. PE files may carry overlays larger than 2 GiB, but
        /// PEReader accepts only a signed 32-bit image size. The PE headers and
        /// sections remain addressable while the format parser handles the
        /// trailing installer overlay through 64-bit stream offsets.
        /// </summary>
        public static int GetReaderSize(Stream stream)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The PE stream must be readable and seekable.", nameof(stream));
            long remaining = stream.Length - stream.Position;
            if (remaining <= 0) throw new ArgumentException("The PE stream does not contain any data at its current position.", nameof(stream));
            return remaining > int.MaxValue ? int.MaxValue : checked((int)remaining);
        }

        public static PeLayoutData ReadLayout(Stream stream, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("The PE stream must be readable and seekable.", nameof(stream));
            long original = stream.Position;
            try
            {
                if (stream.Position != 0) stream.Position = 0;
                // The explicit size prevents PEReader from treating a large
                // installer overlay as part of its signed 32-bit PE image.
                using PEReader reader = new PEReader(stream, PEStreamOptions.LeaveOpen, GetReaderSize(stream));
                PEHeaders headers = reader.PEHeaders;
                if (headers.PEHeader == null) return null;
                PEHeader pe = headers.PEHeader;
                PeLayoutData layout = new PeLayoutData
                {
                    PeOffset = headers.PEHeaderStartOffset - 24,
                    Machine = (ushort)headers.CoffHeader.Machine,
                    Characteristics = (ushort)headers.CoffHeader.Characteristics,
                    OptionalHeaderMagic = (ushort)pe.Magic,
                    OptionalHeaderFormat = pe.Magic == PEMagic.PE32Plus ? "PE32+" : "PE32",
                    OptionalHeaderSize = headers.CoffHeader.SizeOfOptionalHeader,
                    Subsystem = (ushort)pe.Subsystem,
                    ImageBase = (ulong)pe.ImageBase,
                    SizeOfHeaders = unchecked((uint)pe.SizeOfHeaders)
                };
                foreach (SectionHeader section in headers.SectionHeaders)
                {
                    layout.Sections.Add(new PeSectionData
                    {
                        Name = section.Name,
                        VirtualAddress = unchecked((uint)section.VirtualAddress),
                        VirtualSize = unchecked((uint)section.VirtualSize),
                        RawOffset = unchecked((uint)section.PointerToRawData),
                        RawSize = unchecked((uint)section.SizeOfRawData),
                        Characteristics = unchecked((uint)section.SectionCharacteristics)
                    });
                }
                ReadOnlySpan<DirectoryEntry> directories = new DirectoryEntry[] {
                    pe.ExportTableDirectory, pe.ImportTableDirectory, pe.ResourceTableDirectory, pe.ExceptionTableDirectory,
                    pe.CertificateTableDirectory, pe.BaseRelocationTableDirectory, pe.DebugTableDirectory, default(DirectoryEntry),
                    pe.GlobalPointerTableDirectory, pe.ThreadLocalStorageTableDirectory, pe.LoadConfigTableDirectory, pe.BoundImportTableDirectory,
                    pe.ImportAddressTableDirectory, pe.DelayImportTableDirectory, pe.CorHeaderTableDirectory, default(DirectoryEntry)
                };
                for (int i = 0; i < directories.Length; i++)
                {
                    DirectoryEntry item = directories[i];
                    uint address = unchecked((uint)item.RelativeVirtualAddress);
                    uint size = unchecked((uint)item.Size);
                    // The certificate directory uses a file offset. Other directories use RVAs.
                    long offset = address == 0 ? -1 : (i == 4 ? (long)address : RvaToOffset(address, layout.Sections));
                    layout.DataDirectories[DirectoryNames[i]] = new PeDirectoryData
                    {
                        Index = i,
                        Name = DirectoryNames[i],
                        Rva = address,
                        Size = size,
                        Offset = offset
                    };
                }
                PeDirectoryData resource = layout.DataDirectories["Resource"];
                layout.ResourceRva = resource.Rva;
                layout.ResourceSize = resource.Size;
                layout.ResourceOffset = resource.Offset;
                return layout;
            }
            catch (BadImageFormatException) { return null; }
            finally { if (restorePosition && stream.Position != original) stream.Position = original; }
        }

        public static PeResourceData[] ReadResources(Stream stream, PeLayoutData layout, int maximumResources, bool restorePosition)
        {
            if (layout == null || layout.ResourceOffset < 0 || layout.ResourceSize <= 0) return Array.Empty<PeResourceData>();
            long original = stream.Position;
            List<PeResourceData> result = new List<PeResourceData>();
            Span<byte> entrySpan = stackalloc byte[16];
            try
            {
                ResourceDirectoryReader reader = new ResourceDirectoryReader(stream, layout, maximumResources);
                foreach (ResourceNode type in reader.ReadDirectory(0))
                {
                    if (!type.IsDirectory) continue;
                    foreach (ResourceNode name in reader.ReadDirectory(type.Offset))
                    {
                        if (!name.IsDirectory) continue;
                        foreach (ResourceNode language in reader.ReadDirectory(name.Offset))
                        {
                            if (language.IsDirectory) continue;
                            reader.ReadMetadataInto(language.Offset, entrySpan, "data entry");
                            uint dataRva = BinaryPrimitives.ReadUInt32LittleEndian(entrySpan.Slice(0, 4));
                            uint size = BinaryPrimitives.ReadUInt32LittleEndian(entrySpan.Slice(4, 4));
                            uint codePage = BinaryPrimitives.ReadUInt32LittleEndian(entrySpan.Slice(8, 4));
                            // Payload RVAs are independent of the resource table's metadata bounds.
                            long dataOffset = RvaToOffset(dataRva, layout.Sections);
                            if (dataOffset < 0 || size > stream.Length - dataOffset) throw new InvalidDataException("A PE resource points outside the file.");
                            if (result.Count >= maximumResources) throw new PeResourceLimitException($"The PE contains more than {maximumResources} leaf resources.");
                            result.Add(new PeResourceData
                            {
                                TypeName = type.Name,
                                TypeId = type.Id,
                                Name = name.Name,
                                Id = name.Id,
                                LanguageId = language.Id,
                                CodePage = codePage,
                                Offset = dataOffset,
                                Size = size
                            });
                        }
                    }
                }
                return result.ToArray();
            }
            finally { if (restorePosition && stream.Position != original) stream.Position = original; }
        }

        public static PeResourceData FindFirstResourceById(Stream stream, PeLayoutData layout, uint typeId, uint resourceId, int maximumResources, bool restorePosition)
        {
            if (layout == null || layout.ResourceOffset < 0 || layout.ResourceSize <= 0) return null;
            long original = stream.Position;
            Span<byte> entrySpan = stackalloc byte[16];
            try
            {
                ResourceDirectoryReader reader = new ResourceDirectoryReader(stream, layout, maximumResources);
                foreach (ResourceNode type in reader.ReadDirectory(0))
                {
                    if (!type.IsDirectory || type.Id != typeId) continue;
                    foreach (ResourceNode name in reader.ReadDirectory(type.Offset))
                    {
                        if (!name.IsDirectory || name.Id != resourceId) continue;
                        foreach (ResourceNode language in reader.ReadDirectory(name.Offset))
                        {
                            if (language.IsDirectory) continue;
                            reader.ReadMetadataInto(language.Offset, entrySpan, "data entry");
                            uint dataRva = BinaryPrimitives.ReadUInt32LittleEndian(entrySpan.Slice(0, 4));
                            uint size = BinaryPrimitives.ReadUInt32LittleEndian(entrySpan.Slice(4, 4));
                            uint codePage = BinaryPrimitives.ReadUInt32LittleEndian(entrySpan.Slice(8, 4));
                            long dataOffset = RvaToOffset(dataRva, layout.Sections);
                            if (dataOffset < 0 || size > stream.Length - dataOffset) throw new InvalidDataException("A PE resource points outside the file.");
                            return new PeResourceData
                            {
                                TypeName = type.Name,
                                TypeId = type.Id,
                                Name = name.Name,
                                Id = name.Id,
                                LanguageId = language.Id,
                                CodePage = codePage,
                                Offset = dataOffset,
                                Size = size
                            };
                        }
                    }
                }
                return null;
            }
            finally { if (restorePosition && stream.Position != original) stream.Position = original; }
        }

        public static PeVersionStringResult ReadVersionStrings(Stream stream, PeResourceData[] resources, long maximumResourceBytes, bool restorePosition)
        {
            var result = new PeVersionStringResult();
            if (resources == null || resources.Length == 0) return result;
            long original = stream != null && stream.CanSeek ? stream.Position : 0;
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                foreach (PeResourceData item in resources)
                {
                    if (item == null || item.TypeId != 16) continue;
                    if (item.Size < 0 || item.Size > maximumResourceBytes || item.Size > int.MaxValue)
                        throw new InvalidDataException($"The PE resource exceeds the {maximumResourceBytes}-byte read limit.");
                    int size = (int)item.Size;
                    byte[] rented = ArrayPool<byte>.Shared.Rent(Math.Max(1, size));
                    try
                    {
                        BinaryIO.ReadExactlyInto(stream, item.Offset, rented.AsSpan(0, size), false);
                        ParseVersionResourceSpan(rented.AsSpan(0, size), item.Offset, seen, result);
                    }
                    finally { ArrayPool<byte>.Shared.Return(rented); }
                }
                return result;
            }
            finally { if (restorePosition && stream != null && stream.CanSeek && stream.Position != original) stream.Position = original; }
        }

        public static PeVersionStringResult ParseVersionResourceBytes(byte[] bytes, long resourceOffset)
        {
            var result = new PeVersionStringResult();
            if (bytes == null) throw new ArgumentNullException(nameof(bytes));
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            ParseVersionResourceSpan(bytes.AsSpan(), resourceOffset, seen, result);
            return result;
        }

        private readonly struct VersionBlock
        {
            public readonly string Key;
            public readonly ushort Type;
            public readonly ushort ValueLength;
            public readonly string Value;
            public readonly int Offset;
            public readonly ushort Length;
            public readonly int ChildrenStart;
            public readonly int BlockEnd;
            public readonly bool UsedTerminatedValue;
            public readonly bool HasChildren;

            public VersionBlock(string key, ushort type, ushort valueLength, string value, int offset, ushort length, int childrenStart, int blockEnd, bool usedTerminatedValue, bool hasChildren)
            {
                Key = key; Type = type; ValueLength = valueLength; Value = value; Offset = offset;
                Length = length; ChildrenStart = childrenStart; BlockEnd = blockEnd; UsedTerminatedValue = usedTerminatedValue; HasChildren = hasChildren;
            }
        }

        private static void ParseVersionResourceSpan(ReadOnlySpan<byte> bytes, long resourceOffset, HashSet<string> seen, PeVersionStringResult output)
        {
            var root = ReadVersionBlock(bytes, 0, bytes.Length, 0);
            var pending = new Queue<(VersionBlock Block, int Depth)>();
            pending.Enqueue((root, 0));
            while (pending.Count > 0)
            {
                var (block, depth) = pending.Dequeue();
                if (block.UsedTerminatedValue)
                {
                    output.Notices.Add(new PeVersionNotice
                    {
                        Id = "PE.VersionString.TerminatedLengthMismatch",
                        Key = block.Key,
                        ResourceOffset = resourceOffset,
                        BlockOffset = block.Offset,
                        DeclaredValueLength = block.ValueLength
                    });
                }
                if (block.Type == 1 && block.ValueLength > 0 && !block.HasChildren && !string.IsNullOrWhiteSpace(block.Key) && seen.Add(block.Key))
                {
                    output.Entries.Add(new PeVersionStringEntry { Key = block.Key, Value = block.Value });
                }
                int childOffset = block.ChildrenStart;
                while (childOffset + 6 <= block.BlockEnd)
                {
                    ushort childLength = BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(childOffset, 2));
                    if (childLength == 0) break;
                    var child = ReadVersionBlock(bytes, childOffset, block.BlockEnd, depth + 1);
                    pending.Enqueue((child, depth + 1));
                    childOffset = (childOffset + child.Length + 3) & -4;
                }
            }
        }

        private static VersionBlock ReadVersionBlock(ReadOnlySpan<byte> bytes, int offset, int limit, int depth)
        {
            if (depth >= 32 || offset < 0 || offset + 6 > limit || limit > bytes.Length)
                throw new InvalidDataException("The PE version resource block is outside the bounded data.");
            ushort length = BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(offset, 2));
            ushort valueLength = BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(offset + 2, 2));
            ushort type = BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(offset + 4, 2));
            if (length < 8 || offset + length > limit)
                throw new InvalidDataException("The PE version resource contains an invalid block length.");
            int blockEnd = offset + length;
            int keyOffset = offset + 6;
            int keyEnd = keyOffset;
            while (keyEnd + 1 < blockEnd && (bytes[keyEnd] != 0 || bytes[keyEnd + 1] != 0)) keyEnd += 2;
            if (keyEnd + 1 >= blockEnd)
                throw new InvalidDataException("The PE version resource has an unterminated key.");
            string key = Encoding.Unicode.GetString(bytes.Slice(keyOffset, keyEnd - keyOffset));
            int valueOffset = (keyEnd + 5) & -4;
            int valueByteLength = type == 1 ? valueLength * 2 : valueLength;
            if (valueByteLength == 0 && valueOffset > blockEnd) valueOffset = blockEnd;
            bool usedTerminatedValue = false;
            if (valueOffset + valueByteLength > blockEnd)
            {
                int terminator = valueOffset;
                if (type == 1)
                {
                    while (terminator + 1 < blockEnd && (bytes[terminator] != 0 || bytes[terminator + 1] != 0)) terminator += 2;
                }
                int paddingStart = terminator + 2;
                bool paddingValid = type == 1 && paddingStart <= blockEnd && (blockEnd - paddingStart) <= 3;
                for (int padding = paddingStart; paddingValid && padding < blockEnd; padding++)
                    if (bytes[padding] != 0) paddingValid = false;
                if (!paddingValid) throw new InvalidDataException("The PE version resource value is truncated.");
                valueByteLength = paddingStart - valueOffset;
                usedTerminatedValue = true;
            }
            string value = (type == 1 && valueByteLength > 0)
                ? Encoding.Unicode.GetString(bytes.Slice(valueOffset, valueByteLength)).TrimEnd('\0')
                : null;
            int childOffset = (valueOffset + valueByteLength + 3) & -4;
            bool hasChildren = childOffset + 6 <= blockEnd && BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(childOffset, 2)) != 0;
            return new VersionBlock(key, type, valueLength, value, offset, length, childOffset, blockEnd, usedTerminatedValue, hasChildren);
        }

        public static string ReadManifestExecutionLevel(Stream stream, PeResourceData resource, long maximumResourceBytes, bool restorePosition)
        {
            if (resource == null || resource.Size < 0 || resource.Size > Math.Min(maximumResourceBytes, 1048576L)) return null;
            int size = (int)resource.Size;
            if (size == 0) return null;
            long original = stream.Position;
            byte[] rented = ArrayPool<byte>.Shared.Rent(size);
            try
            {
                BinaryIO.ReadExactlyInto(stream, resource.Offset, rented.AsSpan(0, size), false);
                return ParseManifestExecutionLevel(rented.AsSpan(0, size));
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(rented);
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }

        public static string ParseManifestExecutionLevel(ReadOnlySpan<byte> bytes)
        {
            if (bytes.IsEmpty) return null;
            string text;
            if (bytes.Length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE)
                text = Encoding.Unicode.GetString(bytes.Slice(2));
            else if (bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF)
                text = Encoding.UTF8.GetString(bytes.Slice(3));
            else
                text = Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF');
            Match match = ExecutionLevelRegex.Match(text);
            return match.Success ? match.Groups["Level"].Value : null;
        }

        public static PeManagedResourceData[] ReadManagedResources(Stream stream, PeLayoutData layout, int maximumResources, long maximumResourceBytes, bool restorePosition)
        {
            return ReadManagedResources(stream, layout, maximumResources, maximumResourceBytes, restorePosition, null, null);
        }

        public static PeManagedResourceData[] ReadManagedResources(Stream stream, PeLayoutData layout, int maximumResources, long maximumResourceBytes, bool restorePosition, string[] wildcardPatterns, Func<string, bool> nameFilter = null)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("CLR manifest-resource parsing requires a readable, seekable PE stream.", nameof(stream));
            long original = stream.Position;
            try
            {
                if (stream.Position != 0) stream.Position = 0;
                using PEReader peReader = new PEReader(stream, PEStreamOptions.LeaveOpen, GetReaderSize(stream));
                if (!peReader.HasMetadata) return Array.Empty<PeManagedResourceData>();
                CorHeader corHeader = peReader.PEHeaders.CorHeader;
                if (corHeader == null) return Array.Empty<PeManagedResourceData>();
                DirectoryEntry resourceDir = corHeader.ResourcesDirectory;
                if (resourceDir.RelativeVirtualAddress == 0 || resourceDir.Size == 0) return Array.Empty<PeManagedResourceData>();

                long directoryOffset;
                if (layout != null)
                {
                    directoryOffset = RvaToOffset(unchecked((uint)resourceDir.RelativeVirtualAddress), layout.Sections);
                }
                else
                {
                    directoryOffset = -1;
                    uint rva = unchecked((uint)resourceDir.RelativeVirtualAddress);
                    foreach (SectionHeader section in peReader.PEHeaders.SectionHeaders)
                    {
                        long start = unchecked((uint)section.VirtualAddress);
                        long len = Math.Max((long)unchecked((uint)section.VirtualSize), unchecked((uint)section.SizeOfRawData));
                        if (rva >= start && rva < start + len) { directoryOffset = unchecked((uint)section.PointerToRawData) + (rva - start); break; }
                    }
                }
                long directorySize = resourceDir.Size;
                if (directoryOffset < 0 || directoryOffset > stream.Length || directorySize > stream.Length - directoryOffset)
                    throw new InvalidDataException("The CLR managed resource directory points outside the PE image.");

                MetadataReader metadataReader = peReader.GetMetadataReader();
                if (metadataReader.ManifestResources.Count > maximumResources)
                    throw new InvalidDataException($"The CLR metadata contains more than {maximumResources} manifest resources.");

                var results = new List<PeManagedResourceData>(metadataReader.ManifestResources.Count);
                Span<byte> sizeBuf = stackalloc byte[4];
                foreach (ManifestResourceHandle handle in metadataReader.ManifestResources)
                {
                    ManifestResource resource = metadataReader.GetManifestResource(handle);
                    if (!resource.Implementation.IsNil) continue;
                    string resourceName = metadataReader.GetString(resource.Name);
                    if (wildcardPatterns != null)
                    {
                        bool matched = false;
                        for (int i = 0; i < wildcardPatterns.Length; i++)
                        {
                            string pattern = wildcardPatterns[i];
                            if (pattern != null && MatchesWildcardIgnoreCase(resourceName.AsSpan(), pattern.AsSpan()))
                            {
                                matched = true;
                                break;
                            }
                        }
                        if (!matched) continue;
                    }
                    else if (nameFilter != null && !nameFilter(resourceName))
                    {
                        continue;
                    }
                    long recordRelativeOffset = resource.Offset;
                    if (recordRelativeOffset < 0 || recordRelativeOffset > directorySize - 4)
                        throw new InvalidDataException($"CLR manifest resource '{resourceName}' has an invalid record offset.");
                    long recordOffset = directoryOffset + recordRelativeOffset;
                    BinaryIO.ReadExactlyInto(stream, recordOffset, sizeBuf, false);
                    long resourceSize = BinaryPrimitives.ReadUInt32LittleEndian(sizeBuf);
                    if (resourceSize > maximumResourceBytes)
                        throw new InvalidDataException($"CLR manifest resource '{resourceName}' exceeds the {maximumResourceBytes}-byte limit.");
                    if (resourceSize > directorySize - recordRelativeOffset - 4)
                        throw new InvalidDataException($"CLR manifest resource '{resourceName}' is truncated.");
                    results.Add(new PeManagedResourceData
                    {
                        Name = resourceName,
                        Attributes = resource.Attributes,
                        Offset = recordOffset + 4,
                        Size = resourceSize,
                        ResourceDirectoryOffset = directoryOffset,
                        RelativeOffset = recordRelativeOffset
                    });
                }
                return results.ToArray();
            }
            finally { if (restorePosition && stream.Position != original) stream.Position = original; }
        }

        private static bool MatchesWildcardIgnoreCase(ReadOnlySpan<char> text, ReadOnlySpan<char> pattern)
        {
            int ti = 0, pi = 0, star = -1, match = 0;
            while (ti < text.Length)
            {
                if (pi < pattern.Length && (pattern[pi] == '?' || char.ToUpperInvariant(pattern[pi]) == char.ToUpperInvariant(text[ti])))
                {
                    ti++;
                    pi++;
                }
                else if (pi < pattern.Length && pattern[pi] == '*')
                {
                    star = pi++;
                    match = ti;
                }
                else if (star >= 0)
                {
                    pi = star + 1;
                    ti = ++match;
                }
                else
                {
                    return false;
                }
            }
            while (pi < pattern.Length && pattern[pi] == '*') pi++;
            return pi == pattern.Length;
        }

        public static PeImportData[] ReadImports(Stream stream, PeLayoutData layout, bool delay, bool restorePosition)
        {
            string directoryName = delay ? "DelayImport" : "Import";
            if (layout == null || !layout.DataDirectories.TryGetValue(directoryName, out PeDirectoryData directory) || directory.Offset < 0 || directory.Rva == 0) return Array.Empty<PeImportData>();
            long original = stream.Position;
            List<PeImportData> result = new List<PeImportData>();
            int descriptorSize = delay ? 32 : 20;
            Span<byte> descriptor = stackalloc byte[32];
            Span<byte> descSlice = descriptor.Slice(0, descriptorSize);
            try
            {
                for (int index = 0; index < 4096; index++)
                {
                    long offset = directory.Offset + (long)index * descriptorSize;
                    if (offset + descriptorSize > stream.Length) break;
                    BinaryIO.ReadExactlyInto(stream, offset, descSlice, false);
                    bool empty = true;
                    for (int i = 0; i < descSlice.Length; i++) if (descSlice[i] != 0) { empty = false; break; }
                    if (empty) break;
                    uint nameRva = BinaryPrimitives.ReadUInt32LittleEndian(descSlice.Slice(delay ? 4 : 12, 4));
                    if (nameRva == 0) continue;
                    if (delay && (BinaryPrimitives.ReadUInt32LittleEndian(descSlice.Slice(0, 4)) & 1) == 0)
                    {
                        if ((ulong)nameRva < layout.ImageBase) continue;
                        nameRva = checked((uint)((ulong)nameRva - layout.ImageBase));
                    }
                    long nameOffset = RvaToOffset(nameRva, layout.Sections);
                    string name = ReadAsciiZ(stream, nameOffset, 4096);
                    if (!string.IsNullOrWhiteSpace(name)) result.Add(new PeImportData { Name = name, IsDelayLoad = delay });
                }
                return result.ToArray();
            }
            finally { if (restorePosition && stream.Position != original) stream.Position = original; }
        }

        public static PeClrData ReadClrHeader(Stream stream, PeLayoutData layout, bool restorePosition)
        {
            if (layout == null || !layout.DataDirectories.TryGetValue("ClrRuntimeHeader", out PeDirectoryData directory) || directory.Offset < 0 || directory.Rva == 0) return null;
            long original = stream.Position;
            Span<byte> bytes = stackalloc byte[24];
            try
            {
                BinaryIO.ReadExactlyInto(stream, directory.Offset, bytes, false);
                return new PeClrData
                {
                    HeaderSize = BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(0, 4)),
                    MajorRuntimeVersion = BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(4, 2)),
                    MinorRuntimeVersion = BinaryPrimitives.ReadUInt16LittleEndian(bytes.Slice(6, 2)),
                    MetaDataRva = BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(8, 4)),
                    MetaDataSize = BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(12, 4)),
                    Flags = BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(16, 4)),
                    EntryPointToken = BinaryPrimitives.ReadUInt32LittleEndian(bytes.Slice(20, 4))
                };
            }
            finally { if (restorePosition && stream.Position != original) stream.Position = original; }
        }

        public static PeFrameworkData ReadManagedTargetFramework(Stream stream, PeLayoutData layout, bool restorePosition)
        {
            PeClrData clr = ReadClrHeader(stream, layout, true);
            if (clr == null || clr.MetaDataSize == 0 || clr.MetaDataSize > 268435456) return null;
            long metadataOffset = RvaToOffset(clr.MetaDataRva, layout.Sections);
            if (metadataOffset < 0 || clr.MetaDataSize > stream.Length - metadataOffset) return null;
            long original = stream.Position;
            const int chunkSize = 65536;
            const int overlap = 64;
            int totalBytes = checked((int)clr.MetaDataSize);
            int rentSize = Math.Min(totalBytes, chunkSize) + overlap;
            byte[] buffer = ArrayPool<byte>.Shared.Rent(rentSize);
            try
            {
                stream.Position = metadataOffset;
                int carry = 0;
                int consumed = 0;
                while (consumed < totalBytes)
                {
                    int toRead = Math.Min(chunkSize, totalBytes - consumed);
                    int read = stream.Read(buffer, carry, toRead);
                    if (read <= 0) break;
                    int windowLen = carry + read;
                    PeFrameworkData found = TryMatchTargetFramework(buffer.AsSpan(0, windowLen));
                    if (found != null) return found;
                    carry = Math.Min(overlap, windowLen);
                    if (carry > 0) Buffer.BlockCopy(buffer, windowLen - carry, buffer, 0, carry);
                    consumed += read;
                }
                return null;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }

        private static PeFrameworkData TryMatchTargetFramework(ReadOnlySpan<byte> window)
        {
            // Match (?<Name>\.NETFramework|\.NETCoreApp|\.NETStandard),Version=v(?<Version>[0-9]+(?:\.[0-9]+){0,3}) case-insensitively on raw ASCII bytes.
            int cursor = 0;
            while (cursor < window.Length)
            {
                int dot = window.Slice(cursor).IndexOf((byte)'.');
                if (dot < 0) return null;
                int start = cursor + dot;
                cursor = start + 1;
                int remaining = window.Length - start;
                if (remaining < 22) continue; // shortest: ".NETCoreApp,Version=v1" = 22 bytes

                int nameLen;
                if (EqualsAsciiIgnoreCase(window.Slice(start, Math.Min(13, remaining)), ".NETFramework")) nameLen = 13;
                else if (EqualsAsciiIgnoreCase(window.Slice(start, Math.Min(12, remaining)), ".NETStandard")) nameLen = 12;
                else if (EqualsAsciiIgnoreCase(window.Slice(start, Math.Min(11, remaining)), ".NETCoreApp")) nameLen = 11;
                else continue;

                int afterName = start + nameLen;
                if (window.Length - afterName < 11) continue; // ",Version=v" (10) + at least 1 digit
                if (!EqualsAsciiIgnoreCase(window.Slice(afterName, 10), ",Version=v")) continue;

                int verStart = afterName + 10;
                int pos = verStart;
                if (!IsAsciiDigit(window[pos])) continue;
                while (pos < window.Length && IsAsciiDigit(window[pos])) pos++;
                int dotCount = 0;
                while (dotCount < 3 && pos + 1 < window.Length && window[pos] == (byte)'.' && IsAsciiDigit(window[pos + 1]))
                {
                    dotCount++;
                    pos++;
                    while (pos < window.Length && IsAsciiDigit(window[pos])) pos++;
                }
                string name = Encoding.ASCII.GetString(window.Slice(start, nameLen));
                string version = Encoding.ASCII.GetString(window.Slice(verStart, pos - verStart));
                string raw = Encoding.ASCII.GetString(window.Slice(start, pos - start));
                return new PeFrameworkData { FrameworkName = name, Version = version, RawValue = raw };
            }
            return null;
        }

        private static bool EqualsAsciiIgnoreCase(ReadOnlySpan<byte> bytes, ReadOnlySpan<char> ascii)
        {
            if (bytes.Length != ascii.Length) return false;
            for (int i = 0; i < ascii.Length; i++)
            {
                byte b = bytes[i];
                char c = ascii[i];
                if (b == c) continue;
                if ((b | 0x20) == (c | 0x20) && ((uint)((b | 0x20) - 'a') <= ('z' - 'a'))) continue;
                return false;
            }
            return true;
        }

        private static bool IsAsciiDigit(byte b) => (uint)(b - '0') <= 9u;

        public static long RvaToOffset(uint rva, IList<PeSectionData> sections)
        {
            if (rva == 0) return -1;
            for (int i = 0; i < sections.Count; i++)
            {
                PeSectionData section = sections[i];
                long start = section.VirtualAddress;
                long size = Math.Max((long)section.VirtualSize, section.RawSize);
                if (rva >= start && rva < start + size) return section.RawOffset + (rva - start);
            }
            return -1;
        }

        private readonly struct ResourceNode
        {
            public readonly string Name;
            public readonly uint? Id;
            public readonly bool IsDirectory;
            public readonly uint Offset;

            public ResourceNode(string name, uint? id, bool isDirectory, uint offset)
            {
                Name = name; Id = id; IsDirectory = isDirectory; Offset = offset;
            }
        }

        private sealed class ResourceDirectoryReader
        {
            private const int MaximumTableEntries = 65535;
            private const int MaximumDecodedNameChars = 1024 * 1024;
            private readonly Stream stream;
            private readonly long resourceBase;
            private readonly long resourceLength;
            private readonly Dictionary<uint, string> nameCache = new Dictionary<uint, string>();
            private long remainingEntries;
            private int remainingNameChars = MaximumDecodedNameChars;

            public ResourceDirectoryReader(Stream stream, PeLayoutData layout, int maximumResources)
            {
                this.stream = stream;
                resourceBase = layout.ResourceOffset;
                resourceLength = Math.Max(0, Math.Min(layout.ResourceSize, stream.Length - resourceBase));
                // A nonempty three-level tree needs at most three entries per leaf.
                // Count every visit, including aliases into subtrees with no leaves.
                remainingEntries = Math.Max(MaximumTableEntries, 3L * maximumResources);
            }

            private long GetMetadataOffset(long offset, int size, string structure)
            {
                if (offset > resourceLength || size > resourceLength - offset)
                    throw new InvalidDataException($"A PE resource {structure} is outside the resource table.");
                return resourceBase + offset;
            }

            public void ReadMetadataInto(long offset, Span<byte> destination, string structure)
            {
                BinaryIO.ReadExactlyInto(stream, GetMetadataOffset(offset, destination.Length, structure), destination, false);
            }

            public ResourceNode[] ReadDirectory(uint directoryOffset)
            {
                Span<byte> header = stackalloc byte[16];
                ReadMetadataInto(directoryOffset, header, "directory header");
                int count = BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(12, 2)) + BinaryPrimitives.ReadUInt16LittleEndian(header.Slice(14, 2));
                int tableBytes = count * 8;
                long entriesOffset = GetMetadataOffset(directoryOffset + 16L, tableBytes, "directory entries");
                if (count > MaximumTableEntries) throw new PeResourceLimitException("The PE resource directory contains too many entries.");
                if (count > remainingEntries) throw new PeResourceLimitException("The PE resource tree exceeds the directory entry traversal limit.");
                remainingEntries -= count;
                if (count == 0) return Array.Empty<ResourceNode>();

                ResourceNode[] nodes = new ResourceNode[count];
                byte[] rented = count > 64 ? ArrayPool<byte>.Shared.Rent(tableBytes) : null;
                try
                {
                    Span<byte> entriesSpan = rented != null ? rented.AsSpan(0, tableBytes) : stackalloc byte[tableBytes];
                    BinaryIO.ReadExactlyInto(stream, entriesOffset, entriesSpan, false);
                    for (int index = 0; index < count; index++)
                    {
                        int at = index * 8;
                        uint nameValue = BinaryPrimitives.ReadUInt32LittleEndian(entriesSpan.Slice(at, 4));
                        uint dataValue = BinaryPrimitives.ReadUInt32LittleEndian(entriesSpan.Slice(at + 4, 4));
                        bool named = (nameValue & 0x80000000U) != 0;
                        nodes[index] = new ResourceNode(
                            named ? ReadName(nameValue & 0x7FFFFFFFU) : null,
                            named ? (uint?)null : (nameValue & 0xFFFFU),
                            (dataValue & 0x80000000U) != 0,
                            dataValue & 0x7FFFFFFFU
                        );
                    }
                    return nodes;
                }
                finally
                {
                    if (rented != null) ArrayPool<byte>.Shared.Return(rented);
                }
            }

            private string ReadName(uint offset)
            {
                if (nameCache.TryGetValue(offset, out string cached)) return cached;
                Span<byte> lengthBytes = stackalloc byte[2];
                ReadMetadataInto(offset, lengthBytes, "name length");
                ushort length = BinaryPrimitives.ReadUInt16LittleEndian(lengthBytes);
                int byteLength = length * 2;
                long charactersOffset = GetMetadataOffset(offset + 2L, byteLength, "name characters");
                if (length > 32768) throw new PeResourceLimitException("The PE resource name is too long.");
                if (length > remainingNameChars) throw new PeResourceLimitException("The PE resource directory exceeds the decoded name budget.");
                remainingNameChars -= length;
                if (byteLength == 0)
                {
                    nameCache[offset] = string.Empty;
                    return string.Empty;
                }
                byte[] rented = byteLength > 256 ? ArrayPool<byte>.Shared.Rent(byteLength) : null;
                try
                {
                    Span<byte> charSpan = rented != null ? rented.AsSpan(0, byteLength) : stackalloc byte[byteLength];
                    BinaryIO.ReadExactlyInto(stream, charactersOffset, charSpan, false);
                    string decoded = Encoding.Unicode.GetString(charSpan);
                    nameCache[offset] = decoded;
                    return decoded;
                }
                finally
                {
                    if (rented != null) ArrayPool<byte>.Shared.Return(rented);
                }
            }
        }

        private static string ReadAsciiZ(Stream stream, long offset, int maximum)
        {
            if (offset < 0 || offset >= stream.Length) return null;
            int avail = (int)Math.Min(maximum, stream.Length - offset);
            if (avail == 0) return string.Empty;
            stream.Position = offset;
            if (avail <= 256)
            {
                Span<byte> buf = stackalloc byte[avail];
                int read = stream.Read(buf);
                int nul = buf.Slice(0, read).IndexOf((byte)0);
                return Encoding.ASCII.GetString(buf.Slice(0, nul >= 0 ? nul : read));
            }
            int firstChunk = Math.Min(256, avail);
            Span<byte> fast = stackalloc byte[256];
            int fastRead = stream.Read(fast.Slice(0, firstChunk));
            int fastNul = fast.Slice(0, fastRead).IndexOf((byte)0);
            if (fastNul >= 0 || fastRead < firstChunk)
                return Encoding.ASCII.GetString(fast.Slice(0, fastNul >= 0 ? fastNul : fastRead));

            byte[] rented = ArrayPool<byte>.Shared.Rent(avail);
            try
            {
                fast.Slice(0, fastRead).CopyTo(rented);
                int total = fastRead;
                while (total < avail)
                {
                    int read = stream.Read(rented, total, avail - total);
                    if (read <= 0) break;
                    int nul = rented.AsSpan(total, read).IndexOf((byte)0);
                    if (nul >= 0) return Encoding.ASCII.GetString(rented.AsSpan(0, total + nul));
                    total += read;
                }
                return Encoding.ASCII.GetString(rented.AsSpan(0, total));
            }
            finally { ArrayPool<byte>.Shared.Return(rented); }
        }

        /// <summary>
        /// Read the first PKCS#7 SignedData blob (WIN_CERTIFICATE wCertificateType == 0x0002)
        /// from PE IMAGE_DIRECTORY_ENTRY_SECURITY for portable Authenticode inspection.
        /// </summary>
        public static byte[] ReadSecurityCertificateBytes(Stream stream, PeLayoutData layout, long maximumBytes, bool restorePosition)
        {
            if (stream == null) throw new ArgumentNullException(nameof(stream));
            if (layout == null || layout.DataDirectories == null) return null;
            if (!layout.DataDirectories.TryGetValue("Certificate", out PeDirectoryData sec) || sec == null || sec.Offset <= 0 || sec.Size < 8)
                return null;
            long original = stream.Position;
            try
            {
                long dirEnd = Math.Min(stream.Length, sec.Offset + sec.Size);
                long pos = sec.Offset;
                Span<byte> hdr = stackalloc byte[8];
                while (pos + 8 <= dirEnd)
                {
                    stream.Position = pos;
                    if (stream.Read(hdr) < 8) break;
                    uint dwLength = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(0, 4));
                    ushort wCertType = BinaryPrimitives.ReadUInt16LittleEndian(hdr.Slice(6, 2));
                    if (dwLength < 8 || pos + dwLength > dirEnd) break;
                    int payloadLen = checked((int)(dwLength - 8));
                    if (wCertType == 0x0002 && payloadLen > 0 && payloadLen <= maximumBytes)
                    {
                        byte[] pkcs7 = new byte[payloadLen];
                        stream.ReadExactly(pkcs7, 0, payloadLen);
                        return pkcs7;
                    }
                    // WIN_CERTIFICATE entries are 8-byte aligned.
                    long advance = ((long)dwLength + 7L) & ~7L;
                    if (advance <= 0) break;
                    pos += advance;
                }
                return null;
            }
            finally
            {
                if (restorePosition && stream.Position != original) stream.Position = original;
            }
        }
    }
}
