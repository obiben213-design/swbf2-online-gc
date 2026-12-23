# Credits

## Beta testers

stormy, peridia, snailcrusher, terminator, fiend, porkchop, and everyone else who helped play test the mod up to this point.

## Opus and RNNoise (Xiph.Org Foundation and contributors)

https://opus-codec.org and https://gitlab.xiph.org/xiph/rnnoise

The mod's own voice chat microphone (0.9.70) compresses voice with the Opus codec and removes background noise with RNNoise. Both are used under their BSD licenses. They are downloaded and built with the mod (`CMakeLists.txt`), and their license files come with every release in `gct\licenses` (`opus-COPYING.txt`, `rnnoise-COPYING.txt`).

## Alpha5k, FC-Plugins (Multiplayer GC)

https://github.com/Alpha5k/FC-Plugins

Parts of this mod come from or are adapted from Alpha5k's FC-Plugins, used under its MIT license (below):

- The server list "remove a game" fix (`src/gct/hooks.cpp`, `fix_server_list_remove_loop`): the stock loop never moved past the first game, so removing any other froze the game.
- The lobby details shown in the online game browser (turn, sides, how the galaxy is won, difficulty), adapted from MPGC's host summary (`scripts/online.lua`, `lobby_info`).
- The galaxy chat's layout (lines, time on screen, position), taken from MPGC's chat HUD (`scripts/chat.lua`).
- The turn time limit (1 to 10 minutes, set by the host) and the 60 second bonus card limit, with the time left on screen, following MPGC's decision timers (`scripts/shell.lua`, `gct_turn_clock`).
- Five fixes for the game's multiplayer (`src/gct/battle_fixes.cpp`), from FC-Plugins' InactiveWindowFix, HostRandomStateFix, NameBugFix, SpawnJumpFix and MapHangFix. NameBugFix, SpawnJumpFix and MapHangFix are moved from the GOG dedicated server to the same code in the Steam game; MapHangFix waits 10 seconds instead of 100 checks.
- Nine more of them in the same file, from UnlimitedBandwidth, LateUpdateRecovery, DistanceLagFix, ObjectBudget, DoorCorpseFix, SaberSoundFix, InfiniteSprintPatch, SpeedpackPatch and VoteExploitFix. DistanceLagFix, ObjectBudget, InfiniteSprintPatch, SpeedpackPatch and VoteExploitFix are moved from the GOG dedicated server to the same code in the Steam game.
- The waiting room laid out like the game's lobby list (player, side and ping columns), following MPGC's lobby player list (`scripts/online.lua`, `room_refresh`).

```
MIT License

Copyright (c) 2026 Fusion Cutter contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
