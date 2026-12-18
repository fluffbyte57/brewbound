# SPEC: "Become Rosie" (499 R$) + lobby rework — Brewbound
Studio dd42ba0b-901c-4bc8-857a-44ce0d9ed71a. Coders: World / Server / Client (section 6). Verified against current code (TableService, RoundStateMachine (RSM), NpcHost, GaugeService, RosieQueueService, LobbyQueue, MonetizationService, CameraController, TableUIController). Hard rules from COMMON_BRIEF/BRIEF_QUEUE apply (playtest lock, no save, no git).

## 1. Decisions

**D1 One human Rosie per server**, new server module `BecomeRosieService` (auto-loaded). State per server: `holder = {player, barId, body, sinceClock, state="Arming"|"Active"}`; every transition runs through one serial FIFO job queue (mutex) so two buyers seconds apart never interleave.

**D2 Bar.** Prefer `RosieBar1`; if it is busy (match running or a call pending) and `RosieBar2` is idle, use Bar2; else Bar1 and wait. Other bar keeps NPC Rosie. Shared queue unchanged: a free bar pops the head; the bar with the human Rosie is just another bar. No "wait for player-Rosie" preference (adds queue complexity, zero value). Only valid bars count; if `#bars()==0` human Rosie is disabled (Prompt says "Rosie's bar isn't open").

**D3 Running match at activation:** never interrupted. Buyer enters `Arming`: bar gets `tbl.hostPending=player` so RosieQueueService stops *calling new people* to it (`barFree` false), current call/match finishes, then morph+announce happen (announcement is truthful: sent at morph time). Buyer gets Notify + `RosieStatus{state="Waiting"}` ("Rosie is finishing a match, ~Ns"); their normal avatar stays free in the lobby meanwhile. ARM_WAIT_MAX 420 s -> cancel, refund token, Notify.

**D4 Previous human Rosie when someone else buys:** latest wins. If the old holder is `Active`: `Reset(old,"displaced")` immediately (they get Notify "Someone else became Rosie"); NPC Rosie takes the seat in place mid-match (no restart), new buyer arms as in D3 on the same bar. If the old holder is only `Arming`: cancelled, token **refunded** (saved, usable from Shop). Active displacement consumes the token (they had their turn).

**D5 Human Rosie = a real participant, NOT a bot.** Seat 2, `userId = player.UserId`, `isBot=false`, new flag `p.isHostPlayer=true` (NPC keeps `isHostBot`), `p.displayName="Rosie"`. Created once at activation (not per match) so `tbl.seats[2]` persists; `seatOf[player]=p`; `GaugeService.Register`. Player attributes `TableId=<bar>`, `SeatIndex=2`, `IsHostRosie=true` are set persistently => CameraController/Selection/HUD/Hands already work (they key off these attributes and `CamPoints.Seat2`). Seatsinfo gains `isHost=true` for NPC and human host seat. Server helper `GaugeService.IsHostSeat(p)= p.isHostBot or p.isHostPlayer`.

**D6 Body/morph (decision: Option A, replace Player.Character).** `BuildBody`: clone `ServerStorage.HostNPC` (R6; R15 users are fine, it is a replacement character), destroy `SeatBootstrap`, run the shared `NpcHost.PrepareBarBody(model, bar)` (extracted from `SpawnBarHost`: standing Motor6D pose, WalkSpeed/JumpHeight 0, AutoRotate off, CanCollide/CanTouch off, HumanoidRootPart anchored at `HostMark`), then: `Name=player.Name`, `Humanoid.DisplayName="Rosie ("..player.DisplayName..")"`, `DisplayDistanceType=Viewer`, `BreakJointsOnDeath=false`, `body.Parent=workspace`; `player:RequestStreamAroundAsync(HostMark)`; `player:UnequipTools`; `player.Character=body`; destroy old character; destroy bar's NPC `Host`; `NpcHost.SetHostBody(tbl, body)` (Setup uses `tbl.hostBody` before `FindFirstChild("Host")`, so HostDrink/HostKnockout/idle loop/ResetPose animate the player's body). **Undo** = `player:LoadCharacterAsync()` (current API; spawns at SpawnLocation, rebuilds avatar, accessories, tools reset) inside pcall, guarded by `player.Parent`; then `NpcHost.SetHostBody(tbl,nil)` => `SpawnBarHost(bar)`+`Setup`. Docs note LoadCharacterAsync clears PlayerGui: every ScreenGui must keep `ResetOnSpawn=false` (all current ones do; new GUI too). Character respawn/death while Rosie: `CharacterAdded` with an active holder and `char ~= body` => re-run morph (max `REMORPH_MAX=3`/session, then Reset("died")); our own swap sets `holder.applying` to ignore its CharacterAdded. Client disables the Reset-character button while `IsHostRosie`.

**D7 Position/controls:** Rosie is locked at `HostMark` (anchored, WalkSpeed 0, no jump); first person from `CamPoints.Seat2`; HandsController viewmodel from the R6 body arms (no Shirt => existing dark-sleeve fallback). Controls = normal picking (A/D, click, Space, Skip; Steady 0, Skips 2). Flask slots are numbered from the challenger's left, so for `SeatIndex==2 && Layout=="Bar"` SelectionController swaps Prev/Next. Only exit: "Stop being Rosie". No challenger => idle at the bar, chip shows "Waiting for a challenger (N in queue)".

**D8 Stats/rewards:** Rosie-human gets **no** XP/Glimmer/stats/badges/leaderboard/ranked (anti-collusion; excluded everywhere `not p.isBot` is used for rewards). No upgrades/passes effect: base cap 100, resistance 1.5. No revives (CanRevive -> "HostNoRevive"). Challenger rewards identical to NPC-Rosie bar matches. KO of human Rosie: normal KO flow, challenger wins; no revive offer, no spectate.

**D9 AFK:** `p.timeoutStreak` increments when Rosie's pick auto-fires (timedOut), resets on a real pick; at `AFK_TIMEOUT_STREAK=3` => `Reset("afk")` (NPC takes over; no refund). Idle >`IDLE_RESET_SECONDS=900` with empty queue and no match started => `Reset("idle")` **with token refund**. Stop/left/displaced/died: no refund.

**D10 Reset triggers** (all call idempotent `Reset(player, reason)`): `stop` (button, server requires `("Stop", true)`), `left` (PlayerRemoving), `displaced`, `afk`, `idle`, `died`, `shutdown` (BindToClose: just clear state, token already saved). Reset order: (1) bar seat: if match running convert participant in place to NPC (`player=nil,isHostPlayer=nil,isBot=true,isHostBot=true,userId=-2,displayName=Config.Solo.OPPONENT_NAME,personality=Config.Solo.OPPONENT_PERSONALITY`, keep gauge/points/KO/skips; if state=="Picking" and not hasPicked schedule `BotBrain.Decide`), else delete participant; `GaugeService.Unregister`, `seatOf[player]=nil`; (2) NpcHost body swap back (re-apply `HostKnockout` pose if `p.knockedOut`); (3) player side if still present: `clearPlayerAttrs`, `IsHostRosie=nil`, LoadCharacterAsync; (4) clear `hostPending`, workspace/bar attributes, `RosieQueueService.Refresh()` (markDirty+pump); (5) `RosieStatus{state="Idle",reason}` to that player.

**D11 Queue interplay:** activation removes the buyer from the Rosie queue/calls (`RosieQueueService.Leave`). A Rosie cannot `Join` queue / JoinQueue / CreatePrivateTable / JoinByCode / SeatPlayer / LeaveTable (all return `err="YouAreRosie"`; LeaveTable also toasts "Use Stop being Rosie"). `TableService.LeaveTable` called internally on a host (PlayerRemoving order is not guaranteed) must route to `Reset` semantics, never to normal leave.

## 2. Purchase flow & receipts
- `Config.Products.BecomeRosie = {id=0 (Lead fills after Creator Hub; 0 => "Coming soon"), price=499, becomeRosie=true}`.
- Client never prompts directly: `BecomeRosie:InvokeServer("Prompt")`. Server allows only if lobby (`TableId==""`), char alive, not Active/Arming, bars valid; then `MonetizationService.PromptProduct(player,"BecomeRosie")`. Entry points: Shop > Items card, QueueGui button "Become Rosie R$499". Never while seated.
- `ProcessReceipt`: `applyGrant` adds `profile.rosiePending += 1` in the same Update as the receipt id (idempotent via processedReceipts), SaveNow, then `BecomeRosieService.OnPurchase(player)` (task.spawn). Buyer not in server => existing `NotProcessedYet` => Roblox redelivers on rejoin (never lost).
- `OnPurchase`: if lobby-free -> Activate now (consume 1 pending atomically via `DataService.Update` *just before* morph; morph failure => refund +1 and Reset). If seated/in match/dead => stays pending; BecomeRosieService watches `TableId` attribute and activates when it becomes "" (same session). Pending found on a **new session** is not auto-applied: Notify "Your Become Rosie is ready" + Shop button "Use now" (`BecomeRosie:InvokeServer("Activate")`).
- Already Active/Arming when a receipt lands: token stored (`rosiePending`), toast "Saved for later". Server shutdown: token already saved, nothing lost.
- DataService: `rosiePending` default 0 (nil-safe), `ProfileView.rosie={pending}`.

## 3. Global announcement
- Topic `Config.HumanRosie.ANNOUNCE_TOPIC="BB_RosieAnnounce"`; payload `{v=1,u=userId,n=displayName(<=40 chars, control chars stripped),j=game.JobId,t=os.time()}` (<<1 kB). Limits (docs): 1 kB/msg, 600+240*players msgs/min per server — we send <=1 per morph, plus global throttle 1 per 5 s per server.
- Sent right after successful morph: local server fires `RosieAnnounce` to all clients **immediately** (does not depend on MessagingService); then `task.spawn` PublishAsync in pcall, 3 tries (1/2/4 s backoff). `SubscribeAsync` started in `task.spawn` from `Start()` (retry loop, never yields Start). Subscriber ignores `j==game.JobId`, validates types/lengths and `|os.time()-t|<=300`, then `RosieAnnounce:FireAllClients`. Delivery best-effort; Studio publish may fail/unavailable => local banner still works; warn once.
- No TextService: only Player.DisplayName (platform-moderated) + our fixed template are shown; no user-typed text anywhere. (If a free-text field is ever added: server `TextService:FilterStringAsync`+`GetNonChatStringForBroadcastAsync`, 1/min.)
- Client banner `BecomeRosieUIController`: big top-centre card at y~0.2 (below the versus strip), "<Name> became Rosie!" + "Beat her at the bar", pink glow, 5 s, FIFO queue (max 4 shown, extras collapse to "+N more"), non-interactive, shown also while seated; self variant "You are Rosie!"; ReducedMotion = fade only; Theme styling, UIScale for phones, nothing in top-left 60x60.

## 4. Lobby
- **Size:** footprint 160x120: x[-80,80], z[-80,40] (old room was +-40; door/spawn side z=+40 unchanged; keep Door, SpawnLocation (0,0.2,30), floor top y=0, ceiling height/beams/pink-black palette). Extend floor, walls, ceiling, window/decor; mirror AlchemistStudy shelves/candles into the new wings. Bars stay at x=+-23,z=0 (do not move/rename `RosieBars.*`, QueueLane); LeaderboardBoard stays unless it collides.
- **3 Quick Play round tables** in a northern row (z=-45): `Table1` (0,-45), `Table2` (-50,-45), `Table3` (50,-45); each a clone of `ServerStorage.TableTemplate` (no Host), attributes `TableId`=name, `Mode="Casual"`, parent `Workspace.Tables`; >=24 studs clear aisle between tables; floor decal/neon sign "QUICK PLAY 1/2/3". Move Table1 via PivotTo (attachments move with it). Centre of the room is now free for the bar crowd.
- **No host NPC at round tables:** delete `Table1.Host`; `TableService.CreateTable` stops cloning HostNPC (gate `Config.RoundTables.HOST_NPC=false`). Code paths: `NpcHost.Setup` (returns early without Host => must still destroy `PreviewFlasks` first); `Gasp/play` already no-op without host entry (verify); `NpcHost.Quip` returns early when no host body (`tbl.layout~="Bar"` and no Host) so no HostQuip is sent; `SpawnFlasks` start CFrame = `goal*CFrame.new(0,-1.5,0)` (rise out of the table) when no `HostSlideStart` host; `SpectateController.ShowHost` / `CamPoints.Host` => falls back to Overview when table has no Host (client check `tableModel:FindFirstChild("Host")`); `HostLighting` folder may stay. TableUIController quip line simply never shows at round tables.
- **LobbyQueue cloning stops:** `Config.Queue.TABLES_PER_MATCH_SERVER=3`, `LOBBY_TABLES=3` => `createExtraTable()` returns nil (no Room_ clones at x=120n). All tables busy => existing `TablesBusy`; client toast "All Quick Play tables are busy".

## 5. Contract (Server <-> Client)
Config: `Products.BecomeRosie`; `Config.HumanRosie={ENABLED=true, PREFERRED_BAR="RosieBar1", ANNOUNCE_TOPIC, BANNER_SECONDS=5, AFK_TIMEOUT_STREAK=3, IDLE_RESET_SECONDS=900, ARM_WAIT_MAX=420, REMORPH_MAX=3, NAME_FORMAT="Rosie (%s)"}`; `Config.RoundTables={HOST_NPC=false}`.
Remotes (Shared.Remotes, RemoteGuard-limited): `BecomeRosie` RemoteFunction(action "Get"|"Prompt"|"Activate"|"Stop", confirm?) -> Result{data={isRosie, state="Idle"|"Waiting"|"Active", barId?, pending:number, waitSeconds?}}; `RosieAnnounce` RemoteEvent(payload{userId,displayName}) to all; `RosieStatus` RemoteEvent(status{state, barId?, reason?("stop"|"left"|"displaced"|"afk"|"idle"|"died"), waitSeconds?}) to that player.
Attributes: Player `IsHostRosie`(bool), `HostWaiting`(bool), `RosiePending`(number); bar model `HostUserId`, `HostName`; Workspace `HumanRosieUserId` (0 none). TableState `info.seats[i].isHost` (true for NPC and human Rosie); clients name host seats "Rosie" by `isHost` (fallback `isBot and userId==-2`) and use `isHost` instead of `userId<0` (TableUIController lines ~118,140,1200,1271). QueueState gains `hosts={[barId]={userId,displayName}}` and `playing[i].hostName`.
**DevHooks** (`BrewDevHook:Invoke("BR", ...)`, Studio only): `"Receipt",userId` (= MonReceipt BecomeRosie); `"Activate",userId`; `"Stop",userId`; `"State"` -> {holder, bars, pending}; `"FakeChallenger",barId` (bot participant on Seat1, `tbl.allowBotsOnly=true`, starts a full match via `TableService._devStartMatch`); `"OtherBuyer",fakeUserId,name` (runs the displace path against a fake holder without a Player: NPC body renamed, announcement, status); `"SimLeave",userId` (Reset "left"); `"KillBody",userId` (Humanoid.Health=0); `"Announce",name` (local+Messaging test). Also `TimeScale` hook for AFK tests (sit idle 3 rounds).

## 6. Ownership (exact files)
- **World:** Workspace.Room (+ Structure, AlchemistStudy, Candles, Lighting), Workspace.Tables (Table1 move, delete Table1.Host, add Table2/Table3), Workspace.LeaderboardBoard/SpawnLocation positions, ServerStorage.TableTemplate (verify no Host). Not: RosieBars internals, scripts.
- **Server:** Server.TableService, RoundStateMachine, NpcHost, GaugeService, RosieQueueService, LobbyQueue, MonetizationService, DataService, LevelService, BadgeAwards, DevHooks, new Server.BecomeRosieService; Shared.Config, Remotes, CONTRACT (section 8 paragraph), Types.
- **Client:** Client.CameraController, SelectionController, TableUIController (+UIUtil read-only), HandsController, KnockoutUIController, SpectateController, QueueUIController, ShopController, LobbyUIController, new BecomeRosieUIController, StarterGui.BecomeRosieGui (ResetOnSpawn=false).

Server patch list (every `not p.isBot` that means "human"): TableService `humans()`, hookCharacter (skip host), SeatPlayer guard, removeBots (keep host), post-match loops; RSM `humansPresent`, rematch vote wait + yes/no count, `awardAndRecord` (matchPlayers + per-standing), `BuildStandings` glimmer=0 for host, `seatsInfo` isHost, `runPicking` (host player: no BotBrain; timeout sets `timedOut`+streak), `barDrinkFx`/`resolveDrinker` use `IsHostSeat` (HostDrink for human host with `PickedBy=p.userId`); GaugeService `SetupForMatch` (no UpgradeService for host), `Sync` mirror to Seat2 for host seats, `CanRevive`; RosieQueueService `barHuman`, `barFree`(+hostPending), `playing`, Join guard; GetAudience includes Rosie (needs TableState/DrinkResult) but `NpcHost.Quip` skips her.

## 7. Edge-case checklist (expected behaviour)
1. Buy in lobby, bar idle -> morph <3 s, announcement everywhere, queue pops head onto Bar1 vs Rosie-player.
2. Buy while Bar1 mid-match -> Arming, match finishes with NPC, then morph; head not called to Bar1 meanwhile.
3. Both bars busy -> waits on Bar1; if Bar2 idle -> uses Bar2.
4. Buy while seated at table/bar (as challenger) -> token pending, activates when TableId=="".
5. Buy while dead/respawning -> waits for live character.
6. Buyer is queued -> removed from queue, positions shift, QueueState updates.
7. Buyer currently "called" (5 s) -> call cancelled, no stool seating attempt.
8. Receipt delivered twice -> one token (processedReceipts).
9. Buyer left before grant -> NotProcessedYet; token granted next join, "Use now" button, no auto-apply.
10. Prompt while already Rosie/Arming -> refused with toast; stray receipt -> token saved.
11. Two buyers 2 s apart -> serialized; first Active is displaced (NPC takes seat mid-match), second Arms; first sees displaced message; if first only Arming -> refund.
12. Displaced Rosie mid-Picking -> NPC decides within the round (no stall), no duplicate pick.
13. Displaced Rosie mid-DrinkReveal -> body swaps, no double drink, results consistent.
14. Rosie leaves server mid-match -> NPC takeover, match continues, no error, character not left behind.
15. Challenger leaves mid-match vs Rosie -> match aborts, Rosie stays, next call proceeds.
16. Rosie presses Stop -> confirm dialog; server rejects without `confirm=true`; avatar restored at lobby spawn with accessories; NPC back; queue pumps.
17. Rosie fires LeaveTable remote / old leave "x" -> refused, hint toast.
18. Rosie hits Reset Character -> button disabled; if forced, re-morph (<=3) else Reset("died").
19. Rosie falls/killed (Health 0) -> re-morph path; no half-state (old Humanoid listeners cleaned).
20. R15 / R6 / rthro / big accessories avatar -> always R6 Rosie body; undo restores original avatar.
21. 3 consecutive timed-out picks -> auto Reset with message, no refund; one real pick resets streak.
22. Idle 15 min, empty queue -> Reset + refund.
23. KO of Rosie-human (own drink or Mirror) -> slump anim on body, challenger wins, no revive offer, no spectate, no XP/Glimmer/badge for Rosie.
24. Challenger KO -> Rosie body reacts normally, results card for challenger only gives rewards.
25. Rematch vote: host never counted/blocks; empty queue = rematch allowed, queue non-empty = challenger leaves (NoRematch) and Rosie stays.
26. Rosie tries JoinQueue/RosieQueue Join/CreatePrivate/JoinByCode/SeatPlayer -> `YouAreRosie`.
27. Server shutdown while Active/Arming -> no errors in BindToClose; pending token persisted.
28. MessagingService fails/nil/throttled -> local banner still shown, no throw, one warn; own JobId echo ignored (no double banner).
29. Malformed/oversized/stale announce payload from another server -> dropped.
30. 5 announcements in 10 s -> queued banner, max 4 shown + "+N more", throttle respected.
31. Banner while seated mid-match -> visible, does not cover versus strip/flasks/Drink button; phone viewport readable.
32. New player joins mid-Rosie -> sees body, nametag "Rosie (Name)", QueueState shows host; no announcement replay.
33. Camera/hands for Rosie: seat-2 first person at HostMark height, flasks visible, A/D map to visual left/right, hand drink anim works, body hidden locally.
34. Challenger sees Rosie body drink (HostDrink on player body; check no jitter from client network ownership), flask hides, quips use "Rosie".
35. Round tables: no host model/quips, flasks rise from table, PreviewFlasks gone, spectate overview fallback works at Table1-3.
36. Lobby: 3 tables sit/start/Casual+Ranked+Bots work; all busy => "TablesBusy" toast; no Room_ clones created; nothing overlaps bars; spawn/door OK; streaming fine.
37. Queue shown to Rosie (chip with N waiting); QueueGui otherwise hidden while Rosie.
38. Placeholder product id 0 -> "Coming soon", DevHooks "Receipt" still tests the whole path.
39. Humanoid state: Rosie cannot move/jump/emote away; Bar2 NPC Rosie unaffected; ResetPose after every match.
40. Reset when no CharacterAdded fires (LoadCharacterAsync errors) -> pcall, retry once, else kick-free fallback: set Character nil and rely on auto respawn; state still cleared.

---
## LEAD OVERRIDES (binding; supersede anything above that conflicts)
1. Product id is real: `Config.Products.BecomeRosie = { id = 3747649366, price = 499 }`.
2. Tables: the 3 lobby round tables (Table1..3) are the Quick Play / Ranked tables. Do NOT make "Play vs Bots" or Private
   return TablesBusy when the 3 lobby tables are taken: Bots and Private may still use LobbyQueue's existing off-lobby
   extra tables + room clones (x = 120/240/...) when no lobby table is free. Quick Play/Ranked prefer lobby tables and may
   also spill to extra tables. Never fail a join just because the lobby tables are full.
3. Studio: id `dd42ba0b-901c-4bc8-857a-44ce0d9ed71a`. Use the PLAYTEST LOCK from COMMON_BRIEF.md (mkdir lock dir).
   Three coders work in parallel; keep playtests short; never save the place; no git.
4. Coders must themselves playtest their own part (short), but the full matrix is run later by a separate playtester.
5. Every DevHook from section 5 of this spec must exist (Studio-only, RunService:IsStudio()).
