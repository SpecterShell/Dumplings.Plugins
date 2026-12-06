// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public sealed class MsiTableCatalogInfo
    {
        public string Status { get; internal set; }
        public string Reason { get; internal set; }
        public string Diagnostic { get; internal set; }
        public bool EvidenceOnly => true;
        public long BytesRead { get; internal set; }
        public MsiCatalogTable[] Tables { get; internal set; }
    }

    public sealed class MsiCatalogTable
    {
        public string Name { get; internal set; }
        public MsiCatalogColumn[] Columns { get; internal set; }
    }

    public sealed class MsiCatalogColumn
    {
        public string Name { get; internal set; }
        public int Ordinal { get; internal set; }
        public ushort RawType { get; internal set; }
        public int DeclaredWidth => RawType & 0x00ff;
        public string StorageType
        {
            get
            {
                // The low byte is the declared SQL width, not the physical string reference width.
                // Native MST application can persist an empty new table with 0x0100
                // cleared. Its SQL column type is unchanged; decode by type/width bits.
                if ((RawType & 0x0eff) == 0x0800) return "Binary";
                if ((RawType & 0x0800) != 0) return "String";
                return DeclaredWidth == 2 ? "Int16" : DeclaredWidth == 4 ? "Int32" : "Unknown";
            }
        }
    }

    // Only persistent base-database schema; no _Validation, Property, table content or transforms.
    public static partial class MsiTableCatalogReader
    {
        private const int MaxTables = 4096, MaxColumns = 65536, MaxNameBytes = 1024;
        private static readonly string Tables = MsiStringPool.TableName("_Tables");
        private static readonly string Columns = MsiStringPool.TableName("_Columns");
        private static readonly string StringPool = MsiStringPool.TableName("_StringPool");
        private static readonly string StringData = MsiStringPool.TableName("_StringData");
        private static readonly string[] Required = { Tables, Columns, StringPool, StringData };

        public static MsiTableCatalogInfo Read(Stream stream, long offset, long? length, int maximumReadBytes) =>
            ReadCore(stream, offset, length, maximumReadBytes, patch: false);

        internal static MsiTableCatalogInfo ReadPatch(Stream stream, int maximumReadBytes) =>
            ReadCore(stream, 0, null, maximumReadBytes, patch: true);

        private static MsiTableCatalogInfo ReadCore(Stream stream, long offset, long? length, int maximumReadBytes, bool patch)
        {
            ArgumentNullException.ThrowIfNull(stream);
            if (!stream.CanRead || !stream.CanSeek) throw new ArgumentException("MSI catalog inspection requires a readable, seekable stream.", nameof(stream));
            if (offset < 0) throw new ArgumentOutOfRangeException(nameof(offset));
            if (maximumReadBytes <= 0 || maximumReadBytes > 32 * 1024 * 1024) throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));

            long? original = null;
            MsiCompoundMember member = null;
            MsiTableCatalogInfo result = null;
            try
            {
                long streamLength = stream.Length;
                if (offset > streamLength) throw new ArgumentOutOfRangeException(nameof(offset));
                long available = streamLength - offset;
                long memberLength = length ?? available;
                if (memberLength < 0 || memberLength > available) throw new ArgumentOutOfRangeException(nameof(length), "The MSI member must fit within the stream.");

                original = stream.Position;
                member = new MsiCompoundMember(stream, offset, memberLength, maximumReadBytes);
                member.Open(requireBaseDatabase: !patch);
                if (patch && member.RootClsid != new Guid("000c1086-0000-0000-c000-000000000046"))
                    throw new PartialReadException("NotMsp", "The CFB root is not a Windows Installer patch.");
                var streams = member.FindStreams(Required);
                if (streams.Count != Required.Length)
                    throw new PartialReadException("MissingCatalogTable", "The MSI _Tables, _Columns or catalog string streams are missing.");
                var catalog = Decode(streams[Tables], streams[Columns], new MsiStringPool(streams[StringPool], streams[StringData]));
                result = new MsiTableCatalogInfo { Status = "Complete", Tables = catalog, BytesRead = member.BytesRead };
            }
            catch (PartialReadException ex) { result = Failure(ex.Reason, ex.Message, member.BytesRead); }
            catch (DecoderFallbackException) { result = Failure("Malformed", "Invalid encoded MSI table or column name.", member.BytesRead); }
            catch (IOException ex) { result = Failure("ReadError", $"The source stream failed during MSI catalog inspection: {ex.Message}", member?.BytesRead ?? 0); }
            finally
            {
                if (original.HasValue)
                {
                    try { stream.Position = original.Value; }
                    catch (IOException ex)
                    {
                        if (result?.Tables != null)
                            result = Failure("ReadError", $"Could not restore the MSI source stream position: {ex.Message}", result.BytesRead);
                    }
                }
            }
            return result;
        }

        private static MsiTableCatalogInfo Failure(string reason, string diagnostic, long read) => new MsiTableCatalogInfo
        {
            Status = "Incomplete",
            Reason = reason,
            Diagnostic = diagnostic,
            BytesRead = read
        };

        private static byte[] ReadRows(MemberStream stream, string name, int rowWidth, int rowLimit)
        {
            if (stream.Length % rowWidth != 0) throw Malformed($"The MSI {name} table has an invalid row width.");
            if (stream.Length / rowWidth > rowLimit) throw Limit($"The MSI {name} table exceeds the row limit.");
            return stream.ReadAll(MsiStringPool.MaxTableBytes);
        }

        private static MsiCatalogTable[] Decode(MemberStream tableStream, MemberStream columnStream, MsiStringPool pool)
        {
            int width = pool.Width;
            byte[] tables = ReadRows(tableStream, "_Tables", width, MaxTables);
            byte[] columns = ReadRows(columnStream, "_Columns", 2 * width + 4, MaxColumns);
            var schema = new Dictionary<string, TableBuilder>(StringComparer.Ordinal);
            var names = new Dictionary<int, string>();
            string Name(int reference)
            {
                if (!names.TryGetValue(reference, out string name))
                {
                    name = pool.Decode(reference, MaxNameBytes, "MSI catalog");
                    names.Add(reference, name);
                }
                return name;
            }

            var ordered = new List<TableBuilder>(tables.Length / width);
            for (int at = 0; at < tables.Length; at += width)
            {
                string name = Name(pool.Reference(tables, at));
                var table = new TableBuilder(name);
                if (!schema.TryAdd(name, table)) throw Malformed("The MSI _Tables catalog has a duplicate table name.");
                ordered.Add(table);
            }

            // MSI stores _Columns as four column-major vectors: Table, Number, Name, Type.
            int rows = columns.Length / (2 * width + 4);
            int numberStart = rows * width;
            int nameStart = numberStart + rows * 2;
            int typeStart = nameStart + rows * width;
            for (int row = 0; row < rows; row++)
            {
                string tableName = Name(pool.Reference(columns, row * width));
                if (!schema.TryGetValue(tableName, out var table)) throw Malformed("The MSI _Columns catalog references a table absent from _Tables.");
                int ordinal = U16(columns, numberStart + row * 2) - 0x8000;
                ushort encodedType = U16(columns, typeStart + row * 2);
                if (ordinal <= 0 || encodedType == 0) throw Malformed("The MSI _Columns catalog has an invalid ordinal or null type.");
                string name = Name(pool.Reference(columns, nameStart + row * width));
                if (!table.Names.Add(name) || !table.Ordinals.Add(ordinal))
                    throw Malformed("The MSI _Columns catalog has a duplicate column name or ordinal.");
                table.Columns.Add(new MsiCatalogColumn { Name = name, Ordinal = ordinal, RawType = (ushort)(encodedType ^ 0x8000) });
            }
            pool.ValidateDataChain();

            var result = new MsiCatalogTable[ordered.Count];
            for (int i = 0; i < result.Length; i++)
            {
                TableBuilder table = ordered[i];
                table.Columns.Sort((left, right) => left.Ordinal.CompareTo(right.Ordinal));
                result[i] = new MsiCatalogTable { Name = table.Name, Columns = table.Columns.ToArray() };
            }
            return result;
        }

        private sealed class TableBuilder
        {
            internal readonly string Name;
            internal readonly HashSet<int> Ordinals = new HashSet<int>();
            internal readonly HashSet<string> Names = new HashSet<string>(StringComparer.Ordinal);
            internal readonly List<MsiCatalogColumn> Columns = new List<MsiCatalogColumn>();
            internal TableBuilder(string name) => Name = name;
        }
    }
}
