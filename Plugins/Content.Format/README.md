# Content.Format

`Format-Text` combines piped strings into one plain-text value. It normalizes line endings to LF, removes controls rejected by WinGet, and cleans up whitespace and list markers. It also decodes HTML entities and applies Dumplings' CJK spacing and punctuation rules.

Call it after selecting release notes or a description. For HTML or Markdown, use [Content.Html](../Content.Html/README.md) first. The [release-note workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/release/html-markdown.md) covers source selection and cleanup.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
