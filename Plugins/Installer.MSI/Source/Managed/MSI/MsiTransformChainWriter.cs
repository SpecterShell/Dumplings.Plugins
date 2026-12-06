// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.IO;

namespace Dumplings.WindowsInstaller.Partial
{
    /// <summary>One standalone MST or explicitly named direct MST storage in an MSP.</summary>
    public sealed class MsiTransformSource
    {
        public string Path { get; }
        public string StorageName { get; }
        public MsiTransformSource(string path, string storageName = null)
        {
            Path = path;
            StorageName = storageName;
        }
    }

    public static partial class MsiSafeWriter
    {
        /// <summary>
        /// Apply up to 32 transforms in order, validating each against the preceding result.
        /// Two alternating sibling files bound staging to two additional MSI copies. Only
        /// the complete chain is published. This is database transformation, not MSP servicing.
        /// </summary>
        public static MsiWriteResult ApplyTransformChain(string path, string destinationPath, MsiTransformSource[] transforms)
        {
            RequireAbsolutePath(path, nameof(path));
            RequireAbsolutePath(destinationPath, nameof(destinationPath));
            if (transforms == null || transforms.Length == 0 || transforms.Length > 32)
                throw new ArgumentException("Supply between 1 and 32 ordered transforms.", nameof(transforms));
            foreach (var selection in transforms)
            {
                if (selection == null) throw new ArgumentException("A transform selection cannot be null.", nameof(transforms));
                RequireAbsolutePath(selection.Path, nameof(transforms));
                if (!File.Exists(selection.Path)) throw new FileNotFoundException("A selected transform does not exist.", selection.Path);
                if (selection.StorageName != null) MsiCompoundMember.ValidateDirectoryName(selection.StorageName);
            }
            if (File.Exists(destinationPath) || Directory.Exists(destinationPath))
                throw new IOException("The destination already exists.");
            string parent = System.IO.Path.GetDirectoryName(destinationPath);
            if (!Directory.Exists(parent)) throw new DirectoryNotFoundException("The destination directory does not exist.");
            string prefix = System.IO.Path.Combine(parent, $".dumplings-msi-chain-{Guid.NewGuid():N}");
            string[] temporary = { prefix + "-0.tmp", prefix + "-1.tmp" };
            string current = path;
            long bytes = 0;
            try
            {
                for (int i = 0; i < transforms.Length; i++)
                {
                    string next = temporary[i % temporary.Length];
                    var selection = transforms[i];
                    var result = ApplyTransform(current, next, selection.Path, selection.StorageName);
                    bytes = checked(bytes + result.BytesWritten);
                    // The next writer has released all handles before the preceding copy is removed.
                    if (i != 0) File.Delete(current);
                    current = next;
                }
                File.Move(current, destinationPath, overwrite: false);
                return new MsiWriteResult { DestinationPath = destinationPath, Target = "TransformChain", BytesWritten = bytes };
            }
            catch (Exception error)
            {
                var failures = new List<Exception>();
                foreach (string file in temporary)
                {
                    try { File.Delete(file); }
                    catch (IOException cleanup) { failures.Add(cleanup); }
                    catch (UnauthorizedAccessException cleanup) { failures.Add(cleanup); }
                }
                if (failures.Count != 0)
                {
                    failures.Insert(0, error);
                    throw new AggregateException("The transform chain failed and some staged copies could not be removed.", failures);
                }
                throw;
            }
        }
    }
}
