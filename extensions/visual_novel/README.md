# Visual Novel (experimental)

An opt-in conversation mode for e-ink. Enable Visual Novel under Settings →
Extensions, then select Visual Novel in the chat mode picker. It uses the
same chat and connection, not a new save format or an extra LLM request.
Tap the dialogue or swipe to read, and use History, Choices or Write.
Choices are optional: they are ordinary user messages only after selection.

## Images

For a character named Aurora, copy a SillyTavern PNG sprite pack into
`sprites/Aurora/` inside this extension's folder (e.g. `neutral.png`,
`joy.png`, `surprise.png`). Copy backgrounds into `backgrounds/`.
Use Menu → Sprite folder to choose another character pack; Extra expression
ids and Background ids accept comma-separated names without extensions.
PNG files are limited to 8 MiB compressed, 2048 pixels per side and three
megapixels. Use smaller images on a Kindle. Reload images after copying.

Reference: [SillyTavern expressions](https://docs.sillytavern.app/extensions/expression-images/)
stores sprites separately by character display name; extract flat ZIP packs
yourself. This extension accepts explicit variant filenames (e.g. joy-1),
not automatic randomized suffix selection. Character Card v3 also defines
optional [emotion/background assets](https://github.com/kwaroran/character-card-spec-v3/blob/main/SPEC_V3.md).
The current KOTavern CHARX importer retains the main portrait, not embedded
sprites and backgrounds. Extract them separately. No remote image download
or automatic archive extraction is done here. A supported card PNG is the
fallback; without one, the stage remains textual.

## Model tools

Use an OpenAI-compatible connection with Function calling enabled if the
model supports it. The extension advertises the available expression and
background identifiers in the prompt; it validates each tool call against
that local catalog. Choices are associated with the completed assistant
message and active swipe. Cancelled/failed generations do not commit staged
changes. Older or edited messages cannot reuse stale visual state. This
mode never adds a second message or sends a choice on its own. Without
tools, normal chat works and visual state remains unchanged.

## Known API v3 limitations

This extension intentionally uses only the public API. V3 cannot invoke the
host's regenerate, continue, stop-generation or mode-selection commands
directly. Use the native interface for those operations, then return to the
Visual Novel mode. There is no public display-hook-rendered text accessor
or full pagination metric; the mode reads original message text, splits it
conservatively into pages, and displays explicitly marked narration
separately. Translator still works in the normal send path and stores its
display translation; native List/Book display that translation.

The canvas host repaints a whole surface; there is no dirty-region or image
contain/handle contract. The extension fits PNG sprites using their dimensions,
does not continuously animate, and does not intentionally redraw each token.
The host can still repaint during generation. Tools are registered for the
extension while enabled even in other modes; callbacks refuse them when
the Visual Novel is not active. Full group stage, tool capability discovery,
native file picker/CHARX assets and exact text pagination would need general
API or host improvements. These are not special-cased here.
