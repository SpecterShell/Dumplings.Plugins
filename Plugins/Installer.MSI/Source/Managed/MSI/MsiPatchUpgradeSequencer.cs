// SPDX-License-Identifier: Apache-2.0
// Sequence same-product minor upgrades, then place small updates at the highest
// compatible product version. Only detached summary identity is advanced here.
using System;
using System.Collections.Generic;

namespace Dumplings.WindowsInstaller.Partial
{
    public static partial class MsiPatchSequencer
    {
        private sealed class Phase
        {
            internal MsiPartialInfo Identity;
            internal MsiPatchSequenceEntry FollowingUpgrade;
            internal readonly List<MsiPatchSequenceEntry> Updates = new List<MsiPatchSequenceEntry>();
        }

        private static MsiPatchSequenceInfo OrderUpgradeGroups(MsiPatchSequenceEntry[] entries, MsiPartialInfo basis, long reads)
        {
            foreach (var entry in entries)
            {
                if (entry.Reevaluate) entry.Outcome = "Candidate";
                if (entry.UpdateKind == "Minor" && entry.Reevaluate)
                    foreach (var family in entry.Families)
                        if ((family.Value.Attributes & 1) != 0)
                            foreach (var other in entries)
                                if (other != entry && other.Reevaluate && other.Families.TryGetValue(family.Key, out var previous) && previous.Version < family.Value.Version)
                                    Unknown(entry, "Minor-upgrade supersedence affecting another supplied patch is not implemented.");
            }
            if (Array.Exists(entries, entry => entry.Outcome == "Indeterminate")) return Uncertain(entries, reads);
            var output = new List<string>();
            var legacy = Array.FindAll(entries, entry => entry.Outcome == "Candidate" && !entry.HasSequenceTable);
            var legacyOrder = Order(legacy, 0);
            if (legacyOrder.Status != "Complete") return Uncertain(entries, reads);
            // Legacy patches retain caller order, after their obsolete entries have
            // been removed. Applicability observes all preceding legacy upgrades.
            foreach (string path in legacyOrder.OrderedPaths)
            {
                var entry = Array.Find(legacy, item => item.Path == path);
                if (!SelectFor(entry, basis)) continue;
                output.Add(path);
                basis = After(entry, basis);
            }
            var phases = new List<Phase> { new Phase { Identity = basis } };
            var upgrades = new List<MsiPatchSequenceEntry>(Array.FindAll(entries,
                entry => entry.Outcome == "Candidate" && entry.HasSequenceTable && entry.UpdateKind == "Minor"));
            // List.Sort is not stable. Preserve input order for an unconstrained tie.
            var indices = new Dictionary<MsiPatchSequenceEntry, int>();
            for (int i = 0; i < entries.Length; i++) indices.Add(entries[i], i);
            upgrades.Sort((a, b) =>
            {
                int compare = a.UpdatedVersion.CompareTo(b.UpdatedVersion);
                return compare == 0 ? indices[a].CompareTo(indices[b]) : compare;
            });
            foreach (var entry in upgrades)
            {
                if (!SelectFor(entry, basis)) continue;
                phases[phases.Count - 1].FollowingUpgrade = entry;
                basis = After(entry, basis);
                phases.Add(new Phase { Identity = basis });
            }
            foreach (var entry in entries)
            {
                if (entry.Outcome != "Candidate" || !entry.HasSequenceTable || entry.UpdateKind != "Small") continue;
                bool selected = false;
                for (int i = phases.Count - 1; i >= 0; i--)
                {
                    if (SelectFor(entry, phases[i].Identity)) { phases[i].Updates.Add(entry); selected = true; break; }
                    if (entry.Outcome == "Indeterminate") break;
                    // A mismatch at a later version does not exclude the patch from
                    // an earlier phase. Selection here never mutates that identity.
                    entry.Outcome = "Candidate";
                }
                if (!selected && entry.Outcome != "Indeterminate") entry.Outcome = "Inapplicable";
            }
            if (Array.Exists(entries, entry => entry.Outcome == "Indeterminate")) return Uncertain(entries, reads);
            foreach (var phase in phases)
            {
                var small = phase.Updates.ToArray();
                foreach (var entry in small) entry.Outcome = "Candidate";
                var order = Order(small, 0);
                if (order.Status != "Complete") return Uncertain(entries, reads);
                output.AddRange(order.OrderedPaths);
                if (phase.FollowingUpgrade != null) output.Add(phase.FollowingUpgrade.Path);
            }
            for (int i = 0; i < output.Count; i++)
            {
                var entry = Array.Find(entries, item => item.Path == output[i]);
                entry.Outcome = "Sequenced"; entry.Order = i;
            }
            return new MsiPatchSequenceInfo { Status = "Complete", Patches = entries, OrderedPaths = output.ToArray(), BytesRead = reads };
        }

        private static bool SelectFor(MsiPatchSequenceEntry entry, MsiPartialInfo basis)
        {
            MsiApplicabilityResult match = null;
            string storage = null;
            foreach (var candidate in entry.Metadata.EmbeddedTransforms)
            {
                if (candidate.StorageName.StartsWith('#')) continue;
                var result = MsiTransformApplicability.EvaluatePatchTransform(candidate.Summary, candidate.StorageName, basis);
                if (result.Status == MsiApplicabilityStatus.Indeterminate) { Unknown(entry, "A transform has unproven applicability at the selected version."); return false; }
                if (result.Status != MsiApplicabilityStatus.Applicable) { entry.Applicability = result; continue; }
                if (match != null) { Unknown(entry, "Multiple normal transforms match the selected product version."); return false; }
                match = result; storage = candidate.StorageName;
            }
            if (match == null) { entry.Outcome = "Inapplicable"; entry.Diagnostic = "No normal transform applies to the selected product identity."; return false; }
            string companion = null;
            foreach (var candidate in entry.Metadata.EmbeddedTransforms)
                if (MsiCompoundMember.DirectoryNameEquality.Equals(candidate.StorageName, "#" + storage)) companion = candidate.StorageName;
            if (companion == null) { Unknown(entry, "The applicable transform has no declared # companion."); return false; }
            entry.Applicability = match; entry.TransformStorage = storage; entry.CompanionStorage = companion;
            entry.Diagnostic = null;
            entry.Outcome = "Selected";
            return true;
        }

        private static MsiPartialInfo After(MsiPatchSequenceEntry entry, MsiPartialInfo basis)
        {
            if (entry.UpdateKind != "Minor") return basis;
            var original = basis.Metadata;
            // Same-product minor upgrades advance only the identity fields used by
            // the metadata sequencing API. Database rows and payloads stay untouched.
            return new MsiPartialInfoWithSummary
            {
                Status = "Complete",
                SummaryInformation = (basis as MsiPartialInfoWithSummary)?.SummaryInformation,
                Metadata = new MsiPropertyEvidence
                {
                    ProductCode = original.ProductCode,
                    ProductVersion = entry.Applicability.AuthoredRevision.NewProductVersion,
                    UpgradeCode = original.UpgradeCode,
                    ProductLanguage = original.ProductLanguage,
                    ProductName = original.ProductName,
                    Manufacturer = original.Manufacturer,
                    AllUsers = original.AllUsers,
                    MsiInstallPerUser = original.MsiInstallPerUser
                }
            };
        }

        private static MsiPatchSequenceInfo Uncertain(MsiPatchSequenceEntry[] entries, long reads)
        {
            foreach (var entry in entries)
            {
                entry.Order = null;
                if (entry.Outcome is "Sequenced" or "Selected" or "Candidate") entry.Outcome = "NotSequenced";
            }
            return new MsiPatchSequenceInfo { Status = "Indeterminate", Patches = entries, OrderedPaths = Array.Empty<string>(), BytesRead = reads };
        }
    }
}
