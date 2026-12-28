// SPDX-License-Identifier: GPL-3.0-or-later
using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Globalization;
using System.IO;
using System.Management.Automation;
using System.Text;
using System.Text.RegularExpressions;

namespace Dumplings.InstallerParsers.NSIS
{
    /// <summary>Compiled static bytecode simulator for NSIS code segments and pre-scans.</summary>
    public static class NsisVm
    {
        private const int OpcodeInvalid = 0;
        private const int OpcodeReturn = 1;
        private const int OpcodeJump = 2;
        private const int OpcodeAbort = 3;
        private const int OpcodeQuit = 4;
        private const int OpcodeCall = 5;
        private const int OpcodeCreateDir = 11;
        private const int OpcodeIfFileExists = 12;
        private const int OpcodeSetFlag = 13;
        private const int OpcodeIfFlag = 14;
        private const int OpcodeGetFlag = 15;
        private const int OpcodeRename = 16;
        private const int OpcodeGetFullPathName = 17;
        private const int OpcodeSearchPath = 18;
        private const int OpcodeGetTempFileName = 19;
        private const int OpcodeExtractFile = 20;
        private const int OpcodeDeleteFile = 21;
        private const int OpcodeMessageBox = 22;
        private const int OpcodeRemoveDirectory = 23;
        private const int OpcodeStrLen = 24;
        private const int OpcodeAssignVar = 25;
        private const int OpcodeStrCmp = 26;
        private const int OpcodeReadEnv = 27;
        private const int OpcodeIntCmp = 28;
        private const int OpcodeIntOp = 29;
        private const int OpcodeIntFmt = 30;
        private const int OpcodePushPop = 31;
        private const int OpcodeShellExec = 40;
        private const int OpcodeExecute = 41;
        private const int OpcodeGetFileTime = 42;
        private const int OpcodeGetDllVersion = 43;
        private const int OpcodeRegisterDll = 44;
        private const int OpcodeCreateShortcut = 45;
        private const int OpcodeCopyFiles = 46;
        private const int OpcodeWriteIni = 48;
        private const int OpcodeReadIni = 49;
        private const int OpcodeDeleteReg = 50;
        private const int OpcodeWriteReg = 51;
        private const int OpcodeReadReg = 52;
        private const int OpcodeEnumReg = 53;
        private const int OpcodeFileClose = 54;
        private const int OpcodeFileOpen = 55;
        private const int OpcodeFileWrite = 56;
        private const int OpcodeFileRead = 57;
        private const int OpcodeFileSeek = 58;
        private const int OpcodeFindClose = 59;
        private const int OpcodeFindNext = 60;
        private const int OpcodeFindFirst = 61;
        private const int OpcodeWriteUninstaller = 62;
        private const int OpcodeSectionSet = 63;
        private const int OpcodeInstallTypeSet = 64;
        private const int OpcodeGetOsInfo = 65;
        private const int OpcodeFileWriteUtf16 = 68;
        private const int OpcodeFileReadUtf16 = 69;
        private const int OpcodeExtractStubFile = 1000;
        private const int OpcodeVerifyExternalFile = 1001;

        private const int VarCmdLine = 20;
        private const int VarInstDir = 21;
        private const int VarOutDir = 22;
        private const int VarExeDir = 23;
        private const int VarLanguage = 24;
        private const int VarTemp = 25;
        private const int VarPluginsDir = 26;

        private const int ExecFlagShellVarContext = 1;
        private const int ExecFlagError = 2;
        private const int ExecFlagSilent = 8;
        private const int ExecFlagErrorLevel = 11;

        private const int SectionFlagSelected = 1;

        private const uint RegRootShctx = 0;
        private const uint RegRootHkcr = 2147483648u;
        private const uint RegRootHkcu = 2147483649u;
        private const uint RegRootHklm = 2147483650u;
        private const uint RegRootHku = 2147483651u;
        private const uint RegRootHkcc = 2147483653u;

        private const uint RegTypeString = 1;
        private const uint RegTypeExpandString = 2;
        private const uint RegTypeDword = 4;

        private const int PopOperation = 1;
        private const int GetOsInfoKnownFolder = 0;
        private const int GetOsInfoReadMemory = 1;
        private const int AbiOsInfoOffset = 56;
        private const int TargetWindowsMajor = 10;
        private const int TargetWindowsMinor = 0;
        private const int TargetWindowsBuild = 17763;
        private const int TargetWindowsProduct = 1;
        private const int TargetWindowsServicePack = 0;

        private const int ImageFileMachineI386 = 332;
        private const int ImageFileMachineAmd64 = 34404;
        private const int ImageFileMachineArm64 = 43620;

        private static readonly string[] ShellStrings =
        {
            "Desktop", "Internet", "Programs", "Controls", "Printers", "Documents",
            "Favorites", "Startup", "Recent", "SendTo", "BitBucket", "StartMenu",
            null, "Music", "Videos", null, "Desktop", "Drives", "Network", "NetHood",
            "Fonts", "Templates", "StartMenu", "Programs", "Startup", "Desktop",
            "%AppData%", "PrintHood", "%LocalAppData%", "ALTStartUp", "ALTStartUp",
            "Favorites", "InternetCache", "Cookies", "History", "%AppData%",
            "%SystemRoot%", "%SystemRoot%", "%ProgramFiles%", "Pictures",
            "%UserProfile%", @"%SystemRoot%\System32", "%ProgramFiles(x86)%",
            @"%ProgramFiles%\Common Files", @"%ProgramFiles(x86)%\Common Files",
            "Templates", "Documents", "AdminTools", "AdminTools", "Connections",
            null, null, null, "Music", "Pictures", "Videos", "Resources",
            "ResourcesLocalized", "CommonOEMLinks", "CDBurnArea", null, "ComputersNearMe"
        };

        private static readonly Regex UninstallKeyRegex = new Regex(
            @"^Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex EnvTokenRegex = new Regex(
            @"%(?<Name>[^%]+)%",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex RootedVirtualPathRegex = new Regex(
            @"^(?:[A-Za-z]:\\|\\\\|%[^%]+%\\|\$[A-Za-z_][A-Za-z0-9_]*\\)",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex DriveRootRegex = new Regex(@"^[A-Za-z]:\\", RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex EnvRootRegex = new Regex(@"^%[^%]+%\\", RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex VarRootRegex = new Regex(@"^\$[A-Za-z_][A-Za-z0-9_]*\\", RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex InstallLocMachineRegex = new Regex(@"^(?:\$PROGRAMFILES(?:32|64)?|%ProgramFiles(?:\(x86\))?%)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex InstallLocUserRegex = new Regex(@"^(?:\$(?:LOCALAPPDATA|APPDATA)|%(?:LocalAppData|AppData)%)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private static readonly Regex RegPluginPathRegex = new Regex(
            @"^(?<Root>HK(?:CR|CU|LM|U|PD|CC|DD)|HKEY_(?:CLASSES_ROOT|CURRENT_USER|LOCAL_MACHINE|USERS|PERFORMANCE_DATA|CURRENT_CONFIG|DYN_DATA))\\(?<Key>.*)$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex RegPluginTypeRegex = new Regex(
            @"^REG_(?:BINARY|DWORD|DWORD_BIG_ENDIAN|EXPAND_SZ|MULTI_SZ|NONE|SZ|LINK|RESOURCE_LIST|FULL_RESOURCE_DESCRIPTOR|RESOURCE_REQUIREMENTS_LIST|QWORD)$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private static readonly Regex SysKnownFolderRegex = new Regex(
            @"SHELL32::SHGetKnownFolderPath\(g\s+""?(?<FolderId>\{[0-9A-F-]{36}\})""?.*\*p\s+\.r(?<PathRegister>\d+)\)i\.r(?<ResultRegister>\d+)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysLstrcpynWRegex = new Regex(
            @"KERNEL32::lstrcpynW\(w\s+\.r(?<DestinationRegister>\d+)\s*,\s*p\s+r(?<SourceRegister>\d+)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysCoTaskMemFreeRegex = new Regex(
            @"OLE32::CoTaskMemFree\(",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysGetLogicalDrivesRegex = new Regex(
            @"kernel32::GetLogicalDriveStrings(?:W|A)?\([^)]*\)\s*i\([^,]+,\s*r(?<BufferRegister>\d+)\)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysResultRegRegex = new Regex(
            @"\)\s*i\.r(?<ResultRegister>\d+)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysLstrlenRegex = new Regex(
            @"kernel32::lstrlen(?:W|A)?\([^)]*\)\s*i\(i\s+r(?<InputRegister>\d+)\)\s*\.r(?<ResultRegister>\d+)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysGetDriveTypeRegex = new Regex(
            @"kernel32::GetDriveType(?:W|A)?\([^)]*\)\s*i\([^)]*\)\s*\.r(?<ResultRegister>\d+)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysGetCurrentProcessRegex = new Regex(
            @"kernel32::GetCurrentProcess\(\)p\.s",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysIsWow64Process2Regex = new Regex(
            @"kernel32::IsWow64Process2\((?<Arguments>[^)]*)\)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysIsWow64ProcessRegex = new Regex(
            @"kernel32::IsWow64Process\((?<Arguments>[^)]*)\)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysNativeMachineFallbackRegex = new Regex(
            @"^\*0x7FFE002E\(&i2\.s\)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysDotRRegex = new Regex(@"\.r(?<Register>\d+)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysParenArgsRegex = new Regex(@"\((?<Arguments>[^)]*)\)", RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysArgPsRegex = new Regex(@"^ps$", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysArgStarSRegex = new Regex(@"^\*[^,]*s$", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SysRetDotSRegex = new Regex(@"\)[a-z0-9&*]+\.s(?:\s|$)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex ProbeIsWow64Regex = new Regex(@"kernel32::IsWow64Process2?\(", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex ProbeGetCurrentProcessRegex = new Regex(@"kernel32::GetCurrentProcess\(\)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private sealed class StaticConfig
        {
            public NsisCommandTable Table;
            public byte[] StringsBlock;
            public bool Unicode;
            public int Width;
            public int StringsEnd;
            public int FirstControl;
            public bool LegacyOrder;
            public bool ContiguousNumber;
            public Encoding AnsiEncoding;
            public bool IsNsisBi;
            public string InstallerPath;
            public string InstallerLeaf;
            public int? ExePathVar;
            public int? ExeFileVar;
            public int? SavedOutDirVar;
            public int ClickVar;
            public int LanguageId;
            public int[] LanguageStringOffsets;
            public string TargetArchitecture;
            public string TargetScope;
            public int[] RegistryPluginScopeVariables;
            public Dictionary<string, string> Environment;
            public bool FileSystemComplete;
            public int WatchdogMultiplier;
            public int MaxBranchPaths;
            public int MaxBranchDepth;
            public int MaxVirtualFileBytes;
        }

        private sealed class VmSection
        {
            public int Index;
            public int NameOffset;
            public int InstallTypes;
            public int Flags;
            public int CodeOffset;
            public int CodeSize;
            public int SizeKb;

            public VmSection Clone() => new VmSection
            {
                Index = Index,
                NameOffset = NameOffset,
                InstallTypes = InstallTypes,
                Flags = Flags,
                CodeOffset = CodeOffset,
                CodeSize = CodeSize,
                SizeKb = SizeKb
            };
        }

        private sealed class VmVirtualFileRecord
        {
            public string Path;
            public bool Exists;
            public bool IsDirectory;
            public object Content;
            public string FileVersion;
            public string ProductVersion;
            public uint LastWriteTimeHigh;
            public uint LastWriteTimeLow;

            public VmVirtualFileRecord Clone() => new VmVirtualFileRecord
            {
                Path = Path,
                Exists = Exists,
                IsDirectory = IsDirectory,
                Content = Content,
                FileVersion = FileVersion,
                ProductVersion = ProductVersion,
                LastWriteTimeHigh = LastWriteTimeHigh,
                LastWriteTimeLow = LastWriteTimeLow
            };

            public bool StructurallyEquals(VmVirtualFileRecord other)
            {
                if (ReferenceEquals(this, other)) return true;
                if (other == null) return false;
                return string.Equals(Path, other.Path, StringComparison.Ordinal) &&
                    Exists == other.Exists &&
                    IsDirectory == other.IsDirectory &&
                    string.Equals(FileVersion, other.FileVersion, StringComparison.Ordinal) &&
                    string.Equals(ProductVersion, other.ProductVersion, StringComparison.Ordinal) &&
                    LastWriteTimeHigh == other.LastWriteTimeHigh &&
                    LastWriteTimeLow == other.LastWriteTimeLow &&
                    ValuesEqual(Content, other.Content);
            }
        }

        private sealed class VmFileHandle
        {
            public int Id;
            public string Path;
            public long Position;
            public bool Readable;
            public bool Writable;
            public List<byte> Bytes;

            public VmFileHandle Clone() => new VmFileHandle
            {
                Id = Id,
                Path = Path,
                Position = Position,
                Readable = Readable,
                Writable = Writable,
                Bytes = new List<byte>(Bytes)
            };

            public bool StructurallyEquals(VmFileHandle other)
            {
                if (ReferenceEquals(this, other)) return true;
                if (other == null) return false;
                if (Id != other.Id || !string.Equals(Path, other.Path, StringComparison.Ordinal) ||
                    Position != other.Position || Readable != other.Readable || Writable != other.Writable ||
                    Bytes.Count != other.Bytes.Count) return false;
                for (int i = 0; i < Bytes.Count; i++) if (Bytes[i] != other.Bytes[i]) return false;
                return true;
            }
        }

        private sealed class VmFindHandle
        {
            public VmVirtualFileRecord[] Matches;
            public int Index;

            public VmFindHandle Clone()
            {
                var copy = new VmVirtualFileRecord[Matches.Length];
                for (int i = 0; i < Matches.Length; i++) copy[i] = Matches[i].Clone();
                return new VmFindHandle { Matches = copy, Index = Index };
            }

            public bool StructurallyEquals(VmFindHandle other)
            {
                if (ReferenceEquals(this, other)) return true;
                if (other == null || Index != other.Index || Matches.Length != other.Matches.Length) return false;
                for (int i = 0; i < Matches.Length; i++)
                {
                    if (!Matches[i].StructurallyEquals(other.Matches[i])) return false;
                }
                return true;
            }
        }

        private sealed class VmState
        {
            public Dictionary<int, string> Variables = new Dictionary<int, string>(32);
            public HashSet<int> UnknownVariables = new HashSet<int>();
            public Dictionary<string, Dictionary<string, Dictionary<string, string>>> Registry = new Dictionary<string, Dictionary<string, Dictionary<string, string>>>(StringComparer.OrdinalIgnoreCase);
            public List<PSObject> RegistryWrites = new List<PSObject>();
            public Dictionary<string, Dictionary<string, Dictionary<string, string>>> IniFiles = new Dictionary<string, Dictionary<string, Dictionary<string, string>>>(StringComparer.OrdinalIgnoreCase);
            public List<PSObject> IniWrites = new List<PSObject>();
            public List<PSObject> CreatedShortcuts = new List<PSObject>();
            public List<PSObject> ExecutedPayloads = new List<PSObject>();
            public List<PSObject> ConditionalExtractedFiles = new List<PSObject>();
            public List<object> Diagnostics = new List<object>();
            public List<string> InformationalDiagnosticMessages = new List<string>();
            public List<string> Stack = new List<string>();
            public List<string[]> SystemVariableStack = new List<string[]>();
            public HashSet<string> Directories = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            public HashSet<string> Files = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            public Dictionary<string, VmVirtualFileRecord> FileSystem = new Dictionary<string, VmVirtualFileRecord>(StringComparer.OrdinalIgnoreCase);
            public HashSet<string> UnknownFileSystemPredicates = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            public HashSet<string> UnknownProcessPredicates = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            public Dictionary<int, VmFileHandle> FileHandles = new Dictionary<int, VmFileHandle>();
            public int NextFileHandle = 1;
            public int NextTempFile = 1;
            public Dictionary<int, VmFindHandle> FindHandles = new Dictionary<int, VmFindHandle>();
            public int NextFindHandle = 1;
            public Dictionary<int, int> ExecFlags = new Dictionary<int, int>(8);
            public Dictionary<int, int> LastExecFlags = new Dictionary<int, int>(8);
            public HashSet<int> UnknownExecFlags = new HashSet<int>();
            public int? CurrentInstallType = 0;
            public Dictionary<int, string> InstallTypeNames = new Dictionary<int, string>();
            public int? StatusUpdateFlag = 0;
            public string ShellVarContext;
            public bool SawMachineToUserContextTransition;
            public bool SawUserToMachineContextTransition;
            public bool SawShellVarContextMachine;
            public bool SawShellVarContextUser;
            public bool SawUacElevateCall;
            public bool? IsUacElevated = false;
            public bool? IsUacInnerInstance = false;
            public HashSet<int> ExecutedShellVarContextIndices = new HashSet<int>();
            public bool HasUnknownControlFlow;
            public HashSet<string> ConditionalReasons = new HashSet<string>(StringComparer.Ordinal);
            public HashSet<int> UnsupportedOpcodes = new HashSet<int>();
            public HashSet<string> UnknownEnvironment = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            public HashSet<string> BranchPredicates = new HashSet<string>(StringComparer.Ordinal);
            public int ExploredBranchCount;
            public int TruncatedBranchCount;
            public string CommandLine = string.Empty;
            public List<VmSection> Sections = new List<VmSection>();
            public OrderedDictionary Metadata = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);

            public VmState Clone()
            {
                var c = new VmState
                {
                    Variables = new Dictionary<int, string>(Variables),
                    UnknownVariables = new HashSet<int>(UnknownVariables),
                    NextFileHandle = NextFileHandle,
                    NextTempFile = NextTempFile,
                    NextFindHandle = NextFindHandle,
                    CurrentInstallType = CurrentInstallType,
                    StatusUpdateFlag = StatusUpdateFlag,
                    ShellVarContext = ShellVarContext,
                    SawMachineToUserContextTransition = SawMachineToUserContextTransition,
                    SawUserToMachineContextTransition = SawUserToMachineContextTransition,
                    SawShellVarContextMachine = SawShellVarContextMachine,
                    SawShellVarContextUser = SawShellVarContextUser,
                    SawUacElevateCall = SawUacElevateCall,
                    IsUacElevated = IsUacElevated,
                    IsUacInnerInstance = IsUacInnerInstance,
                    ExecutedShellVarContextIndices = new HashSet<int>(ExecutedShellVarContextIndices),
                    HasUnknownControlFlow = HasUnknownControlFlow,
                    ExploredBranchCount = ExploredBranchCount,
                    TruncatedBranchCount = TruncatedBranchCount,
                    CommandLine = CommandLine,
                    Directories = new HashSet<string>(Directories, StringComparer.OrdinalIgnoreCase),
                    Files = new HashSet<string>(Files, StringComparer.OrdinalIgnoreCase),
                    UnknownFileSystemPredicates = new HashSet<string>(UnknownFileSystemPredicates, StringComparer.OrdinalIgnoreCase),
                    UnknownProcessPredicates = new HashSet<string>(UnknownProcessPredicates, StringComparer.OrdinalIgnoreCase),
                    ExecFlags = new Dictionary<int, int>(ExecFlags),
                    LastExecFlags = new Dictionary<int, int>(LastExecFlags),
                    UnknownExecFlags = new HashSet<int>(UnknownExecFlags),
                    InstallTypeNames = new Dictionary<int, string>(InstallTypeNames),
                    ConditionalReasons = new HashSet<string>(ConditionalReasons, StringComparer.Ordinal),
                    UnsupportedOpcodes = new HashSet<int>(UnsupportedOpcodes),
                    UnknownEnvironment = new HashSet<string>(UnknownEnvironment, StringComparer.OrdinalIgnoreCase),
                    BranchPredicates = new HashSet<string>(BranchPredicates, StringComparer.Ordinal),
                    Stack = new List<string>(Stack),
                    InformationalDiagnosticMessages = new List<string>(InformationalDiagnosticMessages)
                };

                foreach (var root in Registry)
                {
                    var keyMap = new Dictionary<string, Dictionary<string, string>>(root.Value.Count, StringComparer.OrdinalIgnoreCase);
                    foreach (var key in root.Value)
                    {
                        keyMap[key.Key] = new Dictionary<string, string>(key.Value, StringComparer.OrdinalIgnoreCase);
                    }
                    c.Registry[root.Key] = keyMap;
                }
                foreach (var file in IniFiles)
                {
                    var secMap = new Dictionary<string, Dictionary<string, string>>(file.Value.Count, StringComparer.OrdinalIgnoreCase);
                    foreach (var sec in file.Value)
                    {
                        secMap[sec.Key] = new Dictionary<string, string>(sec.Value, StringComparer.OrdinalIgnoreCase);
                    }
                    c.IniFiles[file.Key] = secMap;
                }
                foreach (var fs in FileSystem) c.FileSystem[fs.Key] = fs.Value.Clone();
                foreach (var fh in FileHandles) c.FileHandles[fh.Key] = fh.Value.Clone();
                foreach (var fnh in FindHandles) c.FindHandles[fnh.Key] = fnh.Value.Clone();
                foreach (var snap in SystemVariableStack) c.SystemVariableStack.Add((string[])snap.Clone());
                foreach (var sec in Sections) c.Sections.Add(sec.Clone());
                foreach (var rw in RegistryWrites) c.RegistryWrites.Add((PSObject)ClonePsValue(rw));
                foreach (var iw in IniWrites) c.IniWrites.Add((PSObject)ClonePsValue(iw));
                foreach (var sc in CreatedShortcuts) c.CreatedShortcuts.Add((PSObject)ClonePsValue(sc));
                foreach (var ep in ExecutedPayloads) c.ExecutedPayloads.Add((PSObject)ClonePsValue(ep));
                foreach (var cf in ConditionalExtractedFiles) c.ConditionalExtractedFiles.Add((PSObject)ClonePsValue(cf));
                foreach (var diag in Diagnostics) c.Diagnostics.Add(ClonePsValue(diag));
                foreach (DictionaryEntry entry in Metadata) c.Metadata.Add(entry.Key, ClonePsValue(entry.Value));

                return c;
            }
        }

        private enum StepAction { Continue, Return, Quit, Abort, Fork }

        private struct StepResult
        {
            public StepAction Action;
            public int Address;
            public int[] ForkAddresses;
            public int PreferredAddress;
            public string Reason;
            public string ForkPath;
            public string[] ForkPathExistence;
            public int? ForkFlag;
            public int[] ForkFlagValues;
        }

        private struct WorkItem
        {
            public VmState State;
            public int Position;
            public int Steps;
            public int Depth;
        }

        private struct TerminalPath
        {
            public VmState State;
            public string Outcome;
        }

        // --- Public entry points ---

        public static string ExecuteCodeSegment(
            PSObject psState,
            NsisCommandTable table,
            int position,
            int watchdogMultiplier,
            int maxBranchPaths,
            int maxBranchDepth,
            int maxVirtualFileBytes)
        {
            var cfg = BuildStaticConfig(psState, table, watchdogMultiplier, maxBranchPaths, maxBranchDepth, maxVirtualFileBytes);
            var vmState = ImportState(psState);
            string outcome = RunCodeSegment(cfg, vmState, position);
            ExportState(psState, vmState);
            return outcome;
        }

        public static string ExecuteCodeSegmentUntil(
            PSObject psState,
            NsisCommandTable table,
            int position,
            int stopAtMinPosition,
            int watchdogMultiplier,
            int maxBranchPaths,
            int maxBranchDepth,
            int maxVirtualFileBytes)
        {
            var cfg = BuildStaticConfig(psState, table, watchdogMultiplier, maxBranchPaths, maxBranchDepth, maxVirtualFileBytes);
            var vmState = ImportState(psState);
            string outcome = RunCodeSegment(cfg, vmState, position, stopAtMinPosition);
            ExportState(psState, vmState);
            return outcome;
        }

        public static bool HasExternalControlFlowReference(
            NsisCommandTable table,
            int rangeStart,
            int rangeEnd,
            int excludeStart,
            int excludeEnd)
        {
            if (table == null || rangeStart >= rangeEnd) return false;
            int[] data = table.Data;
            int[] opcodes = table.Opcodes;
            int words = table.Words;
            int count = table.Count;

            for (int i = 0; i < count; i++)
            {
                if (i >= excludeStart && i < excludeEnd) continue;
                int b = i * words;
                switch (opcodes[i])
                {
                    case OpcodeJump:
                    case OpcodeCall:
                        if (TargetsRange(data[b + 1], rangeStart, rangeEnd)) return true;
                        break;
                    case OpcodeIfFileExists:
                        if (TargetsRange(data[b + 2], rangeStart, rangeEnd) ||
                            TargetsRange(data[b + 3], rangeStart, rangeEnd)) return true;
                        break;
                    case OpcodeIfFlag:
                        if (TargetsRange(data[b + 1], rangeStart, rangeEnd) ||
                            TargetsRange(data[b + 2], rangeStart, rangeEnd)) return true;
                        break;
                    case OpcodeMessageBox:
                        if (TargetsRange(data[b + 4], rangeStart, rangeEnd) ||
                            TargetsRange(data[b + 6], rangeStart, rangeEnd)) return true;
                        break;
                    case OpcodeStrCmp:
                        if (TargetsRange(data[b + 3], rangeStart, rangeEnd) ||
                            TargetsRange(data[b + 4], rangeStart, rangeEnd)) return true;
                        break;
                    case OpcodeIntCmp:
                        if (TargetsRange(data[b + 3], rangeStart, rangeEnd) ||
                            TargetsRange(data[b + 4], rangeStart, rangeEnd) ||
                            TargetsRange(data[b + 5], rangeStart, rangeEnd)) return true;
                        break;
                }
            }

            return false;
        }

        private static bool TargetsRange(int rawAddress, int rangeStart, int rangeEnd)
        {
            if (rawAddress <= 0) return false;
            int target = rawAddress - 1;
            return target >= rangeStart && target < rangeEnd;
        }

        public static int FindArchitectureProbeStart(PSObject psState, NsisCommandTable table)
        {
            var cfg = BuildStaticConfig(psState, table, 2, 16, 8, 4194304);
            var vmState = ImportState(psState);
            int[] data = table.Data;
            int[] opcodes = table.Opcodes;
            int words = table.Words;
            int count = table.Count;

            for (int i = 0; i < count; i++)
            {
                if (opcodes[i] != OpcodePushPop) continue;
                int b = i * words;
                if (data[b + 2] != 0) continue;
                string cmd = GetString(cfg, vmState, data[b + 1], 0);
                if (!ProbeIsWow64Regex.IsMatch(cmd)) continue;

                int minIdx = Math.Max(0, i - 24);
                for (int cand = i - 1; cand >= minIdx; cand--)
                {
                    if (opcodes[cand] != OpcodePushPop) continue;
                    int cb = cand * words;
                    if (data[cb + 2] != 0) continue;
                    string candCmd = GetString(cfg, vmState, data[cb + 1], 0);
                    if (ProbeGetCurrentProcessRegex.IsMatch(candCmd)) return cand;
                }
            }
            return -1;
        }

        public static int FindScopeSelectionStart(PSObject psState, NsisCommandTable table, string scope)
        {
            int[] matches = FindScopeSelectionStarts(psState, table, scope);
            return matches.Length > 0 ? matches[0] : -1;
        }

        public static int[] FindScopeSelectionStarts(PSObject psState, NsisCommandTable table, string scope)
        {
            var cfg = BuildStaticConfig(psState, table, 2, 16, 8, 4194304);
            var vmState = ImportState(psState);
            bool isMachine = string.Equals(scope, "machine", StringComparison.OrdinalIgnoreCase);
            int expectedContext = isMachine ? 1 : 0;

            bool MatchesMode(string s) => isMachine
                ? (string.Equals(s, "AllUsers", StringComparison.Ordinal) || string.Equals(s, "all", StringComparison.Ordinal))
                : string.Equals(s, "CurrentUser", StringComparison.Ordinal);

            int[] data = table.Data;
            int[] opcodes = table.Opcodes;
            int words = table.Words;
            int count = table.Count;
            var results = new List<int>();
            var seen = new HashSet<int>();

            for (int i = 0; i < count; i++)
            {
                if (opcodes[i] != OpcodeAssignVar) continue;
                int b = i * words;
                string assigned;
                try { assigned = GetString(cfg, vmState, data[b + 2], 0); } catch { continue; }
                if (!MatchesMode(assigned)) continue;

                bool foundContext = false;
                int maxCand = Math.Min(i + 4, count - 1);
                for (int cand = i + 1; cand <= maxCand; cand++)
                {
                    if (opcodes[cand] != OpcodeSetFlag) continue;
                    int cb = cand * words;
                    if (data[cb + 1] != ExecFlagShellVarContext) continue;
                    if (GetInt(cfg, vmState, data[cb + 2]) != expectedContext) continue;
                    foundContext = true;
                    break;
                }
                if (!foundContext) continue;

                int startPos = i;
                if (i >= 2 && opcodes[i - 1] == OpcodeReturn && opcodes[i - 2] == OpcodeStrCmp)
                {
                    int cmpB = (i - 2) * words;
                    string left = GetString(cfg, vmState, data[cmpB + 1], 0);
                    string right = GetString(cfg, vmState, data[cmpB + 2], 0);
                    if (MatchesMode(left) || MatchesMode(right)) startPos = i - 2;
                }
                if (seen.Add(startPos)) results.Add(startPos);
            }

            for (int i = 1; i < count; i++)
            {
                if (opcodes[i] != OpcodeSetFlag) continue;
                int b = i * words;
                if (data[b + 1] != ExecFlagShellVarContext) continue;
                if (GetInt(cfg, vmState, data[b + 2]) != expectedContext) continue;

                bool isSection = false;
                for (int s = 0; s < vmState.Sections.Count; s++)
                {
                    var sec = vmState.Sections[s];
                    if (sec.CodeOffset < 0 || sec.CodeSize <= 0) continue;
                    long secEnd = (long)sec.CodeOffset + sec.CodeSize;
                    if (i - 1 >= sec.CodeOffset && i - 1 < secEnd) { isSection = true; break; }
                }
                if (isSection) continue;

                if (opcodes[i - 1] != OpcodeStrCmp) continue;
                int cmpB = (i - 1) * words;
                if (data[cmpB + 3] != 0) continue;
                string left = GetString(cfg, vmState, data[cmpB + 1], 0);
                string right = GetString(cfg, vmState, data[cmpB + 2], 0);
                if (MatchesMode(left) || MatchesMode(right))
                {
                    if (seen.Add(i - 1)) results.Add(i - 1);
                }
            }

            return results.ToArray();
        }

        public static int[] FindRegistryPluginScopeVariables(PSObject psState, NsisCommandTable table)
        {
            var cfg = BuildStaticConfig(psState, table, 2, 16, 8, 4194304);
            var vmState = ImportState(psState);
            var assignedMaskByVar = new Dictionary<int, int>(); // bit 0 = HKCU, bit 1 = HKLM
            int[] data = table.Data;
            int[] opcodes = table.Opcodes;
            int words = table.Words;
            int count = table.Count;

            for (int i = 0; i < count; i++)
            {
                if (opcodes[i] != OpcodeAssignVar) continue;
                int b = i * words;
                string val = GetString(cfg, vmState, data[b + 2], 0);
                int bit = 0;
                if (string.Equals(val, "HKCU", StringComparison.OrdinalIgnoreCase)) bit = 1;
                else if (string.Equals(val, "HKLM", StringComparison.OrdinalIgnoreCase)) bit = 2;
                if (bit == 0) continue;
                int varIdx = Math.Abs(data[b + 1]);
                assignedMaskByVar.TryGetValue(varIdx, out int existing);
                assignedMaskByVar[varIdx] = existing | bit;
            }

            var candidates = new List<int>();
            var candidateSet = new HashSet<int>();
            if (assignedMaskByVar.Count == 0) return Array.Empty<int>();

            for (int i = 1; i < count; i++)
            {
                if (opcodes[i] != OpcodeRegisterDll) continue;
                int b = i * words;
                string lib = Path.GetFileName(GetString(cfg, vmState, data[b + 1], 0));
                string fn = GetString(cfg, vmState, data[b + 2], 0);
                if (!string.Equals(lib, "registry.dll", StringComparison.OrdinalIgnoreCase) ||
                    !string.Equals(fn, "_Write", StringComparison.OrdinalIgnoreCase)) continue;

                if (opcodes[i - 1] != OpcodePushPop) continue;
                int pb = (i - 1) * words;
                if (data[pb + 2] != 0 || data[pb + 3] != 0) continue;
                string path = GetString(cfg, vmState, data[pb + 1], 0);
                if (!UninstallKeyRegex.IsMatch(path.TrimStart('\\'))) continue;

                var varIndices = ReadVariableIndices(cfg, data[pb + 1]);
                for (int k = 0; k < varIndices.Length; k++)
                {
                    int vIdx = varIndices[k];
                    if (assignedMaskByVar.TryGetValue(vIdx, out int mask) && mask == 3 && candidateSet.Add(vIdx))
                    {
                        candidates.Add(vIdx);
                    }
                }
            }
            return candidates.ToArray();
        }

        public static PSObject[] EvaluateWriteRegEntriesForLanguage(
            PSObject psState,
            NsisCommandTable table,
            int[] writeRegIndices,
            int languageId,
            int[] languageStringOffsets)
        {
            if (writeRegIndices == null || writeRegIndices.Length == 0) return Array.Empty<PSObject>();
            var cfg = BuildStaticConfig(psState, table, 2, 16, 8, 4194304);
            cfg.LanguageId = languageId;
            cfg.LanguageStringOffsets = languageStringOffsets;
            var vmState = ImportState(psState);
            SetVariableValue(cfg, vmState, VarLanguage, languageId.ToString(CultureInfo.InvariantCulture));

            var result = new List<PSObject>();
            int[] data = table.Data;
            int[] opcodes = table.Opcodes;
            int words = table.Words;
            int typeIndex = cfg.IsNsisBi ? 6 : 5;
            int regTypeIndex = cfg.IsNsisBi ? 7 : 6;

            for (int k = 0; k < writeRegIndices.Length; k++)
            {
                int entryIndex = writeRegIndices[k];
                int b = entryIndex * words;
                string key = GetString(cfg, vmState, data[b + 2], 0);
                if (!UninstallKeyRegex.IsMatch(key)) continue;

                uint type = unchecked((uint)data[b + typeIndex]);
                uint regType = unchecked((uint)data[b + regTypeIndex]);
                string regKind;
                if (type == RegTypeDword) regKind = "REG_DWORD";
                else if (type == RegTypeExpandString) regKind = "REG_EXPAND_SZ";
                else if (type == RegTypeString) regKind = regType == RegTypeExpandString ? "REG_EXPAND_SZ" : "REG_SZ";
                else regKind = regType == RegTypeDword ? "REG_DWORD" : (regType == RegTypeExpandString ? "REG_EXPAND_SZ" : "REG_SZ");

                string root = ResolveRegistryRoot(cfg, vmState, unchecked((uint)data[b + 1]));
                string name = GetString(cfg, vmState, data[b + 3], 0);
                string value = regKind == "REG_DWORD"
                    ? GetInt(cfg, vmState, data[b + 4]).ToString(CultureInfo.InvariantCulture)
                    : GetString(cfg, vmState, data[b + 4], 0);

                var write = new PSObject();
                write.Properties.Add(new PSNoteProperty("Root", root));
                write.Properties.Add(new PSNoteProperty("Key", key));
                write.Properties.Add(new PSNoteProperty("Name", name));
                write.Properties.Add(new PSNoteProperty("Value", value));
                write.Properties.Add(new PSNoteProperty("Type", regKind));
                write.Properties.Add(new PSNoteProperty("RawType", type));
                write.Properties.Add(new PSNoteProperty("RegistryType", regType));
                write.Properties.Add(new PSNoteProperty("IsUninstallKey", true));
                write.Properties.Add(new PSNoteProperty("Opcode", opcodes[entryIndex]));
                write.Properties.Add(new PSNoteProperty("RawOpcode", unchecked((uint)data[b])));
                write.Properties.Add(new PSNoteProperty("Conditional", vmState.HasUnknownControlFlow));
                write.Properties.Add(new PSNoteProperty("Provenance", ToArray(vmState.ConditionalReasons)));
                result.Add(write);
            }

            return result.ToArray();
        }

        // --- Core segment execution loop ---

        private static string RunCodeSegment(StaticConfig cfg, VmState state, int position, int stopAtMinPosition = -1)
        {
            int entryCount = cfg.Table.Count;
            int watchdogLimit = Math.Max(entryCount * cfg.WatchdogMultiplier, 1);
            int totalWatchdogLimit = watchdogLimit * cfg.MaxBranchPaths;
            int segmentStart = position;

            var queue = new Queue<WorkItem>();
            queue.Enqueue(new WorkItem { State = state, Position = position, Steps = 0, Depth = 0 });
            var terminalPaths = new List<TerminalPath>(4);
            int createdPathCount = 1;
            int totalSteps = 0;
            bool hadFork = false;
            string[] initialConditionalReasons = Array.Empty<string>();

            while (queue.Count > 0)
            {
                var workItem = queue.Dequeue();
                var pathState = workItem.State;
                int pathPosition = workItem.Position;
                int pathSteps = workItem.Steps;
                int pathDepth = workItem.Depth;
                bool pathCompleted = false;

                while (pathPosition >= 0 && pathPosition < entryCount)
                {
                    if (stopAtMinPosition >= 0 && pathPosition >= stopAtMinPosition)
                    {
                        terminalPaths.Add(new TerminalPath { State = pathState, Outcome = "PassedTarget" });
                        pathCompleted = true;
                        break;
                    }

                    var result = ExecuteEntry(cfg, pathState, pathPosition);
                    pathSteps++;
                    totalSteps++;

                    if (pathSteps > watchdogLimit || totalSteps > totalWatchdogLimit)
                    {
                        if (!hadFork && pathDepth == 0)
                        {
                            throw new InvalidOperationException(
                                $"The NSIS code segment starting at entry {segmentStart} exceeded its bounded static execution budget near entry {pathPosition}");
                        }
                        pathState.TruncatedBranchCount++;
                        string limitReason = $"The NSIS branch path near entry {pathPosition} exceeded its bounded execution budget.";
                        pathState.HasUnknownControlFlow = true;
                        pathState.ConditionalReasons.Add(limitReason);
                        AddUnresolvedField(pathState, "ControlFlowBranches");
                        terminalPaths.Add(new TerminalPath { State = pathState, Outcome = "Return" });

                        if (totalSteps > totalWatchdogLimit)
                        {
                            while (queue.Count > 0)
                            {
                                var pending = queue.Dequeue();
                                pending.State.TruncatedBranchCount++;
                                pending.State.HasUnknownControlFlow = true;
                                pending.State.ConditionalReasons.Add("The aggregate NSIS branch execution budget was exhausted.");
                                AddUnresolvedField(pending.State, "ControlFlowBranches");
                                terminalPaths.Add(new TerminalPath { State = pending.State, Outcome = "Return" });
                            }
                        }
                        pathCompleted = true;
                        break;
                    }

                    if (result.Action == StepAction.Return || result.Action == StepAction.Quit || result.Action == StepAction.Abort)
                    {
                        string outcomeText = result.Action == StepAction.Quit ? "Quit" : (result.Action == StepAction.Abort ? "Abort" : "Return");
                        terminalPaths.Add(new TerminalPath { State = pathState, Outcome = outcomeText });
                        pathCompleted = true;
                        break;
                    }

                    if (result.Action == StepAction.Fork)
                    {
                        int[] addresses = DeduplicateInts(result.ForkAddresses);
                        if (addresses.Length > 1 && pathDepth < cfg.MaxBranchDepth &&
                            createdPathCount + addresses.Length - 1 <= cfg.MaxBranchPaths)
                        {
                            if (!hadFork) initialConditionalReasons = ToArray(pathState.ConditionalReasons);
                            hadFork = true;
                            createdPathCount += addresses.Length - 1;

                            for (int altIdx = 0; altIdx < addresses.Length; altIdx++)
                            {
                                int addr = addresses[altIdx];
                                var branchState = pathState.Clone();
                                branchState.BranchPredicates.Add(result.Reason);
                                branchState.ExploredBranchCount++;
                                branchState.HasUnknownControlFlow = true;
                                branchState.ConditionalReasons.Add(result.Reason);

                                if (result.ForkPath != null && result.ForkPathExistence != null)
                                {
                                    bool exists = string.Equals(result.ForkPathExistence[altIdx], "Present", StringComparison.Ordinal);
                                    string assumptionPath = result.ForkPath;
                                    bool wasCreatedFile = branchState.Files.Contains(assumptionPath);
                                    bool wasCreatedDir = branchState.Directories.Contains(assumptionPath);
                                    SetVirtualFileRecord(cfg, branchState, assumptionPath, exists, false, null, null, null, 0, 0);
                                    if (!wasCreatedFile) branchState.Files.Remove(assumptionPath);
                                    if (!wasCreatedDir) branchState.Directories.Remove(assumptionPath);
                                    branchState.UnknownFileSystemPredicates.Remove(assumptionPath);
                                }
                                if (result.ForkFlag.HasValue && result.ForkFlagValues != null)
                                {
                                    int flag = result.ForkFlag.Value;
                                    branchState.UnknownExecFlags.Remove(flag);
                                    branchState.ExecFlags[flag] = result.ForkFlagValues[altIdx];
                                }

                                int resolved = ResolveAddress(cfg, branchState, addr);
                                int nextPos = resolved == 0 ? pathPosition + 1 : resolved - 1;
                                queue.Enqueue(new WorkItem { State = branchState, Position = nextPos, Steps = pathSteps, Depth = pathDepth + 1 });
                            }
                            pathCompleted = true;
                            break;
                        }

                        pathState.TruncatedBranchCount++;
                        pathState.BranchPredicates.Add(result.Reason);
                        pathState.HasUnknownControlFlow = true;
                        pathState.ConditionalReasons.Add("NSIS branch exploration reached the configured path or depth limit; the preferred fresh-install edge was retained.");
                        int fallbackAddr = result.PreferredAddress;
                        int resolvedFallback = ResolveAddress(cfg, pathState, fallbackAddr);
                        pathPosition = resolvedFallback == 0 ? pathPosition + 1 : resolvedFallback - 1;
                        continue;
                    }

                    int resolvedAddr = ResolveAddress(cfg, pathState, result.Address);
                    pathPosition = resolvedAddr == 0 ? pathPosition + 1 : resolvedAddr - 1;
                }

                if (!pathCompleted)
                {
                    terminalPaths.Add(new TerminalPath { State = pathState, Outcome = "Return" });
                }
            }

            if (hadFork)
            {
                var branchStates = new VmState[terminalPaths.Count];
                for (int i = 0; i < terminalPaths.Count; i++) branchStates[i] = terminalPaths[i].State;
                MergeExecutionStates(state, branchStates, initialConditionalReasons);
            }

            string firstOutcome = terminalPaths.Count > 0 ? terminalPaths[0].Outcome : "Return";
            bool allSame = true;
            for (int i = 1; i < terminalPaths.Count; i++)
            {
                if (!string.Equals(terminalPaths[i].Outcome, firstOutcome, StringComparison.Ordinal))
                {
                    allSame = false;
                    break;
                }
            }
            if (allSame) return firstOutcome;
            AddUnresolvedField(state, "ControlFlowOutcome");
            return "Return";
        }

        private static StepResult Continue(int address = 0) => new StepResult { Action = StepAction.Continue, Address = address };

        private static StepResult ExecuteEntry(StaticConfig cfg, VmState state, int entryIndex)
        {
            int opcode = cfg.Table.Opcodes[entryIndex];
            int[] data = cfg.Table.Data;
            int b = entryIndex * cfg.Table.Words;

            switch (opcode)
            {
                // Metadata-neutral no-ops
                case 6:
                case 7:
                case 8:
                case 9:
                case 10:
                case 32:
                case 33:
                case 34:
                case 35:
                case 36:
                case 37:
                case 38:
                case 39:
                case 47:
                case 67:
                case 70:
                case 71:
                case 72:
                case 73:
                case OpcodeVerifyExternalFile:
                    return Continue();

                case OpcodeInvalid:
                case OpcodeReturn:
                    return new StepResult { Action = StepAction.Return };

                case OpcodeAbort:
                    return new StepResult { Action = StepAction.Abort };

                case OpcodeQuit:
                    return new StepResult { Action = StepAction.Quit };

                case OpcodeJump:
                    return Continue(data[b + 1]);

                case OpcodeCall:
                    {
                        int target = ResolveAddress(cfg, state, data[b + 1]) - 1;
                        string callOutcome = RunCodeSegment(cfg, state, target);
                        if (callOutcome == "Quit") return new StepResult { Action = StepAction.Quit };
                        if (callOutcome == "Abort") return new StepResult { Action = StepAction.Abort };
                        return Continue();
                    }

                case OpcodeCreateDir:
                    {
                        string path = GetString(cfg, state, data[b + 1], 0);
                        AddDirectory(cfg, state, path);
                        if (data[b + 2] != 0)
                        {
                            SetVariableValue(cfg, state, VarOutDir, path);
                            if (string.IsNullOrWhiteSpace(GetVariableValue(cfg, state, VarInstDir)))
                            {
                                SetVariableValue(cfg, state, VarInstDir, path);
                            }
                        }
                        return Continue();
                    }

                case OpcodeIfFileExists:
                    {
                        string fileName = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 1], 0));
                        string existence = GetPathExistence(cfg, state, fileName);
                        if (existence == "Unknown")
                        {
                            state.UnknownFileSystemPredicates.Add(fileName);
                            return new StepResult
                            {
                                Action = StepAction.Fork,
                                ForkAddresses = new[] { data[b + 2], data[b + 3] },
                                PreferredAddress = data[b + 3],
                                Reason = $"IfFileExists depends on unresolved target path '{fileName}'.",
                                ForkPath = fileName,
                                ForkPathExistence = new[] { "Present", "Absent" }
                            };
                        }
                        return Continue(existence == "Present" ? data[b + 2] : data[b + 3]);
                    }

                case OpcodeRename:
                    {
                        string src = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 1], 0));
                        string dst = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 2], 0));
                        var rec = GetVirtualFileRecord(state, src);
                        if (rec != null && rec.Exists)
                        {
                            SetVirtualFileRecord(cfg, state, dst, true, rec.IsDirectory, rec.Content, rec.FileVersion, rec.ProductVersion, rec.LastWriteTimeHigh, rec.LastWriteTimeLow);
                            SetVirtualFileRecord(cfg, state, src, false, rec.IsDirectory, null, null, null, 0, 0);
                        }
                        else if (GetPathExistence(cfg, state, src) == "Unknown")
                        {
                            SetFileSystemExecutionError(state, src);
                        }
                        else
                        {
                            SetExecutionError(state, false, false);
                        }
                        return Continue();
                    }

                case OpcodeGetFullPathName:
                    {
                        string path = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 1], 0));
                        SetVariableValue(cfg, state, Math.Abs(data[b + 2]), path);
                        return Continue();
                    }

                case OpcodeSearchPath:
                    {
                        string name = GetString(cfg, state, data[b + 2], 0);
                        var matches = GetMatchingVirtualFileRecords(state, "*\\" + name);
                        if (matches.Length > 0)
                        {
                            SetVariableValue(cfg, state, Math.Abs(data[b + 1]), matches[0].Path);
                        }
                        else
                        {
                            SetVariableValue(cfg, state, Math.Abs(data[b + 1]), string.Empty);
                            if (cfg.FileSystemComplete) SetExecutionError(state, false, false);
                            else SetFileSystemExecutionError(state, name);
                        }
                        return Continue();
                    }

                case OpcodeGetTempFileName:
                    {
                        string dir = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 2], 0));
                        string path = $"{dir}\\nsis{state.NextTempFile++:X4}.tmp";
                        AddFile(cfg, state, path, null, null, null, 0, 0);
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), path);
                        return Continue();
                    }

                case OpcodeDeleteFile:
                    {
                        string path = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 1], 0));
                        var records = GetMatchingVirtualFileRecords(state, path);
                        for (int i = 0; i < records.Length; i++)
                        {
                            SetVirtualFileRecord(cfg, state, records[i].Path, false, records[i].IsDirectory, null, null, null, 0, 0);
                        }
                        if (records.Length == 0 && GetPathExistence(cfg, state, path) == "Unknown")
                        {
                            SetFileSystemExecutionError(state, path);
                        }
                        return Continue();
                    }

                case OpcodeMessageBox:
                    {
                        bool isSilent = state.ExecFlags.TryGetValue(ExecFlagSilent, out int silentVal) && silentVal != 0;
                        uint defaultResponse = unchecked((uint)data[b + 1]) >> 21;
                        if (!isSilent || defaultResponse == 0) return Continue();
                        int addr = defaultResponse == unchecked((uint)data[b + 3]) ? data[b + 4]
                            : (defaultResponse == unchecked((uint)data[b + 5]) ? data[b + 6] : 0);
                        return Continue(addr);
                    }

                case OpcodeRemoveDirectory:
                    {
                        string path = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 1], 0));
                        bool recursive = (data[b + 2] & 2) != 0;
                        string pattern = recursive ? path.TrimEnd('\\') + "\\*" : path;
                        var records = GetMatchingVirtualFileRecords(state, pattern);
                        for (int i = 0; i < records.Length; i++)
                        {
                            SetVirtualFileRecord(cfg, state, records[i].Path, false, records[i].IsDirectory, null, null, null, 0, 0);
                        }
                        var dir = GetVirtualFileRecord(state, path);
                        if (dir != null && dir.IsDirectory)
                        {
                            SetVirtualFileRecord(cfg, state, path, false, true, null, null, null, 0, 0);
                        }
                        return Continue();
                    }

                case OpcodeExtractFile:
                case OpcodeExtractStubFile:
                    {
                        uint low = unchecked((uint)data[b + 4]);
                        uint high = unchecked((uint)data[b + 5]);
                        string path = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 2], 0));
                        AddFile(cfg, state, path, null, null, null, high, low);
                        return Continue();
                    }

                case OpcodeSetFlag:
                    {
                        int flagType = data[b + 1];
                        int val = GetInt(cfg, state, data[b + 2]);
                        if (data[b + 3] <= 0)
                        {
                            state.ExecFlags.TryGetValue(flagType, out int prev);
                            if (data[b + 3] < 0) state.StatusUpdateFlag = prev;
                            else state.LastExecFlags[flagType] = prev;
                            state.ExecFlags[flagType] = val;
                        }
                        else
                        {
                            state.LastExecFlags.TryGetValue(flagType, out int lastVal);
                            state.ExecFlags[flagType] = lastVal;
                            if (data[b + 4] < 0) state.ExecFlags[flagType] = state.StatusUpdateFlag ?? 0;
                        }
                        state.UnknownExecFlags.Remove(flagType);
                        if (flagType == ExecFlagShellVarContext)
                        {
                            state.ExecFlags.TryGetValue(flagType, out int shellVal);
                            string prevCtx = state.ShellVarContext;
                            string nextCtx = shellVal == 0 ? "HKCU" : "HKLM";
                            if (string.Equals(prevCtx, "HKLM", StringComparison.Ordinal) && nextCtx == "HKCU")
                            {
                                state.SawMachineToUserContextTransition = true;
                            }
                            else if (string.Equals(prevCtx, "HKCU", StringComparison.Ordinal) && nextCtx == "HKLM")
                            {
                                state.SawUserToMachineContextTransition = true;
                            }
                            if (nextCtx == "HKLM") state.SawShellVarContextMachine = true;
                            else state.SawShellVarContextUser = true;
                            state.ExecutedShellVarContextIndices.Add(entryIndex);
                            state.ShellVarContext = nextCtx;
                        }
                        return Continue();
                    }

                case OpcodeIfFlag:
                    {
                        int flagType = data[b + 3];
                        int mask = data[b + 4];
                        if (state.UnknownExecFlags.Contains(flagType))
                        {
                            if (mask == 0)
                            {
                                state.UnknownExecFlags.Remove(flagType);
                                state.ExecFlags[flagType] = 0;
                            }
                            return new StepResult
                            {
                                Action = StepAction.Fork,
                                ForkAddresses = new[] { data[b + 1], data[b + 2] },
                                PreferredAddress = data[b + 2],
                                Reason = $"IfFlag depends on unresolved NSIS execution flag {flagType}.",
                                ForkFlag = flagType,
                                ForkFlagValues = new[] { mask == 0 ? 0 : (mask & -mask), 0 }
                            };
                        }
                        state.ExecFlags.TryGetValue(flagType, out int flagVal);
                        int addr = flagVal != 0 ? data[b + 1] : data[b + 2];
                        state.ExecFlags[flagType] = flagVal & mask;
                        return Continue(addr);
                    }

                case OpcodeGetFlag:
                    {
                        int flagType = data[b + 2];
                        string valText;
                        if (state.UnknownExecFlags.Contains(flagType)) valText = "$_NSIS_UNKNOWN_FLAG_" + flagType;
                        else if (state.ExecFlags.TryGetValue(flagType, out int fv)) valText = fv.ToString(CultureInfo.InvariantCulture);
                        else valText = "0";
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), valText);
                        return Continue();
                    }

                case OpcodeStrLen:
                    {
                        if (HasUnknownVariable(cfg, state, data[b + 2]))
                        {
                            SetVariableUnknown(state, Math.Abs(data[b + 1]));
                            return Continue();
                        }
                        string s = GetString(cfg, state, data[b + 2], 0);
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), s.Length.ToString(CultureInfo.InvariantCulture));
                        return Continue();
                    }

                case OpcodeAssignVar:
                    {
                        if (state.UnknownVariables.Count > 0 &&
                            (HasUnknownVariable(cfg, state, data[b + 2]) ||
                             HasUnknownVariable(cfg, state, data[b + 3]) ||
                             HasUnknownVariable(cfg, state, data[b + 4])))
                        {
                            SetVariableUnknown(state, Math.Abs(data[b + 1]));
                            return Continue();
                        }
                        string result = GetString(cfg, state, data[b + 2], 0);
                        string maxLenText = GetString(cfg, state, data[b + 3], 0);
                        int newLen = string.IsNullOrEmpty(maxLenText) ? result.Length : ParseNsisInt(maxLenText);
                        int start = GetInt(cfg, state, data[b + 4]);
                        if (start < 0) start += result.Length;
                        if (start < 0) result = string.Empty;
                        else
                        {
                            if (start > result.Length) start = result.Length;
                            if (start > 0) result = result.Substring(start);
                        }
                        if (newLen < 0) newLen += result.Length;
                        if (newLen < 0) newLen = 0;
                        if (result.Length > newLen) result = result.Substring(0, newLen);
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), result);
                        return Continue();
                    }

                case OpcodeStrCmp:
                    {
                        string left = GetString(cfg, state, data[b + 1], 0);
                        string right = GetString(cfg, state, data[b + 2], 0);
                        if (state.UnknownVariables.Count > 0)
                        {
                            var unk = CollectUnknownVariables(cfg, state, data[b + 1], data[b + 2]);
                            if (unk != null)
                            {
                                return new StepResult
                                {
                                    Action = StepAction.Fork,
                                    ForkAddresses = new[] { data[b + 3], data[b + 4] },
                                    PreferredAddress = data[b + 4],
                                    Reason = "StrCmp depends on unresolved NSIS variable(s): " + string.Join(", ", unk) + "."
                                };
                            }
                        }
                        bool equal = data[b + 5] == 0
                            ? string.Equals(left, right, StringComparison.OrdinalIgnoreCase)
                            : string.Equals(left, right, StringComparison.Ordinal);
                        return Continue(equal ? data[b + 3] : data[b + 4]);
                    }

                case OpcodeReadEnv:
                    {
                        string inputValue = GetString(cfg, state, data[b + 2], 0);
                        string expanded = EnvTokenRegex.Replace(inputValue, match =>
                        {
                            string envName = match.Groups["Name"].Value;
                            if (cfg.Environment.TryGetValue(envName, out string envVal)) return envVal;
                            state.UnknownEnvironment.Add(envName);
                            return match.Value;
                        });
                        if (data[b + 3] != 0 && string.Equals(expanded, inputValue, StringComparison.Ordinal))
                        {
                            expanded = string.Empty;
                            SetExecutionError(state, false, false);
                        }
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), expanded);
                        return Continue();
                    }

                case OpcodeGetOsInfo:
                    {
                        if (data[b + 4] == GetOsInfoKnownFolder)
                        {
                            string folderId = GetString(cfg, state, data[b + 3], 0);
                            SetVariableValue(cfg, state, Math.Abs(data[b + 2]), ResolveKnownFolderPath(folderId));
                        }
                        else if (data[b + 4] == GetOsInfoReadMemory)
                        {
                            long addr = GetInt(cfg, state, data[b + 3]);
                            uint spec = unchecked((uint)GetInt(cfg, state, data[b + 5]));
                            string val = GetOsInfoMemoryValue(addr, spec);
                            if (val != null) SetVariableValue(cfg, state, Math.Abs(data[b + 2]), val);
                        }
                        return Continue();
                    }

                case OpcodeIntCmp:
                    {
                        if (state.UnknownVariables.Count > 0)
                        {
                            var unk = CollectUnknownVariables(cfg, state, data[b + 1], data[b + 2]);
                            if (unk != null)
                            {
                                return new StepResult
                                {
                                    Action = StepAction.Fork,
                                    ForkAddresses = new[] { data[b + 3], data[b + 4], data[b + 5] },
                                    PreferredAddress = data[b + 3],
                                    Reason = "IntCmp depends on unresolved NSIS variable(s): " + string.Join(", ", unk) + "."
                                };
                            }
                        }
                        int left = GetInt(cfg, state, data[b + 1]);
                        int right = GetInt(cfg, state, data[b + 2]);
                        return Continue(left == right ? data[b + 3] : (left < right ? data[b + 4] : data[b + 5]));
                    }

                case OpcodeIntOp:
                    {
                        if (state.UnknownVariables.Count > 0 &&
                            (HasUnknownVariable(cfg, state, data[b + 2]) || HasUnknownVariable(cfg, state, data[b + 3])))
                        {
                            SetVariableUnknown(state, Math.Abs(data[b + 1]));
                            return Continue();
                        }
                        int left = GetInt(cfg, state, data[b + 2]);
                        int right = GetInt(cfg, state, data[b + 3]);
                        int op = data[b + 4];
                        if ((op == 3 || op == 10) && right == 0) SetExecutionError(state, false, false);
                        int result = op switch
                        {
                            0 => unchecked(left + right),
                            1 => unchecked(left - right),
                            2 => unchecked(left * right),
                            3 => right == 0 ? 0 : (int)Math.Round((double)left / right, MidpointRounding.ToEven), // matches PS [int]($Left / $Right)
                            4 => left | right,
                            5 => left & right,
                            6 => left ^ right,
                            7 => left == 0 ? 1 : 0,
                            8 => (left != 0 || right != 0) ? 1 : 0,
                            9 => (left != 0 && right != 0) ? 1 : 0,
                            10 => right == 0 ? 0 : left % right,
                            11 => left << right,
                            12 => left >> right,
                            13 => unchecked((int)((uint)left >> right)),
                            _ => left
                        };
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), result.ToString(CultureInfo.InvariantCulture));
                        return Continue();
                    }

                case OpcodeIntFmt:
                    {
                        string format = GetString(cfg, state, data[b + 2], 0);
                        string res = format.StartsWith("0x", StringComparison.OrdinalIgnoreCase)
                            ? $"0x{unchecked((uint)data[b + 3]):X8}"
                            : data[b + 3].ToString(CultureInfo.InvariantCulture);
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), res);
                        return Continue();
                    }

                case OpcodePushPop:
                    {
                        if (data[b + 3] != 0)
                        {
                            int exchIdx = data[b + 3];
                            if (exchIdx < state.Stack.Count)
                            {
                                int topIdx = state.Stack.Count - 1;
                                int targetIdx = topIdx - exchIdx;
                                string tmp = state.Stack[topIdx];
                                state.Stack[topIdx] = state.Stack[targetIdx];
                                state.Stack[targetIdx] = tmp;
                            }
                            else
                            {
                                SetExecutionError(state, false, false);
                            }
                        }
                        else if (data[b + 2] == PopOperation)
                        {
                            string val;
                            if (state.Stack.Count > 0)
                            {
                                int last = state.Stack.Count - 1;
                                val = state.Stack[last];
                                state.Stack.RemoveAt(last);
                            }
                            else
                            {
                                val = string.Empty;
                                SetExecutionError(state, false, false);
                            }
                            if (val == null) SetVariableUnknown(state, Math.Abs(data[b + 1]));
                            else SetVariableValue(cfg, state, Math.Abs(data[b + 1]), val);
                        }
                        else
                        {
                            state.Stack.Add(GetString(cfg, state, data[b + 1], 0));
                        }
                        return Continue();
                    }

                case OpcodeRegisterDll:
                    {
                        string rawLib = GetString(cfg, state, data[b + 1], 0);
                        int libSep = rawLib.LastIndexOfAny(new[] { '\\', '/' });
                        string lib = libSep >= 0 ? rawLib.Substring(libSep + 1) : rawLib;
                        string fn = GetString(cfg, state, data[b + 2], 0);
                        if (string.Equals(lib, "System.dll", StringComparison.OrdinalIgnoreCase)) InvokeSystemPluginCall(cfg, state, fn);
                        else if (string.Equals(lib, "UserInfo.dll", StringComparison.OrdinalIgnoreCase)) InvokeUserInfoPluginCall(cfg, state, fn);
                        else if (string.Equals(lib, "UAC.dll", StringComparison.OrdinalIgnoreCase)) InvokeUacPluginCall(cfg, state, fn);
                        else if (string.Equals(lib, "nsProcess.dll", StringComparison.OrdinalIgnoreCase)) InvokeProcessPluginCall(state, fn);
                        else if (string.Equals(lib, "registry.dll", StringComparison.OrdinalIgnoreCase)) InvokeRegistryPluginCall(state, fn);
                        return Continue();
                    }

                case OpcodeCreateShortcut:
                    AddShortcutEvidence(cfg, state, entryIndex);
                    return Continue();

                case OpcodeShellExec:
                    {
                        string verb = GetString(cfg, state, data[b + 1], 0);
                        string kind = string.IsNullOrWhiteSpace(verb) ? "ShellExec" : "ShellExec:" + verb;
                        AddExecutedPayload(state, GetString(cfg, state, data[b + 2], 0), GetString(cfg, state, data[b + 3], 0), kind);
                        return Continue();
                    }

                case OpcodeExecute:
                    {
                        string kind = data[b + 3] != 0 ? "ExecWait" : "Exec";
                        AddExecutedPayload(state, GetString(cfg, state, data[b + 1], 0), string.Empty, kind);
                        return Continue();
                    }

                case OpcodeCopyFiles:
                    {
                        string src = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 1], 0));
                        string dst = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 2], 0));
                        var records = GetMatchingVirtualFileRecords(state, src);
                        for (int i = 0; i < records.Length; i++)
                        {
                            var rec = records[i];
                            string targetPath = (records.Length > 1 || dst.EndsWith('\\'))
                                ? dst.TrimEnd('\\') + "\\" + Path.GetFileName(rec.Path)
                                : dst;
                            SetVirtualFileRecord(cfg, state, targetPath, true, rec.IsDirectory, rec.Content, rec.FileVersion, rec.ProductVersion, rec.LastWriteTimeHigh, rec.LastWriteTimeLow);
                        }
                        if (records.Length == 0)
                        {
                            if (GetPathExistence(cfg, state, src) == "Unknown") SetFileSystemExecutionError(state, src);
                            else SetExecutionError(state, false, false);
                        }
                        return Continue();
                    }

                case OpcodeGetFileTime:
                    {
                        string path = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 3], 0));
                        var records = GetMatchingVirtualFileRecords(state, path);
                        if (records.Length > 0)
                        {
                            SetVariableValue(cfg, state, Math.Abs(data[b + 1]), records[0].LastWriteTimeHigh.ToString(CultureInfo.InvariantCulture));
                            SetVariableValue(cfg, state, Math.Abs(data[b + 2]), records[0].LastWriteTimeLow.ToString(CultureInfo.InvariantCulture));
                        }
                        else
                        {
                            SetVariableValue(cfg, state, Math.Abs(data[b + 1]), string.Empty);
                            SetVariableValue(cfg, state, Math.Abs(data[b + 2]), string.Empty);
                            if (GetPathExistence(cfg, state, path) == "Unknown") SetFileSystemExecutionError(state, path);
                            else SetExecutionError(state, false, false);
                        }
                        return Continue();
                    }

                case OpcodeGetDllVersion:
                    SetFileVersionResult(cfg, state, b);
                    return Continue();

                case OpcodeDeleteReg:
                    {
                        string root = ResolveRegistryRoot(cfg, state, unchecked((uint)data[b + 2]));
                        string key = GetString(cfg, state, data[b + 3], 0);
                        string name = GetString(cfg, state, data[b + 4], 0);
                        RemoveRegistryValue(state, root, key, name);
                        return Continue();
                    }

                case OpcodeWriteReg:
                    AddRegistryWrite(cfg, state, entryIndex);
                    return Continue();

                case OpcodeReadReg:
                    {
                        string root = ResolveRegistryRoot(cfg, state, unchecked((uint)data[b + 2]));
                        string key = GetString(cfg, state, data[b + 3], 0);
                        string name = GetString(cfg, state, data[b + 4], 0);
                        string val = null;
                        bool exists = state.Registry.TryGetValue(root, out var rk) && rk.TryGetValue(key, out var rv) && rv.TryGetValue(name, out val);
                        if (!exists)
                        {
                            val = string.Empty;
                            SetExecutionError(state, false, false);
                        }
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), val ?? string.Empty);
                        return Continue();
                    }

                case OpcodeEnumReg:
                    {
                        string root = ResolveRegistryRoot(cfg, state, unchecked((uint)data[b + 2]));
                        string key = GetString(cfg, state, data[b + 3], 0);
                        int idx = GetInt(cfg, state, data[b + 4]);
                        string val = GetRegistryEnumerationValue(state, root, key, idx, data[b + 5] != 0);
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), val);
                        return Continue();
                    }

                case OpcodeFileClose:
                case OpcodeFileOpen:
                case OpcodeFileWrite:
                case OpcodeFileRead:
                case OpcodeFileSeek:
                case OpcodeFileWriteUtf16:
                case OpcodeFileReadUtf16:
                    InvokeFileOperation(cfg, state, opcode, b);
                    return Continue();

                case OpcodeFindClose:
                case OpcodeFindNext:
                case OpcodeFindFirst:
                    InvokeFindOperation(cfg, state, opcode, b);
                    return Continue();

                case OpcodeSectionSet:
                case OpcodeInstallTypeSet:
                    InvokeSectionOperation(cfg, state, opcode, b);
                    return Continue();

                case OpcodeWriteIni:
                    AddIniWrite(cfg, state, entryIndex);
                    return Continue();

                case OpcodeReadIni:
                    {
                        string sec = GetString(cfg, state, data[b + 2], 0);
                        string key = GetString(cfg, state, data[b + 3], 0);
                        string file = GetString(cfg, state, data[b + 4], 0);
                        string val = null;
                        bool exists = state.IniFiles.TryGetValue(file, out var secs) && secs.TryGetValue(sec, out var keys) && keys.TryGetValue(key, out val);
                        SetVariableValue(cfg, state, Math.Abs(data[b + 1]), exists ? (val ?? string.Empty) : string.Empty);
                        if (!exists) SetExecutionError(state, false, false);
                        return Continue();
                    }

                case OpcodeWriteUninstaller:
                    AddFile(cfg, state, GetString(cfg, state, data[b + 1], 0), null, null, null, 0, 0);
                    return Continue();

                default:
                    {
                        if (state.UnsupportedOpcodes.Add(opcode))
                        {
                            uint rawOpcode = unchecked((uint)data[b]);
                            SetUnknownCondition(state, $"NSIS opcode {opcode} (raw {rawOpcode}) has no bounded emulator handler; subsequent effects on this path are conditional.");
                            AddUnresolvedField(state, "Opcode:" + opcode);
                        }
                        return Continue();
                    }
            }
        }

        // --- String decoding & variable access ---

        private static string GetVariableValue(StaticConfig cfg, VmState state, int index)
        {
            if (state.UnknownVariables.Contains(index)) return $"$_NSIS_UNKNOWN_VAR_{index}_";
            if (state.Variables.TryGetValue(index, out string val)) return val ?? string.Empty;
            if (cfg.ExePathVar.HasValue && index == cfg.ExePathVar.Value) return "$EXEPATH";
            if (cfg.ExeFileVar.HasValue && index == cfg.ExeFileVar.Value) return cfg.InstallerLeaf;
            if (index == cfg.ClickVar) return "Click Next to continue.";
            return index switch
            {
                VarCmdLine => state.CommandLine ?? string.Empty,
                VarExeDir => "$EXEDIR",
                VarLanguage => cfg.LanguageId.ToString(CultureInfo.InvariantCulture),
                VarTemp => "$TEMP",
                VarPluginsDir => "$PLUGINSDIR",
                _ => string.Empty
            };
        }

        private static void SetVariableValue(StaticConfig cfg, VmState state, int index, string value)
        {
            state.UnknownVariables.Remove(index);
            state.Variables[index] = value ?? string.Empty;
            if (index == VarInstDir)
            {
                state.Variables[VarOutDir] = value ?? string.Empty;
                if (cfg.SavedOutDirVar.HasValue) state.Variables[cfg.SavedOutDirVar.Value] = value ?? string.Empty;
                if (!string.IsNullOrWhiteSpace(value)) state.Metadata["DefaultInstallLocation"] = value;
            }
        }

        private static void SetVariableUnknown(VmState state, int index)
        {
            state.Variables.Remove(index);
            state.UnknownVariables.Add(index);
            if (index == VarInstDir) state.Metadata["DefaultInstallLocation"] = null;
        }

        private static string DecodeLiteralSpan(byte[] block, int start, int length, bool unicode, Encoding ansi)
        {
            if (length == 0) return string.Empty;
            if (!unicode) return ansi.GetString(block, start, length);
            return string.Create(length / 2, (block, start), static (chars, src) =>
            {
                var span = src.block.AsSpan(src.start);
                for (int i = 0; i < chars.Length; i++)
                {
                    chars[i] = (char)BinaryPrimitives.ReadUInt16LittleEndian(span.Slice(i * 2, 2));
                }
            });
        }

        private const int MaxExpandedStringLength = 65536;
        private const int MaxStringExpansionSteps = 4096;

        private static void MarkStringBudgetExceeded(VmState state, ref bool budgetExceeded)
        {
            if (!budgetExceeded)
            {
                budgetExceeded = true;
                state.Diagnostics.Add("An NSIS string expansion exceeded the bounded static output or expansion budget.");
            }
        }

        private static string DecodeBoundedLiteralSpan(
            byte[] block,
            int start,
            int byteLength,
            bool unicode,
            Encoding ansi,
            VmState state,
            ref int remainingChars,
            ref bool budgetExceeded)
        {
            if (byteLength <= 0) return string.Empty;
            if (remainingChars <= 0)
            {
                MarkStringBudgetExceeded(state, ref budgetExceeded);
                return string.Empty;
            }
            if (unicode)
            {
                int availChars = byteLength / 2;
                if (availChars <= remainingChars)
                {
                    string decoded = DecodeLiteralSpan(block, start, availChars * 2, true, ansi);
                    remainingChars -= decoded.Length;
                    return decoded;
                }
                string truncated = DecodeLiteralSpan(block, start, remainingChars * 2, true, ansi);
                remainingChars = 0;
                MarkStringBudgetExceeded(state, ref budgetExceeded);
                return truncated;
            }

            int cap = Math.Min(byteLength, remainingChars);
            char[] rented = ArrayPool<char>.Shared.Rent(cap);
            try
            {
                Decoder decoder = ansi.GetDecoder();
                decoder.Convert(block, start, byteLength, rented, 0, cap, flush: true, out int bytesUsed, out int charsUsed, out bool completed);
                string decoded = charsUsed > 0 ? new string(rented, 0, charsUsed) : string.Empty;
                if (!completed || bytesUsed < byteLength)
                {
                    remainingChars = 0;
                    MarkStringBudgetExceeded(state, ref budgetExceeded);
                }
                else
                {
                    remainingChars -= charsUsed;
                }
                return decoded;
            }
            finally
            {
                ArrayPool<char>.Shared.Return(rented);
            }
        }

        private static void AppendBoundedString(
            StringBuilder sb,
            string text,
            VmState state,
            ref int remainingChars,
            ref bool budgetExceeded)
        {
            if (string.IsNullOrEmpty(text)) return;
            if (remainingChars <= 0)
            {
                MarkStringBudgetExceeded(state, ref budgetExceeded);
                return;
            }
            if (text.Length <= remainingChars)
            {
                sb.Append(text);
                remainingChars -= text.Length;
                return;
            }
            sb.Append(text, 0, remainingChars);
            remainingChars = 0;
            MarkStringBudgetExceeded(state, ref budgetExceeded);
        }

        private static string GetString(StaticConfig cfg, VmState state, int relativeOffset, int depth)
        {
            int remainingChars = MaxExpandedStringLength;
            int remainingSteps = MaxStringExpansionSteps;
            bool budgetExceeded = false;
            return GetString(cfg, state, relativeOffset, depth, ref remainingChars, ref remainingSteps, ref budgetExceeded);
        }

        private static string GetString(
            StaticConfig cfg,
            VmState state,
            int relativeOffset,
            int depth,
            ref int remainingChars,
            ref int remainingSteps,
            ref bool budgetExceeded)
        {
            if (depth >= 16)
            {
                state.Diagnostics.Add("An NSIS string recursion or language-reference cycle exceeded the supported depth.");
                const string sentinel = "$_ERROR_STRING_RECURSION_";
                if (remainingChars >= sentinel.Length)
                {
                    remainingChars -= sentinel.Length;
                    return sentinel;
                }
                string partialSentinel = remainingChars > 0 ? sentinel.Substring(0, remainingChars) : string.Empty;
                remainingChars = 0;
                MarkStringBudgetExceeded(state, ref budgetExceeded);
                return partialSentinel;
            }

            if (relativeOffset < 0)
            {
                if (remainingSteps <= 0)
                {
                    MarkStringBudgetExceeded(state, ref budgetExceeded);
                    return string.Empty;
                }
                remainingSteps--;
                int langIdx = Math.Abs(relativeOffset + 1);
                if (cfg.LanguageStringOffsets == null || langIdx >= cfg.LanguageStringOffsets.Length) return string.Empty;
                int resolved = cfg.LanguageStringOffsets[langIdx];
                if (resolved == 0) return string.Empty;
                return GetString(cfg, state, resolved, depth + 1, ref remainingChars, ref remainingSteps, ref budgetExceeded);
            }

            byte[] block = cfg.StringsBlock;
            int width = cfg.Width;
            if ((long)relativeOffset * width >= block.Length) return string.Empty;

            int end = cfg.StringsEnd;
            int pos = relativeOffset * width;
            bool unicode = cfg.Unicode;
            int firstControl = cfg.FirstControl;

            int Peek(int p) => p >= end ? 0 : (unicode ? BinaryPrimitives.ReadUInt16LittleEndian(block.AsSpan(p, 2)) : block[p]);

            int litStart = pos;
            while (true)
            {
                int ch = Peek(pos);
                if (ch == 0 || (uint)(ch - firstControl) < 4u) break;
                pos += width;
            }
            string firstLit = DecodeBoundedLiteralSpan(block, litStart, pos - litStart, unicode, cfg.AnsiEncoding, state, ref remainingChars, ref budgetExceeded);
            int ctrlIndex = Peek(pos) - firstControl;
            if ((uint)ctrlIndex >= 4u || budgetExceeded) return firstLit;

            var sb = new StringBuilder(Math.Min(firstLit.Length + 32, MaxExpandedStringLength));
            sb.Append(firstLit);
            Span<byte> single = stackalloc byte[1];

            while ((uint)ctrlIndex < 4u && !budgetExceeded)
            {
                pos += width;
                int val = Peek(pos);
                if (val == 0) break;
                pos += width;

                int kind = cfg.LegacyOrder ? ctrlIndex : (3 - ctrlIndex);
                // 0=Skip, 1=Var, 2=Shell, 3=Lang
                if (!unicode && kind != 0)
                {
                    int high = Peek(pos);
                    if (high == 0) break;
                    pos++;
                    val |= (high << 8);
                }
                ushort payload = (ushort)val;

                switch (kind)
                {
                    case 0: // Skip
                        if (unicode)
                        {
                            if (remainingChars <= 0)
                            {
                                MarkStringBudgetExceeded(state, ref budgetExceeded);
                            }
                            else
                            {
                                sb.Append((char)payload);
                                remainingChars--;
                            }
                        }
                        else
                        {
                            single[0] = (byte)payload;
                            AppendBoundedString(sb, cfg.AnsiEncoding.GetString(single), state, ref remainingChars, ref budgetExceeded);
                        }
                        break;
                    case 1: // Var
                        {
                            int num = cfg.ContiguousNumber ? (payload & 0x7FFF) : ((payload & 0x7F) | ((payload & 0x7F00) >> 1));
                            AppendBoundedString(sb, GetVariableValue(cfg, state, num), state, ref remainingChars, ref budgetExceeded);
                            break;
                        }
                    case 2: // Shell
                        {
                            int idx1 = payload & 0xFF;
                            int idx2 = (payload >> 8) & 0xFF;
                            if ((idx1 & 0x80) != 0)
                            {
                                if (remainingSteps <= 0)
                                {
                                    MarkStringBudgetExceeded(state, ref budgetExceeded);
                                    break;
                                }
                                remainingSteps--;
                                int strOff = idx1 & 0x3F;
                                bool is64 = (idx1 & 0x40) != 0;
                                // Resolve the shell key with enough room to recognize known names and preserve
                                // full fallback values up to remainingChars, sharing the top-level step cap and
                                // budgetExceeded flag so exhaustion is diagnosed at most once.
                                int keyChars = Math.Max(remainingChars, 32);
                                string shellStr = GetString(cfg, state, strOff, depth + 1, ref keyChars, ref remainingSteps, ref budgetExceeded);
                                string emitted;
                                if (string.Equals(shellStr, "ProgramFilesDir", StringComparison.OrdinalIgnoreCase))
                                    emitted = is64 ? "%ProgramFiles%" : "%ProgramFiles(x86)%";
                                else if (string.Equals(shellStr, "CommonFilesDir", StringComparison.OrdinalIgnoreCase))
                                    emitted = is64 ? @"%ProgramFiles%\Common Files" : @"%ProgramFiles(x86)%\Common Files";
                                else
                                    emitted = shellStr;
                                AppendBoundedString(sb, emitted, state, ref remainingChars, ref budgetExceeded);
                            }
                            else if (idx1 < ShellStrings.Length && ShellStrings[idx1] != null)
                            {
                                AppendBoundedString(sb, ShellStrings[idx1], state, ref remainingChars, ref budgetExceeded);
                            }
                            else if (idx2 < ShellStrings.Length && ShellStrings[idx2] != null)
                            {
                                AppendBoundedString(sb, ShellStrings[idx2], state, ref remainingChars, ref budgetExceeded);
                            }
                            break;
                        }
                    case 3: // Lang
                        {
                            int num = cfg.ContiguousNumber ? (payload & 0x7FFF) : ((payload & 0x7F) | ((payload & 0x7F00) >> 1));
                            if (cfg.LanguageStringOffsets != null && num < cfg.LanguageStringOffsets.Length)
                            {
                                int langOff = cfg.LanguageStringOffsets[num];
                                if (langOff != 0)
                                {
                                    if (remainingSteps <= 0)
                                    {
                                        MarkStringBudgetExceeded(state, ref budgetExceeded);
                                        break;
                                    }
                                    remainingSteps--;
                                    sb.Append(GetString(cfg, state, langOff, depth + 1, ref remainingChars, ref remainingSteps, ref budgetExceeded));
                                }
                            }
                            break;
                        }
                }

                if (budgetExceeded) break;

                litStart = pos;
                while (true)
                {
                    int ch = Peek(pos);
                    if (ch == 0 || (uint)(ch - firstControl) < 4u) break;
                    pos += width;
                }
                if (pos > litStart)
                {
                    sb.Append(DecodeBoundedLiteralSpan(block, litStart, pos - litStart, unicode, cfg.AnsiEncoding, state, ref remainingChars, ref budgetExceeded));
                }
                ctrlIndex = Peek(pos) - firstControl;
            }

            return sb.ToString();
        }

        private static int[] ReadVariableIndices(StaticConfig cfg, int relativeOffset)
        {
            if (relativeOffset < 0) return Array.Empty<int>();
            byte[] block = cfg.StringsBlock;
            int width = cfg.Width;
            int end = cfg.StringsEnd;
            if ((long)relativeOffset * width >= end) return Array.Empty<int>();

            int pos = relativeOffset * width;
            bool unicode = cfg.Unicode;
            int firstControl = cfg.FirstControl;
            HashSet<int> indices = null;

            int Peek(int p) => p >= end ? 0 : (unicode ? BinaryPrimitives.ReadUInt16LittleEndian(block.AsSpan(p, 2)) : block[p]);

            while (true)
            {
                while (true)
                {
                    int ch = Peek(pos);
                    if (ch == 0 || (uint)(ch - firstControl) < 4u) break;
                    pos += width;
                }
                int ctrlIndex = Peek(pos) - firstControl;
                if ((uint)ctrlIndex >= 4u) break;
                pos += width;
                int val = Peek(pos);
                if (val == 0) break;
                pos += width;

                int kind = cfg.LegacyOrder ? ctrlIndex : (3 - ctrlIndex);
                if (!unicode && kind != 0)
                {
                    int high = Peek(pos);
                    if (high == 0) break;
                    pos++;
                    val |= (high << 8);
                }
                if (kind == 1)
                {
                    ushort payload = (ushort)val;
                    int num = cfg.ContiguousNumber ? (payload & 0x7FFF) : ((payload & 0x7F) | ((payload & 0x7F00) >> 1));
                    (indices ??= new HashSet<int>()).Add(num);
                }
            }

            if (indices == null) return Array.Empty<int>();
            var arr = new int[indices.Count];
            indices.CopyTo(arr);
            return arr;
        }

        private static bool HasUnknownVariable(StaticConfig cfg, VmState state, int relativeOffset)
        {
            if (state.UnknownVariables.Count == 0 || relativeOffset < 0) return false;
            var vars = ReadVariableIndices(cfg, relativeOffset);
            for (int i = 0; i < vars.Length; i++)
            {
                if (state.UnknownVariables.Contains(vars[i])) return true;
            }
            return false;
        }

        private static List<int> CollectUnknownVariables(StaticConfig cfg, VmState state, int off1, int off2)
        {
            List<int> found = null;
            var v1 = ReadVariableIndices(cfg, off1);
            for (int i = 0; i < v1.Length; i++)
            {
                if (state.UnknownVariables.Contains(v1[i])) (found ??= new List<int>()).Add(v1[i]);
            }
            var v2 = ReadVariableIndices(cfg, off2);
            for (int i = 0; i < v2.Length; i++)
            {
                if (state.UnknownVariables.Contains(v2[i])) (found ??= new List<int>()).Add(v2[i]);
            }
            return found;
        }

        private static int ParseNsisInt(string text)
        {
            string trimmed = text.Trim();
            if (trimmed.Length == 0) return 0;
            if (trimmed.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            {
                return int.Parse(trimmed.Substring(2), NumberStyles.HexNumber, CultureInfo.InvariantCulture);
            }
            return int.TryParse(trimmed, NumberStyles.Integer, CultureInfo.InvariantCulture, out int parsed) ? parsed : 0;
        }

        private static int GetInt(StaticConfig cfg, VmState state, int relativeOffset)
        {
            return ParseNsisInt(GetString(cfg, state, relativeOffset, 0));
        }

        private static int ResolveAddress(StaticConfig cfg, VmState state, int address)
        {
            if (address >= 0) return address;
            int idx = Math.Abs(address) - 1;
            string val = GetVariableValue(cfg, state, idx);
            return int.TryParse(val, NumberStyles.Integer, CultureInfo.InvariantCulture, out int parsed) ? parsed : 0;
        }

        // --- Virtual filesystem & errors ---

        private static string ConvertToVirtualPath(string path)
        {
            if (string.IsNullOrWhiteSpace(path)) return string.Empty;
            string norm = path.Replace('/', '\\');
            if (norm.Length > 3) norm = norm.TrimEnd('\\');
            return norm;
        }

        private static string ResolveVirtualFullPath(StaticConfig cfg, VmState state, string path)
        {
            string candidate = ConvertToVirtualPath(path);
            if (!RootedVirtualPathRegex.IsMatch(candidate))
            {
                string baseDir = GetVariableValue(cfg, state, VarOutDir);
                if (string.IsNullOrWhiteSpace(baseDir)) baseDir = GetVariableValue(cfg, state, VarExeDir);
                if (!string.IsNullOrWhiteSpace(baseDir)) candidate = ConvertToVirtualPath(baseDir) + "\\" + candidate;
            }

            int rootLen = 0;
            if (DriveRootRegex.IsMatch(candidate)) rootLen = 3;
            else if (EnvRootRegex.IsMatch(candidate) || VarRootRegex.IsMatch(candidate)) rootLen = candidate.IndexOf('\\') + 1;
            else if (candidate.StartsWith(@"\\", StringComparison.Ordinal))
            {
                var parts = candidate.Substring(2).Split('\\');
                if (parts.Length >= 2) rootLen = 2 + parts[0].Length + 1 + parts[1].Length + 1;
            }

            string root = rootLen > 0 ? candidate.Substring(0, Math.Min(rootLen, candidate.Length)) : string.Empty;
            string tail = rootLen < candidate.Length ? candidate.Substring(rootLen) : string.Empty;
            var segments = new List<string>();
            foreach (var seg in tail.Split('\\', StringSplitOptions.RemoveEmptyEntries))
            {
                if (seg == ".") continue;
                if (seg == "..")
                {
                    if (segments.Count > 0) segments.RemoveAt(segments.Count - 1);
                    continue;
                }
                segments.Add(seg);
            }
            return (root + string.Join('\\', segments)).TrimEnd('\\');
        }

        private static void SetVirtualFileRecord(StaticConfig cfg, VmState state, string path, bool exists, bool isDirectory, object content, string fileVersion, string productVersion, uint lastWriteHigh, uint lastWriteLow)
        {
            string norm = ConvertToVirtualPath(path);
            if (string.IsNullOrWhiteSpace(norm)) return;
            if (content is ICollection col && col.Count > cfg.MaxVirtualFileBytes)
            {
                throw new InvalidOperationException($"The virtual NSIS file '{norm}' exceeds the {cfg.MaxVirtualFileBytes}-byte content limit.");
            }
            state.FileSystem[norm] = new VmVirtualFileRecord
            {
                Path = norm,
                Exists = exists,
                IsDirectory = isDirectory,
                Content = content,
                FileVersion = fileVersion,
                ProductVersion = productVersion,
                LastWriteTimeHigh = lastWriteHigh,
                LastWriteTimeLow = lastWriteLow
            };
            if (exists)
            {
                if (isDirectory) state.Directories.Add(norm);
                else state.Files.Add(norm);
            }
            else
            {
                state.Directories.Remove(norm);
                state.Files.Remove(norm);
            }
        }

        private static VmVirtualFileRecord GetVirtualFileRecord(VmState state, string path)
        {
            string norm = ConvertToVirtualPath(path);
            return state.FileSystem.TryGetValue(norm, out var rec) ? rec : null;
        }

        private static void AddDirectory(StaticConfig cfg, VmState state, string path)
        {
            if (!string.IsNullOrWhiteSpace(path)) SetVirtualFileRecord(cfg, state, path, true, true, null, null, null, 0, 0);
        }

        private static void AddFile(StaticConfig cfg, VmState state, string path, object content, string fileVersion, string productVersion, uint high, uint low)
        {
            if (!string.IsNullOrWhiteSpace(path)) SetVirtualFileRecord(cfg, state, path, true, false, content, fileVersion, productVersion, high, low);
        }

        private static string GetPathExistence(StaticConfig cfg, VmState state, string path)
        {
            string norm = ConvertToVirtualPath(path);
            if (norm.IndexOfAny(new[] { '*', '?' }) >= 0)
            {
                var pattern = new WildcardPattern(norm, WildcardOptions.IgnoreCase);
                foreach (var rec in state.FileSystem.Values)
                {
                    if (rec.Exists && pattern.IsMatch(rec.Path ?? string.Empty)) return "Present";
                }
            }
            else
            {
                if (state.FileSystem.TryGetValue(norm, out var rec)) return rec.Exists ? "Present" : "Absent";
            }
            return cfg.FileSystemComplete ? "Absent" : "Unknown";
        }

        private static VmVirtualFileRecord[] GetMatchingVirtualFileRecords(VmState state, string path)
        {
            string norm = ConvertToVirtualPath(path);
            var pattern = new WildcardPattern(norm, WildcardOptions.IgnoreCase);
            var list = new List<VmVirtualFileRecord>();
            foreach (var rec in state.FileSystem.Values)
            {
                if (rec.Exists && pattern.IsMatch(rec.Path ?? string.Empty)) list.Add(rec);
            }
            list.Sort((a, b) => string.Compare(a.Path, b.Path, StringComparison.CurrentCultureIgnoreCase));
            return list.ToArray();
        }

        private static void SetExecutionError(VmState state, bool clear, bool unknown)
        {
            if (unknown) { state.UnknownExecFlags.Add(ExecFlagError); return; }
            state.UnknownExecFlags.Remove(ExecFlagError);
            if (clear) state.ExecFlags[ExecFlagError] = 0;
            else
            {
                state.ExecFlags.TryGetValue(ExecFlagError, out int cur);
                state.ExecFlags[ExecFlagError] = cur + 1;
            }
        }

        private static void SetFileSystemExecutionError(VmState state, string path)
        {
            state.UnknownFileSystemPredicates.Add(path);
            SetExecutionError(state, false, false);
        }

        private static void SetUnknownCondition(VmState state, string reason)
        {
            state.HasUnknownControlFlow = true;
            state.ConditionalReasons.Add(reason);
            state.Diagnostics.Add(reason);
        }

        // --- Registry, INI, Shortcuts, Payloads ---

        private static string ResolveRegistryRoot(StaticConfig cfg, VmState state, uint root)
        {
            switch (root)
            {
                case RegRootHkcr: return "HKCR";
                case RegRootHkcu: return "HKCU";
                case RegRootHklm: return "HKLM";
                case RegRootHku: return "HKU";
                case RegRootHkcc: return "HKCC";
                case RegRootShctx:
                    {
                        if (!string.IsNullOrEmpty(state.ShellVarContext)) return state.ShellVarContext;
                        if (string.Equals(state.Metadata["RequestedExecutionLevel"] as string, "requireAdministrator", StringComparison.OrdinalIgnoreCase)) return "HKLM";
                        if (string.Equals(cfg.TargetScope, "machine", StringComparison.OrdinalIgnoreCase)) return "HKLM";
                        if (string.Equals(cfg.TargetScope, "user", StringComparison.OrdinalIgnoreCase)) return "HKCU";
                        string instLoc = state.Metadata["DefaultInstallLocation"] as string ?? string.Empty;
                        if (InstallLocMachineRegex.IsMatch(instLoc)) return "HKLM";
                        if (InstallLocUserRegex.IsMatch(instLoc)) return "HKCU";
                        return "SHCTX";
                    }
                default: return "HKCU";
            }
        }

        private static string SplitPathLeaf(string key)
        {
            if (string.IsNullOrEmpty(key)) return string.Empty;
            string trimmed = key.TrimEnd('\\', '/');
            int idx = trimmed.LastIndexOfAny(new[] { '\\', '/' });
            return idx >= 0 ? trimmed.Substring(idx + 1) : trimmed;
        }

        private static void SetRegistryValue(VmState state, string root, string key, string name, string value)
        {
            if (!state.Registry.TryGetValue(root, out var keyMap))
            {
                keyMap = new Dictionary<string, Dictionary<string, string>>(StringComparer.OrdinalIgnoreCase);
                state.Registry[root] = keyMap;
            }
            if (!keyMap.TryGetValue(key, out var valMap))
            {
                valMap = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                keyMap[key] = valMap;
            }
            valMap[name] = value;

            if (UninstallKeyRegex.IsMatch(key))
            {
                state.Metadata["ProductCode"] = SplitPathLeaf(key);
                if (string.Equals(root, "HKLM", StringComparison.OrdinalIgnoreCase)) state.Metadata["Scope"] = "machine";
                else if (string.Equals(root, "HKCU", StringComparison.OrdinalIgnoreCase)) state.Metadata["Scope"] = "user";

                if (state.Metadata["RegistryValues"] is Hashtable regVals) regVals[name] = value;
                state.Metadata["WritesAppsAndFeaturesEntry"] = true;

                if (string.Equals(name, "DisplayName", StringComparison.OrdinalIgnoreCase)) state.Metadata["DisplayName"] = value;
                else if (string.Equals(name, "DisplayVersion", StringComparison.OrdinalIgnoreCase)) state.Metadata["DisplayVersion"] = value;
                else if (string.Equals(name, "Publisher", StringComparison.OrdinalIgnoreCase)) state.Metadata["Publisher"] = value;
                else if (string.Equals(name, "InstallLocation", StringComparison.OrdinalIgnoreCase)) state.Metadata["DefaultInstallLocation"] = value.Trim('"');
                else if (string.Equals(name, "UninstallString", StringComparison.OrdinalIgnoreCase)) state.Metadata["UninstallString"] = value;
                else if (string.Equals(name, "QuietUninstallString", StringComparison.OrdinalIgnoreCase)) state.Metadata["QuietUninstallString"] = value;
                else if (string.Equals(name, "DisplayIcon", StringComparison.OrdinalIgnoreCase)) state.Metadata["DisplayIcon"] = value;
                else if (string.Equals(name, "SystemComponent", StringComparison.OrdinalIgnoreCase))
                {
                    state.Metadata["SystemComponent"] = value;
                    if (string.Equals(value, "1", StringComparison.OrdinalIgnoreCase) || string.Equals(value, "0x00000001", StringComparison.OrdinalIgnoreCase))
                    {
                        state.Metadata["WritesAppsAndFeaturesEntry"] = false;
                    }
                }
            }
        }

        private static void RemoveRegistryValue(VmState state, string root, string key, string name)
        {
            if (!state.Registry.TryGetValue(root, out var keyMap) || !keyMap.TryGetValue(key, out var valMap)) return;
            if (string.IsNullOrEmpty(name)) keyMap.Remove(key);
            else valMap.Remove(name);
        }

        private static void AddRegistryWrite(StaticConfig cfg, VmState state, int entryIndex)
        {
            int[] data = cfg.Table.Data;
            int b = entryIndex * cfg.Table.Words;
            int typeIndex = cfg.IsNsisBi ? 6 : 5;
            int regTypeIndex = cfg.IsNsisBi ? 7 : 6;
            uint type = unchecked((uint)data[b + typeIndex]);
            uint regType = unchecked((uint)data[b + regTypeIndex]);

            string regKind;
            if (type == RegTypeDword) regKind = "REG_DWORD";
            else if (type == RegTypeExpandString) regKind = "REG_EXPAND_SZ";
            else if (type == RegTypeString) regKind = regType == RegTypeExpandString ? "REG_EXPAND_SZ" : "REG_SZ";
            else regKind = regType == RegTypeDword ? "REG_DWORD" : (regType == RegTypeExpandString ? "REG_EXPAND_SZ" : "REG_SZ");

            string root = ResolveRegistryRoot(cfg, state, unchecked((uint)data[b + 1]));
            string key = GetString(cfg, state, data[b + 2], 0);
            string name = GetString(cfg, state, data[b + 3], 0);
            string value = regKind == "REG_DWORD"
                ? GetInt(cfg, state, data[b + 4]).ToString(CultureInfo.InvariantCulture)
                : GetString(cfg, state, data[b + 4], 0);

            var write = new PSObject();
            write.Properties.Add(new PSNoteProperty("Root", root));
            write.Properties.Add(new PSNoteProperty("Key", key));
            write.Properties.Add(new PSNoteProperty("Name", name));
            write.Properties.Add(new PSNoteProperty("Value", value));
            write.Properties.Add(new PSNoteProperty("Type", regKind));
            write.Properties.Add(new PSNoteProperty("RawType", type));
            write.Properties.Add(new PSNoteProperty("RegistryType", regType));
            write.Properties.Add(new PSNoteProperty("IsUninstallKey", UninstallKeyRegex.IsMatch(key)));
            write.Properties.Add(new PSNoteProperty("Opcode", cfg.Table.Opcodes[entryIndex]));
            write.Properties.Add(new PSNoteProperty("RawOpcode", unchecked((uint)data[b])));
            write.Properties.Add(new PSNoteProperty("Conditional", state.HasUnknownControlFlow));
            write.Properties.Add(new PSNoteProperty("Provenance", ToArray(state.ConditionalReasons)));

            state.RegistryWrites.Add(write);
            if (state.HasUnknownControlFlow)
            {
                AddUnresolvedField(state, "RegistryWrites");
                AddUnresolvedField(state, "AppsAndFeaturesEntries");
            }
            SetRegistryValue(state, root, key, name, value);
        }

        private static string GetRegistryEnumerationValue(VmState state, string root, string key, int index, bool enumerateKeys)
        {
            if (index < 0 || !state.Registry.TryGetValue(root, out var keyMap)) return string.Empty;
            if (!enumerateKeys)
            {
                if (!keyMap.TryGetValue(key, out var valMap)) return string.Empty;
                int i = 0;
                foreach (var k in valMap.Keys)
                {
                    if (i++ == index) return k;
                }
                return string.Empty;
            }
            string prefix = key.TrimEnd('\\') + "\\";
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int cur = 0;
            foreach (var candKey in keyMap.Keys)
            {
                if (!candKey.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) continue;
                string rem = candKey.Substring(prefix.Length);
                int sep = rem.IndexOf('\\');
                string child = sep >= 0 ? rem.Substring(0, sep) : rem;
                if (!string.IsNullOrEmpty(child) && seen.Add(child))
                {
                    if (cur++ == index) return child;
                }
            }
            return string.Empty;
        }

        private static void AddIniWrite(StaticConfig cfg, VmState state, int entryIndex)
        {
            int[] data = cfg.Table.Data;
            int b = entryIndex * cfg.Table.Words;
            string section = data[b + 1] != 0 ? GetString(cfg, state, data[b + 1], 0) : null;
            string key = data[b + 2] != 0 ? GetString(cfg, state, data[b + 2], 0) : null;
            string value = data[b + 5] != 0 ? GetString(cfg, state, data[b + 3], 0) : null;
            string file = GetString(cfg, state, data[b + 4], 0);
            string action = section == null ? "Flush" : (key == null ? "DeleteSection" : (value == null ? "DeleteValue" : "Write"));

            var write = new PSObject();
            write.Properties.Add(new PSNoteProperty("Action", action));
            write.Properties.Add(new PSNoteProperty("File", file));
            write.Properties.Add(new PSNoteProperty("Section", section));
            write.Properties.Add(new PSNoteProperty("Key", key));
            write.Properties.Add(new PSNoteProperty("Value", value));
            write.Properties.Add(new PSNoteProperty("Conditional", state.HasUnknownControlFlow));
            write.Properties.Add(new PSNoteProperty("Provenance", ToArray(state.ConditionalReasons)));
            write.Properties.Add(new PSNoteProperty("Opcode", cfg.Table.Opcodes[entryIndex]));
            write.Properties.Add(new PSNoteProperty("RawOpcode", unchecked((uint)data[b])));

            state.IniWrites.Add(write);
            if (state.HasUnknownControlFlow) AddUnresolvedField(state, "IniWrites");
            if (action == "Flush") return;

            if (!state.IniFiles.TryGetValue(file, out var secs))
            {
                secs = new Dictionary<string, Dictionary<string, string>>(StringComparer.OrdinalIgnoreCase);
                state.IniFiles[file] = secs;
            }
            if (action == "DeleteSection") { secs.Remove(section); return; }
            if (!secs.TryGetValue(section, out var keys))
            {
                keys = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                secs[section] = keys;
            }
            if (action == "DeleteValue") keys.Remove(key);
            else keys[key] = value;
        }

        private static void AddShortcutEvidence(StaticConfig cfg, VmState state, int entryIndex)
        {
            int[] data = cfg.Table.Data;
            int b = entryIndex * cfg.Table.Words;
            uint flags = unchecked((uint)data[b + 5]);
            bool noWorkDir = (flags & 0x00008000u) != 0;

            var sc = new PSObject();
            sc.Properties.Add(new PSNoteProperty("Path", GetString(cfg, state, data[b + 1], 0)));
            sc.Properties.Add(new PSNoteProperty("Target", GetString(cfg, state, data[b + 2], 0)));
            sc.Properties.Add(new PSNoteProperty("Arguments", GetString(cfg, state, data[b + 3], 0)));
            sc.Properties.Add(new PSNoteProperty("IconPath", GetString(cfg, state, data[b + 4], 0)));
            sc.Properties.Add(new PSNoteProperty("IconIndex", (int)(flags & 0x00000FFFu)));
            sc.Properties.Add(new PSNoteProperty("ShowCommand", (int)((flags & 0x00007000u) >> 12)));
            sc.Properties.Add(new PSNoteProperty("HotKey", (int)((flags & 0xFFFF0000u) >> 16)));
            sc.Properties.Add(new PSNoteProperty("NoWorkingDirectory", noWorkDir));
            sc.Properties.Add(new PSNoteProperty("WorkingDirectory", noWorkDir ? null : GetVariableValue(cfg, state, VarOutDir)));
            sc.Properties.Add(new PSNoteProperty("Comment", GetString(cfg, state, data[b + 6], 0)));
            sc.Properties.Add(new PSNoteProperty("Conditional", state.HasUnknownControlFlow));
            sc.Properties.Add(new PSNoteProperty("Provenance", ToArray(state.ConditionalReasons)));
            sc.Properties.Add(new PSNoteProperty("PackedFlags", flags));
            sc.Properties.Add(new PSNoteProperty("Opcode", cfg.Table.Opcodes[entryIndex]));
            sc.Properties.Add(new PSNoteProperty("RawOpcode", unchecked((uint)data[b])));
            state.CreatedShortcuts.Add(sc);
        }

        private static void AddExecutedPayload(VmState state, string command, string parameters, string kind)
        {
            if (string.IsNullOrWhiteSpace(command)) return;
            var ep = new PSObject();
            ep.Properties.Add(new PSNoteProperty("Kind", kind));
            ep.Properties.Add(new PSNoteProperty("Command", command));
            ep.Properties.Add(new PSNoteProperty("Parameters", parameters ?? string.Empty));
            ep.Properties.Add(new PSNoteProperty("Conditional", state.HasUnknownControlFlow));
            ep.Properties.Add(new PSNoteProperty("Provenance", ToArray(state.ConditionalReasons)));
            state.ExecutedPayloads.Add(ep);
        }

        // --- File, Find, Section, DLLVersion, OSInfo ops ---

        private static void SetFileVersionResult(StaticConfig cfg, VmState state, int b)
        {
            int[] data = cfg.Table.Data;
            string path = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 3], 0));
            var rec = GetVirtualFileRecord(state, path);
            string version = rec != null ? (data[b + 4] != 0 ? rec.ProductVersion : rec.FileVersion) : string.Empty;
            if (!string.IsNullOrWhiteSpace(version))
            {
                var parts = version.Split('.');
                if (parts.Length >= 2)
                {
                    ushort[] w = new ushort[4];
                    for (int i = 0; i < Math.Min(4, parts.Length); i++) ushort.TryParse(parts[i], out w[i]);
                    uint high = ((uint)w[0] << 16) | w[1];
                    uint low = ((uint)w[2] << 16) | w[3];
                    SetVariableValue(cfg, state, Math.Abs(data[b + 1]), high.ToString(CultureInfo.InvariantCulture));
                    SetVariableValue(cfg, state, Math.Abs(data[b + 2]), low.ToString(CultureInfo.InvariantCulture));
                    return;
                }
            }
            SetVariableValue(cfg, state, Math.Abs(data[b + 1]), "0");
            SetVariableValue(cfg, state, Math.Abs(data[b + 2]), "0");
            if (GetPathExistence(cfg, state, path) == "Absent") SetExecutionError(state, false, false);
            else SetFileSystemExecutionError(state, path);
        }

        private static byte[] ConvertToVirtualFileBytes(StaticConfig cfg, object content)
        {
            if (content == null) return Array.Empty<byte>();
            if (content is byte[] ba) return (byte[])ba.Clone();
            if (content is string s) return cfg.AnsiEncoding.GetBytes(s);
            if (content is IEnumerable enumerable)
            {
                var list = new List<byte>();
                foreach (var item in enumerable)
                {
                    if (list.Count >= cfg.MaxVirtualFileBytes) throw new InvalidOperationException("The virtual NSIS file content exceeds the parser limit.");
                    list.Add(Convert.ToByte(item));
                }
                return list.ToArray();
            }
            return cfg.AnsiEncoding.GetBytes(content.ToString());
        }

        private static void SaveVirtualFileHandle(StaticConfig cfg, VmState state, VmFileHandle handle)
        {
            if (!handle.Writable) return;
            SetVirtualFileRecord(cfg, state, handle.Path, true, false, handle.Bytes.ToArray(), null, null, 0, 0);
        }

        private static void InvokeFileOperation(StaticConfig cfg, VmState state, int opcode, int b)
        {
            int[] data = cfg.Table.Data;
            int handleVar = Math.Abs(data[b + 1]);
            if (opcode == OpcodeFileOpen)
            {
                string path = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 4], 0));
                var rec = GetVirtualFileRecord(state, path);
                int disp = data[b + 3];
                if (disp == 3 && (rec == null || !rec.Exists))
                {
                    SetVariableValue(cfg, state, handleVar, "0");
                    if (GetPathExistence(cfg, state, path) == "Unknown") SetFileSystemExecutionError(state, path);
                    else SetExecutionError(state, false, false);
                    return;
                }
                byte[] bytes = disp == 2 ? Array.Empty<byte>() : (rec != null ? ConvertToVirtualFileBytes(cfg, rec.Content) : Array.Empty<byte>());
                int handleId = state.NextFileHandle++;
                long access = unchecked((uint)data[b + 2]);
                bool writable = (access & 0x40000000L) != 0;
                bool readable = (access & 0x80000000L) != 0;
                var byteList = new List<byte>(bytes.Length);
                if (bytes.Length > 0) byteList.AddRange(bytes);
                var fh = new VmFileHandle
                {
                    Id = handleId,
                    Path = path,
                    Position = disp == 4 ? bytes.Length : 0L,
                    Readable = readable,
                    Writable = writable,
                    Bytes = byteList
                };
                state.FileHandles[handleId] = fh;
                SetVariableValue(cfg, state, handleVar, handleId.ToString(CultureInfo.InvariantCulture));
                if (writable) SaveVirtualFileHandle(cfg, state, fh);
                return;
            }

            string handleText = GetVariableValue(cfg, state, handleVar);
            if (!int.TryParse(handleText, out int hId) || !state.FileHandles.TryGetValue(hId, out var handle))
            {
                if ((opcode == OpcodeFileRead || opcode == OpcodeFileReadUtf16) && data[b + 2] >= 0)
                {
                    SetVariableValue(cfg, state, Math.Abs(data[b + 2]), string.Empty);
                }
                SetExecutionError(state, false, false);
                return;
            }

            if (opcode == OpcodeFileClose)
            {
                SaveVirtualFileHandle(cfg, state, handle);
                state.FileHandles.Remove(hId);
                return;
            }

            if (opcode == OpcodeFileSeek)
            {
                long offset = GetInt(cfg, state, data[b + 3]);
                int origin = data[b + 4];
                long basePos = origin == 1 ? handle.Position : (origin == 2 ? handle.Bytes.Count : 0L);
                handle.Position = Math.Max(0L, Math.Min(handle.Bytes.Count, basePos + offset));
                if (data[b + 2] >= 0) SetVariableValue(cfg, state, Math.Abs(data[b + 2]), handle.Position.ToString(CultureInfo.InvariantCulture));
                return;
            }

            if (opcode == OpcodeFileWrite || opcode == OpcodeFileWriteUtf16)
            {
                if (!handle.Writable) { SetExecutionError(state, false, false); return; }
                byte[] writeBytes;
                if (data[b + 3] != 0)
                {
                    int num = GetInt(cfg, state, data[b + 2]);
                    writeBytes = opcode == OpcodeFileWriteUtf16
                        ? BitConverter.GetBytes(unchecked((ushort)num))
                        : new[] { unchecked((byte)num) };
                }
                else
                {
                    string text = GetString(cfg, state, data[b + 2], 0);
                    writeBytes = opcode == OpcodeFileWriteUtf16 ? Encoding.Unicode.GetBytes(text) : cfg.AnsiEncoding.GetBytes(text);
                    if (opcode == OpcodeFileWriteUtf16 && data[b + 4] != 0 && handle.Position == 0)
                    {
                        var withBom = new byte[writeBytes.Length + 2];
                        withBom[0] = 0xFF; withBom[1] = 0xFE;
                        Buffer.BlockCopy(writeBytes, 0, withBom, 2, writeBytes.Length);
                        writeBytes = withBom;
                    }
                }
                if (handle.Position + writeBytes.Length > cfg.MaxVirtualFileBytes)
                {
                    throw new InvalidOperationException("The virtual NSIS file write exceeds the parser limit.");
                }
                while (handle.Bytes.Count < handle.Position) handle.Bytes.Add(0);
                for (int i = 0; i < writeBytes.Length; i++)
                {
                    if (handle.Position < handle.Bytes.Count) handle.Bytes[(int)handle.Position] = writeBytes[i];
                    else handle.Bytes.Add(writeBytes[i]);
                    handle.Position++;
                }
                SaveVirtualFileHandle(cfg, state, handle);
                return;
            }

            if (!handle.Readable || handle.Position >= handle.Bytes.Count)
            {
                SetVariableValue(cfg, state, Math.Abs(data[b + 2]), string.Empty);
                SetExecutionError(state, false, false);
                return;
            }

            int maxChars = Math.Max(1, Math.Min(GetInt(cfg, state, data[b + 3]), 8191));
            if (data[b + 4] != 0)
            {
                int width = opcode == OpcodeFileReadUtf16 ? 2 : 1;
                int avail = Math.Min(width, handle.Bytes.Count - (int)handle.Position);
                int pos = (int)handle.Position;
                handle.Position += avail;
                int num = (width == 2 && avail == 2)
                    ? (handle.Bytes[pos] | (handle.Bytes[pos + 1] << 8))
                    : handle.Bytes[pos];
                SetVariableValue(cfg, state, Math.Abs(data[b + 2]), num.ToString(CultureInfo.InvariantCulture));
                return;
            }

            int remLen = handle.Bytes.Count - (int)handle.Position;
            byte[] remaining = handle.Bytes.GetRange((int)handle.Position, remLen).ToArray();
            Encoding enc = opcode == OpcodeFileReadUtf16 ? Encoding.Unicode : cfg.AnsiEncoding;
            string decoded = enc.GetString(remaining);
            if (decoded.Length > 0 && decoded[0] == '\uFEFF') decoded = decoded.Substring(1);
            int len = Math.Min(maxChars, decoded.Length);
            for (int i = 0; i < len; i++)
            {
                if (decoded[i] == '\r' || decoded[i] == '\n')
                {
                    len = i + 1;
                    if (i + 1 < decoded.Length && (decoded[i + 1] == '\r' || decoded[i + 1] == '\n') && decoded[i + 1] != decoded[i]) len++;
                    break;
                }
            }
            string res = decoded.Substring(0, len);
            handle.Position += enc.GetByteCount(res);
            SetVariableValue(cfg, state, Math.Abs(data[b + 2]), res);
        }

        private static void InvokeFindOperation(StaticConfig cfg, VmState state, int opcode, int b)
        {
            int[] data = cfg.Table.Data;
            if (opcode == OpcodeFindClose)
            {
                if (int.TryParse(GetVariableValue(cfg, state, Math.Abs(data[b + 1])), out int hId)) state.FindHandles.Remove(hId);
                return;
            }
            if (opcode == OpcodeFindFirst)
            {
                string pattern = ResolveVirtualFullPath(cfg, state, GetString(cfg, state, data[b + 3], 0));
                var matches = GetMatchingVirtualFileRecords(state, pattern);
                if (matches.Length == 0)
                {
                    SetVariableValue(cfg, state, Math.Abs(data[b + 1]), string.Empty);
                    SetVariableValue(cfg, state, Math.Abs(data[b + 2]), "0");
                    if (GetPathExistence(cfg, state, pattern) == "Unknown") SetFileSystemExecutionError(state, pattern);
                    else SetExecutionError(state, false, false);
                    return;
                }
                int hId = state.NextFindHandle++;
                state.FindHandles[hId] = new VmFindHandle { Matches = matches, Index = 1 };
                SetVariableValue(cfg, state, Math.Abs(data[b + 1]), Path.GetFileName(matches[0].Path));
                SetVariableValue(cfg, state, Math.Abs(data[b + 2]), hId.ToString(CultureInfo.InvariantCulture));
                return;
            }

            if (!int.TryParse(GetVariableValue(cfg, state, Math.Abs(data[b + 2])), out int findId) ||
                !state.FindHandles.TryGetValue(findId, out var findHandle) ||
                findHandle.Index >= findHandle.Matches.Length)
            {
                SetVariableValue(cfg, state, Math.Abs(data[b + 1]), string.Empty);
                SetExecutionError(state, false, false);
                return;
            }
            SetVariableValue(cfg, state, Math.Abs(data[b + 1]), Path.GetFileName(findHandle.Matches[findHandle.Index].Path));
            findHandle.Index++;
        }

        private static void InvokeSectionOperation(StaticConfig cfg, VmState state, int opcode, int b)
        {
            int[] data = cfg.Table.Data;
            if (opcode == OpcodeInstallTypeSet)
            {
                int idx = GetInt(cfg, state, data[b + 1]);
                if (data[b + 4] != 0)
                {
                    if (data[b + 3] != 0)
                    {
                        state.CurrentInstallType = idx;
                        int bit = 1 << idx;
                        for (int s = 0; s < state.Sections.Count; s++)
                        {
                            var sec = state.Sections[s];
                            if ((sec.Flags & 6) != 0) continue;
                            if ((sec.InstallTypes & bit) != 0) sec.Flags |= SectionFlagSelected;
                            else sec.Flags &= ~SectionFlagSelected;
                        }
                    }
                    else
                    {
                        SetVariableValue(cfg, state, Math.Abs(data[b + 2]), (state.CurrentInstallType ?? 0).ToString(CultureInfo.InvariantCulture));
                    }
                }
                else if (data[b + 3] != 0)
                {
                    state.InstallTypeNames[idx] = GetString(cfg, state, data[b + 2], 0);
                }
                else
                {
                    state.InstallTypeNames.TryGetValue(idx, out string val);
                    SetVariableValue(cfg, state, Math.Abs(data[b + 2]), val ?? string.Empty);
                }
                return;
            }

            int secIdx = GetInt(cfg, state, data[b + 1]);
            if (secIdx < 0 || secIdx >= state.Sections.Count) { SetExecutionError(state, false, false); return; }
            var section = state.Sections[secIdx];
            int selector = data[b + 3];
            bool isSet = selector < 0;
            int field = isSet ? (-selector - 1) : selector;
            if (field != 0 && field != 1 && field != 2 && field != 5) { SetExecutionError(state, false, false); return; }

            if (isSet)
            {
                int val = field == 0 ? data[b + 5] : GetInt(cfg, state, data[b + 2]);
                switch (field)
                {
                    case 0: section.NameOffset = val; break;
                    case 1: section.InstallTypes = val; break;
                    case 2: section.Flags = val; break;
                    case 5: section.SizeKb = val; break;
                }
            }
            else
            {
                string val = field switch
                {
                    0 => GetString(cfg, state, section.NameOffset, 0),
                    1 => section.InstallTypes.ToString(CultureInfo.InvariantCulture),
                    2 => section.Flags.ToString(CultureInfo.InvariantCulture),
                    5 => section.SizeKb.ToString(CultureInfo.InvariantCulture),
                    _ => string.Empty
                };
                SetVariableValue(cfg, state, Math.Abs(data[b + 2]), val);
            }
        }

        private static string ResolveKnownFolderPath(string folderId)
        {
            if (!Guid.TryParse(folderId, out Guid g)) return string.Empty;
            string canonical = g.ToString("B").ToUpperInvariant();
            return canonical switch
            {
                "{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}" => "%LocalAppData%",
                "{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}" => "%AppData%",
                "{A520A1A4-1780-4FF6-BD18-167343C5AF16}" => @"%UserProfile%\AppData\LocalLow",
                "{62AB5D82-FDC1-4DC3-A9DD-070D1D495D97}" => "%ProgramData%",
                "{5E6C858F-0E22-4760-9AFE-EA3317B67173}" => "%UserProfile%",
                "{F38BF404-1D43-42F2-9305-67DE0B28FC23}" => "%SystemRoot%",
                "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}" => @"%SystemRoot%\System32",
                "{D65231B0-B2F1-4857-A4CE-A8E7C6EA7D27}" => @"%SystemRoot%\SysWOW64",
                "{FD228CB7-AE11-4AE3-864C-16F3910AB8FE}" => @"%SystemRoot%\Fonts",
                "{905E63B6-C1BF-494E-B29C-65B732D3D21A}" => "%ProgramFiles%",
                "{7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E}" => "%ProgramFiles(x86)%",
                "{6D809377-6AF0-444B-8957-A3773F02200E}" => "%ProgramFiles%",
                "{F7F1ED05-9F6D-47A2-AAAE-29D317C6F066}" => @"%ProgramFiles%\Common Files",
                "{DE974D24-D9C6-4D3E-BF91-F4455120B917}" => @"%ProgramFiles(x86)%\Common Files",
                "{6365D5A7-0F0D-45E5-87F6-0DA56B6A4F7D}" => @"%ProgramFiles%\Common Files",
                "{5CD7AEE2-2219-4A67-B85D-6C9CE15660CB}" => @"%LocalAppData%\Programs",
                "{BCBD3057-CA5C-4622-B42D-BC56DB0AE516}" => @"%LocalAppData%\Programs\Common",
                "{625B53C3-AB48-4EC1-BA1F-A1EF4146FC19}" => @"%AppData%\Microsoft\Windows\Start Menu",
                "{A77F5D77-2E2B-44C3-A6A2-ABA601054A51}" => @"%AppData%\Microsoft\Windows\Start Menu\Programs",
                "{B97D20BB-F46A-4C97-BA10-5E3608430854}" => @"%AppData%\Microsoft\Windows\Start Menu\Programs\Startup",
                "{724EF170-A42D-4FEF-9F26-B60E846FBA4F}" => @"%AppData%\Microsoft\Windows\Start Menu\Programs\Administrative Tools",
                "{A4115719-D62E-491D-AA7C-E74B8BE3B067}" => @"%ProgramData%\Microsoft\Windows\Start Menu",
                "{0139D44E-6AFE-49F2-8690-3DAFCAE6FFB8}" => @"%ProgramData%\Microsoft\Windows\Start Menu\Programs",
                "{82A5EA35-D9CD-47C5-9629-E15D2F714E6E}" => @"%ProgramData%\Microsoft\Windows\Start Menu\Programs\Startup",
                "{D0384E7D-BAC3-4797-8F14-CBA229B392B5}" => @"%ProgramData%\Microsoft\Windows\Start Menu\Programs\Administrative Tools",
                _ => string.Empty
            };
        }

        private static string GetOsInfoMemoryValue(long address, uint spec)
        {
            if (address != 0) return null;
            int byteCount = (int)(spec & 0xFFu);
            int fieldOffset = (int)(spec >> 24) - AbiOsInfoOffset;
            if (fieldOffset == 0 && byteCount == 4) return TargetWindowsBuild.ToString(CultureInfo.InvariantCulture);
            if (fieldOffset == 4 && byteCount == 1) return TargetWindowsProduct.ToString(CultureInfo.InvariantCulture);
            if (fieldOffset == 5 && byteCount == 1) return TargetWindowsServicePack.ToString(CultureInfo.InvariantCulture);
            if (fieldOffset == 6 && byteCount == 1) return TargetWindowsMinor.ToString(CultureInfo.InvariantCulture);
            if (fieldOffset == 7 && byteCount == 1) return TargetWindowsMajor.ToString(CultureInfo.InvariantCulture);
            if (fieldOffset == 6 && byteCount == 2) return ((TargetWindowsMajor << 8) | TargetWindowsMinor).ToString(CultureInfo.InvariantCulture);
            return null;
        }

        // --- Plug-in emulators (System, UserInfo, UAC, nsProcess, registry) ---

        private static string PopStack(VmState state)
        {
            if (state.Stack.Count == 0) return string.Empty;
            int last = state.Stack.Count - 1;
            string v = state.Stack[last];
            state.Stack.RemoveAt(last);
            return v ?? string.Empty;
        }

        private static int GetNativeMachineValue(string arch)
        {
            if (string.Equals(arch, "x86", StringComparison.OrdinalIgnoreCase)) return ImageFileMachineI386;
            if (string.Equals(arch, "x64", StringComparison.OrdinalIgnoreCase)) return ImageFileMachineAmd64;
            if (string.Equals(arch, "arm64", StringComparison.OrdinalIgnoreCase)) return ImageFileMachineArm64;
            return 0;
        }

        private static void InvokeSystemPluginCall(StaticConfig cfg, VmState state, string fn)
        {
            if (string.Equals(fn, "Alloc", StringComparison.OrdinalIgnoreCase) || string.Equals(fn, "StrAlloc", StringComparison.OrdinalIgnoreCase))
            {
                long.TryParse(PopStack(state), out long size);
                state.Stack.Add(size > 0 ? "65536" : "0");
                return;
            }
            if (string.Equals(fn, "Free", StringComparison.OrdinalIgnoreCase)) { PopStack(state); return; }
            if (string.Equals(fn, "Int64Op", StringComparison.OrdinalIgnoreCase))
            {
                string leftText = PopStack(state);
                string op = PopStack(state);
                string rightText = (op == "~" || op == "!") ? "0" : PopStack(state);
                long.TryParse(leftText, out long left);
                long.TryParse(rightText, out long right);
                long res = op == "|" ? (left | right) : (op == "||" ? ((left != 0 || right != 0) ? 1L : 0L) : 0L);
                state.Stack.Add(res.ToString(CultureInfo.InvariantCulture));
                return;
            }
            if (string.Equals(fn, "Store", StringComparison.OrdinalIgnoreCase))
            {
                string cmd = PopStack(state);
                for (int i = 0; i < cmd.Length; i++)
                {
                    char ch = cmd[i];
                    if (ch == 's' || ch == 'S')
                    {
                        var snap = new string[20];
                        for (int r = 0; r < 20; r++) snap[r] = GetVariableValue(cfg, state, r);
                        state.SystemVariableStack.Add(snap);
                    }
                    else if (ch == 'l' || ch == 'L')
                    {
                        if (state.SystemVariableStack.Count == 0) continue;
                        int last = state.SystemVariableStack.Count - 1;
                        var snap = state.SystemVariableStack[last];
                        state.SystemVariableStack.RemoveAt(last);
                        for (int r = 0; r < 20; r++) state.Variables[r] = snap[r] ?? string.Empty;
                    }
                    else if (ch == 'p' || ch == 'P')
                    {
                        if (i + 1 >= cmd.Length || !char.IsDigit(cmd[i + 1])) continue;
                        int r = (cmd[++i] - '0') + (ch == 'P' ? 10 : 0);
                        state.Stack.Add(GetVariableValue(cfg, state, r));
                    }
                    else if (ch == 'r' || ch == 'R')
                    {
                        if (i + 1 >= cmd.Length || !char.IsDigit(cmd[i + 1])) continue;
                        int r = (cmd[++i] - '0') + (ch == 'R' ? 10 : 0);
                        if (state.Stack.Count > 0)
                        {
                            int last = state.Stack.Count - 1;
                            string rawVal = state.Stack[last];
                            state.Stack.RemoveAt(last);
                            if (rawVal == null) SetVariableUnknown(state, r);
                            else SetVariableValue(cfg, state, r, rawVal);
                        }
                        else
                        {
                            SetVariableValue(cfg, state, r, string.Empty);
                        }
                    }
                }
                return;
            }
            if (!string.Equals(fn, "Call", StringComparison.OrdinalIgnoreCase)) return;
            string command = PopStack(state);
            if (string.IsNullOrWhiteSpace(command)) return;

            Match m = SysKnownFolderRegex.Match(command);
            if (m.Success)
            {
                string kf = ResolveKnownFolderPath(m.Groups["FolderId"].Value);
                SetVariableValue(cfg, state, int.Parse(m.Groups["PathRegister"].Value, CultureInfo.InvariantCulture), kf);
                SetVariableValue(cfg, state, int.Parse(m.Groups["ResultRegister"].Value, CultureInfo.InvariantCulture), !string.IsNullOrEmpty(kf) ? "0" : "-2147024894");
                return;
            }
            m = SysLstrcpynWRegex.Match(command);
            if (m.Success)
            {
                string srcVal = GetVariableValue(cfg, state, int.Parse(m.Groups["SourceRegister"].Value, CultureInfo.InvariantCulture));
                SetVariableValue(cfg, state, int.Parse(m.Groups["DestinationRegister"].Value, CultureInfo.InvariantCulture), srcVal);
                return;
            }
            if (SysCoTaskMemFreeRegex.IsMatch(command)) return;
            m = SysGetLogicalDrivesRegex.Match(command);
            if (m.Success)
            {
                SetVariableValue(cfg, state, int.Parse(m.Groups["BufferRegister"].Value, CultureInfo.InvariantCulture), string.Empty);
                var rm = SysResultRegRegex.Match(command);
                if (rm.Success) SetVariableValue(cfg, state, int.Parse(rm.Groups["ResultRegister"].Value, CultureInfo.InvariantCulture), "0");
                return;
            }
            m = SysLstrlenRegex.Match(command);
            if (m.Success)
            {
                string val = GetVariableValue(cfg, state, int.Parse(m.Groups["InputRegister"].Value, CultureInfo.InvariantCulture));
                SetVariableValue(cfg, state, int.Parse(m.Groups["ResultRegister"].Value, CultureInfo.InvariantCulture), val.Length.ToString(CultureInfo.InvariantCulture));
                return;
            }
            m = SysGetDriveTypeRegex.Match(command);
            if (m.Success)
            {
                SetVariableValue(cfg, state, int.Parse(m.Groups["ResultRegister"].Value, CultureInfo.InvariantCulture), "0");
                return;
            }
            if (SysGetCurrentProcessRegex.IsMatch(command)) { state.Stack.Add("-1"); return; }

            m = SysIsWow64Process2Regex.Match(command);
            if (m.Success)
            {
                string arch = cfg.TargetArchitecture ?? string.Empty;
                int nativeMachine = arch.Length > 0 ? GetNativeMachineValue(arch) : 0;
                var args = Regex.Split(m.Groups["Arguments"].Value, @"\s*,\s*");
                if (args.Length > 0 && SysArgPsRegex.IsMatch(args[0])) PopStack(state);
                int procMachine = string.Equals(arch, "x86", StringComparison.OrdinalIgnoreCase) ? 0 : ImageFileMachineI386;
                for (int i = 1; i < args.Length; i++)
                {
                    if (!SysArgStarSRegex.IsMatch(args[i])) continue;
                    int outMachine = i == 1 ? procMachine : nativeMachine;
                    state.Stack.Add(outMachine.ToString(CultureInfo.InvariantCulture));
                }
                return;
            }
            m = SysIsWow64ProcessRegex.Match(command);
            if (m.Success)
            {
                string arch = cfg.TargetArchitecture ?? string.Empty;
                var args = Regex.Split(m.Groups["Arguments"].Value, @"\s*,\s*");
                if (args.Length > 0 && SysArgPsRegex.IsMatch(args[0])) PopStack(state);
                string isWow64 = string.Equals(arch, "x64", StringComparison.OrdinalIgnoreCase) ? "1" : "0";
                for (int i = 1; i < args.Length; i++)
                {
                    if (SysArgStarSRegex.IsMatch(args[i])) state.Stack.Add(isWow64);
                }
                return;
            }
            if (SysNativeMachineFallbackRegex.IsMatch(command))
            {
                string arch = cfg.TargetArchitecture ?? string.Empty;
                int nativeMachine = arch.Length > 0 ? GetNativeMachineValue(arch) : 0;
                state.Stack.Add(nativeMachine.ToString(CultureInfo.InvariantCulture));
                return;
            }

            foreach (Match rm in SysDotRRegex.Matches(command))
            {
                SetVariableValue(cfg, state, int.Parse(rm.Groups["Register"].Value, CultureInfo.InvariantCulture), string.Empty);
            }
            m = SysParenArgsRegex.Match(command);
            if (m.Success)
            {
                var args = Regex.Split(m.Groups["Arguments"].Value, @"\s*,\s*");
                for (int i = 0; i < args.Length; i++)
                {
                    if (SysArgStarSRegex.IsMatch(args[i])) state.Stack.Add(string.Empty);
                }
            }
            if (SysRetDotSRegex.IsMatch(command)) state.Stack.Add(string.Empty);
        }

        private static void InvokeUserInfoPluginCall(StaticConfig cfg, VmState state, string fn)
        {
            bool isInitiallyElevated = string.Equals(state.Metadata["RequestedExecutionLevel"] as string, "requireAdministrator", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(cfg.TargetScope, "machine", StringComparison.OrdinalIgnoreCase);
            if (!isInitiallyElevated && state.IsUacElevated == null)
            {
                if (string.Equals(fn, "GetName", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(fn, "GetAccountType", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(fn, "GetOriginalAccountType", StringComparison.OrdinalIgnoreCase))
                {
                    state.Stack.Add(null);
                    SetUnknownCondition(state, "UserInfo plug-in privilege query depends on conditional prior UAC elevation.");
                }
                return;
            }
            bool isElevated = isInitiallyElevated || state.IsUacElevated == true;
            if (!isElevated) return;
            if (string.Equals(fn, "GetName", StringComparison.OrdinalIgnoreCase)) { state.Stack.Add("<current-user>"); return; }
            if (string.Equals(fn, "GetAccountType", StringComparison.OrdinalIgnoreCase) || string.Equals(fn, "GetOriginalAccountType", StringComparison.OrdinalIgnoreCase))
            {
                state.Stack.Add("Admin");
            }
        }

        private static void InvokeUacPluginCall(StaticConfig cfg, VmState state, string fn)
        {
            if (string.Equals(fn, "_Unload", StringComparison.OrdinalIgnoreCase)) return;
            if (string.Equals(fn, "GetOuterHwnd", StringComparison.OrdinalIgnoreCase)) { SetVariableValue(cfg, state, 0, "0"); return; }

            bool hasIndep = cfg.RegistryPluginScopeVariables != null && cfg.RegistryPluginScopeVariables.Length > 0;
            bool isInitiallyAdmin = string.Equals(state.Metadata["RequestedExecutionLevel"] as string, "requireAdministrator", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(cfg.TargetScope, "machine", StringComparison.OrdinalIgnoreCase) ||
                (string.Equals(cfg.TargetScope, "user", StringComparison.OrdinalIgnoreCase) && hasIndep);
            bool isElevatedUnknown = !isInitiallyAdmin && state.IsUacElevated == null;
            bool isInnerUnknown = state.IsUacInnerInstance == null;
            bool isElevated = isInitiallyAdmin || state.IsUacElevated == true;
            bool isInnerInstance = state.IsUacInnerInstance == true;
            bool shouldElevate = isElevated || string.IsNullOrWhiteSpace(cfg.TargetScope);

            if (string.Equals(fn, "RunElevated", StringComparison.OrdinalIgnoreCase))
            {
                state.SawUacElevateCall = true;
                if (shouldElevate)
                {
                    SetVariableValue(cfg, state, 0, "0");
                    SetVariableValue(cfg, state, 1, "2");
                    SetVariableValue(cfg, state, 3, "1");
                    state.IsUacElevated = true;
                    if (!isInitiallyAdmin) state.IsUacInnerInstance = true;
                }
                else
                {
                    SetVariableValue(cfg, state, 0, "1223");
                    SetVariableValue(cfg, state, 1, "1");
                    SetVariableValue(cfg, state, 3, "0");
                }
                return;
            }

            if (string.Equals(fn, "_", StringComparison.Ordinal))
            {
                if (state.Stack.Count == 0) return;
                string subCmd = state.Stack[state.Stack.Count - 1] ?? string.Empty;
                if (string.Equals(subCmd, "3s", StringComparison.Ordinal))
                {
                    state.Stack.RemoveAt(state.Stack.Count - 1);
                    SetExecutionError(state, true, false);
                    if (isInnerUnknown)
                    {
                        state.Stack.Add(null);
                        SetUnknownCondition(state, "UAC plug-in IsInnerInstance query depends on conditional prior UAC elevation.");
                    }
                    else
                    {
                        state.Stack.Add(isInnerInstance ? "1" : "0");
                    }
                }
                else if (string.Equals(subCmd, "2s", StringComparison.Ordinal))
                {
                    state.Stack.RemoveAt(state.Stack.Count - 1);
                    SetExecutionError(state, true, false);
                    if (isElevatedUnknown)
                    {
                        state.Stack.Add(null);
                        SetUnknownCondition(state, "UAC plug-in IsAdmin query depends on conditional prior UAC elevation.");
                    }
                    else
                    {
                        state.Stack.Add(isElevated ? "1" : "0");
                    }
                }
                else if (subCmd.StartsWith("0", StringComparison.Ordinal))
                {
                    state.Stack.RemoveAt(state.Stack.Count - 1);
                    state.SawUacElevateCall = true;
                    SetExecutionError(state, true, false);
                    if (shouldElevate)
                    {
                        SetVariableValue(cfg, state, 0, "0");
                        SetVariableValue(cfg, state, 1, "2");
                        SetVariableValue(cfg, state, 2, "1223");
                        SetVariableValue(cfg, state, 3, "1");
                        state.ExecFlags[ExecFlagErrorLevel] = 1223;
                        state.UnknownExecFlags.Remove(ExecFlagErrorLevel);
                        state.IsUacElevated = true;
                        if (!isInitiallyAdmin) state.IsUacInnerInstance = true;
                    }
                    else
                    {
                        SetVariableValue(cfg, state, 0, "1223");
                        SetVariableValue(cfg, state, 1, "0");
                        SetVariableValue(cfg, state, 2, "1223");
                        SetVariableValue(cfg, state, 3, "0");
                        SetExecutionError(state, false, false);
                        state.ExecFlags[ExecFlagErrorLevel] = 1223;
                        state.UnknownExecFlags.Remove(ExecFlagErrorLevel);
                    }
                }
                return;
            }
            if (!string.Equals(fn, "IsAdmin", StringComparison.OrdinalIgnoreCase)) return;
            if (isElevatedUnknown)
            {
                SetVariableUnknown(state, 0);
                SetUnknownCondition(state, "UAC plug-in IsAdmin query depends on conditional prior UAC elevation.");
                return;
            }
            SetVariableValue(cfg, state, 0, isElevated ? "1" : "0");
        }

        private static void InvokeProcessPluginCall(VmState state, string fn)
        {
            if (string.Equals(fn, "_Unload", StringComparison.OrdinalIgnoreCase)) return;
            if (!string.Equals(fn, "_FindProcess", StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(fn, "_KillProcess", StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(fn, "_CloseProcess", StringComparison.OrdinalIgnoreCase)) return;
            string procName = PopStack(state);
            if (!string.IsNullOrWhiteSpace(procName)) state.UnknownProcessPredicates.Add(procName);
            state.Stack.Add("603");
        }

        private static bool TryResolveRegPluginPath(string path, out string root, out string key)
        {
            root = null; key = null;
            string val = (path ?? string.Empty).Trim().TrimEnd('\\');
            var m = RegPluginPathRegex.Match(val);
            if (!m.Success) return false;
            string r = m.Groups["Root"].Value.ToUpperInvariant();
            root = r switch
            {
                "HKCR" or "HKEY_CLASSES_ROOT" => "HKCR",
                "HKCU" or "HKEY_CURRENT_USER" => "HKCU",
                "HKLM" or "HKEY_LOCAL_MACHINE" => "HKLM",
                "HKU" or "HKEY_USERS" => "HKU",
                "HKPD" or "HKEY_PERFORMANCE_DATA" => "HKPD",
                "HKCC" or "HKEY_CURRENT_CONFIG" => "HKCC",
                "HKDD" or "HKEY_DYN_DATA" => "HKDD",
                _ => null
            };
            if (root == null) return false;
            key = m.Groups["Key"].Value.TrimStart('\\');
            return true;
        }

        private static void InvokeRegistryPluginCall(VmState state, string fn)
        {
            string lower = fn.ToLowerInvariant();
            if (lower == "_write")
            {
                string path = PopStack(state);
                string name = PopStack(state);
                string value = PopStack(state);
                string type = PopStack(state);
                string regType = type.Trim().ToUpperInvariant();
                if (!TryResolveRegPluginPath(path, out string root, out string key) || !RegPluginTypeRegex.IsMatch(regType))
                {
                    state.Stack.Add("-1");
                    return;
                }
                var write = new PSObject();
                write.Properties.Add(new PSNoteProperty("Root", root));
                write.Properties.Add(new PSNoteProperty("Key", key));
                write.Properties.Add(new PSNoteProperty("Name", name));
                write.Properties.Add(new PSNoteProperty("Value", value));
                write.Properties.Add(new PSNoteProperty("Type", regType));
                write.Properties.Add(new PSNoteProperty("RawType", regType));
                write.Properties.Add(new PSNoteProperty("RegistryType", regType));
                write.Properties.Add(new PSNoteProperty("IsUninstallKey", UninstallKeyRegex.IsMatch(key)));
                write.Properties.Add(new PSNoteProperty("Opcode", OpcodeRegisterDll));
                write.Properties.Add(new PSNoteProperty("RawOpcode", OpcodeRegisterDll));
                write.Properties.Add(new PSNoteProperty("Conditional", state.HasUnknownControlFlow));
                write.Properties.Add(new PSNoteProperty("Provenance", ToArray(state.ConditionalReasons)));
                write.Properties.Add(new PSNoteProperty("Source", "RegistryPlugin"));
                state.RegistryWrites.Add(write);
                if (state.HasUnknownControlFlow)
                {
                    AddUnresolvedField(state, "RegistryWrites");
                    AddUnresolvedField(state, "AppsAndFeaturesEntries");
                }
                SetRegistryValue(state, root, key, name, value);
                state.Stack.Add("0");
            }
            else if (lower == "_read")
            {
                string path = PopStack(state);
                string name = PopStack(state);
                string type = string.Empty;
                string value = string.Empty;
                if (TryResolveRegPluginPath(path, out string root, out string key) &&
                    state.Registry.TryGetValue(root, out var rk) && rk.TryGetValue(key, out var rv) && rv.TryGetValue(name, out string foundVal))
                {
                    value = foundVal ?? string.Empty;
                    for (int i = state.RegistryWrites.Count - 1; i >= 0; i--)
                    {
                        var w = state.RegistryWrites[i];
                        if (string.Equals(w.Properties["Root"]?.Value as string, root, StringComparison.OrdinalIgnoreCase) &&
                            string.Equals(w.Properties["Key"]?.Value as string, key, StringComparison.OrdinalIgnoreCase) &&
                            string.Equals(w.Properties["Name"]?.Value as string, name, StringComparison.OrdinalIgnoreCase))
                        {
                            type = w.Properties["Type"]?.Value?.ToString() ?? string.Empty;
                            break;
                        }
                    }
                    if (type.Length == 0) type = "REG_SZ";
                }
                state.Stack.Add(type);
                state.Stack.Add(value);
            }
            else if (lower == "_keyexists")
            {
                bool exists = TryResolveRegPluginPath(PopStack(state), out string root, out string key) &&
                    state.Registry.TryGetValue(root, out var rk) && rk.ContainsKey(key);
                state.Stack.Add(exists ? "0" : "-1");
            }
            else if (lower == "_createkey")
            {
                if (!TryResolveRegPluginPath(PopStack(state), out string root, out string key)) { state.Stack.Add("-1"); return; }
                if (!state.Registry.TryGetValue(root, out var rk))
                {
                    rk = new Dictionary<string, Dictionary<string, string>>(StringComparer.OrdinalIgnoreCase);
                    state.Registry[root] = rk;
                }
                bool existed = rk.ContainsKey(key);
                if (!existed) rk[key] = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                state.Stack.Add(existed ? "1" : "0");
            }
            else if (lower == "_deletevalue")
            {
                string path = PopStack(state);
                string name = PopStack(state);
                bool ok = TryResolveRegPluginPath(path, out string root, out string key);
                if (ok) RemoveRegistryValue(state, root, key, name);
                state.Stack.Add(ok ? "0" : "-1");
            }
            else if (lower == "_deletekey" || lower == "_deletekeyempty")
            {
                bool ok = TryResolveRegPluginPath(PopStack(state), out string root, out string key);
                if (ok) RemoveRegistryValue(state, root, key, string.Empty);
                state.Stack.Add(ok ? "0" : "-1");
            }
        }

        // --- Branch merging ---

        private static void AddUnresolvedField(VmState state, string field)
        {
            if (string.IsNullOrWhiteSpace(field)) return;
            var current = state.Metadata["UnresolvedFields"] as string[];
            if (current == null || current.Length == 0) { state.Metadata["UnresolvedFields"] = new[] { field }; return; }
            for (int i = 0; i < current.Length; i++)
            {
                if (string.Equals(current[i], field, StringComparison.OrdinalIgnoreCase)) return;
            }
            var next = new string[current.Length + 1];
            Array.Copy(current, next, current.Length);
            next[current.Length] = field;
            state.Metadata["UnresolvedFields"] = next;
        }

        private static string ComputeEffectFingerprint(PSObject effect)
        {
            var sb = new StringBuilder(128);
            foreach (var prop in effect.Properties)
            {
                if (string.Equals(prop.Name, "Conditional", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(prop.Name, "Provenance", StringComparison.OrdinalIgnoreCase)) continue;
                sb.Append(prop.Name).Append('=');
                AppendValueFingerprint(sb, prop.Value);
                sb.Append('\u001F');
            }
            return sb.ToString();
        }

        private static void AppendValueFingerprint(StringBuilder sb, object value)
        {
            if (value == null) { sb.Append("<null>"); return; }
            if (value is PSObject pso)
            {
                if (pso.BaseObject is PSCustomObject)
                {
                    sb.Append('{');
                    foreach (var p in pso.Properties)
                    {
                        sb.Append(p.Name).Append(':');
                        AppendValueFingerprint(sb, p.Value);
                        sb.Append(',');
                    }
                    sb.Append('}');
                    return;
                }
                AppendValueFingerprint(sb, pso.BaseObject);
                return;
            }
            if (value is string s) { sb.Append('"').Append(s).Append('"'); return; }
            if (value is IDictionary dict)
            {
                sb.Append('{');
                foreach (DictionaryEntry e in dict)
                {
                    AppendValueFingerprint(sb, e.Key);
                    sb.Append(':');
                    AppendValueFingerprint(sb, e.Value);
                    sb.Append(',');
                }
                sb.Append('}');
                return;
            }
            if (value is IEnumerable en)
            {
                sb.Append('[');
                foreach (var item in en) { AppendValueFingerprint(sb, item); sb.Append(','); }
                sb.Append(']');
                return;
            }
            sb.Append(Convert.ToString(value, CultureInfo.InvariantCulture));
        }

        private static List<PSObject> MergeBranchEffects(VmState[] states, Func<VmState, List<PSObject>> selector, string[] initialConditionalReasons)
        {
            var order = new List<string>();
            var records = new Dictionary<string, (PSObject Effect, HashSet<int> Paths, HashSet<string> Provenance)>(StringComparer.Ordinal);

            for (int pathIdx = 0; pathIdx < states.Length; pathIdx++)
            {
                var seenOnPath = new HashSet<string>(StringComparer.Ordinal);
                var list = selector(states[pathIdx]);
                for (int i = 0; i < list.Count; i++)
                {
                    var eff = list[i];
                    string fp = ComputeEffectFingerprint(eff);
                    if (!seenOnPath.Add(fp)) continue;
                    if (!records.TryGetValue(fp, out var rec))
                    {
                        rec = ((PSObject)ClonePsValue(eff), new HashSet<int>(), new HashSet<string>(StringComparer.Ordinal));
                        records[fp] = rec;
                        order.Add(fp);
                    }
                    rec.Paths.Add(pathIdx);
                    if (eff.Properties["Provenance"]?.Value is IEnumerable prov)
                    {
                        foreach (var r in prov) if (r != null) rec.Provenance.Add(r.ToString());
                    }
                }
            }

            var result = new List<PSObject>(order.Count);
            for (int i = 0; i < order.Count; i++)
            {
                var rec = records[order[i]];
                bool isCommon = rec.Paths.Count == states.Length;
                bool conditional = !isCommon || initialConditionalReasons.Length > 0;
                // Match PowerShell's Merge-NSISBranchEffects behavior where an empty
                // string[] assigned through an `if` statement unrolls to $null.
                string[] provenance = isCommon
                    ? (initialConditionalReasons.Length == 0 ? null : (string[])initialConditionalReasons.Clone())
                    : (rec.Provenance.Count == 0 ? null : ToArray(rec.Provenance));
                if (rec.Effect.Properties["Conditional"] != null) rec.Effect.Properties["Conditional"].Value = conditional;
                if (rec.Effect.Properties["Provenance"] != null) rec.Effect.Properties["Provenance"].Value = provenance;
                result.Add(rec.Effect);
            }
            return result;
        }

        private static Dictionary<string, Dictionary<string, Dictionary<string, string>>> MergeNestedStringMap3(
            VmState[] states,
            Func<VmState, Dictionary<string, Dictionary<string, Dictionary<string, string>>>> selector,
            ref bool hasDivergence)
        {
            var result = new Dictionary<string, Dictionary<string, Dictionary<string, string>>>(StringComparer.OrdinalIgnoreCase);
            var first = selector(states[0]);

            foreach (var l1 in first)
            {
                bool allHaveL1 = true;
                for (int i = 1; i < states.Length; i++) if (!selector(states[i]).ContainsKey(l1.Key)) { allHaveL1 = false; break; }
                if (!allHaveL1) { hasDivergence = true; continue; }

                var mergedL2 = new Dictionary<string, Dictionary<string, string>>(StringComparer.OrdinalIgnoreCase);
                foreach (var l2 in l1.Value)
                {
                    bool allHaveL2 = true;
                    for (int i = 1; i < states.Length; i++) if (!selector(states[i])[l1.Key].ContainsKey(l2.Key)) { allHaveL2 = false; break; }
                    if (!allHaveL2) { hasDivergence = true; continue; }

                    var mergedL3 = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                    foreach (var l3 in l2.Value)
                    {
                        bool allMatch = true;
                        for (int i = 1; i < states.Length; i++)
                        {
                            if (!selector(states[i])[l1.Key][l2.Key].TryGetValue(l3.Key, out string otherVal) ||
                                !string.Equals(l3.Value, otherVal, StringComparison.Ordinal))
                            {
                                allMatch = false;
                                break;
                            }
                        }
                        if (allMatch) mergedL3[l3.Key] = l3.Value;
                        else hasDivergence = true;
                    }
                    if (mergedL3.Count > 0) mergedL2[l2.Key] = mergedL3;
                    else if (l2.Value.Count > 0) hasDivergence = true;
                }
                if (mergedL2.Count > 0) result[l1.Key] = mergedL2;
                else if (l1.Value.Count > 0) hasDivergence = true;
            }

            // Check if any branch had extra keys not in first (or check first vs result).
            if (!hasDivergence)
            {
                if (result.Count != first.Count) hasDivergence = true;
                else
                {
                    foreach (var l1 in first)
                    {
                        if (!result.TryGetValue(l1.Key, out var r2) || r2.Count != l1.Value.Count) { hasDivergence = true; break; }
                        foreach (var l2 in l1.Value)
                        {
                            if (!r2.TryGetValue(l2.Key, out var r3) || r3.Count != l2.Value.Count) { hasDivergence = true; break; }
                        }
                        if (hasDivergence) break;
                    }
                }
            }
            return result;
        }

        private static void MergeExecutionStates(VmState target, VmState[] states, string[] initialConditionalReasons)
        {
            bool hasDivergence = false;

            // Variables
            var commonVars = new Dictionary<int, string>();
            foreach (var kv in states[0].Variables)
            {
                bool allMatch = true;
                for (int i = 1; i < states.Length; i++)
                {
                    if (!states[i].Variables.TryGetValue(kv.Key, out string other) || !string.Equals(kv.Value, other, StringComparison.Ordinal))
                    {
                        allMatch = false;
                        break;
                    }
                }
                if (allMatch) commonVars[kv.Key] = kv.Value;
            }
            target.Variables = commonVars;
            target.UnknownVariables.Clear();
            var allVarKeys = new HashSet<int>();
            for (int i = 0; i < states.Length; i++)
            {
                foreach (int u in states[i].UnknownVariables) target.UnknownVariables.Add(u);
                foreach (int k in states[i].Variables.Keys) allVarKeys.Add(k);
            }
            foreach (int k in allVarKeys)
            {
                if (!target.Variables.ContainsKey(k)) { target.UnknownVariables.Add(k); hasDivergence = true; }
            }

            // Registry & IniFiles
            target.Registry = MergeNestedStringMap3(states, s => s.Registry, ref hasDivergence);
            target.IniFiles = MergeNestedStringMap3(states, s => s.IniFiles, ref hasDivergence);

            // FileSystem
            var commonFs = new Dictionary<string, VmVirtualFileRecord>(StringComparer.OrdinalIgnoreCase);
            foreach (var kv in states[0].FileSystem)
            {
                bool allMatch = true;
                for (int i = 1; i < states.Length; i++)
                {
                    if (!states[i].FileSystem.TryGetValue(kv.Key, out var other) || !kv.Value.StructurallyEquals(other))
                    {
                        allMatch = false;
                        break;
                    }
                }
                if (allMatch) commonFs[kv.Key] = kv.Value.Clone();
                else hasDivergence = true;
            }
            if (commonFs.Count != states[0].FileSystem.Count) hasDivergence = true;
            target.FileSystem = commonFs;

            // ExecFlags
            var commonFlags = new Dictionary<int, int>();
            foreach (var kv in states[0].ExecFlags)
            {
                bool allMatch = true;
                for (int i = 1; i < states.Length; i++)
                {
                    if (!states[i].ExecFlags.TryGetValue(kv.Key, out int other) || kv.Value != other) { allMatch = false; break; }
                }
                if (allMatch) commonFlags[kv.Key] = kv.Value;
            }
            target.ExecFlags = commonFlags;
            target.UnknownExecFlags.Clear();
            var allFlagKeys = new HashSet<int>();
            for (int i = 0; i < states.Length; i++)
            {
                foreach (int u in states[i].UnknownExecFlags) target.UnknownExecFlags.Add(u);
                foreach (int k in states[i].ExecFlags.Keys) allFlagKeys.Add(k);
            }
            foreach (int k in allFlagKeys)
            {
                if (!target.ExecFlags.ContainsKey(k)) { target.UnknownExecFlags.Add(k); hasDivergence = true; }
            }

            // Directories & Files
            target.Directories.Clear();
            foreach (var d in states[0].Directories)
            {
                bool all = true;
                for (int i = 1; i < states.Length; i++) if (!states[i].Directories.Contains(d)) { all = false; break; }
                if (all) target.Directories.Add(d);
            }
            target.Files.Clear();
            foreach (var f in states[0].Files)
            {
                bool all = true;
                for (int i = 1; i < states.Length; i++) if (!states[i].Files.Contains(f)) { all = false; break; }
                if (all) target.Files.Add(f);
            }

            var condFiles = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < states.Length; i++)
            {
                foreach (var ev in states[i].ConditionalExtractedFiles)
                {
                    string p = ev.Properties["Path"]?.Value?.ToString() ?? string.Empty;
                    condFiles[p] = ev;
                }
                foreach (var f in states[i].Files)
                {
                    if (target.Files.Contains(f) || condFiles.Contains(f)) continue;
                    var cf = new PSObject();
                    cf.Properties.Add(new PSNoteProperty("Path", f));
                    cf.Properties.Add(new PSNoteProperty("Conditional", true));
                    cf.Properties.Add(new PSNoteProperty("Provenance", ToArray(states[i].ConditionalReasons)));
                    condFiles[f] = cf;
                }
            }
            target.ConditionalExtractedFiles = new List<PSObject>(condFiles.Count);
            foreach (PSObject ev in condFiles.Values) target.ConditionalExtractedFiles.Add(ev);

            // Predicate unions
            target.UnknownFileSystemPredicates.Clear();
            target.UnknownProcessPredicates.Clear();
            target.UnknownEnvironment.Clear();
            target.UnsupportedOpcodes.Clear();
            target.BranchPredicates.Clear();
            int maxTrunc = 0;
            int maxFileH = 0, maxTemp = 0, maxFindH = 0;
            for (int i = 0; i < states.Length; i++)
            {
                var bs = states[i];
                foreach (var v in bs.UnknownFileSystemPredicates) target.UnknownFileSystemPredicates.Add(v);
                foreach (var v in bs.UnknownProcessPredicates) target.UnknownProcessPredicates.Add(v);
                foreach (var v in bs.UnknownEnvironment) target.UnknownEnvironment.Add(v);
                foreach (var v in bs.UnsupportedOpcodes) target.UnsupportedOpcodes.Add(v);
                foreach (var v in bs.BranchPredicates) target.BranchPredicates.Add(v);
                foreach (var p in bs.FileSystem.Keys) if (!target.FileSystem.ContainsKey(p)) target.UnknownFileSystemPredicates.Add(p);
                if (bs.TruncatedBranchCount > maxTrunc) maxTrunc = bs.TruncatedBranchCount;
                if (bs.NextFileHandle > maxFileH) maxFileH = bs.NextFileHandle;
                if (bs.NextTempFile > maxTemp) maxTemp = bs.NextTempFile;
                if (bs.NextFindHandle > maxFindH) maxFindH = bs.NextFindHandle;
            }
            target.ExploredBranchCount = target.BranchPredicates.Count;
            target.TruncatedBranchCount = maxTrunc;
            target.NextFileHandle = maxFileH;
            target.NextTempFile = maxTemp;
            target.NextFindHandle = maxFindH;

            // Effects
            target.RegistryWrites = MergeBranchEffects(states, s => s.RegistryWrites, initialConditionalReasons);
            target.IniWrites = MergeBranchEffects(states, s => s.IniWrites, initialConditionalReasons);
            target.CreatedShortcuts = MergeBranchEffects(states, s => s.CreatedShortcuts, initialConditionalReasons);
            target.ExecutedPayloads = MergeBranchEffects(states, s => s.ExecutedPayloads, initialConditionalReasons);

            // Stack, SystemVariableStack, FileHandles, FindHandles, LastExecFlags, InstallTypeNames
            if (AllStacksEqual(states)) target.Stack = new List<string>(states[0].Stack); else hasDivergence = true;
            if (AllSysStacksEqual(states))
            {
                target.SystemVariableStack = new List<string[]>(states[0].SystemVariableStack.Count);
                foreach (var snap in states[0].SystemVariableStack) target.SystemVariableStack.Add((string[])snap.Clone());
            }
            else hasDivergence = true;

            if (AllFileHandlesEqual(states))
            {
                target.FileHandles = new Dictionary<int, VmFileHandle>();
                foreach (var kv in states[0].FileHandles) target.FileHandles[kv.Key] = kv.Value.Clone();
            }
            else hasDivergence = true;

            if (AllFindHandlesEqual(states))
            {
                target.FindHandles = new Dictionary<int, VmFindHandle>();
                foreach (var kv in states[0].FindHandles) target.FindHandles[kv.Key] = kv.Value.Clone();
            }
            else hasDivergence = true;

            if (AllIntMapsEqual(states, s => s.LastExecFlags)) target.LastExecFlags = new Dictionary<int, int>(states[0].LastExecFlags); else hasDivergence = true;
            if (AllIntStringMapsEqual(states, s => s.InstallTypeNames)) target.InstallTypeNames = new Dictionary<int, string>(states[0].InstallTypeNames); else hasDivergence = true;

            // Scalar state
            bool sameInstType = true, sameStatusFlag = true, sameShellCtx = true;
            for (int i = 1; i < states.Length; i++)
            {
                if (states[i].CurrentInstallType != states[0].CurrentInstallType) sameInstType = false;
                if (states[i].StatusUpdateFlag != states[0].StatusUpdateFlag) sameStatusFlag = false;
                if (!string.Equals(states[i].ShellVarContext, states[0].ShellVarContext, StringComparison.Ordinal)) sameShellCtx = false;
            }
            if (sameInstType) target.CurrentInstallType = states[0].CurrentInstallType; else { target.CurrentInstallType = null; hasDivergence = true; }
            if (sameStatusFlag) target.StatusUpdateFlag = states[0].StatusUpdateFlag; else { target.StatusUpdateFlag = null; hasDivergence = true; }
            if (sameShellCtx) target.ShellVarContext = states[0].ShellVarContext; else { target.ShellVarContext = null; hasDivergence = true; }

            bool sameUacElevated = true;
            bool sameUacInner = true;
            bool allMachineToUser = states[0].SawMachineToUserContextTransition;
            bool allUserToMachine = states[0].SawUserToMachineContextTransition;
            bool anyMachineCtx = states[0].SawShellVarContextMachine;
            bool anyUserCtx = states[0].SawShellVarContextUser;
            bool anyUacElevate = states[0].SawUacElevateCall;
            for (int i = 1; i < states.Length; i++)
            {
                if (states[i].IsUacElevated != states[0].IsUacElevated) sameUacElevated = false;
                if (states[i].IsUacInnerInstance != states[0].IsUacInnerInstance) sameUacInner = false;
                allMachineToUser &= states[i].SawMachineToUserContextTransition;
                allUserToMachine &= states[i].SawUserToMachineContextTransition;
                anyMachineCtx |= states[i].SawShellVarContextMachine;
                anyUserCtx |= states[i].SawShellVarContextUser;
                anyUacElevate |= states[i].SawUacElevateCall;
            }
            if (sameUacElevated) target.IsUacElevated = states[0].IsUacElevated; else { target.IsUacElevated = null; hasDivergence = true; }
            if (sameUacInner) target.IsUacInnerInstance = states[0].IsUacInnerInstance; else { target.IsUacInnerInstance = null; hasDivergence = true; }
            target.SawMachineToUserContextTransition = allMachineToUser;
            target.SawUserToMachineContextTransition = allUserToMachine;
            target.SawShellVarContextMachine = anyMachineCtx;
            target.SawShellVarContextUser = anyUserCtx;
            target.SawUacElevateCall = anyUacElevate;
            target.ExecutedShellVarContextIndices.Clear();
            for (int i = 0; i < states.Length; i++)
            {
                foreach (int idx in states[i].ExecutedShellVarContextIndices) target.ExecutedShellVarContextIndices.Add(idx);
            }

            // Sections
            for (int idx = 0; idx < target.Sections.Count; idx++)
            {
                int firstFlag = states[0].Sections[idx].Flags;
                int mergedFlag = firstFlag;
                bool differs = false;
                for (int i = 1; i < states.Length; i++)
                {
                    int f = states[i].Sections[idx].Flags;
                    if (f != firstFlag) differs = true;
                    mergedFlag |= f;
                }
                target.Sections[idx].Flags = mergedFlag;
                if (differs) hasDivergence = true;
            }

            // Diagnostics & InformationalDiagnosticMessages
            target.Diagnostics.Clear();
            target.InformationalDiagnosticMessages.Clear();
            for (int i = 0; i < states.Length; i++)
            {
                foreach (var w in states[i].Diagnostics) if (!target.Diagnostics.Contains(w)) target.Diagnostics.Add(w);
                foreach (var m in states[i].InformationalDiagnosticMessages) if (!target.InformationalDiagnosticMessages.Contains(m)) target.InformationalDiagnosticMessages.Add(m);
            }
            target.ConditionalReasons.Clear();
            for (int i = 0; i < initialConditionalReasons.Length; i++) target.ConditionalReasons.Add(initialConditionalReasons[i]);
            target.HasUnknownControlFlow = target.ConditionalReasons.Count > 0;

            // Metadata merge
            var metaKeys = new object[target.Metadata.Count];
            target.Metadata.Keys.CopyTo(metaKeys, 0);
            for (int k = 0; k < metaKeys.Length; k++)
            {
                string key = metaKeys[k].ToString();
                if (key == "UnresolvedFields" || key == "Diagnostics" || key == "RegistryWrites" ||
                    key == "IniWrites" || key == "CreatedShortcuts" || key == "ExecutedPayloads") continue;

                object firstVal = states[0].Metadata[key];
                bool allEqual = true;
                for (int i = 1; i < states.Length; i++)
                {
                    if (!ValuesEqual(firstVal, states[i].Metadata[key])) { allEqual = false; break; }
                }
                if (allEqual)
                {
                    target.Metadata[key] = ClonePsValue(firstVal);
                }
                else if (firstVal is bool)
                {
                    target.Metadata[key] = false;
                    hasDivergence = true;
                }
                else if (firstVal is IDictionary)
                {
                    var dicts = new IDictionary[states.Length];
                    for (int i = 0; i < states.Length; i++) dicts[i] = states[i].Metadata[key] as IDictionary;
                    target.Metadata[key] = GetCommonBranchDictionary(dicts);
                    hasDivergence = true;
                }
                else if (firstVal is Array)
                {
                    target.Metadata[key] = Array.Empty<object>();
                    hasDivergence = true;
                }
                else
                {
                    target.Metadata[key] = null;
                    hasDivergence = true;
                }
            }

            var unresolved = new List<string>();
            var unresolvedSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < states.Length; i++)
            {
                if (states[i].Metadata["UnresolvedFields"] is IEnumerable uf)
                {
                    foreach (var item in uf)
                    {
                        string s = item?.ToString();
                        if (!string.IsNullOrEmpty(s) && unresolvedSet.Add(s)) unresolved.Add(s);
                    }
                }
            }
            if (hasDivergence && unresolvedSet.Add("ControlFlowBranches")) unresolved.Add("ControlFlowBranches");
            target.Metadata["UnresolvedFields"] = unresolved.ToArray();
        }

        // --- Structural equality, cloning, and state import/export ---

        private static bool AllStacksEqual(VmState[] states)
        {
            var first = states[0].Stack;
            for (int i = 1; i < states.Length; i++)
            {
                var cur = states[i].Stack;
                if (cur.Count != first.Count) return false;
                for (int k = 0; k < first.Count; k++) if (!string.Equals(first[k], cur[k], StringComparison.Ordinal)) return false;
            }
            return true;
        }

        private static bool AllSysStacksEqual(VmState[] states)
        {
            var first = states[0].SystemVariableStack;
            for (int i = 1; i < states.Length; i++)
            {
                var cur = states[i].SystemVariableStack;
                if (cur.Count != first.Count) return false;
                for (int k = 0; k < first.Count; k++)
                {
                    if (first[k].Length != cur[k].Length) return false;
                    for (int r = 0; r < first[k].Length; r++) if (!string.Equals(first[k][r], cur[k][r], StringComparison.Ordinal)) return false;
                }
            }
            return true;
        }

        private static bool AllFileHandlesEqual(VmState[] states)
        {
            var first = states[0].FileHandles;
            for (int i = 1; i < states.Length; i++)
            {
                var cur = states[i].FileHandles;
                if (cur.Count != first.Count) return false;
                foreach (var kv in first)
                {
                    if (!cur.TryGetValue(kv.Key, out var other) || !kv.Value.StructurallyEquals(other)) return false;
                }
            }
            return true;
        }

        private static bool AllFindHandlesEqual(VmState[] states)
        {
            var first = states[0].FindHandles;
            for (int i = 1; i < states.Length; i++)
            {
                var cur = states[i].FindHandles;
                if (cur.Count != first.Count) return false;
                foreach (var kv in first)
                {
                    if (!cur.TryGetValue(kv.Key, out var other) || !kv.Value.StructurallyEquals(other)) return false;
                }
            }
            return true;
        }

        private static bool AllIntMapsEqual(VmState[] states, Func<VmState, Dictionary<int, int>> sel)
        {
            var first = sel(states[0]);
            for (int i = 1; i < states.Length; i++)
            {
                var cur = sel(states[i]);
                if (cur.Count != first.Count) return false;
                foreach (var kv in first) if (!cur.TryGetValue(kv.Key, out int other) || kv.Value != other) return false;
            }
            return true;
        }

        private static bool AllIntStringMapsEqual(VmState[] states, Func<VmState, Dictionary<int, string>> sel)
        {
            var first = sel(states[0]);
            for (int i = 1; i < states.Length; i++)
            {
                var cur = sel(states[i]);
                if (cur.Count != first.Count) return false;
                foreach (var kv in first) if (!cur.TryGetValue(kv.Key, out string other) || !string.Equals(kv.Value, other, StringComparison.Ordinal)) return false;
            }
            return true;
        }

        private static Hashtable GetCommonBranchDictionary(IDictionary[] dicts)
        {
            var result = new Hashtable(StringComparer.OrdinalIgnoreCase);
            if (dicts.Length == 0 || dicts[0] == null) return result;
            foreach (DictionaryEntry entry in dicts[0])
            {
                bool missing = false;
                bool allDict = entry.Value is IDictionary;
                for (int i = 1; i < dicts.Length; i++)
                {
                    if (dicts[i] == null || !dicts[i].Contains(entry.Key)) { missing = true; break; }
                    if (allDict && dicts[i][entry.Key] is not IDictionary) allDict = false;
                }
                if (missing) continue;
                if (allDict)
                {
                    var sub = new IDictionary[dicts.Length];
                    for (int i = 0; i < dicts.Length; i++) sub[i] = (IDictionary)dicts[i][entry.Key];
                    var nested = GetCommonBranchDictionary(sub);
                    if (nested.Count > 0) result[entry.Key] = nested;
                }
                else
                {
                    bool allEqual = true;
                    for (int i = 1; i < dicts.Length; i++)
                    {
                        if (!ValuesEqual(entry.Value, dicts[i][entry.Key])) { allEqual = false; break; }
                    }
                    if (allEqual) result[entry.Key] = ClonePsValue(entry.Value);
                }
            }
            return result;
        }

        private static bool ValuesEqual(object left, object right)
        {
            if (ReferenceEquals(left, right)) return true;
            if (left == null || right == null) return false;
            if (left is byte[] lb && right is byte[] rb)
            {
                return lb.AsSpan().SequenceEqual(rb);
            }
            if (left is IDictionary ld && right is IDictionary rd)
            {
                if (ld.Count != rd.Count) return false;
                foreach (DictionaryEntry e in ld)
                {
                    if (!rd.Contains(e.Key) || !ValuesEqual(e.Value, rd[e.Key])) return false;
                }
                return true;
            }
            if (left is string ls && right is string rs) return string.Equals(ls, rs, StringComparison.Ordinal);
            if (left is IEnumerable le && right is IEnumerable re && left is not string && right is not string)
            {
                var lList = new List<object>();
                foreach (var item in le) lList.Add(item);
                var rList = new List<object>();
                foreach (var item in re) rList.Add(item);
                if (lList.Count != rList.Count) return false;
                for (int i = 0; i < lList.Count; i++) if (!ValuesEqual(lList[i], rList[i])) return false;
                return true;
            }
            if (left is PSObject lpso && right is PSObject rpso && lpso.BaseObject is PSCustomObject && rpso.BaseObject is PSCustomObject)
            {
                var lProps = new List<PSPropertyInfo>();
                foreach (var p in lpso.Properties) lProps.Add(p);
                int rCount = 0;
                foreach (var _ in rpso.Properties) rCount++;
                if (lProps.Count != rCount) return false;
                for (int i = 0; i < lProps.Count; i++)
                {
                    var rp = rpso.Properties[lProps[i].Name];
                    if (rp == null || !ValuesEqual(lProps[i].Value, rp.Value)) return false;
                }
                return true;
            }
            return Equals(left, right);
        }

        private static object ClonePsValue(object value)
        {
            if (value == null) return null;
            if (value is PSObject wrapper)
            {
                var underlying = wrapper.BaseObject;
                if (underlying is PSCustomObject)
                {
                    var copy = new PSObject();
                    foreach (var p in wrapper.Properties) copy.Properties.Add(new PSNoteProperty(p.Name, ClonePsValue(p.Value)));
                    return copy;
                }
                var copied = ClonePsValue(underlying);
                return ReferenceEquals(underlying, copied) ? value : copied;
            }
            switch (value)
            {
                case byte[]:
                    return value;
                case Hashtable table:
                    {
                        var copy = (Hashtable)table.Clone();
                        foreach (DictionaryEntry e in table)
                        {
                            var item = ClonePsValue(e.Value);
                            if (!ReferenceEquals(e.Value, item)) copy[e.Key] = item;
                        }
                        return copy;
                    }
                case OrderedDictionary ordered:
                    {
                        var copy = new OrderedDictionary(ordered.Count, StringComparer.OrdinalIgnoreCase);
                        foreach (DictionaryEntry e in ordered) copy.Add(e.Key, ClonePsValue(e.Value));
                        return copy;
                    }
                case HashSet<string> hs: return new HashSet<string>(hs, hs.Comparer);
                case HashSet<int> hi: return new HashSet<int>(hi, hi.Comparer);
                case List<string> ls: return new List<string>(ls);
                case List<byte> lb: return new List<byte>(lb);
                case List<object> lo:
                    {
                        var copy = new List<object>(lo.Count);
                        foreach (var item in lo) copy.Add(ClonePsValue(item));
                        return copy;
                    }
                case object[] arr:
                    {
                        var copy = (object[])arr.Clone();
                        for (int i = 0; i < arr.Length; i++) copy[i] = ClonePsValue(arr[i]);
                        return copy;
                    }
                case Array a: return a.Clone();
                default: return value;
            }
        }

        private static int[] DeduplicateInts(int[] source)
        {
            var list = new List<int>(source.Length);
            for (int i = 0; i < source.Length; i++)
            {
                if (!list.Contains(source[i])) list.Add(source[i]);
            }
            return list.ToArray();
        }

        private static string[] ToArray(HashSet<string> set)
        {
            if (set.Count == 0) return Array.Empty<string>();
            var arr = new string[set.Count];
            set.CopyTo(arr);
            return arr;
        }

        // --- Import/Export between PowerShell $State and VmState ---

        private static StaticConfig BuildStaticConfig(
            PSObject psState,
            NsisCommandTable table,
            int watchdogMultiplier,
            int maxBranchPaths,
            int maxBranchDepth,
            int maxVirtualFileBytes)
        {
            var versionInfo = PSObject.AsPSObject(psState.Properties["VersionInfo"]?.Value);
            bool unicode = Convert.ToBoolean(versionInfo?.Properties["Unicode"]?.Value ?? false);
            bool isV3 = Convert.ToBoolean(versionInfo?.Properties["IsV3"]?.Value ?? false);
            string type = versionInfo?.Properties["Type"]?.Value?.ToString() ?? string.Empty;
            string stringRoute = versionInfo?.Properties["StringRoute"]?.Value?.ToString();
            if (string.IsNullOrEmpty(stringRoute))
            {
                if (unicode && type.StartsWith("Park", StringComparison.OrdinalIgnoreCase)) stringRoute = "park-unicode";
                else if (isV3) stringRoute = unicode ? "nsis3-unicode" : "nsis3-ansi";
                else stringRoute = "nsis2-ansi";
            }

            int firstControl;
            bool legacyOrder;
            bool contiguousNumber = false;
            switch (stringRoute)
            {
                case "nsis2-ansi": firstControl = 252; legacyOrder = true; break;
                case "park-unicode": firstControl = 0xE000; legacyOrder = true; contiguousNumber = true; break;
                case "nsis3-ansi":
                case "nsis3-unicode": firstControl = 1; legacyOrder = false; break;
                default: throw new ArgumentException("Unknown NSIS string layout: " + stringRoute);
            }

            string varRoute = versionInfo?.Properties["VariableRoute"]?.Value?.ToString();
            if (string.IsNullOrWhiteSpace(varRoute)) varRoute = "current";
            int? exePathVar, exeFileVar, savedOutDirVar;
            int clickVar;
            switch (varRoute)
            {
                case "legacy-200": exePathVar = null; exeFileVar = null; savedOutDirVar = null; clickVar = 28; break;
                case "legacy-225": exePathVar = null; exeFileVar = null; savedOutDirVar = 29; clickVar = 28; break;
                default: exePathVar = 27; exeFileVar = 28; savedOutDirVar = 31; clickVar = 30; break;
            }

            var stringsBlock = psState.Properties["StringsBlock"]?.Value as byte[] ?? Array.Empty<byte>();
            Encoding ansi = psState.Properties["AnsiEncoding"]?.Value as Encoding;
            if (ansi == null)
            {
                Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
                ansi = Encoding.GetEncoding(1252);
            }

            int langId = 1033;
            int[] langOffsets = null;
            var langTable = psState.Properties["LanguageTable"]?.Value;
            if (langTable != null)
            {
                var ltPso = PSObject.AsPSObject(langTable);
                if (ltPso.Properties["LanguageId"]?.Value != null) langId = Convert.ToInt32(ltPso.Properties["LanguageId"].Value);
                if (ltPso.Properties["StringOffsets"]?.Value is int[] lo) langOffsets = lo;
                else if (ltPso.Properties["StringOffsets"]?.Value is Array loa)
                {
                    langOffsets = new int[loa.Length];
                    for (int i = 0; i < loa.Length; i++) langOffsets[i] = Convert.ToInt32(loa.GetValue(i));
                }
            }

            var env = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (psState.Properties["Environment"]?.Value is IDictionary envDict)
            {
                foreach (DictionaryEntry e in envDict) env[e.Key.ToString()] = e.Value?.ToString() ?? string.Empty;
            }

            string installerPath = psState.Properties["Path"]?.Value?.ToString() ?? string.Empty;
            int width = unicode ? 2 : 1;

            return new StaticConfig
            {
                Table = table,
                StringsBlock = stringsBlock,
                Unicode = unicode,
                Width = width,
                StringsEnd = stringsBlock.Length - (stringsBlock.Length % width),
                FirstControl = firstControl,
                LegacyOrder = legacyOrder,
                ContiguousNumber = contiguousNumber,
                AnsiEncoding = ansi,
                IsNsisBi = Convert.ToBoolean(versionInfo?.Properties["IsNsisBi"]?.Value ?? false),
                InstallerPath = installerPath,
                InstallerLeaf = string.IsNullOrEmpty(installerPath) ? string.Empty : Path.GetFileName(installerPath),
                ExePathVar = exePathVar,
                ExeFileVar = exeFileVar,
                SavedOutDirVar = savedOutDirVar,
                ClickVar = clickVar,
                LanguageId = langId,
                LanguageStringOffsets = langOffsets,
                TargetArchitecture = psState.Properties["TargetArchitecture"]?.Value?.ToString(),
                TargetScope = psState.Properties["TargetScope"]?.Value?.ToString(),
                RegistryPluginScopeVariables = psState.Properties["RegistryPluginScopeVariables"]?.Value as int[],
                Environment = env,
                FileSystemComplete = Convert.ToBoolean(psState.Properties["FileSystemComplete"]?.Value ?? false),
                WatchdogMultiplier = watchdogMultiplier,
                MaxBranchPaths = maxBranchPaths,
                MaxBranchDepth = maxBranchDepth,
                MaxVirtualFileBytes = maxVirtualFileBytes
            };
        }

        private static VmState ImportState(PSObject ps)
        {
            var s = new VmState();

            if (ps.Properties["Variables"]?.Value is IDictionary vars)
            {
                foreach (DictionaryEntry e in vars) s.Variables[Convert.ToInt32(e.Key)] = e.Value?.ToString() ?? string.Empty;
            }
            if (ps.Properties["UnknownVariables"]?.Value is IEnumerable unkVars)
            {
                foreach (var v in unkVars) s.UnknownVariables.Add(Convert.ToInt32(v));
            }
            if (ps.Properties["Registry"]?.Value is IDictionary reg)
            {
                foreach (DictionaryEntry r in reg)
                {
                    var keyMap = new Dictionary<string, Dictionary<string, string>>(StringComparer.OrdinalIgnoreCase);
                    if (r.Value is IDictionary kd)
                    {
                        foreach (DictionaryEntry k in kd)
                        {
                            var valMap = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                            if (k.Value is IDictionary vd)
                            {
                                foreach (DictionaryEntry v in vd) valMap[v.Key.ToString()] = v.Value?.ToString() ?? string.Empty;
                            }
                            keyMap[k.Key.ToString()] = valMap;
                        }
                    }
                    s.Registry[r.Key.ToString()] = keyMap;
                }
            }
            if (ps.Properties["RegistryWrites"]?.Value is IEnumerable rws)
            {
                foreach (var item in rws) s.RegistryWrites.Add(PSObject.AsPSObject(item));
            }
            if (ps.Properties["IniFiles"]?.Value is IDictionary ini)
            {
                foreach (DictionaryEntry f in ini)
                {
                    var secMap = new Dictionary<string, Dictionary<string, string>>(StringComparer.OrdinalIgnoreCase);
                    if (f.Value is IDictionary sd)
                    {
                        foreach (DictionaryEntry sec in sd)
                        {
                            var valMap = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                            if (sec.Value is IDictionary vd)
                            {
                                foreach (DictionaryEntry v in vd) valMap[v.Key.ToString()] = v.Value?.ToString() ?? string.Empty;
                            }
                            secMap[sec.Key.ToString()] = valMap;
                        }
                    }
                    s.IniFiles[f.Key.ToString()] = secMap;
                }
            }
            if (ps.Properties["IniWrites"]?.Value is IEnumerable iws) foreach (var item in iws) s.IniWrites.Add(PSObject.AsPSObject(item));
            if (ps.Properties["CreatedShortcuts"]?.Value is IEnumerable scs) foreach (var item in scs) s.CreatedShortcuts.Add(PSObject.AsPSObject(item));
            if (ps.Properties["ExecutedPayloads"]?.Value is IEnumerable eps) foreach (var item in eps) s.ExecutedPayloads.Add(PSObject.AsPSObject(item));
            if (ps.Properties["ConditionalExtractedFiles"]?.Value is IEnumerable cfs) foreach (var item in cfs) s.ConditionalExtractedFiles.Add(PSObject.AsPSObject(item));
            if (ps.Properties["Diagnostics"]?.Value is IEnumerable diags) foreach (var item in diags) s.Diagnostics.Add(item);
            if (ps.Properties["InformationalDiagnosticMessages"]?.Value is IEnumerable infs) foreach (var item in infs) s.InformationalDiagnosticMessages.Add(item?.ToString());
            if (ps.Properties["Stack"]?.Value is IEnumerable stk) foreach (var item in stk) s.Stack.Add(item == null ? null : item.ToString());
            if (ps.Properties["SystemVariableStack"]?.Value is IEnumerable svs)
            {
                foreach (var item in svs)
                {
                    if (item is string[] arr) s.SystemVariableStack.Add((string[])arr.Clone());
                }
            }
            if (ps.Properties["Directories"]?.Value is IEnumerable dirs) foreach (var d in dirs) if (d != null) s.Directories.Add(d.ToString());
            if (ps.Properties["Files"]?.Value is IEnumerable files) foreach (var f in files) if (f != null) s.Files.Add(f.ToString());
            if (ps.Properties["FileSystem"]?.Value is IDictionary fs)
            {
                foreach (DictionaryEntry e in fs)
                {
                    var pso = PSObject.AsPSObject(e.Value);
                    if (pso == null) continue;
                    s.FileSystem[e.Key.ToString()] = new VmVirtualFileRecord
                    {
                        Path = pso.Properties["Path"]?.Value?.ToString() ?? e.Key.ToString(),
                        Exists = Convert.ToBoolean(pso.Properties["Exists"]?.Value ?? false),
                        IsDirectory = Convert.ToBoolean(pso.Properties["IsDirectory"]?.Value ?? false),
                        Content = pso.Properties["Content"]?.Value,
                        FileVersion = pso.Properties["FileVersion"]?.Value?.ToString(),
                        ProductVersion = pso.Properties["ProductVersion"]?.Value?.ToString(),
                        LastWriteTimeHigh = Convert.ToUInt32(pso.Properties["LastWriteTimeHigh"]?.Value ?? 0u),
                        LastWriteTimeLow = Convert.ToUInt32(pso.Properties["LastWriteTimeLow"]?.Value ?? 0u)
                    };
                }
            }
            if (ps.Properties["UnknownFileSystemPredicates"]?.Value is IEnumerable ufsp) foreach (var v in ufsp) if (v != null) s.UnknownFileSystemPredicates.Add(v.ToString());
            if (ps.Properties["UnknownProcessPredicates"]?.Value is IEnumerable upp) foreach (var v in upp) if (v != null) s.UnknownProcessPredicates.Add(v.ToString());
            if (ps.Properties["FileHandles"]?.Value is IDictionary fhs)
            {
                foreach (DictionaryEntry e in fhs)
                {
                    var pso = PSObject.AsPSObject(e.Value);
                    var bytes = new List<byte>();
                    if (pso.Properties["Bytes"]?.Value is IEnumerable bEnum) foreach (var b in bEnum) bytes.Add(Convert.ToByte(b));
                    s.FileHandles[Convert.ToInt32(e.Key)] = new VmFileHandle
                    {
                        Id = Convert.ToInt32(pso.Properties["Id"]?.Value ?? e.Key),
                        Path = pso.Properties["Path"]?.Value?.ToString() ?? string.Empty,
                        Position = Convert.ToInt64(pso.Properties["Position"]?.Value ?? 0L),
                        Readable = Convert.ToBoolean(pso.Properties["Readable"]?.Value ?? false),
                        Writable = Convert.ToBoolean(pso.Properties["Writable"]?.Value ?? false),
                        Bytes = bytes
                    };
                }
            }
            s.NextFileHandle = Convert.ToInt32(ps.Properties["NextFileHandle"]?.Value ?? 1);
            s.NextTempFile = Convert.ToInt32(ps.Properties["NextTempFile"]?.Value ?? 1);
            if (ps.Properties["FindHandles"]?.Value is IDictionary fnhs)
            {
                foreach (DictionaryEntry e in fnhs)
                {
                    var pso = PSObject.AsPSObject(e.Value);
                    var matches = new List<VmVirtualFileRecord>();
                    if (pso.Properties["Matches"]?.Value is IEnumerable mEnum)
                    {
                        foreach (var mItem in mEnum)
                        {
                            var mp = PSObject.AsPSObject(mItem);
                            matches.Add(new VmVirtualFileRecord
                            {
                                Path = mp.Properties["Path"]?.Value?.ToString(),
                                Exists = Convert.ToBoolean(mp.Properties["Exists"]?.Value ?? true),
                                IsDirectory = Convert.ToBoolean(mp.Properties["IsDirectory"]?.Value ?? false),
                                Content = mp.Properties["Content"]?.Value,
                                FileVersion = mp.Properties["FileVersion"]?.Value?.ToString(),
                                ProductVersion = mp.Properties["ProductVersion"]?.Value?.ToString(),
                                LastWriteTimeHigh = Convert.ToUInt32(mp.Properties["LastWriteTimeHigh"]?.Value ?? 0u),
                                LastWriteTimeLow = Convert.ToUInt32(mp.Properties["LastWriteTimeLow"]?.Value ?? 0u)
                            });
                        }
                    }
                    s.FindHandles[Convert.ToInt32(e.Key)] = new VmFindHandle
                    {
                        Matches = matches.ToArray(),
                        Index = Convert.ToInt32(pso.Properties["Index"]?.Value ?? 0)
                    };
                }
            }
            s.NextFindHandle = Convert.ToInt32(ps.Properties["NextFindHandle"]?.Value ?? 1);
            if (ps.Properties["ExecFlags"]?.Value is IDictionary ef) foreach (DictionaryEntry e in ef) s.ExecFlags[Convert.ToInt32(e.Key)] = Convert.ToInt32(e.Value);
            if (ps.Properties["LastExecFlags"]?.Value is IDictionary lef) foreach (DictionaryEntry e in lef) s.LastExecFlags[Convert.ToInt32(e.Key)] = Convert.ToInt32(e.Value);
            if (ps.Properties["UnknownExecFlags"]?.Value is IEnumerable uef) foreach (var v in uef) s.UnknownExecFlags.Add(Convert.ToInt32(v));
            var cit = ps.Properties["CurrentInstallType"]?.Value;
            s.CurrentInstallType = cit == null ? (int?)null : Convert.ToInt32(cit);
            if (ps.Properties["InstallTypeNames"]?.Value is IDictionary itn) foreach (DictionaryEntry e in itn) s.InstallTypeNames[Convert.ToInt32(e.Key)] = e.Value?.ToString() ?? string.Empty;
            var suf = ps.Properties["StatusUpdateFlag"]?.Value;
            s.StatusUpdateFlag = suf == null ? (int?)null : Convert.ToInt32(suf);
            s.ShellVarContext = ps.Properties["ShellVarContext"]?.Value?.ToString();
            s.SawMachineToUserContextTransition = Convert.ToBoolean(ps.Properties["SawMachineToUserContextTransition"]?.Value ?? false);
            s.SawUserToMachineContextTransition = Convert.ToBoolean(ps.Properties["SawUserToMachineContextTransition"]?.Value ?? false);
            s.SawShellVarContextMachine = Convert.ToBoolean(ps.Properties["SawShellVarContextMachine"]?.Value ?? false);
            s.SawShellVarContextUser = Convert.ToBoolean(ps.Properties["SawShellVarContextUser"]?.Value ?? false);
            s.SawUacElevateCall = Convert.ToBoolean(ps.Properties["SawUacElevateCall"]?.Value ?? false);
            var uacElevProp = ps.Properties["IsUacElevated"];
            s.IsUacElevated = uacElevProp == null ? (bool?)false : (uacElevProp.Value == null ? (bool?)null : Convert.ToBoolean(uacElevProp.Value));
            var uacInnerProp = ps.Properties["IsUacInnerInstance"];
            s.IsUacInnerInstance = uacInnerProp == null ? (bool?)false : (uacInnerProp.Value == null ? (bool?)null : Convert.ToBoolean(uacInnerProp.Value));
            if (ps.Properties["ExecutedShellVarContextIndices"]?.Value is IEnumerable esvc) foreach (var v in esvc) s.ExecutedShellVarContextIndices.Add(Convert.ToInt32(v));
            s.HasUnknownControlFlow = Convert.ToBoolean(ps.Properties["HasUnknownControlFlow"]?.Value ?? false);
            if (ps.Properties["ConditionalReasons"]?.Value is IEnumerable crs) foreach (var v in crs) if (v != null) s.ConditionalReasons.Add(v.ToString());
            if (ps.Properties["UnsupportedOpcodes"]?.Value is IEnumerable uo) foreach (var v in uo) s.UnsupportedOpcodes.Add(Convert.ToInt32(v));
            if (ps.Properties["UnknownEnvironment"]?.Value is IEnumerable ue) foreach (var v in ue) if (v != null) s.UnknownEnvironment.Add(v.ToString());
            if (ps.Properties["BranchPredicates"]?.Value is IEnumerable bp) foreach (var v in bp) if (v != null) s.BranchPredicates.Add(v.ToString());
            s.ExploredBranchCount = Convert.ToInt32(ps.Properties["ExploredBranchCount"]?.Value ?? 0);
            s.TruncatedBranchCount = Convert.ToInt32(ps.Properties["TruncatedBranchCount"]?.Value ?? 0);
            s.CommandLine = ps.Properties["CommandLine"]?.Value?.ToString() ?? string.Empty;

            object rawSections = ps.Properties["Sections"]?.Value;
            if (rawSections != null && !ReferenceEquals(rawSections, System.Management.Automation.Internal.AutomationNull.Value))
            {
                void AddSectionObj(object secObj)
                {
                    if (secObj == null) return;
                    var sp = PSObject.AsPSObject(secObj);
                    s.Sections.Add(new VmSection
                    {
                        Index = Convert.ToInt32(sp.Properties["Index"]?.Value ?? 0),
                        NameOffset = Convert.ToInt32(sp.Properties["NameOffset"]?.Value ?? 0),
                        InstallTypes = Convert.ToInt32(sp.Properties["InstallTypes"]?.Value ?? 0),
                        Flags = Convert.ToInt32(sp.Properties["Flags"]?.Value ?? 0),
                        CodeOffset = Convert.ToInt32(sp.Properties["CodeOffset"]?.Value ?? -1),
                        CodeSize = Convert.ToInt32(sp.Properties["CodeSize"]?.Value ?? 0),
                        SizeKb = Convert.ToInt32(sp.Properties["SizeKb"]?.Value ?? 0)
                    });
                }

                if (rawSections is IEnumerable secs && rawSections is not string)
                {
                    foreach (var secObj in secs) AddSectionObj(secObj);
                }
                else
                {
                    AddSectionObj(rawSections);
                }
            }

            if (ps.Properties["Metadata"]?.Value is IDictionary meta)
            {
                foreach (DictionaryEntry e in meta) s.Metadata.Add(e.Key, e.Value);
            }

            return s;
        }

        private static PSObject ExportVirtualFileRecord(VmVirtualFileRecord r)
        {
            var pso = new PSObject();
            pso.Properties.Add(new PSNoteProperty("Path", r.Path));
            pso.Properties.Add(new PSNoteProperty("Exists", r.Exists));
            pso.Properties.Add(new PSNoteProperty("IsDirectory", r.IsDirectory));
            pso.Properties.Add(new PSNoteProperty("Content", r.Content));
            pso.Properties.Add(new PSNoteProperty("FileVersion", r.FileVersion));
            pso.Properties.Add(new PSNoteProperty("ProductVersion", r.ProductVersion));
            pso.Properties.Add(new PSNoteProperty("LastWriteTimeHigh", r.LastWriteTimeHigh));
            pso.Properties.Add(new PSNoteProperty("LastWriteTimeLow", r.LastWriteTimeLow));
            return pso;
        }

        private static void SetOrAddProperty(PSObject target, string name, object value)
        {
            var prop = target.Properties[name];
            if (prop != null) prop.Value = value;
            else target.Properties.Add(new PSNoteProperty(name, value));
        }

        private static void ExportState(PSObject ps, VmState s)
        {
            var vars = new Hashtable(s.Variables.Count);
            foreach (var kv in s.Variables) vars[kv.Key] = kv.Value;
            SetOrAddProperty(ps, "Variables", vars);

            if (ps.Properties["UnknownVariables"]?.Value is HashSet<int> uv) { uv.Clear(); foreach (int i in s.UnknownVariables) uv.Add(i); }
            else SetOrAddProperty(ps, "UnknownVariables", s.UnknownVariables);

            var reg = new Hashtable(s.Registry.Count, StringComparer.OrdinalIgnoreCase);
            foreach (var r in s.Registry)
            {
                var km = new Hashtable(r.Value.Count, StringComparer.OrdinalIgnoreCase);
                foreach (var k in r.Value)
                {
                    var vm = new Hashtable(k.Value.Count, StringComparer.OrdinalIgnoreCase);
                    foreach (var v in k.Value) vm[v.Key] = v.Value;
                    km[k.Key] = vm;
                }
                reg[r.Key] = km;
            }
            SetOrAddProperty(ps, "Registry", reg);

            var rws = new List<object>(s.RegistryWrites.Count);
            foreach (var item in s.RegistryWrites) rws.Add(item);
            SetOrAddProperty(ps, "RegistryWrites", rws);

            var ini = new Hashtable(s.IniFiles.Count, StringComparer.OrdinalIgnoreCase);
            foreach (var f in s.IniFiles)
            {
                var sm = new Hashtable(f.Value.Count, StringComparer.OrdinalIgnoreCase);
                foreach (var sec in f.Value)
                {
                    var vm = new Hashtable(sec.Value.Count, StringComparer.OrdinalIgnoreCase);
                    foreach (var v in sec.Value) vm[v.Key] = v.Value;
                    sm[sec.Key] = vm;
                }
                ini[f.Key] = sm;
            }
            SetOrAddProperty(ps, "IniFiles", ini);

            var iws = new List<object>(s.IniWrites.Count);
            foreach (var item in s.IniWrites) iws.Add(item);
            SetOrAddProperty(ps, "IniWrites", iws);

            var scs = new List<object>(s.CreatedShortcuts.Count);
            foreach (var item in s.CreatedShortcuts) scs.Add(item);
            SetOrAddProperty(ps, "CreatedShortcuts", scs);

            var eps = new List<object>(s.ExecutedPayloads.Count);
            foreach (var item in s.ExecutedPayloads) eps.Add(item);
            SetOrAddProperty(ps, "ExecutedPayloads", eps);

            var cfs = new List<object>(s.ConditionalExtractedFiles.Count);
            foreach (var item in s.ConditionalExtractedFiles) cfs.Add(item);
            SetOrAddProperty(ps, "ConditionalExtractedFiles", cfs);

            SetOrAddProperty(ps, "Diagnostics", s.Diagnostics);
            SetOrAddProperty(ps, "InformationalDiagnosticMessages", s.InformationalDiagnosticMessages);
            SetOrAddProperty(ps, "Stack", s.Stack);

            var svs = new List<object>(s.SystemVariableStack.Count);
            foreach (var snap in s.SystemVariableStack) svs.Add(snap);
            SetOrAddProperty(ps, "SystemVariableStack", svs);

            SetOrAddProperty(ps, "Directories", s.Directories);
            SetOrAddProperty(ps, "Files", s.Files);

            var fs = new Hashtable(s.FileSystem.Count, StringComparer.OrdinalIgnoreCase);
            foreach (var kv in s.FileSystem) fs[kv.Key] = ExportVirtualFileRecord(kv.Value);
            SetOrAddProperty(ps, "FileSystem", fs);

            SetOrAddProperty(ps, "UnknownFileSystemPredicates", s.UnknownFileSystemPredicates);
            SetOrAddProperty(ps, "UnknownProcessPredicates", s.UnknownProcessPredicates);

            var fhs = new Hashtable(s.FileHandles.Count);
            foreach (var kv in s.FileHandles)
            {
                var pso = new PSObject();
                pso.Properties.Add(new PSNoteProperty("Id", kv.Value.Id));
                pso.Properties.Add(new PSNoteProperty("Path", kv.Value.Path));
                pso.Properties.Add(new PSNoteProperty("Position", kv.Value.Position));
                pso.Properties.Add(new PSNoteProperty("Readable", kv.Value.Readable));
                pso.Properties.Add(new PSNoteProperty("Writable", kv.Value.Writable));
                pso.Properties.Add(new PSNoteProperty("Bytes", kv.Value.Bytes));
                fhs[kv.Key] = pso;
            }
            SetOrAddProperty(ps, "FileHandles", fhs);
            SetOrAddProperty(ps, "NextFileHandle", s.NextFileHandle);
            SetOrAddProperty(ps, "NextTempFile", s.NextTempFile);

            var fnhs = new Hashtable(s.FindHandles.Count);
            foreach (var kv in s.FindHandles)
            {
                var matches = new PSObject[kv.Value.Matches.Length];
                for (int i = 0; i < matches.Length; i++) matches[i] = ExportVirtualFileRecord(kv.Value.Matches[i]);
                var pso = new PSObject();
                pso.Properties.Add(new PSNoteProperty("Matches", matches));
                pso.Properties.Add(new PSNoteProperty("Index", kv.Value.Index));
                fnhs[kv.Key] = pso;
            }
            SetOrAddProperty(ps, "FindHandles", fnhs);
            SetOrAddProperty(ps, "NextFindHandle", s.NextFindHandle);

            var ef = new Hashtable(s.ExecFlags.Count);
            foreach (var kv in s.ExecFlags) ef[kv.Key] = kv.Value;
            SetOrAddProperty(ps, "ExecFlags", ef);

            var lef = new Hashtable(s.LastExecFlags.Count);
            foreach (var kv in s.LastExecFlags) lef[kv.Key] = kv.Value;
            SetOrAddProperty(ps, "LastExecFlags", lef);

            SetOrAddProperty(ps, "UnknownExecFlags", s.UnknownExecFlags);
            SetOrAddProperty(ps, "CurrentInstallType", s.CurrentInstallType);

            var itn = new Hashtable(s.InstallTypeNames.Count);
            foreach (var kv in s.InstallTypeNames) itn[kv.Key] = kv.Value;
            SetOrAddProperty(ps, "InstallTypeNames", itn);

            SetOrAddProperty(ps, "StatusUpdateFlag", s.StatusUpdateFlag);
            SetOrAddProperty(ps, "ShellVarContext", s.ShellVarContext);
            SetOrAddProperty(ps, "SawMachineToUserContextTransition", s.SawMachineToUserContextTransition);
            SetOrAddProperty(ps, "SawUserToMachineContextTransition", s.SawUserToMachineContextTransition);
            SetOrAddProperty(ps, "SawShellVarContextMachine", s.SawShellVarContextMachine);
            SetOrAddProperty(ps, "SawShellVarContextUser", s.SawShellVarContextUser);
            SetOrAddProperty(ps, "SawUacElevateCall", s.SawUacElevateCall);
            SetOrAddProperty(ps, "IsUacElevated", s.IsUacElevated);
            SetOrAddProperty(ps, "IsUacInnerInstance", s.IsUacInnerInstance);
            SetOrAddProperty(ps, "ExecutedShellVarContextIndices", s.ExecutedShellVarContextIndices);
            SetOrAddProperty(ps, "HasUnknownControlFlow", s.HasUnknownControlFlow);
            SetOrAddProperty(ps, "ConditionalReasons", s.ConditionalReasons);
            SetOrAddProperty(ps, "UnsupportedOpcodes", s.UnsupportedOpcodes);
            SetOrAddProperty(ps, "UnknownEnvironment", s.UnknownEnvironment);
            SetOrAddProperty(ps, "BranchPredicates", s.BranchPredicates);
            SetOrAddProperty(ps, "ExploredBranchCount", s.ExploredBranchCount);
            SetOrAddProperty(ps, "TruncatedBranchCount", s.TruncatedBranchCount);

            object exportedSections = ps.Properties["Sections"]?.Value;
            if (exportedSections != null && ReferenceEquals(exportedSections, System.Management.Automation.Internal.AutomationNull.Value))
            {
                exportedSections = null;
            }
            if (exportedSections is IList psSections && psSections.Count == s.Sections.Count)
            {
                for (int i = 0; i < s.Sections.Count; i++)
                {
                    var sp = PSObject.AsPSObject(psSections[i]);
                    var sec = s.Sections[i];
                    SetOrAddProperty(sp, "NameOffset", sec.NameOffset);
                    SetOrAddProperty(sp, "InstallTypes", sec.InstallTypes);
                    SetOrAddProperty(sp, "Flags", sec.Flags);
                    SetOrAddProperty(sp, "SizeKb", sec.SizeKb);
                }
            }
            else if (exportedSections != null && exportedSections is not IEnumerable && s.Sections.Count == 1)
            {
                var sp = PSObject.AsPSObject(exportedSections);
                var sec = s.Sections[0];
                SetOrAddProperty(sp, "NameOffset", sec.NameOffset);
                SetOrAddProperty(sp, "InstallTypes", sec.InstallTypes);
                SetOrAddProperty(sp, "Flags", sec.Flags);
                SetOrAddProperty(sp, "SizeKb", sec.SizeKb);
            }

            if (ps.Properties["Metadata"]?.Value is IDictionary psMeta)
            {
                foreach (DictionaryEntry e in s.Metadata) psMeta[e.Key] = e.Value;
            }
            else
            {
                SetOrAddProperty(ps, "Metadata", s.Metadata);
            }
        }
    }
}
