# Visual Novel (experimental)

An opt-in, e-ink conversation mode inspired by
[Prome's visual novel stage](https://github.com/Bronya-Rand/Prome-VN-Extension).
This is an independent Lua implementation: no Prome code or artwork is
included. Enable Visual Novel under Settings → Extensions, then select
Visual Novel in the chat mode picker. It uses the same conversation and
connection as List and Book.

The scene fills the available extension surface. Tap the dialogue or swipe
to read, use History to jump to older messages, or open Choices and Write
to respond. Choices are ordinary user messages only after selection.
Menu → Hide dialogue leaves the stage visible; tap the stage to restore it.
Menu → Stage settings lets you adjust sprite size, speaker focus, Persona
visibility, letterbox direction, tone and size, card fallback and NVL reading
(a larger text area for long passages). No ticker or continuous animations.

## Images and costumes

For a character named Aurora, copy a SillyTavern PNG sprite pack into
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

Only PNG files are accepted (8 MiB compressed, 2048 pixels per side, three
megapixels maximum). Use smaller images on a Kindle. A supported card PNG
is the optional fallback; without a sprite/portrait, text still works.
The two actors are character and Persona; this is not a group-chat engine.

Reference: [SillyTavern expressions](https://docs.sillytavern.app/extensions/expression-images/)
stores sprites separately by character display name. Extract flat ZIP
packs yourself. Character Card v3 also defines optional
[emotion/background assets](https://github.com/kwaroran/character-card-spec-v3/blob/main/SPEC_V3.md).
The current KOTavern CHARX importer retains the main portrait, not embedded
sprites and backgrounds. Extract them separately. No remote image download
or automatic ZIP extraction is done here.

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

This extension intentionally consumes only the public API. The host owns
the header and navigation, so the stage cannot enter true fullscreen.
The canvas supports rectangles, text and image placement, but does not
expose per-image filters, alpha blending controls, motion, or dirty regions.
Focus uses static scaling and paint order, not image darkening. The optional
stage tone is the backdrop when no image is selected, not a tint filter.
No continuous shakes, fades, or additional repaint loops are used on e-ink.

The gallery can preview and select named extension-owned images. There is
no public directory enumeration, resource picker, ZIP/CHARX asset import,
decoded-size query, or image cache handle. The current actor card and
selected portrait are available, but group members and active Persona
metadata are not exposed. The Persona pack is chosen manually.

There is no public API for local ONNX/WebLLM classifiers, selecting a
separate background connection on a per-task basis, native continuation,
regeneration, cancellation of the current conversation generation, or
mode selection. Use the native interface for those actions. Translator
still works in the normal send path, but there is no public accessor for
text after display hooks or exact text metrics. Pages use conservative
wrapping. Tool registrations are extension-wide; out-of-mode calls are
rejected, not hidden from provider requests. These limitations are recorded
instead of adding private-module dependencies or special cases in the host.
