// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;

namespace Dumplings.DataObject
{
    public static class DataObjectHelper
    {
        public static OrderedDictionary ParseIni(string content, string duplicateKeyAction, char[] commentChars, bool ignoreComments)
        {
            var root = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(content)) return root;

            int policy = duplicateKeyAction switch
            {
                "First" => 1,
                "Last" => 2,
                "Error" => 3,
                _ => 0 // Array
            };

            ReadOnlySpan<char> comments = commentChars ?? Array.Empty<char>();
            string sectionName = null;
            OrderedDictionary sectionDict = null;
            int commentCount = 0;
            List<KeyValuePair<OrderedDictionary, string>> multiValueKeys = null;

            ReadOnlySpan<char> span = content.AsSpan();
            int pos = 0;
            int len = span.Length;
            while (pos <= len)
            {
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

                ReadOnlySpan<char> trimmed = line.Trim();
                if (trimmed.IsEmpty) continue;

                // Section header: ^\s*\[(.+)\]\s*$
                if (trimmed.Length >= 3 && trimmed[0] == '[' && trimmed[trimmed.Length - 1] == ']')
                {
                    sectionName = trimmed.Slice(1, trimmed.Length - 2).ToString();
                    if (!root.Contains(sectionName))
                    {
                        sectionDict = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                        root[sectionName] = sectionDict;
                    }
                    else
                    {
                        sectionDict = (OrderedDictionary)root[sectionName];
                    }
                    commentCount = 0;
                    continue;
                }

                // Comment line: ^\s*[<CommentChars>](.*)$
                if (comments.IndexOf(trimmed[0]) >= 0)
                {
                    if (!ignoreComments)
                    {
                        if (sectionDict == null)
                        {
                            sectionName = "_";
                            if (!root.Contains(sectionName))
                            {
                                sectionDict = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                                root[sectionName] = sectionDict;
                            }
                            else
                            {
                                sectionDict = (OrderedDictionary)root[sectionName];
                            }
                        }
                        // Preserve trailing whitespace from original line after the comment character, matching ^\s*[;#](.*)$
                        int leadWs = 0;
                        while (leadWs < line.Length && char.IsWhiteSpace(line[leadWs])) leadWs++;
                        string commentVal = line.Slice(leadWs + 1).ToString();
                        sectionDict["#Comment" + commentCount++] = commentVal;
                    }
                    continue;
                }

                // Key=Value: ^\s*(.+?)\s*=\s*(['"]?)(.*)\2\s*$
                int eq = trimmed.IndexOf('=');
                if (eq > 0)
                {
                    ReadOnlySpan<char> keySpan = trimmed.Slice(0, eq).TrimEnd();
                    if (keySpan.IsEmpty) continue;
                    if (sectionDict == null)
                    {
                        sectionName = "_";
                        if (!root.Contains(sectionName))
                        {
                            sectionDict = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                            root[sectionName] = sectionDict;
                        }
                        else
                        {
                            sectionDict = (OrderedDictionary)root[sectionName];
                        }
                    }

                    ReadOnlySpan<char> valSpan = trimmed.Slice(eq + 1).TrimStart();
                    if (valSpan.Length >= 2)
                    {
                        char first = valSpan[0];
                        if ((first == '\'' || first == '"') && valSpan[valSpan.Length - 1] == first)
                        {
                            valSpan = valSpan.Slice(1, valSpan.Length - 2);
                        }
                    }

                    string key = keySpan.ToString();
                    string value = UnescapeIniValue(valSpan);
                    if (sectionDict.Contains(key))
                    {
                        if (policy == 0) // Array
                        {
                            object existing = sectionDict[key];
                            if (existing is List<object> list)
                            {
                                list.Add(value);
                            }
                            else
                            {
                                var newList = new List<object>(2) { existing, value };
                                sectionDict[key] = newList;
                                multiValueKeys ??= new List<KeyValuePair<OrderedDictionary, string>>();
                                multiValueKeys.Add(new KeyValuePair<OrderedDictionary, string>(sectionDict, key));
                            }
                        }
                        else if (policy == 2) // Last
                        {
                            sectionDict[key] = value;
                        }
                        else if (policy == 3) // Error
                        {
                            throw new InvalidOperationException($"Duplicate INI key '{key}' in section '{sectionName}'.");
                        }
                    }
                    else
                    {
                        sectionDict[key] = value;
                    }
                }
            }

            if (multiValueKeys != null)
            {
                for (int i = 0; i < multiValueKeys.Count; i++)
                {
                    var pair = multiValueKeys[i];
                    if (pair.Key[pair.Value] is List<object> list)
                    {
                        pair.Key[pair.Value] = list.ToArray();
                    }
                }
            }

            return root;
        }

        private static string UnescapeIniValue(ReadOnlySpan<char> span)
        {
            if (span.IsEmpty) return string.Empty;
            if (span.IndexOf('\\') < 0) return span.ToString();
            string s = span.ToString();
            if (s.Contains("\\r", StringComparison.Ordinal)) s = s.Replace("\\r", "\r", StringComparison.Ordinal);
            if (s.Contains("\\n", StringComparison.Ordinal)) s = s.Replace("\\n", "\n", StringComparison.Ordinal);
            return s;
        }
    }
}
