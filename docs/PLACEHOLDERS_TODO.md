# Brewbound: placeholder IDs to fill in

Every ID below is `0` in `ReplicatedStorage.Shared.Config`. While an ID is 0, the game skips the purchase prompt, shows a "Coming soon" toast and logs one warning. Nothing errors.

**Steps:** create each item in Creator Hub (Experience → Monetization → Passes / Developer Products, or Engagement → Badges). Then paste the ID into the `Config` line shown, replacing the `0`. Prices are suggestions taken from the build plan.

## Game passes (`Config.Passes.<Key>.id`)

| Key | Suggested name | Price (R$) | Description |
|---|---|---|---|
| BigBellyVial | Big Belly Vial | 199 | +20 Fizz Gauge cap at Casual tables. Ranked tables stay fair: no effect there. |
| GlimmerX2 | Glimmer x2 | 249 | Earn double Glimmer from every match, forever. |
| VipLab | VIP Lab | 299 | Host private tables with custom rules (6/10/15 rounds, specials on/off), gold name and the VIP lounge. |
| HostVoicePack | Host Voice Pack | 99 | Extra quips from Professor Mossbottom. Cosmetic only. |

## Developer products (`Config.Products.<Key>.id`)

| Key | Suggested name | Price (R$) | Description |
|---|---|---|---|
| Revive | Revive | 25 | One revive token: return to a Casual table at 60% gauge. At most one per match. |
| Revive5 | Revive x5 | 99 | Five revive tokens, saved for later matches. |
| Glimmer500 | Pouch of Glimmer | 49 | 500 Glimmer for upgrades. |
| Glimmer1500 | Jar of Glimmer | 129 | 1,500 Glimmer for upgrades. |
| Glimmer5000 | Cauldron of Glimmer | 349 | 5,000 Glimmer for upgrades. |
| FlaskSkin_Emerald | Emerald Flask | 35 | A glowing emerald skin for your flasks. |
| KoAnim_Frog | Froggy Knockout | 75 | Turn into a startled frog when you tip over. |
| Throne_Gilded | Gilded Throne | 150 | A gold-trimmed seat at every table. |
| NewtColour_Azure | Azure Newt | 50 | Recolour Fizz the newt a bright sky blue. |

## Badges (`Config.Badges.<Key>`)

Badges are free to create (the first few each day), and each needs a 512×512 icon.

| Key | Suggested name | Description |
|---|---|---|
| FirstKO | First Knockout | Tip over at the table for the first time. FASCINATING! |
| IronBelly | Iron Belly | Finish a match without being knocked out. |
| Daredevil | Daredevil | Drink 5 Double flasks in one match. |

## Place IDs (`Config.PlaceIds.<Key>`)

| Key | What to create |
|---|---|
| Lobby | Publish this place (File → Publish to Roblox). Its place ID goes here. |
| Match | Add a second place to the same universe (Asset Manager → Places → Add). Its place ID goes here. Only needed when `Config.SINGLE_PLACE = false`. |

## After pasting IDs
- Test in Studio: purchases use test Robux, and no real charge is made.
- Ranked tables ignore every pass, which is intended.
- Nothing sold is random, so the PolicyService paid-random-item rules don't apply. `MonetizationService.ArePaidRandomItemsRestricted` exists in case random items are ever added.
