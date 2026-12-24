#pragma once

// Addresses in the Steam BattlefrontII.exe that the mod uses.
//
// All values are unrelocated: they assume the .exe sits at 0x400000, the way
// swbf2decomp and BF2GameExt list them. Windows loads the .exe elsewhere
// (gct.log shows the real base), so always go through game_ptr() below.
//
// game_ptr() turns one of these into a usable pointer.
//
// These are only valid for the exact .exe that exe_check.cpp recognizes. The
// mod turns itself off for any other .exe, so no pattern scan is needed; every
// hook is still checked against the bytes on disk before it is installed.
//
// Source key: D = swbf2decomp ("FUNCTION/GLOBAL: SWBF2 0x..." comments),
//             B = BF2GameExt PatcherDLL/src/core/game_addrs.hpp (namespace steam)

#include <cstdint>

namespace addr {

constexpr uintptr_t kUnrelocatedBase = 0x00400000;

// ---- Functions hooked with Detours ------------------------------------------

// LuaHelper::InitState(): opens the Lua state and standard libraries. Runs when
// the shell (menus, Galactic Conquest map) and each battle start their Lua
// environment. BF2GameExt hooks it too; the two hooks stack. (D LuaHelper.cpp, B init_state)
constexpr uintptr_t LuaHelper_InitState = 0x005A0CE0;

// GameState::Update(): called once per frame by the main loop in WinMain, in
// menus and in battle, always on the game's main thread. (D GameState.cpp, pcMain.cpp)
constexpr uintptr_t GameState_Update = 0x0053AE90;
// The game loop's one call to GameState::Update (E8 rel32). The mod's frame
// hook goes here, so the function itself stays as it is for other mods that
// hook its first bytes (Fusion Cutter does).
constexpr uintptr_t GameLoop_CallUpdate = 0x00617A97;

// ---- ScriptCB tables ---------------------------------------------------------
// Arrays of {const char* name, lua_CFunction fn} that the game registers as Lua
// globals at startup. Swapping a pointer in a table wraps that Lua function
// without changing any game code. (D LuaCallbacks*.cpp)

constexpr uintptr_t sCallbacks = 0x007E69E0;          // 91 entries (D LuaCallbacks.cpp)
constexpr unsigned sCallbacksCount = 91;
constexpr uintptr_t sMissionCallbacks = 0x007E7380;   // 220 entries (D LuaCallbacks_Mission.cpp)
constexpr unsigned sMissionCallbacksCount = 220;
constexpr uintptr_t ReadDataFile = 0x0058AC50;        // mission scripts load their data (D)
constexpr uintptr_t sLoadSaveCallbacks = 0x007E7170;  // 64 entries (D LuaCallbacks_LoadSave.cpp)
constexpr unsigned sLoadSaveCallbacksCount = 64;
constexpr uintptr_t sNetCallbacks = 0x007E7A60;       // 135 entries (D LuaCallbacks_Net.cpp)
constexpr unsigned sNetCallbacksCount = 135;

// ---- Lua functions wrapped through those tables -----------------------------

constexpr uintptr_t ScriptCB_EnterMission = 0x0057F060;         // battle launch from the shell (D)
constexpr uintptr_t ScriptCB_GetLastBattleVictory = 0x0057FAF0; // Lua reads the battle result (D)
constexpr uintptr_t ScriptCB_SaveMetagameState = 0x0058A1A0;    // GC state saved (D)
constexpr uintptr_t ScriptCB_LoadMetagameState = 0x0058A1C0;    // GC state loaded (D)
constexpr uintptr_t ScriptCB_BeginLobby = 0x00591F30;           // host a multiplayer game (D)
constexpr uintptr_t ScriptCB_LaunchLobby = 0x00592860;          // host starts the match (D)

// ---- Lua 5.0.2 API inside the .exe (all __cdecl, as BF2GameExt calls them) ---
// Numbers are float in this build (LUA_NUMBER), so pass IDs as strings.

constexpr uintptr_t lua_gettop = 0x0069BBA0;     // (D lapi.cpp, B)
constexpr uintptr_t lua_settop = 0x0069C400;     // (D, B)
constexpr uintptr_t lua_insert = 0x0069BC00;     // (D, B)
constexpr uintptr_t lua_gettable = 0x0069BB60;   // (D, B)
constexpr uintptr_t lua_settable = 0x0069C3D0;   // (D, B)
constexpr uintptr_t lua_pushlstring = 0x0069C000; // (D, B)
constexpr uintptr_t lua_pushcclosure = 0x0069BF30; // (D, B)
constexpr uintptr_t lua_tostring = 0x0069C5B0;   // returns no length on Steam (D, B)
constexpr uintptr_t lua_pushnil = 0x0069C040;    // (D, B)
constexpr uintptr_t lua_pushboolean = 0x0069BF10; // (D, B)
constexpr uintptr_t lua_type = 0x0069C680;       // (D, B)
constexpr uintptr_t lua_pcall = 0x0069BEB0;      // (D, B)
constexpr uintptr_t lua_next = 0x0069BE70;       // (D, B)
constexpr uintptr_t lua_tonumber = 0x0069C510;   // returns float (D, B)
constexpr uintptr_t lua_toboolean = 0x0069C4D0;  // (D, B)
constexpr uintptr_t lua_newtable = 0x0069BDB0;   // (D, B)
constexpr uintptr_t lua_rawset = 0x0069C1E0;     // (D, B)
constexpr uintptr_t lua_checkstack = 0x0069B8E0; // (D, B)
constexpr uintptr_t lua_pushnumber = 0x0069C060; // takes float (D, B)
constexpr uintptr_t lua_dobuffer = 0x0069B700;   // load + pcall, errors go to _ALERT (D lauxlib.cpp, B)

constexpr int LUA_GLOBALSINDEX = -10001;
constexpr int LUA_TNIL = 0;
constexpr int LUA_TBOOLEAN = 1;
constexpr int LUA_TNUMBER = 3;
constexpr int LUA_TSTRING = 4;
constexpr int LUA_TTABLE = 5;
constexpr int LUA_TFUNCTION = 6;

// LuaHelper globals: the one lua_State the game uses, and whether it is open.
constexpr uintptr_t LuaHelper_mState = 0x01E579A0;       // lua_State* (D LuaHelper.cpp, B g_lua_state_ptr)
constexpr uintptr_t LuaHelper_mbInitialized = 0x01E5794B; // bool (D LuaHelper.cpp)

// ---- Globals read every frame (read only) -----------------------------------

constexpr uintptr_t GameState_mCurrentStateHash = 0x01E563B8; // unsigned int (D GameState.cpp)
constexpr uintptr_t GameLoop_mbMetagameRules = 0x01E56033;    // bool (D GameLoop.cpp)

// ---- Multiplayer session (battle handoff, Phase 6) ---------------------------
// The Galaxy lobby ID of the game this machine is hosting, set once the lobby
// exists. Read only. (D NetSetup.cpp GLOBAL, read by NetMatch::GetSessionId)
constexpr uintptr_t netCreatedLobbyId = 0x01EE7D50;            // unsigned __int64
constexpr uintptr_t NetMatch_GetSessionId = 0x005D7890;        // reads it (D)
// The Galaxy lobby state on a joining machine (read only, for the log):
// 3 while a lobby join is pending; the lobby entered and the join result.
constexpr uintptr_t netLobbyState = 0x01E65040;                // int (D NetSetup.cpp GLOBAL)
constexpr uintptr_t netEnteredLobbyId = 0x01EE7D40;            // unsigned __int64 (D)
constexpr uintptr_t netConnectState = 0x01E65034;              // int (D)
constexpr uintptr_t Galaxy_OnLobbyEntered = 0x005D4DB0;        // writes all three (D gfGalaxy.cpp)
// How many lobbies the online service returned for the last server list.
constexpr uintptr_t gListedLobbyCount = 0x01E65044;            // unsigned int (D gfGalaxy.cpp)
constexpr uintptr_t Galaxy_OnLobbyList = 0x005D4DF0;           // writes it (D)

// Respawn time. The Lua SetSpawnDelay functions force 15 s in online games, so
// the mod calls the spawn manager directly. (D SpawnManager.cpp)
constexpr uintptr_t SpawnManager_sInstance = 0x01EAFB34;       // SpawnManager*
constexpr uintptr_t SpawnManager_SetSpawnDelay = 0x0064E290;   // thiscall (float cycle, float slot, int team)
constexpr uintptr_t Lua_SetSpawnDelayTeam = 0x0058C690;        // uses both (for the check)
// Waiting for players before an online battle starts ("pre-game"). The host
// ends it the way pressing jump does on a host. (D NetGame.cpp)
constexpr uintptr_t netPreGameStartTime = 0x01FA8784;          // float
constexpr uintptr_t netPreGameTimeMax = 0x007E8E60;            // int, seconds
constexpr uintptr_t NetGame_HostChangePregame = 0x005C4080;    // uses both (for the check)
// The menus' background movie (D GameMovie.cpp). The menus reopen it as they
// finish loading, by the file name the menus' start-up script set; with no
// name (that script stopped early) the game read a null pointer and closed.
// CNetFindGame::RemoveGameByAddress's loop (D NetSetup.cpp). The stock loop
// never moves past the first game in the server list, so removing any other
// game froze the game. Fix by Alpha5k (FC-Plugins, MIT), applied as bytes.
constexpr uintptr_t NetFindGame_RemoveLoop = 0x005DED8A;       // 42 bytes, no relocations
constexpr uintptr_t GameMovie_Open = 0x00534550;               // cdecl void (), reads sFilename
constexpr uintptr_t GameMovie_sFilename = 0x01E56284;          // char*
// The memory pool for the auto-turret bonus (D EntityDefenseGridTurret.cpp).
// Only the battle host's game sizes it (BonusManager::InitialUpdate is skipped
// on a joining machine), so a joining machine has room for none.
constexpr uintptr_t EntityDefenseGridTurret_sMemoryPool = 0x01EBB940;
// The hero system (D NetGame.cpp), indexed by team (0..2). netHeroAIID is the
// AI character that is the team's hero; the game never fills it in an online
// game (it skips AI when picking a hero), so the leader bonus gives an AI team
// no leader. Checked against BonusManager::UpdateTeamBonusLeader, which uses
// them all.
constexpr uintptr_t netHeroNextPlayerID = 0x01E62EC8;   // int[3]
constexpr uintptr_t netHeroUnlocked = 0x01E62EE0;       // bool[3]
constexpr uintptr_t netHeroPlayerID = 0x01E62EF0;       // int[3]
constexpr uintptr_t netHeroAIID = 0x01E62F00;           // int[3]
constexpr uintptr_t netHeroFirstUnlocked = 0x01E62F14;  // bool[3]
constexpr uintptr_t BonusManager_UpdateTeamBonusLeader = 0x0044C8D0;
// Whether this machine reads and writes the hero part of the battle's network
// data (D NetGame.cpp). The leader bonus sets it on the host only, mid-game;
// a player with it off then read the host's hero data as the next thing in
// the packet, and froze. Checked against AloHeroData::Read, whose first test
// is this flag, and the leader bonus, which sets it.
constexpr uintptr_t netHeroesEnabled = 0x01E62EE3;     // bool
constexpr uintptr_t AloHeroData_Read = 0x005C5A20;

// The online "auto-assign teams" setting (D NetGame.cpp). While it is off, a
// player can change sides during the battle (the other side's emblem on the
// class screen, Back to the side select) and the host takes any side a spawn
// asks for. While it is on, the side select offers only Auto. Checked against
// GameLoop::GetCanSwitchSides and ScriptCB_GetAutoAssignTeams, which read it.
constexpr uintptr_t netAutoAssignTeams = 0x007E802D;   // bool
constexpr uintptr_t GameLoop_GetCanSwitchSides = 0x00533560;
constexpr uintptr_t ScriptCB_GetAutoAssignTeams = 0x00591930;
// The side select's choice (D NetGame.cpp): reads ifs_sideselectN.CurButton
// at the moment of the click ("team1" 1, "team2" 2, "auto" 3, "spec" 4).
// Checked as the function SpawnDisplay::AcceptSideSelect calls.
constexpr uintptr_t SpawnDisplay_GetTeamSelection = 0x005CBC00;
constexpr uintptr_t SpawnDisplay_AcceptSideSelect = 0x005CBE10;
// Each online player's "start team" (D NetGame.cpp): netPlayers[i].isTeam1.
// The host's game gives players start teams by balancing when they join (the
// host got team 2, the first player team 1), and uses them to create, spawn
// and move players (a hero respawn too), so a player was put on the other
// side whatever side they picked. The field and the size of an entry are read
// from GetStartTeam's code (which reads the field) and confirmed in
// SetStartTeam's (which writes it); the functions themselves are not called.
constexpr uintptr_t netPlayers = 0x01ECDAA0;             // NetPlayer[64]
constexpr uintptr_t NetGame_GetStartTeam = 0x005C4480;
constexpr uintptr_t NetGame_SetStartTeam = 0x005C44B0;
// A player's name in the same entries (the Steam persona): read from
// GetPlayerName's code, which returns its address (D NetGame.cpp).
constexpr uintptr_t NetGame_GetPlayerName = 0x005C36A0;

constexpr unsigned kStateHashMission = 0x8FF60339; // "mission"
constexpr unsigned kStateHashShell = 0x11E1FC01;   // "shell"

} // namespace addr

// Where Windows actually loaded the .exe. Set once in hooks_install.
extern uintptr_t g_exe_base;

template <class T>
inline T game_ptr(uintptr_t unrelocated)
{
   return (T)(unrelocated - addr::kUnrelocatedBase + g_exe_base);
}
