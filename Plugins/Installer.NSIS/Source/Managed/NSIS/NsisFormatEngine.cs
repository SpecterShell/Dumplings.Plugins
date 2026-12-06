// SPDX-License-Identifier: GPL-3.0-or-later
using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Management.Automation;
using System.Text;
using System.Text.RegularExpressions;

namespace Dumplings.InstallerParsers.NSIS
{
    /// <summary>Compact contiguous storage for decoded NSIS command records.</summary>
    public sealed class NsisCommandTable
    {
        public const int OpcodeExtractFile = 20;
        public const int OpcodeExtractStubFile = 1000;
        public const int OpcodeVerifyExternalFile = 1001;

        public int Count { get; }
        public int Words { get; }
        public bool IsNsisBi { get; }
        public int[] Data { get; }
        public int[] LayoutOpcodes { get; }
        public int[] Opcodes { get; }

        private PSObject[] _materialized;

        private NsisCommandTable(int count, int words, bool isNsisBi, int[] data, int[] layoutOpcodes, int[] opcodes)
        {
            Count = count;
            Words = words;
            IsNsisBi = isNsisBi;
            Data = data;
            LayoutOpcodes = layoutOpcodes;
            Opcodes = opcodes;
        }

        public static int ConvertFromNsisBiOpcode(uint opcode)
        {
            if (opcode <= OpcodeExtractFile) return (int)opcode;
            if (opcode == OpcodeExtractFile + 1) return OpcodeExtractStubFile;
            if (opcode == OpcodeExtractFile + 2) return OpcodeVerifyExternalFile;
            return (int)opcode - 2;
        }

        public static NsisCommandTable Decode(byte[] entryBlock, int count, int words, bool isNsisBi, bool hasNsisBiExternalOpcodes)
        {
            if (entryBlock == null) throw new ArgumentNullException(nameof(entryBlock));
            if (words != 7 && words != 9) throw new ArgumentOutOfRangeException(nameof(words));
            int width = words * sizeof(int);
            if (count < 0 || count > entryBlock.Length / width) throw new ArgumentOutOfRangeException(nameof(count));

            var data = count == 0 ? Array.Empty<int>() : new int[count * words];
            if (count > 0) Buffer.BlockCopy(entryBlock, 0, data, 0, count * width);

            var layoutOpcodes = count == 0 ? Array.Empty<int>() : new int[count];
            var opcodes = count == 0 ? Array.Empty<int>() : new int[count];
            bool shiftBi = isNsisBi && hasNsisBiExternalOpcodes;

            for (int i = 0; i < count; i++)
            {
                uint rawOpcode = (uint)data[i * words];
                if (rawOpcode > int.MaxValue)
                {
                    throw new OverflowException($"Cannot convert value \"{rawOpcode}\" to type \"System.Int32\".");
                }
                int layout = shiftBi ? ConvertFromNsisBiOpcode(rawOpcode) : (int)rawOpcode;
                layoutOpcodes[i] = layout;
                opcodes[i] = layout;
            }

            return new NsisCommandTable(count, words, isNsisBi, data, layoutOpcodes, opcodes);
        }

        public static NsisCommandTable FromEntries(object[] entries, bool isNsisBi)
        {
            if (entries == null || entries.Length == 0)
            {
                return new NsisCommandTable(0, isNsisBi ? 9 : 7, isNsisBi, Array.Empty<int>(), Array.Empty<int>(), Array.Empty<int>());
            }

            int words = isNsisBi ? 9 : 7;
            // Check whether synthetic entries carry 9 words even when isNsisBi wasn't passed.
            for (int i = 0; i < entries.Length; i++)
            {
                var pso = PSObject.AsPSObject(entries[i]);
                if (pso?.Properties["Values"]?.Value is int[] vals && vals.Length > words) words = vals.Length;
                else if (pso?.Properties["Raw"]?.Value is uint[] raw && raw.Length > words) words = raw.Length;
            }
            if (words < 7) words = 7;

            int count = entries.Length;
            var data = new int[count * words];
            var layoutOpcodes = new int[count];
            var opcodes = new int[count];

            for (int i = 0; i < count; i++)
            {
                var pso = PSObject.AsPSObject(entries[i]);
                int baseOffset = i * words;
                int opcode = 0;
                uint rawOpcode = 0;
                int layoutOpcode = 0;
                bool hasLayout = false;
                bool hasRawOpcode = false;

                var opcodeProp = pso.Properties["Opcode"];
                if (opcodeProp != null && opcodeProp.Value != null)
                {
                    opcode = opcodeProp.Value is uint uOp ? unchecked((int)uOp) : Convert.ToInt32(opcodeProp.Value);
                }

                var rawProp = pso.Properties["Raw"]?.Value;
                var valuesProp = pso.Properties["Values"]?.Value;

                if (valuesProp is int[] intValues)
                {
                    int copyLen = Math.Min(intValues.Length, words);
                    Array.Copy(intValues, 0, data, baseOffset, copyLen);
                }
                else if (valuesProp is Array arrValues)
                {
                    int copyLen = Math.Min(arrValues.Length, words);
                    for (int k = 0; k < copyLen; k++)
                    {
                        object v = arrValues.GetValue(k);
                        data[baseOffset + k] = v is uint uv ? unchecked((int)uv) : Convert.ToInt32(v);
                    }
                }
                else if (rawProp is uint[] uintRaw)
                {
                    int copyLen = Math.Min(uintRaw.Length, words);
                    for (int k = 0; k < copyLen; k++) data[baseOffset + k] = unchecked((int)uintRaw[k]);
                }
                else if (rawProp is Array arrRaw)
                {
                    int copyLen = Math.Min(arrRaw.Length, words);
                    for (int k = 0; k < copyLen; k++) data[baseOffset + k] = unchecked((int)Convert.ToUInt32(arrRaw.GetValue(k)));
                }

                // Prefer Raw[] when Values[] was not provided or when Raw[k] differs in tests.
                if (rawProp is uint[] rawArr && valuesProp == null)
                {
                    int copyLen = Math.Min(rawArr.Length, words);
                    for (int k = 0; k < copyLen; k++) data[baseOffset + k] = unchecked((int)rawArr[k]);
                }

                var rawOpcodeProp = pso.Properties["RawOpcode"];
                if (rawOpcodeProp != null && rawOpcodeProp.Value != null)
                {
                    rawOpcode = rawOpcodeProp.Value is int iRaw ? unchecked((uint)iRaw) : Convert.ToUInt32(rawOpcodeProp.Value);
                    hasRawOpcode = true;
                }
                else
                {
                    rawOpcode = unchecked((uint)data[baseOffset]);
                }

                var layoutProp = pso.Properties["LayoutOpcode"];
                if (layoutProp != null && layoutProp.Value != null)
                {
                    layoutOpcode = layoutProp.Value is uint uLayout ? unchecked((int)uLayout) : Convert.ToInt32(layoutProp.Value);
                    hasLayout = true;
                }

                if (hasRawOpcode && data[baseOffset] == 0 && rawOpcode != 0)
                {
                    data[baseOffset] = unchecked((int)rawOpcode);
                }

                layoutOpcodes[i] = hasLayout ? layoutOpcode : opcode;
                opcodes[i] = opcode;
            }

            return new NsisCommandTable(count, words, isNsisBi, data, layoutOpcodes, opcodes);
        }

        public PSObject[] MaterializeEntries(bool cache = true)
        {
            if (cache && _materialized != null) return _materialized;
            var entries = new PSObject[Count];
            int width = Words * sizeof(int);
            for (int i = 0; i < Count; i++)
            {
                var raw = new uint[Words];
                var values = new int[Words];
                int baseOffset = i * Words;
                Buffer.BlockCopy(Data, baseOffset * sizeof(int), raw, 0, width);
                Buffer.BlockCopy(Data, baseOffset * sizeof(int), values, 0, width);
                var record = new PSObject();
                record.Properties.Add(new PSNoteProperty("Opcode", Opcodes[i]));
                record.Properties.Add(new PSNoteProperty("RawOpcode", raw[0]));
                record.Properties.Add(new PSNoteProperty("LayoutOpcode", LayoutOpcodes[i]));
                record.Properties.Add(new PSNoteProperty("Raw", raw));
                record.Properties.Add(new PSNoteProperty("Values", values));
                entries[i] = record;
            }
            if (cache) _materialized = entries;
            return entries;
        }

        public PSObject GetEntryObject(int index)
        {
            if (_materialized != null) return _materialized[index];
            var raw = new uint[Words];
            var values = new int[Words];
            int width = Words * sizeof(int);
            Buffer.BlockCopy(Data, index * width, raw, 0, width);
            Buffer.BlockCopy(Data, index * width, values, 0, width);
            var record = new PSObject();
            record.Properties.Add(new PSNoteProperty("Opcode", Opcodes[index]));
            record.Properties.Add(new PSNoteProperty("RawOpcode", raw[0]));
            record.Properties.Add(new PSNoteProperty("LayoutOpcode", LayoutOpcodes[index]));
            record.Properties.Add(new PSNoteProperty("Raw", raw));
            record.Properties.Add(new PSNoteProperty("Values", values));
            return record;
        }

        public void SyncMaterializedOpcodes()
        {
            if (_materialized == null) return;
            for (int i = 0; i < Count; i++)
            {
                _materialized[i].Properties["Opcode"].Value = Opcodes[i];
            }
        }

        public int[] FindIndicesByOpcode(int opcode)
        {
            var matches = new List<int>();
            for (int i = 0; i < Count; i++)
            {
                if (Opcodes[i] == opcode) matches.Add(i);
            }
            return matches.ToArray();
        }

        public int FindPreviousAssignVarIndex(int beforeIndex, int variableIndex)
        {
            int start = Math.Min(beforeIndex - 1, Count - 1);
            for (int i = start; i >= 0; i--)
            {
                if (Opcodes[i] == 25 && Math.Abs(Data[i * Words + 1]) == variableIndex) return i;
            }
            return -1;
        }
    }

    /// <summary>Managed format scoring, opcode normalization, payload enumeration, and static detection for NSIS.</summary>
    public static class NsisFormatEngine
    {
        private const int OpcodeCreateDir = 11;
        private const int OpcodeExtractFile = 20;
        private const int OpcodeAssignVar = 25;
        private const int OpcodeGetDlgItem = 35;
        private const int OpcodeRegisterDll = 44;
        private const int OpcodeDeleteReg = 50;
        private const int OpcodeWriteReg = 51;
        private const int OpcodeFileSeek = 58;
        private const int OpcodeWriteUninstaller = 62;
        private const int OpcodeSectionSet = 63;
        private const int OpcodeInstallTypeSet = 64;
        private const int OpcodeGetOsInfo = 65;
        private const int OpcodeReserved = 66;
        private const int OpcodeLockWindow = 67;
        private const int OpcodeFileWriteUtf16 = 68;
        private const int OpcodeFileReadUtf16 = 69;
        private const int OpcodeLog = 70;
        private const int OpcodeFindProc = 71;
        private const int OpcodeGetFontVersion = 72;
        private const int OpcodeGetFontName = 73;
        private const int OpcodeExtractStubFile = 1000;
        private const int OpcodeVerifyExternalFile = 1001;

        private const int PredefinedVarInstDir = 21;
        private const int PredefinedVarOutDir = 22;

        private static readonly int[] CommandParameterCounts =
        {
            0, 0, 1, 1, 0, 2, 6, 1, 0, 2, 2, 3, 3, 4, 4, 2,
            4, 3, 2, 2, 6, 2, 6, 2, 2, 4, 5, 3, 6, 4, 4, 6,
            5, 6, 3, 3, 2, 4, 5, 4, 6, 3, 3, 4, 6, 6, 4, 1,
            5, 4, 5, 6, 5, 5, 1, 4, 3, 4, 4, 1, 2, 3, 4, 5,
            4, 6, 2, 1, 4, 4, 2, 2, 2, 2
        };

        private static readonly string[] SymbolicShellStrings =
        {
            "DESKTOP", "INTERNET", "SMPROGRAMS", "CONTROLS", "PRINTERS", "DOCUMENTS",
            "FAVORITES", "SMSTARTUP", "RECENT", "SENDTO", "BITBUCKET", "STARTMENU",
            null, "MUSIC", "VIDEOS", null, "DESKTOP", "DRIVES", "NETWORK", "NETHOOD",
            "FONTS", "TEMPLATES", "STARTMENU", "SMPROGRAMS", "SMSTARTUP", "DESKTOP",
            "APPDATA", "PRINTHOOD", "LOCALAPPDATA", "ALTSTARTUP", "ALTSTARTUP",
            "FAVORITES", "INTERNET_CACHE", "COOKIES", "HISTORY", "APPDATA", "WINDIR",
            "SYSDIR", "PROGRAM_FILES", "PICTURES", "PROFILE", "SYSTEMX86",
            "PROGRAM_FILESX86", "PROGRAM_FILES_COMMON", "PROGRAM_FILES_COMMONX8",
            "TEMPLATES", "DOCUMENTS", "ADMINTOOLS", "ADMINTOOLS", "CONNECTIONS",
            null, null, null, "MUSIC", "PICTURES", "VIDEOS", "RESOURCES",
            "RESOURCES_LOCALIZED", "COMMON_OEM_LINKS", "CDBURN_AREA", null,
            "COMPUTERSNEARME"
        };

        private static readonly char[] InvalidPayloadNameChars = Path.GetInvalidFileNameChars();
        private static readonly Regex ReservedDeviceNameRegex = new Regex(
            @"^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex LiteralLeafSafeRegex = new Regex(
            @"^[A-Za-z0-9_-][A-Za-z0-9_. -]*(?<=[A-Za-z0-9_-])\z",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex AbsoluteArchivePathRegex = new Regex(
            @"^(?:\$(?:INSTDIR|EXEDIR|TEMP|PLUGINSDIR))(?=\\|$)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private static readonly Regex ElectronApp32Regex = new Regex(@"(^|[\\/])app-32\.(7z|zip)$|(^|[\\/])app-32$", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex ElectronApp64Regex = new Regex(@"(^|[\\/])app-64\.(7z|zip)$|(^|[\\/])app-64$", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex ElectronAppArm64Regex = new Regex(@"(^|[\\/])app-arm64\.(7z|zip)$|(^|[\\/])app-arm64$", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex ElectronPackageRegex = new Regex(@"(app-(?:32|64|arm64)(?:\.(?:7z|zip))?)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private static int ConvertFromParkOpcode(uint opcode, int fontCommandCount, bool logCmdIsEnabled, bool unicode)
        {
            int value = (int)opcode;
            if (value < OpcodeRegisterDll) return value;
            if (fontCommandCount >= 1)
            {
                if (value == OpcodeRegisterDll) return OpcodeGetFontVersion;
                value--;
            }
            if (fontCommandCount >= 2)
            {
                if (value == OpcodeRegisterDll) return OpcodeGetFontName;
                value--;
            }
            if (value < OpcodeFileSeek) return value;
            if (unicode)
            {
                if (value == OpcodeFileSeek) return OpcodeFileWriteUtf16;
                if (value == OpcodeFileSeek + 1) return OpcodeFileReadUtf16;
                value -= 2;
            }
            if (value >= OpcodeSectionSet && logCmdIsEnabled)
            {
                if (value == OpcodeSectionSet) return OpcodeLog;
                return value - 1;
            }
            if (value == OpcodeFileWriteUtf16) return OpcodeFindProc;
            return value;
        }

        private static string ResolveOpcodeRoute(string type, string explicitRoute)
        {
            if (!string.IsNullOrEmpty(explicitRoute)) return explicitRoute;
            return type switch
            {
                "Park1" => "park1",
                "Park2" => "park2",
                "Park3" => "park3",
                "NSIS2" => "official",
                "NSIS3" => "official",
                _ => throw new ArgumentException($"Unknown NSIS command layout '{type}'.", nameof(type))
            };
        }

        public static int NormalizeOpcode(uint opcode, string type, string opcodeRoute, bool logCmdIsEnabled, bool unicode, int[] stubOpcodeMap)
        {
            if (opcodeRoute == "stub-table")
            {
                if (stubOpcodeMap == null || opcode >= (uint)stubOpcodeMap.Length) return -1;
                return stubOpcodeMap[opcode];
            }
            if (opcode == OpcodeExtractStubFile || opcode == OpcodeVerifyExternalFile) return (int)opcode;

            string route = ResolveOpcodeRoute(type, opcodeRoute);
            switch (route)
            {
                case "official":
                    int val = (int)opcode;
                    if (!logCmdIsEnabled || val < OpcodeSectionSet) return val;
                    if (val == OpcodeSectionSet) return OpcodeLog;
                    return val - 1;
                case "park1":
                    return ConvertFromParkOpcode(opcode, 0, logCmdIsEnabled, unicode);
                case "park2":
                    return ConvertFromParkOpcode(opcode, 1, logCmdIsEnabled, unicode);
                case "park3":
                    return ConvertFromParkOpcode(opcode, 2, logCmdIsEnabled, unicode);
                default:
                    throw new ArgumentException($"NSIS opcode route '{route}' is not implemented.", nameof(opcodeRoute));
            }
        }

        private static Dictionary<uint, int> BuildOpcodeMap(NsisCommandTable table, string type, string opcodeRoute, bool logCmdIsEnabled, bool unicode, int[] stubOpcodeMap)
        {
            var map = new Dictionary<uint, int>(64);
            int[] layoutOpcodes = table.LayoutOpcodes;
            int count = table.Count;
            for (int i = 0; i < count; i++)
            {
                uint id = unchecked((uint)layoutOpcodes[i]);
                if (!map.ContainsKey(id))
                {
                    map.Add(id, NormalizeOpcode(id, type, opcodeRoute, logCmdIsEnabled, unicode, stubOpcodeMap));
                }
            }
            return map;
        }

        public static void ApplyOpcodeMap(NsisCommandTable table, string type, string opcodeRoute, bool logCmdIsEnabled, bool unicode, int[] stubOpcodeMap)
        {
            if (table == null || table.Count == 0) return;
            var map = BuildOpcodeMap(table, type, opcodeRoute, logCmdIsEnabled, unicode, stubOpcodeMap);
            int[] layoutOpcodes = table.LayoutOpcodes;
            int[] opcodes = table.Opcodes;
            int count = table.Count;
            for (int i = 0; i < count; i++)
            {
                opcodes[i] = map[unchecked((uint)layoutOpcodes[i])];
            }
            table.SyncMaterializedOpcodes();
        }

        public static string DetectParkWriteUninstallerGeneration(byte[] stringsBlock, NsisCommandTable table, bool unicode)
        {
            if (stringsBlock == null || table == null || table.Count == 0) return null;
            int charCount = unicode ? stringsBlock.Length / 2 : stringsBlock.Length;
            int maxInsertionCount = unicode ? 4 : 2;
            int insertionMask = 0;
            int[] data = table.Data;
            int[] layoutOpcodes = table.LayoutOpcodes;
            int words = table.Words;
            int count = table.Count;

            for (int i = 0; i < count; i++)
            {
                int rawOpcode = layoutOpcodes[i];
                if (rawOpcode < OpcodeWriteUninstaller || rawOpcode > OpcodeWriteUninstaller + maxInsertionCount) continue;
                int b = i * words;
                uint r1 = unchecked((uint)data[b + 1]);
                uint r4 = unchecked((uint)data[b + 4]);
                uint r5 = unchecked((uint)data[b + 5]);
                uint r6 = unchecked((uint)data[b + 6]);
                if (r5 != 0 || r6 != 0 || r1 <= 1 || r4 <= 1) continue;

                long primaryOffset = r1;
                long alternateOffset = r4;
                if (primaryOffset >= charCount || alternateOffset >= charCount) continue;

                if (unicode)
                {
                    long altByte = alternateOffset * 2;
                    if (altByte + 5 >= stringsBlock.Length) continue;
                    int altIdx = (int)altByte;
                    if (BinaryPrimitives.ReadUInt16LittleEndian(stringsBlock.AsSpan(altIdx, 2)) != 0xE001) continue;
                    if ((BinaryPrimitives.ReadUInt16LittleEndian(stringsBlock.AsSpan(altIdx + 2, 2)) & 0x7FFF) != PredefinedVarInstDir) continue;
                    if (BinaryPrimitives.ReadUInt16LittleEndian(stringsBlock.AsSpan(altIdx + 4, 2)) != '\\') continue;
                    alternateOffset += 3;
                }
                else
                {
                    int altIdx = (int)alternateOffset;
                    if (altIdx + 3 >= stringsBlock.Length) continue;
                    if (stringsBlock[altIdx] != 0xFD) continue;
                    int varIdx = (stringsBlock[altIdx + 1] & 0x7F) | ((stringsBlock[altIdx + 2] & 0x7F) << 7);
                    if (varIdx != PredefinedVarInstDir) continue;
                    if (stringsBlock[altIdx + 3] != (byte)'\\') continue;
                    alternateOffset += 4;
                }

                bool stringsEqual = true;
                int primaryChar = -1;
                while (primaryOffset < charCount && alternateOffset < charCount)
                {
                    int altChar;
                    if (unicode)
                    {
                        primaryChar = BinaryPrimitives.ReadUInt16LittleEndian(stringsBlock.AsSpan((int)(primaryOffset * 2), 2));
                        altChar = BinaryPrimitives.ReadUInt16LittleEndian(stringsBlock.AsSpan((int)(alternateOffset * 2), 2));
                    }
                    else
                    {
                        primaryChar = stringsBlock[(int)primaryOffset];
                        altChar = stringsBlock[(int)alternateOffset];
                    }
                    if (primaryChar != altChar) { stringsEqual = false; break; }
                    if (primaryChar == 0) break;
                    primaryOffset++;
                    alternateOffset++;
                }

                if (!stringsEqual || primaryChar != 0) continue;
                insertionMask |= 1 << (rawOpcode - OpcodeWriteUninstaller);
            }

            if (unicode)
            {
                if (insertionMask == (1 << 3)) return "Park2";
                if (insertionMask == (1 << 4)) return "Park3";
            }
            else
            {
                if (insertionMask == (1 << 1)) return "Park2";
                if (insertionMask == (1 << 2)) return "Park3";
            }
            return null;
        }

        public static bool TestLogCommandEvidence(NsisCommandTable table, string type, bool unicode, byte[] stringsBlock)
        {
            if (table == null || table.Count == 0) return false;
            int maxStringOffset = unicode ? stringsBlock.Length / 2 : stringsBlock.Length;
            var map = BuildOpcodeMap(table, type, null, true, unicode, null);
            int[] data = table.Data;
            int[] layoutOpcodes = table.LayoutOpcodes;
            int words = table.Words;
            int count = table.Count;
            bool found = false;

            for (int i = 0; i < count; i++)
            {
                int opcode = map[unchecked((uint)layoutOpcodes[i])];
                if (opcode != OpcodeLog) continue;
                int b = i * words;
                int mode = data[b + 1];
                if (mode != 0 && mode != 1) return false;
                if (mode == 0 && unchecked((uint)data[b + 2]) >= (uint)maxStringOffset) return false;
                if (data[b + 3] != 0 || data[b + 4] != 0 || data[b + 5] != 0 || data[b + 6] != 0) return false;
                found = true;
            }
            return found;
        }

        public static PSObject MeasureCommandLayoutCandidate(
            NsisCommandTable table,
            string type,
            bool unicode,
            bool logCmdIsEnabled,
            bool isNsisBi,
            bool hasStubProfile,
            string stubOpcodeRoute,
            int[] stubOpcodeMap,
            int maxExtensionRecordSamples)
        {
            int fatalInvalid = 0;
            int ignoredExtCount = 0;
            int capturedExtCount = 0;
            var ignoredExtList = new List<object>();
            int lockWindowSeenMask = 0; // bit 0 for value 0, bit 1 for value 1
            int fileWriteLockShapeCount = 0;

            string route = hasStubProfile ? stubOpcodeRoute : null;
            var map = BuildOpcodeMap(table, type, route, logCmdIsEnabled, unicode, stubOpcodeMap);

            int[] data = table.Data;
            int[] layoutOpcodes = table.LayoutOpcodes;
            int words = table.Words;
            int count = table.Count;
            int maxOperand = isNsisBi ? 8 : 6;
            if (maxOperand >= words) maxOperand = words - 1;
            bool isNsis3 = string.Equals(type, "NSIS3", StringComparison.OrdinalIgnoreCase);

            for (int i = 0; i < count; i++)
            {
                int layoutOpcode = layoutOpcodes[i];
                if (!hasStubProfile && (layoutOpcode == OpcodeExtractStubFile || layoutOpcode == OpcodeVerifyExternalFile))
                {
                    continue;
                }

                int opcode = map[unchecked((uint)layoutOpcode)];
                if (opcode < 0 || opcode >= CommandParameterCounts.Length)
                {
                    fatalInvalid++;
                    continue;
                }

                if (isNsis3)
                {
                    if (opcode == OpcodeReserved) { fatalInvalid++; continue; }
                }
                else if (opcode == OpcodeReserved || opcode == OpcodeGetOsInfo)
                {
                    fatalInvalid++;
                    continue;
                }

                int b = i * words;
                if (opcode == OpcodeInstallTypeSet)
                {
                    int operation = data[b + 3];
                    if (operation != 0 && operation != 1) { fatalInvalid++; continue; }
                }

                uint r1 = unchecked((uint)data[b + 1]);
                if (opcode == OpcodeLog && r1 != 0 && r1 != 1)
                {
                    fatalInvalid++;
                    continue;
                }

                if (opcode == OpcodeFileWriteUtf16)
                {
                    uint r3 = unchecked((uint)data[b + 3]);
                    if (r3 != 0 && r3 != 1) { fatalInvalid++; continue; }
                }

                if (hasStubProfile && opcode == OpcodeDeleteReg)
                {
                    uint r5 = unchecked((uint)data[b + 5]);
                    if (r5 != 0 && r5 != 1 && r5 != 3) { fatalInvalid++; continue; }
                }

                int lastNonZero = 0;
                for (int idx = maxOperand; idx >= 1; idx--)
                {
                    if (data[b + idx] != 0) { lastNonZero = idx; break; }
                }

                if (opcode == OpcodeFindProc && lastNonZero == 0)
                {
                    fatalInvalid++;
                    continue;
                }

                if (opcode == OpcodeLockWindow && r1 != 0 && r1 != 1)
                {
                    fatalInvalid++;
                    continue;
                }

                if ((opcode == OpcodeLockWindow || opcode == OpcodeFileWriteUtf16) && (r1 == 0 || r1 == 1) && lastNonZero <= 1)
                {
                    lockWindowSeenMask |= (1 << (int)r1);
                    if (opcode == OpcodeFileWriteUtf16) fileWriteLockShapeCount++;
                }

                int expectedOperandCount;
                if (isNsisBi && opcode == OpcodeExtractFile) expectedOperandCount = 8;
                else if (isNsisBi && opcode == OpcodeWriteReg) expectedOperandCount = 7;
                else if (isNsisBi && opcode == OpcodeWriteUninstaller) expectedOperandCount = 7;
                else expectedOperandCount = CommandParameterCounts[opcode];

                if (!isNsisBi && expectedOperandCount < lastNonZero)
                {
                    int extOperandsInEntry = 0;
                    for (int idx = expectedOperandCount + 1; idx <= maxOperand; idx++)
                    {
                        if (data[b + idx] != 0) extOperandsInEntry++;
                    }
                    ignoredExtCount += extOperandsInEntry;
                    if (ignoredExtList.Count < maxExtensionRecordSamples)
                    {
                        var operandIndices = new int[extOperandsInEntry];
                        int pos = 0;
                        for (int idx = expectedOperandCount + 1; idx <= maxOperand; idx++)
                        {
                            if (data[b + idx] != 0) operandIndices[pos++] = idx;
                        }
                        var sample = new PSObject();
                        sample.Properties.Add(new PSNoteProperty("EntryIndex", i));
                        sample.Properties.Add(new PSNoteProperty("RawOpcode", unchecked((uint)data[b])));
                        sample.Properties.Add(new PSNoteProperty("CanonicalOpcode", opcode));
                        sample.Properties.Add(new PSNoteProperty("ExpectedOperandCount", expectedOperandCount));
                        sample.Properties.Add(new PSNoteProperty("OperandIndexes", operandIndices));
                        ignoredExtList.Add(sample);
                        capturedExtCount += extOperandsInEntry;
                    }
                }
            }

            // Build deterministic sorted semantic signature: "id=mapped;..."
            var sortedKeys = new uint[map.Count];
            map.Keys.CopyTo(sortedKeys, 0);
            Array.Sort(sortedKeys);
            var sigBuilder = new StringBuilder(sortedKeys.Length * 8);
            for (int k = 0; k < sortedKeys.Length; k++)
            {
                if (k > 0) sigBuilder.Append(';');
                uint key = sortedKeys[k];
                sigBuilder.Append(key).Append('=').Append(map[key]);
            }

            var result = new PSObject();
            result.Properties.Add(new PSNoteProperty("FatalInvalidCommandCount", fatalInvalid));
            result.Properties.Add(new PSNoteProperty("IgnoredExtensionOperandCount", ignoredExtCount));
            result.Properties.Add(new PSNoteProperty("IgnoredExtensionOperands", ignoredExtList.ToArray()));
            result.Properties.Add(new PSNoteProperty("ExtensionOperandSampleTruncated", ignoredExtCount > capturedExtCount));
            result.Properties.Add(new PSNoteProperty("SemanticPenalty", lockWindowSeenMask == 3 ? fileWriteLockShapeCount : 0));
            result.Properties.Add(new PSNoteProperty("SemanticSignature", sigBuilder.ToString()));
            return result;
        }

        private static int GetAnsiVariableIndexAtStringOffset(byte[] stringsBlock, int offset)
        {
            if (offset < 0 || offset + 3 >= stringsBlock.Length) return -1;
            if (stringsBlock[offset] != 253 || stringsBlock[offset + 3] != 0) return -1;
            return (stringsBlock[offset + 1] & 0x7F) | ((stringsBlock[offset + 2] & 0x7F) << 7);
        }

        public static PSObject DetectLegacyVariableProfile(byte[] stringsBlock, NsisCommandTable table)
        {
            bool isLegacy225 = false;
            bool isLegacy200 = false;
            if (stringsBlock != null && table != null)
            {
                int[] data = table.Data;
                int[] layoutOpcodes = table.LayoutOpcodes;
                int words = table.Words;
                int count = table.Count;
                for (int i = 0; i < count; i++)
                {
                    int layout = layoutOpcodes[i];
                    int b = i * words;
                    if (layout == OpcodeGetDlgItem)
                    {
                        int dlgVar = GetAnsiVariableIndexAtStringOffset(stringsBlock, data[b + 2]);
                        if (dlgVar == 27)
                        {
                            isLegacy225 = true;
                            if (data[b + 1] == 29) { isLegacy200 = true; break; }
                        }
                    }
                    else if (layout == OpcodeAssignVar && data[b + 1] == 29 && data[b + 3] == 0 && data[b + 4] == 0)
                    {
                        int srcVar = GetAnsiVariableIndexAtStringOffset(stringsBlock, data[b + 2]);
                        if (srcVar == PredefinedVarOutDir) isLegacy225 = true;
                    }
                }
            }

            string route = isLegacy200 ? "legacy-200" : (isLegacy225 ? "legacy-225" : "current");
            var res = new PSObject();
            res.Properties.Add(new PSNoteProperty("VariableRoute", route));
            res.Properties.Add(new PSNoteProperty("IsLegacy200", isLegacy200));
            res.Properties.Add(new PSNoteProperty("IsLegacy225", isLegacy225));
            return res;
        }

        public static PSObject AnalyzeElectronBuilder(IEnumerable<string> files, string[] strings)
        {
            bool hasX86 = false;
            bool hasX64 = false;
            bool hasArm64 = false;
            var appPackageSet = new HashSet<string>(StringComparer.Ordinal);
            var appPackageList = new List<string>();
            bool hasUpdatedSwitch = false;
            bool hasDualScopeUi = false;

            void ScanValue(string value, bool isStringTable)
            {
                if (string.IsNullOrEmpty(value)) return;
                if (isStringTable)
                {
                    if (!hasUpdatedSwitch && string.Equals(value, "--updated", StringComparison.OrdinalIgnoreCase))
                    {
                        hasUpdatedSwitch = true;
                    }
                    if (!hasDualScopeUi &&
                        (value.IndexOf("make this software available to all users", StringComparison.OrdinalIgnoreCase) >= 0 ||
                         value.IndexOf("Fresh install for all users", StringComparison.OrdinalIgnoreCase) >= 0 ||
                         value.IndexOf("Fresh install for current user", StringComparison.OrdinalIgnoreCase) >= 0))
                    {
                        hasDualScopeUi = true;
                    }
                }

                // Fast pre-filter before running any regex: every pattern requires "app-" (case-insensitive).
                if (value.IndexOf("app-", StringComparison.OrdinalIgnoreCase) < 0) return;

                if (!hasX86 && ElectronApp32Regex.IsMatch(value)) hasX86 = true;
                if (!hasX64 && ElectronApp64Regex.IsMatch(value)) hasX64 = true;
                if (!hasArm64 && ElectronAppArm64Regex.IsMatch(value)) hasArm64 = true;

                var m = ElectronPackageRegex.Match(value);
                if (m.Success)
                {
                    string lower = m.Groups[1].Value.ToLowerInvariant();
                    if (appPackageSet.Add(lower)) appPackageList.Add(lower);
                }
            }

            if (files != null)
            {
                foreach (var f in files) ScanValue(f, false);
            }
            if (strings != null)
            {
                for (int i = 0; i < strings.Length; i++) ScanValue(strings[i], true);
            }

            var orderedArchs = new List<string>(3);
            if (hasArm64) orderedArchs.Add("arm64");
            if (hasX64) orderedArchs.Add("x64");
            if (hasX86) orderedArchs.Add("x86");

            var res = new PSObject();
            res.Properties.Add(new PSNoteProperty("Architectures", orderedArchs.ToArray()));
            res.Properties.Add(new PSNoteProperty("AppPackageFiles", appPackageList.ToArray()));
            res.Properties.Add(new PSNoteProperty("HasUpdatedSwitch", hasUpdatedSwitch));
            res.Properties.Add(new PSNoteProperty("HasDualScopeUi", hasDualScopeUi));
            return res;
        }

        // --- Symbolic string & payload collection (used by Expand-NSISInstaller) ---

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

        private static string ReadPlainLiteralAt(byte[] block, int offset, int width, int end, int firstControl, Encoding ansi)
        {
            if (offset < 0 || offset >= end / width) return null;
            int start = offset * width;
            int pos = start;
            bool unicode = width == 2;
            while (pos < end)
            {
                int ch = unicode ? BinaryPrimitives.ReadUInt16LittleEndian(block.AsSpan(pos, 2)) : block[pos];
                if (ch == 0) return DecodeLiteralSpan(block, start, pos - start, unicode, ansi);
                if ((uint)(ch - firstControl) < 4u) return null;
                pos += width;
            }
            return DecodeLiteralSpan(block, start, pos - start, unicode, ansi);
        }

        private static string ConvertToSymbolicVariable(int index, string variableRoute)
        {
            if (index < 10) return "$" + index;
            if (index < 20) return "$R" + (index - 10);
            int internalIdx = index - 20;
            switch (internalIdx)
            {
                case 0: return "$CMDLINE";
                case 1: return "$INSTDIR";
                case 2: return "$OUTDIR";
                case 3: return "$EXEDIR";
                case 4: return "$LANGUAGE";
                case 5: return "$TEMP";
                case 6: return "$PLUGINSDIR";
            }

            int hwndParent, click, customBase;
            int? exePath, exeFile, savedOutDir;
            switch (variableRoute)
            {
                case "legacy-200":
                    hwndParent = 27; click = 28; savedOutDir = null; exePath = null; exeFile = null; customBase = 29;
                    break;
                case "legacy-225":
                    hwndParent = 27; click = 28; savedOutDir = 29; exePath = null; exeFile = null; customBase = 30;
                    break;
                default:
                    hwndParent = 29; click = 30; savedOutDir = 31; exePath = 27; exeFile = 28; customBase = 32;
                    break;
            }

            if (exePath.HasValue && index == exePath.Value) return "$EXEPATH";
            if (exeFile.HasValue && index == exeFile.Value) return "$EXEFILE";
            if (index == hwndParent) return "$HWNDPARENT";
            if (index == click) return "$_CLICK";
            if (savedOutDir.HasValue && index == savedOutDir.Value) return "$_OUTDIR";
            return "$_" + (index - customBase) + "_";
        }

        private static string ReadSymbolicString(byte[] block, int relativeOffset, bool unicode, int firstControl, bool legacyOrder, bool contiguousNumber, Encoding ansi, string variableRoute, int depth)
        {
            if (depth >= 8) return "$_ERROR_STRING_RECURSION_";
            if (relativeOffset < 0) return "$(LSTR_" + Math.Abs(relativeOffset + 1) + ")";

            int width = unicode ? 2 : 1;
            if ((long)relativeOffset * width >= block.Length) return "$_ERROR_BAD_STRING_";

            int end = block.Length - (block.Length % width);
            int pos = relativeOffset * width;

            int Peek(int p) => p >= end ? 0 : (unicode ? BinaryPrimitives.ReadUInt16LittleEndian(block.AsSpan(p, 2)) : block[p]);

            int litStart = pos;
            while (true)
            {
                int ch = Peek(pos);
                if (ch == 0 || (uint)(ch - firstControl) < 4u) break;
                pos += width;
            }
            string firstLit = DecodeLiteralSpan(block, litStart, pos - litStart, unicode, ansi);
            int ctrlIndex = Peek(pos) - firstControl;
            if ((uint)ctrlIndex >= 4u) return firstLit;

            var sb = new StringBuilder(firstLit);
            while ((uint)ctrlIndex < 4u)
            {
                pos += width;
                int val = Peek(pos);
                if (val == 0) break;
                pos += width;

                // Kind mapping:
                // legacyOrder: 0=Skip, 1=Var, 2=Shell, 3=Lang
                // modernOrder: 0=Lang, 1=Shell, 2=Var, 3=Skip
                int kind = legacyOrder ? ctrlIndex : (3 - ctrlIndex);
                // Normalized kind: 0=Skip, 1=Var, 2=Shell, 3=Lang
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
                        sb.Append((char)payload);
                        break;
                    case 1: // Var
                        {
                            int num = contiguousNumber ? (payload & 0x7FFF) : ((payload & 0x7F) | ((payload & 0x7F00) >> 1));
                            sb.Append(ConvertToSymbolicVariable(num, variableRoute));
                            break;
                        }
                    case 2: // Shell
                        {
                            int idx1 = payload & 0xFF;
                            int idx2 = (payload >> 8) & 0xFF;
                            if ((idx1 & 0x80) != 0)
                            {
                                int strOff = idx1 & 0x3F;
                                string regName = ReadSymbolicString(block, strOff, unicode, firstControl, legacyOrder, contiguousNumber, ansi, variableRoute, depth + 1);
                                string suffix = (idx1 & 0x40) != 0 ? "64" : string.Empty;
                                if (regName == "ProgramFilesDir") sb.Append("$PROGRAMFILES").Append(suffix);
                                else if (regName == "CommonFilesDir") sb.Append("$COMMONFILES").Append(suffix);
                                else sb.Append("$_ERROR_UNSUPPORTED_VALUE_REGISTRY_(").Append(regName).Append(')');
                            }
                            else if (idx1 < SymbolicShellStrings.Length && SymbolicShellStrings[idx1] != null)
                            {
                                sb.Append('$').Append(SymbolicShellStrings[idx1]);
                            }
                            else if (idx2 < SymbolicShellStrings.Length && SymbolicShellStrings[idx2] != null)
                            {
                                sb.Append('$').Append(SymbolicShellStrings[idx2]);
                            }
                            else
                            {
                                sb.Append("$_ERROR_UNSUPPORTED_SHELL_[").Append(idx1).Append(',').Append(idx2).Append(']');
                            }
                            break;
                        }
                    case 3: // Lang
                        {
                            int num = contiguousNumber ? (payload & 0x7FFF) : ((payload & 0x7F) | ((payload & 0x7F00) >> 1));
                            sb.Append("$(LSTR_").Append(num).Append(')');
                            break;
                        }
                }

                litStart = pos;
                while (true)
                {
                    int ch = Peek(pos);
                    if (ch == 0 || (uint)(ch - firstControl) < 4u) break;
                    pos += width;
                }
                if (pos > litStart) sb.Append(DecodeLiteralSpan(block, litStart, pos - litStart, unicode, ansi));
                ctrlIndex = Peek(pos) - firstControl;
            }

            return sb.ToString();
        }

        private static string JoinArchivePath(string prefix, string path)
        {
            string left = prefix.Replace('/', '\\').TrimEnd('\\');
            string right = path.Replace('/', '\\').TrimStart('\\');
            if (left.Length == 0) return right;
            if (right.Length == 0) return left;
            return left + "\\" + right;
        }

        private static string ResolveArchiveOutputPrefix(string path, string currentPrefix, string savedPrefix)
        {
            string candidate = path.Replace('/', '\\');
            if (string.Equals(candidate, "$_OUTDIR", StringComparison.OrdinalIgnoreCase)) return savedPrefix;
            if (candidate.StartsWith("$_OUTDIR\\", StringComparison.OrdinalIgnoreCase))
            {
                return JoinArchivePath(savedPrefix, candidate.Substring(9));
            }
            if (string.Equals(candidate, "$OUTDIR", StringComparison.OrdinalIgnoreCase)) return currentPrefix;
            if (candidate.StartsWith("$OUTDIR\\", StringComparison.OrdinalIgnoreCase))
            {
                return JoinArchivePath(currentPrefix, candidate.Substring(8));
            }
            return candidate;
        }

        private static bool IsAbsoluteArchivePath(string path)
        {
            if (path.Length == 0) return false;
            if (path.StartsWith(@"\\", StringComparison.Ordinal)) return true;
            if (path.Length >= 2 && path[1] == ':' && ((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z'))) return true;
            if (path[0] == '$' && AbsoluteArchivePathRegex.IsMatch(path)) return true;
            return false;
        }

        private static string GetReducedArchivePath(string sourcePath, string outputPrefix)
        {
            string path = sourcePath.Replace('/', '\\');
            if (!IsAbsoluteArchivePath(path))
            {
                path = JoinArchivePath(outputPrefix, path);
            }
            if (string.Equals(path, "$INSTDIR", StringComparison.OrdinalIgnoreCase)) return string.Empty;
            if (path.StartsWith("$INSTDIR\\", StringComparison.OrdinalIgnoreCase)) return path.Substring(9);
            return path;
        }

        private static string ConvertToExtractionRelativePath(string path, ulong dataOffset)
        {
            string candidate = path.Trim().Trim('"').Replace('/', '\\');
            if (string.IsNullOrWhiteSpace(candidate)) return $"payload-{dataOffset:X}.bin";

            if (Path.IsPathRooted(candidate) ||
                (candidate.Length >= 2 && candidate[1] == ':' && ((candidate[0] >= 'A' && candidate[0] <= 'Z') || (candidate[0] >= 'a' && candidate[0] <= 'z'))))
            {
                candidate = Path.GetFileName(candidate.TrimEnd('\\'));
            }

            var segments = new List<string>();
            int start = 0;
            while (start <= candidate.Length)
            {
                int sep = candidate.IndexOf('\\', start);
                int len = (sep < 0 ? candidate.Length : sep) - start;
                if (len > 0)
                {
                    string seg = candidate.Substring(start, len);
                    if (seg != ".")
                    {
                        if (seg == "..") seg = "_";
                        if (seg.IndexOfAny(InvalidPayloadNameChars) >= 0)
                        {
                            for (int c = 0; c < InvalidPayloadNameChars.Length; c++)
                            {
                                seg = seg.Replace(InvalidPayloadNameChars[c], '_');
                            }
                        }
                        seg = seg.TrimEnd(' ', '.');
                        if (string.IsNullOrWhiteSpace(seg)) seg = "_";
                        if (ReservedDeviceNameRegex.IsMatch(seg)) seg = "_" + seg;
                        segments.Add(seg);
                    }
                }
                if (sep < 0) break;
                start = sep + 1;
            }

            if (segments.Count == 0) return $"payload-{dataOffset:X}.bin";
            return string.Join(Path.DirectorySeparatorChar, segments);
        }

        private static bool MatchesExtractionPattern(string path, WildcardPattern pattern)
        {
            string normalized = path.Replace('\\', '/');
            if (pattern.IsMatch(normalized)) return true;
            string leaf = Path.GetFileName(normalized);
            return pattern.IsMatch(leaf);
        }

        public static PSObject[] CollectPayloadEntries(
            NsisCommandTable table,
            byte[] stringsBlock,
            bool unicode,
            string stringRoute,
            Encoding ansiEncoding,
            string variableRoute,
            int savedOutDirIndex,
            bool isNsisBi,
            bool hasExternalFile,
            string namePattern,
            int maxExtractionFileCount)
        {
            int firstControl;
            bool legacyOrder;
            bool contiguousNumber = false;
            switch (stringRoute)
            {
                case "nsis2-ansi": firstControl = 252; legacyOrder = true; break;
                case "park-unicode": firstControl = 0xE000; legacyOrder = true; contiguousNumber = true; break;
                case "nsis3-ansi":
                case "nsis3-unicode": firstControl = 1; legacyOrder = false; break;
                default: throw new ArgumentException("Unknown NSIS string layout: " + stringRoute, nameof(stringRoute));
            }

            int width = unicode ? 2 : 1;
            int end = stringsBlock.Length - (stringsBlock.Length % width);
            string normalizedPattern = namePattern.Replace('\\', '/');
            var wildcard = new WildcardPattern(normalizedPattern, WildcardOptions.IgnoreCase);
            bool literalLeaf = namePattern.IndexOfAny(new[] { '/', '\\', '`' }) < 0 && !WildcardPattern.ContainsWildcardCharacters(namePattern);

            var payloads = new List<PSObject>();
            string currentPrefix = "$INSTDIR";
            string savedPrefix = string.Empty;

            int[] data = table.Data;
            int[] opcodes = table.Opcodes;
            int words = table.Words;
            int count = table.Count;
            int timeLowIndex = isNsisBi ? 5 : 4;
            int timeHighIndex = isNsisBi ? 6 : 5;

            for (int i = 0; i < count; i++)
            {
                int opcode = opcodes[i];
                int b = i * words;

                if (opcode == OpcodeCreateDir && data[b + 2] != 0)
                {
                    string setOutPath = ReadSymbolicString(stringsBlock, data[b + 1], unicode, firstControl, legacyOrder, contiguousNumber, ansiEncoding, variableRoute, 0);
                    currentPrefix = ResolveArchiveOutputPrefix(setOutPath, currentPrefix, savedPrefix);
                    continue;
                }

                if (savedOutDirIndex >= 0 && opcode == OpcodeAssignVar && data[b + 1] == savedOutDirIndex)
                {
                    savedPrefix = string.Empty;
                    if (data[b + 3] == 0 && data[b + 4] == 0)
                    {
                        string assigned = ReadSymbolicString(stringsBlock, data[b + 2], unicode, firstControl, legacyOrder, contiguousNumber, ansiEncoding, variableRoute, 0);
                        if (string.Equals(assigned, "$OUTDIR", StringComparison.OrdinalIgnoreCase)) savedPrefix = currentPrefix;
                    }
                    continue;
                }

                if (opcode != OpcodeExtractFile && opcode != OpcodeExtractStubFile) continue;

                string sourcePath = ReadPlainLiteralAt(stringsBlock, data[b + 2], width, end, firstControl, ansiEncoding)
                    ?? ReadSymbolicString(stringsBlock, data[b + 2], unicode, firstControl, legacyOrder, contiguousNumber, ansiEncoding, variableRoute, 0);

                if (literalLeaf)
                {
                    string leaf = Path.GetFileName(sourcePath.Replace('\\', '/'));
                    if (LiteralLeafSafeRegex.IsMatch(leaf) &&
                        !string.Equals(leaf, namePattern, StringComparison.OrdinalIgnoreCase) &&
                        !string.Equals("_" + leaf, namePattern, StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }
                }

                ulong dataOffset = isNsisBi
                    ? ((ulong)unchecked((uint)data[b + 3]) | ((ulong)unchecked((uint)data[b + 4]) << 32))
                    : unchecked((uint)data[b + 3]);

                string archivePath = GetReducedArchivePath(sourcePath, currentPrefix);
                string relativePath = ConvertToExtractionRelativePath(archivePath, dataOffset);

                if (!MatchesExtractionPattern(sourcePath, wildcard) &&
                    !MatchesExtractionPattern(archivePath, wildcard) &&
                    !MatchesExtractionPattern(relativePath, wildcard))
                {
                    continue;
                }

                string dataSource = opcode == OpcodeExtractStubFile ? "Embedded" : (hasExternalFile ? "External" : "Embedded");
                var item = new PSObject();
                item.Properties.Add(new PSNoteProperty("SourcePath", sourcePath));
                item.Properties.Add(new PSNoteProperty("ArchivePath", archivePath));
                item.Properties.Add(new PSNoteProperty("RelativePath", relativePath));
                item.Properties.Add(new PSNoteProperty("DataOffset", dataOffset));
                item.Properties.Add(new PSNoteProperty("DataSource", dataSource));
                item.Properties.Add(new PSNoteProperty("TimeLow", unchecked((uint)data[b + timeLowIndex])));
                item.Properties.Add(new PSNoteProperty("TimeHigh", unchecked((uint)data[b + timeHighIndex])));
                item.Properties.Add(new PSNoteProperty("Crc32", isNsisBi ? (object)unchecked((uint)data[b + 8]) : null));
                payloads.Add(item);

                if (payloads.Count > maxExtractionFileCount)
                {
                    throw new InvalidOperationException($"The NSIS extraction selection exceeds the supported {maxExtractionFileCount}-file limit");
                }
            }

            return payloads.ToArray();
        }
    }
}
