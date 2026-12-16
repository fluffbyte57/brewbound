# BREWBOUND — Build Plan

An original Roblox game: first-person, multiplayer, push-your-luck play at a round table. Each round brings 3 potion flasks, with their odds and strength shown up front. Players drink until someone tips over.

Status: planning only. The open Studio place (placeId 124832289966584) is empty, holding only a Baseplate and a SpawnLocation, and nothing has been built yet.

---

## 0. Decisions already made (and why)

| Decision | Choice | Reason |
|---|---|---|
| Copy vs original | **Original game in the same genre** | A 1:1 copy, or using fan uploads of another game's character, is IP infringement under Roblox rules even if renamed or credited ("Credited the original creator" is listed as *not* a defence: create.roblox.com/docs/production/publishing/ip-guidelines). The game would be a takedown risk on day one. |
| Theme | **Fantasy potions, not alcohol** | Roblox puts any "presence of alcohol" in the **Restricted (18+, ID-verified)** rating, which can only be published by an ID-verified 18+ creator. Health or strength potions are explicitly *not* counted as drugs. Potions keep the full mechanic and open the game to the whole Roblox audience. |
| Name | **Brewbound** (alternatives: *Flaskfall*, *Six Flask Table*) | |
| "ABV" | **Toxicity** (purple number) | |
| "Liver" | **Fizz Gauge**, shown as a glass vial on the HUD | |
| Host character | **Professor Quillby Mossbottom**: a small mushroom-capped alchemist with goggles, a patched lab coat and a pet newt "Fizz" on his shoulder. Nervous and excitable, he yells "FASCINATING!" at knockouts. Made with `generate_avatar`. | Original, non-suggestive, and ours to own and merchandise. |
| Paid randomness | **None.** Only deterministic Robux purchases. | Avoids the paid-random-item odds rules and gambling rules entirely. Players never stake anything bought with Robux. |

---

## 1. Core loop

**Table:** 1–6 players plus the host. Empty seats are filled by NPC apprentices: Cautious, Greedy and Balanced.

**Round (about 25 s):**
1. **Odds reveal (4 s).** The camera dollies from your seat toward the table centre. The host slides out 3 flasks, and each pops a card 0.6 s apart with a chime: **Chance %** on a green dial and **Toxicity** in purple.
2. **Pick (8 s).** All players pick at the same time and in secret. Several players can pick the same flask. On timeout you get the lowest-Toxicity flask.
3. **Drink reveal (about 2 s per player).** Reveals go clockwise from a "first seat" that moves one seat each round. The camera cuts to each drinker, then the result shows.
4. **Settle (3 s).** Points and gauges update, and knockouts play.

**Flask generation (server only):**
- `T = randint(6,35)`
- `C = clamp(95 − 1.8·T + randint(−10,10), 25, 92)`
- At least one flask per round has T ≤ 15.
- From round 6 on, every flask gets +3 T.

**Drinking a flask:**
- **Success (roll < C):** +T points, gauge +0.5·T.
- **Fail:** +0 points, gauge +Resistance·T (base 1.5), plus a light bad effect: blurred screen, −1 s pick timer, or flipped labels next round.

**Gauge:** −6 at the end of each round. Reaching the cap or above knocks you out: puffball/frog animation, then spectate.

**Special flasks** (15% chance per slot, at most 1 per round):
- **Antidote:** gauge −20, +5 points.
- **Mystery:** odds hidden until drunk; pays ×1.5. Free gameplay only, never sold.
- **Double:** ×2 points on success, ×2 gauge on fail.
- **Mirror:** swaps your gauge with the player on your left.

**Skips:** 2 per match. A skip gives +0 points and gauge −3.

**Match:**
- 10 rounds (about 4–5 min). Highest points wins.
- Knocked-out players keep ×0.75 of their points.
- If only one player is left standing, they get +25 and the match ends.

**The displayed Chance always equals the real server roll**, including any upgrade bonus. Odds are disclosed by design.

---

## 2. Progression

**Currency: Glimmer.**
- Joining a match: 10
- Scoring: +1 per 5 points
- 1st / 2nd / 3rd place: +30 / +15 / +8
- Solo mode pays 50%.

**Upgrade tracks** (Casual tables only; cost per level is the same for every track):

| Lvl | Gauge Cap | Resistance | Insight | Steady Hand* | Cost |
|---|---|---|---|---|---|
| 0 | 100 | 1.50 | — | 0 | — |
| 1 | 110 | 1.47 | — | 0 | 50 |
| 2 | 120 | 1.44 | peek 1 Mystery | 0 | 90 |
| 3 | 130 | 1.41 | ″ | 1 | 150 |
| 4 | 140 | 1.38 | see next special slot | 1 | 230 |
| 5 | 150 | 1.35 | ″ | 1 | 340 |
| 6 | 158 | 1.32 | peek 2 Mysteries | 1 | 480 |
| 7 | 166 | 1.29 | ″ | 2 | 650 |
| 8 | 174 | 1.26 | see one opponent's gauge | 2 | 860 |
| 9 | 182 | 1.23 | ″ | 2 | 1,100 |
| 10 | 190 | 1.20 | +1 s pick timer | 3 | 1,400 |

\* **Steady Hand** gives +8% Chance on one chosen flask, a set number of uses per match. The boosted % is shown before you commit. It replaces the designer's "Lucky Reroll": a reroll gives a random result, and because Glimmer can be bought with Robux, Roblox's paid-random-item rules would apply.

**Daily login (7-day loop):**
- Day 1: 25 Glimmer
- Day 2: 40 Glimmer
- Day 3: 1 Revive Token
- Day 4: 60 Glimmer
- Day 5: a flask skin
- Day 6: 80 Glimmer
- Day 7: 150 Glimmer plus a host hat
- Missing a day steps you back one day; it does not reset the streak.

---

## 3. Monetization (all deterministic)

**Game passes:**

| Pass | R$ | Effect |
|---|---|---|
| Big Belly Vial | 199 | +20 Gauge Cap (Casual only) |
| Glimmer ×2 | 249 | |
| VIP Lab | 299 | Host private tables with custom rules (6/10/15 rounds, specials on or off), gold name, VIP lounge |
| Host Voice Pack | 99 | Cosmetic quips |

**Developer products:**

| Product | R$ | Notes |
|---|---|---|
| Revive | 25 | At most 1 per match; you return at 60% gauge; Casual only |
| Revive ×5 | 99 | |
| Glimmer 500 / 1,500 / 5,000 | 49 / 129 / 349 | |
| Cosmetics | 35–150 | Flask skins, knockout animations, seat thrones, newt colours |

**Fairness rules:**
- **Ranked** tables use fixed stats for everyone: cap 120, resistance 1.40, no revives, no upgrades.
- The revive prompt appears only after the knockout animation, can be dismissed in one click, and has no countdown pressure.

---

## 4. Multiplayer

**Universe:** a **Lobby place** (courtyard hub with 6 physical tables, shop, upgrades, 3D leaderboard) plus a **Match place** (up to 4 tables per reserved server).

**Queues:**
- **Quick Play** (Casual)
- **Ranked:** level 5+, Elo starting at 1000 with K = 24
- **Solo** against bots
- **Private party table:** a 5-character code or Roblox Party invite; bots fill empty seats.

**Match start:** when the table is full, or 15 s after the 2nd player sits. The party moves together through `Player.PartyId` and `SocialService:GetPlayersByPartyId`, then one `TeleportService:TeleportAsync` call with `TeleportOptions.ReservedServerId`.

**Spectating:**
- Switch between living players' first-person views or a host-cam overview.
- Send floating emoji reactions.
- 1 Cheer per round gives a living player +1 s on the timer.

**Rematch:** a 10 s vote at the end. The majority stays at the table; the rest go back to the lobby.

**Dev fallback:** with the `SINGLE_PLACE` flag, tables run inside the lobby, because teleports can't be tested in Studio. All building and testing happens in this mode.

---

## 5. Technical architecture

**ReplicatedStorage/Shared:**
- `Config`: every tunable value and every product or pass ID, with placeholders set to 0.
- `Remotes`
- `Types`
- `FlaskCatalog`
- `InputContexts/TableContext`: actions SelectPrev, SelectNext, Drink, Skip, UseSteadyHand. Each has bindings for keyboard, gamepad and a touch button.

**ServerScriptService/Server:**
- `Main`
- `TableService`
- `RoundStateMachine`
- `FlaskRng`: a server-side `Random.new()` for each table.
- `GaugeService`
- `NpcHost`
- `BotBrain`
- `DataService`: session-locked `UpdateAsync` and autosave every 60 s.
- `CurrencyService`: the only code that writes Glimmer.
- `UpgradeService`
- `MonetizationService`: one idempotent `ProcessReceipt`, with PurchaseId recorded in the same write as the grant.
- `RemoteGuard`
- `LobbyQueue`
- `Analytics`

**StarterPlayerScripts/Client:**
- `ClientMain`
- `CameraController`: Scriptable seat camera limited to ±70° yaw and ±35° pitch; TweenService pans for reveal, push-in and drinker cuts.
- `SelectionController`: Input Action System, with `ViewportPointToRay` for mouse hover.
- `TableUIController`
- `EffectsController`: blur, colour and sway scaled to the gauge; Audio API (`AudioPlayer` → `Wire` → output).
- `SpectateController`
- `ShopController`

**StarterGui:** HUD (Fizz Gauge, Glimmer), TableGui (odds cards, timer), KnockoutGui (revive, spectate), ShopGui, LobbyGui, ResultsGui, SettingsGui.

**Round states:**
- Flow: `Waiting → Intro → Reveal → Picking → DrinkReveal → Settle → (next | GameOver)`.
- Gameplay starts only once every player's `player.Presence == Connected`.
- Timers use server `time()`.

**Remotes:**

| Direction | Remotes |
|---|---|
| Server → client | `TableState(tableId,state,endsAt)`, `FlasksRevealed(tableId,{id,kind,chance,toxicity}[3])`, `DrinkResult(tableId,userId,flaskId,success,pointsDelta,gauge,cap,knockedOut,effect)`, `ProfileSync(...)` |
| Client → server | `ChooseFlask(flaskId)`, `UseSkip()`, `UseSteadyHand(flaskId)`, `RequestRevive()`, `BuyUpgrade(trackId)`, `CreatePrivateTable(opts)`, `JoinByCode(code)` |

**RemoteGuard** checks types and ranges, that the sender is seated at that table, that the state is `Picking`, that the player hasn't already picked, and 5 calls/s at most.

**Data:**
- Key `User_<UserId>` in store `Profiles_v1`, saved with `{UserId}` as the userIds argument.
- Schema: `{v, glimmer, upgrades{cap,resist,insight,steady}, revives, cosmetics, daily{day,lastClaim}, ranked{elo}, stats{...}, processedReceipts(last 50), lock{jobId,ts}}`

---

## 6. Swarm build plan (5 agents)

**Phase 0: Lead agent (alone, about 1 session).**
- Set up the folders, `Config`, `Remotes`, `Types`, `FlaskCatalog`, InputContexts and stubs for every module.
- Build the round-table room: a stone rune table from `generate_procedural_model`/`generate_mesh`, a candle-lit tower from `generate_scene`, a `TableTemplate` with Seat1–6, HostSeat, FlaskSpawns ×3 and CamPoints.
- Generate Professor Mossbottom with `generate_avatar` + `auto_setup_avatar`, plus idle, flask-slide and gasp animations with `generate_animation`.
- Write `CONTRACT.md` as a ModuleScript comment: the remote payloads and Config keys.
- **Done when:** a play test runs with 0 console errors, and then `save_place`.

**Phase 1: five agents in parallel.** Each agent edits only the scripts it owns; anything shared changes only through the Lead.

| Agent | Owns | Done when (via `start_stop_play` + `get_console_output` + `screen_capture`) |
|---|---|---|
| A: Gameplay | RoundStateMachine, FlaskRng, GaugeService, NpcHost, BotBrain, TableService, RemoteGuard | A solo play test against 3 bots finishes 10 rounds. A forged or out-of-phase `ChooseFlask` is rejected. A knockout fires. The displayed chance matches the roll in 1,000 simulated rolls. |
| B: Data/Economy | DataService, CurrencyService, UpgradeService, daily rewards, Analytics | A profile survives a restart. The lock clears on leave. Upgrade costs match the table above. |
| C: Monetization | MonetizationService, ShopController, ShopGui | A duplicate PurchaseId doesn't grant twice (unit test). Placeholder IDs warn once and don't error. Ranked ignores passes. |
| D: Client feel | CameraController, SelectionController, EffectsController, SpectateController | Reveal, push-in and drinker cuts play smoothly. Mouse, keyboard, gamepad and touch can all pick. Effects scale with the gauge. Spectate cycles. |
| E: UI + Lobby | All other GUIs, TableUIController, LobbyQueue (single-place mode), private codes, leaderboard board | Every screen binds to its remotes. Device Simulator check on phone, tablet and desktop. |

**Phase 2: Lead integration.**
- Play tests with 2–4 clients, plus a network simulator latency pass.
- Check that clients cannot change their gauge or Glimmer.
- Polish: sound effects, the knockout replay with the "FASCINATING!" caption, badges.
- `save_place` after every green phase.

---

## 7. What needs you (once, at the end): about 15 minutes of clicks

Everything above runs without you. These steps can only be done by the account owner, so they're collected into one checklist for when you're back:

1. **File → Publish to Roblox**: create the Lobby place, then add the Match place to the universe.
2. Game Settings → Security → **Enable Studio Access to API Services** (DataStores). Until then, agents test with a mock store.
3. In Properties, set `Workspace.PlayerScriptsUseInputActionSystem = Enabled` (and optionally `AuthorityMode = Server`).
4. **Creator Hub:** create the 4 game passes and the dev products, then paste their IDs into `Config.Products` / `Config.Passes`. Agents could create them through Open Cloud, but they can't be deleted, so this needs your go-ahead first.
5. Fill in the **Content Maturity questionnaire**. With potions, no gambling and no paid random items, the answers should be "No", which should give a Minimal or Mild rating.
6. Register the leaderboard OrderedDataStore and the data-deletion key template.
7. Optional: run Party Simulator and Player Emulator tests, and set the experience to Public.

---

## 8. Launch hooks
- 4–5 minute matches with instant rematch.
- Slow-motion knockout replay framed for clips and Shorts.
- Daily challenge seed (everyone plays the same 10 rounds).
- Leaderboards: Most Points, Longest Streak, Biggest Gulp, Ranked.
- Badges: First KO, Iron Belly, Daredevil (5 Double flasks in one match).
- Friend-in-party +20% Glimmer.
- A new special flask every 2–4 weeks.

---

## Build status (Phase 2 integration, 2026-12-16)

Place saved to Roblox (Team Create, version 20). Not published; all product/pass/badge/place IDs are still 0.

### Integration fixes made
1. `Config.DetectDataStoreAccess` now tests a write (`UpdateAsync("__probe")`). DataService's "Access forbidden" fallback to the mock store is unchanged. In this Studio session writes succeeded, so the real store was used (`mockDataStore=false`).
2. LobbyQueue is now the only owner of `JoinQueue`, `CreatePrivateTable` and `JoinByCode`. TableService no longer binds `JoinQueue`; LobbyQueue hands off to `TableService.JoinQueue` / `SeatPlayer` / `ReserveTable`.
3. One shared rule for player level: `Config.LevelFromUpgrades` (sum of upgrade levels across tracks) and `Config.IsRankedUnlocked` (level >= 5). TableService (via `TableService.RankedAllowed`), LobbyQueue and LobbyUIController all use it.
4. The leaderboard board now reads `DataService.GetTop("MostPoints")`. Scores are submitted at GameOver through `RoundStateMachine -> DataService.RecordMatchStats -> SubmitScore`. Until the store has entries, the board shows the best scores from this server.
5. `TableContext.Sink = true` is now saved on the instance. All sound IDs moved to `Config.Audio` {Effects, UI}. `Config.AudioId` returns nil for an empty ID, so nothing plays and no error is raised.
6. Bot bodies: an apprentice NPC was generated (`ServerStorage.ApprenticeNPC`). `NpcHost.SpawnBotBody` and `RemoveBotBody` seat a posed copy in each bot seat with a robe tint and hat in that seat's colour. Each bot's name shows through `Humanoid.DisplayName`, and a knocked-out bot slumps back. TableService spawns the bodies when a match starts or a rematch begins, and removes them along with the bots.
7. Extra tables now get a clone of `Workspace.Room`, named `Room_<TableId>`.
8. Added section 8 of CONTRACT with every API and attribute added in Phase 2.

### Problems found in play tests and fixed
- The seat camera was inside the player's own head, so the screen showed only the avatar's hair or hat. CameraController now hides, on the local client only, whichever body the camera is inside: your own, a spectated player's or a bot's.
- The camera stayed on the default view at newly cloned tables. CameraController now retries until the table has replicated or streamed in.
- The host's speech bubble showed raw keys such as "Picking_1". TableUIController now uses the text sent as HostQuip's 3rd argument.
- The revive offer could open during someone else's knockout replay. It now opens only after your own replay ends.
- Layout overlaps fixed: the floating ShopGui button is hidden (the HUD Shop button opens the shop), the host bubble and toasts moved below the HUD buttons, the timer bar moved above the cards, odds cards are hidden during DrinkReveal and Settle so the face shots are visible, and the daily-reward popup closes when you sit down.
- Added `Server.DevHooks`, a Studio-only BindableFunction (`ServerStorage.BrewDevHook`: SetGauge, TimeScale, State) used for testing. It does nothing on live servers.

### Works (checked in solo play tests)
- Solo against 3 bots, all 10 rounds: Intro, Reveal (flasks slide in, odds cards), Picking (mouse picks), DrinkReveal (cuts to each drinker's face, bots included), Settle and GameOver with the results screen.
- Glimmer awarded (+6 for a solo match). Ranked is blocked at level 0 (`RankedLocked`).
- Knockout: banner, "FASCINATING!" replay, revive offer (the placeholder ID shows "Coming soon" with no error), spectating with the bar, Cheer and emojis.
- Rematch vote, after which the bots reappear. Leaving during a match, and Quick Play (Casual), which starts with bots after the solo fallback delay.
- Private table code created. An extra table at x=120 is cloned with a decorated room and runs a full match.
- The leaderboard board shows "Total points, all servers" from DataService.
- No errors or warnings from our scripts on server or client. The only warning is MonetizationService's notice about placeholder IDs.

### Not tested
- A 2-player test. This MCP toolset has only one play client, so `JoinByCode` from a second player, party grouping and real head-to-head matches are untested.
- Teleports (`SINGLE_PLACE=false`), MemoryStore private codes and the reserved-server flow.
- Real purchases, ProcessReceipt and pass ownership (all IDs are 0), plus badges.
- Long-running DataStore behaviour: session locking across servers, shutdown saves, and Elo between two humans.
- The daily reward claim was not clicked through (the popup appears).
- The gamepad and touch layouts were only checked by eye on a narrow viewport.

### Known issues
- On very narrow portrait screens the spectate bar is cut off at the edges, because the UI AutoScale has a minimum of 0.5. Landscape layouts fit.
- The output log is flooded with engine `ContentId ... No asset content representation` lines for the generated meshes, plus one asset-type mismatch (203785492) that couldn't be traced to the place. These are engine messages, not from our scripts.
- The bot pose is set by fixed joint angles (no sit animation). It looks right from the seat camera.
- The Creator Store sound IDs in `Config.Audio` are unverified, and Fail, Fascinating, Select and Confirm are empty, so those sounds are silent.
- The leaderboard's MostPoints value is total points across all matches; the session fallback shows the best single match.
