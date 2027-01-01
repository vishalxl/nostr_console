# Project Summary: `nostr_console`

## What it is

`nostr_console` is a **terminal/console client for the Nostr protocol**, written in Dart (`0.3.8-beta`, last dated 3 August 2025). It renders the Nostr social network directly in a text terminal using ANSI colors and Unicode box/block characters: threaded posts and replies, likes, mentions, user profiles, public channels, encrypted channels, and private direct messages. It is an interactive, menu-driven TUI rather than a GUI or web app.

**Current status:** Per `README.md` (update 1 Feb 2026), the client has been effectively unusable since late 2025 and is **retired**, with no fixes planned. The README describes it as experimental/pre-alpha software that "works 90% of the time," depending heavily on relay health.

Repository: `https://github.com/vishalxl/nostr_console` (author: vishalxl). Distributed as prebuilt executables for multiple platforms (including Linux arm64, macOS arm64, Ubuntu arm64) and Docker images (`ghcr.io/vishalxl/nostr_console:main`).

## Core capabilities

- **Social network feeds & threads:** Kind 1 posts/replies are assembled into a `Tree` of conversations (NIP-10 root/reply `e` tags with deprecated-tag fallback), sorted by time or newest reply, printed with configurable width, centering/left alignment, color, and thread depth (with left-shifting when threads get too deep). Shows the global feed, "your feed" (follows + popular accounts), your posts, your replies/likes, replies/likes to you, mutual follows, and notifications.
- **Publishing:** Create posts, replies, likes (`+` → kind 7), and hides (`!` → kind 7) from the menu. Events are SHA-256 hashed, BIP-340 signed with the user's private key, and sent to relays; optional PoW "difficulty" for kind 1 posts, optional `location` tag, hashtag extraction, `@name` → `nostr:npub` mention conversion, and "client name" tag.
- **Profiles & identity (NIP-01, NIP-02, NIP-05):** Kind 0 metadata (name, display_name, about, picture, website, nip05, lud06/lud16), NIP-05 `.well-known/nostr.json` verification, kind 3 contact lists, follow/unfollow, profile viewing/editing, event deletion (kind 5), check marks (`✔️`) marking follows, and Lightning Address LNURL/lud06 rendered as terminal QR codes (`--lnqr` also renders `lnbc` invoices as QR).
- **Chat:** Public channels (kind 40/42), encrypted group channels (kind 140/141/142 + kind 104 invite secrets), and encrypted direct messages (kind 4). Encryption uses ECDH shared secrets (`kepler`) plus AES-128-CBC with PKCS7 padding (`pointycastle`), in Nostr's `<base64>?iv=<base64>` format. Channels are also synthesized from `location` and `t` tags on kind 1 posts.
- **Relay networking:** WebSocket connections (`web_socket_channel`) to a configurable set of `wss://` relays. Builds `["REQ", ...]` subscriptions for kind, author, `#p`/`#e` mention, and explicit event-id filters, batches author lists (max 300 per request), deduplicates by event ID, and sends `["EVENT", ...]` messages. Default relays were updated on 30 Dec 2026 to `nos.lol`, `relay.snort.social`, `relay.primal.net`, `nostr.hifish.org`, and `nostr.mom` (verified reachable/serving events); the historical set (`relay.damus.io`, `nostr.wine`, `relay.nostr.info`, `relay.nostr.band`) is kept in `settings.dart` for reference, though those relays now fail TLS/HTTP handshakes.
- **Bech32 / NIP-19 support:** `npub`, `nsec`, `note`, `nevent`, and `nprofile` encoding/decoding with TLV parsing; expands `nostr:` mentions inline into `@name` or quoted event text.
- **Extras:** Optional Google Translate for recent non-English posts (`--translate`), search by words/event-ID prefix/client name, app statistics (event counts by kind, profiles, relay stats), hardcoded bot/spam filtering, proxy support via `HTTP_PROXY`/`HTTPS_PROXY` (including Tor HTTPTunnelPort).
- **Web of Trust / top followed accounts (`lib/wot.dart`):** ranks accounts by how many of your follows list them in their kind 3 contact lists; shown in every `printProfile()` and via Social Network menu option 12 (prompts for N, default 100). Columns: rank, name, `By K/follows`, NIP-05 verified `Y/N`, last post age (kind 1 or kind 42, or `no posts loaded`), and `You follow` in green `Y` / red `N`; footer summarizes followed vs not-followed, verified, and posts-loaded counts.

## Architecture & source layout

| File | Role |
| --- | --- |
| `bin/nostr_console.dart` | Entry point: parses CLI flags via `args`, reads credentials, resolves keys/relays/width/UI options, loads cached events, fires staged relay subscriptions (`getUserEvents`, `getMentionEvents`, `getKindEvents`, `getMultiUserEvents`, final live all-kinds `REQ`), builds the `Store`, and calls `mainMenuUi`. |
| `lib/settings.dart` | Global configuration: version, colors, UI constants, default relay set, ~50 well-known default follows, bot list, usage/help text, ASCII-art intro. |
| `lib/relays.dart` | Main-isolate façade: `Relay`/`Relays` connection bookkeeping, `REQ` filter construction, event parsing/deduplication (`Event.fromJson` into `rEvents`), and the top-level helper functions used across the app. Socket I/O is delegated to `RelayIsolate`. |
| `lib/relay_isolate.dart` | Background Dart isolate owning all `IOWebSocketChannel` connections: connects lazily, sends `REQ`/`EVENT` strings, listens/deduplicates inbound `EVENT` frames, and streams raw JSON back to the main isolate over `SendPort`/`ReceivePort` (`Isolate.spawn`). |
| `lib/event_ds.dart` | `Event`/`EventData` models: JSON parsing, tag/e-tag/p-tag extraction, NIP-10 parent resolution, mention/LN invoice expansion and translation, DM and encrypted-channel decryption, formatted terminal rendering (`printEventData`, `getAsLine`, `getStrForChannel`), kind 0/3 profile processing, QR generation, key derivation/signing helpers, file read. |
| `lib/tree_ds.dart` | `Tree` (thread node), `Store` (all events in `allChildEventsMap`, top-level threads, channels, encrypted channels, DM rooms), `ScrollableMessages`/`Channel`/`DirectMessageRoom`, `getTree`/`Store.fromEvents`, incoming-event processing, tree selectors and printers, notifications, and `writeEventsToFile`. |
| `lib/console_ui.dart` | All interactive menus (`mainMenuUi`, `socialMenuUi`, `channelMenuUI`, `encryptedChannelMenuUI`, `PrivateMenuUI`, `otherOptionsMenuUi`, follow/unfollow), `showMenu`, event creation/sending, profile editing, stats, and incoming-event notification polling. |
| `lib/user.dart` | Follow/mutual-follow lookups, channel discovery, `p`-tag frequency histogram for selecting interesting users. |
| `lib/utils.dart` | REQ string builders, text wrapping/URL preservation, QR/UTF-8 helpers, NIP-05/config-file path helpers, language heuristics for translation. |
| `lib/nip_019.dart` | Bech32 encode/decode (5-bit ↔ 8-bit conversion), `npub`/`nsec`/`note`, and `nevent`/`nprofile` TLV decoding. |
| `bin/import_contacts.dart` | One-shot contact-list importer (requires `--file` or a positional path): reads `secret_key_bech32` from the config file (or `--prikey`), parses a canonical one-key-per-line file (also legacy quoted/comma-separated hex), merges with current on-relay kind 3 by default, publishes one signed kind 3 event to working relays and waits for `OK` replies; supports `--dry-run`, `--replace`, `--export`, `--strict`. |
| `bin/helloworld.dart` | Tiny sample/check script. |
| `test/nostr_console_test.dart` | Dart `test` unit tests for tree construction, event parsing, request builders, and relay error handling (`dart run test -r expanded`). |

## Data flow

1. **Startup:** CLI args override an optional `nostr-commander-rs/data/credentials.json` config (private key from `$HOME`, typically `%APPDATA%` on Windows). Hex or `nsec`/`npub` keys are accepted; `--pubkey` gives read-only mode.
2. **Cache:** By default reads JSON-lines events from `all_nostr_events.txt` (`--file`, `--disable-file`, `--overwrite`, `--nosave` control this).
3. **Fetch (background isolate):** Requests user events, mentions, channels, feeds of follows + default well-known accounts + top-mentioned `p`-tags (default 3–4 day window, overridable with `--days`), long-window kind 1 history for well-known accounts (`gDefaultFollows`, including dormant accounts like Jack Dorsey), kind 0/3 profiles in small author batches (no `since` filter, since kind 0 is replaceable), and finally a live subscription for all kinds over the last 2 hours. Viewing a profile with no loaded posts triggers an on-demand single-author history fetch, and `printProfile` shows the viewed user's latest 10 threads regardless of age (`Store.printLatestThreadsByUser`), independent of the 6-hour menu display window. `RelayIsolate` runs all WebSocket connections and stream listeners in a separate Dart isolate and sends raw `EVENT`/`OK`/`CLOSE`/`NOTICE`/`EOSE` messages over a `SendPort`; startup uses EOSE-driven waits (`waitForEosePhase`, bounded by `--startup-wait`, default 6 s per phase) instead of fixed timers, and `Event.fromJson` + deduplication run on the main isolate's event loop without blocking the menu.
4. **Model:** `getTree()` filters unsupported kinds and bots, processes kind 0/3/5/7 events, assembles kind 1 reply trees and channels/DM rooms, and fetches any missing parent events.
5. **UI loop:** `mainMenuUi` repeatedly polls received events (`processAnyIncomingEvents`) to print live notifications, and dispatches to the seven main menu sections. On exit, user-relevant new events are appended to the events file and relay stats are printed.

## Known limitations (from README and code)

- Retired/unusable since late 2025; startup is slow and fetching/publishing can stall, especially with large event files (>50 MB / >50k events) or flaky relays.
- Unresolved TODOs: menu does not honor `--width`, screen doesn't clear after entering a DM room, likes misaligned in URL expansions, users without kind 0/3 not searchable in some menus, malformed kind 7 reaction tags, inaccurate per-relay event counts; longer-term: parallel relay connections in isolates, AppImage build, user-configurable spam rules.
- `verifyEvent()` currently returns `true` unconditionally (signature verification is effectively disabled).
- Windows terminal cannot send accented characters or emojis.
- Fixed `Future.delayed` wait windows for staged startup fetching and no automatic reconnection of dropped relay subscriptions (sockets now run in a dedicated isolate, but subscriptions are not replayed on reconnect).

## Build & run

- Requires Dart SDK `>=3.0.0 <4.0.0`; dependencies include `args`, `bip340`, `crypto`, `pointycastle`, `kepler`, `web_socket_channel`, `translator`, `qr`, `bech32`, `intl`, `http`, and `logging`.
- `dart pub get` → `dart run bin/nostr_console.dart`; compile native executable with `dart compile exe bin/nostr_console.dart`, or build with `docker build -t nostr_console .` and `docker run -it nostr_console start`.
- Key CLI options: `--prikey`/`--pubkey`, `--relay`, `--request` (verbatim REQ string), `--file`/`--disable-file`/`--overwrite`, `--days`, `--width`, `--align`, `--maxdepth`, `--color`, `--translate`, `--lnqr`, `--location`, `--difficulty`, `--help`, `--version`.
