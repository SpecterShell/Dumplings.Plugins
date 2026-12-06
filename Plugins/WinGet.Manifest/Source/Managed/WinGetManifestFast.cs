// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Globalization;
using System.Management.Automation;
using System.Text;
using System.Text.RegularExpressions;

namespace Dumplings.WinGet
{
    public static class WinGetManifestFast
    {
        public static readonly ConcurrentDictionary<string, object> SchemaCache = new ConcurrentDictionary<string, object>(StringComparer.Ordinal);

        private static readonly HashSet<string> IntegerFields = new HashSet<string>(StringComparer.Ordinal)
        {
            "InstallerSuccessCodes", "InstallerReturnCode"
        };

        private static readonly HashSet<string> BooleanFields = new HashSet<string>(StringComparer.Ordinal)
        {
            "InstallerAbortsTerminal", "InstallLocationRequired", "RequireExplicitUpgrade",
            "DisplayInstallWarnings", "DownloadCommandProhibited", "ArchiveBinariesDependOnPath"
        };

        private static readonly Regex HexIntRegex = new Regex(@"^\s*(?<Sign>[+-]?)0x(?<Digits>[0-9a-f]+)\s*$", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex SchemaHeaderRegex = new Regex(@"^\s*#\s*yaml-language-server\s*:\s*\$schema\s*=\s*(?<Url>\S+)\s*$", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private static readonly HashSet<string> LegalEntitySuffixes = new HashSet<string>(StringComparer.Ordinal)
        {
            "AB", "AD", "AG", "APS", "AS", "ASA", "BV", "CO", "COMPANY", "CORP", "CORPORATION", "CV", "DOO",
            "EV", "GES", "GESMBH", "GMBH", "HOLDING", "HOLDINGS", "INC", "INCORPORATED", "KG", "KS", "LIMITED",
            "LLC", "LP", "LTD", "LTDA", "MBH", "NV", "PLC", "PS", "PTY", "PVT", "SA", "SARL", "SC", "SCA",
            "SL", "SP", "SPA", "SRL", "SRO", "SUBSIDIARY"
        };

        private static readonly (Regex Pattern, string Replacement)[] NameNoiseRules = new (Regex, string)[]
        {
            (new Regex(@"\((KB\d+)\)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), "$1"),
            (new Regex(@"(?<=^|[^\p{L}\p{Nd}])((64[\\/]|32[\\/])?32[\\/ ]?64[\p{Pd}\p{Pc}\p{Z}]?bit)s?(?:\s+edition)?(?=\P{Nd}|$)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(?<=^|[^\p{L}\p{Nd}])(x64|amd64|x86[\p{Pd}\p{Pc}]64|64[\p{Pd}\p{Pc}\p{Z}]?bit)s?(?:\s+edition)?(?=\P{Nd}|$)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(?<=^|[^\p{L}\p{Nd}])(x32|x86|32[\p{Pd}\p{Pc}\p{Z}]?bit)s?(?:\s+edition)?(?=\P{Nd}|$)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(?<![A-Z])(?:[A-Z]{2,3}(?:-(?:CANS|CYRL|LATN|MONG))?-[A-Z]{2}(?:-VALENCIA)?)(?![A-Z])", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"^\(.*?\)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(\(\s*\)|\[\s*\]|""\s*"")", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"\(change #\d{1,2} to [CDEF]:\\(.+?\\)*[^\s]*\\?\)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"\([CDEF]:\\(.+?\\)*[^\s]*\\?\)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"""[CDEF]:\\(.+?\\)*[^\s]*\\?""", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"((installed\s+at|in)\s+)?[CDEF]:\\(.+?\\)*[^\s]*\\?", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(?<!\p{L})(?:http[s]?|ftp)://", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"((?<!\p{L})(?:v|ver|version|versie|wersja|build|release|rc|sp)\P{L}?)?\p{Nd}+([\p{Po}\p{Pd}\p{Pc}]\p{Nd}?(rc|b|a|r|sp|k)?\p{Nd}+)+([\p{Po}\p{Pd}\p{Pc}]?[\p{L}\p{Nd}]+)*", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(for\s)?(?<!\p{L})(?:p|v|r|ver|version|versie|wersja|build|release|rc|sp)(?:\P{L}|\P{L}\p{L})?(\p{Nd}|\.\p{Nd})+(?:rc|b|a|r|v|sp)?\p{Nd}?", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(?<!\p{L})(?:(?:v|ver|version|versie|wersja|build|release|rc|sp)\P{L})?\p{Lu}\p{Nd}+(?:[\p{Po}\p{Pd}\p{Pc}]\p{Nd}+)+", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"\([^\(\)]*\)|\[[^\[\]]*\]", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(?:\p{Ps}.*\p{Pe}|"".*"")", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"\sEN\s*$", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"^[^\p{L}\p{Nd}]+", RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"[^\p{L}\p{Nd}]+$", RegexOptions.Compiled | RegexOptions.CultureInvariant), " ")
        };

        private static readonly (Regex Pattern, string Replacement)[] PublisherNoiseRules = new (Regex, string)[]
        {
            (new Regex(@"(?<!\p{L})(?:http[s]?|ftp)://", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"((?<!\p{L})(?:v|ver|version|versie|wersja|build|release|rc|sp)\P{L}?)?\p{Nd}+([\p{Po}\p{Pd}\p{Pc}]\p{Nd}?(rc|b|a|r|sp|k)?\p{Nd}+)+([\p{Po}\p{Pd}\p{Pc}]?[\p{L}\p{Nd}]+)*", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(for\s)?(?<!\p{L})(?:p|v|r|ver|version|versie|wersja|build|release|rc|sp)(?:\P{L}|\P{L}\p{L})?(\p{Nd}|\.\p{Nd})+(?:rc|b|a|r|v|sp)?\p{Nd}?", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"\([^\(\)]*\)|\[[^\[\]]*\]", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(?:\p{Ps}.*\p{Pe}|"".*"")", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"(?<=^|\s)[^\p{L}]+(?=\s|$)", RegexOptions.IgnoreCase | RegexOptions.Compiled | RegexOptions.CultureInvariant), " "),
            (new Regex(@"\P{L}+$", RegexOptions.Compiled | RegexOptions.CultureInvariant), " ")
        };

        private static readonly Regex NameSplitRegex = new Regex(@"[^\p{L}\p{Nd}\+&]+", RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex PublisherSplitRegex = new Regex(@"[^\p{L}\p{Nd}]+", RegexOptions.Compiled | RegexOptions.CultureInvariant);
        private static readonly Regex StripNonAlphaNumRegex = new Regex(@"[^\p{L}\p{Nd}]", RegexOptions.Compiled | RegexOptions.CultureInvariant);

        public static string RemoveNoise(string value, bool isPublisher)
        {
            if (string.IsNullOrWhiteSpace(value)) return string.Empty;
            string result = value.Normalize(NormalizationForm.FormC).Trim();
            int atIndex = result.Length >= 3 ? result.IndexOf("@@", 3, StringComparison.Ordinal) : -1;
            if (atIndex >= 0) result = result.Substring(0, atIndex).Trim();

            while (result.Length >= 2 &&
                ((result[0] == '"' && result[result.Length - 1] == '"') ||
                 (result[0] == '(' && result[result.Length - 1] == ')')))
            {
                result = result.Substring(1, result.Length - 2).Trim();
            }

            var rules = isPublisher ? PublisherNoiseRules : NameNoiseRules;
            for (int i = 0; i < rules.Length; i++)
            {
                result = rules[i].Pattern.Replace(result, rules[i].Replacement);
            }
            return result.Trim();
        }

        public static string NormalizeTokenString(string value, bool isPublisher)
        {
            string cleaned = RemoveNoise(value, isPublisher);
            if (string.IsNullOrWhiteSpace(cleaned)) return string.Empty;

            string[] tokens = (isPublisher ? PublisherSplitRegex : NameSplitRegex).Split(cleaned);
            var sb = new StringBuilder(cleaned.Length);
            int tokenCount = 0;
            for (int i = 0; i < tokens.Length; i++)
            {
                string token = tokens[i];
                if (string.IsNullOrWhiteSpace(token)) continue;
                if (tokenCount > 0 && LegalEntitySuffixes.Contains(token.ToUpperInvariant()))
                {
                    if (isPublisher) break;
                    continue;
                }
                sb.Append(token);
                tokenCount++;
            }
            if (sb.Length == 0) return string.Empty;
            return StripNonAlphaNumRegex.Replace(sb.ToString(), string.Empty);
        }

        public static object ConvertScalarType(object value, string fieldName)
        {
            value = Unwrap(value);
            if (value == null) return null;

            if (value is IDictionary dict)
            {
                var result = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                foreach (DictionaryEntry entry in dict)
                {
                    string keyName = Convert.ToString(entry.Key, CultureInfo.InvariantCulture) ?? string.Empty;
                    result[entry.Key] = ConvertScalarType(entry.Value, keyName);
                }
                return result;
            }

            if (value is IEnumerable seq && !(value is string))
            {
                int cap = seq is ICollection col ? col.Count : 4;
                var list = new List<object>(cap);
                foreach (object item in seq)
                {
                    list.Add(ConvertScalarType(item, fieldName));
                }
                return list.ToArray();
            }

            if (fieldName != null && IntegerFields.Contains(fieldName))
            {
                string text = value is IFormattable fmt ? fmt.ToString(null, CultureInfo.InvariantCulture) : value.ToString();
                if (long.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out long parsed))
                    return parsed;
                Match hex = HexIntRegex.Match(text ?? string.Empty);
                if (hex.Success && long.TryParse(hex.Groups["Digits"].Value, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out parsed) && parsed >= 0)
                    return hex.Groups["Sign"].Value == "-" ? -parsed : parsed;
                return value;
            }

            if (fieldName != null && BooleanFields.Contains(fieldName))
            {
                string text = value.ToString();
                if (bool.TryParse(text, out bool parsedBool)) return parsedBool;
                return value;
            }

            if (value is IFormattable formattable)
                return formattable.ToString(null, CultureInfo.InvariantCulture);

            return value.ToString();
        }

        public static string ExtractSchemaHeader(string content, out int? headerLine)
        {
            headerLine = null;
            if (string.IsNullOrEmpty(content)) return null;
            ReadOnlySpan<char> span = content.AsSpan();
            int pos = 0;
            int len = span.Length;
            int lineNum = 0;
            while (pos <= len)
            {
                lineNum++;
                int nl = pos < len ? span.Slice(pos).IndexOfAny('\r', '\n') : -1;
                ReadOnlySpan<char> line;
                int nextPos;
                if (nl < 0)
                {
                    line = span.Slice(pos);
                    nextPos = len + 1;
                }
                else
                {
                    line = span.Slice(pos, nl);
                    nextPos = pos + nl + 1;
                    if (span[pos + nl] == '\r' && nextPos < len && span[nextPos] == '\n') nextPos++;
                }
                pos = nextPos;

                ReadOnlySpan<char> trimmed = line.TrimStart();
                if (trimmed.Length > 0 && trimmed[0] == '#' && trimmed.IndexOf("yaml-language-server", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    Match m = SchemaHeaderRegex.Match(line.ToString());
                    if (m.Success)
                    {
                        headerLine = lineNum;
                        return m.Groups["Url"].Value;
                    }
                }
            }
            return null;
        }

        public static IDictionary MergeDictionary(IDictionary baseDict, IDictionary overrideDict)
        {
            IDictionary result = (IDictionary)CopyValue(baseDict, 100);
            foreach (DictionaryEntry entry in overrideDict)
            {
                object key = entry.Key;
                object ovVal = Unwrap(entry.Value);
                if (result.Contains(key) && Unwrap(result[key]) is IDictionary baseChild && ovVal is IDictionary ovChild)
                {
                    result[key] = MergeDictionary(baseChild, ovChild);
                }
                else
                {
                    result[key] = CopyValue(entry.Value, 100);
                }
            }
            return result;
        }

        public static void MoveCommonDictionaryValues(IDictionary[] installers, IDictionary defaults, int maximumDepth, int depth)
        {
            if (installers == null || installers.Length == 0 || depth >= maximumDepth) return;
            var allKeys = new List<string>();
            var seenKeys = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 0; i < installers.Length; i++)
            {
                foreach (object k in installers[i].Keys)
                {
                    string ks = Convert.ToString(k, CultureInfo.InvariantCulture) ?? string.Empty;
                    if (seenKeys.Add(ks)) allKeys.Add(ks);
                }
            }

            for (int ki = 0; ki < allKeys.Count; ki++)
            {
                string key = allKeys[ki];
                bool allPresent = true;
                for (int i = 0; i < installers.Length; i++)
                {
                    if (!installers[i].Contains(key)) { allPresent = false; break; }
                }
                if (!allPresent) continue;

                object[] values = new object[installers.Length];
                bool allDict = true;
                for (int i = 0; i < installers.Length; i++)
                {
                    object v = Unwrap(installers[i][key]);
                    values[i] = v;
                    if (!(v is IDictionary)) allDict = false;
                }

                bool atomicDependencies = depth == 0 && string.Equals(key, "Dependencies", StringComparison.Ordinal);
                if (!atomicDependencies && allDict)
                {
                    IDictionary[] childDicts = new IDictionary[values.Length];
                    for (int i = 0; i < values.Length; i++) childDicts[i] = (IDictionary)values[i];
                    var childDefaults = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                    MoveCommonDictionaryValues(childDicts, childDefaults, maximumDepth, depth + 1);
                    if (childDefaults.Count > 0) defaults[key] = childDefaults;
                    for (int i = 0; i < installers.Length; i++)
                    {
                        if (childDicts[i].Count == 0) installers[i].Remove(key);
                    }
                    continue;
                }

                object first = values[0];
                bool allEqual = true;
                for (int i = 1; i < values.Length; i++)
                {
                    if (!ValuesEqual(first, values[i])) { allEqual = false; break; }
                }
                if (allEqual)
                {
                    defaults[key] = CopyValue(first, 100);
                    for (int i = 0; i < installers.Length; i++) installers[i].Remove(key);
                }
            }
        }

        public static void RemoveEmptyValues(IDictionary dict)
        {
            if (dict == null || dict.Count == 0) return;
            object[] keys = new object[dict.Count];
            dict.Keys.CopyTo(keys, 0);
            for (int i = 0; i < keys.Length; i++)
            {
                object key = keys[i];
                object value = Unwrap(dict[key]);
                if (value is IDictionary childDict)
                {
                    RemoveEmptyValues(childDict);
                    if (childDict.Count == 0) dict.Remove(key);
                }
                else if (value is IList list)
                {
                    var kept = new List<object>(list.Count);
                    for (int j = 0; j < list.Count; j++)
                    {
                        object item = Unwrap(list[j]);
                        if (item == null) continue;
                        if (item is IDictionary itemDict)
                        {
                            RemoveEmptyValues(itemDict);
                            if (itemDict.Count == 0) continue;
                        }
                        kept.Add(list[j]);
                    }
                    if (kept.Count == 0) dict.Remove(key);
                    else if (kept.Count != list.Count) dict[key] = kept.ToArray();
                }
            }
        }

        private static object Unwrap(object value)
        {
            if (value is PSObject pso && !(pso.BaseObject is PSCustomObject)) return pso.BaseObject;
            return value;
        }

        private static object CopyValue(object value, int depth)
        {
            if (value == null) return null;
            bool isCustom = false;
            PSObject pso = value as PSObject;
            if (pso != null)
            {
                if (pso.BaseObject is PSCustomObject) isCustom = true;
                else { value = pso.BaseObject; if (value == null) return null; }
            }
            if (value is IDictionary dict)
            {
                if (depth <= 0) throw new InvalidOperationException("The object exceeds the copy depth limit or contains a cycle.");
                IDictionary copy = dict is Hashtable ht ? (IDictionary)ht.Clone() : new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                copy.Clear();
                foreach (DictionaryEntry e in dict) copy[e.Key] = CopyValue(e.Value, depth - 1);
                return copy;
            }
            if (value is IEnumerable seq && !(value is string))
            {
                if (depth <= 0) throw new InvalidOperationException("The object exceeds the copy depth limit or contains a cycle.");
                int cap = seq is ICollection col ? col.Count : 4;
                var list = new List<object>(cap);
                foreach (object item in seq) list.Add(CopyValue(item, depth - 1));
                return list.ToArray();
            }
            if (isCustom)
            {
                if (depth <= 0) throw new InvalidOperationException("The object exceeds the copy depth limit or contains a cycle.");
                var res = new PSObject();
                foreach (PSPropertyInfo prop in pso.Properties) res.Properties.Add(new PSNoteProperty(prop.Name, CopyValue(prop.Value, depth - 1)));
                return res;
            }
            return value;
        }

        private static bool ValuesEqual(object left, object right)
        {
            left = Unwrap(left);
            right = Unwrap(right);
            if (left == null || right == null) return left == null && right == null;
            if (ReferenceEquals(left, right)) return true;
            if (left is IDictionary ld)
            {
                if (!(right is IDictionary rd) || ld.Count != rd.Count) return false;
                var map = new Dictionary<object, object>(rd.Count);
                foreach (DictionaryEntry e in rd) map[e.Key] = e.Value;
                foreach (DictionaryEntry e in ld)
                {
                    if (!map.TryGetValue(e.Key, out object rv) || !ValuesEqual(e.Value, rv)) return false;
                }
                return true;
            }
            if (left is IEnumerable le && !(left is string))
            {
                if (!(right is IEnumerable re) || right is string) return false;
                IEnumerator e1 = le.GetEnumerator();
                IEnumerator e2 = re.GetEnumerator();
                try
                {
                    while (true)
                    {
                        bool m1 = e1.MoveNext(), m2 = e2.MoveNext();
                        if (m1 != m2) return false;
                        if (!m1) return true;
                        if (!ValuesEqual(e1.Current, e2.Current)) return false;
                    }
                }
                finally { (e1 as IDisposable)?.Dispose(); (e2 as IDisposable)?.Dispose(); }
            }
            if (left is string ls) return right is string rs && string.Equals(ls, rs, StringComparison.Ordinal);
            if (right is string) return false;
            if (left.GetType() == right.GetType()) return left.Equals(right);
            TypeCode lc = Type.GetTypeCode(left.GetType()), rc = Type.GetTypeCode(right.GetType());
            if (lc >= TypeCode.SByte && lc <= TypeCode.Decimal && rc >= TypeCode.SByte && rc <= TypeCode.Decimal)
            {
                if (left is float || left is double || right is float || right is double)
                    return Convert.ToDouble(left, CultureInfo.InvariantCulture) == Convert.ToDouble(right, CultureInfo.InvariantCulture);
                return Convert.ToDecimal(left, CultureInfo.InvariantCulture) == Convert.ToDecimal(right, CultureInfo.InvariantCulture);
            }
            return left.Equals(right);
        }
    }

    /// <summary>
    /// Portable RFC 5646 / BCP-47 language tag well-formedness validator (replaces Windows bcp47mrm/bcp47langs P/Invoke).
    /// </summary>
    public static class ManifestLocale
    {
        private static readonly HashSet<string> GrandfatheredTags = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            // Irregular (RFC 5646 section 2.1)
            "en-GB-oed", "i-ami", "i-bnn", "i-default", "i-enochian", "i-hak", "i-klingon",
            "i-lux", "i-mingo", "i-navajo", "i-pwn", "i-tao", "i-tay", "i-tsu",
            "sgn-BE-FR", "sgn-BE-NL", "sgn-CH-DE",
            // Regular (RFC 5646 section 2.1)
            "art-lojban", "cel-gaulish", "no-bok", "no-nyn",
            "zh-guoyu", "zh-hakka", "zh-min", "zh-min-nan", "zh-xiang"
        };

        public static bool IsWellFormed(string value)
        {
            if (string.IsNullOrEmpty(value)) return false;
            if (GrandfatheredTags.Contains(value)) return true;

            string[] parts = value.Split('-');
            for (int i = 0; i < parts.Length; i++)
            {
                if (parts[i].Length == 0) return false;
                if (!IsAllAsciiAlnum(parts[i])) return false;
            }

            int pos = 0;
            // Top-level privateuse: "x" 1*("-" 1*8alphanum)
            if (parts[0].Length == 1 && (parts[0][0] == 'x' || parts[0][0] == 'X'))
            {
                return ParsePrivateUse(parts, ref pos) && pos == parts.Length;
            }

            // language = 2*3ALPHA ["-" extlang] / 4ALPHA / 5*8ALPHA
            string lang = parts[pos];
            if (!IsAllAsciiAlpha(lang) || lang.Length < 2 || lang.Length > 8) return false;
            pos++;

            if (lang.Length <= 3)
            {
                int extCount = 0;
                while (pos < parts.Length && extCount < 3 && parts[pos].Length == 3 && IsAllAsciiAlpha(parts[pos]))
                {
                    pos++;
                    extCount++;
                }
            }

            // optional script = 4ALPHA
            if (pos < parts.Length && parts[pos].Length == 4 && IsAllAsciiAlpha(parts[pos]))
            {
                pos++;
            }

            // optional region = 2ALPHA / 3DIGIT
            if (pos < parts.Length &&
                ((parts[pos].Length == 2 && IsAllAsciiAlpha(parts[pos])) ||
                 (parts[pos].Length == 3 && IsAllAsciiDigit(parts[pos]))))
            {
                pos++;
            }

            // *("-" variant) where variant = 5*8alphanum / (DIGIT 3alphanum)
            HashSet<string> seenVariants = null;
            while (pos < parts.Length && IsVariant(parts[pos]))
            {
                if (seenVariants == null) seenVariants = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                if (!seenVariants.Add(parts[pos])) return false;
                pos++;
            }

            // *("-" extension) where extension = singleton 1*("-" 2*8alphanum)
            HashSet<char> seenSingletons = null;
            while (pos < parts.Length && parts[pos].Length == 1)
            {
                char s = char.ToLowerInvariant(parts[pos][0]);
                if (s == 'x') break;
                if (!((s >= '0' && s <= '9') || (s >= 'a' && s <= 'z'))) return false;
                if (seenSingletons == null) seenSingletons = new HashSet<char>();
                if (!seenSingletons.Add(s)) return false;
                pos++;
                int extSubtags = 0;
                while (pos < parts.Length && parts[pos].Length >= 2 && parts[pos].Length <= 8)
                {
                    pos++;
                    extSubtags++;
                }
                if (extSubtags == 0) return false;
            }

            // optional privateuse
            if (pos < parts.Length && parts[pos].Length == 1 && (parts[pos][0] == 'x' || parts[pos][0] == 'X'))
            {
                if (!ParsePrivateUse(parts, ref pos)) return false;
            }

            return pos == parts.Length;
        }

        private static bool ParsePrivateUse(string[] parts, ref int pos)
        {
            pos++; // skip 'x'
            int count = 0;
            while (pos < parts.Length && parts[pos].Length >= 1 && parts[pos].Length <= 8)
            {
                pos++;
                count++;
            }
            return count > 0;
        }

        private static bool IsVariant(string s)
        {
            if (s.Length >= 5 && s.Length <= 8) return true;
            return s.Length == 4 && s[0] >= '0' && s[0] <= '9';
        }

        private static bool IsAllAsciiAlpha(string s)
        {
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) return false;
            }
            return true;
        }

        private static bool IsAllAsciiDigit(string s)
        {
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (c < '0' || c > '9') return false;
            }
            return true;
        }

        private static bool IsAllAsciiAlnum(string s)
        {
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))) return false;
            }
            return true;
        }
    }
}
