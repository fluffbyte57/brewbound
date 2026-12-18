# Brewbound: placeholder IDs to fill in

Every ID below is `0` in `ReplicatedStorage.Shared.Config`. While an ID is 0, the game skips the purchase prompt, shows a "Coming soon" toast and logs one warning. Nothing errors.

**Steps:** create each item in Creator Hub (Experience → Monetization → Passes / Developer Products, or Engagement → Badges). Then paste the ID into the `Config` line shown, replacing the `0`. Prices are suggestions taken from the build plan.

## Game passes (`Config.Passes.<Key>.id`): DONE 2026-12-16

| Key | Suggested name | Price (R$) | Description |
|---|---|---|---|
| BigBellyVial (2123815442) | Big Belly Vial | 199 | +20 Fizz Gauge cap at Casual tables. Ranked tables stay fair: no effect there. |
| GlimmerX2 (2127302348) | Glimmer x2 | 249 | Earn double Glimmer from every match, forever. |
| VipLab (2124183181) | VIP Lab | 299 | Host private tables with custom rules (6/10/15 rounds, specials on/off), gold name and the VIP lounge. |
| HostVoicePack (2123563547) | Host Voice Pack | 99 | Extra quips from Professor Rosie. Cosmetic only. |

## Developer products (`Config.Products.<Key>.id`): DONE 2026-12-16

| Key | Suggested name | Price (R$) | Description |
|---|---|---|---|
| Revive (3746885353) | Revive | 25 | One revive token: return to a Casual table at 60% gauge. At most one per match. |
| Revive5 (3746885508) | Revive x5 | 99 | Five revive tokens, saved for later matches. |
| Glimmer500 (3746885619) | Pouch of Glimmer | 49 | 500 Glimmer for upgrades. |
| Glimmer1500 (3746885709) | Jar of Glimmer | 129 | 1,500 Glimmer for upgrades. |
| Glimmer5000 (3746885814) | Cauldron of Glimmer | 349 | 5,000 Glimmer for upgrades. |
| FlaskSkin_Emerald (3746885894) | Emerald Flask | 35 | A glowing emerald skin for your flasks. |
| KoAnim_Frog (3746886000) | Froggy Knockout | 75 | Turn into a startled frog when you tip over. |
| Throne_Gilded (3746886098) | Gilded Throne | 150 | A gold-trimmed seat at every table. |
| NewtColour_Azure (3746886170) | Azure Newt | 50 | Recolour Fizz the newt a bright sky blue. |

## Badges (`Config.Badges.<Key>`): DONE 2026-12-16 (awarded by Server.BadgeAwards)

Badges are free to create (the first few each day), and each needs a 512×512 icon.

| Key | Suggested name | Description |
|---|---|---|
| FirstKO (1173315905676360) | First Knockout | Tip over at the table for the first time. FASCINATING! |
| IronBelly (1298870494484750) | Iron Belly | Finish a match without being knocked out. |
| Daredevil (2014347832575318) | Daredevil | Drink 5 Double flasks in one match. |

## Place IDs (`Config.PlaceIds.<Key>`)

| Key | What to create |
|---|---|
| Lobby | Publish this place (File → Publish to Roblox). Its place ID goes here. |
| Match | Add a second place to the same universe (Asset Manager → Places → Add). Its place ID goes here. Only needed when `Config.SINGLE_PLACE = false`. |

## After pasting IDs
- Test in Studio: purchases use test Robux, and no real charge is made.
- Ranked tables ignore every pass, which is intended.
- Nothing sold is random, so the PolicyService paid-random-item rules don't apply. `MonetizationService.ArePaidRandomItemsRestricted` exists in case random items are ever added.

## Monetization v2 (DONE 2026-12-18)

- Developer products (Managed Pricing on for all 14 products): Starter Pack (3747547406, 99), Velvet Night Sleeves (3747547477, 35), Candy Stripe Sleeves (3747547549, 49), Starlight Sleeves (3747547617, 75), Gilded Sleeves (3747547665, 150).
- Lab Pass subscription: `EXP-6526044956914745913`, 149 Robux a month. Showed **Inactive** right after creation; check that it turns Active once its icon (`docs/icons/lab_pass.png`) passes moderation.
- Rewarded-ad free revive (5 per day, reward = Revive product 3746885353): coded, but **ads are off until the game is eligible**. Owner-only steps:
  1. ID-verify the experience/community owner (13+).
  2. Make the experience public.
  3. Complete the content rating questionnaire (no romance, strong language, free-form UGC or private hangouts).
  4. Reach 2,000 monthly unique visitors.
  5. Then Creator Hub > Monetization > Ads > Settings: turn on Rewarded Video serving. Optionally create a placement and put its ID in `Config.Ads.REVIVE_PLACEMENT_ID`.

## Rosie's Bar queue, Bots mode, Levels (DONE 2026-12-18)

- Queue products: Queue Boost (3747558037, 25, move up 3 places) and Queue Jump to Front (3747558085, 75). Managed Pricing on.
- Two lobby bars (`Workspace.RosieBars.Bar1/Bar2`). More bars = shorter waits: raise `Config.RosieQueue.BARS` and add a matching bar model.
- Player level from XP (`Config.Levels`); Ranked now unlocks at player level 5.

## Become Rosie + bigger lobby (DONE 2026-12-18)

- Developer product Become Rosie: 3747649366, 499 Robux (Managed Pricing on). Spec and edge-case list: `docs/SPEC_BECOME_ROSIE.md`.
- Lobby is a 160x120 hall with 3 Quick Play tables (Table1-3) and no host at round tables. Bots/Private spill to off-lobby tables when the 3 are busy.
- Needs real multi-player testing after publishing: two real buyers, a challenger leaving mid-match, cross-server announcement (MessagingService), table spill-over.
