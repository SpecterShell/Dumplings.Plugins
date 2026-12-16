// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Globalization;
using System.IO;
using System.Linq.Expressions;
using System.Management.Automation;
using System.Numerics;
using System.Reflection;

namespace Dumplings.WinGet
{
    /// <summary>
    /// Compiled YamlDotNet node converter matching powershell-yaml 0.4.12 scalar and ordered-mapping
    /// semantics without per-node PowerShell recursion, New-Object churn, or AssemblyLoadContext coupling.
    /// </summary>
    public static class WinGetYamlFast
    {
        private static readonly object InitLock = new object();
        private static volatile bool initialized;
        private static Type mappingType;
        private static Type sequenceType;
        private static Type scalarType;
        private static Func<object> createStream;
        private static Action<object, TextReader> loadStream;
        private static Func<object, IList> getDocuments;
        private static Func<object, object> getRootNode;
        private static Func<object, IEnumerable> getMappingChildren;
        private static Func<object, IList> getSequenceChildren;
        private static Func<object, string> getScalarValue;
        private static Func<object, string> getScalarTag;
        private static Func<object, int> getScalarStyle;
        private static Func<object, object> getPairKey;
        private static Func<object, object> getPairValue;

        public static void Initialize(Type yamlStreamType)
        {
            if (initialized) return;
            lock (InitLock)
            {
                if (initialized) return;
                Assembly asm = yamlStreamType.Assembly;
                mappingType = asm.GetType("YamlDotNet.RepresentationModel.YamlMappingNode", true);
                sequenceType = asm.GetType("YamlDotNet.RepresentationModel.YamlSequenceNode", true);
                scalarType = asm.GetType("YamlDotNet.RepresentationModel.YamlScalarNode", true);
                Type docType = asm.GetType("YamlDotNet.RepresentationModel.YamlDocument", true);
                Type nodeType = asm.GetType("YamlDotNet.RepresentationModel.YamlNode", true);

                createStream = Expression.Lambda<Func<object>>(Expression.New(yamlStreamType)).Compile();

                ParameterExpression streamParam = Expression.Parameter(typeof(object), "s");
                ParameterExpression readerParam = Expression.Parameter(typeof(TextReader), "r");
                MethodInfo loadMethod = yamlStreamType.GetMethod("Load", new[] { typeof(TextReader) });
                loadStream = Expression.Lambda<Action<object, TextReader>>(
                    Expression.Call(Expression.Convert(streamParam, yamlStreamType), loadMethod, readerParam),
                    streamParam, readerParam).Compile();

                getDocuments = BuildPropertyGetter<IList>(yamlStreamType, "Documents");
                getRootNode = BuildPropertyGetter<object>(docType, "RootNode");
                getMappingChildren = BuildPropertyGetter<IEnumerable>(mappingType, "Children");
                getSequenceChildren = BuildPropertyGetter<IList>(sequenceType, "Children");
                getScalarValue = BuildPropertyGetter<string>(scalarType, "Value");

                // Scalar.Tag (TagName struct in YamlDotNet 16 throws on .Value when IsEmpty or IsNonSpecific)
                ParameterExpression pScalar = Expression.Parameter(typeof(object), "n");
                MemberExpression tagProp = Expression.Property(Expression.Convert(pScalar, scalarType), "Tag");
                Expression tagExpr;
                if (tagProp.Type == typeof(string))
                {
                    tagExpr = tagProp;
                }
                else
                {
                    ParameterExpression tagVar = Expression.Variable(tagProp.Type, "tag");
                    PropertyInfo isEmptyProp = tagProp.Type.GetProperty("IsEmpty");
                    PropertyInfo isNonSpecificProp = tagProp.Type.GetProperty("IsNonSpecific");
                    Expression emptyCheck = null;
                    if (isEmptyProp != null) emptyCheck = Expression.Property(tagVar, isEmptyProp);
                    if (isNonSpecificProp != null)
                    {
                        Expression nonSpec = Expression.Property(tagVar, isNonSpecificProp);
                        emptyCheck = emptyCheck == null ? nonSpec : Expression.OrElse(emptyCheck, nonSpec);
                    }
                    Expression valueExpr = Expression.Property(tagVar, "Value");
                    tagExpr = Expression.Block(
                        new[] { tagVar },
                        Expression.Assign(tagVar, tagProp),
                        emptyCheck != null
                            ? (Expression)Expression.Condition(emptyCheck, Expression.Constant(null, typeof(string)), valueExpr)
                            : valueExpr);
                }
                getScalarTag = Expression.Lambda<Func<object, string>>(tagExpr, pScalar).Compile();

                // Scalar.Style cast to int (Plain == 1 in YamlDotNet.Core.ScalarStyle; Any == 0)
                MemberExpression styleProp = Expression.Property(Expression.Convert(pScalar, scalarType), "Style");
                getScalarStyle = Expression.Lambda<Func<object, int>>(Expression.Convert(styleProp, typeof(int)), pScalar).Compile();

                Type kvType = typeof(KeyValuePair<,>).MakeGenericType(nodeType, nodeType);
                getPairKey = BuildPropertyGetter<object>(kvType, "Key");
                getPairValue = BuildPropertyGetter<object>(kvType, "Value");

                initialized = true;
            }
        }

        private static Func<object, TResult> BuildPropertyGetter<TResult>(Type declaringType, string propertyName)
        {
            ParameterExpression p = Expression.Parameter(typeof(object), "o");
            MemberExpression prop = Expression.Property(Expression.Convert(p, declaringType), propertyName);
            Expression body = typeof(TResult).IsAssignableFrom(prop.Type) ? (Expression)prop : Expression.Convert(prop, typeof(TResult));
            return Expression.Lambda<Func<object, TResult>>(body, p).Compile();
        }

        private const int MaxNestingDepth = 64;
        private const int MaxExpandedNodes = 100000;

        public static object ParseOrdered(string yaml)
        {
            if (string.IsNullOrEmpty(yaml)) return null;
            object stream = createStream();
            using (var reader = new StringReader(yaml))
            {
                loadStream(stream, reader);
            }
            IList docs = getDocuments(stream);
            if (docs.Count == 0) return null;
            var active = new HashSet<object>(ReferenceEqualityComparer.Instance);
            int visited = 0;
            return ConvertNode(getRootNode(docs[0]), active, 0, ref visited);
        }

        private static object ConvertNode(object node, HashSet<object> active, int depth, ref int visited)
        {
            if (node == null) return null;
            if (depth > MaxNestingDepth)
            {
                throw new InvalidDataException($"YAML nesting depth exceeded maximum allowed depth ({MaxNestingDepth}).");
            }
            if (++visited > MaxExpandedNodes)
            {
                throw new InvalidDataException($"YAML document exceeded maximum expanded node budget ({MaxExpandedNodes}).");
            }
            Type t = node.GetType();
            if (t == scalarType)
            {
                return ConvertScalar(node);
            }
            if (!active.Add(node))
            {
                throw new InvalidDataException("Cyclic YAML alias detected.");
            }
            try
            {
                if (t == mappingType)
                {
                    IEnumerable children = getMappingChildren(node);
                    int cap = children is ICollection col ? col.Count : 8;
                    var dict = new OrderedDictionary(cap, StringComparer.OrdinalIgnoreCase);
                    foreach (object pair in children)
                    {
                        object keyNode = getPairKey(pair);
                        string key = keyNode.GetType() == scalarType ? (getScalarValue(keyNode) ?? string.Empty) : keyNode.ToString();
                        dict[key] = ConvertNode(getPairValue(pair), active, depth + 1, ref visited);
                    }
                    return dict;
                }
                if (t == sequenceType)
                {
                    IList children = getSequenceChildren(node);
                    int count = children.Count;
                    if (count == 0) return Array.Empty<object>();
                    object[] items = new object[count];
                    for (int i = 0; i < count; i++) items[i] = ConvertNode(children[i], active, depth + 1, ref visited);
                    return items;
                }
                return null;
            }
            finally
            {
                active.Remove(node);
            }
        }

        private static object ConvertScalar(object node)
        {
            string val = getScalarValue(node);
            if (val == null) return null;

            string tag = getScalarTag(node);
            if (!string.IsNullOrEmpty(tag))
            {
                switch (tag)
                {
                    case "tag:yaml.org,2002:str": return val;
                    case "tag:yaml.org,2002:null": return null;
                    case "tag:yaml.org,2002:bool":
                        if (bool.TryParse(val, out bool b)) return b;
                        throw new FormatException($"failed to parse scalar {node} as boolean");
                    case "tag:yaml.org,2002:int":
                        if (val.Length > 2 && val[0] == '0')
                        {
                            if (val[1] == 'o') { long o = Convert.ToInt64(val.Substring(2), 8); return (o >= int.MinValue && o <= int.MaxValue) ? (object)(int)o : o; }
                            if (val[1] == 'x') { long x = Convert.ToInt64(val.Substring(2), 16); return (x >= int.MinValue && x <= int.MaxValue) ? (object)(int)x : x; }
                        }
                        if (BigInteger.TryParse(val, NumberStyles.Float | NumberStyles.Integer, CultureInfo.InvariantCulture, out BigInteger bi))
                        {
                            if (bi >= int.MinValue && bi <= int.MaxValue) return (int)bi;
                            if (bi >= long.MinValue && bi <= long.MaxValue) return (long)bi;
                            return bi;
                        }
                        throw new FormatException($"failed to parse scalar {node} as long");
                    case "tag:yaml.org,2002:float":
                        if (string.Equals(val, ".inf", StringComparison.OrdinalIgnoreCase) || string.Equals(val, "+.inf", StringComparison.OrdinalIgnoreCase)) return double.PositiveInfinity;
                        if (string.Equals(val, "-.inf", StringComparison.OrdinalIgnoreCase)) return double.NegativeInfinity;
                        if (decimal.TryParse(val, NumberStyles.Float, CultureInfo.InvariantCulture, out decimal dec)) return dec;
                        throw new FormatException($"failed to parse scalar {node} as decimal");
                    case "tag:yaml.org,2002:timestamp":
                        if (DateTime.TryParse(val, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out DateTime dt))
                            return dt.Kind == DateTimeKind.Unspecified ? DateTime.SpecifyKind(dt, DateTimeKind.Utc) : dt;
                        throw new FormatException($"failed to parse scalar {node} as DateTime");
                }
            }

            // YamlDotNet.Core.ScalarStyle.Plain == 1
            if (getScalarStyle(node) == 1)
            {
                if (val.Length == 0 || val == "~" || val == "null" || val == "Null" || val == "NULL") return null;
                if (bool.TryParse(val, out bool b)) return b;
                char first = val[0];
                if ((first >= '0' && first <= '9') || first == '-' || first == '+' || first == '.')
                {
                    if (int.TryParse(val, NumberStyles.Integer, CultureInfo.InvariantCulture, out int i32)) return i32;
                    if (long.TryParse(val, NumberStyles.Integer, CultureInfo.InvariantCulture, out long i64)) return i64;
                    if (BigInteger.TryParse(val, NumberStyles.Float | NumberStyles.Integer, CultureInfo.InvariantCulture, out BigInteger bi))
                    {
                        if (bi >= int.MinValue && bi <= int.MaxValue) return (int)bi;
                        if (bi >= long.MinValue && bi <= long.MaxValue) return (long)bi;
                        return bi;
                    }
                    if (decimal.TryParse(val, NumberStyles.Float, CultureInfo.InvariantCulture, out decimal dec)) return dec;
                    if (double.TryParse(val, NumberStyles.Float, CultureInfo.InvariantCulture, out double dbl)) return dbl;
                }
            }

            return val;
        }

        public static object NormalizeForSerializer(object data)
        {
            if (data == null) return null;
            if (data is PSObject pso)
            {
                if (pso.BaseObject is PSCustomObject)
                {
                    var map = new OrderedDictionary();
                    foreach (PSPropertyInfo prop in pso.Properties) map[prop.Name] = NormalizeForSerializer(prop.Value);
                    return map;
                }
                data = pso.BaseObject;
                if (data == null) return null;
            }
            if (data is OrderedDictionary od)
            {
                var copy = new OrderedDictionary(od.Count);
                foreach (DictionaryEntry entry in od) copy[entry.Key] = NormalizeForSerializer(entry.Value);
                return copy;
            }
            if (data is IDictionary dict)
            {
                var copy = new Dictionary<object, object>(dict.Count);
                foreach (DictionaryEntry entry in dict) copy[entry.Key] = NormalizeForSerializer(entry.Value);
                return copy;
            }
            if (data is IList list)
            {
                var copy = new List<object>(list.Count);
                for (int i = 0; i < list.Count; i++) copy.Add(NormalizeForSerializer(list[i]));
                return copy;
            }
            return data;
        }
    }
}
