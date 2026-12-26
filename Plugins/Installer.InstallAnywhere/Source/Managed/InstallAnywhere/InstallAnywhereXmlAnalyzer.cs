// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Globalization;
using System.Xml;

namespace Dumplings.Installers.InstallAnywhere
{
    public sealed class ActionRecordInfo
    {
        public string Type { get; set; }
        public string Class { get; set; }
        public string ObjectId { get; set; }
        public object UninstallPhase { get; set; }
        public object RuleExpression { get; set; }
        public string TargetObjectId { get; set; }
        public string TargetClass { get; set; }
        public OrderedDictionary Properties { get; set; }
    }

    public sealed class InstalledPayloadInfo
    {
        public string Type { get; set; }
        public string ObjectId { get; set; }
        public object SourceName { get; set; }
        public object SourcePath { get; set; }
        public object DestinationName { get; set; }
        public object Size { get; set; }
        public object RuleExpression { get; set; }
    }

    public sealed class ExecutedPayloadInfo
    {
        public string ObjectId { get; set; }
        public string TargetObjectId { get; set; }
        public string TargetClass { get; set; }
        public object Target { get; set; }
        public object Arguments { get; set; }
        public object WaitForProcess { get; set; }
        public object SuppressConsole { get; set; }
        public object RuleExpression { get; set; }
    }

    public sealed class ShortcutInfo
    {
        public string ObjectId { get; set; }
        public object Name { get; set; }
        public string TargetObjectId { get; set; }
        public object Target { get; set; }
        public object Arguments { get; set; }
        public object WorkingDirectory { get; set; }
        public object RuleExpression { get; set; }
    }

    public sealed class LauncherInfo
    {
        public string ObjectId { get; set; }
        public object Name { get; set; }
        public object MainClass { get; set; }
        public object GuiLauncher { get; set; }
        public object ExecutionLevel { get; set; }
        public object VmBehavior { get; set; }
        public OrderedDictionary LaxProperties { get; set; }
        public object RuleExpression { get; set; }
    }

    public sealed class RuleInfo
    {
        public object Id { get; set; }
        public string Type { get; set; }
        public string Class { get; set; }
        public string ObjectId { get; set; }
        public OrderedDictionary Properties { get; set; }
    }

    public sealed class ActionAndRuleSummary
    {
        public ActionRecordInfo[] Actions { get; set; } = Array.Empty<ActionRecordInfo>();
        public RuleInfo[] Rules { get; set; } = Array.Empty<RuleInfo>();
        public InstalledPayloadInfo[] InstalledPayloads { get; set; } = Array.Empty<InstalledPayloadInfo>();
        public ExecutedPayloadInfo[] ExecutedPayloads { get; set; } = Array.Empty<ExecutedPayloadInfo>();
        public ShortcutInfo[] Shortcuts { get; set; } = Array.Empty<ShortcutInfo>();
        public LauncherInfo[] Launchers { get; set; } = Array.Empty<LauncherInfo>();
        public int ConditionalActionCount { get; set; }
        public string[] UnsupportedActionClasses { get; set; } = Array.Empty<string>();
    }

    public static class InstallAnywhereXmlAnalyzer
    {
        private static readonly HashSet<string> KnownFocusedActions = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "InstallFile", "InstallDirectory", "InstallZipfile", "BOMAction",
            "ExecFile", "CreateShortcut", "MakeExecutable", "InstallUninstaller",
            "SpeedRegistry", "RebootAction"
        };

        private static object GetScalarValue(XmlElement property)
        {
            XmlElement valueNode = null;
            for (XmlNode child = property.FirstChild; child != null; child = child.NextSibling)
            {
                if (child.NodeType == XmlNodeType.Element)
                {
                    valueNode = (XmlElement)child;
                    break;
                }
            }
            if (valueNode == null) return null;

            switch (valueNode.Name)
            {
                case "boolean":
                    return string.Equals(valueNode.InnerText.Trim(), "true", StringComparison.OrdinalIgnoreCase);
                case "byte":
                case "short":
                case "int":
                case "long":
                    return long.TryParse(valueNode.InnerText.Trim(), out long lv) ? (object)lv : null;
                case "float":
                case "double":
                    return double.TryParse(valueNode.InnerText.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out double dv) ? (object)dv : null;
                case "string":
                    {
                        string s = valueNode.InnerText.Trim();
                        return string.IsNullOrWhiteSpace(s) ? null : s;
                    }
                default:
                    return null;
            }
        }

        private static XmlElement GetDirectProperty(XmlElement obj, string name)
        {
            for (XmlNode child = obj.FirstChild; child != null; child = child.NextSibling)
            {
                if (child.NodeType == XmlNodeType.Element && child.Name == "property")
                {
                    var el = (XmlElement)child;
                    if (el.GetAttribute("name") == name)
                        return el;
                }
            }
            return null;
        }

        private static object GetDirectPropertyValue(XmlElement obj, string name)
        {
            var prop = GetDirectProperty(obj, name);
            return prop != null ? GetScalarValue(prop) : null;
        }

        private static string[] CollectNestedStrings(XmlElement root)
        {
            var list = new List<string>();
            CollectNestedStringsRecursive(root, list);
            return list.ToArray();
        }

        private static void CollectNestedStringsRecursive(XmlNode node, List<string> list)
        {
            var pending = new Stack<XmlNode>();
            XmlNode current = node.FirstChild;
            while (current != null || pending.Count > 0)
            {
                if (current == null)
                {
                    current = pending.Pop();
                    continue;
                }
                XmlNode next = current.NextSibling;
                if (current.NodeType == XmlNodeType.Element)
                {
                    if (current.Name == "string")
                    {
                        string s = current.InnerText.Trim();
                        if (!string.IsNullOrEmpty(s)) list.Add(s);
                        current = next;
                        continue;
                    }
                    if (current.FirstChild != null)
                    {
                        if (next != null) pending.Push(next);
                        current = current.FirstChild;
                        continue;
                    }
                }
                current = next;
            }
        }

        private static void CollectLaxProperties(XmlNode node, OrderedDictionary laxProperties)
        {
            var pending = new Stack<XmlNode>();
            XmlNode current = node.FirstChild;
            while (current != null || pending.Count > 0)
            {
                if (current == null)
                {
                    current = pending.Pop();
                    continue;
                }
                XmlNode next = current.NextSibling;
                if (current.NodeType == XmlNodeType.Element)
                {
                    var el = (XmlElement)current;
                    if (el.Name == "object" && el.GetAttribute("class") == "com.zerog.ia.installer.util.LAXPropertyData")
                    {
                        object nameObj = GetDirectPropertyValue(el, "propertyName");
                        string name = nameObj as string;
                        if (!string.IsNullOrEmpty(name))
                            laxProperties[name] = GetDirectPropertyValue(el, "propertyValue");
                        current = next;
                        continue;
                    }
                    if (el.FirstChild != null)
                    {
                        if (next != null) pending.Push(next);
                        current = el.FirstChild;
                        continue;
                    }
                }
                current = next;
            }
        }

        private static void IndexObjects(
            XmlNode node,
            Dictionary<string, XmlElement> byObjectId,
            List<XmlElement> actions,
            List<XmlElement> rules)
        {
            var pending = new Stack<XmlNode>();
            XmlNode current = node.FirstChild;
            while (current != null || pending.Count > 0)
            {
                if (current == null)
                {
                    current = pending.Pop();
                    continue;
                }
                XmlNode next = current.NextSibling;
                if (current.NodeType == XmlNodeType.Element)
                {
                    var el = (XmlElement)current;
                    if (el.Name == "object")
                    {
                        string objId = el.GetAttribute("objectID");
                        if (!string.IsNullOrEmpty(objId) && !byObjectId.ContainsKey(objId))
                            byObjectId[objId] = el;

                        string cls = el.GetAttribute("class");
                        if (!string.IsNullOrEmpty(cls))
                        {
                            if (cls.StartsWith("com.zerog.ia.installer.actions.", StringComparison.Ordinal))
                                actions.Add(el);
                            if (cls.Contains(".installer.rules.", StringComparison.Ordinal))
                                rules.Add(el);
                        }
                    }
                    if (el.FirstChild != null)
                    {
                        if (next != null) pending.Push(next);
                        current = el.FirstChild;
                        continue;
                    }
                }
                current = next;
            }
        }

        public static ActionAndRuleSummary Analyze(XmlDocument xml)
        {
            var byObjectId = new Dictionary<string, XmlElement>(StringComparer.Ordinal);
            var actionNodes = new List<XmlElement>();
            var ruleNodes = new List<XmlElement>();
            IndexObjects(xml, byObjectId, actionNodes, ruleNodes);

            var actionRecords = new List<ActionRecordInfo>(actionNodes.Count);
            var installedPayloads = new List<InstalledPayloadInfo>();
            var executedPayloads = new List<ExecutedPayloadInfo>();
            var shortcuts = new List<ShortcutInfo>();
            var launchers = new List<LauncherInfo>();
            var unsupportedClasses = new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
            int conditionalCount = 0;

            foreach (var action in actionNodes)
            {
                string cls = action.GetAttribute("class");
                int lastDot = cls.LastIndexOf('.');
                string actionType = lastDot >= 0 ? cls.Substring(lastDot + 1) : cls;
                string objectId = action.GetAttribute("objectID");

                var scalarProps = new OrderedDictionary();
                XmlElement targetProp = null;
                XmlElement propertyListProp = null;
                for (XmlNode child = action.FirstChild; child != null; child = child.NextSibling)
                {
                    if (child.NodeType != XmlNodeType.Element || child.Name != "property") continue;
                    var propEl = (XmlElement)child;
                    string propName = propEl.GetAttribute("name");
                    if (propName == "targetAction" && targetProp == null)
                        targetProp = propEl;
                    else if (propName == "propertyList" && propertyListProp == null)
                        propertyListProp = propEl;

                    object val = GetScalarValue(propEl);
                    if (val != null)
                        scalarProps[propName] = val;
                }

                object ruleExpression = scalarProps.Contains("ruleExpression") ? scalarProps["ruleExpression"] : null;
                if (ruleExpression != null && !(ruleExpression is string rs && string.IsNullOrEmpty(rs)))
                    conditionalCount++;

                XmlElement targetObject = null;
                if (targetProp != null)
                {
                    for (XmlNode tc = targetProp.FirstChild; tc != null; tc = tc.NextSibling)
                    {
                        if (tc.NodeType == XmlNodeType.Element && tc.Name == "object")
                        {
                            targetObject = (XmlElement)tc;
                            break;
                        }
                    }
                    if (targetObject != null && targetObject.HasAttribute("refID"))
                    {
                        string refId = targetObject.GetAttribute("refID");
                        targetObject = byObjectId.TryGetValue(refId, out var resolved) ? resolved : null;
                    }
                }

                string targetObjectId = targetObject != null ? targetObject.GetAttribute("objectID") : null;
                string targetClass = targetObject != null ? targetObject.GetAttribute("class") : null;
                object targetName = targetObject != null ? GetDirectPropertyValue(targetObject, "destinationName") : null;

                actionRecords.Add(new ActionRecordInfo
                {
                    Type = actionType,
                    Class = cls,
                    ObjectId = objectId,
                    UninstallPhase = scalarProps.Contains("belongsToUninstallPhase") ? scalarProps["belongsToUninstallPhase"] : null,
                    RuleExpression = ruleExpression,
                    TargetObjectId = targetObjectId,
                    TargetClass = targetClass,
                    Properties = scalarProps
                });

                if (!KnownFocusedActions.Contains(actionType))
                    unsupportedClasses.Add(cls);

                if (actionType == "InstallFile" || actionType == "InstallDirectory" || actionType == "InstallZipfile" || actionType == "BOMAction")
                {
                    object size = scalarProps.Contains("fileSize") ? scalarProps["fileSize"] : (scalarProps.Contains("totalSize") ? scalarProps["totalSize"] : null);
                    installedPayloads.Add(new InstalledPayloadInfo
                    {
                        Type = actionType,
                        ObjectId = objectId,
                        SourceName = scalarProps.Contains("sourceName") ? scalarProps["sourceName"] : null,
                        SourcePath = scalarProps.Contains("sourcePath") ? scalarProps["sourcePath"] : null,
                        DestinationName = scalarProps.Contains("destinationName") ? scalarProps["destinationName"] : null,
                        Size = size,
                        RuleExpression = ruleExpression
                    });
                }
                else if (actionType == "ExecFile")
                {
                    executedPayloads.Add(new ExecutedPayloadInfo
                    {
                        ObjectId = objectId,
                        TargetObjectId = targetObjectId,
                        TargetClass = targetClass,
                        Target = targetName,
                        Arguments = scalarProps.Contains("commandLineArgs") ? scalarProps["commandLineArgs"] : null,
                        WaitForProcess = scalarProps.Contains("waitForProcess") ? scalarProps["waitForProcess"] : null,
                        SuppressConsole = scalarProps.Contains("suppressConsoleWindow") ? scalarProps["suppressConsoleWindow"] : null,
                        RuleExpression = ruleExpression
                    });
                }
                else if (actionType == "CreateShortcut")
                {
                    shortcuts.Add(new ShortcutInfo
                    {
                        ObjectId = objectId,
                        Name = scalarProps.Contains("destinationName") ? scalarProps["destinationName"] : null,
                        TargetObjectId = targetObjectId,
                        Target = targetName,
                        Arguments = scalarProps.Contains("args") ? scalarProps["args"] : null,
                        WorkingDirectory = scalarProps.Contains("workingDir") ? scalarProps["workingDir"] : null,
                        RuleExpression = ruleExpression
                    });
                }
                else if (actionType == "MakeExecutable")
                {
                    var laxProps = new OrderedDictionary();
                    if (propertyListProp != null)
                        CollectLaxProperties(propertyListProp, laxProps);
                    launchers.Add(new LauncherInfo
                    {
                        ObjectId = objectId,
                        Name = scalarProps.Contains("destinationName") ? scalarProps["destinationName"] : null,
                        MainClass = scalarProps.Contains("mainClass") ? scalarProps["mainClass"] : null,
                        GuiLauncher = scalarProps.Contains("guiLauncher") ? scalarProps["guiLauncher"] : null,
                        ExecutionLevel = scalarProps.Contains("execLevel") ? scalarProps["execLevel"] : null,
                        VmBehavior = scalarProps.Contains("launcherVMBehavior") ? scalarProps["launcherVMBehavior"] : null,
                        LaxProperties = laxProps,
                        RuleExpression = ruleExpression
                    });
                }
            }

            var ruleRecords = new List<RuleInfo>(ruleNodes.Count);
            foreach (var rule in ruleNodes)
            {
                var props = new OrderedDictionary();
                for (XmlNode child = rule.FirstChild; child != null; child = child.NextSibling)
                {
                    if (child.NodeType != XmlNodeType.Element || child.Name != "property") continue;
                    var propEl = (XmlElement)child;
                    string propName = propEl.GetAttribute("name");
                    object val = GetScalarValue(propEl);
                    if (val != null)
                    {
                        props[propName] = val;
                        continue;
                    }
                    string[] vals = CollectNestedStrings(propEl);
                    if (vals.Length > 0)
                        props[propName] = vals;
                }
                string cls = rule.GetAttribute("class");
                int lastDot = cls.LastIndexOf('.');
                ruleRecords.Add(new RuleInfo
                {
                    Id = props.Contains("ruleId") ? props["ruleId"] : null,
                    Type = lastDot >= 0 ? cls.Substring(lastDot + 1) : cls,
                    Class = cls,
                    ObjectId = rule.GetAttribute("objectID"),
                    Properties = props
                });
            }

            var unsupportedArr = new string[unsupportedClasses.Count];
            unsupportedClasses.CopyTo(unsupportedArr);

            return new ActionAndRuleSummary
            {
                Actions = actionRecords.ToArray(),
                Rules = ruleRecords.ToArray(),
                InstalledPayloads = installedPayloads.ToArray(),
                ExecutedPayloads = executedPayloads.ToArray(),
                Shortcuts = shortcuts.ToArray(),
                Launchers = launchers.ToArray(),
                ConditionalActionCount = conditionalCount,
                UnsupportedActionClasses = unsupportedArr
            };
        }
    }
}
