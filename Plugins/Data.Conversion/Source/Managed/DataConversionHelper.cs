// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Globalization;
using System.Management.Automation;
using System.Xml;

namespace Dumplings.DataConversion
{
    public static class DataConversionHelper
    {
        private const string DepthLimitMessage = "The object exceeds the copy depth limit or contains a cycle.";

        public static object CopyObject(object inputObject, int depth)
        {
            if (inputObject == null) return null;

            bool isCustomObject = false;
            PSObject pso = inputObject as PSObject;
            if (pso != null)
            {
                if (pso.BaseObject is PSCustomObject)
                {
                    isCustomObject = true;
                }
                else
                {
                    inputObject = pso.BaseObject;
                    if (inputObject == null) return null;
                }
            }

            if (inputObject is IDictionary dict)
            {
                if (depth <= 0) throw new InvalidOperationException(DepthLimitMessage);
                IDictionary copy;
                if (dict is Hashtable ht)
                {
                    Hashtable cloned = (Hashtable)ht.Clone();
                    cloned.Clear();
                    copy = cloned;
                }
                else
                {
                    copy = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                }

                bool switchedToExact = false;
                foreach (DictionaryEntry entry in dict)
                {
                    object key = entry.Key;
                    if (!switchedToExact && copy is OrderedDictionary od && od.Contains(key))
                    {
                        var exact = new OrderedDictionary();
                        foreach (DictionaryEntry existing in od) exact.Add(existing.Key, existing.Value);
                        copy = exact;
                        switchedToExact = true;
                    }
                    copy[key] = CopyObject(entry.Value, depth - 1);
                }
                return copy;
            }

            if (inputObject is IEnumerable enumerable && !(inputObject is string))
            {
                if (depth <= 0) throw new InvalidOperationException(DepthLimitMessage);
                int capacity = enumerable is ICollection col ? col.Count : 4;
                var items = new List<object>(capacity);
                foreach (object item in enumerable)
                {
                    items.Add(CopyObject(item, depth - 1));
                }
                return items.ToArray();
            }

            if (isCustomObject)
            {
                if (depth <= 0) throw new InvalidOperationException(DepthLimitMessage);
                var result = new PSObject();
                foreach (PSPropertyInfo prop in pso.Properties)
                {
                    result.Properties.Add(new PSNoteProperty(prop.Name, CopyObject(prop.Value, depth - 1)));
                }
                return result;
            }

            return inputObject;
        }

        public static bool AreEqual(object left, object right)
        {
            left = Unwrap(left);
            right = Unwrap(right);

            if (left == null || right == null) return left == null && right == null;
            if (ReferenceEquals(left, right)) return true;

            if (left is IDictionary ld)
            {
                if (!(right is IDictionary rd) || ld.Count != rd.Count) return false;
                var rightMap = new Dictionary<object, object>(rd.Count);
                foreach (DictionaryEntry entry in rd)
                {
                    rightMap[entry.Key] = entry.Value;
                }
                foreach (DictionaryEntry entry in ld)
                {
                    if (!rightMap.TryGetValue(entry.Key, out object rightVal)) return false;
                    if (!AreEqual(entry.Value, rightVal)) return false;
                }
                return true;
            }

            if (left is IEnumerable le && !(left is string))
            {
                if (!(right is IEnumerable re) || right is string) return false;
                if (left is ICollection lc && right is ICollection rc && lc.Count != rc.Count) return false;
                IEnumerator e1 = le.GetEnumerator();
                IEnumerator e2 = re.GetEnumerator();
                try
                {
                    while (true)
                    {
                        bool m1 = e1.MoveNext();
                        bool m2 = e2.MoveNext();
                        if (m1 != m2) return false;
                        if (!m1) return true;
                        if (!AreEqual(e1.Current, e2.Current)) return false;
                    }
                }
                finally
                {
                    (e1 as IDisposable)?.Dispose();
                    (e2 as IDisposable)?.Dispose();
                }
            }

            if (left is string ls)
            {
                return right is string rs && string.Equals(ls, rs, StringComparison.Ordinal);
            }
            if (right is string) return false;

            if (left.GetType() == right.GetType())
            {
                return left.Equals(right);
            }

            if (IsNumeric(left) && IsNumeric(right))
            {
                return CompareNumeric(left, right);
            }

            return left.Equals(right);
        }

        private static object Unwrap(object value)
        {
            if (value is PSObject pso && !(pso.BaseObject is PSCustomObject))
            {
                return pso.BaseObject;
            }
            return value;
        }

        private static bool IsNumeric(object value)
        {
            TypeCode code = Type.GetTypeCode(value.GetType());
            return code >= TypeCode.SByte && code <= TypeCode.Decimal;
        }

        private static bool CompareNumeric(object left, object right)
        {
            try
            {
                if (left is float || left is double || right is float || right is double)
                {
                    return Convert.ToDouble(left, CultureInfo.InvariantCulture) == Convert.ToDouble(right, CultureInfo.InvariantCulture);
                }
                return Convert.ToDecimal(left, CultureInfo.InvariantCulture) == Convert.ToDecimal(right, CultureInfo.InvariantCulture);
            }
            catch
            {
                return false;
            }
        }

        public static object ParsePropertyList(XmlNode node, List<string> warnings)
        {
            if (node == null) return null;
            switch (node.Name)
            {
                case "dict":
                    {
                        var result = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                        string key = null;
                        foreach (XmlNode child in node.ChildNodes)
                        {
                            string name = child.Name;
                            if (name == "#whitespace" || name == "#comment") continue;
                            if (string.Equals(name, "key", StringComparison.OrdinalIgnoreCase))
                            {
                                key = child.InnerText;
                            }
                            else if (key != null)
                            {
                                result[key] = ParsePropertyList(child, warnings);
                            }
                        }
                        return result;
                    }
                case "array":
                    {
                        var list = new List<object>();
                        foreach (XmlNode child in node.ChildNodes)
                        {
                            string name = child.Name;
                            if (name == "#whitespace" || name == "#comment") continue;
                            list.Add(ParsePropertyList(child, warnings));
                        }
                        return list.ToArray();
                    }
                case "integer":
                    {
                        string text = node.InnerText;
                        if (long.TryParse(text, out long signed)) return signed;
                        if (ulong.TryParse(text, out ulong unsigned)) return unsigned;
                        warnings?.Add($"Failed to parse {text} as signed/unsigned integer, returning as string");
                        return text;
                    }
                case "true": return true;
                case "false": return false;
                case "real": return double.Parse(node.InnerText);
                case "string": return node.InnerText ?? string.Empty;
                case "date": return DateTime.Parse(node.InnerText);
                case "data": return Convert.FromBase64String(node.InnerText);
                case "plist":
                    {
                        var list = new List<object>();
                        foreach (XmlNode child in node.ChildNodes)
                        {
                            string name = child.Name;
                            if (name == "#whitespace" || name == "#comment") continue;
                            list.Add(ParsePropertyList(child, warnings));
                        }
                        return list.Count == 1 ? list[0] : list.ToArray();
                    }
                case "#document":
                    {
                        XmlNode plist = node["plist"];
                        return plist != null ? ParsePropertyList(plist, warnings) : null;
                    }
                default:
                    throw new InvalidOperationException($"Unknown type {node.Name}");
            }
        }
    }
}
