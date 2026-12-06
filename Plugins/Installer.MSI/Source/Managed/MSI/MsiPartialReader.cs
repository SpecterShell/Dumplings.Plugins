// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public class MsiPartialInfo
    {
        public string Status { get; internal set; }
        public string Reason { get; internal set; }
        public string Diagnostic { get; internal set; }
        public bool EvidenceOnly => true;
        public long BytesRead { get; internal set; }
        public MsiPropertyEvidence Metadata { get; internal set; }
    }

    public sealed class MsiPartialInfoWithSummary : MsiPartialInfo
    {
        public MsiSummaryEvidence SummaryInformation { get; internal set; }
    }

    public sealed class MsiPropertyEvidence
    {
        public string ProductCode { get; internal set; }
        public string UpgradeCode { get; internal set; }
        public string ProductName { get; internal set; }
        public string ProductVersion { get; internal set; }
        public string Manufacturer { get; internal set; }
        public int? ProductLanguage { get; internal set; }
        public string AllUsers { get; internal set; }
        public string MsiInstallPerUser { get; internal set; }
    }

    public static class MsiPartialReader
    {
        private const int MaxRows = 16384, MaxPropertyBytes = 65536;
        private static readonly string Property = MsiStringPool.TableName("Property");
        private static readonly string StringPool = MsiStringPool.TableName("_StringPool");
        private static readonly string StringData = MsiStringPool.TableName("_StringData");
        private static readonly string[] Required = { Property, StringPool, StringData };
        private static readonly string[] WithSummary = { Property, StringPool, StringData, MsiSummaryInformation.StreamName };
        private static readonly HashSet<string> Selected = new HashSet<string>(StringComparer.Ordinal)
        {
            "ProductCode", "UpgradeCode", "ProductName", "ProductVersion", "Manufacturer", "ProductLanguage", "ALLUSERS", "MSIINSTALLPERUSER"
        };

        public static MsiPartialInfo Read(Stream stream, long offset, long? length, int maximumReadBytes) =>
            Read(stream, offset, length, maximumReadBytes, false);

        public static MsiPartialInfo Read(Stream stream, long offset, long? length, int maximumReadBytes, bool includeSummaryInformation)
        {
            ArgumentNullException.ThrowIfNull(stream);
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("MSI partial inspection requires a readable, seekable stream.", nameof(stream));
            if (offset < 0) throw new ArgumentOutOfRangeException(nameof(offset));
            if (maximumReadBytes <= 0 || maximumReadBytes > 32 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));

            long? original = null;
            MsiCompoundMember member = null;
            MsiPartialInfo result = null;
            try
            {
                long streamLength = stream.Length;
                if (offset > streamLength) throw new ArgumentOutOfRangeException(nameof(offset));
                long available = streamLength - offset;
                long memberLength = length ?? available;
                if (memberLength < 0 || memberLength > available) throw new ArgumentOutOfRangeException(nameof(length), "The MSI member must fit within the stream.");

                original = stream.Position;
                member = new MsiCompoundMember(stream, offset, memberLength, maximumReadBytes);
                member.Open();
                var streams = member.FindStreams(includeSummaryInformation ? WithSummary : Required);
                if (!streams.TryGetValue(Property, out var property) || !streams.TryGetValue(StringPool, out var pool) ||
                    !streams.TryGetValue(StringData, out var data))
                    throw new PartialReadException("MissingPropertyTable", "The MSI Property table or its string streams are missing.");
                var metadata = ReadProperties(property, pool, data);
                if (includeSummaryInformation)
                {
                    if (!streams.TryGetValue(MsiSummaryInformation.StreamName, out var summary))
                        throw new PartialReadException("MissingSummaryInformation", "The root MSI SummaryInformation stream is missing.");
                    result = new MsiPartialInfoWithSummary { SummaryInformation = MsiSummaryInformation.Read(summary) };
                }
                else result = new MsiPartialInfo();
                result.Status = "Complete";
                result.Metadata = metadata;
                result.BytesRead = member.BytesRead;
            }
            catch (PartialReadException ex) { result = Failure(ex.Reason, ex.Message, member.BytesRead); }
            catch (DecoderFallbackException) { result = Failure("Malformed", "Invalid encoded MSI property string.", member.BytesRead); }
            catch (IOException ex) { result = Failure("ReadError", $"The source stream failed during MSI inspection: {ex.Message}", member?.BytesRead ?? 0); }
            finally
            {
                if (original.HasValue)
                {
                    try { stream.Position = original.Value; }
                    catch (IOException ex)
                    {
                        // A failed range request can poison the stream. Preserve the earlier failure.
                        if (result?.Metadata != null)
                            result = Failure("ReadError", $"Could not restore the MSI source stream position: {ex.Message}", result.BytesRead);
                    }
                }
            }
            return result;
        }

        private static MsiPartialInfo Failure(string reason, string diagnostic, long read) => new MsiPartialInfo
        {
            Status = "Incomplete",
            Reason = reason,
            Diagnostic = diagnostic,
            BytesRead = read
        };

        private static MsiPropertyEvidence ReadProperties(MemberStream property, MemberStream poolStream, MemberStream data)
        {
            var pool = new MsiStringPool(poolStream, data);
            int width = pool.Width;

            if (property.Length % (2 * width) != 0) throw Malformed("Invalid MSI Property table size for its string reference width.");
            int rows = (int)Math.Min(int.MaxValue, property.Length / (2 * width));
            if (rows > MaxRows) throw Limit("The MSI Property table exceeds the row limit.");
            byte[] table = property.ReadAll(MsiStringPool.MaxTableBytes);
            var selected = new Dictionary<string, string>(StringComparer.Ordinal);
            var keys = new HashSet<string>(StringComparer.Ordinal);
            int columnBytes = rows * width;
            for (int i = 0; i < columnBytes; i += width)
            {
                // MSI stores all Property references before all Value references, not interleaved rows.
                int key = pool.Reference(table, i), value = pool.Reference(table, columnBytes + i);
                if (!pool.IsDefined(key) || (value != 0 && !pool.IsDefined(value)))
                    throw Malformed("The MSI Property table references a missing string.");
                string name = pool.Decode(key, 256, "MSI property");
                if (!keys.Add(name)) throw Malformed("The MSI Property table contains a duplicate key.");
                if (Selected.Contains(name)) selected.Add(name, value == 0 ? null : pool.Decode(value, MaxPropertyBytes, "MSI property"));
            }
            pool.ValidateDataChain();

            string Get(string name) => selected.TryGetValue(name, out var value) ? value : null;
            string product = Get("ProductCode");
            if (product == null) throw new PartialReadException("MissingProductCode", "The base MSI Property table has no ProductCode.");
            string language = Get("ProductLanguage");
            int? languageId = null;
            if (language != null)
            {
                if (!ushort.TryParse(language, NumberStyles.None, CultureInfo.InvariantCulture, out ushort parsed))
                    throw new PartialReadException("InvalidProperty", "MSI ProductLanguage is not a numeric LANGID.");
                languageId = parsed;
            }
            return new MsiPropertyEvidence
            {
                ProductCode = Code(product, "ProductCode"),
                UpgradeCode = Code(Get("UpgradeCode"), "UpgradeCode"),
                ProductName = Get("ProductName"),
                ProductVersion = Get("ProductVersion"),
                Manufacturer = Get("Manufacturer"),
                ProductLanguage = languageId,
                AllUsers = Get("ALLUSERS"),
                MsiInstallPerUser = Get("MSIINSTALLPERUSER")
            };
        }

        private static string Code(string value, string field)
        {
            if (value == null) return null;
            if (!Guid.TryParseExact(value, "B", out var code))
                throw new PartialReadException("InvalidProperty", $"MSI {field} is not a braced GUID.");
            return code.ToString("B").ToUpperInvariant();
        }

        internal static Encoding GetEncoding(int codePage, string source = "MSI string pool")
        {
            Encoding encoding = codePage == 0 && !OperatingSystem.IsWindows() ? Encoding.ASCII : CodePagesEncodingProvider.Instance.GetEncoding(codePage);
            if (encoding == null)
            {
                try { encoding = Encoding.GetEncoding(codePage); }
                catch (ArgumentException) { throw new PartialReadException("UnsupportedCodePage", $"The {source} uses an unavailable code page."); }
                catch (NotSupportedException) { throw new PartialReadException("UnsupportedCodePage", $"The {source} uses an unavailable code page."); }
            }
            encoding = (Encoding)encoding.Clone();
            encoding.DecoderFallback = DecoderFallback.ExceptionFallback;
            return encoding;
        }

    }
}
