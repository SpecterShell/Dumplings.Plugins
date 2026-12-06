// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;

namespace Dumplings.ZeroInstall
{
    public sealed class ZeroInstallManagedIdentityResult
    {
        public string AssemblyName { get; set; }
        public Version AssemblyVersion { get; set; }
        public string[] MatchedTypeNames { get; set; }
    }

    public static class ZeroInstallIdentityScanner
    {
        public static ZeroInstallManagedIdentityResult ScanIdentity(Stream stream, int readerSize, string[] targetFullNames)
        {
            if (stream is null) throw new ArgumentNullException(nameof(stream));

            var targets = new List<(string Namespace, string Name, string FullName)>();
            if (targetFullNames is not null)
            {
                var seen = new HashSet<string>(StringComparer.Ordinal);
                for (int i = 0; i < targetFullNames.Length; i++)
                {
                    string full = targetFullNames[i];
                    if (string.IsNullOrEmpty(full) || !seen.Add(full)) continue;
                    int dot = full.LastIndexOf('.');
                    if (dot > 0)
                    {
                        targets.Add((full.Substring(0, dot), full.Substring(dot + 1), full));
                    }
                    else
                    {
                        targets.Add((string.Empty, full, full));
                    }
                }
            }

            long savedPosition = stream.Position;
            try
            {
                stream.Position = 0;
                using var peReader = new PEReader(stream, PEStreamOptions.LeaveOpen, readerSize);
                if (!peReader.HasMetadata)
                {
                    return new ZeroInstallManagedIdentityResult
                    {
                        AssemblyName = null,
                        AssemblyVersion = null,
                        MatchedTypeNames = Array.Empty<string>()
                    };
                }

                MetadataReader reader = peReader.GetMetadataReader();
                AssemblyDefinition asmDef = reader.GetAssemblyDefinition();
                string assemblyName = reader.GetString(asmDef.Name);

                var matched = new List<string>(targets.Count);
                int remaining = targets.Count;
                var foundFlags = new bool[targets.Count];

                if (remaining > 0)
                {
                    foreach (TypeDefinitionHandle handle in reader.TypeDefinitions)
                    {
                        TypeDefinition td = reader.GetTypeDefinition(handle);
                        for (int i = 0; i < targets.Count; i++)
                        {
                            if (foundFlags[i]) continue;
                            var t = targets[i];
                            if (reader.StringComparer.Equals(td.Name, t.Name) &&
                                (t.Namespace.Length == 0 ? td.Namespace.IsNil : reader.StringComparer.Equals(td.Namespace, t.Namespace)))
                            {
                                foundFlags[i] = true;
                                matched.Add(t.FullName);
                                remaining--;
                            }
                        }
                        if (remaining == 0) break;
                    }
                }

                matched.Sort(StringComparer.Ordinal);
                return new ZeroInstallManagedIdentityResult
                {
                    AssemblyName = assemblyName,
                    AssemblyVersion = asmDef.Version,
                    MatchedTypeNames = matched.ToArray()
                };
            }
            finally
            {
                stream.Position = savedPosition;
            }
        }
    }
}
