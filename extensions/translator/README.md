# Translator

Translate individual messages or the current chat through a configured LLM connection. Enable Translator under Settings → Extensions and choose the language and connection. Automatic reply and outgoing translation can be configured independently. The chat menu includes translation and cancellation actions.

Incoming translations are display data; the original message stays in the story's language. Outgoing translation sends the translated text while preserving the original for display. Translations use SillyTavern's message display metadata and retain per-swipe provenance. Original text can be restored without regenerating a reply.

Requests can incur provider costs and network latency. This extension uses KOTavern connections rather than requiring a separate translation service.
