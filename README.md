# heatsync chatterino plugin

heatsync inside chatterino — one lua plugin, no fork, no patched binary. your emotes tab-complete everywhere, show up as real images, and kick + youtube chat merges into your twitch tabs.

## install

1. download [heatsync.zip](https://github.com/mellen9999/heatsync-chatterino/releases/latest/download/heatsync.zip)
2. unzip it into chatterino's `Plugins` folder, so a `heatsync` folder ends up inside `Plugins`:
   - windows — press `win+r`, paste `%APPDATA%\Chatterino2\Plugins`, enter
   - linux — `~/.local/share/chatterino/Plugins/`
   - macos — `~/Library/Application Support/chatterino/Plugins/`

   (no `Plugins` folder yet? make one with exactly that name)
3. restart chatterino → settings (⚙) → plugins → tick "enable plugins" → enable **heatsync**
4. type `/hshelp` in any chat

to update, repeat 1–2 (replace the old `heatsync` folder) and restart chatterino. from source: close chatterino, run `./release.sh install` — it builds the zip and installs it like step 2, keeping your login.

the plugin asks your chatterino build what it can do and degrades one feature at a time. `/hsstatus` shows what's active. a plugin can't change chatterino itself — no settings ui, no username paints, no themes; [docs/api-limits.md](docs/api-limits.md) lists each gap and what the plugin does instead.

## use

- **tab-complete** — your emotes first, then the 7tv/bttv/ffz catalog
- `/hsemotes` — your emotes as a clickable grid
- `/hsfind <query>` — search your emotes and the catalog, click to insert
- `/hsmulti kick:<slug>` or `yt:<handle>` — merge that chat into this tab (`off` undoes it)
- `/hschat <query>` — find a message in a channel's chat history
- `/hsvod <vod link or id> [time]` — replay a twitch vod's chat into this split, in time, each line marked `[vod 1:02:03]`. `/hsvod pause`, `play`, `+30`, `-30`, `1:02:03`, `speed 2`, `stop`. open the video yourself and seek both to the same time
- `/hscard <user>` — a chatter's heatsync card
- `/hshot` — the hottest live streams
- `/hscontent` — flagged heatsync emotes (sexual, gore, drugs, hate, weapons) are hidden until you switch a category on, per device. a hidden emote in a line shows as a coloured `[sexual]` / `[gore]` / `[drugs]` / `[hate]` marker (`[hidden]` for a category nobody can switch on) instead of its picture, yours included. chatterino's own 7tv/bttv/ffz emotes are not filtered by these toggles
- `/hsnote`, `/hsmute`, `/hsfollow` — notes, mutes and follows, kept on this device
- a kick or youtube line a moderator deletes, or from a chatter they ban or time out, is marked the way chatterino marks a deleted twitch line (a ban or timeout also says who and for how long). no command, nothing to set up
- an active heatsync plus member wears one `H` mark before their name, in the colour of how long they have been subbed (cyan the first months, then white, green, blue, red, yellow, magenta, up to bold white at ten years; hover for the months). it takes the place of a sub badge they picked. nobody else gets a heatsync mark. `/hsflair off` hides it
- `/hsbadges` — a merged kick line's roles show as short coloured words before the name (`mod`, `vip`, `sub`, `og`…), the same words the extension and the desktop app use. on by default, `/hsbadges off` hides them
- stream events — a row for a channel-point redeem (with the words the viewer typed), a raid out (and a kick raid in), a hype train (one row that updates with its level and percent), a twitch shoutout, a poll and a prediction, for kick rooms you merged and for a connected streamer's twitch tab; a kick room's subs and KICKs gifts (the day's missed ones load when you merge it); a kick room's mode changes (slow, followers-only, emote-only, sub-only, as plain lines); a youtube stream's pinned banner. all on by default, each with its own switch: `/hsredeems`, `/hsraids`, `/hshype`, `/hspolls`, `/hspredictions`, `/hssubs`, `/hspin` (say `off` after it, e.g. `/hshype off`). chatterino's own twitch rows (subs, a raid coming in, bits) are unchanged
- a line from someone sending with no heatsync account draws the emotes they picked
- the emotes someone saved on their own device (no heatsync account) draw the same way, through the ticket on their line. the plugin cannot send a pick for you: chatterino's box is not visible to it, so a saved word you type in chatterino is plain text from the plugin. send from the site, the extension, the desktop app or the terminal and the picture goes with the line
- `/hsnamed` — the lines that said your name while you were away, on twitch, kick and youtube: newest first, click one for its log. needs a login with the account scope; opening it clears the count on the site, the extension and the apps too
- `/hskick <text>` — one line to a kick chat merged into this tab. no heatsync account needed: `/hskicklogin` once, below
- `/hslogin` — log in (below)

`/hshelp` lists every command and toggle. a toggle on its own (like `/hsimages`) says what it does and whether it's on.

## send to kick with no heatsync account

chatterino can't see what you type in its box, so a line for kick is a command, and only that one line is sent. you need a kick login, kept on this device. heatsync makes no account and keeps nothing.

1. type `/hskicklogin` — it prints a code and a link
2. open the link, type the code there, sign in with kick when the page asks (kick names heatsync as the app asking: that is this plugin)
3. back in chatterino it says who signed in. if it's you, type `/hskicklogin yes`. if not, `/hskicklogin no` ends that login at kick and keeps nothing
4. `/hskick <text>` posts one line, as you, to the kick chat merged into this tab (`/hsmulti kick:<slug>` first). two kick chats in one tab: `/hskick <slug> <text>`

`/hskicklogout` ends the login at kick and forgets it here. the login renews itself; if kick turns it down for good, it says so and you run `/hskicklogin` again. a line kick won't take says why when kick said (banned, followers-only, subscribers-only, slow mode, too fast), in the words the terminal uses.

## log in to heatsync (optional)

everything works without a heatsync account, and chatting is chatterino's own twitch login as always: the plugin never sees the lines you type in chatterino's box. your notes (`/hsnote`), mutes (`/hsmute`) and follows (`/hsfollow`) are kept on this device. logging in moves them to your heatsync account, so they follow you to the site, the extension, the desktop app and the terminal. it also adds emote blocks that sync, pinning a message in a channel you moderate (heatsync has to know who you are to check that), and `/hsyt <text>` for youtube, plus `/hskick <text>` posted as the kick account you linked on heatsync.org (tick `chat` when you approve the login). with a heatsync login that has `chat`, `/hskick` goes through it; with none, it uses the kick login above.

1. type `/hslogin` — it prints a code and a link
2. open the link, sign in, enter the code, approve
3. back in chatterino it says `logged in as <you>`

`/hslogout` signs out and revokes the token.

## privacy

- logged out, the plugin is anonymous. to sync your emotes it sends your twitch login; with `archive` on (the default, `/hsarchive off` to stop) it sends the name of the public channel you're watching. never message text, whispers or dms
- the chatters on screen are looked up on heatsync.org in small batches, no login attached: their twitch id (emotes, name colours, sub badges and marks) and their login (heat bars). the names of the channels in your tabs and merged chats go too, for their emotes, pins and recent lines
- what you search goes to heatsync.org: the word you tab-complete (for the emote catalog), and what you give `/hsfind`, `/hschat` and the other search commands. `/hscard` sends the chatter's name and this channel's name
- `/hskick` with a kick login (`/hskicklogin`) sends the one line you type after it straight to kick's own chat api. heatsync is not told the line, and no emote ticket goes with it. the kick login is kept as plain text in the plugin's data folder (`kicklogin.txt`), like any chat client's token, and goes to kick to send. to renew or end it, a token goes to heatsync.org, which passes it to kick and stores nothing
- `/hskick` and `/hsyt` with a heatsync login send the one line you type after them through heatsync.org, which posts it to kick or youtube as your linked account. the plugin never sends anything else you type
- `/hsfollow` sends the name you typed to heatsync's public lookup (no token); notes, mutes and follows are otherwise files in the plugin's data folder and go nowhere until you log in
- a line from someone sending with no heatsync account ends in an invisible ticket; the plugin asks heatsync.org for that ticket's emotes, and the ticket's id is all it sends
- opt-in features (inline images, link previews, community mutes) send only what they need, and only once you turn them on. no telemetry
- the login token is sent only to heatsync.org and stored as plain text in the plugin's data folder, like any chat client's token — treat it like a saved password

the full policy: [heatsync.org/privacy](https://heatsync.org/privacy).

## develop

no build step, lua only. a headless harness stubs the chatterino api and drives the real modules, with fuzzed input and fixtures from real heatsync.org responses. it also checks this readme: every `/hs` command it names must be registered, and no version numbers.

```
lua5.4 test/harness.lua
TIER=t1 lua5.4 test/harness-degrade.lua
TIER=t0 lua5.4 test/harness-degrade.lua
```

`scripts/sync-vectors.sh` re-vendors the site's shared test vectors (sha256-pinned). `./release.sh` builds `dist/heatsync.zip`, gated on the suites above. [CHANGELOG.md](CHANGELOG.md) lists what changed in each release.

## license

mit
