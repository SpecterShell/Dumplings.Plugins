// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Globalization;

namespace Dumplings.WindowsInstaller.Partial
{
    public enum MsiApplicabilityStatus { Applicable, Inapplicable, Indeterminate }

    public enum MsiApplicabilityCheck { Match, Mismatch, Missing, Malformed, Unsupported }

    public sealed class MsiApplicabilityCondition
    {
        public string Name { get; internal set; }
        public MsiApplicabilityCheck Status { get; internal set; }
        public string Expected { get; internal set; }
        public string Observed { get; internal set; }
        public string Detail { get; internal set; }
    }

    public sealed class MsiTransformRevisionEvidence
    {
        public string OriginalProductCode { get; internal set; }
        public string OriginalProductVersion { get; internal set; }
        public string NewProductCode { get; internal set; }
        public string NewProductVersion { get; internal set; }
        public string UpgradeCode { get; internal set; }
    }

    // This is summary validation against an unmodified MSI, not a transformed database or patch plan.
    public sealed class MsiApplicabilityResult
    {
        public MsiApplicabilityStatus Status { get; internal set; }
        public string Scope { get; internal set; }
        public string StorageName { get; internal set; }
        public ushort? ValidationFlags { get; internal set; }
        public ushort UnsupportedFlags { get; internal set; }
        public MsiTransformSummary AuthoredSummary { get; internal set; }
        public MsiTransformRevisionEvidence AuthoredRevision { get; internal set; }
        public MsiApplicabilityCondition[] Evidence { get; internal set; }
        public string[] MissingConditions { get; internal set; }
        public MsiApplicabilityResult[] EmbeddedTransforms { get; internal set; }
        public bool EvidenceOnly => true;
        public bool TransformsApplied => false;
        public bool PatchApplied => false;
    }

    public static class MsiTransformApplicability
    {
        // See MsiCreateTransformSummaryInfo, Character Count Summary and the Windows Installer SDK flags.
        private const ushort Language = 0x0001, Product = 0x0002, Platform = 0x0004, Upgrade = 0x0800;
        private const ushort Major = 0x0008, Minor = 0x0010, Update = 0x0020;
        private const ushort Less = 0x0040, LessOrEqual = 0x0080, Equal = 0x0100, GreaterOrEqual = 0x0200, Greater = 0x0400;
        private const ushort DepthMask = Major | Minor | Update;
        private const ushort RelationMask = Less | LessOrEqual | Equal | GreaterOrEqual | Greater;
        private const ushort SupportedFlags = Language | Product | Upgrade | DepthMask | RelationMask;
        private const int MaxSummaryText = 64 * 1024, MaxPatchTransforms = 256;

        /// <summary>
        /// Evaluates authored MST validation conditions, or screens an MSP's declared target list and
        /// evaluates its transform summaries individually against the same original base MSI.
        /// Applicable means all supported MST summary conditions were proven. It says nothing about
        /// applying rows, runtime compatibility, file deltas, the installed state, or patch sequencing.
        /// Supply the complete result from the bounded MSI property reader and the transform reader.
        /// Missing or incomplete reads are accepted and reported as indeterminate evidence.
        /// </summary>
        public static MsiApplicabilityResult Evaluate(MsiTransformReadInfo transform, MsiPartialInfo baseDatabase)
        {
            string scope = transform?.Kind == "MSP" ? "PatchTargetScreening" : "TransformValidation";
            if (transform?.Status != "Complete" || (transform.Kind != "MST" && transform.Kind != "MSP"))
            {
                var evidence = new List<MsiApplicabilityCondition>();
                Add(evidence, "TransformRead", MsiApplicabilityCheck.Missing, detail: transform?.Diagnostic ?? "No complete MST or MSP read result was supplied.");
                return Finish(scope, transform?.StorageName, null, 0, evidence);
            }

            MsiPropertyEvidence basis = baseDatabase?.Status == "Complete" ? baseDatabase.Metadata : null;
            string baseTemplate = (baseDatabase as MsiPartialInfoWithSummary)?.SummaryInformation?.Template;
            return transform.Kind == "MSP"
                ? EvaluatePatch(transform, basis, baseTemplate)
                : EvaluateTransform(transform.Summary, transform.StorageName, basis, baseTemplate);
        }

        // Native patch XML represents a depth-only version condition as
        // ComparisonType=None. DTF's standalone IsTransformValid instead assumes
        // equality. Keep that existing conservative standalone policy separate
        // from the observed native metadata-sequencing rule.
        internal static MsiApplicabilityResult EvaluatePatchTransform(MsiTransformSummary summary, string storage, MsiPartialInfo basis)
        {
            var authored = summary;
            ushort? flags = summary?.ValidationFlags;
            int depth = flags.GetValueOrDefault() & DepthMask;
            if ((depth == Major || depth == Minor || depth == Update) && (flags.Value & RelationMask) == 0)
                summary = new MsiTransformSummary
                {
                    Template = authored.Template,
                    LastSavedBy = authored.LastSavedBy,
                    RevisionNumber = authored.RevisionNumber,
                    ValidationFlags = (ushort)(flags.Value & ~DepthMask),
                    ErrorFlags = authored.ErrorFlags
                };
            var result = EvaluateTransform(summary, storage, basis?.Metadata, (basis as MsiPartialInfoWithSummary)?.SummaryInformation?.Template);
            result.Scope = "PatchTransformMetadata";
            result.AuthoredSummary = authored; result.ValidationFlags = flags;
            return result;
        }

        private static MsiApplicabilityResult EvaluateTransform(MsiTransformSummary summary, string storage, MsiPropertyEvidence basis, string baseTemplate)
        {
            var evidence = new List<MsiApplicabilityCondition>();
            const string scope = "TransformValidation";
            if (summary == null)
            {
                Add(evidence, "TransformSummary", MsiApplicabilityCheck.Missing);
                return Finish(scope, storage, null, 0, evidence);
            }

            ushort flags = summary.ValidationFlags.GetValueOrDefault();
            ushort unsupported = (ushort)(flags & ~SupportedFlags);
            if (!summary.ValidationFlags.HasValue)
                Add(evidence, "ValidationFlags", MsiApplicabilityCheck.Missing);
            if ((unsupported & Platform) != 0)
                Add(evidence, "Platform", MsiApplicabilityCheck.Unsupported, summary.Template, baseTemplate,
                    "No platform validation rule is established for this evaluator.");
            if ((unsupported & ~Platform) != 0)
                Add(evidence, "ValidationFlags", MsiApplicabilityCheck.Unsupported, observed: Hex(unsupported & ~Platform));
            if (basis == null)
                Add(evidence, "BaseDatabase", MsiApplicabilityCheck.Missing);

            // PID_REVNUMBER stores both identities. Only the original side is a comparison operand.
            // PID_LASTAUTHOR describes the post-transform template; it is not a condition.
            var revision = summary.RevisionNumber;
            string[] parts = revision != null && revision.Length <= MaxSummaryText ? revision.Split(';', 4) : null;
            var template = summary.Template;
            bool validTemplate = TryLanguage(template, out int language);
            if (!validTemplate)
                Add(evidence, "TransformTemplate", template == null ? MsiApplicabilityCheck.Missing : MsiApplicabilityCheck.Malformed);
            if (parts == null || parts.Length != 3 || !TryRevisionPart(parts[0], out var oldCode, out var oldVersion, out uint original) ||
                !TryRevisionPart(parts[1], out var newCode, out var newVersion, out _) ||
                (parts[2].Trim().Length != 0 && !IsMsiGuid(parts[2].Trim())))
            {
                Add(evidence, "TransformRevision", revision == null ? MsiApplicabilityCheck.Missing : MsiApplicabilityCheck.Malformed);
                return Finish(scope, storage, summary, unsupported, evidence);
            }

            string upgradeCode = parts[2].Trim();
            if ((flags & Product) != 0)
                CompareGuid(evidence, "ProductCode", oldCode, basis?.ProductCode);
            if ((flags & Upgrade) != 0)
                CompareGuid(evidence, "UpgradeCode", upgradeCode, basis?.UpgradeCode);
            if ((flags & Language) != 0 && validTemplate)
            {
                int? actual = basis?.ProductLanguage;
                Add(evidence, "ProductLanguage", language == 0 ? MsiApplicabilityCheck.Match : actual == null ? MsiApplicabilityCheck.Missing :
                    actual < 0 || actual > ushort.MaxValue ? MsiApplicabilityCheck.Malformed :
                    actual == language ? MsiApplicabilityCheck.Match : MsiApplicabilityCheck.Mismatch,
                    language.ToString(CultureInfo.InvariantCulture), actual?.ToString(CultureInfo.InvariantCulture),
                    language == 0 ? "The transform specifies no language restriction." : null);
            }

            unsupported |= CompareVersion(evidence, flags, oldVersion, original, basis?.ProductVersion);
            var result = Finish(scope, storage, summary, unsupported, evidence);
            result.AuthoredRevision = new MsiTransformRevisionEvidence
            {
                OriginalProductCode = oldCode,
                OriginalProductVersion = oldVersion,
                NewProductCode = newCode,
                NewProductVersion = newVersion,
                UpgradeCode = upgradeCode
            };
            return result;
        }

        private static MsiApplicabilityResult EvaluatePatch(MsiTransformReadInfo patch, MsiPropertyEvidence basis, string baseTemplate)
        {
            var evidence = new List<MsiApplicabilityCondition>();
            const string scope = "PatchTargetScreening";
            string targets = patch.Summary?.Template, product = basis?.ProductCode;
            if (targets == null)
                Add(evidence, "PatchTargetProductCode", MsiApplicabilityCheck.Missing);
            else if (targets.Length > MaxSummaryText)
                Add(evidence, "PatchTargetProductCode", MsiApplicabilityCheck.Malformed, detail: "The patch target list exceeds the summary text limit.");
            else
            {
                bool match = false, valid = true;
                foreach (string target in targets.Split(';'))
                {
                    if (!IsMsiGuid(target)) { valid = false; break; }
                    if (target == product) match = true;
                }
                Add(evidence, "PatchTargetProductCode", !valid ? MsiApplicabilityCheck.Malformed :
                    string.IsNullOrEmpty(product) ? MsiApplicabilityCheck.Missing : !IsMsiGuid(product) ? MsiApplicabilityCheck.Malformed :
                    match ? MsiApplicabilityCheck.Match : MsiApplicabilityCheck.Mismatch, targets, product,
                    "Matches only the declared MSP target list. PATCH on initial installation can bypass this screen.");
            }

            // Transforms can be alternatives or sequential (including # companion transforms).
            // A comparison against the same original MSI is evidence, never proof of a viable sequence.
            Add(evidence, "PatchSequence", MsiApplicabilityCheck.Missing, detail: "Patch sequencing and installed state were not evaluated.");
            var entries = patch.EmbeddedTransforms;
            MsiApplicabilityResult[] results = Array.Empty<MsiApplicabilityResult>();
            ushort unsupported = 0;
            if (entries == null || entries.Length == 0 || entries.Length > MaxPatchTransforms)
                Add(evidence, "EmbeddedTransforms", entries?.Length > MaxPatchTransforms ? MsiApplicabilityCheck.Malformed : MsiApplicabilityCheck.Missing);
            else
            {
                results = new MsiApplicabilityResult[entries.Length];
                for (int i = 0; i < entries.Length; i++)
                {
                    results[i] = EvaluateTransform(entries[i]?.Summary, entries[i]?.StorageName, basis, baseTemplate);
                    unsupported |= results[i].UnsupportedFlags;
                }
            }
            var result = Finish(scope, null, patch.Summary, unsupported, evidence);
            result.EmbeddedTransforms = results;
            return result;
        }

        private static ushort CompareVersion(List<MsiApplicabilityCondition> evidence, ushort flags, string expected, uint original, string actual)
        {
            int relation = flags & RelationMask, depth = flags & DepthMask;
            if (depth == 0 && relation == 0) return 0;
            int fields = depth == Major ? 1 : depth == Minor ? 2 : depth == Update ? 3 : 0;
            if (fields == 0 || (relation & (relation - 1)) != 0)
            {
                Add(evidence, "ProductVersion", MsiApplicabilityCheck.Unsupported, expected, actual,
                    "Version validation requires one comparison depth and at most one relationship flag.");
                return (ushort)(relation | depth);
            }

            // Compare the supplied database with the original database. Without a relationship
            // flag, DTF uses equality on the selected fields. DTF does not implement inequalities.
            string op = relation switch { Less => "<", LessOrEqual => "<=", GreaterOrEqual => ">=", Greater => ">", _ => "=" };
            var status = MsiApplicabilityCheck.Missing;
            if (!string.IsNullOrEmpty(actual))
            {
                if (!TryVersion(actual, out uint candidate)) status = MsiApplicabilityCheck.Malformed;
                else
                {
                    int shift = fields == 1 ? 24 : fields == 2 ? 16 : 0;
                    int comparison = (candidate >> shift).CompareTo(original >> shift);
                    bool match = relation switch
                    {
                        Less => comparison < 0,
                        LessOrEqual => comparison <= 0,
                        GreaterOrEqual => comparison >= 0,
                        Greater => comparison > 0,
                        _ => comparison == 0
                    };
                    status = match ? MsiApplicabilityCheck.Match : MsiApplicabilityCheck.Mismatch;
                }
            }
            Add(evidence, "ProductVersion", status, expected, actual, $"Base MSI {op} original transform version, first {fields} field(s).");
            return 0;
        }

        private static void CompareGuid(List<MsiApplicabilityCondition> evidence, string name, string expected, string actual) =>
            Add(evidence, name, string.IsNullOrEmpty(expected) || string.IsNullOrEmpty(actual) ? MsiApplicabilityCheck.Missing :
                !IsMsiGuid(actual) ? MsiApplicabilityCheck.Malformed : expected == actual ? MsiApplicabilityCheck.Match : MsiApplicabilityCheck.Mismatch,
                expected, actual);

        internal static bool IsMsiGuid(string text) => text != null && text.Length == 38 &&
            Guid.TryParseExact(text, "B", out var guid) && string.Equals(text, guid.ToString("B").ToUpperInvariant(), StringComparison.Ordinal);

        private static bool TryRevisionPart(string text, out string code, out string version, out uint packed)
        {
            code = version = null;
            packed = 0;
            text = text.Trim();
            if (text.Length <= 38 || !IsMsiGuid(text.Substring(0, 38))) return false;
            code = text.Substring(0, 38);
            version = text.Substring(38).TrimStart();
            return TryVersion(version, out packed);
        }

        internal static bool TryVersion(string text, out uint packed)
        {
            packed = 0;
            if (text == null || text.Length == 0 || text.Length > 32) return false;
            string[] fields = text.Split('.', 5);
            if (fields.Length < 3 || fields.Length > 4) return false;
            for (int i = 0; i < fields.Length; i++)
            {
                if (!TryUnsigned(fields[i], i < 2 ? byte.MaxValue : i == 2 ? ushort.MaxValue : uint.MaxValue, out uint part)) return false;
                if (i < 3) packed = (packed << (i == 2 ? 16 : 8)) | part;
            }
            return true;
        }

        internal static bool TryLanguage(string template, out int language)
        {
            language = 0;
            if (template == null || template.Length > MaxSummaryText) return false;
            if (template.Length == 0) return true;
            int separator = template.IndexOf(';');
            if (separator < 0) return false;
            var text = template.AsSpan(separator + 1).Trim();
            if (text.IsEmpty) return true;
            if (!TryUnsigned(text, ushort.MaxValue, out uint value)) return false;
            language = (int)value;
            return true;
        }

        private static bool TryUnsigned(ReadOnlySpan<char> text, uint max, out uint value)
        {
            value = 0;
            return text.Length >= 1 && text.Length <= 10 && text.IndexOf('\0') < 0 &&
                uint.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out value) && value <= max;
        }

        private static string Hex(int value) => $"0x{value:X4}";

        private static void Add(List<MsiApplicabilityCondition> evidence, string name, MsiApplicabilityCheck status,
            string expected = null, string observed = null, string detail = null) =>
            evidence.Add(new MsiApplicabilityCondition { Name = name, Status = status, Expected = expected, Observed = observed, Detail = detail });

        private static MsiApplicabilityResult Finish(string scope, string storage, MsiTransformSummary summary,
            ushort unsupported, List<MsiApplicabilityCondition> evidence)
        {
            var missing = new List<string>();
            bool mismatch = false, malformed = false;
            foreach (var condition in evidence)
            {
                if (condition.Status == MsiApplicabilityCheck.Mismatch) mismatch = true;
                else if (condition.Status != MsiApplicabilityCheck.Match)
                {
                    if (!missing.Contains(condition.Name)) missing.Add(condition.Name);
                    malformed |= condition.Status == MsiApplicabilityCheck.Malformed;
                }
            }
            // A proven mismatch suffices even if another check is unknown. A malformed input
            // is not treated as a trustworthy assertion about applicability.
            return new MsiApplicabilityResult
            {
                Status = mismatch && !malformed ? MsiApplicabilityStatus.Inapplicable :
                    missing.Count != 0 ? MsiApplicabilityStatus.Indeterminate : MsiApplicabilityStatus.Applicable,
                Scope = scope,
                StorageName = storage,
                ValidationFlags = summary?.ValidationFlags,
                UnsupportedFlags = unsupported,
                AuthoredSummary = summary,
                Evidence = evidence.ToArray(),
                MissingConditions = missing.ToArray(),
                EmbeddedTransforms = Array.Empty<MsiApplicabilityResult>()
            };
        }
    }
}
