# Task installer commands

This compatibility plugin makes installer commands available to package task workers. It has no command module of its own. Its [initializer](Initialize.ps1) imports selected functions from the declared owners and retains their original help, parameter sets, and pipeline behavior. Parser implementations and licenses stay with their owners. The initializer is not a discovery mechanism for other optional backends.

Use the [installer analysis guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/SKILL.md) to select the owning parser and understand its limits. Static output does not replace mandatory isolated VM validation for installer routes. Never run an unknown installer or extracted payload on the host.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
