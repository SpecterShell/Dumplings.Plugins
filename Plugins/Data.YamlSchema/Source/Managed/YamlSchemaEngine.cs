// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Globalization;
using System.Management.Automation;
using System.Text.RegularExpressions;

namespace Dumplings.YamlSchema
{
    public static class YamlSchemaEngine
    {
        private static readonly ConcurrentDictionary<string, Regex> PatternCache = new ConcurrentDictionary<string, Regex>(StringComparer.Ordinal);
        private static readonly Regex NumberKeyRegex = new Regex(
            @"\A(?<Sign>-?)(?<Integer>[0-9]+)(?:\.(?<Fraction>[0-9]+))?(?:[eE](?<Exponent>[+-]?[0-9]+))?\z",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        public static object ExpandSchema(object inputObject, object rootObject, Func<object, string, object> resolveRef, int maximumDepth)
        {
            var stack = new HashSet<string>(StringComparer.Ordinal);
            return ExpandNode(inputObject, rootObject, resolveRef, stack, 0, maximumDepth);
        }

        private static object ExpandNode(object inputObject, object rootObject, Func<object, string, object> resolveRef, HashSet<string> stack, int depth, int maximumDepth)
        {
            if (depth > maximumDepth)
                throw new InvalidOperationException($"Schema expansion exceeded the maximum depth of {maximumDepth}");

            inputObject = Unwrap(inputObject);
            if (inputObject is IDictionary dict)
            {
                if (dict.Contains("$ref"))
                {
                    string reference = Convert.ToString(Unwrap(dict["$ref"]), CultureInfo.InvariantCulture) ?? string.Empty;
                    if (!stack.Add(reference))
                        throw new InvalidOperationException($"Cyclic schema reference detected at '{reference}'");
                    try
                    {
                        object target = resolveRef(rootObject, reference);
                        return ExpandNode(target, rootObject, resolveRef, stack, depth + 1, maximumDepth);
                    }
                    finally
                    {
                        stack.Remove(reference);
                    }
                }

                var result = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                foreach (DictionaryEntry entry in dict)
                {
                    result[entry.Key] = ExpandNode(entry.Value, rootObject, resolveRef, stack, depth + 1, maximumDepth);
                }
                return result;
            }

            if (inputObject is IEnumerable seq && !(inputObject is string))
            {
                int cap = seq is ICollection col ? col.Count : 4;
                var list = new List<object>(cap);
                foreach (object item in seq)
                {
                    list.Add(ExpandNode(item, rootObject, resolveRef, stack, depth + 1, maximumDepth));
                }
                return list.ToArray();
            }

            return inputObject;
        }

        public static object SortObject(object inputObject, IDictionary schema, IDictionary rootSchema, Func<object, string, object> resolveRef)
        {
            var refCache = new Dictionary<string, object>(StringComparer.Ordinal);
            return SortNode(inputObject, schema, rootSchema, resolveRef, refCache);
        }

        private static object SortNode(object inputObject, IDictionary schema, IDictionary rootSchema, Func<object, string, object> resolveRef, Dictionary<string, object> refCache)
        {
            if (schema != null && schema.Contains("$ref"))
            {
                string reference = Convert.ToString(Unwrap(schema["$ref"]), CultureInfo.InvariantCulture) ?? string.Empty;
                if (!refCache.TryGetValue(reference, out object resolved))
                {
                    resolved = Unwrap(resolveRef(rootSchema, reference));
                    refCache[reference] = resolved;
                }
                schema = resolved as IDictionary;
            }

            inputObject = Unwrap(inputObject);
            if (inputObject is IDictionary dict)
            {
                var output = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                if (schema != null && schema.Contains("properties") && Unwrap(schema["properties"]) is IDictionary props)
                {
                    foreach (DictionaryEntry prop in props)
                    {
                        object key = prop.Key;
                        if (dict.Contains(key))
                        {
                            IDictionary childSchema = Unwrap(prop.Value) as IDictionary;
                            output[key] = SortNode(dict[key], childSchema, rootSchema, resolveRef, refCache);
                        }
                    }
                }
                foreach (DictionaryEntry entry in dict)
                {
                    if (!output.Contains(entry.Key))
                    {
                        output[entry.Key] = CopyValue(entry.Value, 100);
                    }
                }
                return output;
            }

            if (inputObject is IEnumerable seq && !(inputObject is string))
            {
                IDictionary itemSchema = (schema != null && schema.Contains("items")) ? Unwrap(schema["items"]) as IDictionary : null;
                int cap = seq is ICollection col ? col.Count : 4;
                var list = new List<object>(cap);
                foreach (object item in seq)
                {
                    list.Add(SortNode(item, itemSchema, rootSchema, resolveRef, refCache));
                }
                return list.ToArray();
            }

            return inputObject;
        }

        public static PSObject[] Validate(
            object inputObject,
            IDictionary schema,
            IDictionary rootSchema,
            string objectPath,
            string schemaPath,
            bool validatePropertyNames,
            int maximumDepth,
            Func<object, string, object> resolveRef)
        {
            var stack = new HashSet<string>(StringComparer.Ordinal);
            var refCache = new Dictionary<string, object>(StringComparer.Ordinal);
            var diagnostics = new List<PSObject>();
            ValidateNode(inputObject, schema, rootSchema, objectPath, schemaPath, validatePropertyNames, stack, refCache, 0, maximumDepth, resolveRef, diagnostics);
            return diagnostics.ToArray();
        }

        private static void ValidateNode(
            object inputObject,
            IDictionary schema,
            IDictionary rootSchema,
            string objectPath,
            string schemaPath,
            bool validatePropertyNames,
            HashSet<string> referenceStack,
            Dictionary<string, object> referenceCache,
            int depth,
            int maximumDepth,
            Func<object, string, object> resolveRef,
            List<PSObject> diagnostics)
        {
            if (depth > maximumDepth)
            {
                diagnostics.Add(NewDiagnostic("$ref", "MaximumDepth", $"Schema validation exceeded the maximum depth of {maximumDepth}.", null, null, objectPath, schemaPath));
                return;
            }

            if (schema.Contains("$ref"))
            {
                string reference = Convert.ToString(Unwrap(schema["$ref"]), CultureInfo.InvariantCulture) ?? string.Empty;
                string refKey = reference + "|" + objectPath;
                if (!referenceStack.Add(refKey))
                {
                    diagnostics.Add(NewDiagnostic("$ref", "Cycle", $"Cyclic schema reference detected at '{reference}'.", null, null, objectPath, schemaPath));
                    return;
                }
                try
                {
                    if (!referenceCache.TryGetValue(reference, out object resolved))
                    {
                        resolved = Unwrap(resolveRef(rootSchema, reference));
                        referenceCache[reference] = resolved;
                    }
                    if (!(resolved is IDictionary resolvedDict))
                        throw new InvalidOperationException($"Schema reference '{reference}' did not resolve to an object.");
                    ValidateNode(inputObject, resolvedDict, rootSchema, objectPath, reference, validatePropertyNames, referenceStack, referenceCache, depth + 1, maximumDepth, resolveRef, diagnostics);
                    return;
                }
                catch (Exception ex)
                {
                    Exception baseEx = ex is RuntimeException re && re.InnerException != null ? re.InnerException : ex;
                    diagnostics.Add(NewDiagnostic("$ref", "InvalidReference", baseEx.Message, null, null, objectPath, schemaPath));
                    return;
                }
                finally
                {
                    referenceStack.Remove(refKey);
                }
            }

            inputObject = Unwrap(inputObject);

            if (schema.Contains("oneOf"))
            {
                int matches = 0;
                object oneOfVal = Unwrap(schema["oneOf"]);
                var scratch = new List<PSObject>();
                foreach (object alt in ToSequence(oneOfVal))
                {
                    if (Unwrap(alt) is IDictionary altDict)
                    {
                        scratch.Clear();
                        ValidateNode(inputObject, altDict, rootSchema, objectPath, schemaPath + "/oneOf", validatePropertyNames, referenceStack, referenceCache, depth + 1, maximumDepth, resolveRef, scratch);
                        if (scratch.Count == 0) matches++;
                    }
                }
                if (matches != 1)
                {
                    diagnostics.Add(NewDiagnostic("oneOf", "MatchCount", $"Value must match exactly one schema alternative; matched {matches}.", null, inputObject, objectPath, schemaPath + "/oneOf"));
                }
            }

            if (schema.Contains("not") && Unwrap(schema["not"]) is IDictionary notDict)
            {
                var scratch = new List<PSObject>();
                ValidateNode(inputObject, notDict, rootSchema, objectPath, schemaPath + "/not", validatePropertyNames, referenceStack, referenceCache, depth + 1, maximumDepth, resolveRef, scratch);
                if (scratch.Count == 0)
                {
                    diagnostics.Add(NewDiagnostic("not", "ProhibitedMatch", "Value matches a prohibited schema.", null, inputObject, objectPath, schemaPath + "/not"));
                }
            }

            if (schema.Contains("type"))
            {
                object typeVal = Unwrap(schema["type"]);
                List<string> allowed = ExtractStringList(typeVal);
                if (allowed.Count > 0)
                {
                    string actualType = GetJsonType(inputObject);
                    bool matched = false;
                    bool allowsNumber = false;
                    for (int i = 0; i < allowed.Count; i++)
                    {
                        string t = allowed[i];
                        if (string.Equals(t, actualType, StringComparison.Ordinal)) { matched = true; break; }
                        if (string.Equals(t, "number", StringComparison.Ordinal)) allowsNumber = true;
                    }
                    if (!matched && !(actualType == "integer" && allowsNumber))
                    {
                        diagnostics.Add(NewDiagnostic("type", "TypeMismatch", $"Expected type '{string.Join("|", allowed)}', found '{actualType}'.", null, inputObject, objectPath, schemaPath + "/type"));
                        return;
                    }
                }
            }

            if (schema.Contains("enum"))
            {
                bool found = false;
                foreach (object allowedVal in ToSequence(Unwrap(schema["enum"])))
                {
                    if (AreSchemaValuesEqual(inputObject, allowedVal)) { found = true; break; }
                }
                if (!found)
                {
                    diagnostics.Add(NewDiagnostic("enum", "NotAllowed", "Value is not in the allowed enumeration.", null, inputObject, objectPath, schemaPath + "/enum"));
                }
            }

            if (schema.Contains("const"))
            {
                object constVal = Unwrap(schema["const"]);
                if (!AreSchemaValuesEqual(inputObject, constVal))
                {
                    diagnostics.Add(NewDiagnostic("const", "NotEqual", $"Value must equal '{constVal}'.", null, inputObject, objectPath, schemaPath + "/const"));
                }
            }

            if (inputObject == null) return;

            if (inputObject is IDictionary objDict)
            {
                if (schema.Contains("required"))
                {
                    foreach (object reqObj in ToSequence(Unwrap(schema["required"])))
                    {
                        string req = Convert.ToString(Unwrap(reqObj), CultureInfo.InvariantCulture);
                        if (req != null && !objDict.Contains(req))
                        {
                            diagnostics.Add(NewDiagnostic("required", "MissingProperty", $"Required property '{req}' is missing.", req, null, objectPath, schemaPath + "/required"));
                        }
                    }
                }

                if (schema.Contains("properties") && Unwrap(schema["properties"]) is IDictionary props)
                {
                    // Build O(1) exact and case-insensitive key maps for this properties schema.
                    var exactMap = new Dictionary<string, IDictionary>(props.Count, StringComparer.Ordinal);
                    Dictionary<string, KeyValuePair<string, IDictionary>> ciMap = null;
                    foreach (DictionaryEntry p in props)
                    {
                        string pKey = Convert.ToString(p.Key, CultureInfo.InvariantCulture);
                        if (pKey == null) continue;
                        IDictionary pSchema = Unwrap(p.Value) as IDictionary;
                        exactMap[pKey] = pSchema;
                        if (validatePropertyNames)
                        {
                            ciMap ??= new Dictionary<string, KeyValuePair<string, IDictionary>>(props.Count, StringComparer.OrdinalIgnoreCase);
                            if (!ciMap.ContainsKey(pKey)) ciMap[pKey] = new KeyValuePair<string, IDictionary>(pKey, pSchema);
                        }
                    }

                    bool forbidAdditional = schema.Contains("additionalProperties") && Equals(Unwrap(schema["additionalProperties"]), false);

                    foreach (DictionaryEntry entry in objDict)
                    {
                        string key = Convert.ToString(entry.Key, CultureInfo.InvariantCulture) ?? string.Empty;
                        if (exactMap.TryGetValue(key, out IDictionary childSchema))
                        {
                            if (childSchema != null)
                            {
                                ValidateNode(entry.Value, childSchema, rootSchema, objectPath + "." + key, schemaPath + "/properties/" + key, validatePropertyNames, referenceStack, referenceCache, depth + 1, maximumDepth, resolveRef, diagnostics);
                            }
                            continue;
                        }

                        if (validatePropertyNames && ciMap != null && ciMap.TryGetValue(key, out KeyValuePair<string, IDictionary> expected))
                        {
                            diagnostics.Add(NewDiagnostic("properties", "PropertyNameCase", $"Property '{key}' has incorrect casing; expected '{expected.Key}'.", key, null, objectPath, schemaPath + "/properties"));
                            if (expected.Value != null)
                            {
                                ValidateNode(entry.Value, expected.Value, rootSchema, objectPath + "." + key, schemaPath + "/properties/" + expected.Key, validatePropertyNames, referenceStack, referenceCache, depth + 1, maximumDepth, resolveRef, diagnostics);
                            }
                        }
                        else if (validatePropertyNames || forbidAdditional)
                        {
                            diagnostics.Add(NewDiagnostic("properties", "UnknownProperty", $"Property '{key}' is not defined by the schema.", key, null, objectPath, schemaPath + "/properties"));
                        }
                    }
                }
            }
            else if (inputObject is IEnumerable seq && !(inputObject is string))
            {
                List<object> items = MaterializeList(seq);
                if (schema.Contains("minItems"))
                {
                    int minItems = Convert.ToInt32(Unwrap(schema["minItems"]), CultureInfo.InvariantCulture);
                    if (items.Count < minItems)
                        diagnostics.Add(NewDiagnostic("minItems", "TooFewItems", $"Array contains fewer than {minItems} items.", null, null, objectPath, schemaPath + "/minItems"));
                }
                if (schema.Contains("maxItems"))
                {
                    int maxItems = Convert.ToInt32(Unwrap(schema["maxItems"]), CultureInfo.InvariantCulture);
                    if (items.Count > maxItems)
                        diagnostics.Add(NewDiagnostic("maxItems", "TooManyItems", $"Array contains more than {maxItems} items.", null, null, objectPath, schemaPath + "/maxItems"));
                }
                if (schema.Contains("uniqueItems") && IsTruthy(Unwrap(schema["uniqueItems"])))
                {
                    for (int leftIdx = 0; leftIdx < items.Count; leftIdx++)
                    {
                        for (int rightIdx = leftIdx + 1; rightIdx < items.Count; rightIdx++)
                        {
                            if (AreSchemaValuesEqual(items[leftIdx], items[rightIdx]))
                            {
                                diagnostics.Add(NewDiagnostic("uniqueItems", "DuplicateItem", "Array items must be unique.", null, items[rightIdx], $"{objectPath}[{rightIdx}]", schemaPath + "/uniqueItems"));
                            }
                        }
                    }
                }
                if (schema.Contains("items") && Unwrap(schema["items"]) is IDictionary itemSchema)
                {
                    for (int i = 0; i < items.Count; i++)
                    {
                        ValidateNode(items[i], itemSchema, rootSchema, $"{objectPath}[{i}]", schemaPath + "/items", validatePropertyNames, referenceStack, referenceCache, depth + 1, maximumDepth, resolveRef, diagnostics);
                    }
                }
            }
            else if (inputObject is string str)
            {
                if (schema.Contains("minLength"))
                {
                    int minLen = Convert.ToInt32(Unwrap(schema["minLength"]), CultureInfo.InvariantCulture);
                    if (str.Length < minLen)
                        diagnostics.Add(NewDiagnostic("minLength", "TooShort", $"String is shorter than {minLen} characters.", null, str, objectPath, schemaPath + "/minLength"));
                }
                if (schema.Contains("maxLength"))
                {
                    int maxLen = Convert.ToInt32(Unwrap(schema["maxLength"]), CultureInfo.InvariantCulture);
                    if (str.Length > maxLen)
                        diagnostics.Add(NewDiagnostic("maxLength", "TooLong", $"String is longer than {maxLen} characters.", null, str, objectPath, schemaPath + "/maxLength"));
                }
                if (schema.Contains("pattern"))
                {
                    string pat = Convert.ToString(Unwrap(schema["pattern"]), CultureInfo.InvariantCulture);
                    if (pat != null)
                    {
                        // Match PowerShell -notmatch (case-insensitive by default unless pattern overrides).
                        Regex rx = PatternCache.GetOrAdd(pat, static p => new Regex(p, RegexOptions.IgnoreCase | RegexOptions.Compiled));
                        if (!rx.IsMatch(str))
                            diagnostics.Add(NewDiagnostic("pattern", "PatternMismatch", "String does not match the required pattern.", null, str, objectPath, schemaPath + "/pattern"));
                    }
                }
                if (schema.Contains("format") && string.Equals(Convert.ToString(Unwrap(schema["format"]), CultureInfo.InvariantCulture), "date", StringComparison.Ordinal))
                {
                    if (!DateTime.TryParseExact(str, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out _))
                        diagnostics.Add(NewDiagnostic("format", "InvalidDate", "String is not a valid ISO date.", null, str, objectPath, schemaPath + "/format"));
                }
            }
            else if (inputObject is ValueType && !(inputObject is bool))
            {
                if (schema.Contains("minimum"))
                {
                    object minVal = Unwrap(schema["minimum"]);
                    if (CompareNumericValue(inputObject, minVal) < 0)
                        diagnostics.Add(NewDiagnostic("minimum", "BelowMinimum", $"Number is below the minimum {minVal}.", null, inputObject, objectPath, schemaPath + "/minimum"));
                }
                if (schema.Contains("maximum"))
                {
                    object maxVal = Unwrap(schema["maximum"]);
                    if (CompareNumericValue(inputObject, maxVal) > 0)
                        diagnostics.Add(NewDiagnostic("maximum", "AboveMaximum", $"Number is above the maximum {maxVal}.", null, inputObject, objectPath, schemaPath + "/maximum"));
                }
                if (schema.Contains("format") && string.Equals(Convert.ToString(Unwrap(schema["format"]), CultureInfo.InvariantCulture), "long", StringComparison.Ordinal))
                {
                    if (!(inputObject is long || inputObject is int || inputObject is short || inputObject is byte))
                        diagnostics.Add(NewDiagnostic("format", "InvalidLong", "Value is not a signed integer.", null, inputObject, objectPath, schemaPath + "/format"));
                }
            }
        }

        public static bool AreSchemaValuesEqual(object left, object right)
        {
            left = Unwrap(left);
            right = Unwrap(right);
            if (left == null || right == null) return left == null && right == null;
            if (ReferenceEquals(left, right)) return true;

            if (left is IDictionary || right is IDictionary)
            {
                if (!(left is IDictionary ld) || !(right is IDictionary rd) || ld.Count != rd.Count) return false;
                var rightFields = new Dictionary<object, object>(rd.Count);
                foreach (DictionaryEntry e in rd) rightFields[e.Key] = e.Value;
                foreach (DictionaryEntry e in ld)
                {
                    if (!rightFields.TryGetValue(e.Key, out object other) || !AreSchemaValuesEqual(e.Value, other)) return false;
                }
                return true;
            }

            bool leftArr = left is IEnumerable && !(left is string);
            bool rightArr = right is IEnumerable && !(right is string);
            if (leftArr || rightArr)
            {
                if (!leftArr || !rightArr) return false;
                List<object> lItems = MaterializeList((IEnumerable)left);
                List<object> rItems = MaterializeList((IEnumerable)right);
                if (lItems.Count != rItems.Count) return false;
                for (int i = 0; i < lItems.Count; i++)
                {
                    if (!AreSchemaValuesEqual(lItems[i], rItems[i])) return false;
                }
                return true;
            }

            Type lt = left.GetType();
            Type rt = right.GetType();
            if (lt == rt) return Equals(left, right);

            TypeCode lc = Type.GetTypeCode(lt);
            TypeCode rc = Type.GetTypeCode(rt);
            if (lc < TypeCode.SByte || lc > TypeCode.Decimal || rc < TypeCode.SByte || rc > TypeCode.Decimal)
                return false;

            if (lc != TypeCode.Single && lc != TypeCode.Double && rc != TypeCode.Single && rc != TypeCode.Double)
                return Convert.ToDecimal(left, CultureInfo.InvariantCulture) == Convert.ToDecimal(right, CultureInfo.InvariantCulture);

            string lk = ConvertToNumberKey(left);
            return lk != null && string.Equals(lk, ConvertToNumberKey(right), StringComparison.Ordinal);
        }

        private static string ConvertToNumberKey(object value)
        {
            string format = (value is double || value is float) ? "R" : "G";
            string text = ((IFormattable)value).ToString(format, CultureInfo.InvariantCulture);
            Match m = NumberKeyRegex.Match(text);
            if (!m.Success) return null;
            string intPart = m.Groups["Integer"].Value;
            string fracPart = m.Groups["Fraction"].Success ? m.Groups["Fraction"].Value : string.Empty;
            string digits = intPart + fracPart;
            string sig = digits.TrimStart('0');
            if (sig.Length == 0) return "0";
            int exp = m.Groups["Exponent"].Success ? int.Parse(m.Groups["Exponent"].Value, CultureInfo.InvariantCulture) : 0;
            int mag = intPart.Length - (digits.Length - sig.Length) + exp;
            return m.Groups["Sign"].Value + sig.TrimEnd('0') + "e" + mag.ToString(CultureInfo.InvariantCulture);
        }

        private static int CompareNumericValue(object left, object right)
        {
            if (left is decimal ld && right is decimal rd) return ld.CompareTo(rd);
            if (left is double || left is float || right is double || right is float)
            {
                return Convert.ToDouble(left, CultureInfo.InvariantCulture).CompareTo(Convert.ToDouble(right, CultureInfo.InvariantCulture));
            }
            return Convert.ToDecimal(left, CultureInfo.InvariantCulture).CompareTo(Convert.ToDecimal(right, CultureInfo.InvariantCulture));
        }

        private static string GetJsonType(object value)
        {
            if (value == null) return "null";
            if (value is IDictionary) return "object";
            if (value is bool) return "boolean";
            if (value is byte || value is sbyte || value is short || value is ushort || value is int || value is uint || value is long || value is ulong) return "integer";
            if (value is float || value is double || value is decimal) return "number";
            if (value is IEnumerable && !(value is string)) return "array";
            if (value is string) return "string";
            return value.GetType().Name;
        }

        private static PSObject NewDiagnostic(string keyword, string reason, string message, string field, object value, string objectPath, string schemaPath)
        {
            var obj = new PSObject();
            obj.TypeNames.Insert(0, "Dumplings.YamlSchema.Diagnostic");
            obj.Properties.Add(new PSNoteProperty("Keyword", keyword));
            obj.Properties.Add(new PSNoteProperty("Reason", reason));
            obj.Properties.Add(new PSNoteProperty("Message", message));
            obj.Properties.Add(new PSNoteProperty("Field", field));
            obj.Properties.Add(new PSNoteProperty("Value", value));
            obj.Properties.Add(new PSNoteProperty("ObjectPath", objectPath));
            obj.Properties.Add(new PSNoteProperty("SchemaPath", schemaPath));
            return obj;
        }

        private static object CopyValue(object value, int depth)
        {
            value = Unwrap(value);
            if (value == null || depth <= 0) return value;
            if (value is IDictionary dict)
            {
                IDictionary copy = dict is Hashtable ht ? (IDictionary)ht.Clone() : new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                copy.Clear();
                foreach (DictionaryEntry e in dict) copy[e.Key] = CopyValue(e.Value, depth - 1);
                return copy;
            }
            if (value is IEnumerable seq && !(value is string))
            {
                var list = new List<object>();
                foreach (object item in seq) list.Add(CopyValue(item, depth - 1));
                return list.ToArray();
            }
            return value;
        }

        private static object Unwrap(object value)
        {
            if (value is PSObject pso && !(pso.BaseObject is PSCustomObject)) return pso.BaseObject;
            return value;
        }

        private static IEnumerable ToSequence(object value)
        {
            if (value == null) return Array.Empty<object>();
            if (value is IEnumerable seq && !(value is string) && !(value is IDictionary)) return seq;
            return new object[] { value };
        }

        private static List<string> ExtractStringList(object value)
        {
            var list = new List<string>(2);
            if (value is string s) { list.Add(s); return list; }
            if (value is IEnumerable seq && !(value is IDictionary))
            {
                foreach (object item in seq)
                {
                    string str = Convert.ToString(Unwrap(item), CultureInfo.InvariantCulture);
                    if (str != null) list.Add(str);
                }
            }
            return list;
        }

        private static List<object> MaterializeList(IEnumerable seq)
        {
            int cap = seq is ICollection col ? col.Count : 4;
            var list = new List<object>(cap);
            foreach (object item in seq) list.Add(item);
            return list;
        }

        private static bool IsTruthy(object value)
        {
            if (value == null) return false;
            if (value is bool b) return b;
            return true;
        }
    }
}
