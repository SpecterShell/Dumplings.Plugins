# Telegram messaging

`Send-TelegramMessage` sends plaintext, sanitized HTML, or Telegram MarkdownV2. Supply `-ChatID` and `-Token` from a trusted caller or set `TG_CHAT_ID` and `TG_BOT_TOKEN` in the environment. For background delivery, use `Send-QueuedTelegramMessage` from [Messaging.Core](../Messaging.Core/README.md).

The command returns a mutable list of sent chunks and numeric message IDs. Pass it back as `-Session` to edit changed chunks and delete surplus ones. An empty desired message deletes the session's chunks. The default maximum is 4,096 UTF-16 code units per chunk. A rejected MarkdownV2 payload can fall back to plaintext, but the transport does not retry an ambiguous `sendMessage` failure that could have already delivered the message.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
