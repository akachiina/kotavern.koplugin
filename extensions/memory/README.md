# Memory

A rolling conversation summary inspired by SillyTavern's Summarize extension. Enable Memory itself in Settings → Extensions, then turn automatic summarization on in its own settings. Open Memory from a conversation in List or Book mode. **Read summary** opens the complete text without a keyboard. **Edit summary** changes it by hand; generating or updating uses the selected connection. Pausing, restoring or clearing applies only to this chat.

The extension uses the current connection for a bounded auxiliary request. The interval, word threshold, response size and injection position are configurable. Summary checkpoints are stored with the conversation and mirrored in SillyTavern's `extra.memory` format. Branching and edits recover the latest valid checkpoint instead of carrying future facts into an earlier history.

This is not vector search or an independent narrative database. Imported summaries without local provenance cannot be verified against changes made outside KOTavern before import.
