// SPDX-License-Identifier: GPL-3.0-or-later
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Management.Automation;

namespace Dumplings.InstallerParsers.NSIS
{
    public static class NsisBranchCopy
    {
        public static object CopyBranchValue(PSObject value) => CopyValue(value);

        public static PSObject CopyExecutionState(PSObject state) => CopyRecord(state, true);

        private static PSObject CopyRecord(PSObject record, bool isState)
        {
            var copy = new PSObject();
            foreach (var property in record.Properties)
            {
                if (isState && property is PSScriptProperty scriptProperty)
                {
                    copy.Properties.Add(new PSScriptProperty(scriptProperty.Name, scriptProperty.GetterScript, scriptProperty.SetterScript));
                    continue;
                }
                var value = property.Value;
                copy.Properties.Add(new PSNoteProperty(property.Name,
                    isState && IsSharedStateProperty(property.Name) ? value : CopyValue(value)));
            }
            return copy;
        }

        private static bool IsSharedStateProperty(string name) =>
            name is "Path" or "Entries" or "CommandTable" or "_CustomEntries" or "StringsBlock" or "LanguageTables" or "VersionInfo" or "AnsiEncoding";

        private static object CopyValue(object value)
        {
            if (value is PSObject wrapper)
            {
                var underlying = wrapper.BaseObject;
                if (underlying is PSCustomObject) return CopyRecord(wrapper, false);
                var copy = CopyValue(underlying);
                return ReferenceEquals(underlying, copy) ? value : copy;
            }

            switch (value)
            {
                case byte[]:
                    // Decoded blocks and virtual-file contents are read-only. Open handles use mutable lists.
                    return value;
                case Hashtable table:
                    var tableCopy = (Hashtable)table.Clone();
                    foreach (DictionaryEntry entry in table)
                    {
                        var item = CopyValue(entry.Value);
                        if (!ReferenceEquals(entry.Value, item)) tableCopy[entry.Key] = item;
                    }
                    return tableCopy;
                case OrderedDictionary ordered:
                    // NSIS metadata and evidence use PowerShell [ordered] literals.
                    var orderedCopy = new OrderedDictionary(ordered.Count, StringComparer.OrdinalIgnoreCase);
                    foreach (DictionaryEntry entry in ordered) orderedCopy.Add(entry.Key, CopyValue(entry.Value));
                    return orderedCopy;
                case HashSet<string> strings:
                    return new HashSet<string>(strings, strings.Comparer);
                case HashSet<int> numbers:
                    return new HashSet<int>(numbers, numbers.Comparer);
                case List<string> strings:
                    return new List<string>(strings);
                case List<byte> buffer:
                    return new List<byte>(buffer);
                case List<object> list:
                    var listCopy = new List<object>(list.Count);
                    foreach (var item in list) listCopy.Add(CopyValue(item));
                    return listCopy;
                case object[] array:
                    var arrayCopy = (object[])array.Clone();
                    for (var i = 0; i < array.Length; i++) arrayCopy[i] = CopyValue(array[i]);
                    return arrayCopy;
                case Array array:
                    return array.Clone();
                case IList list:
                    var otherList = (IList)Activator.CreateInstance(list.GetType());
                    foreach (var item in list) otherList.Add(CopyValue(item));
                    return otherList;
                case IDictionary dictionary:
                    var dictionaryCopy = new Hashtable(dictionary.Count, StringComparer.OrdinalIgnoreCase);
                    foreach (DictionaryEntry entry in dictionary) dictionaryCopy[entry.Key] = CopyValue(entry.Value);
                    return dictionaryCopy;
                default:
                    return value;
            }
        }
    }
}
