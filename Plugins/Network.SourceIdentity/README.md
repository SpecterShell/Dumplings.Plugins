# Network.SourceIdentity

`Get-InstallerSourceIdentity` classifies an installer URL without making a network request. It returns a string shaped by the recognized source: a forge repository or namespace, a storage bucket, or a blob account and container. Unrecognized hosts fall back to the lowercase hostname. Unparseable or hostless inputs return null.

The value groups URLs by likely source (ignoring individual artifacts). It ignores queries and fragments and does not resolve redirects, verify publisher ownership, or prove that two files match.

```powershell
Get-InstallerSourceIdentity -Uri 'https://github.com/microsoft/PowerToys/releases/download/v0.95.0/PowerToysUserSetup-0.95.0-x64.exe'
# github.com/microsoft/PowerToys
```

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
