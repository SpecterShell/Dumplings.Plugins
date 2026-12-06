# Content.Html

This owner loads PowerHTML 0.2.0. `ConvertTo-HtmlDecodedText` only decodes entities. When markup structure matters, use PowerHTML's `ConvertFrom-Html` for HTML or `Convert-MarkdownToHtml` for Markdown. The Markdown converter returns an HtmlAgilityPack document node (bypassing raw HTML text) and defaults to the Markdig `advanced` extension set.

`Get-TextContent` takes selected HtmlAgilityPack nodes and returns one string with paragraphs, lists, and Markdown pipe tables. `-TableSpanMode Repeat` repeats merged cell values by default. Use `Empty` for blank continuation cells or `AdvancedTableXT` for viewer-specific merge markers. Headerless tables get a blank header unless `-HeaderlessTableMode FirstRow` is selected.

```powershell
$Document = ConvertFrom-Html -Content $ReleasePageHtml
$ReleaseNotes = $Document.SelectSingleNode('//section[@id="release-notes"]') | Get-TextContent
```

See the [HTML and Markdown workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/release/html-markdown.md) for note selection and final formatting.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
