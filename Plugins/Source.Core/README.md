# Source.Core

`Source.Core` provides the task source-provider contract (`Register-DumplingsSourceProvider`, `Resolve-DumplingsTaskSource`, and `Invoke-DumplingsTaskSource`), shared task source helpers (`Select-DumplingsAsset` and `Test-HasMeaningfulReleaseBody`), and Cordis lifecycle hooks (`task-loop:planned`, `task:before`, `task:after`, `task:completed`, `runner:stopping`) that resolve `Config.yaml` `Source:` blocks and bind `SourceBinding` into each task's execution context without coupling `Dumplings.Core` to package-source semantics.

## Helpers

- `Select-DumplingsAsset`: selects the first matching release asset by `-NamePattern`, `-ExcludePattern`, and/or `-Predicate`, throwing a diagnostic error listing available asset names when none matches.
- `Test-HasMeaningfulReleaseBody`: returns `$true` when a release body contains substantive notes or a bare `Full Changelog: https://...` link. Boilerplate headings, horizontal rules, `Full Changelog` headings, and bare version-comparison strings are ignored.

## License

[Apache-2.0](LICENSE).
