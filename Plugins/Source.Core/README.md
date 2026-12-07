# Source.Core

`Source.Core` provides the task source-provider contract (`Register-DumplingsSourceProvider`, `Resolve-DumplingsTaskSource`, and `Invoke-DumplingsTaskSource`) and Cordis lifecycle hooks (`task-loop:planned`, `task:before`, `task:after`, `task:completed`, `runner:stopping`) that resolve `Config.yaml` `Source:` blocks and bind `SourceBinding` into each task's execution context without coupling `Dumplings.Core` to package-source semantics.

## License

[Apache-2.0](LICENSE).
