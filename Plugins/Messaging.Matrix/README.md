# Matrix messaging

`Send-MatrixMessage` sends or reconciles plaintext, sanitized HTML, or Markdown chunks. It reads `-RoomID`, `-HomeServer`, and `-Token` from `MT_ROOM_ID`, `MT_HOME_SERVER`, and `MT_BOT_TOKEN` when omitted. The homeserver fallback is `https://matrix-client.matrix.org`. Keep tokens in the environment or provide them through a trusted caller.

With `-Session`, the command returns the mutable list of chunk text and event IDs. An empty desired message redacts the events in that session. Without a supplied session, one chunk returns a single event ID and multiple chunks return a string array. For background delivery, use `Send-QueuedMatrixMessage` from [Messaging.Core](../Messaging.Core/README.md).

The send and edit paths check the room's `m.room.encryption` state. Only Matrix's `M_NOT_FOUND` response is treated as absent encryption state. Other lookup errors stop the operation, and encrypted rooms are refused by default. The plugin does not implement Olm or Megolm. `-AllowUnencryptedInEncryptedRoom` is an explicit plaintext override and does not send encrypted messages. The same restriction applies when the queue invokes the transport.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
