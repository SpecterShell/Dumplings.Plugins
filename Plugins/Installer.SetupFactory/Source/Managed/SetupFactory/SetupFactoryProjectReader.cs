// SPDX-License-Identifier: GPL-3.0-or-later
#nullable enable
using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Text;

namespace Dumplings.InstallerParsers;

public sealed class SetupFactoryProjectDataCandidate
{
    public long Offset { get; init; }
    public long EndOffset { get; init; }
    public long SilentFlagOffset { get; init; }
    public bool SupportsSilentInstallation { get; init; }
    public bool StartsInSilentMode { get; init; }
    public bool CreateLog { get; init; }
    public string LogFilename { get; init; } = string.Empty;
    public long WriteMode { get; init; }
    public long ActionDetailLevel { get; init; }
    public bool VerifyArchive { get; init; }
    public bool UserProfile { get; init; }
    public bool ShowBackground { get; init; }
    public long WindowStyle { get; init; }
    public long WindowAppearance { get; init; }
    public string ImageFile { get; init; } = string.Empty;
    public bool UseCustomIcon { get; init; }
    public string CustomIcon { get; init; } = string.Empty;
    public bool HideTaskbarIcon { get; init; }
    public bool AlwaysOnTop { get; init; }
    public string Headline { get; init; } = string.Empty;
}

public sealed class SetupFactoryFileRecord8PlusData
{
    public long RecordOffset { get; init; }
    public string SourceFile { get; init; } = string.Empty;
    public string FileName { get; init; } = string.Empty;
    public string SourceDirectory { get; init; } = string.Empty;
    public string StorageClass { get; init; } = string.Empty;
    public string Description { get; init; } = string.Empty;
    public bool Recurse { get; init; }
    public byte MatchMode { get; init; }
    public long ExpandedSize { get; init; }
    public byte OriginalAttributes { get; init; }
    public long CreationTime { get; init; }
    public long LastWriteTime { get; init; }
    public bool UseTrueVersion { get; init; }
    public uint ProductVersionMS { get; init; }
    public uint ProductVersionLS { get; init; }
    public uint FileVersionMS { get; init; }
    public uint FileVersionLS { get; init; }
    public uint FileDateMS { get; init; }
    public uint FileDateLS { get; init; }
    public string Destination { get; init; } = string.Empty;
    public byte OverwriteMode { get; init; }
    public bool CreateBackup { get; init; }
    public bool ProtectFile { get; init; }
    public bool[] ShortcutFlags { get; init; } = Array.Empty<bool>();
    public bool? StartScreenPinning { get; init; }
    public string ShortcutLocation { get; init; } = string.Empty;
    public string ShortcutComment { get; init; } = string.Empty;
    public string ShortcutDescription { get; init; } = string.Empty;
    public string ShortcutArguments { get; init; } = string.Empty;
    public string ShortcutWorkingDirectory { get; init; } = string.Empty;
    public bool UseExternalIcon { get; init; }
    public string IconPath { get; init; } = string.Empty;
    public uint IconIndex { get; init; }
    public byte ShortcutWindowMode { get; init; }
    public ushort ShortcutHotKey { get; init; }
    public string? AppUserModelID { get; init; }
    public bool RegisterTrueTypeFont { get; init; }
    public string FontRegistryName { get; init; } = string.Empty;
    public bool RegisterWithDllRegisterServer { get; init; }
    public bool RegisterTypeLibrary { get; init; }
    public bool SuppressInUseNotice { get; init; }
    public bool IsCompressed { get; init; }
    public bool UseOriginalAttributes { get; init; }
    public uint ForcedAttributes { get; init; }
    public bool DisableCrcCheck { get; init; }
    public uint InstallOrder { get; init; }
    public bool NeverRemove { get; init; }
    public bool SharedSystemFile { get; init; }
    public ushort[] OperatingSystemConditions { get; init; } = Array.Empty<ushort>();
    public string Condition { get; init; } = string.Empty;
    public string[] BuildConfigurations { get; init; } = Array.Empty<string>();
    public string InstallType { get; init; } = string.Empty;
    public string[] Packages { get; init; } = Array.Empty<string>();
    public string Notes { get; init; } = string.Empty;
    public long PackedSize { get; init; }
    public uint Crc32 { get; init; }
    public bool StoreOnly { get; init; }
}

public static class SetupFactoryProjectReader
{
    private static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);
    private static readonly Lazy<Encoding> LazyWin1252 = new(() =>
    {
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
        return Encoding.GetEncoding(1252);
    });

    private static string DecodeText(ReadOnlySpan<byte> slice)
    {
        if (slice.IsEmpty) return string.Empty;
        string decoded;
        try
        {
            decoded = StrictUtf8.GetString(slice);
        }
        catch (DecoderFallbackException)
        {
            decoded = LazyWin1252.Value.GetString(slice);
        }
        int nul = decoded.IndexOf('\0');
        return nul >= 0 ? decoded.Substring(0, nul) : decoded;
    }

    private static bool IsValidMetadataText(string value, int maxScriptStringBytes)
    {
        if (value is null || value.Length > maxScriptStringBytes) return false;
        for (int i = 0; i < value.Length; i++)
        {
            char c = value[i];
            if (char.IsControl(c) && c != '\t' && c != '\r' && c != '\n') return false;
        }
        return true;
    }

    private static bool TryReadBool(ReadOnlySpan<byte> data, ref int cursor, out bool value)
    {
        if ((uint)cursor >= (uint)data.Length) { value = false; return false; }
        byte b = data[cursor];
        if (b > 1) { value = false; return false; }
        cursor++;
        value = b != 0;
        return true;
    }

    private static bool TryReadUInt16(ReadOnlySpan<byte> data, ref int cursor, out ushort value)
    {
        if (cursor < 0 || cursor + 2 > data.Length) { value = 0; return false; }
        value = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(cursor, 2));
        cursor += 2;
        return true;
    }

    private static bool TryReadUInt32(ReadOnlySpan<byte> data, ref int cursor, out uint value)
    {
        if (cursor < 0 || cursor + 4 > data.Length) { value = 0; return false; }
        value = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(cursor, 4));
        cursor += 4;
        return true;
    }

    private static bool TryReadInt64(ReadOnlySpan<byte> data, ref int cursor, out long value)
    {
        if (cursor < 0 || cursor + 8 > data.Length) { value = 0; return false; }
        value = BinaryPrimitives.ReadInt64LittleEndian(data.Slice(cursor, 8));
        cursor += 8;
        return true;
    }

    private static bool TryReadStringSmall(ReadOnlySpan<byte> data, ref int cursor, int maxScriptStringBytes, out string value)
    {
        value = string.Empty;
        if ((uint)cursor >= (uint)data.Length) return false;
        int len = data[cursor++];
        if (len > maxScriptStringBytes || cursor + len > data.Length) return false;
        if (len == 0) return true;
        value = DecodeText(data.Slice(cursor, len));
        cursor += len;
        return true;
    }

    private static bool TryReadStringVariable(ReadOnlySpan<byte> data, ref int cursor, int maxScriptStringBytes, out string value)
    {
        value = string.Empty;
        if ((uint)cursor >= (uint)data.Length) return false;
        int len = data[cursor++];
        if (len == 0xFF)
        {
            if (!TryReadUInt16(data, ref cursor, out ushort ext)) return false;
            len = ext;
        }
        if (len > maxScriptStringBytes || cursor + len > data.Length) return false;
        if (len == 0) return true;
        value = DecodeText(data.Slice(cursor, len));
        cursor += len;
        return true;
    }

    private static bool TryReadWordArray(ReadOnlySpan<byte> data, ref int cursor, int maxCount, out ushort[] values)
    {
        values = Array.Empty<ushort>();
        if (!TryReadUInt16(data, ref cursor, out ushort count) || count > maxCount) return false;
        if (cursor + (count * 2) > data.Length) return false;
        if (count == 0) return true;
        var arr = new ushort[count];
        for (int i = 0; i < count; i++)
        {
            arr[i] = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(cursor, 2));
            cursor += 2;
        }
        values = arr;
        return true;
    }

    private static bool TryReadStringList(ReadOnlySpan<byte> data, ref int cursor, int maxCount, int maxScriptStringBytes, out string[] values)
    {
        values = Array.Empty<string>();
        if (!TryReadUInt16(data, ref cursor, out ushort count) || count > maxCount) return false;
        if (count == 0) return true;
        var arr = new string[count];
        for (int i = 0; i < count; i++)
        {
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out arr[i])) return false;
        }
        values = arr;
        return true;
    }

    public static SetupFactoryProjectDataCandidate[] FindProjectDataCandidates(byte[] bytes, int maxScriptStringBytes)
    {
        ReadOnlySpan<byte> data = bytes;
        var results = new List<SetupFactoryProjectDataCandidate>(2);
        int limit = data.Length - 5;
        for (int offset = 0; offset <= limit; offset++)
        {
            // Fast check for [1, 0, 0, 0, 0|1]
            if (data[offset] != 1 || data[offset + 1] != 0 || data[offset + 2] != 0 || data[offset + 3] != 0 || data[offset + 4] > 1)
            {
                continue;
            }

            int cursor = offset + 4;
            bool createLog = data[cursor++] != 0;
            if (!TryReadStringVariable(data, ref cursor, maxScriptStringBytes, out string logFilename)) continue;
            if (!IsValidMetadataText(logFilename, maxScriptStringBytes)) continue;
            if (cursor + 6 > data.Length) continue;
            byte writeMode = data[cursor++];
            byte actionDetailLevel = data[cursor++];
            if (writeMode > 3 || actionDetailLevel > 3) continue;

            int silentFlagOffset = cursor;
            if (!TryReadBool(data, ref cursor, out bool supportsSilent)) continue;
            if (!TryReadBool(data, ref cursor, out bool startsInSilent)) continue;
            if (!TryReadBool(data, ref cursor, out bool verifyArchive)) continue;
            if (!TryReadBool(data, ref cursor, out bool userProfile)) continue;

            if (!TryReadUInt32(data, ref cursor, out uint mainWinSchema) || mainWinSchema != 1) continue;
            if (!TryReadBool(data, ref cursor, out bool showBackground)) continue;
            if (!TryReadUInt32(data, ref cursor, out uint windowStyle) || windowStyle > 16) continue;
            if (!TryReadUInt32(data, ref cursor, out uint windowAppearance) || windowAppearance > 16) continue;
            if (cursor + 12 > data.Length) continue;
            cursor += 12;

            if (!TryReadStringVariable(data, ref cursor, maxScriptStringBytes, out string imageFile)) continue;
            if (!IsValidMetadataText(imageFile, maxScriptStringBytes)) continue;
            if (!TryReadBool(data, ref cursor, out bool useCustomIcon)) continue;
            if (!TryReadStringVariable(data, ref cursor, maxScriptStringBytes, out string customIcon)) continue;
            if (!IsValidMetadataText(customIcon, maxScriptStringBytes)) continue;
            if (!TryReadBool(data, ref cursor, out bool hideTaskbarIcon)) continue;
            if (!TryReadBool(data, ref cursor, out bool alwaysOnTop)) continue;
            if (!TryReadStringVariable(data, ref cursor, maxScriptStringBytes, out string headline)) continue;
            if (!IsValidMetadataText(headline, maxScriptStringBytes)) continue;
            if (!TryReadUInt32(data, ref cursor, out uint headingFontSchema) || headingFontSchema != 1) continue;

            results.Add(new SetupFactoryProjectDataCandidate
            {
                Offset = offset,
                EndOffset = cursor,
                SilentFlagOffset = silentFlagOffset,
                SupportsSilentInstallation = supportsSilent,
                StartsInSilentMode = startsInSilent,
                CreateLog = createLog,
                LogFilename = logFilename,
                WriteMode = writeMode,
                ActionDetailLevel = actionDetailLevel,
                VerifyArchive = verifyArchive,
                UserProfile = userProfile,
                ShowBackground = showBackground,
                WindowStyle = windowStyle,
                WindowAppearance = windowAppearance,
                ImageFile = imageFile,
                UseCustomIcon = useCustomIcon,
                CustomIcon = customIcon,
                HideTaskbarIcon = hideTaskbarIcon,
                AlwaysOnTop = alwaysOnTop,
                Headline = headline
            });
        }
        return results.ToArray();
    }

    public static SetupFactoryFileRecord8PlusData[]? TryReadFileRecords8Plus(
      byte[] bytes,
      int startOffset,
      int count,
      int destinationPolicyLength,
      bool hasAppUserModelID,
      int maxScriptStringBytes,
      out int endOffset)
    {
        endOffset = startOffset;
        ReadOnlySpan<byte> data = bytes;
        int cursor = startOffset;

        if (!TryReadUInt32(data, ref cursor, out uint recordSchema) || recordSchema != 1) return null;
        if (!TryReadBool(data, ref cursor, out _)) return null;

        var records = new SetupFactoryFileRecord8PlusData[count];
        for (int index = 0; index < count; index++)
        {
            int recordStart = cursor;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string sourceFile)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string fileName)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string sourceDir)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out _)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string storageClass)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string description)) return null;
            if (!TryReadBool(data, ref cursor, out bool recurse)) return null;
            if ((uint)cursor >= (uint)data.Length) return null;
            byte matchMode = data[cursor++];
            if (!TryReadInt64(data, ref cursor, out long expandedSize)) return null;
            if ((uint)cursor >= (uint)data.Length) return null;
            byte originalAttributes = data[cursor++];
            if (!TryReadUInt32(data, ref cursor, out uint cMarker) || cMarker != 2147483658u) return null;
            if (!TryReadInt64(data, ref cursor, out long creationTime)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint aMarker) || aMarker != 2147483658u) return null;
            if (!TryReadInt64(data, ref cursor, out _)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint mMarker) || mMarker != 2147483658u) return null;
            if (!TryReadInt64(data, ref cursor, out long lastWriteTime)) return null;
            if (!TryReadBool(data, ref cursor, out bool useTrueVersion)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint prodVerMS)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint prodVerLS)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint fileVerMS)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint fileVerLS)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint fileDateMS)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint fileDateLS)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string destination)) return null;
            if ((uint)cursor >= (uint)data.Length) return null;
            byte overwriteMode = data[cursor++];
            if (!TryReadBool(data, ref cursor, out bool createBackup)) return null;
            if (!TryReadBool(data, ref cursor, out bool protectFile)) return null;
            var shortcutFlags = new bool[7];
            for (int s = 0; s < 7; s++)
            {
                if (!TryReadBool(data, ref cursor, out shortcutFlags[s])) return null;
            }
            bool? startScreenPinning = null;
            if (destinationPolicyLength == 11)
            {
                if (!TryReadBool(data, ref cursor, out bool pin)) return null;
                startScreenPinning = pin;
            }
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string shortcutLocation)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string shortcutComment)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string shortcutDescription)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string shortcutArguments)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string shortcutWorkingDir)) return null;
            if (!TryReadBool(data, ref cursor, out bool useExternalIcon)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string iconPath)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint iconIndex)) return null;
            if ((uint)cursor >= (uint)data.Length) return null;
            byte shortcutWindowMode = data[cursor++];
            if (!TryReadUInt16(data, ref cursor, out ushort shortcutHotKey)) return null;
            string? appUserModelID = null;
            if (hasAppUserModelID)
            {
                if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string aumid)) return null;
                appUserModelID = aumid;
            }
            if (!TryReadBool(data, ref cursor, out bool regTtf)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string fontRegName)) return null;
            if (!TryReadBool(data, ref cursor, out bool regDll)) return null;
            if (!TryReadBool(data, ref cursor, out bool regTlb)) return null;
            if (!TryReadBool(data, ref cursor, out bool suppressInUse)) return null;
            if (!TryReadBool(data, ref cursor, out bool isCompressed)) return null;
            if (!TryReadBool(data, ref cursor, out bool useOrigAttr)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint forcedAttr)) return null;
            if (!TryReadBool(data, ref cursor, out bool disableCrc)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint installOrder)) return null;
            if (!TryReadBool(data, ref cursor, out bool neverRemove)) return null;
            if (!TryReadBool(data, ref cursor, out bool sharedSysFile)) return null;
            if (!TryReadWordArray(data, ref cursor, 128, out ushort[] osConditions)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string condition)) return null;
            if (!TryReadStringList(data, ref cursor, 128, maxScriptStringBytes, out string[] buildConfigs)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string installType)) return null;
            if (!TryReadStringList(data, ref cursor, 4096, maxScriptStringBytes, out string[] packages)) return null;
            if (!TryReadStringSmall(data, ref cursor, maxScriptStringBytes, out string notes)) return null;
            if (!TryReadInt64(data, ref cursor, out long packedSize)) return null;
            if (!TryReadUInt32(data, ref cursor, out uint crc32)) return null;
            if (!TryReadBool(data, ref cursor, out bool storeOnly)) return null;

            records[index] = new SetupFactoryFileRecord8PlusData
            {
                RecordOffset = recordStart,
                SourceFile = sourceFile,
                FileName = fileName,
                SourceDirectory = sourceDir,
                StorageClass = storageClass,
                Description = description,
                Recurse = recurse,
                MatchMode = matchMode,
                ExpandedSize = expandedSize,
                OriginalAttributes = originalAttributes,
                CreationTime = creationTime,
                LastWriteTime = lastWriteTime,
                UseTrueVersion = useTrueVersion,
                ProductVersionMS = prodVerMS,
                ProductVersionLS = prodVerLS,
                FileVersionMS = fileVerMS,
                FileVersionLS = fileVerLS,
                FileDateMS = fileDateMS,
                FileDateLS = fileDateLS,
                Destination = destination,
                OverwriteMode = overwriteMode,
                CreateBackup = createBackup,
                ProtectFile = protectFile,
                ShortcutFlags = shortcutFlags,
                StartScreenPinning = startScreenPinning,
                ShortcutLocation = shortcutLocation,
                ShortcutComment = shortcutComment,
                ShortcutDescription = shortcutDescription,
                ShortcutArguments = shortcutArguments,
                ShortcutWorkingDirectory = shortcutWorkingDir,
                UseExternalIcon = useExternalIcon,
                IconPath = iconPath,
                IconIndex = iconIndex,
                ShortcutWindowMode = shortcutWindowMode,
                ShortcutHotKey = shortcutHotKey,
                AppUserModelID = appUserModelID,
                RegisterTrueTypeFont = regTtf,
                FontRegistryName = fontRegName,
                RegisterWithDllRegisterServer = regDll,
                RegisterTypeLibrary = regTlb,
                SuppressInUseNotice = suppressInUse,
                IsCompressed = isCompressed,
                UseOriginalAttributes = useOrigAttr,
                ForcedAttributes = forcedAttr,
                DisableCrcCheck = disableCrc,
                InstallOrder = installOrder,
                NeverRemove = neverRemove,
                SharedSystemFile = sharedSysFile,
                OperatingSystemConditions = osConditions,
                Condition = condition,
                BuildConfigurations = buildConfigs,
                InstallType = installType,
                Packages = packages,
                Notes = notes,
                PackedSize = packedSize,
                Crc32 = crc32,
                StoreOnly = storeOnly
            };

            if (index < count - 1)
            {
                // MFC class reference (2 bytes, high bit set) + schema (4 bytes == 1) + field-reference boolean (1 byte)
                if (!TryReadUInt16(data, ref cursor, out ushort classRef) || (classRef & 0x8000) == 0) return null;
                if (!TryReadUInt32(data, ref cursor, out uint nextSchema) || nextSchema != 1) return null;
                if (!TryReadBool(data, ref cursor, out _)) return null;
            }
        }

        endOffset = cursor;
        return records;
    }
}
