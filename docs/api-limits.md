# what the plugin api can't do, and what the plugin does instead

the site is the source of truth. the contracts are vendored as vectors (`scripts/sync-vectors.sh`, sha256-pinned in `test/fixtures/vectors.sha256`) and run by `test/vectors.lua`. these cases are n/a, each with its reason printed by the runner.

- **law `session` (sendLine / editLine), 27 cases**: chatterino sends natively and the plugin never ships or rewrites an outgoing line (privacy invariant), so there is nothing to run.
- **ticket `put`, 6 cases**: only the sender attaches a picture to their own line. the plugin strips tickets off lines it reads (`ticket.lua`) but never writes one.
- **ticket pick lookup**: `GET /api/emote-tickets/<id>` is not called. a ticket word is hidden, not resolved, so a ticketed sender gets no flame and no emote from it here.
- **kick-leg, 11 cases**: the plugin never guesses a kick leg from a twitch name. a kick source is typed (`/hsmulti kick:<slug>`) or linked on the streamer's public profile.
- **season variants** (`/api/emotes/season-variants`): not fetched. the season picks and orders names; picker tiles don't show a season's own picture.
- **season clock**: the season comes from the server-anchored wall clock (`net.wall_ms()`, utc). no anchor yet means no season.
- **completion room**: chatterino's completion event carries no channel, so tab / `:` completion is roomless (inventory + catalog). `/hsemotes` and `/hsfind` know the room and show it.
- **native twitch pings**: a plugin can't silence chatterino's own highlight, so the no-pings list only affects merged kick/youtube lines.
- **overlays and modifiers**: no layer or transform in the api, so a zero-width emote draws inline with a tooltip that says so.
- **flame on kick/youtube rows**: shown for a sender once a line of theirs carried a heatsync emote map (read off that platform's own account, never a name match from another platform). it can't know a sender who has never shown an emote.
- **themes**: chatterino can't be recoloured by a plugin; `brand.lua` stays as it is.
