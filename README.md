# Brewbound

An original first-person, multiplayer push-your-luck game for Roblox. Players sit at a round table in an alchemist's tower and pick one of three potion flasks each round. Every flask shows its **Chance** and **Toxicity** up front. Each drink fills your **Fizz Gauge**, and the last apprentice standing wins. Professor Rosie hosts.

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
