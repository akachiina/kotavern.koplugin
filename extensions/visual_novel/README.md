# Visual Novel (experimental)

An opt-in, e-ink conversation mode inspired by
[Prome's visual novel stage](https://github.com/Bronya-Rand/Prome-VN-Extension).
This is an independent Lua implementation: no Prome code or artwork is
included. Enable Visual Novel under Settings → Extensions, then select
Visual Novel in the chat mode picker. It uses the same conversation and
connection as List and Book.

The scene fills the immersive extension surface on capable v3 hosts.
The host keeps a compact Back strip; older hosts retain normal navigation. Tap the dialogue or swipe
to read, use History to jump to older messages, or open Choices and Write
to respond. Choices are ordinary user messages only after selection.
Menu → Conversation actions uses native commands including continuation,
regeneration and swipe navigation. Stop is available during generation on
hosts with chat.commands.
Menu → Hide dialogue leaves the stage visible; tap the stage to restore it.
Menu → Stage settings lets you adjust sprite size, speaker focus, Persona
visibility, letterbox direction, tone and size, card fallback and NVL reading
(a larger text area for long passages). No ticker or continuous animations.

## Images and costumes

For a character named Aurora, copy a SillyTavern sprite pack into
`sprites/Aurora/` inside this extension's folder (e.g. `neutral.png`,
`joy.png`, `surprise.png`). Copy backgrounds into `backgrounds/`.
Under Menu → Sprite packs:

- Sprite folder chooses a pack; subfolders such as `Aurora/winter` work.
- Persona folder selects an optional second sprite pack.
- Costume folders accepts comma-separated pack paths; select one from
  Costumes to switch outfits without changing the conversation.
- Extra expression ids and Background ids accept comma-separated names
  without extensions. For example `joy-1,joy-2,worried` and `library,harbour`.
  Standard expression names are already recognized.
- Fallback expression sets the sprite to prefer when no expression is known.
- Default background sets the initial scene before a background is selected.
- Reload images refreshes the catalog after copying files.

Menu → Character expressions, Persona expressions or Backgrounds opens a
searchable image gallery. Tap a thumbnail to select it for the displayed
message. The selection is stored with that message and stays with its
current swipe. Vary expression sprites enables selection of a saved
variant on each successful model-directed expression change.

On current v3 hosts, sprite and background folders are discovered through
the public resource catalog. Menu → Sprite packs offers individual sprite,
background and ZIP import through the native picker; managed files survive
extension updates. PNG, JPEG and WebP are accepted (8 MiB compressed,
2048 pixels per side, three megapixels maximum); older hosts support PNG
packs with explicit IDs. Use smaller images on a Kindle. A supported card portrait
is the optional fallback; without a sprite/portrait, text still works.
The two actors are character and Persona; this is not a group-chat engine.

Reference: [SillyTavern expressions](https://docs.sillytavern.app/extensions/expression-images/)
stores sprites separately by character display name. Extract flat ZIP
packs yourself. Character Card v3 also defines optional
[emotion/background assets](https://github.com/kwaroran/character-card-spec-v3/blob/main/SPEC_V3.md).
The current KOTavern CHARX importer retains the main portrait, not embedded
sprites and backgrounds. Export those separately. The new resource import
accepts a ZIP with files relative to the chosen sprite folder; choose the
folder that contains the expression files. No remote image download.

## Expressions and scene tools

Menu → Expression method has three modes:

- **Model tools** (default): use the existing request to select an expression
  or Persona expression. No extra request. Enable Function calling in a
  compatible connection.
- **Manual**: use the galleries.
- **Main API classifier**: after each completed assistant reply, ask the
  current connection for an expression id in a separate short request.
  Optionally classify the user Persona in that same request.
  This is opt-in and may have additional latency or cost. Classifier
  instructions can be customized. Results are discarded if the conversation,
  message, active swipe or request lifetime changes. Invalid ids are ignored.

Background and choices tools can be offered independently of expression
method. The model selects only available ids from the catalog; it never
receives or supplies a filesystem path. Cancelled/failed generations do
not commit staged changes. Older or edited messages cannot reuse stale
visual state. Without tools, normal chat still works.

## API v3 boundaries

This is a public API consumer. On newer v3 hosts it feature-detects immersive
screens, native conversation actions, exact host text pagination, display-hook
text, the resource catalog and scoped tools. Older hosts preserve the
original experimental behavior.

The host owns the compact escape strip. Focus uses static scaling and paint
order, not image darkening. Stage tone is a backdrop, not an image filter.
Per-image filters, true chrome-free fullscreen, local ONNX/WebLLM,
additional actor placement beyond the current character + optional Persona,
and direct extraction of Character Card v3 CHARX assets remain outside
the implementation. There is no continuous animation or independent save
format. The group's public actor metadata is available on new hosts, but
this extension does not yet render an arbitrary group cast.

When the host supports availability predicates, VN-specific tools are
advertised only in this mode and only with applicable resources. Uses the
stored message/swipe identity for visual metadata. Native List and Book
remain available.
