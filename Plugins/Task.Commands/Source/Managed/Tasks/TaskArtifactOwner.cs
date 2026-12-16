// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.IO;

namespace Dumplings.Tasks
{
    // One owner per task; only resolution at registration requires the caller's runspace.
    public sealed class TaskArtifactOwner : IDisposable
    {
        private static readonly StringComparer PathComparer =
            OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
        private readonly Func<object, string> resolvePath;
        private readonly InstallerCache installerFiles;
        private readonly HashSet<string> pending = new HashSet<string>(PathComparer);
        private readonly HashSet<string> unadoptedBorrowed = new HashSet<string>(PathComparer);
        private bool disposed;

        public IDictionary InstallerFiles => installerFiles;
        public HashSet<string> OwnedTrackingFiles { get; } = new HashSet<string>(PathComparer);
        public HashSet<string> BorrowedTrackingFiles { get; } = new HashSet<string>(PathComparer);
        public bool IsDisposed => disposed;

        public TaskArtifactOwner(Func<object, string> resolvePath)
        {
            this.resolvePath = resolvePath ?? throw new ArgumentNullException(nameof(resolvePath));
            installerFiles = new InstallerCache(this);
        }

        private void EnsureOpen() => ObjectDisposedException.ThrowIf(disposed, this);

        private string Normalize(object path) => resolvePath(path);

        private bool IsBorrowed(string path) => BorrowedTrackingFiles.Contains(path) || unadoptedBorrowed.Contains(path);

        // A manual registration is a transfer, except for a path already known to be borrowed.
        public string RegisterOwnedFile(string path) => RegisterManualPath(path);

        private string RegisterManualPath(object value)
        {
            EnsureOpen();
            string path = Normalize(value);
            if (!IsBorrowed(path))
            {
                pending.Remove(path);
                OwnedTrackingFiles.Add(path);
            }
            return path;
        }

        // Replace the pending ownership, retaining reused paths and already adopted files.
        public void Track(IDictionary files, IEnumerable<string> owned)
        {
            EnsureOpen();
            var retained = new HashSet<string>(PathComparer);
            foreach (object path in files.Values)
                retained.Add(Normalize(path));
            var claimed = new HashSet<string>(PathComparer);
            foreach (string path in owned)
                claimed.Add(Normalize(path));
            ReleaseSuperseded(retained);
            foreach (string path in retained)
                if (!claimed.Contains(path) && !OwnedTrackingFiles.Contains(path) && !BorrowedTrackingFiles.Contains(path))
                    unadoptedBorrowed.Add(path);
            foreach (string path in claimed)
                if (retained.Contains(path) && !IsBorrowed(path) && OwnedTrackingFiles.Add(path))
                    pending.Add(path);
        }

        // Adoption changes the URL cache, but earlier owned files remain disposable.
        public void Adopt(IDictionary files)
        {
            EnsureOpen();
            foreach (DictionaryEntry entry in files)
            {
                string path = Normalize(entry.Value);
                if (!OwnedTrackingFiles.Contains(path))
                {
                    unadoptedBorrowed.Remove(path);
                    BorrowedTrackingFiles.Add(path);
                }
                installerFiles.SetTracked(entry.Key, path);
            }
            pending.Clear();
        }

        public void Supersede()
        {
            EnsureOpen();
            ReleaseSuperseded(new HashSet<string>(PathComparer));
        }

        private void ReleaseSuperseded(HashSet<string> retained)
        {
            foreach (string path in new List<string>(pending))
            {
                if (retained.Contains(path))
                    continue;
                pending.Remove(path);
                if (IsBorrowed(path) || TryDelete(path) == null)
                    OwnedTrackingFiles.Remove(path);
            }
        }

        // Failed registration must not delete another decision's or the caller's files.
        public void Rollback(IEnumerable<string> owned)
        {
            EnsureOpen();
            foreach (string candidate in owned)
            {
                string path = Normalize(candidate);
                if (!IsBorrowed(path) && !OwnedTrackingFiles.Contains(path) && TryDelete(path) != null)
                    OwnedTrackingFiles.Add(path);
            }
        }

        public void Dispose()
        {
            if (disposed)
                return;
            disposed = true;
            var errors = new List<Exception>();
            foreach (string path in OwnedTrackingFiles)
            {
                if (IsBorrowed(path))
                    continue;
                // Direct changes to the tracking set must not resolve relative to process cwd.
                if (!Path.IsPathFullyQualified(path))
                    continue;
                Exception error = TryDelete(path);
                if (error != null)
                    errors.Add(error);
            }
            InstallerFiles.Clear();
            pending.Clear();
            unadoptedBorrowed.Clear();
            OwnedTrackingFiles.Clear();
            BorrowedTrackingFiles.Clear();
            if (errors.Count != 0)
                throw new AggregateException("Could not remove all owned task artifacts.", errors);
        }

        private static Exception TryDelete(string path)
        {
            try
            {
                if (!Path.IsPathFullyQualified(path))
                    throw new ArgumentException("Artifact paths must be fully qualified.", nameof(path));
                var attributes = File.GetAttributes(path);
                if ((attributes & FileAttributes.Directory) != 0)
                    throw new IOException($"An owned artifact path is a directory: {path}");
                if ((attributes & (FileAttributes.ReadOnly | FileAttributes.ReparsePoint)) == FileAttributes.ReadOnly)
                    File.SetAttributes(path, attributes & ~FileAttributes.ReadOnly);
                File.Delete(path);
            }
            catch (FileNotFoundException) { }
            catch (DirectoryNotFoundException) { }
            catch (IOException error) { return error; }
            catch (UnauthorizedAccessException error) { return error; }
            return null;
        }

        private sealed class InstallerCache : IDictionary
        {
            private readonly TaskArtifactOwner owner;
            private readonly OrderedDictionary entries = new OrderedDictionary(StringComparer.Ordinal);
            internal InstallerCache(TaskArtifactOwner owner) { this.owner = owner; }

            private static object NormalizeKey(object key)
            {
                if (key is string text && !string.IsNullOrWhiteSpace(text))
                {
                    string encoded = text.Trim().Replace(" ", "%20");
                    if (Uri.TryCreate(encoded, UriKind.Absolute, out Uri parsed) &&
                        (string.Equals(parsed.Scheme, "https", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(parsed.Scheme, "http", StringComparison.OrdinalIgnoreCase)) &&
                        !string.IsNullOrEmpty(parsed.Host) &&
                        string.IsNullOrEmpty(parsed.UserInfo))
                    {
                        string scheme = parsed.Scheme.ToLowerInvariant();
                        string host = parsed.IdnHost.ToLowerInvariant();
                        if (host.Contains(':') && !host.StartsWith('['))
                            host = "[" + host + "]";
                        string port = parsed.IsDefaultPort ? string.Empty : ":" + parsed.Port.ToString(System.Globalization.CultureInfo.InvariantCulture);
                        string pathAndQuery = parsed.GetComponents(UriComponents.PathAndQuery, UriFormat.UriEscaped);
                        if (string.IsNullOrEmpty(pathAndQuery))
                            pathAndQuery = "/";
                        return scheme + "://" + host + port + pathAndQuery;
                    }
                }
                return key;
            }

            internal void SetTracked(object key, string path) => entries[NormalizeKey(key)] = path;
            public object this[object key] { get => entries[NormalizeKey(key)]; set => entries[NormalizeKey(key)] = owner.RegisterManualPath(value); }
            public ICollection Keys => entries.Keys;
            public ICollection Values => entries.Values;
            public int Count => entries.Count;
            public bool IsReadOnly => false;
            public bool IsFixedSize => false;
            public bool IsSynchronized => false;
            public object SyncRoot => this;
            public void Add(object key, object value)
            {
                object norm = NormalizeKey(key);
                if (entries.Contains(norm))
                    throw new ArgumentException("An installer URL is already registered.", nameof(key));
                entries.Add(norm, owner.RegisterManualPath(value));
            }
            public void Clear() => entries.Clear();
            public bool Contains(object key) => entries.Contains(NormalizeKey(key));
            public void Remove(object key) => entries.Remove(NormalizeKey(key));
            public void CopyTo(Array array, int index) => entries.CopyTo(array, index);
            public IDictionaryEnumerator GetEnumerator() => entries.GetEnumerator();
            IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
        }
    }
}
