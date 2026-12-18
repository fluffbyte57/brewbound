# Brewbound 💜

![Brewbound banner](docs/images/brewbound_banner.webp)

**Brew. Battle. Win.** One table, three potions. How far will you push your luck?

Brewbound is an original first-person push-your-luck game for Roblox, set in a pink-lit alchemy lounge run by Professor Rosie. Each round three flasks appear, each with its own chance of success and its own toxicity. You get a few seconds to study the odds before the flasks spin and swap places, and then you pick blind. Remember which flask was which, drink, and watch your **Fizz Gauge**. A good sip earns points; a bad one fizzes you closer to a knockout.

<img src="docs/images/brewbound_icon.webp" alt="Brewbound icon" width="320" align="right">

### Ways to play
- **Rosie's Bar:** a one-on-one duel against Professor Rosie herself at her bar. There's one queue per server, and the whole lobby can watch.
- **Become Rosie:** take her place behind the bar, take on everyone in line, and get announced in every server.
- **Play vs Bots:** an instant match at a round table against bots that wear your Roblox friends' avatars.
- **Quick Play:** three round tables for up to six players. The last one standing wins.
- **Ranked:** fixed stats, no revives, Elo rating. It unlocks at level 5.
- **Private tables:** invite friends with a code (VIP Lab pass for custom rules).

### How it plays
- Every drink is shown in first person, from your own hands.
- Special potions shake things up: Antidote, Double, Mystery, Mirror.
- Level up from every match, earn Glimmer, and buy upgrades, hand skins and flask cosmetics.
- Claim daily rewards, chase three badges, and climb the leaderboard.

<br clear="right">

### Project status
- Roblox place: `124832289966584` (universe `10788735875`), saved via Team Create. Not published yet.
- Design and build plan: see `docs/BREWBOUND_BUILD_PLAN.md`.
- Placeholder IDs still to fill in: see `docs/PLACEHOLDERS_TODO.md`.

## Layout

`src/` mirrors the Studio DataModel. Every script in the place is exported here:

| Folder | What it holds |
|---|---|
| `src/ServerScriptService/Server` | Server services: rounds, tables, gauge, data, economy, monetization, lobby |
| `src/ReplicatedStorage/Shared` | Config (all tunables and product IDs), Remotes, Types, FlaskCatalog, CONTRACT (interface docs) |
| `src/StarterPlayer/StarterPlayerScripts/Client` | Client controllers: camera, selection, effects, spectate, UIs, shop |
| `src/Workspace/...`, `src/ServerStorage/HostNPC` | `SeatBootstrap` scripts inside the host NPC models |
| `src/*/SceneGeneration` | Roblox Assistant scene-generation helpers (generated, not hand-written) |

File suffixes follow the [Rojo](https://rojo.space) convention: `.server.luau` = Script, `.client.luau` = LocalScript, `.luau` = ModuleScript, and `Name/init.luau` = a ModuleScript that has child scripts.

## Syncing with Studio (Rojo)

`default.project.json` syncs the three main code folders: `Server`, `Shared` and `Client`. It uses `$ignoreUnknownInstances` so models, GUIs, flask meshes, animations and other non-script instances in Studio are left alone.

```
rojo serve
```

Then connect from the Rojo plugin in Studio.

The host NPC `SeatBootstrap` scripts and the SceneGeneration helpers are **backup copies only**. They live inside models that Rojo can't recreate, so edit them in Studio.

**Not in git:** models, GUIs, the room, lighting and other non-script instances. Those live only in the Roblox place and its version history.
