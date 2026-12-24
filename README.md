# Online Galactic Conquest for Star Wars Battlefront II (2005)

Play Galactic Conquest online with friends, in co-op or versus, on the Steam version of the game.

## Features

- **Co-op:** everyone is on the same side against the AI, and the host leads the galaxy moves.
- **Versus:** two human sides, no AI. Each side's leader takes turns on the galaxy map.
- **Real online battles:** every Galactic Conquest battle is played as a normal multiplayer match, with each player on their own side.
- **Ways to join:** a waiting room, Find Match, a game browser, join codes, and Join a friend through Steam.
- **Joining during a game:** players can join a game already in progress, and use Rejoin to get back into their last game.
- **Host leaves:** if the host leaves, the next player in line is asked to host so everyone can carry on. If they are gone or say no, the player after them is asked 25 seconds later. Rejoin finds the game however many times its host has changed.
- **Even splits in versus:** both sides can start with half the galaxy.
- **Chat:** on the galaxy screen and in the waiting room (press T).
- **Galaxy setup (Advanced, host):** pick any two different sides (cross-era matchups like Republic vs Empire), and choose each planet's battle map from a scrolling list of every installed map with Conquest (stock or custom); the planet then shows that map's name. Setups can be saved, loaded, and shared as a text code. Players missing a custom map are told which ones (with the host's download links to copy) as soon as they join, and the host is told who is missing what. The setup is locked once the game starts.

## Install

You need the **Steam** version of Star Wars Battlefront II (the "Classic" 2005 game).

**With the installer (easiest):**

1. Download `swbf2-online-gc-<version>-setup.exe` from [Releases](../../releases).
2. Run it. It finds the game's GameData folder in your Steam libraries by itself; click Browse only if it picked the wrong one.
3. Start the game through Steam.

Windows may warn that the installer is from an unknown publisher (it isn't signed). Click **More info**, then **Run anyway**.

**By hand:**

1. Download `swbf2-online-gc-<version>.zip` from [Releases](../../releases). Not the "Source code" files.
2. Extract it into the game's GameData folder:
   `C:\Program Files (x86)\Steam\steamapps\common\Star Wars Battlefront II Classic\GameData`
3. Start the game through Steam.

Everyone in a game needs the same version of the mod.

## How to play

- **Host:** Single Player > Galactic Conquest > Online Galactic Conquest > Host a game. Pick co-op or versus, who can join, and the number of players. Then press Start in the waiting room and pick a galaxy, or load a save (Back to the waiting room returns before the game starts). Advanced (in the waiting room, and on the galaxy list while picking) has the galaxy setup.
- **Join:** Online Galactic Conquest > Join a friend, Join with a code, Browse games, or Find Match.

## Uninstall

If you used the installer, uninstall "Online Galactic Conquest (Star Wars Battlefront II)" from Windows Settings > Apps. Otherwise delete `GameData\dsound.dll` and the `GameData\gct` folder.

## Known issues

- In versus, a battle that loses a player to a disconnect does not restart on its own yet.
- This is a pre-release. If something breaks, please open an issue and attach
  `GameData\gct\gct.log` from each player.

## How it was made

The game has no source code and no online Galactic Conquest, so this mod adds it from the outside.

1. **Learning how Galactic Conquest works.** I pulled the game's own menu and Galactic Conquest scripts out of its data files and decompiled them (Lua 5.0 bytecode, with a small disassembler in `tools/`). That gave a map of every Galactic Conquest screen and how a turn, a battle and a save work (`docs/gc_scripts_map.md`).
2. **Learning the engine.** I used BF2GameExt and the community decompilation project as references for the engine's functions and data, then checked each address against the real game before using it.
3. **Getting into the game.** A small `dsound.dll` loads the mod when the game starts. It checks the game file's hash and turns itself off on any version it doesn't know. It hooks a few engine functions with Microsoft Detours, and adds its own Lua functions and scripts to the game's menus.
4. **Syncing the galaxy.** The host's game is the source of truth. The mod sends the game's own Galactic Conquest save state to players, then live updates after every move. Players' moves go to the host, which checks them against the rules before applying them.
5. **Battles.** Instead of writing new netcode, each battle uses the game's own multiplayer: the host starts a session and players join it through the game's invite path, with teams set from the galaxy.
6. **Steam.** Steam lobbies handle hosting, finding games, join codes and Join a friend.
7. **Security.** Players never send code, everything received is size-checked, names and chat are cleaned, and the host validates every action.
8. **Testing.** Two-machine sessions (a PC and a laptop) every build, reading both logs to track down each bug, along with offline tests of the scripts.

## Building from source

Needs Visual Studio (C++ desktop) and CMake.

```
git clone --recurse-submodules https://github.com/obiben213-design/swbf2-online-gc.git
cd swbf2-online-gc
cmake -S . -B build -A Win32
cmake --build build --config Release
powershell -ExecutionPolicy Bypass -File tools\package.ps1
```

The playable zip ends up in `dist\`.

## Thanks

Huge thanks to the beta testers who played the mod over and over, found the bugs, and sent the logs: **stormy, peridia, snailcrusher, terminator, fiend, porkchop**, and everyone else who helped play test it up to this point.

Code and libraries from other projects are credited in [CREDITS.md](CREDITS.md).

## About

This mod is open source (MIT license), so anyone can read the code, build it themselves, or help improve it.

As a fan, I've wanted online GC for a long, long time, and I thought f it, why not make it myself?
