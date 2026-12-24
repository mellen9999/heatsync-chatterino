# changelog

what changed in each release, newest first. every dated `## x.y.z` heading has a matching tag and github release.

## unreleased

### changed

- an emote's hover and picker words say what the picture really is: 7tv, bttv, ffz, twitch, kick or youtube from its own address, and `heatsync` only for a picture heatsync itself hosts. a saved copy of a 7tv emote, or a signed-out sender's ticketed pick, says 7tv, the same as the person's own; a picture nothing names says no provider
- the fire mark on heatsync users is gone, with `/hsflame` and its setting; this plugin never drew a plus mark or plus badge glyphs, so there was nothing else to remove. nobody wears a heatsync mark just for using heatsync (the heat bar is unchanged)
- an active heatsync plus member wears one `H` sub mark before their name, in the colour of how long they have been subbed (seventeen steps, first day to ten years; the tooltip says the months). twitch and youtube chatters; kick lines carry no chatter id. it takes the place of a picked sub badge, and `/hsflair` switches it

## 1.21.0 - 2026-12-24

### new

- send to kick with no heatsync account: `/hskicklogin` keeps a kick login on this device (a pairing code, then yes or no), `/hskick` posts to kick's chat with it
- `/hskick` and `/hsyt` send one line to a merged kick or youtube source through your login
- stream events draw as rows, each with its own switch: raids in and out, hype trains (level and percent update in place), polls, predictions, shoutouts, kick room mode changes, the day's kick notices and youtube's pinned banner
- a kick or connected-twitch channel-point redeem draws as a row with its cost and typed words; `/hsredeems` switches it
- a deleted or banned kick or youtube line is struck, kick roles show as badge words; `/hsbadges` switches them
- `/hsnamed` lists the lines that said your name while you were away; opening it marks them seen
- flagged emotes can be hidden by category (all off by default); a hidden one draws as a coloured [category] marker, and the picker and tab-complete follow it

### changed

- the emote rules move to the site's v9; emoji only for the `:` list
- emote notices use the site's words (saved, your list is full, sign in to keep your emotes)

### fixed

- signing out of kick really ends the login at kick: the sign-out goes through heatsync, since kick now refuses a revoke without the app's secret

## 1.20.1 - 2026-12-14

### fixed

- after a long disconnect your own emotes are read again at once, so an emote added or removed on another device shows here without waiting for the 15-minute refresh
- the emote rules hold the site's newest no-room cases (no rule change)

## 1.20.0 - 2026-12-11

### new

- `/hsnote`, `/hsmute` / `/hsunmute` / `/hsmutelist` and `/hsfollow` / `/hsunfollow` work without a heatsync login: they're kept on this device (a follow by the id the site's public lookup gives), a muted chatter's lines collapse, the card shows your note and follow. logging in moves them to your account, one at a time, and says how many moved. logged in with heatsync out of reach, a note or mute waits on the device and moves up later
- a line from someone signed out of heatsync draws the emotes they picked, and they wear the flame like any heatsync user (their invisible ticket is looked up on heatsync.org; nothing about you is sent)

### changed

- the emote law moves to the site's v7: a platform's emote you can't use (a click on someone else's twitch emote) is text on your own line, as the platform sends it

## 1.19.0 - 2026-12-11

### new

- lines, tab-complete, `/hsemotes` and `/hsfind` follow the site's emote rules, so what you see here matches heatsync.org. picker tiles say who sees each emote
- `/hsnoping`, `/hsunnoping`, `/hsnopinglist`: a chatter's merged kick and youtube lines stay, but stop pinging you. synced with your account when you're logged in
- a name mention pings you in any script, with or without the `@`
- `/hsholiday` (off by default) puts the season's emotes first in tab-complete and the lists
- kick and youtube lines wear the flame for senders known by their own platform account
- a youtube room that hasn't gone live yet reads as upcoming, not retried or announced live

### changed

- an overlay emote name (`name0`) reads as an overlay, and tickets are stripped from lines
- the limits of the plugin api are written down in `docs/api-limits.md`

## 1.18.0 - 2026-11-30

### changed

- emote modifiers (`w!`, `h!`, `ffzX`…) attach to the emote the site's rules pick, each word's own side first. zero-width emotes say they draw inline

### internal

- the harness runs on every push and pr. the system commands are under test

## 1.17.0 - 2026-11-28

### new

- the streamer's own heatsync emotes draw for everyone in a twitch room, the room's word first
- `/hsblock` and `/hsunblock` say the same lines the site does

## 1.16.1 - 2026-11-26

### fixed

- merged lines are de-duplicated per tab and source by their platform id, not through one shared ring

## 1.16.0 - 2026-11-09

### new

- support rows for youtube superchats and memberships, and kick subs and kicks
- `/hscard` shows pronouns
- `./release.sh install` puts the zip build into chatterino, never a link to the checkout

### fixed

- the heat bar replaces the flame on a name, never both
- exact-emote blocks apply on merged kick and youtube lines
- the go-live label is readable on its row
- the readme, security policy and contributing guide say what's true

## 1.15.0 - 2026-11-07

### new

- `/hslayout` opens a heatsync.org/m share link, or builds one for this tab
- notice rows (events, pin, mentions) come from heatsync's palette

### fixed

- `/hsbadges` is gone — it doubled chatterino's own badge
- local blocks key by the exact emote, never the name. old name blocks migrate
- `/hsmulti auto off` un-merges auto-merged tabs, and `/hspin on` fetches pins for open tabs

## 1.14.0 - 2026-10-31

### new

- optional heatsync login with `/hslogin`: notes (`/hsnote`), mutes, follows, pinning and emote blocks synced to your account, mention rules on merged lines
- the token only ever goes to heatsync.org, never on the socket, and is scrubbed from logs and chat. it renews itself

## 1.13.0 - 2026-10-30

### new

- `/hsgif`: heatsync's gif library as a click-to-insert grid
- inline images and link previews, opt-in, loaded through heatsync (`/hsimages`, `/hspreviews`)
- community mutes collapse muted chatters' lines (`/hsmutes`)
- heat bars and sub-flair badges before names, heatsync name colors on merged youtube lines
- `/hscard` and a right-click card, with a link to the full user card
- mention highlights on merged kick and youtube lines
- game and title change lines for open twitch tabs
- the last ~50 lines of history when a kick or youtube source is merged
- one-zip install and `release.sh`

## 1.12.0 and earlier

before the github releases:

- 1.12: inline images
- 1.11: heat bars, sub flair, name colors, user card, history backfill
- 1.10: the channel's pinned message; emote modifiers attach to their emote; game and title lines and chat spikes for linked sources
- 1.9: right-click menu; kick and youtube emotes and sender emotes in multichat
- 1.7–1.8: `/hschat` searches chat history, `/hslive` go-live status, `/hsinv` browses anyone's emotes, results are paged
- 1.5: richer `/hslogs`; the channel signal to heatsync is on by default, opt-out
- 1.4: emote picker, search across every provider, `/hshot`, `/hswhois`, auto-multichat
- 1.1: multichat — kick and youtube chat merged into twitch tabs
- 1.0: the flame on heatsync users, local emote blocks
- 0.9: websocket live sync, inline emote rendering, sender sets, threadlinks, moments and logs
- 0.4: refresh race fixed, auto-refresh, hardening
- 0.3.0: own emotes surface high-use first, search cache capped, parsing made defensive
- 0.2.0: tab-completes your own heatsync inventory first, then 7tv global by popularity
