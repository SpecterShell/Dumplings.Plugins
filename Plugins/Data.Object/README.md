# Data.Object

## XML and INI

`ConvertFrom-Xml` joins piped text and returns an `XmlDocument`. For untrusted XML, give `Read-BoundedXmlDocument` the original decoded text and a `-MaximumCharacters` limit. It prohibits DTDs and external resolution. Bound the original byte read separately with [Content.Text](../Content.Text/README.md).

`ConvertFrom-Ini` accepts text or a literal file path. It returns ordered, case-insensitive section and key dictionaries and merges repeated sections. Duplicate keys retain all values by default. Use `-DuplicateKeyAction First`, `Last`, or `Error` when the source defines another rule. Comments are kept unless `-IgnoreComments` is set. Path input uses Content.Text's bounded file reader with a 16 MiB default limit.

```powershell
$Metadata = ConvertFrom-Ini -Path $IniPath -MaximumBytes 4MB -DuplicateKeyAction Last -IgnoreComments
```

`Get-DictionaryValue -Dictionary $Metadata -Name 'Release', 'Product'` uses the dictionary's own key comparer and stops at the first present key, even if its value is null, false, or empty.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE) and the [PsIni attribution](THIRD-PARTY-NOTICES.md).
