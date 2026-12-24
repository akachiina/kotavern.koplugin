# Text completion

Adds an OpenAI-compatible `/completions` provider for servers serving raw
text completion (such as llama.cpp or KoboldCpp). Choose **Text completion** when editing the connection, and use the endpoint's API base URL,
not the chat-completions URL. The suggested address is on this device; a remote
server also works. Supply a key only if your endpoint requires one.

ChatML, Llama 3, Mistral, Alpaca and User/Assistant are built in. The
default remains ChatML. To change the format, open the extension's
**Text completion templates** settings. You can also use the conversation's
Extensions menu to assign a format to its active preset or connection.
Preset overrides take precedence over connection overrides, then the saved
default. Select Inherit to remove an override.

## SillyTavern templates

Export an Instruct or Context preset as JSON in SillyTavern and select
**Import SillyTavern template**. Imports retain the template's name, and
reimporting the same name asks before replacing it. Then choose it as the
default or an override. Imported settings are stored separately from the
extension and survive restarts.

The supported Instruct subset consists of input/output/system sequences
and suffixes, first/last role sequences, story prefix/suffix on the first
system message, wrap, system-as-user, simple name behavior, stop sequences
and the `{{char}}`, `{{user}}` and `{{name}}` sequence macros (where
the message history identifies these names). Group-name detection depends
on named history. Imported Context settings complement imported Instruct
templates with chat-start separators and optional separator/user-name stops.

This is a format adapter, not SillyTavern's prompt engine. KOTavern still
constructs the system context, prompt blocks, lorebook, examples, budget,
etc. Handlebars story strings, activation regex, alignment inserts,
arbitrary macros/STScript, context repositioning, and other unsupported
formatting fields are not executed. Built-in formats do not consume
imported Context settings. Use KOTavern's native preset controls to
configure prompt content. Text completion does not support tool calls or
image input; only text content is sent.

Continue resumes the unfinished assistant turn without starting a
second assistant header. The same model output whitespace is returned
by both streaming and non-streaming parsers.
