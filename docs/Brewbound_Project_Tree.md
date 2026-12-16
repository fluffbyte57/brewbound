# Brewbound: project tree

Exported from Studio on 2026-12-16. Script line counts are in brackets.

```
ReplicatedStorage
  Shared
    FlaskModels/          Flask_Round, Flask_Tall, Flask_Squat
    Animations/           Host_Gasp, Host_FlaskSlide, Host_Idle
    InputContexts/        TableContext (5 InputActions)
    Config                [ModuleScript, 363 lines]   all tunables + PLACEHOLDER IDs (0)
    Remotes               [ModuleScript, 81 lines]
    Types                 [ModuleScript, 82 lines]
    FlaskCatalog          [ModuleScript, 79 lines]
    CONTRACT              [ModuleScript, 267 lines]   interface docs for every module
  SceneGeneration/        generated-scene helpers (SG 3506, DP 823 lines)

ServerScriptService
  Server
    Main                  [Script, 76 lines]          boots all services
    TableService          [636 lines]   seats, tables, bots, rematch
    RoundStateMachine     [703 lines]   Reveal → Picking → DrinkReveal → Settle → GameOver
    FlaskRng              [148 lines]   server-side odds/toxicity rolls
    GaugeService          [299 lines]   Fizz Gauge, knockouts, revives
    NpcHost               [499 lines]   Professor Mossbottom: animations + 35 lines
    BotBrain              [115 lines]   Cautious / Greedy / Balanced apprentices
    RemoteGuard           [127 lines]   anti-exploit validation, rate limits
    DataService           [750 lines]   profiles, session lock, leaderboards, Elo
    CurrencyService       [171 lines]   Glimmer (single writer)
    UpgradeService        [135 lines]   4 upgrade tracks
    DailyRewardService    [108 lines]   7-day loop
    Analytics             [115 lines]
    MonetizationService   [494 lines]   ProcessReceipt, passes, revives
    LobbyQueue            [722 lines]   queues, private codes, parties, teleports
    DevHooks              [44 lines]    Studio-only test hooks

ServerStorage
  TableTemplate (13 children), HostNPC, ApprenticeNPC, Fizz (newt),
  SceneGeneration, RBX_ASSISTANT_ANIMGEN (generation leftovers)

StarterPlayer.StarterPlayerScripts
  Client
    ClientMain            [LocalScript, 65 lines]
    CameraController      [627 lines]   seat cam, reveal pan, drinker cuts
    SelectionController   [436 lines]   flask picking (mouse/keys/gamepad/touch)
    EffectsController     [498 lines]   blur/sway, knockout replay, sounds
    SpectateController    [379 lines]
    TableUIController     [1052 lines]  (+ UIUtil 283 lines) odds cards, Fizz vial, timer
    KnockoutUIController  [506 lines]
    LobbyUIController     [449 lines]
    ShopController        [426 lines]

StarterGui
  HUD, TableGui, KnockoutGui, ShopGui, LobbyGui, ResultsGui, SettingsGui

Workspace
  SpawnLocation, Room (tower + AlchemistStudy), Tables/Table1, LeaderboardBoard
```

Total: about 11,000 lines of game code, not counting the generated-scene helpers.
