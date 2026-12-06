// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers.Binary;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.IO;
using System.Text;

namespace Dumplings.Installers.AKInstaller
{
    public sealed class IndexedRecordGroup
    {
        public int Index { get; init; }
        public OrderedDictionary Fields { get; init; }
    }

    public sealed class ProjectedFileOperation
    {
        public int Index { get; init; }
        public string EncodedOperation { get; init; }
        public string ApplicabilityCode { get; init; }
        public string Applicability { get; init; }
        public string OperationCode { get; init; }
        public string Operation { get; init; }
        public string PhaseCode { get; init; }
        public string Phase { get; init; }
        public string Source { get; init; }
        public string Destination { get; init; }
        public string Condition { get; init; }
        public bool IsDecoded { get; init; }
        public bool IsStructurallyValid { get; init; }
        public object RawFields { get; init; }
    }

    public sealed class ProjectedShortcut
    {
        public int Index { get; init; }
        public object Name { get; init; }
        public string Directory { get; init; }
        public object Arguments { get; init; }
        public string WorkingDirectory { get; init; }
        public object Description { get; init; }
        public string Target { get; init; }
        public string Icon { get; init; }
        public object HotKey { get; init; }
        public object Condition { get; init; }
        public OrderedDictionary RawFields { get; init; }
    }

    public sealed class ProjectedIniFileOperation
    {
        public int Index { get; init; }
        public string Path { get; init; }
        public object Section { get; init; }
        public object Key { get; init; }
        public string Value { get; init; }
        public object Flags { get; init; }
        public object Condition { get; init; }
        public OrderedDictionary RawFields { get; init; }
    }

    public sealed class ProjectedExecutedPayload
    {
        public int Index { get; init; }
        public string Path { get; init; }
        public object Arguments { get; init; }
        public string WorkingDirectory { get; init; }
        public object DisplayName { get; init; }
        public object SuccessCodes { get; init; }
        public object DetectionProperty { get; init; }
        public object Condition { get; init; }
        public object DetectionExpression { get; init; }
        public OrderedDictionary RawFields { get; init; }
    }

    public sealed class ProjectedLaunchCondition
    {
        public int Index { get; init; }
        public object Condition { get; init; }
        public object Message { get; init; }
        public bool? AbortOnFailure { get; init; }
        public OrderedDictionary RawFields { get; init; }
    }

    public sealed class ProjectedPermission
    {
        public int Index { get; init; }
        public string Path { get; init; }
        public object Principal { get; init; }
        public object Domain { get; init; }
        public object AccessMask { get; init; }
        public object Flags { get; init; }
        public OrderedDictionary RawFields { get; init; }
    }

    public sealed class ProjectedDirectoryAttributeOperation
    {
        public int Index { get; init; }
        public string Path { get; init; }
        public uint? AttributeMask { get; init; }
        public string Attributes { get; init; }
        public OrderedDictionary RawFields { get; init; }
    }

    public sealed class ProjectedCompiledProperty
    {
        public int Index { get; init; }
        public object Name { get; init; }
        public string Value { get; init; }
        public object TypeCode { get; init; }
        public object Condition { get; init; }
        public OrderedDictionary RawFields { get; init; }
    }

    public sealed class ProjectedExtensionModule
    {
        public int Index { get; init; }
        public object Identifier { get; init; }
        public object LibraryArchiveKey { get; init; }
        public object DataArchiveKey { get; init; }
        public object DisplayText { get; init; }
        public OrderedDictionary RawFields { get; init; }
    }

    public sealed class ProjectedSystemEffects
    {
        public ProjectedShortcut[] Shortcuts { get; init; } = Array.Empty<ProjectedShortcut>();
        public ProjectedIniFileOperation[] IniFileOperations { get; init; } = Array.Empty<ProjectedIniFileOperation>();
        public ProjectedExecutedPayload[] ExecutedPayloads { get; init; } = Array.Empty<ProjectedExecutedPayload>();
        public ProjectedLaunchCondition[] LaunchConditions { get; init; } = Array.Empty<ProjectedLaunchCondition>();
        public ProjectedPermission[] Permissions { get; init; } = Array.Empty<ProjectedPermission>();
        public ProjectedDirectoryAttributeOperation[] DirectoryAttributeOperations { get; init; } = Array.Empty<ProjectedDirectoryAttributeOperation>();
        public ProjectedCompiledProperty[] CompiledProperties { get; init; } = Array.Empty<ProjectedCompiledProperty>();
        public ProjectedExtensionModule[] ExtensionModules { get; init; } = Array.Empty<ProjectedExtensionModule>();
        public ProjectedFileOperation[] FileOperations { get; init; } = Array.Empty<ProjectedFileOperation>();
    }

    public sealed class ProjectedPayloadItem
    {
        public string Path { get; init; }
        public string FileName { get; init; }
        public string ArchiveKey { get; init; }
        public string Destination { get; init; }
        public string Condition { get; init; }
        public long Length { get; init; }
        public long DeclaredLength { get; init; }
        public long? PhysicalLength { get; init; }
        public bool? SizeMatchesPhysical { get; init; }
    }

    public sealed class ProjectedRegistryWrite
    {
        public string Hive { get; init; }
        public string Root { get; init; }
        public string View { get; init; }
        public string Key { get; init; }
        public string Name { get; init; }
        public object Value { get; init; }
        public string Type { get; init; }
        public bool? Create { get; init; }
        public bool? RemoveOnUninstall { get; init; }
        public bool? OnlyIfNotExists { get; init; }
        public bool? IgnoreErrors { get; init; }
        public bool? NoTrailingSlash { get; init; }
        public object ConditionValue { get; init; }
        public string Source { get; init; }
    }

    public sealed class ClassicCatalogDescriptor
    {
        public int Kind { get; init; }
        public byte[] Identifier { get; init; }
        public long CompressedSize { get; init; }
    }

    public sealed class ClassicCatalogCandidate
    {
        public long Offset { get; init; }
        public ClassicCatalogDescriptor[] Descriptors { get; init; }
    }

    public static class AKNativeProjector
    {
        private static readonly char[] InvalidDestChars = { ':', '<', '>', '"', '|', '?', '*' };

        public static string ResolveVariable(string value, IDictionary variables)
        {
            if (value == null)
                return null;
            int firstOpen = value.IndexOf('<');
            if (firstOpen < 0)
                return value;

            Dictionary<string, string> lookup = BuildVariableLookup(variables);
            return ResolveVariableCore(value, lookup);
        }

        private static Dictionary<string, string> BuildVariableLookup(IDictionary variables)
        {
            var dict = new Dictionary<string, string>(variables?.Count ?? 0, StringComparer.OrdinalIgnoreCase);
            if (variables != null)
            {
                foreach (DictionaryEntry entry in variables)
                {
                    if (entry.Key is string key)
                        dict[key] = entry.Value?.ToString() ?? string.Empty;
                }
            }
            return dict;
        }

        private static string ResolveVariableCore(string value, Dictionary<string, string> lookup)
        {
            if (string.IsNullOrEmpty(value))
                return value;
            int firstOpen = value.IndexOf('<');
            if (firstOpen < 0)
                return value;

            var sb = new StringBuilder(value.Length);
            int pos = 0;
            int len = value.Length;
            while (pos < len)
            {
                int open = value.IndexOf('<', pos);
                if (open < 0)
                {
                    sb.Append(value, pos, len - pos);
                    break;
                }
                sb.Append(value, pos, open - pos);

                int scan = open + 1;
                while (scan < len && IsVarChar(value[scan]))
                    scan++;

                if (scan > open + 1 && scan < len && value[scan] == '>')
                {
                    string name = value.Substring(open + 1, scan - open - 1);
                    if (lookup.TryGetValue(name, out string replacement))
                        sb.Append(replacement);
                    else
                        sb.Append(value, open, scan - open + 1);
                    pos = scan + 1;
                }
                else
                {
                    sb.Append('<');
                    pos = open + 1;
                }
            }
            return sb.ToString();
        }

        private static bool IsVarChar(char ch)
        {
            return (uint)(ch - 'A') <= 25u
                || (uint)(ch - 'a') <= 25u
                || (uint)(ch - '0') <= 9u
                || ch == '_';
        }

        public static IndexedRecordGroup[] GroupIndexedRecords(IDictionary records, string prefix)
        {
            if (records == null || string.IsNullOrEmpty(prefix))
                return Array.Empty<IndexedRecordGroup>();

            var rows = new SortedDictionary<int, OrderedDictionary>();
            int prefixLen = prefix.Length;
            foreach (DictionaryEntry entry in records)
            {
                if (entry.Key is not string name || name.Length <= prefixLen || !name.StartsWith(prefix, StringComparison.Ordinal))
                    continue;
                int pos = prefixLen;
                int index = 0;
                while (pos < name.Length)
                {
                    char ch = name[pos];
                    if (ch < '0' || ch > '9') break;
                    index = (index * 10) + (ch - '0');
                    pos++;
                }
                if (pos == prefixLen)
                    continue;
                if (!rows.TryGetValue(index, out OrderedDictionary fields))
                {
                    fields = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                    rows[index] = fields;
                }
                string field = name.Substring(pos);
                fields[field] = ExtractRecordValue(entry.Value);
            }

            var result = new IndexedRecordGroup[rows.Count];
            int idx = 0;
            foreach (var kvp in rows)
                result[idx++] = new IndexedRecordGroup { Index = kvp.Key, Fields = kvp.Value };
            return result;
        }

        public static ProjectedFileOperation DecodeFileOperation(string value, IDictionary variables, int index, object rawFields)
        {
            return DecodeFileOperationCore(value ?? string.Empty, BuildVariableLookup(variables), index, rawFields);
        }

        private static ProjectedFileOperation DecodeFileOperationCore(
            string value,
            Dictionary<string, string> lookup,
            int index,
            object rawFields)
        {
            bool hasHeader = value.Length >= 3;
            string appCode = hasHeader ? value.Substring(0, 1) : null;
            string opCode = hasHeader ? value.Substring(1, 1) : null;
            string phaseCode = hasHeader ? value.Substring(2, 1) : null;

            string appName = appCode switch
            {
                "0" => "SetupAndUpdate",
                "1" => "SetupOnly",
                "2" => "UpdateOnly",
                _ => null
            };
            string opName = opCode switch
            {
                "D" => "DeleteFile",
                "R" => "Rename",
                "C" => "CopyFile",
                "M" => "MakeDir",
                "-" => "DeleteWildCard",
                "+" => "CopyWildCard",
                "!" => "RemoveDirIfEmpty",
                "F" => "MoveFile",
                "X" => "CopyMultiWildCard",
                _ => null
            };
            string phaseName = phaseCode switch
            {
                "V" => "BeforeInstallation",
                "N" => "AfterInstallation",
                "R" => "Rollback",
                "U" => "BeforeUninstallation",
                "X" => "AfterUninstallation",
                _ => null
            };

            string source = null;
            string destination = null;
            string condition = null;
            if (hasHeader)
            {
                string[] parts = value.Substring(3).Split('|', 3, StringSplitOptions.None);
                if (parts.Length > 0) source = ResolveVariableCore(parts[0], lookup);
                if (parts.Length > 1) destination = ResolveVariableCore(parts[1], lookup);
                if (parts.Length > 2) condition = parts[2];
            }

            bool requiresDest = opCode is "R" or "C" or "F" or "+" or "X";
            bool valid = hasHeader
                && !string.IsNullOrWhiteSpace(source)
                && (!requiresDest || !string.IsNullOrWhiteSpace(destination));

            return new ProjectedFileOperation
            {
                Index = index,
                EncodedOperation = value,
                ApplicabilityCode = appCode,
                Applicability = appName,
                OperationCode = opCode,
                Operation = opName,
                PhaseCode = phaseCode,
                Phase = phaseName,
                Source = source,
                Destination = destination,
                Condition = condition,
                IsDecoded = hasHeader && appName != null && opName != null && phaseName != null,
                IsStructurallyValid = valid,
                RawFields = rawFields
            };
        }

        public static ProjectedSystemEffects ProjectSystemEffects(IDictionary records, IDictionary variables)
        {
            Dictionary<string, string> lookup = BuildVariableLookup(variables);

            var stplf = new SortedDictionary<int, OrderedDictionary>();
            var stplg = new SortedDictionary<int, OrderedDictionary>();
            var stpli = new SortedDictionary<int, OrderedDictionary>();
            var stplv = new SortedDictionary<int, OrderedDictionary>();
            var stplx = new SortedDictionary<int, OrderedDictionary>();
            var stpls = new SortedDictionary<int, OrderedDictionary>();
            var stplw = new SortedDictionary<int, OrderedDictionary>();
            var stpex = new SortedDictionary<int, OrderedDictionary>();
            var stplknxn = new SortedDictionary<int, OrderedDictionary>();

            if (records != null)
            {
                foreach (DictionaryEntry entry in records)
                {
                    if (entry.Key is not string name || name.Length < 6)
                        continue;
                    if (name[0] != 'S' || name[1] != 'T' || name[2] != 'P')
                        continue;

                    SortedDictionary<int, OrderedDictionary> bucket = null;
                    int prefixLen = 0;

                    if (name[3] == 'L')
                    {
                        char c4 = name[4];
                        if (c4 == 'K')
                        {
                            if (name.Length > 8 && name.StartsWith("STPLKNXN", StringComparison.Ordinal))
                            {
                                bucket = stplknxn;
                                prefixLen = 8;
                            }
                        }
                        else
                        {
                            bucket = c4 switch
                            {
                                'F' => stplf,
                                'G' => stplg,
                                'I' => stpli,
                                'V' => stplv,
                                'X' => stplx,
                                'S' => stpls,
                                'W' => stplw,
                                _ => null
                            };
                            prefixLen = 5;
                        }
                    }
                    else if (name[3] == 'E' && name[4] == 'X')
                    {
                        bucket = stpex;
                        prefixLen = 5;
                    }

                    if (bucket == null || name.Length <= prefixLen)
                        continue;

                    int pos = prefixLen;
                    int index = 0;
                    while (pos < name.Length)
                    {
                        char ch = name[pos];
                        if (ch < '0' || ch > '9') break;
                        index = (index * 10) + (ch - '0');
                        pos++;
                    }
                    if (pos == prefixLen)
                        continue;

                    if (!bucket.TryGetValue(index, out OrderedDictionary fields))
                    {
                        fields = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                        bucket[index] = fields;
                    }
                    fields[name.Substring(pos)] = ExtractRecordValue(entry.Value);
                }
            }

            var shortcuts = new ProjectedShortcut[stplf.Count];
            int k = 0;
            foreach (var kvp in stplf)
            {
                OrderedDictionary f = kvp.Value;
                shortcuts[k++] = new ProjectedShortcut
                {
                    Index = kvp.Key,
                    Name = GetFieldRaw(f, "E01E"),
                    Directory = ResolveVariableCore(GetFieldString(f, "E02E"), lookup),
                    Arguments = GetFieldRaw(f, "E03E"),
                    WorkingDirectory = ResolveVariableCore(GetFieldString(f, "E04E"), lookup),
                    Description = GetFieldRaw(f, "E05E"),
                    Target = ResolveVariableCore(GetFieldString(f, "E06E"), lookup),
                    Icon = ResolveVariableCore(GetFieldString(f, "E07E"), lookup),
                    HotKey = GetFieldRaw(f, "E08E"),
                    Condition = GetFieldRaw(f, "A06C"),
                    RawFields = f
                };
            }

            var iniOps = new ProjectedIniFileOperation[stplg.Count];
            k = 0;
            foreach (var kvp in stplg)
            {
                OrderedDictionary f = kvp.Value;
                iniOps[k++] = new ProjectedIniFileOperation
                {
                    Index = kvp.Key,
                    Path = ResolveVariableCore(GetFieldString(f, "F01F"), lookup),
                    Section = GetFieldRaw(f, "F02F"),
                    Key = GetFieldRaw(f, "F03F"),
                    Value = ResolveVariableCore(GetFieldString(f, "F04F"), lookup),
                    Flags = GetFieldRaw(f, "F05F"),
                    Condition = GetFieldRaw(f, "A06C"),
                    RawFields = f
                };
            }

            var execPayloads = new ProjectedExecutedPayload[stpli.Count];
            k = 0;
            foreach (var kvp in stpli)
            {
                OrderedDictionary f = kvp.Value;
                execPayloads[k++] = new ProjectedExecutedPayload
                {
                    Index = kvp.Key,
                    Path = ResolveVariableCore(GetFieldString(f, "G01G"), lookup),
                    Arguments = GetFieldRaw(f, "G02G"),
                    WorkingDirectory = ResolveVariableCore(GetFieldString(f, "G03G"), lookup),
                    DisplayName = GetFieldRaw(f, "G23G"),
                    SuccessCodes = GetFieldRaw(f, "G28G"),
                    DetectionProperty = GetFieldRaw(f, "G31G"),
                    Condition = GetFieldRaw(f, "AX5B"),
                    DetectionExpression = GetFieldRaw(f, "AX5C"),
                    RawFields = f
                };
            }

            var launchConds = new ProjectedLaunchCondition[stplv.Count];
            k = 0;
            foreach (var kvp in stplv)
            {
                OrderedDictionary f = kvp.Value;
                object abortRaw = GetFieldRaw(f, "H06H");
                bool? abort = abortRaw != null ? Convert.ToInt32(abortRaw) != 0 : null;
                launchConds[k++] = new ProjectedLaunchCondition
                {
                    Index = kvp.Key,
                    Condition = GetFieldRaw(f, "A06C"),
                    Message = GetFieldRaw(f, "H05H"),
                    AbortOnFailure = abort,
                    RawFields = f
                };
            }

            var permissions = new ProjectedPermission[stplx.Count];
            k = 0;
            foreach (var kvp in stplx)
            {
                OrderedDictionary f = kvp.Value;
                permissions[k++] = new ProjectedPermission
                {
                    Index = kvp.Key,
                    Path = ResolveVariableCore(GetFieldString(f, "B24A"), lookup),
                    Principal = GetFieldRaw(f, "B24B"),
                    Domain = GetFieldRaw(f, "B24C"),
                    AccessMask = GetFieldRaw(f, "B24D"),
                    Flags = GetFieldRaw(f, "B24E"),
                    RawFields = f
                };
            }

            var dirAttrs = new ProjectedDirectoryAttributeOperation[stpls.Count];
            k = 0;
            foreach (var kvp in stpls)
            {
                OrderedDictionary f = kvp.Value;
                object maskRaw = GetFieldRaw(f, "B09B");
                uint? mask = maskRaw != null ? Convert.ToUInt32(maskRaw) : null;
                dirAttrs[k++] = new ProjectedDirectoryAttributeOperation
                {
                    Index = kvp.Key,
                    Path = ResolveVariableCore(GetFieldString(f, "B01B"), lookup),
                    AttributeMask = mask,
                    Attributes = mask.HasValue ? ((FileAttributes)mask.Value).ToString() : null,
                    RawFields = f
                };
            }

            var compProps = new ProjectedCompiledProperty[stplw.Count];
            k = 0;
            foreach (var kvp in stplw)
            {
                OrderedDictionary f = kvp.Value;
                compProps[k++] = new ProjectedCompiledProperty
                {
                    Index = kvp.Key,
                    Name = GetFieldRaw(f, "I01H"),
                    Value = ResolveVariableCore(GetFieldString(f, "I02H"), lookup),
                    TypeCode = GetFieldRaw(f, "I03H"),
                    Condition = GetFieldRaw(f, "A06C"),
                    RawFields = f
                };
            }

            var extMods = new ProjectedExtensionModule[stpex.Count];
            k = 0;
            foreach (var kvp in stpex)
            {
                OrderedDictionary f = kvp.Value;
                extMods[k++] = new ProjectedExtensionModule
                {
                    Index = kvp.Key,
                    Identifier = GetFieldRaw(f, "EXA0"),
                    LibraryArchiveKey = GetFieldRaw(f, "EXA1"),
                    DataArchiveKey = GetFieldRaw(f, "EXA2"),
                    DisplayText = GetFieldRaw(f, "EXA3"),
                    RawFields = f
                };
            }

            var fileOps = new ProjectedFileOperation[stplknxn.Count];
            k = 0;
            foreach (var kvp in stplknxn)
            {
                OrderedDictionary f = kvp.Value;
                fileOps[k++] = DecodeFileOperationCore(GetFieldString(f, string.Empty), lookup, kvp.Key, f);
            }

            return new ProjectedSystemEffects
            {
                Shortcuts = shortcuts,
                IniFileOperations = iniOps,
                ExecutedPayloads = execPayloads,
                LaunchConditions = launchConds,
                Permissions = permissions,
                DirectoryAttributeOperations = dirAttrs,
                CompiledProperties = compProps,
                ExtensionModules = extMods,
                FileOperations = fileOps
            };
        }

        public static ProjectedPayloadItem[] ProjectPayloadCatalog(
            ParsedFileRow[] files,
            IDictionary variables,
            string defaultInstallLocation,
            Dictionary<string, long> physicalLengths)
        {
            if (files == null || files.Length == 0)
                return Array.Empty<ProjectedPayloadItem>();

            Dictionary<string, string> lookup = BuildVariableLookup(variables);
            bool hasDefault = !string.IsNullOrWhiteSpace(defaultInstallLocation);
            var list = new List<ProjectedPayloadItem>(files.Length);

            for (int i = 0; i < files.Length; i++)
            {
                ParsedFileRow file = files[i];
                if (!string.Equals(file.Class, "Installed", StringComparison.Ordinal))
                    continue;

                string targetDir = ResolveVariableCore(file.Destination ?? string.Empty, lookup);
                string combined = targetDir.TrimEnd('\\') + "\\" + file.FileName;
                string path;
                if (hasDefault && combined.StartsWith(defaultInstallLocation, StringComparison.OrdinalIgnoreCase))
                {
                    path = combined.Substring(defaultInstallLocation.Length).TrimStart('\\');
                }
                else
                {
                    string sanitized = ReplaceInvalidDestChars(combined).TrimStart('\\');
                    path = Path.Combine("_destinations", sanitized);
                }

                long physLen = 0;
                bool hasPhysical = physicalLengths != null && physicalLengths.TryGetValue(file.ArchiveKey, out physLen);
                long declaredLength = file.UnpackedSize;
                long? physicalLength = hasPhysical ? physLen : null;
                long length = hasPhysical ? physLen : declaredLength;
                bool? sizeMatches = hasPhysical && declaredLength > 0 ? (declaredLength == physLen) : null;

                list.Add(new ProjectedPayloadItem
                {
                    Path = path,
                    FileName = file.FileName,
                    ArchiveKey = file.ArchiveKey,
                    Destination = file.Destination,
                    Condition = file.Condition,
                    Length = length,
                    DeclaredLength = declaredLength,
                    PhysicalLength = physicalLength,
                    SizeMatchesPhysical = sizeMatches
                });
            }

            return list.ToArray();
        }

        public static ProjectedRegistryWrite[] ProjectRegistryWrites(
            ParsedRegistryRow[] rows,
            IDictionary variables,
            string registryView,
            bool isClassicRoute)
        {
            if (rows == null || rows.Length == 0)
                return Array.Empty<ProjectedRegistryWrite>();

            Dictionary<string, string> lookup = BuildVariableLookup(variables);
            var writes = new List<ProjectedRegistryWrite>(rows.Length);

            for (int i = 0; i < rows.Length; i++)
            {
                ParsedRegistryRow row = rows[i];
                if (row.Create == false)
                    continue;

                string resolvedPath = ResolveVariableCore(row.Path, lookup);
                if (string.IsNullOrWhiteSpace(resolvedPath))
                    continue;

                if (!TrySplitRegistryRoot(resolvedPath, out string root, out string remainder))
                    continue;

                int sep = remainder.LastIndexOf('\\');
                if (sep < 0)
                    continue;

                string key = remainder.Substring(0, sep);
                string name = remainder.Substring(sep + 1);
                if (string.Equals(name, "(Standard)", StringComparison.Ordinal))
                    name = string.Empty;

                int typeCode = row.TypeCode ?? 1;
                string regType = typeCode switch
                {
                    2 => "REG_DWORD",
                    3 => "REG_BINARY",
                    _ => "REG_SZ"
                };

                object val;
                if (typeCode == 3)
                {
                    val = (row.Fields != null && row.Fields.Contains("05") && row.Fields["05"] is byte[] bin)
                        ? bin
                        : Array.Empty<byte>();
                }
                else if (typeCode == 2)
                {
                    string rawText = row.Value?.ToString() ?? string.Empty;
                    val = uint.TryParse(rawText, out uint parsed) ? (object)parsed : row.Value;
                }
                else
                {
                    if (row.Value is string sVal)
                    {
                        string resolvedVal = ResolveVariableCore(sVal, lookup);
                        if (isClassicRoute
                            && sVal.EndsWith("<INSTALLDIR>\"", StringComparison.OrdinalIgnoreCase)
                            && resolvedVal.EndsWith("\"", StringComparison.Ordinal))
                        {
                            resolvedVal = resolvedVal.Insert(resolvedVal.Length - 1, "\\");
                        }
                        val = resolvedVal;
                    }
                    else
                    {
                        val = row.Value;
                    }
                }

                writes.Add(new ProjectedRegistryWrite
                {
                    Hive = root,
                    Root = root,
                    View = registryView,
                    Key = key,
                    Name = name,
                    Value = val,
                    Type = regType,
                    Create = row.Create,
                    RemoveOnUninstall = row.RemoveOnUninstall,
                    OnlyIfNotExists = row.OnlyIfNotExists,
                    IgnoreErrors = row.IgnoreErrors,
                    NoTrailingSlash = row.NoTrailingSlash,
                    ConditionValue = row.ConditionValue,
                    Source = "AKInstaller compiled registry row " + row.Index
                });
            }

            return writes.ToArray();
        }

        public static ClassicCatalogCandidate[] FindClassicCatalogCandidates(
            byte[] catalogBytes,
            long catalogSearchOffset,
            long payloadOffset,
            int maxEntries)
        {
            if (catalogBytes == null || catalogBytes.Length < 4)
                return Array.Empty<ClassicCatalogCandidate>();

            var candidates = new List<ClassicCatalogCandidate>(1);
            int totalLen = catalogBytes.Length;

            for (int candIdx = 0; candIdx <= totalLen - 4; candIdx++)
            {
                uint countU32 = BinaryPrimitives.ReadUInt32LittleEndian(catalogBytes.AsSpan(candIdx, 4));
                long remaining = totalLen - candIdx;
                if (countU32 == 0 || countU32 > (uint)maxEntries
                    || remaining < 4L + (9L * countU32)
                    || remaining > 4L + (11L * countU32))
                {
                    continue;
                }

                int count = (int)countU32;
                int cursor = candIdx + 4;
                long compressedTotal = 0;
                bool ok = true;
                var descriptors = new ClassicCatalogDescriptor[count];

                for (int i = 0; i < count; i++)
                {
                    if (cursor >= totalLen) { ok = false; break; }
                    int kind = catalogBytes[cursor++];
                    int idLen = kind == 4 ? 4 : (kind == 6 ? 6 : 0);
                    if (idLen == 0 || cursor + idLen + 4 > totalLen) { ok = false; break; }
                    byte[] id = new byte[idLen];
                    Buffer.BlockCopy(catalogBytes, cursor, id, 0, idLen);
                    cursor += idLen;
                    uint compSize = BinaryPrimitives.ReadUInt32LittleEndian(catalogBytes.AsSpan(cursor, 4));
                    cursor += 4;
                    if (compSize < 18u) { ok = false; break; }
                    compressedTotal += compSize;
                    descriptors[i] = new ClassicCatalogDescriptor
                    {
                        Kind = kind,
                        Identifier = id,
                        CompressedSize = compSize
                    };
                }

                if (ok && cursor == totalLen && payloadOffset + compressedTotal == catalogSearchOffset + candIdx)
                {
                    candidates.Add(new ClassicCatalogCandidate
                    {
                        Offset = catalogSearchOffset + candIdx,
                        Descriptors = descriptors
                    });
                }
            }

            return candidates.ToArray();
        }

        private static bool TrySplitRegistryRoot(string path, out string root, out string remainder)
        {
            int slash = path.IndexOf('\\');
            if (slash > 0 && slash < path.Length - 1)
            {
                string prefix = path.Substring(0, slash);
                if (string.Equals(prefix, "HKEY_CLASSES_ROOT", StringComparison.OrdinalIgnoreCase) || prefix == "1")
                {
                    root = "HKCR";
                    remainder = path.Substring(slash + 1);
                    return true;
                }
                if (string.Equals(prefix, "HKEY_CURRENT_USER", StringComparison.OrdinalIgnoreCase) || prefix == "2")
                {
                    root = "HKCU";
                    remainder = path.Substring(slash + 1);
                    return true;
                }
                if (string.Equals(prefix, "HKEY_LOCAL_MACHINE", StringComparison.OrdinalIgnoreCase) || prefix == "3")
                {
                    root = "HKLM";
                    remainder = path.Substring(slash + 1);
                    return true;
                }
                if (string.Equals(prefix, "HKEY_USERS", StringComparison.OrdinalIgnoreCase) || prefix == "4")
                {
                    root = "HKU";
                    remainder = path.Substring(slash + 1);
                    return true;
                }
            }
            root = null;
            remainder = null;
            return false;
        }

        private static string ReplaceInvalidDestChars(string input)
        {
            if (input.IndexOfAny(InvalidDestChars) < 0)
                return input;
            char[] chars = input.ToCharArray();
            for (int i = 0; i < chars.Length; i++)
            {
                switch (chars[i])
                {
                    case ':':
                    case '<':
                    case '>':
                    case '"':
                    case '|':
                    case '?':
                    case '*':
                        chars[i] = '_';
                        break;
                }
            }
            return new string(chars);
        }

        private static object ExtractRecordValue(object recordObj)
        {
            if (recordObj is ParsedTableRecord rec)
                return rec.Value;
            return null;
        }

        private static object GetFieldRaw(OrderedDictionary fields, string key)
        {
            return fields.Contains(key) ? fields[key] : null;
        }

        private static string GetFieldString(OrderedDictionary fields, string key)
        {
            return fields.Contains(key) ? (fields[key]?.ToString() ?? string.Empty) : string.Empty;
        }
    }
}
