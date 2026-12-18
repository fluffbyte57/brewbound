--[[
=====================================================================================
 BREWBOUND - PHASE 1 CONTRACT  (owner: Lead; read-only for everyone else)
 Spec: BREWBOUND_BUILD_PLAN.md sections 1-6. This file is the ONLY interface agreement.
 Anything not here (or a change to it) goes through the Lead.
=====================================================================================

0. GROUND RULES
-------------------------------------------------------------------------------------
 * Edit ONLY the modules you own (section 6). Shared/* (Config, Remotes, Types,
   FlaskCatalog, InputContexts, FlaskModels, Animations, CONTRACT), Server.Main,
   Client.ClientMain, Workspace map and ServerStorage.TableTemplate are Lead-owned.
 * Every module returns a table with Init() and Start(). Main/ClientMain require them in
   a fixed order, call every Init (pcall), then every Start (pcall). Start() must not
   yield: use task.spawn for loops. Other modules may be required directly
   (require(script.Parent.X)) but only call their public functions after Init.
 * New ModuleScripts you add to ServerScriptService.Server or StarterPlayerScripts.Client
   are auto-loaded after the ordered list (alphabetical). Tell the Lead.
 * Server is authoritative: clients never write Gauge, Points, Glimmer, Profile.
 * Server-side phase timing uses time(). Every endsAt SENT to clients is in
   workspace:GetServerTimeNow() units (synced clock), so clients compute
   remaining = endsAt - workspace:GetServerTimeNow(). Payloads also carry `duration`
   (seconds remaining at send) as a fallback.
 * Players ready only when player.Presence == Enum.PlayerPresence.Connected (or nil if
   the property is unavailable): RoundStateMachine gates Intro on it.
 * Bots have negative userIds: Seat k bot => userId = -k. displayName from
   Config.Table.BOT_NAMES[k].
 * Config.USE_MOCK_DATASTORE is resolved by Server.Main before any Init.
 * Placeholder product / pass / badge IDs are 0: Config.IsPlaceholderId(id). Warn once,
   never error, never prompt a purchase with id 0.

1. REMOTES  (ReplicatedStorage.Shared.RemoteInstances, via require(Shared.Remotes).<Name>)
-------------------------------------------------------------------------------------
 tableId: string ("Table1"...). flaskId: integer 1..3 (slot; 0 = skipped).
 Server -> Client  (RemoteEvent unless noted)
  TableState(tableId, state: Types.RoundState, endsAt: number, info: {
        duration: number, round: number, maxRounds: number, firstSeat: number,
        mode: Types.TableMode, seats: {Types.Seat}, drinkerUserId: number? })
      Fired to every player at/spectating the table on each transition.
  FlasksRevealed(tableId, flasks: {Types.FlaskInfo} (3 entries, id = 1..3))
      Per-player payload: Mystery chance/toxicity nil unless that player has Insight
      peek; Steady Hand boost reflected in chance for that player only.
  DrinkResult(tableId, userId, flaskId, success: boolean, pointsDelta: number,
      gauge: number, cap: number, knockedOut: boolean, effect: Types.FailEffect?)
      Broadcast to the table during DrinkReveal (one per drinker, clockwise from
      firstSeat). Skips: flaskId = 0, success = true, pointsDelta = 0.
      Effects: "Blur" | "PickTimerMinus1" | "FlipLabels" (applied next round).
  ProfileSync(view: Types.ProfileView)   After any profile change for that player.
  MatchEnded(tableId, standings: {Types.MatchStanding})   After GameOver.
  HostQuip(tableId, lineKey: string)   e.g. "Fascinating", "Welcome", "Reveal", "Gasp".
  Notify(kind: string, text: string)   Generic toast ("Error","Info","Reward").
  SpectateReactionBroadcast (UnreliableRemoteEvent) (tableId, fromUserId, reaction: string)
 Client -> Server  (RemoteEvent; validated by RemoteGuard)
  ChooseFlask(flaskId: number)                 only in Picking, once per round
  UseSkip()                                    only in Picking; Config.Round.SKIPS_PER_MATCH
  UseSteadyHand(flaskId: number)               only in Picking, before ChooseFlask
  Cheer(targetUserId: number)                  spectators; Config.Spectate
  RematchVote(yes: boolean)                    GameOver window
  LeaveTable()
  SpectateReaction (UnreliableRemoteEvent) (reaction: string in Config.Spectate.REACTIONS)
 Client -> Server  (RemoteFunction; ALWAYS returns Types.Result {ok, err?, data?})
  RequestRevive() -> Result                    after KO anim; Casual only; 1/match
  BuyUpgrade(trackId: "cap"|"resist"|"insight"|"steady") -> Result{data = ProfileView}
  CreatePrivateTable(opts: {rounds: 6|10|15?, specials: boolean?}) -> Result{data={code, tableId}}
  JoinByCode(code: string /5 chars/) -> Result{data={tableId}}
  JoinQueue(mode: Types.TableMode) -> Result{data={tableId, seatIndex}}
  ClaimDaily() -> Result{data={day, reward}}
  GetProfile() -> Result{data = ProfileView}
 RemoteGuard rules: type + range checks, sender seated at that table, state == Picking
 for pick actions, not already picked, <= Config.RemoteGuard.MAX_CALLS_PER_SECOND (5).

2. PLAYER ATTRIBUTES (server writes, everyone reads; Player:GetAttribute)
-------------------------------------------------------------------------------------
  Gauge: number        current Fizz Gauge (GaugeService)
  GaugeCap: number     effective cap for current table (GaugeService; Ranked 120)
  Points: number       match points (GaugeService / RoundStateMachine)
  KnockedOut: boolean  (GaugeService)
  Glimmer: number      (CurrencyService ONLY)
  TableId: string      "" when not seated (TableService)
  SeatIndex: number    0 when not seated, else 1..6 (TableService)
  Extra (Agent A may add, documented here): SkipsLeft:number, SteadyLeft:number,
  HasPicked:boolean.  Bots mirror the same keys as attributes on their seat's
  Seat instance (Seat<k>:GetAttribute("Gauge") etc.) plus "BotName".

3. CONFIG KEYS (require(Shared.Config))
-------------------------------------------------------------------------------------
  VERSION, SINGLE_PLACE(true), FORCE_MOCK_DATASTORE, USE_MOCK_DATASTORE, DEBUG
  Table{MAX_PLAYERS 6, MIN_PLAYERS 1, MATCH_START_DELAY 15, BOT_PERSONALITIES, BOT_NAMES}
  States{Waiting,Intro,Reveal,Picking,DrinkReveal,Settle,GameOver}
  Round{ROUNDS_PER_MATCH 10, INTRO_TIME 3, REVEAL_TIME 4, CARD_STAGGER 0.6, PICK_TIME 8,
        DRINK_TIME_PER_PLAYER 2, SETTLE_TIME 3, GAMEOVER_TIME 8, REMATCH_VOTE_TIME 10,
        FIRST_SEAT_ROTATES, SKIPS_PER_MATCH 2, SKIP_POINTS 0, SKIP_GAUGE_DELTA -3,
        KO_POINTS_KEEP 0.75, LAST_STANDING_BONUS 25, TIMEOUT_PICK "LowestToxicity"}
  Flask{COUNT 3, TOX_MIN 6, TOX_MAX 35, CHANCE_BASE 95, CHANCE_PER_TOX 1.8,
        CHANCE_JITTER 10, CHANCE_MIN 25, CHANCE_MAX 92, SAFE_TOX_MAX 15,
        LATE_ROUND_START 6, LATE_ROUND_TOX_BONUS 3, ROLL_RULE}
  ComputeChance(T, jitter) -> clamped integer chance
  Specials{CHANCE_PER_SLOT 0.15, MAX_PER_ROUND 1, ENABLED_DEFAULT,
        Antidote{GAUGE_DELTA -20, POINTS 5}, Mystery{PAYOUT_MULT 1.5, HIDE_ODDS, PURCHASABLE=false},
        Double{POINTS_MULT 2, GAUGE_FAIL_MULT 2}, Mirror{SWAP_WITH "Left"}}
  Gauge{BASE_CAP 100, BASE_RESISTANCE 1.5, SUCCESS_MULT 0.5, DECAY_PER_ROUND 6, MIN 0,
        KO_AT_OR_ABOVE_CAP}
  FailEffects{KINDS, PICK_TIMER_PENALTY 1, BLUR_DURATION 6}
  SteadyHand{CHANCE_BONUS 8}
  Revive{MAX_PER_MATCH 1, RETURN_GAUGE_FRACTION 0.6, CASUAL_ONLY, PROMPT_AFTER_KO_ANIM}
  Glimmer{JOIN_MATCH 10, POINTS_PER_GLIMMER 5, PLACE_BONUS {30,15,8}, SOLO_MULT 0.5,
        PARTY_FRIEND_BONUS 0.2, GLIMMER_X2_PASS_MULT 2}
  Upgrades{MAX_LEVEL 10, TRACK_IDS, COST[1..10] = 50,90,150,230,340,480,650,860,1100,1400,
        cap[0..10], resist[0..10], steady[0..10], insight[0..10] = perk tables
        {peekMysteries, seeNextSpecialSlot, seeOpponentGauge, pickTimerBonus}}
  Daily{DAY_SECONDS, MISS_STEP_BACK 1, REWARDS[1..7] {kind, amount|id, extra?}}
  Ranked{GAUGE_CAP 120, RESISTANCE 1.40, STEADY_USES 0, ALLOW_REVIVES false,
        ALLOW_UPGRADES false, ALLOW_PASSES false, MIN_LEVEL 5 (player XP level), ELO_START 1000, ELO_K 24}
  Queue{MODES, PRIVATE_CODE_LENGTH 5, PRIVATE_CODE_ALPHABET, LOBBY_TABLES 6,
        TABLES_PER_MATCH_SERVER 4}
  VipLab{ROUND_OPTIONS {6,10,15}, SPECIALS_TOGGLE}
  Spectate{CHEERS_PER_ROUND 1, CHEER_TIMER_BONUS 1, REACTIONS}
  Camera{YAW_LIMIT 70, PITCH_LIMIT 35, FOV, REVEAL_TWEEN, DRINKER_CUT_TWEEN}
  Data{STORE_NAME "Profiles_v1", KEY_PREFIX "User_", SCHEMA_VERSION 1,
        AUTOSAVE_INTERVAL 60, LOCK_TIMEOUT 300, RECEIPT_HISTORY 50, LEADERBOARD_STORES}
  RemoteGuard{MAX_CALLS_PER_SECOND 5}
  Passes{BigBellyVial, GlimmerX2, VipLab, HostVoicePack}  each {id=0 PLACEHOLDER, price, ...}
  Products{Revive, Revive5, Glimmer500, Glimmer1500, Glimmer5000, FlaskSkin_Emerald,
        KoAnim_Frog, Throne_Gilded, NewtColour_Azure} each {id=0 PLACEHOLDER, price, ...}
  Badges{FirstKO=0, IronBelly=0, Daredevil=0, DAREDEVIL_DOUBLES 5}
  PlaceIds{Lobby=0, Match=0}
  IsPlaceholderId(id), DetectDataStoreAccess() (server; Main calls it)

4. SHARED MODULES / ASSETS
-------------------------------------------------------------------------------------
  Shared.Types         Luau types: RoundState, FlaskKind, TableMode, FailEffect,
                       FlaskInfo, DrinkResultPayload, Seat, MatchStanding,
                       UpgradeLevels, Profile, ProfileView, Result.
  Shared.FlaskCatalog  Kinds[kind] {displayName, description, liquidColor, glowColor,
                       vfxKey, revealSound, special}; MODEL_NAMES; UI colours;
                       ColorForToxicity(T); Get(kind).
  Shared.FlaskModels   Flask_Round, Flask_Tall, Flask_Squat (Models; PrimaryPart "Base"
                       sits on the table when PivotTo(FlaskSpawns.Flask<i>.WorldCFrame);
                       recolour part "Liquid" and its PointLight "Glow").
  Shared.InputContexts.TableContext (InputContext, Enabled=false by default; the client
                       enables it while seated). InputActions (Bool): SelectPrev [A, Left,
                       DPadLeft, ButtonL1], SelectNext [D, Right, DPadRight, ButtonR1],
                       Drink [Space, Return, ButtonA], Skip [X, ButtonX],
                       UseSteadyHand [F, ButtonY]. Touch: Agent E adds UI buttons and may
                       set an InputBinding.UIButton at runtime on a client clone.
                       NOTE: Workspace.PlayerScriptsUseInputActionSystem must be Enabled by
                       the owner (scripts can't set it). Bindings work regardless.
  Shared.Animations    Animation instances: Host_Idle, Host_Gasp, Host_FlaskSlide (if
                       generated; check FindFirstChild). KeyframeSequences in
                       ServerStorage.RBX_ASSISTANT_ANIMGEN.
  Map: Workspace.Tables.Table1 (live copy of ServerStorage.TableTemplate, attribute
       TableId="Table1", Mode="Casual"). Children:
       Center (PrimaryPart), StoneTable, RuneRing (RuneCore has PointLight),
       Seat1..Seat6 (Seat, attribute SeatIndex), HostSeat (Seat, Disabled),
       Chairs, FlaskSpawns (invisible Part; Attachments Flask1..3, HostSlideStart),
       CamPoints (invisible Part; Attachments Seat1..Seat6, Host, RevealCam, Overview),
       PreviewFlasks (decor, RoundStateMachine may Destroy), Host (Professor NPC, if present).
       Seat order: Host at north; Seat1..6 clockwise viewed from above.
       "Left" neighbour of seat k = next occupied non-KO seat k+1, k+2... (wrap).
       FlaskSpawns/CamPoints are Parts (attachments need a BasePart parent).
  ServerStorage.TableTemplate (clone for more tables), ServerStorage.HostNPC.
  StarterGui: HUD, TableGui, KnockoutGui, ShopGui, LobbyGui, ResultsGui, SettingsGui
       (empty ScreenGuis, ResetOnSpawn=false). Agent C builds ShopGui; Agent E the rest.

5. DATA SCHEMA (DataService; store Profiles_v1, key User_<UserId>, SetAsync/UpdateAsync
   with userIds {UserId})
-------------------------------------------------------------------------------------
  {v, glimmer, upgrades{cap,resist,insight,steady}, revives, cosmetics{[id]=true},
   equipped{[slot]=id}, daily{day,lastClaim}, ranked{elo}, stats{...},
   processedReceipts{last 50 PurchaseIds}, lock{jobId,ts}}
  DataService public API (Agent B): GetProfile(player) -> Profile?,
   Update(player, fn(profile)) -> boolean (atomic in-memory + mark dirty),
   OnProfileLoaded: signal-like {Connect(fn(player, profile))}, WaitForProfile(player, timeout).
  CurrencyService (Agent B): Add(player, amount, reason) / Spend(player, amount, reason)
   -> boolean; GetBalance(player). Only code that writes glimmer.
  UpgradeService (Agent B): GetLevels(player) -> UpgradeLevels;
   GetEffectiveStats(player, mode) -> {cap, resistance, steadyUses, insight}
   (Ranked => Config.Ranked fixed values; Casual adds BigBellyVial +20 cap via
   MonetizationService.HasPass(player, "BigBellyVial")).
  MonetizationService (Agent C): HasPass(player, passKey) -> boolean (false if id 0),
   PromptProduct(player, productKey), PromptPass(player, passKey).
  GaugeService (Agent A) reads UpgradeService.GetEffectiveStats when a match starts.

6. OWNERSHIP
-------------------------------------------------------------------------------------
  Lead : Shared/*, Server.Main, Client.ClientMain, Workspace map, TableTemplate,
         HostNPC model, Lighting.
  A Gameplay   : Server.RoundStateMachine, FlaskRng, GaugeService, NpcHost, BotBrain,
                 TableService, RemoteGuard.
  B Data/Econ  : Server.DataService, CurrencyService, UpgradeService,
                 DailyRewardService, Analytics.
  C Monetization: Server.MonetizationService, Client.ShopController, StarterGui.ShopGui.
  D Client feel: Client.CameraController, SelectionController, EffectsController,
                 SpectateController.
  E UI + Lobby : Client.TableUIController (+ any new UI controllers), StarterGui HUD,
                 TableGui, KnockoutGui, LobbyGui, ResultsGui, SettingsGui,
                 Server.LobbyQueue (single-place queue, private codes, leaderboard board).

7. DONE CRITERIA: see plan section 6. Each agent: start_stop_play + get_console_output
   (0 errors from our scripts) + screen_capture.

8. PHASE 2 ADDITIONS (Lead integration; supersedes anything above that conflicts)
-------------------------------------------------------------------------------------
 Modes: Solo and Private use CASUAL rules (upgrades, passes, revives allowed). Only Ranked
   uses Config.Ranked fixed stats.
 Remote ownership: JoinQueue, CreatePrivateTable, JoinByCode are bound ONLY by
   Server.LobbyQueue, which delegates to TableService.JoinQueue / SeatPlayer / ReserveTable.
   TableService binds LeaveTable + SpectateReaction only.
 HostQuip(tableId, lineKey, text?)  3rd arg = the line text (NpcHost.LINES); clients may
   fall back to their own text when nil. Host model also gets attributes QuipKey/QuipText.
 Config additions:
   Config.LevelFromUpgrades(levels|profile|view) -> number  "level" = sum of upgrade levels
     across Config.Upgrades.TRACK_IDS. Config.IsRankedUnlocked(x) -> level >= Ranked.MIN_LEVEL.
     Used by TableService.RankedAllowed, LobbyQueue and LobbyUIController (one rule).
   Config.Audio{Effects{Success,Fail,Poof,Fascinating,Select,Confirm}, UI{Chime,Click,Whoosh,
     Fail}} each {id, volume}; Config.AudioId(group, key) -> string? ("" -> nil -> silent).
   Config.DetectDataStoreAccess probes a WRITE (UpdateAsync "__probe"); DataService still
     falls back to mock on "Access forbidden" in Studio.
 Server API additions:
   DataService.GrantReceipt(player, purchaseId, grantFn) -> (granted, duplicate)
   DataService.SaveNow(player) -> boolean;  DataService.Sync(player)
   DataService.BuildView(player) -> ProfileView?; HasProcessedReceipt(player, id)
   DataService.RecordMatchStats(player, info); SubmitScore(userId, boardKey, value, "max"|"set")
   DataService.GetTop(boardKey, count?) -> {{rank, userId, value}}  (mock-store aware)
     LobbyQueue's LeaderboardBoard reads GetTop("MostPoints") (= stats.totalPoints, submitted at
     GameOver via RoundStateMachine -> RecordMatchStats), session bests as fallback.
   DataService.ApplyRankedMatch(standings); DataService.Elo.{Expected, Compute}
   CurrencyService.ApplyToProfile(profile, amount, reason?) / GrantInProfile / SpendInProfile
   CurrencyService.AwardMatch(player, {points, place, mode, matchPlayers}) -> integer granted
   CurrencyService.ComputeMatchReward(info) (pure); HasFriendInParty; RefreshAttribute
   UpgradeService.GetEffectiveStats(player, mode) -> {cap, resistance, steadyUses, insight,
     insightLevel, pickTimerBonus};  ComputeStats(levels, mode, hasBigBelly) (pure); GetCost
   GaugeService.Revive(player, fraction?) -> (ok, err?); CanRevive; OnKnockout/OnRevived
   MonetizationService.OwnsPass, GetPasses, TryRevive, ArePaidRandomItemsRestricted
   TableService.RankedAllowed(player); CreateTable(cframe); RegisterTable(model);
     OnMatchEnded:Connect(fn(tableId, standings, mode, matchId))
   NpcHost.SpawnBotBody(tbl, participant) / RemoveBotBody(tbl, seatIndex) / ClearBotBodies(tbl):
     visible seated apprentice NPC (ServerStorage.ApprenticeNPC) per bot, named with its
     DisplayName; spawned at match start (after bot fill), removed when bots are dropped.
   LobbyQueue.ReportScore / GetCodeForTable / GetTop10. Extra tables (x = 120/240/360) get
     a clone of Workspace.Room named Room_<TableId>.
 Table model attributes (TableService / RoundStateMachine): TableId, State, MatchId, Round,
   MaxRounds, EndsAt (server-time units), FirstSeat, Mode, PrivateCode (LobbyQueue; nil if none).
 Player attributes (server): PickEndsAt, NextSpecialSlot (insight perk), SteadyFlask,
   ActiveEffect, DataLoaded, + section 2 keys.  Client-local (LobbyUIController /
   EffectsController): ReducedMotion, MusicVolume (0..1), SfxVolume (0..1), FlipLabels.
 Seat attributes (Seat1..6): SeatIndex, UserId (0 empty, negative = bot), IsBot, DisplayName,
   plus bot mirrors Gauge/GaugeCap/Points/KnockedOut/BotName.
 Shared.InputContexts.TableContext.Sink = true (saved on the instance).
 Client modules (StarterPlayerScripts.Client) and APIs: see each header.
   CameraController: GetTableModel, GetTableInfo, GetSeatForUser, SetHome, PlayTo, PlayReveal,
     CutToDrinker, ReturnHome, SlowPush, FovPunch, SetFov, HoldFor, IsActive, ModeChanged
   SelectionController: SelectFlask, SelectNext/Prev, Confirm, Skip, UseSteadyHand,
     GetSelected, GetHovered, GetFlasks, IsActive, IsCommitted, GetCommitted, Changed, ActiveChanged
   EffectsController: GetCameraOffset, Hiccup, PlaySound, SetReducedMotion, IsReducedMotion,
     AreLabelsFlipped, FlipLabelsChanged, PlayKnockout, ShowCaption, KnockoutFinished
   SpectateController: Begin, End, IsActive, Next, Prev, ToggleOverview, ShowOverview, ShowHost,
     GetTarget(s), SendReaction, Cheer, ReactionEmoji, TargetChanged, ActiveChanged
   TableUIController (+ child UIUtil): State, OnStateChanged, SetHighlighted, MarkPicked, Commit
   KnockoutUIController: KnockoutGui (banner, revive offer, spectate bar) + ResultsGui
   LobbyUIController: LobbyGui, Daily popup, SettingsGui; LevelFromProfile(view)
   ShopController: Open, Close, Toggle, IsOpen, OfferRevive, HideReviveOffer, ShowToast,
     ReviveOfferClosed
 Solo bar (server, Agent S): JoinQueue("Solo") never uses Workspace.Tables. TableService reuses a free
   bar or clones ServerStorage.SoloBarTemplate into Workspace.SoloBars as model "Solo<n>" (TableId =
   model name, attributes Mode="Solo", Layout="Bar"; floor at y=0, Center at x=-600-200*(n-1), z=0;
   ModelStreamingMode Atomic). CLIENTS: find the table model as Workspace.Tables[TableId] OR
   Workspace.SoloBars[TableId]. tbl.layout = "Bar", tbl.isBar, permanently locked (Casual/Ranked/Private,
   ReserveTable and LobbyQueue never pick a bar); one human, always Seat1 (streamed in + seated); leaving
   (LeaveTable or no rematch) teleports the character to the lobby SpawnLocation; respawn mid-match
   re-seats. Opponent = exactly one bot, Rosie: Seat2, userId -2, displayName Config.Solo.OPPONENT_NAME,
   personality Config.Solo.OPPONENT_PERSONALITY, same flasks/odds/rules, gauge mirrored on Seat2 attrs.
   No apprentice body: her body is the bar's "Host" (ServerStorage.HostNPC clone, standing, anchored at
   HostMark). Turn order alternates (firstSeat rotates 1,2,1...). Mirror Tonic = swap gauges with the
   opponent (Config.Solo.MIRROR_ENABLED=false turns it into an Antidote at bars). DrinkReveal lasts
   Config.Solo.DRINK_TIME per drinker. Config.Solo{OPPONENT_NAME, OPPONENT_PERSONALITY, OPPONENT_SEAT,
   OPPONENT_USER_ID, DRINK_TIME, HOST_DRINK_REACT_AT, BAR_X0, BAR_SPACING, MAX_BARS, TEMPLATE_WAIT,
   MIRROR_ENABLED}. TableState info gains `layout` ("Round"|"Bar").
   Drinks at a bar (moment DrinkResult fires): Rosie -> NpcHost.HostDrink (flask floats into her hand
   as Host.HeldFlask, drinks, reacts: bounce / wobble / KO slump over the counter); human -> counter flask
   LiveFlasks.Flask<id> gets PickedBy=userId, Hidden=true and goes invisible (client shows it in the
   player's hands, built from the flask's ModelName/LiquidColor/GlowColor attributes; see NpcHost header).
   Quips use NpcHost.LINES Solo*/Rosie* sets. APIs: TableService.CreateSoloBar, GetSoloBars,
   GetAllTables (GetTables = lobby round tables only); NpcHost.SpawnBarHost, HostDrink, HostKnockout,
   ResetPose, MarkPicked. Dev hook: Invoke("SetGauge"|"SetSkips", -2, v, "Solo1") for Rosie.
 Monetization v2 (Agent M; Server.MonetizationService is the only writer). Every new Robux id is a
   placeholder (0 / "") until created in Creator Hub: buttons show "Soon"/"Coming soon", nothing prompts.
   Config: Ads{REWARDED_REVIVE_PER_DAY=5, REVIVE_PLACEMENT_ID (0 = default), REWARD_PRODUCT="Revive"};
     Products.StarterPack{id,price 99,revives 3,glimmer 1500,cosmetic HandSkin_VelvetNight,starterPack};
     Products.HandSkin_VelvetNight/_CandyStripe/_Starlight/_Gilded {id, price, cosmetic};
     Subscriptions.LabPass{id "EXP-...", name, DAILY_GLIMMER 200, handSkin}; IsPlaceholderSubscription(id);
     HandSkins = ordered list {key, name, desc, cosmetic?, sleeve, sleeveMaterial, cuff, cuffMaterial,
     glimmer?, product?, subscription?}; GetHandSkin(key).
   Remotes (RemoteFunctions, RemoteGuard-limited): RequestRewardedAd() -> Result{data{result, completed,
     left}} (lobby only, refused at a table or after 5 today; the server calls AdService and the reward is
     granted ONLY in ProcessReceipt with ProductPurchaseChannel.AdReward); ShopAction(action, arg?) ->
     Result{data = ProfileView}: BuyHandSkin(key) (Glimmer, atomic spend + grant + auto-equip),
     EquipHandSkin(key), BuyStarterPack (server checks ownership, then prompts), SubscribeLabPass,
     ClaimLabPass (+200 Glimmer once per UTC day while subscribed and the current cycle is paid).
   Profile: adRewards{day, count} (UTC day = floor(os.time()/86400); Robux Revive buys never count),
     starterPack (bool), labPass{day}; skins in cosmetics[HandSkin_*], equipped.handSkin = HandSkins key.
   ProfileView.monetization = {adsEnabled, adRevivesLeft, adRevivesMax, starterPack, handSkin,
     labPass{available, active, canClaim}}.
   Player attributes (server): EquippedHandSkin ("" = avatar's own; validated ownership, Lab skin only
     while subscribed) -> HandsController recolours the viewmodel sleeves/cuffs; LabPass (bool) -> "LAB"
     tag in the versus strip (TableUIController) and on the results card (KnockoutUIController).
   Client: ShopController tabs Passes (Lab Pass card first) / Items (ad card + Starter Pack first) / Hands /
     Upgrades, plus a once-per-session dismissible Starter Pack card (ShopGui.Root.StarterOffer).
 Rosie queue / Bots / Levels (Agent S; supersedes the Solo-bar routing above where it conflicts):
   Modes: Config.Queue.MODES = Casual, Ranked, Solo, Private, Bots. JoinQueue("Bots") = a free lobby round table
     reserved (locked) for one player, mode "Bots", Casual rules (revives/upgrades/passes ok), 1 human + 3
     apprentice bots, starts at once, Glimmer x Config.Glimmer.SOLO_MULT. JoinQueue("Solo") = RosieQueue Join.
   Rosie's bars: Workspace.RosieBars.Bar<n> (Solo-bar contract, attribute TableId "RosieBar<n>", RosieBar=true),
     registered by TableService (tbl.rosieBar, tbl.layout "Bar", mode "Solo"); Rosie spawned at HostMark at server
     start. Seat1 Disabled unless the called player sits. Clients find the model by TableId attribute (any
     Workspace folder). Server.RosieQueueService: ONE server-wide FIFO queue (max Config.RosieQueue.MAX_QUEUE).
     A free bar pops the first eligible entry (left = dropped; seated elsewhere / dead = skipped but keeps its
     place), fires RosieQueueCall(barTableId, seatsAt = server time + CALL_SECONDS 5) and then seats them.
     One match per turn: while the queue is non-empty nobody stays for a rematch (bar attribute NoRematch = true);
     empty queue = normal rematch vote. Leaving the server / RosieQueue("Leave") removes you. No valid bar ->
     falls back to private SoloBars (Result data.fallback = {tableId, seatIndex}).
   Remotes: RosieQueue(action "Join"|"Leave"|"Get") -> Result{data = QueueState (+ queued, position on Join)};
     RosieQueueState(QueueState) to every player on each change (debounced 0.2 s, personalised);
     RosieQueueCall(barTableId, seatsAt); LevelUp(newLevel, glimmerReward).
   QueueState = {entries = {{userId, displayName, level, boosted, front}} (position = index), playing =
     {{barId, userId, displayName, level, round, maxRounds}} (round 0 = taking the seat), bars, yourPosition,
     secondsPerSpot (avg Rosie match / bars), estimatedTurnSeconds = secondsPerSpot x (yourPosition, or
     #entries+1 when not queued)}. Player attribute QueuePos (0 = not queued). Fake test entries have userId < 0.
   Paid skips: Config.Products.QueueBoost {id 3747558037, price 25, spots 3} (up 3 places, never above a
     front-buyer) and QueueFront {id 3747558085, price 75} (behind earlier front-buyers only, by purchase time).
     Granted ONLY in MonetizationService.ProcessReceipt as profile.queueTokens{boost, front} (same transaction as
     the receipt id), then RosieQueueService spends a token only when it helps (queued and it moves you);
     otherwise it stays stored and is applied automatically on the next Join. Notify toast on success/saved.
   Levels: profile.xp (total). Config.Levels{MAX 100, XP_MATCH 20, XP_PER_POINT 0.25, XP_WIN 30 (1st of 2+),
     XP_NO_KO 10, XP_FOR(level) = 100 + (level-1)*40, LEVEL_UP_GLIMMER 25}; Config.LevelFromXP(xp) -> (level,
     into, need); Config.PlayerLevel(x) (number | Player | profile | view). Server.LevelService awards XP to
     humans at GameOver (all modes, not aborted matches), grants LEVEL_UP_GLIMMER x level per level reached and
     fires LevelUp. MatchStanding gains xpEarned, level, leveledUp. Player attributes Level, XP (into level),
     XPNext (needed). ProfileView.level = {level, xp, into, need}; ProfileView.queueTokens.
     Ranked gate: Config.IsRankedUnlocked(x) = Config.PlayerLevel(x) >= Config.Ranked.MIN_LEVEL (5) (no longer
     upgrade levels; Config.LevelFromUpgrades kept for other uses). TableService.RankedAllowed uses profile.xp.
   Dev hooks (Studio): BrewDevHook Invoke("RQ", ...), Invoke("XP", ...) (see Server.DevHooks header).
 Become Rosie + lobby rework (Agent S server; supersedes anything above where it conflicts):
   Lobby: Workspace.Tables.Table1..3 are the Quick Play / Ranked round tables (Config.Queue.LOBBY_TABLES = 3), no
     Host NPC (Config.RoundTables.HOST_NPC = false: no quips, flasks rise out of the table, HostSeat unused). When
     they are all taken, Quick Play / Ranked / Bots / Private spill to extra off-lobby tables + Room clones at
     x = Table1.X + Config.Queue.EXTRA_X0 + EXTRA_SPACING*(k-1) (max TABLES_PER_MATCH_SERVER = 8 tables), so a
     join never fails just because the lobby is full ("TablesBusy" only when all 8 are busy).
   Product: Config.Products.BecomeRosie {id 3747649366, price 499, becomeRosie}. Config.HumanRosie {ENABLED,
     PREFERRED_BAR "RosieBar1", ANNOUNCE_TOPIC "BB_RosieAnnounce", ANNOUNCE_MIN_INTERVAL 5, ANNOUNCE_MAX_AGE 300,
     BANNER_SECONDS 5, AFK_TIMEOUT_STREAK 3, IDLE_RESET_SECONDS 900, ARM_WAIT_MAX 420, REMORPH_MAX 3,
     NAME_FORMAT "Rosie (%s)", NAME_MAX 40}.
   Purchase: the client never prompts itself: BecomeRosie:InvokeServer("Prompt") (lobby only, live character,
     not already Rosie/waiting; a player who already owns an unused token is activated instead of charged).
     ProcessReceipt adds profile.rosiePending += 1 in the receipt transaction (ProfileView.rosie = {pending});
     a purchase prompted this session activates at once (or when back in the lobby); a token found otherwise is
     used with BecomeRosie("Activate") (Shop "Use now"). The token is spent only when the morph happens.
   One human Rosie per server; latest buyer wins (Active Rosie displaced; a waiting one cancelled, token kept).
     Bar: RosieBar1, or RosieBar2 if Bar1 is busy and Bar2 idle. A running call/match is never interrupted:
     the buyer waits (state "Waiting", tbl.hostPending: no new calls, no rematch at that bar) up to ARM_WAIT_MAX.
   Human Rosie: Player.Character = an R6 Rosie body (HostNPC clone, anchored at HostMark, nametag "Rosie (Name)"),
     participant in Seat2 (p.isHostPlayer, userId = her UserId, displayName "Rosie"), Player attributes
     TableId = bar id, SeatIndex = 2, IsHostRosie = true. Picks like a normal player (Steady 0, Skips 2, base
     cap 100 / resistance 1.5, no upgrades/passes/revives); NO Glimmer/XP/stats/badges/leaderboard. Seat2
     attributes mirror her gauge (IsHost = true on Rosie's seat for NPC and human). TableState seats[i].isHost,
     MatchStanding.isHost. She gets no HostQuip lines. Cannot JoinQueue / RosieQueue Join / CreatePrivateTable /
     JoinByCode / SeatPlayer / LeaveTable (err "YouAreRosie"; LeaveTable also toasts).
   Resets: "stop" (BecomeRosie("Stop", true) only), "left", "displaced", "afk" (3 timed-out picks in a row),
     "idle" (no challenger for 900 s with an empty queue: token refunded), "died" (> 3 respawns), "failed"
     (refunded), "timeout" (waited > 420 s, token kept). Mid-match NPC Rosie takes the seat in place (match goes
     on); the player respawns with their own avatar at the lobby spawn (LoadCharacterAsync: keep ResetOnSpawn=false).
   Remotes: BecomeRosie(action "Get"|"Prompt"|"Activate"|"Stop", confirm?) -> Result{data = {isRosie, state
     "Idle"|"Waiting"|"Active", barId?, pending, waitSeconds?}} (errors: NoBars, InMatch, NotReady, NotLoaded,
     NoToken, AlreadyRosie, AlreadyWaiting, NeedConfirm, NotRosie, PromptFailed); RosieAnnounce({userId,
     displayName}) to every player of every server (MessagingService, best effort; this server fires at once);
     RosieStatus({state, barId?, reason?, waitSeconds?}) to that player.
   Attributes: Player IsHostRosie (bool), HostWaiting (bool), RosiePending (number); bar model HostUserId (0 none),
     HostName ("" none); Workspace HumanRosieUserId (0 none). The human Rosie's body is Workspace.<PlayerName>
     (attribute HumanRosie = true); the bar has no "Host" child while she plays.
   QueueState gains hosts = {[barId] = {userId, displayName}} and playing[i].hostName.
   Dev hooks (Studio): BrewDevHook Invoke("BR", ...) (see Server.DevHooks header).
=====================================================================================
]]
return {}
