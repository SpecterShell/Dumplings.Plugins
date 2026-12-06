// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Generic;
using System.Text;

namespace Dumplings.Installers.QSetup
{
    public sealed class QSetupDirectiveRecord
    {
        public string Name { get; init; } = string.Empty;
        public object Value { get; init; }
        public int LineNumber { get; init; }
    }

    public sealed class QSetupParsedDirectives
    {
        public QSetupDirectiveRecord[] Records { get; init; } = Array.Empty<QSetupDirectiveRecord>();
        public Hashtable Dictionary { get; init; } = new Hashtable(StringComparer.OrdinalIgnoreCase);
    }

    public sealed class QSetupPayloadItem
    {
        public string RecordName { get; init; } = string.Empty;
        public string InstalledName { get; init; } = string.Empty;
        public uint Flags { get; init; }
        public uint? DestinationFlags { get; init; }
        public string DestinationExpression { get; init; }
        public string ResolvedDirectory { get; init; }
        public string InstalledPath { get; init; }
        public object Record { get; init; }
        public bool IsEmbedded { get; init; }
        public string Storage { get; init; } = string.Empty;
    }

    public sealed class QSetupRecordSummary
    {
        public string Name { get; init; } = string.Empty;
        public bool Required { get; init; }
        public string Stamp { get; init; } = string.Empty;
        public long Offset { get; init; }
        public long CompressedLength { get; init; }
        public string SourcePath { get; set; }
        public string SourceRole { get; set; }
    }

    public static class QSetupProjector
    {
        private static readonly (string Key, string Value)[] BaseAliases =
        {
            ("<ProgramFilesDir>", "%ProgramFiles%"),
            ("<Program Files Dir>", "%ProgramFiles%"),
            ("<ProgramFiles>", "%ProgramFiles%"),
            ("<CommonFilesDir>", "%CommonProgramFiles%"),
            ("<WinDir>", "%WINDIR%"),
            ("<Windows Directory>", "%WINDIR%"),
            ("<WinSys32Dir>", "%WINDIR%\\System32"),
            ("<System Directory>", "%WINDIR%\\System32"),
            ("<WinSys16Dir>", "%WINDIR%\\System"),
            ("<System 16 Directory>", "%WINDIR%\\System"),
            ("<FontDir>", "%WINDIR%\\Fonts"),
            ("<UserLocalAppDataDir>", "%LOCALAPPDATA%"),
            ("<UserAppDataDir>", "%APPDATA%"),
            ("<AllUsersAppDataDir>", "%ProgramData%"),
            ("<UserDir>", "%USERPROFILE%"),
            ("<MyDocumentsDir>", "%USERPROFILE%\\Documents"),
            ("<TempDir>", "%TEMP%"),
            ("<AbsoluteDir>", string.Empty)
        };

        public static QSetupParsedDirectives ParseDirectives(string content)
        {
            var records = new List<QSetupDirectiveRecord>();
            var dict = new Hashtable(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(content))
                return new QSetupParsedDirectives { Records = Array.Empty<QSetupDirectiveRecord>(), Dictionary = dict };

            string text = content.TrimStart('\0', '\uFEFF');
            int len = text.Length;
            int pos = 0;
            int lineNumber = 0;

            while (pos <= len)
            {
                int nl = text.IndexOf('\n', pos);
                int lineEnd = nl >= 0 ? nl : len;
                int actualEnd = (lineEnd > pos && text[lineEnd - 1] == '\r') ? lineEnd - 1 : lineEnd;
                lineNumber++;

                int start = pos;
                while (start < actualEnd && char.IsWhiteSpace(text[start])) start++;
                int end = actualEnd;
                while (end > start && char.IsWhiteSpace(text[end - 1])) end--;

                if (end > start && !(end - start >= 2 && text[start] == '/' && text[start + 1] == '/'))
                {
                    if (TryParseDirectiveLine(text, start, end, out string name, out object value))
                    {
                        records.Add(new QSetupDirectiveRecord
                        {
                            Name = name,
                            Value = value,
                            LineNumber = lineNumber
                        });
                        if (dict[name] is not List<object> list)
                        {
                            list = new List<object>(2);
                            dict[name] = list;
                        }
                        list.Add(value);
                    }
                }

                if (nl < 0) break;
                pos = nl + 1;
            }

            return new QSetupParsedDirectives
            {
                Records = records.ToArray(),
                Dictionary = dict
            };
        }

        private static bool TryParseDirectiveLine(string text, int start, int end, out string name, out object value)
        {
            name = null;
            value = null;
            if (end - start < 5)
                return false;

            // Match ^(?<Name>SET_[A-Z0-9_]+)(?:\((?<Value>.*)\))?;?$ (case-insensitive)
            if (!text.AsSpan(start, 4).Equals("SET_".AsSpan(), StringComparison.OrdinalIgnoreCase))
                return false;

            int scan = start + 4;
            while (scan < end)
            {
                char ch = text[scan];
                if ((uint)(ch - 'A') <= 25u || (uint)(ch - 'a') <= 25u || (uint)(ch - '0') <= 9u || ch == '_')
                    scan++;
                else
                    break;
            }
            if (scan == start + 4)
                return false;

            int effectiveEnd = end;
            if (effectiveEnd > scan && text[effectiveEnd - 1] == ';')
                effectiveEnd--;

            if (scan == effectiveEnd)
            {
                name = text.Substring(start, scan - start).ToUpperInvariant();
                value = true;
                return true;
            }

            if (text[scan] == '(' && effectiveEnd > scan + 1 && text[effectiveEnd - 1] == ')')
            {
                name = text.Substring(start, scan - start).ToUpperInvariant();
                value = text.Substring(scan + 1, effectiveEnd - scan - 2);
                return true;
            }

            return false;
        }

        public static string ResolveAliasText(string text, IDictionary aliases)
        {
            if (text == null) return null;
            string result = text.Trim().Trim('"');
            if (result.IndexOf('<') < 0 || aliases == null || aliases.Count == 0)
                return result;

            var pairs = new List<(string Key, string Value)>(aliases.Count);
            foreach (DictionaryEntry entry in aliases)
            {
                if (entry.Key is string key && key.Length > 0)
                    pairs.Add((key, entry.Value?.ToString() ?? string.Empty));
            }
            return ResolveAliasTextCore(result, pairs);
        }

        private static string ResolveAliasTextCore(string text, List<(string Key, string Value)> aliases)
        {
            string result = text.Trim().Trim('"');
            if (result.IndexOf('<') < 0)
                return result;

            for (int depth = 0; depth < 8; depth++)
            {
                string before = result;
                for (int i = 0; i < aliases.Count; i++)
                {
                    var pair = aliases[i];
                    if (result.IndexOf(pair.Key, StringComparison.OrdinalIgnoreCase) >= 0)
                        result = result.Replace(pair.Key, pair.Value, StringComparison.OrdinalIgnoreCase);
                }
                if (string.Equals(result, before, StringComparison.Ordinal))
                    break;
                if (result.IndexOf('<') < 0)
                    break;
            }
            return result;
        }

        public static string NormalizePath(string value)
        {
            if (value == null) return null;

            // Replace '/' with '\' and collapse consecutive backslashes in one pass.
            var sb = new StringBuilder(value.Length);
            bool prevSlash = false;
            for (int i = 0; i < value.Length; i++)
            {
                char ch = value[i] == '/' ? '\\' : value[i];
                if (ch == '\\')
                {
                    if (!prevSlash)
                    {
                        sb.Append('\\');
                        prevSlash = true;
                    }
                }
                else
                {
                    sb.Append(ch);
                    prevSlash = false;
                }
            }
            string normalized = sb.ToString();

            string root = string.Empty;
            string tail = normalized;
            if (normalized.Length >= 2)
            {
                if (normalized[0] == '%')
                {
                    int closePct = normalized.IndexOf('%', 1);
                    if (closePct > 1)
                    {
                        root = normalized.Substring(0, closePct + 1);
                        int tailStart = closePct + 1;
                        if (tailStart < normalized.Length && normalized[tailStart] == '\\')
                            tailStart++;
                        tail = normalized.Substring(tailStart);
                    }
                }
                else if (normalized[1] == ':' && ((uint)(normalized[0] - 'A') <= 25u || (uint)(normalized[0] - 'a') <= 25u))
                {
                    root = normalized.Substring(0, 2);
                    int tailStart = 2;
                    if (tailStart < normalized.Length && normalized[tailStart] == '\\')
                        tailStart++;
                    tail = normalized.Substring(tailStart);
                }
                else if (normalized[0] == '\\')
                {
                    root = "\\";
                    tail = normalized.TrimStart('\\');
                }
            }
            else if (normalized == "\\")
            {
                root = "\\";
                tail = string.Empty;
            }

            var segments = new List<string>(8);
            int pos = 0;
            while (pos < tail.Length)
            {
                int sep = tail.IndexOf('\\', pos);
                int segEnd = sep >= 0 ? sep : tail.Length;
                if (segEnd > pos)
                {
                    string seg = tail.Substring(pos, segEnd - pos);
                    if (seg == ".")
                    {
                        // skip
                    }
                    else if (seg == "..")
                    {
                        if (segments.Count == 0)
                            return null;
                        segments.RemoveAt(segments.Count - 1);
                    }
                    else
                    {
                        segments.Add(seg);
                    }
                }
                if (sep < 0) break;
                pos = sep + 1;
            }

            if (root.Length == 0)
                return string.Join("\\", segments);
            if (segments.Count == 0)
                return root;
            return root.TrimEnd('\\') + "\\" + string.Join("\\", segments);
        }

        private static string GetFirstDirectiveText(IDictionary directives, string name)
        {
            if (directives == null || !directives.Contains(name))
                return null;
            object raw = directives[name];
            if (raw is IList list)
            {
                if (list.Count == 0) return null;
                raw = list[0];
            }
            string text = raw?.ToString();
            return string.IsNullOrWhiteSpace(text) ? null : text;
        }

        private static List<(string Key, string Value)> BuildApplicationAliases(IDictionary directives)
        {
            var baseList = new List<(string Key, string Value)>(BaseAliases.Length + 6);
            baseList.AddRange(BaseAliases);

            string targetRaw = GetFirstDirectiveText(directives, "SET_TARGET_DIR");
            string target = targetRaw != null ? ResolveAliasTextCore(targetRaw, baseList) : null;
            if (!string.IsNullOrEmpty(target))
            {
                string targetRoot = target.TrimEnd('\\') + "\\";
                baseList.Add(("<Application Folder>", targetRoot));
                baseList.Add(("<InstallDir>", targetRoot));
            }

            string commonRaw = GetFirstDirectiveText(directives, "SET_COMMON_DIR");
            string common = commonRaw != null ? ResolveAliasTextCore(commonRaw, baseList) : null;
            string auxRaw = GetFirstDirectiveText(directives, "SET_AUX_DIR");
            string aux = auxRaw != null ? ResolveAliasTextCore(auxRaw, baseList) : null;

            if (!string.IsNullOrEmpty(common))
            {
                string commonRoot = common.TrimEnd('\\') + "\\";
                baseList.Add(("<Common Folder>", commonRoot));
                baseList.Add(("<InstallCommonDir>", commonRoot));
            }
            if (!string.IsNullOrEmpty(aux))
            {
                string auxRoot = aux.TrimEnd('\\') + "\\";
                baseList.Add(("<Auxiliary Folder>", auxRoot));
                baseList.Add(("<InstallAuxDir>", auxRoot));
            }

            return baseList;
        }

        private static bool HasUnresolvedAngleToken(string value)
        {
            int open = value.IndexOf('<');
            while (open >= 0 && open + 1 < value.Length)
            {
                int close = value.IndexOf('>', open + 1);
                if (close > open + 1)
                    return true;
                open = value.IndexOf('<', open + 1);
            }
            return false;
        }

        public static string ResolveManifestPath(string value, IDictionary directives)
        {
            if (string.IsNullOrWhiteSpace(value))
                return null;
            List<(string Key, string Value)> aliases = BuildApplicationAliases(directives);
            return ResolveManifestPathCore(value, aliases);
        }

        private static string ResolveManifestPathCore(string value, List<(string Key, string Value)> aliases)
        {
            if (string.IsNullOrWhiteSpace(value))
                return null;
            string expanded = ResolveAliasTextCore(value, aliases);
            string normalized = NormalizePath(expanded);
            if (string.IsNullOrEmpty(normalized) || HasUnresolvedAngleToken(normalized))
                return null;
            return normalized.TrimEnd('\\');
        }

        public static QSetupPayloadItem[] ProjectPayloadCatalog(
            QSetupDirectiveRecord[] directiveRecords,
            IDictionary directives,
            QSetupRecordEntry[] records)
        {
            if (directiveRecords == null || directiveRecords.Length == 0)
                return Array.Empty<QSetupPayloadItem>();

            var recordByName = new Dictionary<string, QSetupRecordEntry>(records?.Length ?? 0, StringComparer.OrdinalIgnoreCase);
            if (records != null)
            {
                for (int i = 0; i < records.Length; i++)
                {
                    QSetupRecordEntry rec = records[i];
                    if (rec != null && !recordByName.ContainsKey(rec.Name))
                        recordByName.Add(rec.Name, rec);
                }
            }

            List<(string Key, string Value)> aliases = BuildApplicationAliases(directives);
            var resolvedDirCache = new Dictionary<string, string>(StringComparer.Ordinal);
            var result = new List<QSetupPayloadItem>(records?.Length ?? 16);

            string destinationExpression = null;
            uint? destinationFlags = null;

            for (int i = 0; i < directiveRecords.Length; i++)
            {
                QSetupDirectiveRecord item = directiveRecords[i];
                if (string.Equals(item.Name, "SET_SUB_DIR", StringComparison.Ordinal))
                {
                    string rawVal = item.Value?.ToString() ?? string.Empty;
                    int star = rawVal.IndexOf('*');
                    if (star >= 0 && IsAllDigits(rawVal, 0, star))
                    {
                        destinationFlags = star > 0 ? uint.Parse(rawVal.AsSpan(0, star)) : null;
                        destinationExpression = rawVal.Substring(star + 1);
                    }
                    else
                    {
                        destinationFlags = null;
                        destinationExpression = rawVal;
                    }
                    continue;
                }

                if (!string.Equals(item.Name, "SET_COPY_FILES", StringComparison.Ordinal))
                    continue;
                string copyValue = item.Value?.ToString();
                if (string.IsNullOrWhiteSpace(copyValue))
                    continue;

                string resolvedDirectory = null;
                if (!string.IsNullOrWhiteSpace(destinationExpression))
                {
                    if (!resolvedDirCache.TryGetValue(destinationExpression, out resolvedDirectory))
                    {
                        resolvedDirectory = ResolveManifestPathCore(destinationExpression, aliases);
                        resolvedDirCache[destinationExpression] = resolvedDirectory;
                    }
                }
                string destExprOut = string.IsNullOrWhiteSpace(destinationExpression) ? null : destinationExpression;
                string dirPrefix = !string.IsNullOrEmpty(resolvedDirectory) ? resolvedDirectory.TrimEnd('\\') + "\\" : null;

                char sep = copyValue.IndexOf('|') >= 0 ? '|' : ',';
                int pos = 0;
                int len = copyValue.Length;
                while (pos < len)
                {
                    int nextSep = copyValue.IndexOf(sep, pos);
                    int segEnd = nextSep >= 0 ? nextSep : len;
                    if (segEnd > pos)
                    {
                        string descriptor = copyValue.Substring(pos, segEnd - pos);
                        uint fileFlags = 0;
                        string recordName = descriptor;
                        int star = descriptor.IndexOf('*');
                        if (star > 0 && star + 1 < descriptor.Length && IsAllDigits(descriptor, 0, star))
                        {
                            fileFlags = uint.Parse(descriptor.AsSpan(0, star));
                            recordName = descriptor.Substring(star + 1);
                        }

                        string installedName = StripLeadingNumericHash(recordName);
                        bool isEmbedded = recordByName.TryGetValue(recordName, out QSetupRecordEntry physicalRecord);
                        if (!isEmbedded && !string.Equals(installedName, recordName, StringComparison.Ordinal))
                            isEmbedded = recordByName.TryGetValue(installedName, out physicalRecord);

                        string installedPath = dirPrefix != null ? dirPrefix + installedName : null;

                        result.Add(new QSetupPayloadItem
                        {
                            RecordName = recordName,
                            InstalledName = installedName,
                            Flags = fileFlags,
                            DestinationFlags = destinationFlags,
                            DestinationExpression = destExprOut,
                            ResolvedDirectory = resolvedDirectory,
                            InstalledPath = installedPath,
                            Record = physicalRecord,
                            IsEmbedded = isEmbedded,
                            Storage = isEmbedded ? "EmbeddedRecord" : "ExternalCompanion"
                        });
                    }
                    if (nextSep < 0) break;
                    pos = nextSep + 1;
                }
            }

            return result.ToArray();
        }

        public static QSetupRecordSummary[] ProjectRecordSummaries(QSetupRecordEntry[] records)
        {
            if (records == null || records.Length == 0)
                return Array.Empty<QSetupRecordSummary>();

            var summaries = new QSetupRecordSummary[records.Length];
            for (int i = 0; i < records.Length; i++)
            {
                QSetupRecordEntry r = records[i];
                summaries[i] = new QSetupRecordSummary
                {
                    Name = r.Name,
                    Required = r.Required,
                    Stamp = r.Stamp,
                    Offset = r.Offset,
                    CompressedLength = r.CompressedLength,
                    SourcePath = r.SourcePath,
                    SourceRole = r.SourceRole
                };
            }
            return summaries;
        }

        private static bool IsAllDigits(string text, int start, int end)
        {
            for (int i = start; i < end; i++)
            {
                if ((uint)(text[i] - '0') > 9u)
                    return false;
            }
            return true;
        }

        private static string StripLeadingNumericHash(string name)
        {
            int hash = name.IndexOf('#');
            if (hash > 0 && IsAllDigits(name, 0, hash))
                return name.Substring(hash + 1);
            return name;
        }
    }
}
