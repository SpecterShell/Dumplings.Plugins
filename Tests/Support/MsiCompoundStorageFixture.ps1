# SPDX-License-Identifier: Apache-2.0
# Native structured storage supplies an independent v3/v4 container oracle.
function Initialize-TestCompoundStorage {
  if ('Dumplings.Tests.CompoundStorage' -as [type]) { return }
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
namespace Dumplings.Tests
{
    [ComImport, Guid("0000000b-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IStorage
    {
        void CreateStream([MarshalAs(UnmanagedType.LPWStr)] string name, uint mode, uint reserved1, uint reserved2, out IStream stream);
        void OpenStream([MarshalAs(UnmanagedType.LPWStr)] string name, IntPtr reserved1, uint mode, uint reserved2, out IStream stream);
        void CreateStorage([MarshalAs(UnmanagedType.LPWStr)] string name, uint mode, uint reserved1, uint reserved2, out IStorage storage);
        void OpenStorage([MarshalAs(UnmanagedType.LPWStr)] string name, IStorage priority, uint mode, IntPtr exclude, uint reserved, out IStorage storage);
        void CopyTo(uint count, IntPtr excludeIids, IntPtr excludeNames, IStorage destination);
        void MoveElementTo([MarshalAs(UnmanagedType.LPWStr)] string name, IStorage destination, [MarshalAs(UnmanagedType.LPWStr)] string newName, uint flags);
        void Commit(uint flags);
        void Revert();
        void EnumElements(uint reserved1, IntPtr reserved2, uint reserved3, out IntPtr enumerator);
        void DestroyElement([MarshalAs(UnmanagedType.LPWStr)] string name);
        void RenameElement([MarshalAs(UnmanagedType.LPWStr)] string oldName, [MarshalAs(UnmanagedType.LPWStr)] string newName);
        void SetElementTimes([MarshalAs(UnmanagedType.LPWStr)] string name, IntPtr created, IntPtr accessed, IntPtr modified);
        void SetClass(ref Guid clsid);
        void SetStateBits(uint bits, uint mask);
        void Stat(out STATSTG stat, uint flags);
    }

    public static class CompoundStorage
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct Options { internal ushort Version, Reserved; internal uint SectorSize; internal IntPtr Template; }
        [DllImport("ole32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        private static extern void StgOpenStorage(string path, IStorage priority, uint mode, IntPtr exclude, uint reserved, out IStorage storage);
        [DllImport("ole32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        private static extern void StgCreateStorageEx(string path, uint mode, uint format, uint attributes, ref Options options, IntPtr security, ref Guid iid, out IStorage storage);

        // Bypass MSI stream-name encoding to establish the actual CFB names.
        public static void AddRootByte(string path, string name, byte value)
        {
            IStorage storage = null;
            IStream stream = null;
            try
            {
                // STGM_READWRITE | STGM_SHARE_EXCLUSIVE, with no STGM_CREATE.
                StgOpenStorage(path, null, 0x12, IntPtr.Zero, 0, out storage);
                storage.CreateStream(name, 0x12, 0, 0, out stream);
                stream.Write(new[] { value }, 1, IntPtr.Zero);
                storage.Commit(0);
            }
            finally
            {
                if (stream != null) Marshal.FinalReleaseComObject(stream);
                if (storage != null) Marshal.FinalReleaseComObject(storage);
            }
        }

        public static byte ReadRootByte(string path, string name)
        {
            byte[] data = ReadRootBytes(path, name, 1);
            if (data.Length != 1) throw new InvalidDataException("Expected a one-byte fixture stream.");
            return data[0];
        }

        public static void RemoveRoot(string path, string name)
        {
            IStorage storage = null;
            try
            {
                StgOpenStorage(path, null, 0x12, IntPtr.Zero, 0, out storage);
                storage.DestroyElement(name);
                storage.Commit(0);
            }
            finally { if (storage != null) Marshal.FinalReleaseComObject(storage); }
        }

        public static byte[] ReadRootBytes(string path, string name, int maximumBytes = 2 * 1024 * 1024)
        {
            IStorage storage = null;
            IStream stream = null;
            try
            {
                // STGM_READ with STGM_SHARE_DENY_WRITE for storage and STGM_SHARE_EXCLUSIVE for stream.
                StgOpenStorage(path, null, 0x20, IntPtr.Zero, 0, out storage);
                storage.OpenStream(name, IntPtr.Zero, 0x10, 0, out stream);
                stream.Stat(out var stat, 1);
                if (stat.cbSize < 0 || stat.cbSize > maximumBytes) throw new InvalidDataException("The fixture stream exceeds the read bound.");
                byte[] data = new byte[(int)stat.cbSize];
                stream.Read(data, data.Length, IntPtr.Zero);
                return data;
            }
            finally
            {
                if (stream != null) Marshal.FinalReleaseComObject(stream);
                if (storage != null) Marshal.FinalReleaseComObject(storage);
            }
        }

        public static void ReplaceRootBytes(string path, string name, byte[] bytes)
        {
            if (bytes == null || bytes.Length > 32 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(bytes));
            IStorage storage = null;
            IStream stream = null;
            try
            {
                StgOpenStorage(path, null, 0x12, IntPtr.Zero, 0, out storage);
                storage.OpenStream(name, IntPtr.Zero, 0x12, 0, out stream);
                stream.SetSize(bytes.Length);
                stream.Write(bytes, bytes.Length, IntPtr.Zero);
                storage.Commit(0);
            }
            finally
            {
                if (stream != null) Marshal.FinalReleaseComObject(stream);
                if (storage != null) Marshal.FinalReleaseComObject(storage);
            }
        }

        public static void Copy(string path, string destination, uint sectorSize)
        {
            if (sectorSize != 512 && sectorSize != 4096) throw new ArgumentOutOfRangeException(nameof(sectorSize));
            IStorage source = null, target = null;
            try
            {
                StgOpenStorage(path, null, 0x20, IntPtr.Zero, 0, out source);
                var options = new Options { Version = 1, SectorSize = sectorSize };
                var iid = typeof(IStorage).GUID;
                // STGM_CREATE | STGM_READWRITE | STGM_SHARE_EXCLUSIVE, STGFMT_DOCFILE.
                StgCreateStorageEx(destination, 0x1012, 5, 0, ref options, IntPtr.Zero, ref iid, out target);
                source.CopyTo(0, IntPtr.Zero, IntPtr.Zero, target);
                source.Stat(out var stat, 1);
                target.SetClass(ref stat.clsid);
                target.Commit(0);
            }
            finally
            {
                if (target != null) Marshal.FinalReleaseComObject(target);
                if (source != null) Marshal.FinalReleaseComObject(source);
            }
        }

        public static void AddStorageChain(string path, int depth)
        {
            if (depth < 1 || depth > 256) throw new ArgumentOutOfRangeException(nameof(depth));
            var owned = new List<IStorage>();
            try
            {
                StgOpenStorage(path, null, 0x12, IntPtr.Zero, 0, out var root);
                owned.Add(root);
                for (int i = 0; i < depth; i++)
                {
                    owned[owned.Count - 1].CreateStorage("nested_storage_" + i.ToString("D4") + "xxxxxxxxxxxx", 0x1012, 0, 0, out var child);
                    owned.Add(child);
                }
                for (int i = owned.Count - 1; i >= 0; i--) owned[i].Commit(0);
            }
            finally { for (int i = owned.Count - 1; i >= 0; i--) Marshal.FinalReleaseComObject(owned[i]); }
        }

        public static void PackTransform(string transformPath, string patchPath, string name, bool append = false)
        {
            IStorage source = null, patch = null, child = null;
            try
            {
                StgOpenStorage(transformPath, null, 0x20, IntPtr.Zero, 0, out source);
                if (append) StgOpenStorage(patchPath, null, 0x12, IntPtr.Zero, 0, out patch);
                else
                {
                    var options = new Options { Version = 1, SectorSize = 512 };
                    var iid = typeof(IStorage).GUID;
                    StgCreateStorageEx(patchPath, 0x1012, 5, 0, ref options, IntPtr.Zero, ref iid, out patch);
                }
                var patchClsid = new Guid("000c1086-0000-0000-c000-000000000046");
                patch.SetClass(ref patchClsid);
                patch.CreateStorage(name, 0x1012, 0, 0, out child);
                source.CopyTo(0, IntPtr.Zero, IntPtr.Zero, child);
                source.Stat(out var stat, 1);
                child.SetClass(ref stat.clsid);
                child.Commit(0);
                patch.Commit(0);
            }
            finally
            {
                if (child != null) Marshal.FinalReleaseComObject(child);
                if (patch != null) Marshal.FinalReleaseComObject(patch);
                if (source != null) Marshal.FinalReleaseComObject(source);
            }
        }

        public static void ExtractTransform(string patchPath, string name, string transformPath)
        {
            IStorage patch = null, child = null, target = null;
            try
            {
                StgOpenStorage(patchPath, null, 0x20, IntPtr.Zero, 0, out patch);
                patch.OpenStorage(name, null, 0x10, IntPtr.Zero, 0, out child);
                var options = new Options { Version = 1, SectorSize = 512 };
                var iid = typeof(IStorage).GUID;
                StgCreateStorageEx(transformPath, 0x1012, 5, 0, ref options, IntPtr.Zero, ref iid, out target);
                child.CopyTo(0, IntPtr.Zero, IntPtr.Zero, target);
                child.Stat(out var stat, 1);
                target.SetClass(ref stat.clsid);
                target.Commit(0);
            }
            finally
            {
                if (target != null) Marshal.FinalReleaseComObject(target);
                if (child != null) Marshal.FinalReleaseComObject(child);
                if (patch != null) Marshal.FinalReleaseComObject(patch);
            }
        }
    }
}
'@
}
