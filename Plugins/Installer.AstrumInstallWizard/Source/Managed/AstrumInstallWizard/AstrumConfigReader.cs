// SPDX-License-Identifier: Apache-2.0
using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Text;
using System.Text.RegularExpressions;

namespace Dumplings.Installers.AstrumInstallWizard
{
    public sealed class AstrumConditionTerm
    {
        public string Left { get; set; } = string.Empty;
        public uint Operator { get; set; }
        public string OperatorName { get; set; }
        public string Right { get; set; } = string.Empty;
    }

    public sealed class AstrumCondition
    {
        public uint Kind { get; set; }
        public uint OperatingSystemMask { get; set; }
        public AstrumConditionTerm[] Terms { get; set; } = Array.Empty<AstrumConditionTerm>();
    }

    public sealed class AstrumRawRegistryWrite
    {
        public string Root { get; set; } = string.Empty;
        public string Key { get; set; } = string.Empty;
        public string Name { get; set; } = string.Empty;
        public string Value { get; set; } = string.Empty;
        public uint TypeCode { get; set; }
        public uint UninstallType { get; set; }
        public AstrumCondition Condition { get; set; }
        public string Source { get; set; } = string.Empty;
        public uint? KeyUninstallType { get; set; }
    }

    public sealed class AstrumShortcutRecord
    {
        public string Target { get; set; } = string.Empty;
        public string LinkName { get; set; } = string.Empty;
        public string Arguments { get; set; } = string.Empty;
        public string WorkingDirectory { get; set; } = string.Empty;
        public string Icon { get; set; } = string.Empty;
        public AstrumCondition Condition { get; set; }
        public uint? ObservedOperationTail { get; set; }
    }

    public sealed class AstrumIniOperationRecord
    {
        public string Path { get; set; } = string.Empty;
        public string Section { get; set; } = string.Empty;
        public string Value { get; set; } = string.Empty;
        public AstrumCondition Condition { get; set; }
        public uint? ObservedOperationTail { get; set; }
    }

    public sealed class AstrumTextOperationRecord
    {
        public uint Operation { get; set; }
        public string OperationName { get; set; }
        public string Path { get; set; } = string.Empty;
        public string Search { get; set; } = string.Empty;
        public string Value { get; set; } = string.Empty;
        public AstrumCondition Condition { get; set; }
        public uint? ObservedOperationTail { get; set; }
    }

    public sealed class AstrumFileOperationRecord
    {
        public uint ActionCode { get; set; }
        public string ActionName { get; set; }
        public string Source { get; set; } = string.Empty;
        public string Destination { get; set; } = string.Empty;
        public uint Timing { get; set; }
        public string TimingName { get; set; }
        public AstrumCondition Condition { get; set; }
        public uint? ObservedOperationTail { get; set; }
    }

    public sealed class AstrumVariableRecord
    {
        public string Name { get; set; } = string.Empty;
        public uint TypeCode { get; set; }
        public string TypeName { get; set; }
        public uint SourceCode { get; set; }
        public string SourceName { get; set; }
        public string DefaultValue { get; set; } = string.Empty;
        public string Location1 { get; set; } = string.Empty;
        public string Location2 { get; set; } = string.Empty;
        public string Location3 { get; set; } = string.Empty;
        public uint Flags { get; set; }
        public bool StoreDriveOnly { get; set; }
        public bool SetTrueIfExists { get; set; }
        public bool UserVisible { get; set; }
    }

    public sealed class AstrumInteractiveOperationRecord
    {
        public uint ActionCode { get; set; }
        public string ActionName { get; set; }
        public string File { get; set; } = string.Empty;
        public string Arguments { get; set; } = string.Empty;
        public string WorkingDirectory { get; set; } = string.Empty;
        public uint Timing { get; set; }
        public string TimingName { get; set; }
        public uint ExecuteCount { get; set; }
        public uint? Flags { get; set; }
        public string CustomMessage { get; set; }
        public AstrumCondition Condition { get; set; }
        public uint? ObservedOperationTail { get; set; }
    }

    public sealed class AstrumPostInteractiveRecord
    {
        public uint ObservedUInt32A { get; set; }
        public uint ObservedUInt32B { get; set; }
        public string ObservedStringA { get; set; } = string.Empty;
        public string ObservedStringB { get; set; } = string.Empty;
        public string ObservedStringC { get; set; } = string.Empty;
        public string ObservedStringD { get; set; } = string.Empty;
        public AstrumCondition Condition { get; set; }
        public uint? ObservedOperationTail { get; set; }
    }

    public sealed class AstrumAssignedField
    {
        public string Name { get; set; } = string.Empty;
        public int Offset { get; set; }
        public int Size { get; set; }
    }

    public sealed class AstrumUnassignedRange
    {
        public int Offset { get; set; }
        public int Length { get; set; }
        public int NonZeroByteCount { get; set; }
    }

    public sealed class AstrumOptionBlockEvidence
    {
        public int Offset { get; set; }
        public int Size { get; set; }
        public int AssignedByteCount { get; set; }
        public AstrumAssignedField[] AssignedFields { get; set; } = Array.Empty<AstrumAssignedField>();
        public AstrumUnassignedRange[] UnassignedRanges { get; set; } = Array.Empty<AstrumUnassignedRange>();
    }

    public sealed class AstrumRequirements
    {
        public uint? MinimumCpuSpeedMHz { get; set; }
        public uint? CpuManufacturerCode { get; set; }
        public uint? CpuVendorMask { get; set; }
        public uint? CpuFeatureFlags { get; set; }
        public uint? MinimumMemoryMiB { get; set; }
        public uint? WindowsPlatformMask { get; set; }
        public string MinimumWindows9xVersion { get; set; }
        public uint? MinimumWindows9xBuild { get; set; }
        public uint? MinimumWindowsNtMajor { get; set; }
        public uint? MinimumWindowsNtMinor { get; set; }
        public string MinimumWindowsNtVersion { get; set; }
        public uint? MinimumNtServicePack { get; set; }
        public ushort? MinimumDirectXMajor { get; set; }
        public ushort? MinimumDirectXMinor { get; set; }
        public uint? MinimumResolutionWidth { get; set; }
        public uint? MinimumResolutionHeight { get; set; }
        public uint? MinimumResolutionBitsPerPixel { get; set; }
        public uint? MinimumDotNetFrameworkCode { get; set; }
        public string MinimumDotNetFramework { get; set; }
        public string MinimumJavaVersion { get; set; }
        public bool? RequiresWavePlayback { get; set; }
        public bool? RequiresMidiPlayback { get; set; }
        public bool? RequiresJoystick { get; set; }
    }

    public sealed class AstrumOptionFieldSpec
    {
        public string Name { get; set; } = string.Empty;
        public string Group { get; set; } = string.Empty;
        public string Origin { get; set; } = string.Empty;
        public int Offset { get; set; }
        public int Distance { get; set; }
        public string Type { get; set; } = string.Empty;
        public string Endian { get; set; } = "BigEndian";
    }

    public sealed class AstrumProfileSpec
    {
        public string Id { get; set; } = string.Empty;
        public string Generation { get; set; } = string.Empty;
        public string ObservedVersionRange { get; set; } = string.Empty;
        public string IdentityRoute { get; set; } = string.Empty;
        public string OptionRoute { get; set; } = string.Empty;
        public string SilentRoute { get; set; } = string.Empty;
        public bool UserInformationBlocksSilent { get; set; } = true;
        public string UserInformationEvidence { get; set; } = string.Empty;
        public AstrumOptionFieldSpec[] OptionFields { get; set; } = Array.Empty<AstrumOptionFieldSpec>();
    }

    public sealed class AstrumFormatSpec
    {
        public string Id { get; set; } = string.Empty;
        public string Generation { get; set; } = string.Empty;
        public bool HasRecordConditions { get; set; }
        public string RegistryChildRoute { get; set; } = string.Empty;
        public string OperationTailRoute { get; set; } = string.Empty;
        public string InteractiveOperationRoute { get; set; } = string.Empty;
        public int InteractiveActionCount { get; set; }
        public bool HasPostInteractiveTable { get; set; }
        public string ConfigurationProfileRoute { get; set; } = string.Empty;
        public string DefaultConfigurationProfile { get; set; } = string.Empty;
        public string RuntimeWordProfile { get; set; } = string.Empty;
        public uint RuntimeWordMaximum { get; set; }
    }

    public sealed class AstrumSemanticsSpec
    {
        public string[] TextActions { get; set; } = Array.Empty<string>();
        public string[] FileActions { get; set; } = Array.Empty<string>();
        public string[] InteractiveActions { get; set; } = Array.Empty<string>();
        public string[] Timings { get; set; } = Array.Empty<string>();
        public string[] ConditionOperators { get; set; } = Array.Empty<string>();
        public string[] VariableTypes { get; set; } = Array.Empty<string>();
        public Dictionary<uint, string> VariableSources { get; set; } = new Dictionary<uint, string>();
        public uint FlagStoreDriveOnly { get; set; }
        public uint FlagSetTrueIfExists { get; set; }
        public uint FlagUserVisible { get; set; }
        public int MaximumConfigurationDepth { get; set; } = 64;
        public int MaximumConfigurationRecords { get; set; } = 65536;
        public int MaximumStringBytes { get; set; } = 32768;
    }

    public sealed class AstrumConfiguration
    {
        public uint? RuntimeFormat { get; set; }
        public string FormatId { get; set; } = string.Empty;
        public string ConfigurationProfile { get; set; } = string.Empty;
        public string ConfigurationProfileObservedVersionRange { get; set; } = string.Empty;
        public string ConfigurationProfileRoute { get; set; } = string.Empty;
        public string OptionRoute { get; set; } = string.Empty;
        public string SilentRoute { get; set; } = string.Empty;
        public bool UserInformationBlocksSilent { get; set; }
        public string UserInformationEvidence { get; set; } = string.Empty;
        public string ApplicationName { get; set; } = string.Empty;
        public string InternalApplicationName { get; set; } = string.Empty;
        public string CompanyName { get; set; } = string.Empty;
        public string InternalCompanyName { get; set; } = string.Empty;
        public string InstallPath { get; set; } = string.Empty;
        public uint InstallPathFlags { get; set; }
        public uint InstallRegistryRoot { get; set; }
        public string InstallRegistryPath { get; set; } = string.Empty;
        public string InstallRegistryValue { get; set; } = string.Empty;
        public string ShortcutPath { get; set; } = string.Empty;
        public string[] InterfaceStrings { get; set; } = Array.Empty<string>();
        public uint UninstallRegistryRoot { get; set; }
        public string PreviousVersionRegistryPath { get; set; } = string.Empty;
        public string PreviousVersionRegistryValue { get; set; } = string.Empty;
        public string PreviousVersionMinimum { get; set; } = string.Empty;
        public string ApplicationVersion { get; set; } = string.Empty;
        public string FileVersion { get; set; } = string.Empty;
        public string InstallIcon { get; set; }
        public string LanguageDialogTitle { get; set; } = string.Empty;
        public string LanguageDialogText { get; set; } = string.Empty;
        public uint? DefaultLanguage { get; set; }
        public string UninstallerName { get; set; } = string.Empty;
        public string UninstallerCommand { get; set; } = string.Empty;
        public AstrumRawRegistryWrite[] RegistryWrites { get; set; } = Array.Empty<AstrumRawRegistryWrite>();
        public AstrumShortcutRecord[] Shortcuts { get; set; } = Array.Empty<AstrumShortcutRecord>();
        public AstrumIniOperationRecord[] IniOperations { get; set; } = Array.Empty<AstrumIniOperationRecord>();
        public AstrumTextOperationRecord[] TextOperations { get; set; } = Array.Empty<AstrumTextOperationRecord>();
        public AstrumFileOperationRecord[] FileOperations { get; set; } = Array.Empty<AstrumFileOperationRecord>();
        public AstrumVariableRecord[] Variables { get; set; } = Array.Empty<AstrumVariableRecord>();
        public AstrumInteractiveOperationRecord[] InteractiveOperations { get; set; } = Array.Empty<AstrumInteractiveOperationRecord>();
        public AstrumPostInteractiveRecord[] PostInteractiveRecords { get; set; } = Array.Empty<AstrumPostInteractiveRecord>();
        public AstrumRequirements Requirements { get; set; }
        public uint? UserInformationFlags { get; set; }
        public bool? SilentInstallationDefault { get; set; }
        public bool? NoUninstallation { get; set; }
        public bool? X64ComplianceMode { get; set; }
        public bool? RequireAdmin { get; set; }
        public bool DirectLicenseApproval { get; set; }
        public bool ProhibitSilentInstallation { get; set; }
        public int OptionOffset { get; set; }
        public int OptionBlockSize { get; set; }
        public AstrumOptionBlockEvidence OptionBlockEvidence { get; set; }
        public byte[] DecodedBytes { get; set; } = Array.Empty<byte>();
    }

    public sealed class AstrumNormalizedRegistryWrite
    {
        public string Hive { get; set; } = string.Empty;
        public string Root { get; set; } = string.Empty;
        public string View { get; set; } = string.Empty;
        public string Key { get; set; } = string.Empty;
        public string Name { get; set; } = string.Empty;
        public string Value { get; set; } = string.Empty;
        public string Type { get; set; } = string.Empty;
        public AstrumCondition Condition { get; set; }
        public bool IsConditional { get; set; }
        public uint UninstallType { get; set; }
        public string Source { get; set; } = string.Empty;
    }

    public sealed class AstrumArpEntry
    {
        public string ProductCode { get; set; } = string.Empty;
        public string Root { get; set; } = string.Empty;
        public string Hive { get; set; } = string.Empty;
        public string View { get; set; } = string.Empty;
        public string Scope { get; set; }
        public string DisplayName { get; set; }
        public string DisplayVersion { get; set; }
        public string Publisher { get; set; }
        public string InstallLocation { get; set; }
        public string UninstallString { get; set; }
        public string QuietUninstallString { get; set; }
        public string DisplayIcon { get; set; }
        public string URLInfoAbout { get; set; }
        public string HelpLink { get; set; }
        public string Comments { get; set; }
        public int SystemComponent { get; set; }
        public bool IsVisible { get; set; }
        public Dictionary<string, string> Values { get; set; } = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
    }

    public static class AstrumConfigReader
    {
        private static readonly Encoding Ansi1252 = Encoding.GetEncoding(1252);
        private static readonly string[] RegistryRoots = { "HKCR", "HKCU", "HKLM", "HKU" };
        private static readonly Regex ExeCommandRegex = new Regex(
            @"^(?<Executable>.*?\.exe)(?<Arguments>\s+.*)?$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private struct Cursor
        {
            public readonly byte[] Bytes;
            public int Position;
            public int Records;
            public readonly AstrumFormatSpec Format;
            public readonly AstrumSemanticsSpec Semantics;

            public Cursor(byte[] bytes, AstrumFormatSpec format, AstrumSemanticsSpec semantics)
            {
                Bytes = bytes;
                Position = 0;
                Records = 0;
                Format = format;
                Semantics = semantics;
            }

            public uint ReadUInt32BigEndian()
            {
                if (Position > Bytes.Length - 4)
                    throw new InvalidOperationException($"The Astrum UInt32 at offset {Position} is truncated.");
                uint val = BinaryPrimitives.ReadUInt32BigEndian(Bytes.AsSpan(Position, 4));
                Position += 4;
                return val;
            }

            public uint ReadCount(string tableName)
            {
                uint count = ReadUInt32BigEndian();
                if (count > (uint)Semantics.MaximumConfigurationRecords)
                    throw new InvalidOperationException($"The Astrum {tableName} table exceeds its record-count limit.");
                return count;
            }

            public string ReadString()
            {
                int start = Position;
                int limit = Math.Min(Bytes.Length, start + Semantics.MaximumStringBytes + 1);
                int idx = start;
                while (idx < limit && Bytes[idx] != 0)
                    idx++;
                if (idx >= limit)
                    throw new InvalidOperationException($"The Astrum string at decoded offset {start} is unterminated or oversized.");
                string value = idx == start ? string.Empty : Ansi1252.GetString(Bytes, start, idx - start);
                Position = idx + 1;
                return value;
            }

            public AstrumCondition ReadCondition()
            {
                if (!Format.HasRecordConditions)
                    return null;
                uint kind = ReadUInt32BigEndian();
                if (kind == 0)
                    return null;
                uint count = ReadCount("condition-term");
                var terms = count == 0 ? Array.Empty<AstrumConditionTerm>() : new AstrumConditionTerm[count];
                for (int i = 0; i < (int)count; i++)
                {
                    string left = ReadString();
                    uint op = ReadUInt32BigEndian();
                    string right = ReadString();
                    terms[i] = new AstrumConditionTerm
                    {
                        Left = left,
                        Operator = op,
                        OperatorName = ResolveSemanticName(op, Semantics.ConditionOperators, Semantics.ConditionOperators.Length),
                        Right = right
                    };
                }
                return new AstrumCondition
                {
                    Kind = kind,
                    OperatingSystemMask = kind,
                    Terms = terms
                };
            }

            public void ReadOperationTail(out AstrumCondition condition, out uint? observedTail)
            {
                if (string.Equals(Format.OperationTailRoute, "ObservedUInt32", StringComparison.Ordinal))
                {
                    condition = null;
                    observedTail = ReadUInt32BigEndian();
                }
                else if (string.Equals(Format.OperationTailRoute, "Condition", StringComparison.Ordinal))
                {
                    condition = ReadCondition();
                    observedTail = null;
                }
                else
                {
                    throw new InvalidOperationException($"Astrum format '{Format.Id}' uses an unsupported operation-tail route '{Format.OperationTailRoute}'.");
                }
            }
        }

        private static string ResolveSemanticName(uint code, string[] names, int maxCount)
        {
            if (names == null || code >= (uint)maxCount || code >= (uint)names.Length)
                return null;
            return names[(int)code];
        }

        private static uint ReadUInt32(byte[] bytes, int offset, bool littleEndian)
        {
            if (offset < 0 || offset > bytes.Length - 4)
                throw new InvalidOperationException($"The Astrum UInt32 at offset {offset} is truncated.");
            return littleEndian
                ? BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset, 4))
                : BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(offset, 4));
        }

        private static void ReadRegistryTree(ref Cursor cursor, string root, string key, int depth, List<AstrumRawRegistryWrite> writes)
        {
            if (depth > cursor.Semantics.MaximumConfigurationDepth)
                throw new InvalidOperationException("The Astrum registry tree exceeds the recursion limit.");

            uint valueCount = cursor.ReadCount("registry-value");
            for (uint i = 0; i < valueCount; i++)
            {
                cursor.Records++;
                if (cursor.Records > cursor.Semantics.MaximumConfigurationRecords)
                    throw new InvalidOperationException("The Astrum configuration exceeds the record-count limit.");

                string name = cursor.ReadString();
                string value = cursor.ReadString();
                uint typeCode = cursor.ReadUInt32BigEndian();
                uint uninstallType = cursor.ReadUInt32BigEndian();
                AstrumCondition cond = cursor.ReadCondition();
                writes.Add(new AstrumRawRegistryWrite
                {
                    Root = root,
                    Key = key,
                    Name = name,
                    Value = value,
                    TypeCode = typeCode,
                    UninstallType = uninstallType,
                    Condition = cond,
                    Source = "Astrum compiled registry tree",
                    KeyUninstallType = null
                });
            }

            uint childCount = cursor.ReadCount("registry-child");
            bool isNameOnly = string.Equals(cursor.Format.RegistryChildRoute, "NameOnly", StringComparison.Ordinal);
            bool isUninstallAndCond = !isNameOnly && string.Equals(cursor.Format.RegistryChildRoute, "UninstallAndCondition", StringComparison.Ordinal);
            if (!isNameOnly && !isUninstallAndCond && childCount > 0)
                throw new InvalidOperationException($"Astrum format '{cursor.Format.Id}' uses an unsupported registry-child route '{cursor.Format.RegistryChildRoute}'.");

            for (uint i = 0; i < childCount; i++)
            {
                string childName = cursor.ReadString();
                uint? childUninstallType = null;
                AstrumCondition childCondition = null;
                if (isUninstallAndCond)
                {
                    childUninstallType = cursor.ReadUInt32BigEndian();
                    childCondition = cursor.ReadCondition();
                }
                string childKey = string.IsNullOrEmpty(key) ? childName : key + "\\" + childName;
                int before = writes.Count;
                ReadRegistryTree(ref cursor, root, childKey, depth + 1, writes);
                for (int wi = before; wi < writes.Count; wi++)
                {
                    var w = writes[wi];
                    if (w.Condition == null && childCondition != null)
                        w.Condition = childCondition;
                    w.KeyUninstallType = childUninstallType;
                }
            }
        }

        public static AstrumConfiguration ReadConfiguration(
            byte[] bytes,
            AstrumFormatSpec format,
            Dictionary<string, AstrumProfileSpec> profiles,
            AstrumSemanticsSpec semantics)
        {
            var cursor = new Cursor(bytes, format, semantics);

            var registryWrites = new List<AstrumRawRegistryWrite>(64);
            for (int r = 0; r < RegistryRoots.Length; r++)
                ReadRegistryTree(ref cursor, RegistryRoots[r], string.Empty, 0, registryWrites);

            uint count = cursor.ReadCount("shortcut");
            var shortcuts = count == 0 ? Array.Empty<AstrumShortcutRecord>() : new AstrumShortcutRecord[count];
            for (int i = 0; i < (int)count; i++)
            {
                string target = cursor.ReadString();
                string linkName = cursor.ReadString();
                string args = cursor.ReadString();
                string workDir = cursor.ReadString();
                string icon = cursor.ReadString();
                cursor.ReadOperationTail(out var cond, out var tail);
                shortcuts[i] = new AstrumShortcutRecord
                {
                    Target = target,
                    LinkName = linkName,
                    Arguments = args,
                    WorkingDirectory = workDir,
                    Icon = icon,
                    Condition = cond,
                    ObservedOperationTail = tail
                };
            }

            count = cursor.ReadCount("INI-operation");
            var iniOps = count == 0 ? Array.Empty<AstrumIniOperationRecord>() : new AstrumIniOperationRecord[count];
            for (int i = 0; i < (int)count; i++)
            {
                string path = cursor.ReadString();
                string section = cursor.ReadString();
                string val = cursor.ReadString();
                cursor.ReadOperationTail(out var cond, out var tail);
                iniOps[i] = new AstrumIniOperationRecord
                {
                    Path = path,
                    Section = section,
                    Value = val,
                    Condition = cond,
                    ObservedOperationTail = tail
                };
            }

            count = cursor.ReadCount("text-operation");
            var textOps = count == 0 ? Array.Empty<AstrumTextOperationRecord>() : new AstrumTextOperationRecord[count];
            for (int i = 0; i < (int)count; i++)
            {
                uint opCode = cursor.ReadUInt32BigEndian();
                string path = cursor.ReadString();
                string search = cursor.ReadString();
                string val = cursor.ReadString();
                cursor.ReadOperationTail(out var cond, out var tail);
                textOps[i] = new AstrumTextOperationRecord
                {
                    Operation = opCode,
                    OperationName = ResolveSemanticName(opCode, semantics.TextActions, semantics.TextActions.Length),
                    Path = path,
                    Search = search,
                    Value = val,
                    Condition = cond,
                    ObservedOperationTail = tail
                };
            }

            count = cursor.ReadCount("advanced-file-operation");
            var fileOps = count == 0 ? Array.Empty<AstrumFileOperationRecord>() : new AstrumFileOperationRecord[count];
            for (int i = 0; i < (int)count; i++)
            {
                uint actionCode = cursor.ReadUInt32BigEndian();
                string src = cursor.ReadString();
                string dst = cursor.ReadString();
                uint timing = cursor.ReadUInt32BigEndian();
                cursor.ReadOperationTail(out var cond, out var tail);
                fileOps[i] = new AstrumFileOperationRecord
                {
                    ActionCode = actionCode,
                    ActionName = ResolveSemanticName(actionCode, semantics.FileActions, semantics.FileActions.Length),
                    Source = src,
                    Destination = dst,
                    Timing = timing,
                    TimingName = ResolveSemanticName(timing, semantics.Timings, semantics.Timings.Length),
                    Condition = cond,
                    ObservedOperationTail = tail
                };
            }

            count = cursor.ReadCount("variable");
            var variables = count == 0 ? Array.Empty<AstrumVariableRecord>() : new AstrumVariableRecord[count];
            for (int i = 0; i < (int)count; i++)
            {
                string name = cursor.ReadString();
                uint typeCode = cursor.ReadUInt32BigEndian();
                uint sourceCode = cursor.ReadUInt32BigEndian();
                string defVal = cursor.ReadString();
                string loc1 = cursor.ReadString();
                string loc2 = cursor.ReadString();
                string loc3 = cursor.ReadString();
                uint flags = cursor.ReadUInt32BigEndian();
                string sourceName = null;
                if (semantics.VariableSources != null)
                    semantics.VariableSources.TryGetValue(sourceCode, out sourceName);
                variables[i] = new AstrumVariableRecord
                {
                    Name = name,
                    TypeCode = typeCode,
                    TypeName = ResolveSemanticName(typeCode, semantics.VariableTypes, semantics.VariableTypes.Length),
                    SourceCode = sourceCode,
                    SourceName = sourceName,
                    DefaultValue = defVal,
                    Location1 = loc1,
                    Location2 = loc2,
                    Location3 = loc3,
                    Flags = flags,
                    StoreDriveOnly = (flags & semantics.FlagStoreDriveOnly) != 0,
                    SetTrueIfExists = (flags & semantics.FlagSetTrueIfExists) != 0,
                    UserVisible = (flags & semantics.FlagUserVisible) != 0
                };
            }

            count = cursor.ReadCount("advanced-interactive-operation");
            var interactiveOps = count == 0 ? Array.Empty<AstrumInteractiveOperationRecord>() : new AstrumInteractiveOperationRecord[count];
            bool isLegacyInteractive = string.Equals(format.InteractiveOperationRoute, "LegacyWithoutTail", StringComparison.Ordinal);
            bool isCurrentInteractive = !isLegacyInteractive && string.Equals(format.InteractiveOperationRoute, "CurrentWithCondition", StringComparison.Ordinal);
            for (int i = 0; i < (int)count; i++)
            {
                uint actionCode = cursor.ReadUInt32BigEndian();
                string file = cursor.ReadString();
                string args = cursor.ReadString();
                string workDir = cursor.ReadString();
                uint timing = cursor.ReadUInt32BigEndian();
                uint execCount = cursor.ReadUInt32BigEndian();
                uint? opFlags = null;
                string customMsg = null;
                AstrumCondition cond = null;
                uint? tail = null;
                if (isCurrentInteractive)
                {
                    opFlags = cursor.ReadUInt32BigEndian();
                    customMsg = cursor.ReadString();
                    cursor.ReadOperationTail(out cond, out tail);
                }
                else if (!isLegacyInteractive)
                {
                    throw new InvalidOperationException($"Astrum format '{format.Id}' uses an unsupported interactive-operation route '{format.InteractiveOperationRoute}'.");
                }
                interactiveOps[i] = new AstrumInteractiveOperationRecord
                {
                    ActionCode = actionCode,
                    ActionName = ResolveSemanticName(actionCode, semantics.InteractiveActions, format.InteractiveActionCount),
                    File = file,
                    Arguments = args,
                    WorkingDirectory = workDir,
                    Timing = timing,
                    TimingName = ResolveSemanticName(timing, semantics.Timings, semantics.Timings.Length),
                    ExecuteCount = execCount,
                    Flags = opFlags,
                    CustomMessage = customMsg,
                    Condition = cond,
                    ObservedOperationTail = tail
                };
            }

            AstrumPostInteractiveRecord[] postInteractive;
            if (format.HasPostInteractiveTable)
            {
                count = cursor.ReadCount("post-interactive");
                postInteractive = count == 0 ? Array.Empty<AstrumPostInteractiveRecord>() : new AstrumPostInteractiveRecord[count];
                for (int i = 0; i < (int)count; i++)
                {
                    uint uA = cursor.ReadUInt32BigEndian();
                    uint uB = cursor.ReadUInt32BigEndian();
                    string sA = cursor.ReadString();
                    string sB = cursor.ReadString();
                    string sC = cursor.ReadString();
                    string sD = cursor.ReadString();
                    cursor.ReadOperationTail(out var cond, out var tail);
                    postInteractive[i] = new AstrumPostInteractiveRecord
                    {
                        ObservedUInt32A = uA,
                        ObservedUInt32B = uB,
                        ObservedStringA = sA,
                        ObservedStringB = sB,
                        ObservedStringC = sC,
                        ObservedStringD = sD,
                        Condition = cond,
                        ObservedOperationTail = tail
                    };
                }
            }
            else
            {
                postInteractive = Array.Empty<AstrumPostInteractiveRecord>();
            }

            string profileId;
            if (string.Equals(format.ConfigurationProfileRoute, "Fixed", StringComparison.Ordinal))
            {
                profileId = format.DefaultConfigurationProfile;
            }
            else if (string.Equals(format.ConfigurationProfileRoute, "LeadingRuntimeWord", StringComparison.Ordinal))
            {
                uint candidate = ReadUInt32(bytes, cursor.Position, false);
                profileId = candidate <= format.RuntimeWordMaximum ? format.RuntimeWordProfile : format.DefaultConfigurationProfile;
            }
            else
            {
                throw new InvalidOperationException($"Astrum format '{format.Id}' uses an unsupported configuration-profile route '{format.ConfigurationProfileRoute}'.");
            }

            AstrumProfileSpec profile = null;
            if (profiles == null || !profiles.TryGetValue(profileId, out profile) || !string.Equals(profile.Generation, format.Generation, StringComparison.Ordinal))
                throw new InvalidOperationException($"Astrum format '{format.Id}' does not resolve a compatible configuration profile.");

            uint? runtimeFormat;
            string appName, appName2, companyName, companyName2;
            bool isModernIdentity = string.Equals(profile.IdentityRoute, "Modern", StringComparison.Ordinal);
            if (isModernIdentity)
            {
                runtimeFormat = cursor.ReadUInt32BigEndian();
                appName = cursor.ReadString();
                appName2 = cursor.ReadString();
                companyName = cursor.ReadString();
                companyName2 = cursor.ReadString();
            }
            else if (string.Equals(profile.IdentityRoute, "Legacy", StringComparison.Ordinal))
            {
                runtimeFormat = null;
                appName = cursor.ReadString();
                appName2 = appName;
                companyName = cursor.ReadString();
                companyName2 = companyName;
            }
            else
            {
                throw new InvalidOperationException($"Astrum configuration profile '{profile.Id}' uses an unsupported identity route '{profile.IdentityRoute}'.");
            }

            string installPath = cursor.ReadString();
            uint installPathFlags = cursor.ReadUInt32BigEndian();
            uint installRegRoot = cursor.ReadUInt32BigEndian();
            string installRegPath = cursor.ReadString();
            string installRegValue = cursor.ReadString();
            string shortcutPath = cursor.ReadString();
            var interfaceStrings = new string[6];
            for (int i = 0; i < 6; i++)
                interfaceStrings[i] = cursor.ReadString();
            uint uninstallRegRoot = cursor.ReadUInt32BigEndian();
            var fixedStrings = new string[8];
            for (int i = 0; i < 8; i++)
                fixedStrings[i] = cursor.ReadString();

            uint? defaultLanguage;
            string uninstallerName, uninstallerCommand, installIcon, langDlgTitle, langDlgText;
            if (isModernIdentity)
            {
                defaultLanguage = cursor.ReadUInt32BigEndian();
                uninstallerName = cursor.ReadString();
                uninstallerCommand = cursor.ReadString();
                installIcon = fixedStrings[5];
                langDlgTitle = fixedStrings[6];
                langDlgText = fixedStrings[7];
            }
            else
            {
                defaultLanguage = null;
                uninstallerName = fixedStrings[7];
                uninstallerCommand = cursor.ReadString();
                installIcon = null;
                langDlgTitle = fixedStrings[5];
                langDlgText = fixedStrings[6];
            }

            int optionOffset = cursor.Position;
            var requirements = new AstrumRequirements();
            uint? userInfoFlags = null;
            bool? silentDefault = null;
            bool? noUninstallation = null;
            bool? x64Compliance = null;
            bool? requireAdmin = null;
            bool directLicenseApproval = false;
            bool prohibitSilentInstallation = false;

            if (!string.Equals(profile.OptionRoute, "Opaque", StringComparison.Ordinal) &&
                !string.Equals(profile.OptionRoute, "SparseModern2", StringComparison.Ordinal))
            {
                throw new InvalidOperationException($"Astrum configuration profile '{profile.Id}' uses an unsupported option route '{profile.OptionRoute}'.");
            }

            int optionBlockSize = bytes.Length - optionOffset;
            var assignedBytes = new bool[optionBlockSize];
            var assignedFields = new List<AstrumAssignedField>(profile.OptionFields.Length);
            int? afterJavaVersionOffset = null;

            for (int fi = 0; fi < profile.OptionFields.Length; fi++)
            {
                var field = profile.OptionFields[fi];
                int fixedSize;
                switch (field.Type)
                {
                    case "UInt32":
                    case "BooleanUInt32":
                        fixedSize = 4;
                        break;
                    case "UInt16":
                        fixedSize = 2;
                        break;
                    case "BooleanByte":
                        fixedSize = 1;
                        break;
                    case "NullTerminatedString":
                        fixedSize = 0;
                        break;
                    default:
                        throw new InvalidOperationException($"Astrum option '{field.Name}' uses an unsupported type '{field.Type}'.");
                }

                int relOffset;
                switch (field.Origin)
                {
                    case "Option":
                        relOffset = field.Offset;
                        break;
                    case "AfterJavaVersion":
                        if (!afterJavaVersionOffset.HasValue)
                            throw new InvalidOperationException($"Astrum option '{field.Name}' depends on a Java-version boundary that has not been decoded.");
                        relOffset = afterJavaVersionOffset.Value + field.Offset;
                        break;
                    case "End":
                        relOffset = bytes.Length - field.Distance - optionOffset;
                        break;
                    default:
                        throw new InvalidOperationException($"Astrum option '{field.Name}' uses an unsupported origin '{field.Origin}'.");
                }

                int fieldSize = fixedSize;
                uint? u32Val = null;
                ushort? u16Val = null;
                bool? boolVal = null;
                string strVal = null;

                if (string.Equals(field.Type, "NullTerminatedString", StringComparison.Ordinal))
                {
                    int strOffset = optionOffset + relOffset;
                    if (relOffset < 0 || strOffset >= bytes.Length)
                        throw new InvalidOperationException($"Astrum option '{field.Name}' is outside the decoded option block.");
                    int strLimit = Math.Min(bytes.Length, strOffset + semantics.MaximumStringBytes + 1);
                    int strEnd = strOffset;
                    while (strEnd < strLimit && bytes[strEnd] != 0)
                        strEnd++;
                    if (strEnd >= strLimit)
                        throw new InvalidOperationException($"Astrum option '{field.Name}' is unterminated or oversized.");
                    fieldSize = strEnd - strOffset + 1;
                    strVal = strEnd == strOffset ? string.Empty : Ansi1252.GetString(bytes, strOffset, fieldSize - 1);
                    if (string.Equals(field.Name, "MinimumJavaVersion", StringComparison.Ordinal))
                        afterJavaVersionOffset = relOffset + fieldSize;
                }
                else if (relOffset >= 0 && fixedSize <= optionBlockSize - relOffset)
                {
                    int absOffset = optionOffset + relOffset;
                    bool isLittle = string.Equals(field.Endian, "LittleEndian", StringComparison.Ordinal);
                    switch (field.Type)
                    {
                        case "UInt32":
                            u32Val = ReadUInt32(bytes, absOffset, isLittle);
                            break;
                        case "UInt16":
                            if (isLittle)
                                throw new InvalidOperationException($"Astrum option '{field.Name}' declares an unsupported UInt16 byte order.");
                            u16Val = BinaryPrimitives.ReadUInt16BigEndian(bytes.AsSpan(absOffset, 2));
                            break;
                        case "BooleanUInt32":
                            boolVal = ReadUInt32(bytes, absOffset, isLittle) == 1;
                            break;
                        case "BooleanByte":
                            boolVal = bytes[absOffset] == 1;
                            break;
                    }
                }

                if (relOffset >= 0 && fieldSize <= optionBlockSize - relOffset)
                {
                    for (int bi = relOffset; bi < relOffset + fieldSize; bi++)
                        assignedBytes[bi] = true;
                    assignedFields.Add(new AstrumAssignedField { Name = field.Name, Offset = relOffset, Size = fieldSize });
                }

                if (string.Equals(field.Group, "Requirements", StringComparison.Ordinal))
                {
                    switch (field.Name)
                    {
                        case "MinimumCpuSpeedMHz": requirements.MinimumCpuSpeedMHz = u32Val; break;
                        case "CpuManufacturerCode": requirements.CpuManufacturerCode = u32Val; break;
                        case "CpuVendorMask": requirements.CpuVendorMask = u32Val; break;
                        case "CpuFeatureFlags": requirements.CpuFeatureFlags = u32Val; break;
                        case "MinimumMemoryMiB": requirements.MinimumMemoryMiB = u32Val; break;
                        case "WindowsPlatformMask": requirements.WindowsPlatformMask = u32Val; break;
                        case "MinimumWindows9xBuild": requirements.MinimumWindows9xBuild = u32Val; break;
                        case "MinimumWindowsNtMajor": requirements.MinimumWindowsNtMajor = u32Val; break;
                        case "MinimumWindowsNtMinor": requirements.MinimumWindowsNtMinor = u32Val; break;
                        case "MinimumNtServicePack": requirements.MinimumNtServicePack = u32Val; break;
                        case "MinimumDirectXMajor": requirements.MinimumDirectXMajor = u16Val; break;
                        case "MinimumDirectXMinor": requirements.MinimumDirectXMinor = u16Val; break;
                        case "MinimumResolutionWidth": requirements.MinimumResolutionWidth = u32Val; break;
                        case "MinimumResolutionHeight": requirements.MinimumResolutionHeight = u32Val; break;
                        case "MinimumResolutionBitsPerPixel": requirements.MinimumResolutionBitsPerPixel = u32Val; break;
                        case "MinimumDotNetFrameworkCode": requirements.MinimumDotNetFrameworkCode = u32Val; break;
                        case "MinimumJavaVersion": requirements.MinimumJavaVersion = strVal; break;
                        case "RequiresWavePlayback": requirements.RequiresWavePlayback = boolVal; break;
                        case "RequiresMidiPlayback": requirements.RequiresMidiPlayback = boolVal; break;
                        case "RequiresJoystick": requirements.RequiresJoystick = boolVal; break;
                        default:
                            throw new InvalidOperationException($"Astrum option '{field.Name}' is not a supported requirement field.");
                    }
                }
                else if (string.Equals(field.Group, "Configuration", StringComparison.Ordinal))
                {
                    switch (field.Name)
                    {
                        case "UserInformationFlags": userInfoFlags = u32Val; break;
                        case "SilentInstallationDefault": silentDefault = boolVal; break;
                        case "NoUninstallation": noUninstallation = boolVal; break;
                        case "X64ComplianceMode": x64Compliance = boolVal; break;
                        case "RequireAdmin": requireAdmin = boolVal; break;
                        case "DirectLicenseApproval": directLicenseApproval = boolVal ?? false; break;
                        case "ProhibitSilentInstallation": prohibitSilentInstallation = boolVal ?? false; break;
                        default:
                            throw new InvalidOperationException($"Astrum option '{field.Name}' is not a supported configuration field.");
                    }
                }
                else
                {
                    throw new InvalidOperationException($"Astrum option '{field.Name}' uses an unsupported output group '{field.Group}'.");
                }
            }

            uint winMask = requirements.WindowsPlatformMask ?? 0u;
            switch (winMask & 0x0Bu)
            {
                case 0x08u: requirements.MinimumWindows9xVersion = "Windows ME"; break;
                case 0x02u: requirements.MinimumWindows9xVersion = "Windows 98"; break;
                case 0x01u: requirements.MinimumWindows9xVersion = "Windows 95"; break;
                default: requirements.MinimumWindows9xVersion = null; break;
            }
            if ((winMask & 0x04u) != 0)
            {
                uint ntMaj = requirements.MinimumWindowsNtMajor ?? 0u;
                uint ntMin = requirements.MinimumWindowsNtMinor ?? 0u;
                if (ntMaj == 4 && ntMin == 0) requirements.MinimumWindowsNtVersion = "Windows NT 4.0";
                else if (ntMaj == 5 && ntMin == 0) requirements.MinimumWindowsNtVersion = "Windows 2000";
                else if (ntMaj == 5 && ntMin == 1) requirements.MinimumWindowsNtVersion = "Windows XP";
                else if (ntMaj == 5 && ntMin == 2) requirements.MinimumWindowsNtVersion = "Windows Server 2003";
                else if (ntMaj == 6 && ntMin == 0) requirements.MinimumWindowsNtVersion = "Windows Vista / Server 2008";
                else if (ntMaj == 6 && ntMin == 1) requirements.MinimumWindowsNtVersion = "Windows 7 / Server 2008 R2";
            }
            switch (requirements.MinimumDotNetFrameworkCode ?? 0u)
            {
                case 1u: requirements.MinimumDotNetFramework = "1.0"; break;
                case 2u: requirements.MinimumDotNetFramework = "1.1"; break;
                case 3u: requirements.MinimumDotNetFramework = "2.0"; break;
                case 4u: requirements.MinimumDotNetFramework = "3.0"; break;
                case 5u: requirements.MinimumDotNetFramework = "3.5"; break;
                case 6u: requirements.MinimumDotNetFramework = "3.5 SP1"; break;
                case 7u: requirements.MinimumDotNetFramework = "4.0 Client"; break;
                case 8u: requirements.MinimumDotNetFramework = "4.0 Full"; break;
                default: requirements.MinimumDotNetFramework = null; break;
            }
            if (string.IsNullOrWhiteSpace(requirements.MinimumJavaVersion))
                requirements.MinimumJavaVersion = null;

            var unassignedRanges = new List<AstrumUnassignedRange>();
            int assignedByteCount = 0;
            for (int idx = 0; idx < optionBlockSize;)
            {
                if (assignedBytes[idx])
                {
                    assignedByteCount++;
                    idx++;
                    continue;
                }
                int start = idx;
                int nonZero = 0;
                while (idx < optionBlockSize && !assignedBytes[idx])
                {
                    if (bytes[optionOffset + idx] != 0)
                        nonZero++;
                    idx++;
                }
                unassignedRanges.Add(new AstrumUnassignedRange
                {
                    Offset = start,
                    Length = idx - start,
                    NonZeroByteCount = nonZero
                });
            }

            var optionEvidence = new AstrumOptionBlockEvidence
            {
                Offset = optionOffset,
                Size = optionBlockSize,
                AssignedByteCount = assignedByteCount,
                AssignedFields = assignedFields.ToArray(),
                UnassignedRanges = unassignedRanges.ToArray()
            };

            return new AstrumConfiguration
            {
                RuntimeFormat = runtimeFormat,
                FormatId = format.Id,
                ConfigurationProfile = profile.Id,
                ConfigurationProfileObservedVersionRange = profile.ObservedVersionRange,
                ConfigurationProfileRoute = format.ConfigurationProfileRoute,
                OptionRoute = profile.OptionRoute,
                SilentRoute = profile.SilentRoute,
                UserInformationBlocksSilent = profile.UserInformationBlocksSilent,
                UserInformationEvidence = profile.UserInformationEvidence,
                ApplicationName = appName,
                InternalApplicationName = appName2,
                CompanyName = companyName,
                InternalCompanyName = companyName2,
                InstallPath = installPath,
                InstallPathFlags = installPathFlags,
                InstallRegistryRoot = installRegRoot,
                InstallRegistryPath = installRegPath,
                InstallRegistryValue = installRegValue,
                ShortcutPath = shortcutPath,
                InterfaceStrings = interfaceStrings,
                UninstallRegistryRoot = uninstallRegRoot,
                PreviousVersionRegistryPath = fixedStrings[0],
                PreviousVersionRegistryValue = fixedStrings[1],
                PreviousVersionMinimum = fixedStrings[2],
                ApplicationVersion = fixedStrings[3],
                FileVersion = fixedStrings[4],
                InstallIcon = installIcon,
                LanguageDialogTitle = langDlgTitle,
                LanguageDialogText = langDlgText,
                DefaultLanguage = defaultLanguage,
                UninstallerName = uninstallerName,
                UninstallerCommand = uninstallerCommand,
                RegistryWrites = registryWrites.ToArray(),
                Shortcuts = shortcuts,
                IniOperations = iniOps,
                TextOperations = textOps,
                FileOperations = fileOps,
                Variables = variables,
                InteractiveOperations = interactiveOps,
                PostInteractiveRecords = postInteractive,
                Requirements = requirements,
                UserInformationFlags = userInfoFlags,
                SilentInstallationDefault = silentDefault,
                NoUninstallation = noUninstallation,
                X64ComplianceMode = x64Compliance,
                RequireAdmin = requireAdmin,
                DirectLicenseApproval = directLicenseApproval,
                ProhibitSilentInstallation = prohibitSilentInstallation,
                OptionOffset = optionOffset,
                OptionBlockSize = optionBlockSize,
                OptionBlockEvidence = optionEvidence,
                DecodedBytes = bytes
            };
        }

        private static string SanitizeFileNameChars(string value)
        {
            if (string.IsNullOrEmpty(value))
                return string.Empty;
            char[] buf = null;
            for (int i = 0; i < value.Length; i++)
            {
                char c = value[i];
                if (c == '<' || c == '>' || c == ':' || c == '"' || c == '/' || c == '\\' || c == '|' || c == '?' || c == '*')
                {
                    if (buf == null)
                        buf = value.ToCharArray();
                    buf[i] = '_';
                }
            }
            return buf == null ? value : new string(buf);
        }

        private static bool IsLiteralCustomVariable(AstrumVariableRecord v, HashSet<string> reserved)
        {
            string name = v.Name;
            if (string.IsNullOrEmpty(name) || name.Length < 3 || name[0] != '<' || name[name.Length - 1] != '>')
                return false;
            for (int i = 1; i < name.Length - 1; i++)
            {
                if (name[i] == '<' || name[i] == '>')
                    return false;
            }
            if (reserved.Contains(name))
                return false;
            if (string.IsNullOrEmpty(v.DefaultValue))
                return false;
            if (!string.IsNullOrEmpty(v.Location2) || !string.IsNullOrEmpty(v.Location3))
                return false;
            if (v.SourceCode == uint.MaxValue && string.IsNullOrEmpty(v.Location1))
                return true;
            if (v.SourceCode == 0u && long.TryParse(v.Location1, out long loc1Val) && loc1Val == -2147483648L)
                return true;
            return false;
        }

        public static Dictionary<string, string> BuildVariableMap(
            string appName,
            string appVersion,
            string companyName,
            string uninstallerName,
            AstrumVariableRecord[] variables,
            string installLocation,
            string registryView)
        {
            string safeAppName = SanitizeFileNameChars(appName ?? string.Empty);
            bool is32 = string.Equals(registryView, "32-bit", StringComparison.OrdinalIgnoreCase);
            string programFiles = is32 ? "%ProgramFiles(x86)%" : "%ProgramFiles%";
            string commonFiles = is32 ? "%CommonProgramFiles(x86)%" : "%CommonProgramFiles%";

            var map = new Dictionary<string, string>(32, StringComparer.OrdinalIgnoreCase)
            {
                ["<AppName>"] = appName ?? string.Empty,
                ["<AppVersion>"] = appVersion ?? string.Empty,
                ["<CompanyName>"] = companyName ?? string.Empty,
                ["<AppNameInFileNameFormat>"] = safeAppName,
                ["<__AppName__>"] = safeAppName,
                ["<Organization>"] = companyName ?? string.Empty,
                ["<InstallDir>"] = installLocation ?? string.Empty,
                ["<ProgramFiles>"] = programFiles,
                ["<CommonFiles>"] = commonFiles,
                ["<WindowsDir>"] = "%WINDIR%",
                ["<SystemDir>"] = "%WINDIR%\\System32",
                ["<TempDir>"] = "%TEMP%",
                ["<FontDir>"] = "%WINDIR%\\Fonts",
                ["<StartMenu>"] = "%APPDATA%\\Microsoft\\Windows\\Start Menu",
                ["<StartMenuNt>"] = "%ProgramData%\\Microsoft\\Windows\\Start Menu",
                ["<ProgramsDir>"] = "%APPDATA%\\Microsoft\\Windows\\Start Menu\\Programs",
                ["<ProgramsDirNt>"] = "%ProgramData%\\Microsoft\\Windows\\Start Menu\\Programs",
                ["<StartUp>"] = "%APPDATA%\\Microsoft\\Windows\\Start Menu\\Programs\\Startup",
                ["<StartUpNt>"] = "%ProgramData%\\Microsoft\\Windows\\Start Menu\\Programs\\Startup",
                ["<Desktop>"] = "%USERPROFILE%\\Desktop",
                ["<DesktopNt>"] = "%PUBLIC%\\Desktop",
                ["<MyDocuments>"] = "%USERPROFILE%\\Documents",
                ["<RoamingAppData>"] = "%APPDATA%",
                ["<LocalAppData>"] = "%LOCALAPPDATA%",
                ["<CommonAppData>"] = "%ProgramData%",
                ["<SystemDrive>"] = "%SystemDrive%",
                ["<UninstallerName>"] = uninstallerName ?? string.Empty
            };

            if (variables != null && variables.Length > 0)
            {
                var reserved = new HashSet<string>(map.Keys, StringComparer.OrdinalIgnoreCase);
                for (int i = 0; i < variables.Length; i++)
                {
                    var v = variables[i];
                    if (v != null && IsLiteralCustomVariable(v, reserved))
                    {
                        map[v.Name] = v.DefaultValue;
                        reserved.Add(v.Name);
                    }
                }
            }

            return map;
        }

        public static string ResolveVariablesWithMap(string value, Dictionary<string, string> map, int maximumDepth)
        {
            if (value == null)
                return null;
            if (value.Length < 3 || value.IndexOf('<') < 0)
                return value;

            string result = value;
            StringBuilder sb = null;
            for (int depth = 0; depth < maximumDepth; depth++)
            {
                int firstOpen = result.IndexOf('<');
                if (firstOpen < 0)
                    break;

                bool changed = false;
                if (sb == null)
                    sb = new StringBuilder(result.Length + 32);
                else
                    sb.Clear();

                int pos = 0;
                int len = result.Length;
                while (pos < len)
                {
                    int open = result.IndexOf('<', pos);
                    if (open < 0)
                    {
                        sb.Append(result, pos, len - pos);
                        break;
                    }
                    if (open > pos)
                        sb.Append(result, pos, open - pos);

                    // Find the nearest '>' without another '<' in between.
                    int scan = open + 1;
                    int close = -1;
                    while (scan < len)
                    {
                        char ch = result[scan];
                        if (ch == '>')
                        {
                            close = scan;
                            break;
                        }
                        if (ch == '<')
                            break;
                        scan++;
                    }

                    if (close > open + 1)
                    {
                        string token = result.Substring(open, close - open + 1);
                        if (map.TryGetValue(token, out string replacement) && !string.IsNullOrEmpty(replacement))
                        {
                            sb.Append(replacement);
                            changed = true;
                            pos = close + 1;
                            continue;
                        }
                        sb.Append(result, open, close - open + 1);
                        pos = close + 1;
                    }
                    else
                    {
                        sb.Append(result, open, scan - open);
                        pos = scan;
                    }
                }

                if (!changed)
                    break;
                result = sb.ToString();
            }

            return result;
        }

        public static AstrumNormalizedRegistryWrite[] ConvertToRegistryWrites(
            AstrumConfiguration configuration,
            string installLocation,
            string registryView)
        {
            var rawWrites = configuration.RegistryWrites;
            if (rawWrites == null || rawWrites.Length == 0)
                return Array.Empty<AstrumNormalizedRegistryWrite>();

            var map = BuildVariableMap(
                configuration.ApplicationName,
                configuration.ApplicationVersion,
                configuration.CompanyName,
                configuration.UninstallerName,
                configuration.Variables,
                installLocation,
                registryView);

            var output = new AstrumNormalizedRegistryWrite[rawWrites.Length];
            for (int i = 0; i < rawWrites.Length; i++)
            {
                var w = rawWrites[i];
                string hive;
                switch (w.Root)
                {
                    case "HKCR": hive = "HKEY_CLASSES_ROOT"; break;
                    case "HKCU": hive = "HKEY_CURRENT_USER"; break;
                    case "HKLM": hive = "HKEY_LOCAL_MACHINE"; break;
                    case "HKU": hive = "HKEY_USERS"; break;
                    default: hive = null; break;
                }

                string regType;
                switch (w.TypeCode)
                {
                    case 0u: regType = "REG_BINARY"; break;
                    case 1u: regType = "REG_DWORD"; break;
                    case 2u: regType = "REG_SZ"; break;
                    case 3u: regType = "REG_MULTI_SZ"; break;
                    case 4u: regType = "REG_EXPAND_SZ"; break;
                    default: regType = $"Observed({w.TypeCode})"; break;
                }

                output[i] = new AstrumNormalizedRegistryWrite
                {
                    Hive = hive,
                    Root = w.Root,
                    View = registryView,
                    Key = ResolveVariablesWithMap(w.Key, map, 16),
                    Name = w.Name,
                    Value = ResolveVariablesWithMap(w.Value ?? string.Empty, map, 16),
                    Type = regType,
                    Condition = w.Condition,
                    IsConditional = w.Condition != null,
                    UninstallType = w.UninstallType,
                    Source = w.Source
                };
            }

            return output;
        }

        private const string UninstallPrefix = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\";

        public static AstrumArpEntry[] GetArpEntries(AstrumNormalizedRegistryWrite[] registryWrites)
        {
            if (registryWrites == null || registryWrites.Length == 0)
                return Array.Empty<AstrumArpEntry>();

            var groupIndex = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            var groups = new List<(AstrumNormalizedRegistryWrite First, string ProductCode, Dictionary<string, string> Values)>();

            for (int i = 0; i < registryWrites.Length; i++)
            {
                var w = registryWrites[i];
                if (w == null || w.IsConditional || string.IsNullOrEmpty(w.Key))
                    continue;
                if (!w.Key.StartsWith(UninstallPrefix, StringComparison.OrdinalIgnoreCase))
                    continue;
                string code = w.Key.Substring(UninstallPrefix.Length);
                if (code.Length == 0 || code.IndexOf('\\') >= 0)
                    continue;

                string gk = w.Root + "\0" + w.Key;
                if (!groupIndex.TryGetValue(gk, out int idx))
                {
                    idx = groups.Count;
                    groupIndex[gk] = idx;
                    groups.Add((w, code, new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)));
                }
                groups[idx].Values[w.Name ?? string.Empty] = w.Value;
            }

            if (groups.Count == 0)
                return Array.Empty<AstrumArpEntry>();

            var result = new AstrumArpEntry[groups.Count];
            for (int i = 0; i < groups.Count; i++)
            {
                var (first, code, values) = groups[i];
                if (values.TryGetValue("UninstallString", out string uninstallCmd) && !string.IsNullOrWhiteSpace(uninstallCmd))
                {
                    if (!uninstallCmd.StartsWith("\"", StringComparison.Ordinal))
                    {
                        var m = ExeCommandRegex.Match(uninstallCmd);
                        if (m.Success)
                            values["UninstallString"] = "\"" + m.Groups["Executable"].Value + "\"" + m.Groups["Arguments"].Value;
                    }
                }

                int sysComp = 0;
                if (values.TryGetValue("SystemComponent", out string scStr) && !string.IsNullOrEmpty(scStr))
                    int.TryParse(scStr, out sysComp);

                string scope = string.Equals(first.Root, "HKLM", StringComparison.OrdinalIgnoreCase)
                    ? "machine"
                    : (string.Equals(first.Root, "HKCU", StringComparison.OrdinalIgnoreCase) ? "user" : null);

                values.TryGetValue("DisplayName", out string displayName);
                values.TryGetValue("DisplayVersion", out string displayVersion);
                values.TryGetValue("Publisher", out string publisher);
                values.TryGetValue("InstallLocation", out string installLoc);
                values.TryGetValue("UninstallString", out string uninstallStr);
                values.TryGetValue("QuietUninstallString", out string quietUninstallStr);
                values.TryGetValue("DisplayIcon", out string displayIcon);
                values.TryGetValue("URLInfoAbout", out string urlInfoAbout);
                values.TryGetValue("HelpLink", out string helpLink);
                values.TryGetValue("Comments", out string comments);

                result[i] = new AstrumArpEntry
                {
                    ProductCode = code,
                    Root = first.Root,
                    Hive = first.Hive,
                    View = first.View,
                    Scope = scope,
                    DisplayName = displayName,
                    DisplayVersion = displayVersion,
                    Publisher = publisher,
                    InstallLocation = installLoc,
                    UninstallString = uninstallStr,
                    QuietUninstallString = quietUninstallStr,
                    DisplayIcon = displayIcon,
                    URLInfoAbout = urlInfoAbout,
                    HelpLink = helpLink,
                    Comments = comments,
                    SystemComponent = sysComp,
                    IsVisible = sysComp != 1 && !string.IsNullOrWhiteSpace(displayName),
                    Values = values
                };
            }

            return result;
        }
    }
}
