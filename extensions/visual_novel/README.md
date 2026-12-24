# Visual Novel (experimental)

An opt-in, e-ink conversation mode inspired by
[Prome's visual novel stage](https://github.com/Bronya-Rand/Prome-VN-Extension).
It is an independent Lua implementation using KOTavern's public extension
API v3; it does not include Prome's code or artwork.

Enable Visual Novel in Settings → Extensions. Open its settings from the
extension manager, even without an active chat.
Import sprite packs, assign default packs to character names, choose
backgrounds, and customize appearance and expression classification there.
Select Visual Novel in a conversation's mode picker to enter the stage.

Tap or swipe the dialogue to advance; use the previous/next controls to
revisit passages. History opens a paginated transcript. Write and available
Choices use the normal chat send flow. Tap a short reply to select it without
leaving the scene; tap another to change it. Longer replies open a full-text
preview. Neither selecting a reply nor going back sends anything. When writing
your own reply, the editor shows the current passage on hosts with input context support.
The conversation menu exposes supported native actions, including Continue,
Regenerate and Stop. The stage can hide dialogue, enlarge the reading area,
adjust the background tone, set letterbox framing and focus speakers.
Nothing animates continuously.

## Images, expressions and cast

Import a ZIP or individual PNG, JPEG or WebP files using the native picker.
A ZIP must contain one identifiable pack, either flat or in a single nested
folder. Archives without images or ambiguous packs are rejected. A successful
import makes the pack available; imported files remain in managed extension
storage across updates. The importer has bounded file and image sizes
(8 MiB, 2048 pixels per side, three megapixels maximum). Smaller images
are recommended for e-ink devices.

SillyTavern expression names such as `neutral.png`, `joy.png` and
`surprise.png` work, as do named custom expressions, numbered variants
and costume folders. The image manager can import, replace and remove
individual managed files. No remote image download.
Select defaults in the settings, or override packs and visual state per
conversation or actor from the stage menu. Galleries support search and
manual selection. If no sprite is available, the card portrait (when
enabled) or a text-only presentation is used.

Group conversations use the public participant list and recently active
speakers, with up to six visible actors. Configure each actor's pack,
visibility, position and scale; optionally hide inactive or muted actors.
The Persona can have its own sprite. Expression and scene state belong
to the message and active response swipe, not to a separate chat format.

Reference: [SillyTavern expressions](https://docs.sillytavern.app/extensions/expression-images/).
KOTavern does not currently import embedded CHARX emotion/background assets;
export these as separate image packs.

## Model controls

Choose Manual, Model tools or Main API classifier. Model tools select
available expression/background identifiers and can offer choices when the
connection supports function calling. The classifier optionally makes a
short extra request on a selected connection; this can add latency or cost.
Its instructions and available-expression filtering can be configured.
Invalid resources are ignored; canceled generations and outdated classifier
results do not alter stored visual state.

## Boundaries

The extension uses public API v3 contracts, including immersive surfaces,
native commands, text pagination, resources, participants and scoped tools.
The host owns the escape strip. Older hosts retain their supported behavior.
The global configuration entry uses the existing settings placement; the
Library continues to hold the same Character Cards used by List and Book.

The Prome browser-specific per-layer filters, shadows, animations, local
ONNX/WebLLM classification, provider-enforced structured output, SillyTavern
Quick Replies and direct CHARX asset import are not reproduced. Background
tone and static actor focus are designed for e-ink rather than continuous
effects. List and Book remain usable with the same conversation.
