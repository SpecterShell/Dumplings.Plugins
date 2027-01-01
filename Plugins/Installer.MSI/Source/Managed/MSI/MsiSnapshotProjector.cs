// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Text;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiDirectorySnapshotRow
    {
        public string Directory { get; internal set; }
        public string DirectoryParent { get; internal set; }
        public string DefaultDir { get; internal set; }
    }

    public sealed class MsiComponentSnapshotRow
    {
        public string Component { get; internal set; }
        public string Directory { get; internal set; }
        public string KeyPath { get; internal set; }
        public string Attributes { get; internal set; }
    }

    public sealed class MsiCustomActionSnapshotRow
    {
        public string Action { get; internal set; }
        public string Type { get; internal set; }
        public string Source { get; internal set; }
        public string Target { get; internal set; }
    }

    public sealed class MsiSequenceSnapshotRow
    {
        public string Table { get; internal set; }
        public string Action { get; internal set; }
        public string Condition { get; internal set; }
        public string Sequence { get; internal set; }
    }

    public sealed class MsiLaunchConditionSnapshotRow
    {
        public string Condition { get; internal set; }
        public string Description { get; internal set; }
    }

    public sealed class MsiRegistrySnapshotRow
    {
        public string Registry { get; internal set; }
        public string Root { get; internal set; }
        public string Key { get; internal set; }
        public string Name { get; internal set; }
        public string Value { get; internal set; }
        public string Component { get; internal set; }
        public string OriginalKey { get; internal set; }
        public string OriginalValue { get; internal set; }
    }

    public sealed class MsiExtensionSnapshotRow
    {
        public string Extension { get; internal set; }
        public string Component { get; internal set; }
        public string ProgId { get; internal set; }
        public string Mime { get; internal set; }
        public string Feature { get; internal set; }
    }

    public sealed class MsiProgIdSnapshotRow
    {
        public string ProgId { get; internal set; }
        public string ParentProgId { get; internal set; }
        public string Class { get; internal set; }
        public string Description { get; internal set; }
        public string Icon { get; internal set; }
        public string IconIndex { get; internal set; }
    }

    public sealed class MsiVerbSnapshotRow
    {
        public string Extension { get; internal set; }
        public string Verb { get; internal set; }
        public string Sequence { get; internal set; }
        public string Command { get; internal set; }
        public string Argument { get; internal set; }
    }

    public sealed class MsiMimeSnapshotRow
    {
        public string ContentType { get; internal set; }
        public string Extension { get; internal set; }
        public string ClassId { get; internal set; }
    }

    public sealed class MsiISPrerequisiteSnapshotRow
    {
        public string Name { get; internal set; }
        public string BuildSourcePath { get; internal set; }
        public string Order { get; internal set; }
        public string SetupLocation { get; internal set; }
        public string ReleaseFlags { get; internal set; }
    }

    public sealed class MsiISFeaturePrerequisiteSnapshotRow
    {
        public string Feature { get; internal set; }
        public string Name { get; internal set; }
    }

    public sealed class MsiSnapshotSummaryView
    {
        public string Template { get; internal set; }
        public string CreatingApp { get; internal set; }
        public string Comments { get; internal set; }
        public int WordCount { get; internal set; }
    }

    public sealed class MsiStaticSnapshotData
    {
        public Hashtable Properties { get; internal set; }
        public string[] Tables { get; internal set; }
        public MsiDirectorySnapshotRow[] DirectoryRows { get; internal set; }
        public MsiComponentSnapshotRow[] ComponentRows { get; internal set; }
        public string[] BinaryNames { get; internal set; }
        public MsiCustomActionSnapshotRow[] CustomActionRows { get; internal set; }
        public MsiLaunchConditionSnapshotRow[] LaunchConditionRows { get; internal set; }
        public MsiRegistrySnapshotRow[] RegistryRows { get; internal set; }
        public MsiExtensionSnapshotRow[] ExtensionRows { get; internal set; }
        public MsiProgIdSnapshotRow[] ProgIdRows { get; internal set; }
        public MsiVerbSnapshotRow[] VerbRows { get; internal set; }
        public MsiMimeSnapshotRow[] MimeRows { get; internal set; }
        public MsiISPrerequisiteSnapshotRow[] InstallShieldPrerequisiteRows { get; internal set; }
        public MsiISFeaturePrerequisiteSnapshotRow[] InstallShieldFeaturePrerequisiteRows { get; internal set; }
        public MsiSequenceSnapshotRow[] SequenceRows { get; internal set; }
        public MsiSnapshotSummaryView SummaryInfo { get; internal set; }
    }

    public static class MsiSnapshotProjector
    {
        /// <summary>
        /// Substitute known Property values in MSI formatted strings matching regex \[([^\]]+)\],
        /// without regex or PowerShell scriptblock delegate overhead.
        /// </summary>
        public static string ExpandFormattedPropertyValue(string value, IDictionary properties)
        {
            if (value == null) return null;
            int open = value.IndexOf('[');
            if (open < 0 || properties == null || properties.Count == 0) return value;

            StringBuilder sb = null;
            int lastCopy = 0;
            while (open >= 0)
            {
                int close = value.IndexOf(']', open + 1);
                if (close < 0) break;
                if (close == open + 1)
                {
                    // Empty brackets "[]" do not match \[([^\]]+)\]; continue scanning after "[".
                    open = value.IndexOf('[', open + 1);
                    continue;
                }
                string key = value.Substring(open + 1, close - open - 1);
                if (properties.Contains(key))
                {
                    if (sb == null) sb = new StringBuilder(value.Length + 16);
                    if (open > lastCopy) sb.Append(value, lastCopy, open - lastCopy);
                    object replacement = properties[key];
                    if (replacement != null) sb.Append(Convert.ToString(replacement, CultureInfo.InvariantCulture));
                    lastCopy = close + 1;
                }
                open = value.IndexOf('[', close + 1);
            }
            if (sb == null) return value;
            if (lastCopy < value.Length) sb.Append(value, lastCopy, value.Length - lastCopy);
            return sb.ToString();
        }

        private static int RequireColumn(MsiTableData table, string columnName)
        {
            for (int i = 0; i < table.Columns.Length; i++)
                if (string.Equals(table.Columns[i].Name, columnName, StringComparison.Ordinal)) return i;
            throw new InvalidOperationException($"MSI table '{table.Name}' lacks required column '{columnName}'.");
        }

        private static int OptionalColumn(MsiTableData table, string columnName)
        {
            for (int i = 0; i < table.Columns.Length; i++)
                if (string.Equals(table.Columns[i].Name, columnName, StringComparison.Ordinal)) return i;
            return -1;
        }

        private static string CellStr(object cell) =>
            cell == null ? string.Empty : (cell is string s ? s : Convert.ToString(cell, CultureInfo.InvariantCulture));

        /// <summary>
        /// Project decoded managed MSI tables into the classifier's backend-independent snapshot
        /// with zero PowerShell per-row PSObject or hashtable churn.
        /// </summary>
        public static MsiStaticSnapshotData ProjectFromManagedInput(MsiSnapshotInputInfo input)
        {
            var byName = new Dictionary<string, MsiTableData>(input.Tables.Length, StringComparer.Ordinal);
            foreach (var table in input.Tables) byName[table.Name] = table;

            var properties = new Hashtable(StringComparer.OrdinalIgnoreCase);
            if (byName.TryGetValue("Property", out var propTable))
            {
                int cProp = RequireColumn(propTable, "Property");
                int cVal = RequireColumn(propTable, "Value");
                foreach (var row in propTable.Rows)
                    properties[CellStr(row[cProp])] = CellStr(row[cVal]);
            }

            MsiDirectorySnapshotRow[] directoryRows = Array.Empty<MsiDirectorySnapshotRow>();
            if (byName.TryGetValue("Directory", out var dirTable))
            {
                int cDir = RequireColumn(dirTable, "Directory");
                int cParent = RequireColumn(dirTable, "Directory_Parent");
                int cDef = RequireColumn(dirTable, "DefaultDir");
                directoryRows = new MsiDirectorySnapshotRow[dirTable.Rows.Length];
                for (int i = 0; i < dirTable.Rows.Length; i++)
                {
                    var row = dirTable.Rows[i];
                    directoryRows[i] = new MsiDirectorySnapshotRow { Directory = CellStr(row[cDir]), DirectoryParent = CellStr(row[cParent]), DefaultDir = CellStr(row[cDef]) };
                }
            }

            MsiComponentSnapshotRow[] componentRows = Array.Empty<MsiComponentSnapshotRow>();
            if (byName.TryGetValue("Component", out var compTable))
            {
                int cComp = RequireColumn(compTable, "Component");
                int cDir = RequireColumn(compTable, "Directory_");
                int cKey = RequireColumn(compTable, "KeyPath");
                int cAttr = OptionalColumn(compTable, "Attributes");
                componentRows = new MsiComponentSnapshotRow[compTable.Rows.Length];
                for (int i = 0; i < compTable.Rows.Length; i++)
                {
                    var row = compTable.Rows[i];
                    componentRows[i] = new MsiComponentSnapshotRow
                    {
                        Component = CellStr(row[cComp]),
                        Directory = CellStr(row[cDir]),
                        KeyPath = CellStr(row[cKey]),
                        Attributes = cAttr >= 0 ? CellStr(row[cAttr]) : string.Empty
                    };
                }
            }

            string[] binaryNames = Array.Empty<string>();
            if (byName.TryGetValue("Binary", out var binTable))
            {
                int cName = RequireColumn(binTable, "Name");
                binaryNames = new string[binTable.Rows.Length];
                for (int i = 0; i < binTable.Rows.Length; i++) binaryNames[i] = CellStr(binTable.Rows[i][cName]);
            }

            MsiCustomActionSnapshotRow[] customActionRows = Array.Empty<MsiCustomActionSnapshotRow>();
            if (byName.TryGetValue("CustomAction", out var caTable))
            {
                int cAction = RequireColumn(caTable, "Action");
                int cType = RequireColumn(caTable, "Type");
                int cSource = RequireColumn(caTable, "Source");
                int cTarget = RequireColumn(caTable, "Target");
                customActionRows = new MsiCustomActionSnapshotRow[caTable.Rows.Length];
                for (int i = 0; i < caTable.Rows.Length; i++)
                {
                    var row = caTable.Rows[i];
                    customActionRows[i] = new MsiCustomActionSnapshotRow { Action = CellStr(row[cAction]), Type = CellStr(row[cType]), Source = CellStr(row[cSource]), Target = CellStr(row[cTarget]) };
                }
            }

            string[] seqNames = { "InstallExecuteSequence", "InstallUISequence", "AdminExecuteSequence", "AdminUISequence", "AdvtExecuteSequence" };
            int seqTotal = 0;
            foreach (string seqName in seqNames)
                if (byName.TryGetValue(seqName, out var st)) seqTotal += st.Rows.Length;
            var seqRows = seqTotal == 0 ? Array.Empty<MsiSequenceSnapshotRow>() : new MsiSequenceSnapshotRow[seqTotal];
            int seqPos = 0;
            foreach (string seqName in seqNames)
            {
                if (!byName.TryGetValue(seqName, out var st)) continue;
                int cAction = RequireColumn(st, "Action");
                int cCond = RequireColumn(st, "Condition");
                int cSeq = RequireColumn(st, "Sequence");
                for (int i = 0; i < st.Rows.Length; i++)
                {
                    var row = st.Rows[i];
                    seqRows[seqPos++] = new MsiSequenceSnapshotRow { Table = seqName, Action = CellStr(row[cAction]), Condition = CellStr(row[cCond]), Sequence = CellStr(row[cSeq]) };
                }
            }

            MsiLaunchConditionSnapshotRow[] launchRows = Array.Empty<MsiLaunchConditionSnapshotRow>();
            if (byName.TryGetValue("LaunchCondition", out var lcTable))
            {
                int cCond = RequireColumn(lcTable, "Condition");
                int cDesc = RequireColumn(lcTable, "Description");
                launchRows = new MsiLaunchConditionSnapshotRow[lcTable.Rows.Length];
                for (int i = 0; i < lcTable.Rows.Length; i++)
                {
                    var row = lcTable.Rows[i];
                    launchRows[i] = new MsiLaunchConditionSnapshotRow { Condition = CellStr(row[cCond]), Description = CellStr(row[cDesc]) };
                }
            }

            MsiRegistrySnapshotRow[] registryRows = Array.Empty<MsiRegistrySnapshotRow>();
            if (byName.TryGetValue("Registry", out var regTable))
            {
                int cReg = RequireColumn(regTable, "Registry");
                int cRoot = RequireColumn(regTable, "Root");
                int cKey = RequireColumn(regTable, "Key");
                int cName = RequireColumn(regTable, "Name");
                int cVal = RequireColumn(regTable, "Value");
                int cComp = RequireColumn(regTable, "Component_");
                registryRows = new MsiRegistrySnapshotRow[regTable.Rows.Length];
                for (int i = 0; i < regTable.Rows.Length; i++)
                {
                    var row = regTable.Rows[i];
                    string origKey = CellStr(row[cKey]);
                    string origVal = CellStr(row[cVal]);
                    registryRows[i] = new MsiRegistrySnapshotRow
                    {
                        Registry = CellStr(row[cReg]),
                        Root = CellStr(row[cRoot]),
                        Key = ExpandFormattedPropertyValue(origKey, properties),
                        Name = CellStr(row[cName]),
                        Value = ExpandFormattedPropertyValue(origVal, properties),
                        Component = CellStr(row[cComp]),
                        OriginalKey = origKey,
                        OriginalValue = origVal
                    };
                }
            }

            MsiExtensionSnapshotRow[] extensionRows = Array.Empty<MsiExtensionSnapshotRow>();
            if (byName.TryGetValue("Extension", out var extTable))
            {
                int cExt = RequireColumn(extTable, "Extension");
                int cComp = RequireColumn(extTable, "Component_");
                int cProg = RequireColumn(extTable, "ProgId_");
                int cMime = RequireColumn(extTable, "MIME_");
                int cFeat = RequireColumn(extTable, "Feature_");
                extensionRows = new MsiExtensionSnapshotRow[extTable.Rows.Length];
                for (int i = 0; i < extTable.Rows.Length; i++)
                {
                    var row = extTable.Rows[i];
                    extensionRows[i] = new MsiExtensionSnapshotRow { Extension = CellStr(row[cExt]), Component = CellStr(row[cComp]), ProgId = CellStr(row[cProg]), Mime = CellStr(row[cMime]), Feature = CellStr(row[cFeat]) };
                }
            }

            MsiProgIdSnapshotRow[] progIdRows = Array.Empty<MsiProgIdSnapshotRow>();
            if (byName.TryGetValue("ProgId", out var progTable))
            {
                int cProg = RequireColumn(progTable, "ProgId");
                int cPar = RequireColumn(progTable, "ProgId_Parent");
                int cCls = RequireColumn(progTable, "Class_");
                int cDesc = RequireColumn(progTable, "Description");
                int cIcon = RequireColumn(progTable, "Icon_");
                int cIdx = RequireColumn(progTable, "IconIndex");
                progIdRows = new MsiProgIdSnapshotRow[progTable.Rows.Length];
                for (int i = 0; i < progTable.Rows.Length; i++)
                {
                    var row = progTable.Rows[i];
                    progIdRows[i] = new MsiProgIdSnapshotRow { ProgId = CellStr(row[cProg]), ParentProgId = CellStr(row[cPar]), Class = CellStr(row[cCls]), Description = CellStr(row[cDesc]), Icon = CellStr(row[cIcon]), IconIndex = CellStr(row[cIdx]) };
                }
            }

            MsiVerbSnapshotRow[] verbRows = Array.Empty<MsiVerbSnapshotRow>();
            if (byName.TryGetValue("Verb", out var verbTable))
            {
                int cExt = RequireColumn(verbTable, "Extension_");
                int cVerb = RequireColumn(verbTable, "Verb");
                int cSeq = RequireColumn(verbTable, "Sequence");
                int cCmd = RequireColumn(verbTable, "Command");
                int cArg = RequireColumn(verbTable, "Argument");
                verbRows = new MsiVerbSnapshotRow[verbTable.Rows.Length];
                for (int i = 0; i < verbTable.Rows.Length; i++)
                {
                    var row = verbTable.Rows[i];
                    verbRows[i] = new MsiVerbSnapshotRow { Extension = CellStr(row[cExt]), Verb = CellStr(row[cVerb]), Sequence = CellStr(row[cSeq]), Command = CellStr(row[cCmd]), Argument = CellStr(row[cArg]) };
                }
            }

            MsiMimeSnapshotRow[] mimeRows = Array.Empty<MsiMimeSnapshotRow>();
            if (byName.TryGetValue("MIME", out var mimeTable))
            {
                int cType = RequireColumn(mimeTable, "ContentType");
                int cExt = RequireColumn(mimeTable, "Extension_");
                int cCls = RequireColumn(mimeTable, "CLSID");
                mimeRows = new MsiMimeSnapshotRow[mimeTable.Rows.Length];
                for (int i = 0; i < mimeTable.Rows.Length; i++)
                {
                    var row = mimeTable.Rows[i];
                    mimeRows[i] = new MsiMimeSnapshotRow { ContentType = CellStr(row[cType]), Extension = CellStr(row[cExt]), ClassId = CellStr(row[cCls]) };
                }
            }

            MsiISPrerequisiteSnapshotRow[] isPrereqRows = Array.Empty<MsiISPrerequisiteSnapshotRow>();
            if (byName.TryGetValue("ISSetupPrerequisites", out var preTable))
            {
                int cName = RequireColumn(preTable, "ISSetupPrerequisites");
                int cSrc = RequireColumn(preTable, "ISBuildSourcePath");
                int cOrd = RequireColumn(preTable, "Order");
                int cLoc = RequireColumn(preTable, "ISSetupLocation");
                int cFlg = RequireColumn(preTable, "ISReleaseFlags");
                isPrereqRows = new MsiISPrerequisiteSnapshotRow[preTable.Rows.Length];
                for (int i = 0; i < preTable.Rows.Length; i++)
                {
                    var row = preTable.Rows[i];
                    isPrereqRows[i] = new MsiISPrerequisiteSnapshotRow { Name = CellStr(row[cName]), BuildSourcePath = CellStr(row[cSrc]), Order = CellStr(row[cOrd]), SetupLocation = CellStr(row[cLoc]), ReleaseFlags = CellStr(row[cFlg]) };
                }
            }

            MsiISFeaturePrerequisiteSnapshotRow[] isFeatPrereqRows = Array.Empty<MsiISFeaturePrerequisiteSnapshotRow>();
            if (byName.TryGetValue("ISFeatureSetupPrerequisites", out var fpTable))
            {
                int cFeat = RequireColumn(fpTable, "Feature_");
                int cName = RequireColumn(fpTable, "ISSetupPrerequisites_");
                isFeatPrereqRows = new MsiISFeaturePrerequisiteSnapshotRow[fpTable.Rows.Length];
                for (int i = 0; i < fpTable.Rows.Length; i++)
                {
                    var row = fpTable.Rows[i];
                    isFeatPrereqRows[i] = new MsiISFeaturePrerequisiteSnapshotRow { Feature = CellStr(row[cFeat]), Name = CellStr(row[cName]) };
                }
            }

            return new MsiStaticSnapshotData
            {
                Properties = properties,
                Tables = input.Catalog,
                DirectoryRows = directoryRows,
                ComponentRows = componentRows,
                BinaryNames = binaryNames,
                CustomActionRows = customActionRows,
                LaunchConditionRows = launchRows,
                RegistryRows = registryRows,
                ExtensionRows = extensionRows,
                ProgIdRows = progIdRows,
                VerbRows = verbRows,
                MimeRows = mimeRows,
                InstallShieldPrerequisiteRows = isPrereqRows,
                InstallShieldFeaturePrerequisiteRows = isFeatPrereqRows,
                SequenceRows = seqRows,
                SummaryInfo = new MsiSnapshotSummaryView
                {
                    Template = input.SummaryInfo.Template,
                    CreatingApp = input.SummaryInfo.CreatingApp,
                    Comments = input.SummaryInfo.Comments,
                    WordCount = input.SummaryInfo.WordCount
                }
            };
        }
    }
}
