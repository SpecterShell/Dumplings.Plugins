// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Generic;
using System.IO;
using static Dumplings.WindowsInstaller.Partial.MsiQueryReader;

namespace Dumplings.WindowsInstaller.Partial
{
    /// <summary>
    /// An immutable query over one base MSI table. Build it in filter, sort, projection,
    /// Skip, Take order. Invalid transitions throw instead of reordering a pipeline.
    /// </summary>
    public sealed class MsiFluentQuery
    {
        private enum Clause { Filter, Order, Projection, Skip, Take }
        private readonly string table;
        private readonly Clause clause;
        private readonly NamedFilter[] filters;
        private readonly NamedSortKey[] sortKeys;
        private readonly string[] projection;
        private readonly int skip, take;

        private MsiFluentQuery(string table, Clause clause, NamedFilter[] filters, NamedSortKey[] sortKeys,
            string[] projection, int skip, int take)
        {
            this.table = table;
            this.clause = clause;
            this.filters = filters;
            this.sortKeys = sortKeys;
            this.projection = projection;
            this.skip = skip;
            this.take = take;
        }

        /// <summary>Start a plan using the exact case-sensitive table name.</summary>
        public static MsiFluentQuery From(string table)
        {
            RequireName(table, nameof(table));
            return new MsiFluentQuery(table, Clause.Filter, Array.Empty<NamedFilter>(), Array.Empty<NamedSortKey>(), null, 0, MaxRows);
        }

        /// <summary>Append an ordinal string or numeric comparison. Use the no-value overload for NULL checks.</summary>
        public MsiFluentQuery Where(string column, string op, object value)
        {
            RequireClause(clause == Clause.Filter, nameof(Where));
            RequireName(column, nameof(column));
            var criterion = ParseOperator(op);
            if (IsNullCheck(criterion)) throw new ArgumentException($"The {op} filter takes no Value.", nameof(value));
            if (value == null) throw new ArgumentException("A scalar comparison requires a Value. Use IsNull to match NULL.", nameof(value));
            // Store only an immutable scalar. Bind its type to the actual column at Read.
            object scalar = value is string ? value : MsiScalar.Integer(value);
            return AddFilter(column, criterion, scalar);
        }

        /// <summary>Append an IsNull or IsNotNull check without a comparison operand.</summary>
        public MsiFluentQuery Where(string column, string op)
        {
            RequireClause(clause == Clause.Filter, nameof(Where));
            RequireName(column, nameof(column));
            var criterion = ParseOperator(op);
            if (!IsNullCheck(criterion)) throw new ArgumentException($"The {op} filter requires a Value.", nameof(op));
            return AddFilter(column, criterion, null);
        }

        /// <summary>Set the first sort key. Nulls sort first ascending, and ties retain source order.</summary>
        public MsiFluentQuery OrderBy(string column, bool descending = false)
        {
            RequireClause(clause == Clause.Filter, nameof(OrderBy));
            return AddSortKey(column, descending);
        }

        /// <summary>Append a sort key after OrderBy or ThenBy.</summary>
        public MsiFluentQuery ThenBy(string column, bool descending = false)
        {
            RequireClause(clause == Clause.Order, nameof(ThenBy));
            return AddSortKey(column, descending);
        }

        /// <summary>Project columns once, in the supplied order, keeping their source ordinals.</summary>
        public MsiFluentQuery Select(params string[] columns)
        {
            RequireClause(clause < Clause.Projection, nameof(Select));
            ArgumentNullException.ThrowIfNull(columns);
            if (columns.Length == 0) throw new ArgumentException("Projection must contain at least one column and no duplicates.", nameof(columns));
            var names = new HashSet<string>(StringComparer.Ordinal);
            var snapshot = (string[])columns.Clone();
            foreach (string column in snapshot)
            {
                RequireName(column, nameof(columns));
                if (!names.Add(column)) throw new ArgumentException("Projection must contain at least one column and no duplicates.", nameof(columns));
            }
            return With(Clause.Projection, projection: snapshot);
        }

        /// <summary>Skip the first count matching rows in result order. May be specified once.</summary>
        public MsiFluentQuery Skip(int count)
        {
            RequireClause(clause < Clause.Skip, nameof(Skip));
            if (count < 0) throw new ArgumentOutOfRangeException(nameof(count));
            return With(Clause.Skip, skip: count);
        }

        /// <summary>Return at most count rows, from zero to 65,536. May be specified once.</summary>
        public MsiFluentQuery Take(int count)
        {
            RequireClause(clause < Clause.Take, nameof(Take));
            if (count < 0 || count > MaxRows) throw new ArgumentOutOfRangeException(nameof(count));
            return With(Clause.Take, take: count);
        }

        /// <summary>
        /// Execute against a borrowed, seekable MSI member. Offset is absolute in the supplied
        /// stream and a null length means the remaining bytes. The read budget covers CFB and
        /// table data. The whole selected table is decoded within existing limits before filtering.
        /// The stream is left open at its original position when the source permits restoration.
        /// An incomplete result has a diagnostic and no rows, just as in the legacy query API.
        /// </summary>
        public MsiTableDataInfo Read(Stream stream, long offset = 0, long? length = null, int maximumReadBytes = 8 * 1024 * 1024) =>
            ReadPlan(stream, offset, length, maximumReadBytes, table, projection, filters, sortKeys, skip, take);

        private MsiFluentQuery AddFilter(string column, FilterOperator op, object value) =>
            With(Clause.Filter, filters: Append(filters, new NamedFilter(column, op, value)));

        private MsiFluentQuery AddSortKey(string column, bool descending)
        {
            RequireName(column, nameof(column));
            return With(Clause.Order, sortKeys: Append(sortKeys, new NamedSortKey(column, descending)));
        }

        private MsiFluentQuery With(Clause next, NamedFilter[] filters = null, NamedSortKey[] sortKeys = null,
            string[] projection = null, int? skip = null, int? take = null) =>
            new MsiFluentQuery(table, next, filters ?? this.filters, sortKeys ?? this.sortKeys,
                projection ?? this.projection, skip ?? this.skip, take ?? this.take);

        private static T[] Append<T>(T[] source, T item)
        {
            if (source.Length == MaxCriteria) throw new ArgumentException("At most 64 filters and 64 sort keys are supported.");
            var next = new T[source.Length + 1];
            Array.Copy(source, next, source.Length);
            next[source.Length] = item;
            return next;
        }

        private static void RequireName(string value, string parameter)
        {
            if (string.IsNullOrWhiteSpace(value)) throw new ArgumentException("An MSI table or column name must be nonempty.", parameter);
        }

        private static void RequireClause(bool valid, string operation)
        {
            if (!valid) throw new InvalidOperationException(
                $"{operation} is not valid at this stage. Build the plan as Where, OrderBy/ThenBy, Select, Skip, Take.");
        }
    }
}
