// SPDX-License-Identifier: GPL-2.0-or-later
using System;
using System.IO;
using System.Runtime.InteropServices;

namespace Dumplings.AdvancedInstaller
{
    public sealed class EncryptedArchiveHeaderException : IOException
    {
        internal EncryptedArchiveHeaderException() : base("The Advanced Installer 7z header is AES-256 encrypted.") { }
    }

    public sealed class ArchiveEntry
    {
        public uint Index { get; }
        public string Name { get; }
        public long Length { get; }
        public bool IsDirectory { get; }
        public bool IsEncrypted { get; }
        public bool IsLink { get; }

        internal ArchiveEntry(uint index, string name, ulong size, uint flags)
        {
            Index = index;
            Name = name;
            Length = checked((long)size);
            IsDirectory = (flags & 1) != 0;
            IsEncrypted = (flags & 2) != 0;
            IsLink = (flags & 4) != 0;
        }
    }

    public sealed unsafe class SevenZipArchive : IDisposable
    {
        [UnmanagedFunctionPointer(CallingConvention.Cdecl, CharSet = CharSet.Unicode)]
        private delegate int OpenFile(string path, out nint archive);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate void CloseFile(nint archive);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate uint CountFiles(nint archive);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int GetEntry(nint archive, uint index, out ulong size, out uint flags, out uint nameLength);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate void GetName(nint archive, uint index, char* name);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int DecodeEntry(nint archive, uint index, out byte* bytes, out nuint size);

        private nint library;
        private nint archive;
        private readonly CloseFile close;
        private readonly GetEntry getEntry;
        private readonly GetName getName;
        private readonly DecodeEntry decode;

        public uint Count { get; }

        public SevenZipArchive(string decoderPath, string archivePath)
        {
            if (!Path.IsPathFullyQualified(decoderPath) || !Path.IsPathFullyQualified(archivePath))
                throw new ArgumentException("The decoder and archive paths must be absolute.");
            library = NativeLibrary.Load(decoderPath, typeof(SevenZipArchive).Assembly, DllImportSearchPath.SafeDirectories);
            try
            {
                close = Export<CloseFile>("Dump7zClose");
                getEntry = Export<GetEntry>("Dump7zEntry");
                getName = Export<GetName>("Dump7zName");
                decode = Export<DecodeEntry>("Dump7zDecode");
                int status = Export<OpenFile>("Dump7zOpen")(archivePath, out archive);
                if (status == 100) throw new EncryptedArchiveHeaderException();
                CheckStatus(status);
                Count = Export<CountFiles>("Dump7zCount")(archive);
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        private T Export<T>(string name) where T : Delegate =>
            Marshal.GetDelegateForFunctionPointer<T>(NativeLibrary.GetExport(library, name));

        public ArchiveEntry ReadEntry(uint index)
        {
            ObjectDisposedException.ThrowIf(archive == 0, this);
            CheckStatus(getEntry(archive, index, out ulong size, out uint flags, out uint nameLength));
            var name = new char[nameLength];
            fixed (char* destination = name) getName(archive, index, destination);
            return new ArchiveEntry(index, new string(name, 0, name.Length - 1), size, flags);
        }

        public void WriteEntry(uint index, string root, string destination, bool overwrite, long remainingBytes)
        {
            ArchiveEntry entry = ReadEntry(index);
            if (entry.IsDirectory || entry.IsLink) throw new InvalidDataException("Archive links and nonregular files are not extracted.");
            if (entry.IsEncrypted) throw new InvalidDataException("The Advanced Installer 7z payload is AES-256 encrypted.");
            if (entry.Length > remainingBytes) throw new InvalidDataException("The Advanced Installer 7z selection exceeds its output limit.");
            // Decode and validate CRC before modifying or creating an output file.
            CheckStatus(decode(archive, index, out byte* bytes, out nuint size));
            if ((ulong)size != (ulong)entry.Length) throw new InvalidDataException("The decoded 7z file length does not match its catalog.");

            string directory = Path.GetDirectoryName(destination);
            string relative = Path.GetRelativePath(root, destination);
            bool hasDriveColon = OperatingSystem.IsWindows() && relative.Contains(':');
            if (Path.IsPathRooted(relative) || relative == "." || relative == ".." ||
                relative.StartsWith("..\\", StringComparison.Ordinal) ||
                relative.StartsWith("../", StringComparison.Ordinal) || hasDriveColon)
                throw new InvalidDataException("The 7z output is not a regular path under the extraction root.");
            StringComparison pathCmp = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
            for (string parent = directory; !string.IsNullOrEmpty(parent); parent = Path.GetDirectoryName(parent))
            {
                RejectExistingLink(parent);
                if (Path.TrimEndingDirectorySeparator(parent).Equals(Path.TrimEndingDirectorySeparator(root), pathCmp)) break;
            }
            RejectExistingLink(destination);
            Directory.CreateDirectory(directory);

            string temporary = Path.Combine(directory, $".dumplings-7z-{Guid.NewGuid():N}.tmp");
            bool created = false;
            try
            {
                using (var output = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    created = true;
                    if (size != 0)
                    {
                        using var input = new UnmanagedMemoryStream(bytes, entry.Length);
                        input.CopyTo(output);
                    }
                }
                File.Move(temporary, destination, overwrite);
                created = false;
            }
            finally { if (created) File.Delete(temporary); }
        }

        private static void RejectExistingLink(string path)
        {
            FileAttributes attributes;
            try { attributes = File.GetAttributes(path); }
            catch (FileNotFoundException) { return; }
            catch (DirectoryNotFoundException) { return; }
            if ((attributes & FileAttributes.ReparsePoint) != 0)
                throw new IOException($"The 7z output path contains a reparse point: {path}");
        }

        private static void CheckStatus(int status)
        {
            if (status == 0) return;
            throw new InvalidDataException(status switch
            {
                2 => "The Advanced Installer 7z metadata or solid block exceeds the decoder memory budget.",
                3 => "The Advanced Installer 7z checksum does not match.",
                4 => "The Advanced Installer 7z archive uses an unsupported coder or layout.",
                6 => "The Advanced Installer 7z archive is truncated.",
                8 => "Could not read the Advanced Installer 7z archive.",
                100 => "The Advanced Installer 7z payload is AES-256 encrypted.",
                101 => "The Advanced Installer 7z catalog exceeds the 200000-entry limit.",
                _ => $"Invalid Advanced Installer 7z archive (SDK status {status})."
            });
        }

        public void Dispose()
        {
            if (archive != 0)
            {
                close(archive);
                archive = 0;
            }
            if (library != 0)
            {
                NativeLibrary.Free(library);
                library = 0;
            }
        }
    }
}
