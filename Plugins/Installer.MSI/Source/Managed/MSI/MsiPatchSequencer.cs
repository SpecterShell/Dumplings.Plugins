// SPDX-License-Identifier: Apache-2.0
// Offline same-product sequencing from MSP summaries and MsiPatchSequence rows.
// Database transforms and file deltas are not applied. Unsupported upgrade graphs
// remain indeterminate rather than being reduced to a misleading version sort.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiPatchSequenceEntry
    {
        public string Path { get; internal set; }
        public string PatchCode { get; internal set; }
        public string Outcome { get; internal set; }
        public string Diagnostic { get; internal set; }
        public int? Order { get; internal set; }
        public string TransformStorage { get; internal set; }
        public string CompanionStorage { get; internal set; }
        public bool HasSequenceTable { get; internal set; }
        public MsiApplicabilityResult Applicability { get; internal set; }
        internal Dictionary<string, Family> Families = new Dictionary<string, Family>(StringComparer.Ordinal);
        internal string[] Obsolete;
        internal MsiTransformReadInfo Metadata;
        internal bool Reevaluate;
        public string UpdateKind { get; internal set; }
        internal uint UpdatedVersion;
        internal readonly HashSet<int> Before = new HashSet<int>();
        internal readonly record struct Family(ulong Version, int Attributes);
    }

    public sealed class MsiPatchSequenceInfo
    {
        public string Status { get; internal set; }
        public bool EvidenceOnly => true;
        public bool PatchApplied => false;
        public bool TransformsApplied => false;
        public string Scope => "OfflinePatchSequence";
        public MsiPatchSequenceEntry[] Patches { get; internal set; }
        public string[] OrderedPaths { get; internal set; }
        public long BytesRead { get; internal set; }
    }

    public static partial class MsiPatchSequencer
    {
        /// <summary>
        /// Determine the order of small updates and supported minor upgrades against one local MSI.
        /// Supports legacy input ordering, family constraints, target-specific rows,
        /// small-update supersedence and legacy obsolescence. Major upgrades, minor-upgrade
        /// supersedence or ambiguous alternatives return Indeterminate with no OrderedPaths.
        /// This is bounded summary evidence, not file-delta validation or product servicing.
        /// </summary>
        public static MsiPatchSequenceInfo Read(string basePath, string[] paths)
        {
            if (!Path.IsPathFullyQualified(basePath)) throw new ArgumentException("Use an absolute base path.");
            if (paths == null || paths.Length == 0 || paths.Length > 127) throw new ArgumentException("Supply 1 through 127 patch paths.");
            using var basis = File.OpenRead(basePath);
            var identity = MsiPartialReader.Read(basis, 0, null, 32 << 20, includeSummaryInformation: true);
            if (identity.Status != "Complete" || !MsiTransformApplicability.IsMsiGuid(identity.Metadata.ProductCode) ||
                !MsiTransformApplicability.TryVersion(identity.Metadata.ProductVersion, out _))
                throw new InvalidDataException("The base MSI identity is incomplete or malformed.");
            long reads = identity.BytesRead;
            var entries = new MsiPatchSequenceEntry[paths.Length];
            var codes = new HashSet<string>(StringComparer.Ordinal);
            int summaryCharacters = 0, transformCount = 0;
            for (int i = 0; i < paths.Length; i++)
            {
                if (!Path.IsPathFullyQualified(paths[i])) throw new ArgumentException("Use absolute patch paths.");
                using var patch = File.OpenRead(paths[i]);
                if (patch.Length > 1L << 30) throw new InvalidDataException("An MSP exceeds 1 GiB.");
                var metadata = MsiTransformReader.ReadPatchMetadata(patch, 0, null, 32 << 20);
                reads += metadata.BytesRead;
                if (metadata.Status != "Complete") throw new InvalidDataException(metadata.Diagnostic);
                var entry = entries[i] = new MsiPatchSequenceEntry { Path = paths[i], Outcome = "Candidate", Metadata = metadata };
                string revision = metadata.Summary.RevisionNumber;
                if (revision == null || revision.Length % 38 != 0 || revision.Length == 0)
                    throw new InvalidDataException("The MSP RevisionNumber must contain concatenated canonical patch GUIDs.");
                entry.PatchCode = revision.Substring(0, 38);
                var obsolete = new List<string>();
                for (int at = 0; at < revision.Length; at += 38)
                {
                    string code = revision.Substring(at, 38);
                    if (!MsiTransformApplicability.IsMsiGuid(code)) throw new InvalidDataException("An MSP patch GUID is malformed.");
                    if (at != 0) obsolete.Add(code);
                }
                if (!codes.Add(entry.PatchCode)) throw new ArgumentException("The patch list contains duplicate patch codes.");
                entry.Obsolete = obsolete.ToArray();
                var applicability = MsiTransformApplicability.Evaluate(metadata, identity);
                // Patch-wide screening always marks sequencing as missing. Inspect the
                // target-code evidence and individual normal transforms separately.
                bool targetMismatch = false;
                foreach (var condition in applicability.Evidence)
                    if (condition.Name == "PatchTargetProductCode" && condition.Status == MsiApplicabilityCheck.Mismatch) targetMismatch = true;
                    else if (condition.Name == "PatchTargetProductCode" && condition.Status != MsiApplicabilityCheck.Match)
                        Unknown(entry, "The MSP target list is incomplete or malformed.");
                int matches = 0;
                foreach (var transform in metadata.EmbeddedTransforms)
                {
                    summaryCharacters += (transform.Summary.Template?.Length ?? 0) + (transform.Summary.LastSavedBy?.Length ?? 0) + (transform.Summary.RevisionNumber?.Length ?? 0);
                    if (++transformCount > 1024 || summaryCharacters > 4 << 20) throw new InvalidDataException("The MSP set exceeds its summary evidence limit.");
                    if (transform.StorageName.StartsWith('#')) continue;
                    var selected = MsiTransformApplicability.EvaluatePatchTransform(transform.Summary, transform.StorageName, identity);
                    var change = selected.AuthoredRevision;
                    if (change == null || change.OriginalProductCode != change.NewProductCode ||
                        !MsiTransformApplicability.TryVersion(change.OriginalProductVersion, out uint oldVersion) ||
                        !MsiTransformApplicability.TryVersion(change.NewProductVersion, out uint nextVersion) || oldVersion > nextVersion)
                    { Unknown(entry, "Major-upgrade, downgrade or malformed patch graphs are not sequenced by this reader."); continue; }
                    string kind = oldVersion == nextVersion ? "Small" : "Minor";
                    if (entry.UpdateKind != null && (entry.UpdateKind != kind || kind == "Minor" && entry.UpdatedVersion != nextVersion))
                        Unknown(entry, "Transform alternatives have different update kinds or target versions.");
                    entry.UpdateKind = kind; entry.UpdatedVersion = nextVersion;
                    if (!MsiTransformApplicability.TryLanguage(transform.Summary.Template, out int oldLanguage) ||
                        !MsiTransformApplicability.TryLanguage(transform.Summary.LastSavedBy, out int newLanguage) || oldLanguage != newLanguage)
                    { Unknown(entry, "Language-changing patch graphs are not sequenced by this reader."); continue; }
                    if (selected.Status == MsiApplicabilityStatus.Indeterminate) { Unknown(entry, "A normal transform has unproven applicability conditions."); continue; }
                    if (selected.Status != MsiApplicabilityStatus.Applicable) continue;
                    matches++;
                    entry.Applicability = selected; entry.TransformStorage = transform.StorageName;
                    foreach (var companion in metadata.EmbeddedTransforms)
                        if (MsiCompoundMember.DirectoryNameEquality.Equals(companion.StorageName, "#" + transform.StorageName)) entry.CompanionStorage = companion.StorageName;
                    if (entry.CompanionStorage == null) Unknown(entry, "The applicable transform has no declared # companion.");
                }
                if (entry.UpdateKind == null && entry.Outcome != "Indeterminate") Unknown(entry, "The MSP declares no usable normal transform.");
                if (matches > 1) Unknown(entry, "Multiple normal transforms match the base MSI.");
                entry.Reevaluate = entry.Outcome != "Indeterminate" && !targetMismatch;
                if (entry.Outcome != "Indeterminate" && (targetMismatch || matches == 0)) entry.Outcome = "Inapplicable";
                var catalog = MsiTableCatalogReader.ReadPatch(patch, 32 << 20);
                reads += catalog.BytesRead;
                if (catalog.Status != "Complete") throw new InvalidDataException(catalog.Diagnostic);
                if (Array.Exists(catalog.Tables, table => table.Name == "MsiPatchSequence"))
                {
                    entry.HasSequenceTable = true;
                    var rows = MsiTableCatalogReader.ReadPatchData(patch, 0, null, 32 << 20, new[] { "MsiPatchSequence" });
                    reads += rows.BytesRead;
                    if (rows.Status != "Complete") throw new InvalidDataException(rows.Diagnostic);
                    ReadFamilies(entry, rows.Tables[0], identity.Metadata.ProductCode);
                }
                entry.Reevaluate &= entry.Outcome != "Indeterminate";
                if (reads > 64L << 20) throw new InvalidDataException("The MSP set exceeds its aggregate metadata read limit.");
            }
            return Array.Exists(entries, entry => entry.UpdateKind == "Minor" && entry.Reevaluate)
                ? OrderUpgradeGroups(entries, identity, reads) : Order(entries, reads);
        }

        private static void ReadFamilies(MsiPatchSequenceEntry entry, MsiTableData table, string product)
        {
            var specific = new HashSet<string>(StringComparer.Ordinal);
            var neutral = new Dictionary<string, (string Sequence, object Attributes)>(StringComparer.Ordinal);
            // Target-specific rows take precedence over the same family's NULL row.
            for (int r = 0; r < table.Rows.Length; r++)
            {
                string family = (string)table.GetValue(r, "PatchFamily");
                if (table.GetValue(r, "ProductCode") as string == product) specific.Add(family);
                else if (table.GetValue(r, "ProductCode") == null)
                    neutral.Add(family, ((string)table.GetValue(r, "Sequence"), table.GetValue(r, "Attributes")));
            }
            for (int r = 0; r < table.Rows.Length; r++)
            {
                string family = table.GetValue(r, "PatchFamily") as string, target = table.GetValue(r, "ProductCode") as string;
                if (target != null && !MsiTransformApplicability.IsMsiGuid(target)) throw new InvalidDataException("A sequence row has a malformed ProductCode.");
                if (target != product && (target != null || specific.Contains(family))) continue;
                string text = table.GetValue(r, "Sequence") as string;
                // The documentation gives the specific row precedence. The native
                // metadata sequencing API can instead report a cycle when a neutral
                // and specific value straddle another patch. Leave that observed
                // disagreement unresolved rather than promising a native-safe order.
                if (target == product && neutral.TryGetValue(family, out var fallback) &&
                    (fallback.Sequence != text || !Equals(fallback.Attributes ?? 0, table.GetValue(r, "Attributes") ?? 0)))
                    Unknown(entry, "Conflicting neutral and target-specific family rows require native sequence verification.");
                string[] parts = text?.Split('.');
                if (string.IsNullOrEmpty(family) || family.Length > 72 || parts == null || parts.Length == 0 || parts.Length > 4)
                    throw new InvalidDataException("A patch family or sequence is malformed.");
                ulong version = 0;
                for (int p = 0; p < 4; p++)
                {
                    ushort value = 0;
                    if (p < parts.Length && !ushort.TryParse(parts[p], NumberStyles.None, CultureInfo.InvariantCulture, out value))
                        throw new InvalidDataException("A patch sequence component is outside 0 through 65535.");
                    version = (version << 16) | value;
                }
                int attributes = table.GetValue(r, "Attributes") is int flags ? flags : 0;
                if ((attributes & ~1) != 0 || !entry.Families.TryAdd(family, new MsiPatchSequenceEntry.Family(version, attributes)))
                    throw new InvalidDataException("A patch sequence has unsupported flags or duplicate effective families.");
            }
        }

        private static MsiPatchSequenceInfo Order(MsiPatchSequenceEntry[] entries, long read)
        {
            var superseders = new Dictionary<string, ulong>(StringComparer.Ordinal);
            var obsolete = new HashSet<string>(StringComparer.Ordinal);
            foreach (var entry in entries)
                if (entry.Outcome == "Candidate")
                {
                    if (!entry.HasSequenceTable) foreach (string code in entry.Obsolete) obsolete.Add(code);
                    foreach (var family in entry.Families)
                        if ((family.Value.Attributes & 1) != 0 && (!superseders.TryGetValue(family.Key, out ulong version) || version < family.Value.Version))
                            superseders[family.Key] = family.Value.Version;
                }
            foreach (var entry in entries)
                if (entry.Outcome == "Candidate")
                {
                    bool superseded = entry.Families.Count != 0;
                    foreach (var family in entry.Families)
                        if (!superseders.TryGetValue(family.Key, out ulong version) || version <= family.Value.Version) superseded = false;
                    if (superseded || !entry.HasSequenceTable && obsolete.Contains(entry.PatchCode)) entry.Outcome = "Superseded";
                }
            var indegree = new int[entries.Length];
            for (int i = 0; i < entries.Length; i++)
                if (entries[i].Outcome == "Candidate")
                    for (int j = i + 1; j < entries.Length; j++)
                    {
                        if (entries[j].Outcome != "Candidate") continue;
                        void Edge(int from, int to) { if (entries[from].Before.Add(to)) indegree[to]++; }
                        if (!entries[i].HasSequenceTable) { Edge(i, j); continue; }
                        if (!entries[j].HasSequenceTable) { Edge(j, i); continue; }
                        foreach (var family in entries[i].Families)
                            if (entries[j].Families.TryGetValue(family.Key, out var next))
                            {
                                if (family.Value.Version < next.Version) Edge(i, j);
                                else if (family.Value.Version > next.Version) Edge(j, i);
                            }
                    }
            var ordered = new List<string>();
            while (true)
            {
                int next = -1;
                for (int i = 0; i < entries.Length; i++) if (entries[i].Outcome == "Candidate" && indegree[i] == 0) { next = i; break; }
                if (next < 0) break;
                var entry = entries[next]; entry.Outcome = "Sequenced"; entry.Order = ordered.Count; ordered.Add(entry.Path);
                foreach (int after in entry.Before) indegree[after]--;
            }
            bool complete = true;
            foreach (var entry in entries)
            {
                if (entry.Outcome == "Candidate") Unknown(entry, "The patch family constraints contain a cycle.");
                if (entry.Outcome == "Indeterminate") complete = false;
            }
            if (!complete) return Uncertain(entries, read);
            return new MsiPatchSequenceInfo
            {
                Status = complete ? "Complete" : "Indeterminate",
                Patches = entries,
                OrderedPaths = complete ? ordered.ToArray() : Array.Empty<string>(),
                BytesRead = read
            };
        }

        private static void Unknown(MsiPatchSequenceEntry entry, string diagnostic) { entry.Outcome = "Indeterminate"; entry.Diagnostic = diagnostic; }
    }
}
