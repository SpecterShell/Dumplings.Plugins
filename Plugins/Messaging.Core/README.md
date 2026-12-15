# Messaging core

`Messaging.Core` owns text and HTML formatting, task status reports, and the shared message queue. Select [Telegram](../Messaging.Telegram/README.md) or [Matrix](../Messaging.Matrix/README.md) as well when using that transport. A queue command can load without its transport, but the worker needs the transport's files.

`Send-QueuedTelegramMessage` and `Send-QueuedMatrixMessage` return a queue ticket; they do not confirm delivery. At a given target, `-QueueKey` supersedes older pending work with the same key, while `-SessionKey` reuses the queue's message session for edits. `Wait-MessageQueueRequest` returns the final ticket and throws on timeout, failure, or cancellation. Check its state before treating a superseded request as delivered.

The run owns the queue and its target workers. Before forced worker stop, the hook stops accepting requests. At shutdown, it drains or cancels remaining work and disposes the workers. The shutdown hook also exports the status report when task states are available. A standalone caller without runner hooks should close its queue with `Stop-MessageQueue`.

Set the queue timings on the preset row's `config`: `IntervalSeconds` (1), `MaximumRetryDelaySeconds` (60), `MaximumTotalRetryDelaySeconds` (120), and `DrainTimeoutSeconds` (300). These are the [package defaults](Defaults.psd1), captured when a queue is created.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
