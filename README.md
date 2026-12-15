# PhosphorHub

Roblox game hubs built on the [Phosphor](https://github.com/EyeSaberYT/Phosphor) UI, plus one loader that
picks the right hub for the game you're in.

## Use

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/main/loader.lua"))()
```

The loader follows you through teleports. Every hub has a settings tab with 5 config slots, auto-save,
`auto_reload` (the hub comes back by itself after a teleport) and server tools: `rejoin`, `server_hop` (the
emptiest server you haven't been in for 30 minutes) and `auto_rejoin` (after a kick or disconnect). Right Shift hides
the window.

## Games

| Game | Script | What it automates |
|---|---|---|
| Steal an Anime Girl Card | [`games/StealAnAnimeGirlCard.lua`](games/StealAnAnimeGirlCard.lua) | grabbing packs (teleport or walking), placing and opening them, the binder, selling, upgrades, rewards, quests, grading, trails, crafting, girl cases, token rain |
| Unscrew Every Screw | [`games/UnscrewEveryScrew.lua`](games/UnscrewEveryScrew.lua) | pulling, walking and selling, tools, buying upgrades, fighting waves and bosses |
| Pet Simulator 99 | [`games/PetSimulator99.lua`](games/PetSimulator99.lua) | farming your best area (no auto farm pass needed), magnet flags or walking for orbs, buying areas, rebirths, hatching your best egg with a share of your coins, equip best, potions, fruits, rank quests (coin jars, comets, flags, potions), upgrade machines (potions, enchants, fruits, with a diamond reserve), free gifts, rank rewards, login streak, afk mode |
| Throw A Frisbee | [`games/ThrowAFrisbee.lua`](games/ThrowAFrisbee.lua) | auto training/boost/rebirth, gear/arms/disc/trail upgrades, egg hatching + best pets, cases, quests/index/event-pass claims, world travel via the game's Bridge, walkspeed, anti-AFK |

Each hub also runs on its own:

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/main/games/StealAnAnimeGirlCard.lua"))()
```

## Add a game

1. Run the loader in the game. It prints `no script for this game - GameId ..., PlaceId ...`.
2. Put the hub in `games/`.
3. Add a line to `GAMES` in [`loader.lua`](loader.lua):

```lua
[1234567890] = {name = "Some Game", url = REPO .. "games/SomeGame.lua"},
```

`GAMES` is keyed by `game.GameId` (every place of a game), `PLACES` by `game.PlaceId` (one place, and it wins
over the game's entry). `false` runs nothing in that place. An entry can also take `file = "..."`, a workspace
file that wins over the url: handy for testing a change before you push it.

## Notes

- Made and tested with Potassium. The hubs use the usual executor functions (`getgc`, `debug.*`,
  `hookfunction`, `fireproximityprompt`, `queue_on_teleport`, file functions).
- GitHub caches raw files for a few minutes, so a push can take that long to show up in game.
- Exploiting breaks Roblox's terms of use. Accounts can get banned; use it on your own account at your own risk.
