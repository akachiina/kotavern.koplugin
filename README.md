# 🍻 KOTavern

**A [SillyTavern](https://github.com/SillyTavern/SillyTavern)-style AI chat client for [KOReader](https://github.com/koreader/koreader).** 📖

Chat with characters on your e-ink reader. KOTavern reads the same character cards, presets, lorebooks and chats as SillyTavern, talks to any OpenAI-compatible API (and to Claude and Gemini through bundled extensions), and is designed around e-ink: no animations, big touch targets, and a chat you can read like a book.

<p align="center">
  <img src=".github/images/hero.png" alt="KOTavern: Home, the chat in List mode and the chat in Book mode" />
</p>

## ✨ Features

**Characters and chats**
- Import SillyTavern cards (PNG or JSON) and CharX archives. With a CharX card, **Export original CHARX** gives you the untouched package, including its sprites and other assets. Use PNG or JSON to export your local card edits; these formats do not package the extra files.
- Export one saved Persona from its Library menu (or Character Studio) as a SillyTavern Persona backup JSON. Restore it in SillyTavern’s Persona management. Its name, description and placement carry over without changing your default Persona. If the portrait does not already exist in SillyTavern, assign it separately.
- Personas, group chats, alternate greetings, swipes ("Another"), Continue and Impersonate.
- Impersonate drafts the next message as your Persona, with optional guidance and alternatives to review before sending. Customize its prompt in the active preset.
- Branches and checkpoints, search inside a chat, and image input for vision models.
- Reasoning blocks from models that think, kept apart from the reply.

**Prompt control**
- Presets with samplers (temperature, top P/K/A, min P, penalties, seed) and SillyTavern prompt ordering. Import also recognizes the shared samplers in ST Text Completion presets; backend-specific fields are preserved for export, not necessarily applied by KOTavern.
- World Info lorebooks, Author's Note, macros and variables.
- Regex scripts (SillyTavern format) and Quick Reply sets.
- Context Inspector in the conversation menu: check estimated context usage against the configured window before sending, or inspect the last prepared request, its prompt sources and any usage reported by the provider. The estimate excludes dynamic content and does not send a request. The bounded snapshot is kept only in memory, without transport credentials or binary attachments.

**Two ways to read**
- **Book mode** (default): the chat is a book in KOReader's own reader. Page turns, fonts, margins and highlights work as in any book.
- **List mode**: a classic chat view with its own looks.
- Appearance has paged List and Book theme galleries with live content previews and a grouped draft editor. Tap the cover thumbnail in the Book theme editor to browse the full cover, including later pages. In an open Book, use **Appearance and reading → Cover preview**. Saving a new theme does not apply it; choose this conversation or the default separately. Experimental extension themes are labeled and remain global to their mode.
- Highlight a passage in any book and send it to your last chat.

**Made for e-ink**
- A compact Home, Chats, Library and Settings layout, with a rail and two panes in landscape.
- Plain black-on-white screens with large touch targets and no animations.
- Interface in English, Português (BR), Español, 日本語, 简体中文, 한국어, Deutsch, Français and Italiano.

**Extensions**
- [Develop your own extension](extensions/GETTING_STARTED.md) · [API v3 reference](extensions/API.md) · [SDK examples](sdk/README.md).
- Bundled: **Memory** (chat summaries), **Translator**, **Claude** and **Gemini** (native APIs), **Text completion** (local servers with ChatML, Llama 3, Mistral and Alpaca templates), and **[Character Studio](extensions/character_studio/README.md)** (experimental writing projects, disabled by default).
- Extensions can add conversation modes, independent List chat sessions, contextual menus, Library tools, screens, actions, macros, hooks, API types and tools the model may call (function calling, off by default).
- In API v3, `api.language()` returns KOTavern's current UI language. `api.t(msgid)` looks in the extension's `<locales>/<language>.po` (the manifest's `locales` directory), then KOTavern's catalogue, then returns the source text. Call it when building or showing text, not once when loading the extension. Already registered literal labels stay literal; changing language doesn't restart extensions. Using KOReader's `require("gettext")` directly follows the host language instead.

<table>
  <tr>
    <td align="center"><img src=".github/images/home.png" width="260" alt="Home"/><br/><sub>Home</sub></td>
    <td align="center"><img src=".github/images/library.png" width="260" alt="Library"/><br/><sub>Library</sub></td>
    <td align="center"><img src=".github/images/chats.png" width="260" alt="Chats"/><br/><sub>Chats</sub></td>
  </tr>
  <tr>
    <td align="center"><img src=".github/images/chat-list.png" width="260" alt="List mode"/><br/><sub>List mode</sub></td>
    <td align="center"><img src=".github/images/chat-menu.png" width="260" alt="Chat menu"/><br/><sub>Chat menu</sub></td>
    <td align="center"><img src=".github/images/appearance.png" width="260" alt="Appearance"/><br/><sub>Appearance</sub></td>
  </tr>
  <tr>
    <td align="center"><img src=".github/images/book-cover.png" width="260" alt="Book cover"/><br/><sub>Book mode: cover</sub></td>
    <td align="center"><img src=".github/images/chat-book.png" width="260" alt="Book mode"/><br/><sub>Book mode: a page</sub></td>
    <td align="center"><img src=".github/images/book-menu.png" width="260" alt="Book menu"/><br/><sub>Book mode: menu</sub></td>
  </tr>
  <tr>
    <td align="center"><img src=".github/images/extensions.png" width="260" alt="Extensions"/><br/><sub>Extensions</sub></td>
    <td></td>
    <td></td>
  </tr>
</table>

<sub>The screenshots use fan-made demo cards. The character art belongs to COVER Corp. and is shown for demonstration only.</sub>

---

## 📋 Requirements

- 📱 KOReader (any device where plugins are supported: Kindle, Kobo, PocketBook, Android, desktop emulator...)
- 🌀 `curl` available on the device (used for streaming and for updates)
- 🌐 Network access to your chosen API endpoint
- 🔑 An API key for hosted providers (not needed for local servers)

## 📦 Installation

### From a release (recommended)

1. Download `kotavern.koplugin-<version>.zip` from the [Releases](https://github.com/akachiina/kotavern.koplugin/releases) page.
2. Extract it so you end up with a `kotavern.koplugin` folder.
3. Copy that folder into KOReader's `plugins/` directory:

   | Platform | Path |
   | --- | --- |
   | Kindle | `koreader/plugins/` |
   | Kobo | `.adds/koreader/plugins/` |
   | Android | `koreader/plugins/` (in the KOReader data folder) |
   | Linux (desktop) | `~/.config/koreader/plugins/` or `koreader/plugins/` |

4. Restart KOReader.

### From source

```bash
git clone https://github.com/akachiina/kotavern.koplugin.git
```

Copy the cloned folder into KOReader's `plugins/` directory (the folder name must stay `kotavern.koplugin`) and restart KOReader.

## 🚀 Getting started

1. Open the KOReader navigation menu (KOTavern sits at the bottom, next to ZenPM)
2. Add a **connection**: pick a provider preset (or enter a custom base URL), paste your API key, and choose a model.
3. Create or import a **character** (Library → Import), and optionally a **persona** or a **preset**.
4. Start chatting! 💬

> The base URL can be given with or without `/chat/completions`. KOTavern adds it when needed.

## 🔄 Updating

Check for updates from the kebab menu (**Check for updates**) or from Settings → **Updates**. Pick a channel:

- 🟢 **Stable**: the latest non-prerelease GitHub Release.
- 🧪 **Commits**: a snapshot of the latest `main` branch.

After the first launch establishes a baseline, KOTavern detects later package
changes, including manual and plugin-manager installations. The next time you
open KOTavern, a native KOReader dialog shows the available update notes once.
For external installations, or when exact notes cannot be verified offline,
the dialog says so and links to the recent history instead.
When the installed commit is unknown, the first automatic check records the
remote baseline; later changes can trigger an alert without guessing whether
that initial result was newer than the installed package.


## 🔌 Compatibility with SillyTavern

| Works | Not planned |
| --- | --- |
| Character cards (PNG/JSON, V2 and V3, CharX), chats (`.jsonl`), presets, World Info, regex scripts, Quick Replies | STscript, TTS, vector storage, image generation, animated backgrounds |
| Group chats, branches, swipes, reasoning blocks, macros and variables | Importing SillyTavern group files and custom instruct templates |

Claude and Gemini through their native APIs and function calling have not been tested against the real services yet. Chat themes are still being polished. In Appearance → List → Change theme, **Balloons** alternates messages left and right. **Bubbles (ST)** keeps SillyTavern’s panel layout. Exporting Balloons gives SillyTavern its closest panel style; importing the same file back into KOTavern restores the alternating layout.

## 🤝 Contributing

Issues and pull requests are welcome! If you add or change user-facing strings, please update the files in `locales/` as well.

## 🙏 Acknowledgements

- [SillyTavern](https://github.com/SillyTavern/SillyTavern): the project KOTavern is modeled on. Feature set, behavior and character-card format follow it. KOTavern is an independent project and is not affiliated with SillyTavern.
- [KOReader](https://github.com/koreader/koreader): the platform that makes all of this possible.
- [xZenLabs](https://github.com/orgs/xZenLabs/repositories) ([zen-pm](https://github.com/xZenLabs/zen-pm), [zen-os](https://github.com/xZenLabs/zen-os)): the Zen team, whose plugins served as reference for the canvas UI primitives, scroll engine, theme, modals, markdown and the Deck band layout adapted in this project.
- Embedded fonts: Noto Sans (regular/bold/italic in `assets/`) by Google ([SIL Open Font License 1.1](https://openfontlicense.org/)).

## 📄 License

[MIT](LICENSE).
