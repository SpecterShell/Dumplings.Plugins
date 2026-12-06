// SPDX-License-Identifier: Apache-2.0
// Bounded advisory validation against persistent _Validation metadata: nullability,
// integer MinValue/MaxValue ranges, Set enumerations and KeyTable/KeyColumn foreign keys.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using static Dumplings.WindowsInstaller.Partial.MsiCompoundMember;

namespace Dumplings.WindowsInstaller.Partial
{
    public enum MsiValidationSeverity { Error, Warning }

    public sealed class MsiValidationDiagnostic
    {
        public string Rule { get; internal set; }
        public MsiValidationSeverity Severity { get; internal set; }
        public string Table { get; internal set; }
        public string Column { get; internal set; }
        public int? RowIndex { get; internal set; }
        public string RowKey { get; internal set; }
        public object Value { get; internal set; }
        public string Expected { get; internal set; }
        public string Message { get; internal set; }
    }

    public sealed class MsiDatabaseValidationResult
    {
        public string Status { get; internal set; }
        public string Reason { get; internal set; }
        public string Diagnostic { get; internal set; }
        public bool EvidenceOnly => true;
        public bool Advisory => true;
        public bool HasValidationTable { get; internal set; }
        public bool IsValid { get; internal set; }
        public int TablesChecked { get; internal set; }
        public int RulesEvaluated { get; internal set; }
        public int RowsChecked { get; internal set; }
        public int ErrorCount { get; internal set; }
        public int WarningCount { get; internal set; }
        public bool Truncated { get; internal set; }
        public long BytesRead { get; internal set; }
        public MsiValidationDiagnostic[] Diagnostics { get; internal set; }
    }

    public static class MsiDatabaseValidator
    {
        public const int DefaultMaximumReadBytes = 8 * 1024 * 1024;
        public const int DefaultMaximumDiagnostics = 1024;

        /// <summary>
        /// Validates persistent MSI table rows against the database's _Validation table metadata
        /// without modifying the database or executing installer logic.
        /// </summary>
        public static MsiDatabaseValidationResult Validate(Stream stream, long offset = 0, long? length = null,
            int maximumReadBytes = DefaultMaximumReadBytes, string[] tables = null, int maximumDiagnostics = DefaultMaximumDiagnostics) =>
            MsiTableCatalogReader.ValidateDatabase(stream, offset, length, maximumReadBytes, tables, maximumDiagnostics);

        /// <summary>
        /// Opens a base MSI file read-only and validates persistent table rows against _Validation metadata.
        /// </summary>
        public static MsiDatabaseValidationResult ValidateFile(string path, int maximumReadBytes = DefaultMaximumReadBytes,
            string[] tables = null, int maximumDiagnostics = DefaultMaximumDiagnostics)
        {
            if (string.IsNullOrWhiteSpace(path) || !Path.IsPathFullyQualified(path))
                throw new ArgumentException("Use an absolute filesystem path.", nameof(path));
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            return Validate(stream, 0, null, maximumReadBytes, tables, maximumDiagnostics);
        }
    }

    public static partial class MsiTableCatalogReader
    {
        private sealed class ValidationRuleRow
        {
            internal int ValidationRowIndex;
            internal string Table;
            internal string Column;
            internal string Nullable;
            internal int? MinValue;
            internal int? MaxValue;
            internal string KeyTable;
            internal int? KeyColumn;
            internal string Category;
            internal string Set;
        }

        internal static MsiDatabaseValidationResult ValidateDatabase(Stream stream, long offset, long? length,
            int maximumReadBytes, string[] tables, int maximumDiagnostics)
        {
            ArgumentNullException.ThrowIfNull(stream);
            if (!stream.CanRead || !stream.CanSeek)
                throw new ArgumentException("MSI validation requires a readable, seekable stream.", nameof(stream));
            if (offset < 0) throw new ArgumentOutOfRangeException(nameof(offset));
            if (maximumReadBytes <= 0 || maximumReadBytes > 32 * 1024 * 1024)
                throw new ArgumentOutOfRangeException(nameof(maximumReadBytes));
            if (maximumDiagnostics <= 0 || maximumDiagnostics > 65536)
                throw new ArgumentOutOfRangeException(nameof(maximumDiagnostics));

            HashSet<string> requestedTables = null;
            if (tables != null && tables.Length != 0)
            {
                if (tables.Length > MaxTables)
                    throw new ArgumentException("Requested table count exceeds the catalog limit.", nameof(tables));
                requestedTables = new HashSet<string>(StringComparer.Ordinal);
                foreach (string name in tables)
                    if (string.IsNullOrWhiteSpace(name) || !requestedTables.Add(name))
                        throw new ArgumentException("Table names must be nonempty and unique.", nameof(tables));
            }

            long? saved = null;
            MsiCompoundMember member = null;
            MsiDatabaseValidationResult result = null;
            try
            {
                long sourceLength = stream.Length;
                if (offset > sourceLength || length < 0 || length > sourceLength - offset)
                    throw new ArgumentOutOfRangeException(nameof(length));
                saved = stream.Position;
                member = new MsiCompoundMember(stream, offset, length ?? (sourceLength - offset), maximumReadBytes);
                member.Open(requireBaseDatabase: true);

                string validationEncoded = MsiStringPool.TableName("_Validation");
                var initialNames = new string[Required.Length + 1];
                Array.Copy(Required, initialNames, Required.Length);
                initialNames[Required.Length] = validationEncoded;
                var streams = member.FindStreams(initialNames);
                foreach (string name in Required)
                    if (!streams.ContainsKey(name))
                        throw new PartialReadException("MissingCatalogTable", "The MSI table catalog or string streams are missing.");

                var pool = new MsiStringPool(streams[StringPool], streams[StringData]);
                var catalog = Decode(streams[Tables], streams[Columns], pool);
                var catalogLookup = new Dictionary<string, MsiCatalogTable>(catalog.Length, StringComparer.Ordinal);
                foreach (var table in catalog) catalogLookup.Add(table.Name, table);

                if (requestedTables != null)
                {
                    foreach (string name in requestedTables)
                        if (!catalogLookup.ContainsKey(name))
                            throw new PartialReadException("MissingTable", $"The MSI catalog does not declare table '{name}'.");
                }

                if (!catalogLookup.TryGetValue("_Validation", out var validationSchema))
                {
                    pool.ValidateDataChain();
                    result = new MsiDatabaseValidationResult
                    {
                        Status = "Complete",
                        HasValidationTable = false,
                        IsValid = false,
                        WarningCount = 1,
                        BytesRead = member.BytesRead,
                        Diagnostics = new[]
                        {
                            new MsiValidationDiagnostic
                            {
                                Rule = "MissingValidationTable",
                                Severity = MsiValidationSeverity.Warning,
                                Table = "_Validation",
                                Message = "The MSI database does not contain a _Validation table."
                            }
                        }
                    };
                }
                else
                {
                var decodedStrings = new Dictionary<int, string>();
                int cellBudget = 1048576;
                streams.TryGetValue(validationEncoded, out var validationStream);
                var validationData = DecodeData(validationSchema, validationStream, pool, decodedStrings, ref cellBudget);
                var ruleColumns = BindValidationColumns(validationSchema);

                var diagnostics = new List<MsiValidationDiagnostic>();
                int errorCount = 0, warningCount = 0;
                bool truncated = false;
                bool AddDiagnostic(MsiValidationDiagnostic item)
                {
                    if (diagnostics.Count >= maximumDiagnostics) { truncated = true; return false; }
                    diagnostics.Add(item);
                    if (item.Severity == MsiValidationSeverity.Error) errorCount++;
                    else warningCount++;
                    return true;
                }

                var rulesByTable = new Dictionary<string, List<ValidationRuleRow>>(StringComparer.Ordinal);
                var tableOrder = new List<string>();
                var neededStreamNames = new HashSet<string>(StringComparer.Ordinal);
                for (int r = 0; r < validationData.Rows.Length; r++)
                {
                    var row = validationData.Rows[r];
                    string targetTable = row[ruleColumns.Table] as string;
                    string targetColumn = row[ruleColumns.Column] as string;
                    if (string.IsNullOrEmpty(targetTable) || string.IsNullOrEmpty(targetColumn))
                    {
                        if (!AddDiagnostic(new MsiValidationDiagnostic
                        {
                            Rule = "InvalidRule",
                            Severity = MsiValidationSeverity.Warning,
                            Table = "_Validation",
                            RowIndex = r,
                            Message = "A _Validation row has a null Table or Column name."
                        })) break;
                        continue;
                    }
                    if (!catalogLookup.ContainsKey(targetTable)) continue;
                    if (requestedTables != null && !requestedTables.Contains(targetTable)) continue;

                    var rule = new ValidationRuleRow
                    {
                        ValidationRowIndex = r,
                        Table = targetTable,
                        Column = targetColumn,
                        Nullable = row[ruleColumns.Nullable] as string,
                        MinValue = ruleColumns.MinValue >= 0 ? row[ruleColumns.MinValue] as int? : null,
                        MaxValue = ruleColumns.MaxValue >= 0 ? row[ruleColumns.MaxValue] as int? : null,
                        KeyTable = ruleColumns.KeyTable >= 0 ? row[ruleColumns.KeyTable] as string : null,
                        KeyColumn = ruleColumns.KeyColumn >= 0 ? row[ruleColumns.KeyColumn] as int? : null,
                        Category = ruleColumns.Category >= 0 ? row[ruleColumns.Category] as string : null,
                        Set = ruleColumns.Set >= 0 ? row[ruleColumns.Set] as string : null
                    };
                    if (!rulesByTable.TryGetValue(targetTable, out var list))
                    {
                        list = new List<ValidationRuleRow>();
                        rulesByTable.Add(targetTable, list);
                        tableOrder.Add(targetTable);
                    }
                    list.Add(rule);
                    neededStreamNames.Add(MsiStringPool.TableName(targetTable));
                    if (!string.IsNullOrEmpty(rule.KeyTable))
                    {
                        foreach (string fkTable in rule.KeyTable.Split(';'))
                            if (catalogLookup.ContainsKey(fkTable))
                                neededStreamNames.Add(MsiStringPool.TableName(fkTable));
                    }
                }

                var extraNames = new List<string>();
                foreach (string encoded in neededStreamNames)
                    if (!streams.ContainsKey(encoded)) extraNames.Add(encoded);
                if (extraNames.Count != 0)
                {
                    foreach (var pair in member.FindStreams(extraNames.ToArray()))
                        streams.TryAdd(pair.Key, pair.Value);
                }

                var loadedTables = new Dictionary<string, MsiTableData>(StringComparer.Ordinal)
                {
                    ["_Validation"] = validationData
                };
                MsiTableData LoadTable(string name)
                {
                    if (loadedTables.TryGetValue(name, out var cached)) return cached;
                    var schema = catalogLookup[name];
                    streams.TryGetValue(MsiStringPool.TableName(name), out var tableStream);
                    var decoded = DecodeData(schema, tableStream, pool, decodedStrings, ref cellBudget);
                    loadedTables.Add(name, decoded);
                    return decoded;
                }

                var fkIndexCache = new Dictionary<(string Table, int Column), HashSet<object>>();
                HashSet<object> GetForeignKeyValues(string targetTable, int keyColumn)
                {
                    var key = (targetTable, keyColumn);
                    if (fkIndexCache.TryGetValue(key, out var values)) return values;
                    var tableData = LoadTable(targetTable);
                    if (keyColumn > tableData.Columns.Length)
                    {
                        fkIndexCache.Add(key, null);
                        return null;
                    }
                    values = new HashSet<object>();
                    int colIndex = keyColumn - 1;
                    for (int r = 0; r < tableData.Rows.Length; r++)
                    {
                        object cell = tableData.Rows[r][colIndex];
                        if (cell != null) values.Add(cell);
                    }
                    fkIndexCache.Add(key, values);
                    return values;
                }

                int tablesChecked = 0, rulesEvaluated = 0, rowsChecked = 0;
                foreach (string tableName in tableOrder)
                {
                    if (truncated) break;
                    var tableData = LoadTable(tableName);
                    tablesChecked++;
                    rowsChecked += tableData.Rows.Length;
                    var columnMap = new Dictionary<string, int>(tableData.Columns.Length, StringComparer.Ordinal);
                    var keyColumns = new List<int>();
                    for (int c = 0; c < tableData.Columns.Length; c++)
                    {
                        columnMap[tableData.Columns[c].Name] = c;
                        if ((tableData.Columns[c].RawType & 0x2000) != 0) keyColumns.Add(c);
                    }
                    string[] rowKeys = null;
                    string GetRowKey(int rowIndex)
                    {
                        rowKeys ??= new string[tableData.Rows.Length];
                        if (rowKeys[rowIndex] != null) return rowKeys[rowIndex];
                        if (keyColumns.Count == 0) return rowKeys[rowIndex] = $"Row={rowIndex}";
                        var builder = new StringBuilder();
                        for (int k = 0; k < keyColumns.Count; k++)
                        {
                            if (k != 0) builder.Append("; ");
                            int c = keyColumns[k];
                            object cell = tableData.Rows[rowIndex][c];
                            builder.Append(tableData.Columns[c].Name).Append('=');
                            builder.Append(cell == null ? "<null>" : Convert.ToString(cell, CultureInfo.InvariantCulture));
                        }
                        return rowKeys[rowIndex] = builder.ToString();
                    }

                    foreach (var rule in rulesByTable[tableName])
                    {
                        if (truncated) break;
                        if (!columnMap.TryGetValue(rule.Column, out int colIndex))
                        {
                            AddDiagnostic(new MsiValidationDiagnostic
                            {
                                Rule = "MissingColumn",
                                Severity = MsiValidationSeverity.Warning,
                                Table = tableName,
                                Column = rule.Column,
                                Message = $"_Validation declares rule for '{tableName}.{rule.Column}', which is not in the table schema."
                            });
                            continue;
                        }

                        var column = tableData.Columns[colIndex];
                        bool isInteger = column.StorageType is "Int16" or "Int32";
                        bool checkNotNull = false;
                        if (rule.Nullable == "N") checkNotNull = true;
                        else if (rule.Nullable != "Y" && rule.Nullable != "@")
                        {
                            if (!AddDiagnostic(new MsiValidationDiagnostic
                            {
                                Rule = "InvalidRule",
                                Severity = MsiValidationSeverity.Warning,
                                Table = tableName,
                                Column = rule.Column,
                                Value = rule.Nullable,
                                Expected = "Y;N;@",
                                Message = $"_Validation Nullable value '{rule.Nullable}' for '{tableName}.{rule.Column}' is invalid."
                            })) break;
                        }

                        bool checkRange = rule.MinValue.HasValue || rule.MaxValue.HasValue;
                        if (checkRange && !isInteger)
                        {
                            checkRange = false;
                            if (!AddDiagnostic(new MsiValidationDiagnostic
                            {
                                Rule = "InvalidRule",
                                Severity = MsiValidationSeverity.Warning,
                                Table = tableName,
                                Column = rule.Column,
                                Message = $"_Validation defines integer MinValue/MaxValue on non-integer column '{tableName}.{rule.Column}' ({column.StorageType})."
                            })) break;
                        }
                        else if (rule.MinValue.HasValue && rule.MaxValue.HasValue && rule.MinValue.Value > rule.MaxValue.Value)
                        {
                            checkRange = false;
                            if (!AddDiagnostic(new MsiValidationDiagnostic
                            {
                                Rule = "InvalidRule",
                                Severity = MsiValidationSeverity.Warning,
                                Table = tableName,
                                Column = rule.Column,
                                Message = $"_Validation MinValue ({rule.MinValue.Value}) exceeds MaxValue ({rule.MaxValue.Value}) for '{tableName}.{rule.Column}'."
                            })) break;
                        }

                        HashSet<string> allowedSet = null;
                        if (rule.Set != null)
                        {
                            allowedSet = new HashSet<string>(rule.Set.Split(';'), StringComparer.Ordinal);
                        }

                        List<HashSet<object>> fkTargetSets = null;
                        bool checkForeignKey = false;
                        if (rule.KeyTable != null || rule.KeyColumn.HasValue)
                        {
                            if (string.IsNullOrEmpty(rule.KeyTable) || !rule.KeyColumn.HasValue || rule.KeyColumn.Value < 1 || rule.KeyColumn.Value > 32)
                            {
                                if (!AddDiagnostic(new MsiValidationDiagnostic
                                {
                                    Rule = "InvalidRule",
                                    Severity = MsiValidationSeverity.Warning,
                                    Table = tableName,
                                    Column = rule.Column,
                                    Message = $"_Validation foreign-key metadata for '{tableName}.{rule.Column}' requires both KeyTable and KeyColumn (1..32)."
                                })) break;
                            }
                            else if (column.StorageType == "Binary")
                            {
                                if (!AddDiagnostic(new MsiValidationDiagnostic
                                {
                                    Rule = "InvalidRule",
                                    Severity = MsiValidationSeverity.Warning,
                                    Table = tableName,
                                    Column = rule.Column,
                                    Message = $"_Validation defines a foreign key on binary column '{tableName}.{rule.Column}'."
                                })) break;
                            }
                            else
                            {
                                string[] targetNames = rule.KeyTable.Split(';');
                                bool invalidTargetName = Array.Exists(targetNames, item => string.IsNullOrWhiteSpace(item));
                                if (invalidTargetName)
                                {
                                    if (!AddDiagnostic(new MsiValidationDiagnostic
                                    {
                                        Rule = "InvalidRule",
                                        Severity = MsiValidationSeverity.Warning,
                                        Table = tableName,
                                        Column = rule.Column,
                                        Value = rule.KeyTable,
                                        Message = $"_Validation KeyTable '{rule.KeyTable}' for '{tableName}.{rule.Column}' contains an empty table name."
                                    })) break;
                                }
                                else
                                {
                                    fkTargetSets = new List<HashSet<object>>(targetNames.Length);
                                    bool hadOutOfRangeColumn = false;
                                    int existingTargetCount = 0;
                                    foreach (string fkName in targetNames)
                                    {
                                        if (!catalogLookup.ContainsKey(fkName)) continue;
                                        existingTargetCount++;
                                        var set = GetForeignKeyValues(fkName, rule.KeyColumn.Value);
                                        if (set == null) hadOutOfRangeColumn = true;
                                        else fkTargetSets.Add(set);
                                    }
                                    if (existingTargetCount > 0 && fkTargetSets.Count == 0 && hadOutOfRangeColumn)
                                    {
                                        if (!AddDiagnostic(new MsiValidationDiagnostic
                                        {
                                            Rule = "InvalidRule",
                                            Severity = MsiValidationSeverity.Warning,
                                            Table = tableName,
                                            Column = rule.Column,
                                            Message = $"_Validation KeyColumn {rule.KeyColumn.Value} exceeds the column count of target table(s) '{rule.KeyTable}'."
                                        })) break;
                                    }
                                    else
                                    {
                                        checkForeignKey = true;
                                    }
                                }
                            }
                        }

                        rulesEvaluated++;
                        bool versionCompanionFk = checkForeignKey && string.Equals(rule.Category, "Version", StringComparison.Ordinal);

                        for (int r = 0; r < tableData.Rows.Length; r++)
                        {
                            if (truncated) break;
                            object value = tableData.Rows[r][colIndex];
                            if (value == null)
                            {
                                if (checkNotNull)
                                {
                                    AddDiagnostic(new MsiValidationDiagnostic
                                    {
                                        Rule = "NotNullable",
                                        Severity = MsiValidationSeverity.Error,
                                        Table = tableName,
                                        Column = rule.Column,
                                        RowIndex = r,
                                        RowKey = GetRowKey(r),
                                        Value = null,
                                        Expected = "Non-null",
                                        Message = $"Null value in non-nullable column '{tableName}.{rule.Column}' ({GetRowKey(r)})."
                                    });
                                }
                                continue;
                            }

                            if (checkRange && value is int intValue)
                            {
                                if (rule.MinValue.HasValue && intValue < rule.MinValue.Value)
                                {
                                    if (!AddDiagnostic(new MsiValidationDiagnostic
                                    {
                                        Rule = "MinValue",
                                        Severity = MsiValidationSeverity.Error,
                                        Table = tableName,
                                        Column = rule.Column,
                                        RowIndex = r,
                                        RowKey = GetRowKey(r),
                                        Value = intValue,
                                        Expected = $">= {rule.MinValue.Value}",
                                        Message = $"Value {intValue} in '{tableName}.{rule.Column}' ({GetRowKey(r)}) is less than MinValue {rule.MinValue.Value}."
                                    })) break;
                                }
                                if (rule.MaxValue.HasValue && intValue > rule.MaxValue.Value)
                                {
                                    if (!AddDiagnostic(new MsiValidationDiagnostic
                                    {
                                        Rule = "MaxValue",
                                        Severity = MsiValidationSeverity.Error,
                                        Table = tableName,
                                        Column = rule.Column,
                                        RowIndex = r,
                                        RowKey = GetRowKey(r),
                                        Value = intValue,
                                        Expected = $"<= {rule.MaxValue.Value}",
                                        Message = $"Value {intValue} in '{tableName}.{rule.Column}' ({GetRowKey(r)}) exceeds MaxValue {rule.MaxValue.Value}."
                                    })) break;
                                }
                            }

                            if (allowedSet != null)
                            {
                                string text = value is string s ? s :
                                    value is int n ? n.ToString(CultureInfo.InvariantCulture) : null;
                                if (text == null || !allowedSet.Contains(text))
                                {
                                    if (!AddDiagnostic(new MsiValidationDiagnostic
                                    {
                                        Rule = "AllowedSet",
                                        Severity = MsiValidationSeverity.Error,
                                        Table = tableName,
                                        Column = rule.Column,
                                        RowIndex = r,
                                        RowKey = GetRowKey(r),
                                        Value = value,
                                        Expected = rule.Set,
                                        Message = $"Value '{value}' in '{tableName}.{rule.Column}' ({GetRowKey(r)}) is not in allowed set '{rule.Set}'."
                                    })) break;
                                }
                            }

                            if (checkForeignKey)
                            {
                                bool matched = false;
                                for (int t = 0; t < fkTargetSets.Count; t++)
                                {
                                    if (fkTargetSets[t].Contains(value)) { matched = true; break; }
                                }
                                if (!matched && versionCompanionFk && value is string versionText && IsValidationVersionString(versionText))
                                    matched = true;
                                if (!matched)
                                {
                                    if (!AddDiagnostic(new MsiValidationDiagnostic
                                    {
                                        Rule = "ForeignKey",
                                        Severity = MsiValidationSeverity.Error,
                                        Table = tableName,
                                        Column = rule.Column,
                                        RowIndex = r,
                                        RowKey = GetRowKey(r),
                                        Value = value,
                                        Expected = $"{rule.KeyTable}[{rule.KeyColumn.Value}]",
                                        Message = $"Foreign key value '{value}' in '{tableName}.{rule.Column}' ({GetRowKey(r)}) was not found in {rule.KeyTable}[{rule.KeyColumn.Value}]."
                                    })) break;
                                }
                            }
                        }
                    }
                }

                pool.ValidateDataChain();
                result = new MsiDatabaseValidationResult
                {
                    Status = "Complete",
                    HasValidationTable = true,
                    IsValid = errorCount == 0 && !truncated,
                    TablesChecked = tablesChecked,
                    RulesEvaluated = rulesEvaluated,
                    RowsChecked = rowsChecked,
                    ErrorCount = errorCount,
                    WarningCount = warningCount,
                    Truncated = truncated,
                    BytesRead = member.BytesRead,
                    Diagnostics = diagnostics.ToArray()
                };
                }
            }
            catch (PartialReadException ex) { result = ValidationFailure(ex.Reason, ex.Message, member?.BytesRead ?? 0); }
            catch (DecoderFallbackException) { result = ValidationFailure("Malformed", "An MSI table contains an invalid encoded string.", member?.BytesRead ?? 0); }
            catch (IOException ex) { result = ValidationFailure("ReadError", ex.Message, member?.BytesRead ?? 0); }
            finally
            {
                if (saved.HasValue)
                {
                    try { stream.Position = saved.Value; }
                    catch (IOException ex)
                    {
                        if (result?.Status != "Incomplete")
                            result = ValidationFailure("ReadError", $"Could not restore the MSI stream position: {ex.Message}", member?.BytesRead ?? 0);
                    }
                }
            }
            return result;
        }

        private readonly record struct ValidationColumnMap(
            int Table, int Column, int Nullable, int MinValue, int MaxValue,
            int KeyTable, int KeyColumn, int Category, int Set);

        private static ValidationColumnMap BindValidationColumns(MsiCatalogTable schema)
        {
            int Find(string name, bool required, params string[] allowedTypes)
            {
                for (int i = 0; i < schema.Columns.Length; i++)
                {
                    if (!string.Equals(schema.Columns[i].Name, name, StringComparison.Ordinal)) continue;
                    if (!Array.Exists(allowedTypes, type => type == schema.Columns[i].StorageType))
                        throw Malformed($"The MSI _Validation column '{name}' has an unsupported storage type '{schema.Columns[i].StorageType}'.");
                    return i;
                }
                if (required) throw Malformed($"The MSI _Validation table is missing required column '{name}'.");
                return -1;
            }

            return new ValidationColumnMap(
                Find("Table", required: true, "String"),
                Find("Column", required: true, "String"),
                Find("Nullable", required: true, "String"),
                Find("MinValue", required: false, "Int16", "Int32"),
                Find("MaxValue", required: false, "Int16", "Int32"),
                Find("KeyTable", required: false, "String"),
                Find("KeyColumn", required: false, "Int16", "Int32"),
                Find("Category", required: false, "String"),
                Find("Set", required: false, "String"));
        }

        private static bool IsValidationVersionString(string text)
        {
            if (string.IsNullOrEmpty(text) || text.Length > 32) return false;
            string[] parts = text.Split('.');
            if (parts.Length < 2 || parts.Length > 4) return false;
            for (int i = 0; i < parts.Length; i++)
            {
                string part = parts[i];
                if (part.Length == 0 || part.Length > 10) return false;
                for (int j = 0; j < part.Length; j++)
                    if (part[j] < '0' || part[j] > '9') return false;
                if (i < 3)
                {
                    if (!ushort.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out _)) return false;
                }
                else
                {
                    if (!uint.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out _)) return false;
                }
            }
            return true;
        }

        private static MsiDatabaseValidationResult ValidationFailure(string reason, string message, long bytes) =>
            new MsiDatabaseValidationResult
            {
                Status = "Incomplete",
                Reason = reason,
                Diagnostic = message,
                BytesRead = bytes,
                Diagnostics = Array.Empty<MsiValidationDiagnostic>()
            };
    }
}
