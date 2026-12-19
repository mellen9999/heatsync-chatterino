# what the plugin api can't do, and what the plugin does instead

the site is the source of truth. the contracts are vendored as vectors (`scripts/sync-vectors.sh`, sha256-pinned in `test/fixtures/vectors.sha256`) and run by `test/vectors.lua`. these cases are n/a, each with its reason printed by the runner.

- **law `session` (sendLine / editLine), 29 cases**: n/a. a send needs a hook on the line you type, and chatterino's plugin api has none: its one event is `c2.EventType.CompletionRequested` (tab-complete), and `Channel:send_message` is the plugin sending a line of its own, not a hook on yours. so the plugin never sees or rewrites an outgoing line, chatterino sends natively, and there is nothing to run. (it is also the privacy invariant: the plugin never ships what you post.)
- **ticket `put`, 6 cases**: n/a, same missing hook. only the sender can attach a ticket to their own line, and the plugin can't touch it on its way out. it reads tickets (`ticket.lua`, `ticketpicks.lua`) but never writes one, so your own picks go out as plain text and other heatsync clients see them as text. what would make it possible: an event fired before chatterino sends the user's input, with the text in and a replacement text out.
- **ticket pick lookup**: done. `GET /api/emote-tickets/<id>` is public; a ticketed line draws the sender's picks and the sender wears the flame (`ticketpicks.lua`). a 404 stays plain, a failure is asked again after 30 seconds, at most 4 asks per 2 seconds.
- **kick-leg, 11 cases**: the plugin never guesses a kick leg from a twitch name. a kick source is typed (`/hsmulti kick:<slug>`) or linked on the streamer's public profile.
- **season variants** (`/api/emotes/season-variants`): not fetched. the season picks and orders names; picker tiles don't show a season's own picture.
- **season clock**: the season comes from the server-anchored wall clock (`net.wall_ms()`, utc). no anchor yet means no season.
- **completion room**: chatterino's completion event carries no channel, so tab / `:` completion is roomless (inventory + catalog). `/hsemotes` and `/hsfind` know the room and show it.
- **native twitch pings**: a plugin can't silence chatterino's own highlight, so the no-pings list only affects merged kick/youtube lines.
- **overlays and modifiers**: no layer or transform in the api, so a zero-width emote draws inline with a tooltip that says so.
- **flame on kick/youtube rows**: shown for a sender once a line of theirs carried a heatsync emote map (read off that platform's own account, never a name match from another platform). it can't know a sender who has never shown an emote.
- **themes**: chatterino can't be recoloured by a plugin; `brand.lua` stays as it is.
- **content filter on chatterino's own emotes**: chatterino draws 7tv, bttv and ffz channel and global emotes before the plugin sees a message, so `/hscontent` can't hide them. it covers heatsync emotes: lines, your inventory, the picker and tab-complete. the account's content preferences aren't readable with a plugin login, so the switches live on this device and start off.
