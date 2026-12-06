# Inno Zstandard Solid Fixture

`ZstdSolid.iss` builds an x64 installer with two text files in one Zstandard chunk. `nested/selected.txt` follows `prefix.txt` so selective extraction must advance within the solid stream. Keep the two inputs as ASCII with CRLF. The script fixes their stored timestamps in UTC.

Use the x64 compiler from the [official 7.2.0-preview-1 release](https://github.com/jrsoftware/issrc/releases/tag/is-7_2_0_0). The installer asset `innosetup-7.2.0-preview-1-x64.exe` has SHA-256 `41B5B3D89C5E03A35EDCF5A576E5E7813AC63A584BF6CE4C34B0263972B6BDAA`. The contained `ISCC.exe` has SHA-256 `F458E394F85AF5642024221FF67D3EC6DB2DAFAE85A6E8211A33B83B1E5672E9`. Both had valid Pyrsys B.V. Authenticode signatures. See the [vendor's verification instructions](https://jrsoftware.org/inno-setup/downloads/verify).

Run only the compiler, using an already installed, verified copy or the verified files in an approved isolated Windows guest. Keep its DLLs and their companion signatures together. In a scratch directory with the three project files under `project`, run:

```powershell
$Compiler = 'C:\path\to\verified\compiler\ISCC.exe'
$Project = (Resolve-Path .\project\ZstdSolid.iss).Path
$Output = Join-Path $PWD 'output'
& $Compiler "/O$Output" $Project
if ($LASTEXITCODE -ne 0) { throw "ISCC failed with exit code $LASTEXITCODE" }
Get-FileHash -LiteralPath (Join-Path $Output 'inno-zstd-solid.exe') -Algorithm SHA256
```

Do not run either installer. Cache the verified compiler output under `Builders/Inno/7.2.0-preview-1/ZstdSolid/inno-zstd-solid.exe` in the sibling `Dumplings-TestFixtures` directory. `Fixture.psd1` holds the immutable test pin and the expected extracted hashes. Do not replace a pinned fixture with another build without reviewing and updating its pin.

Two builds in a disposable Windows Sandbox with networking disabled produced the same 2,888,196 bytes. The installer SHA-256 is `5B38B256DADFA5E451E9044FAAFE30A5FF263D3437B91124A74475832F62D61E`. The offline regression checks the recorded Zstandard method and frame bytes, each extracted file's hash, and rejection of damaged frame magic without writing an output file. The test skips if the pinned fixture is absent; it does not run the compiler.
