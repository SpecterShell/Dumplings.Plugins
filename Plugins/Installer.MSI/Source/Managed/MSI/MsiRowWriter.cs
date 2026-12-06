// SPDX-License-Identifier: Apache-2.0
// Single-row commands share the batch planner's validation, pool accounting and
// atomic publication. They do not maintain a separate table serialization path.
using System.Collections;

namespace Dumplings.WindowsInstaller.Partial
{
    public static partial class MsiSafeWriter
    {
        /// <summary>Insert one scalar row into an existing table stream in a new MSI copy.</summary>
        public static MsiWriteResult InsertRow(string path, string destinationPath, string table, IDictionary values) =>
            ApplyChanges(path, destinationPath, new[] {
                new MsiTableChange { Table = table, Operation = "Insert", Values = values }
            });

        /// <summary>Delete exactly one scalar row selected by its complete typed primary key.</summary>
        public static MsiWriteResult DeleteRow(string path, string destinationPath, string table, IDictionary key) =>
            ApplyChanges(path, destinationPath, new[] {
                new MsiTableChange { Table = table, Operation = "Delete", Key = key }
            });
    }
}
