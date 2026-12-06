# Sparkle appcast source

`sparkle-appcast` reads a public RSS 2.0 or Atom appcast. Select `Source.Sparkle` in the preset to register the reader at runner startup. It exports no commands.

```yaml
Source:
  Provider: sparkle-appcast
  Options:
    Uri: https://download.mp3tag.de/versions.xml
```

`Uri` must be an absolute HTTP(S) feed URL without credentials or a fragment. `Invoke-DumplingsTaskSource` returns a record with an `Items` array in feed order, including note-only items and direct enclosures. It matches Sparkle and Mp3tag extension namespaces by URI and keeps `Version` and `ShortVersionString` separate. Relative enclosure and release-note URLs remain as published.

The task selects the channel, architecture, and full Windows installer. The reader does not follow links or expand nested delta collections. The default HTTP client buffers at most 1 MiB, and the XML reader prohibits DTDs and limits the document to 1,048,576 characters.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
