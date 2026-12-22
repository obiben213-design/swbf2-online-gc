#pragma once

// Battle handoff (Phase 6): lets the Lua scripts read the multiplayer session
// this machine hosts and help a player's game join it from the server browser.

#include <cstddef>
#include <cstdint>

struct lua_State;

// Checks that the session globals are where this .exe's code reads them.
// Call once after g_exe_base is set. Returns false (and logs) if not.
bool battle_init();
void battle_start_teams_config(const char* ini_path);
void battle_register(lua_State* L);

// True while a player's game should read "no battle result" (-1): set by Lua
// before a player joins an online battle, cleared when its galaxy is back.
bool battle_ignore_result();

// The battle result the game had while results were ignored (players).
void battle_note_real_result(float winner);

// True while the host's own "start now" in the wait before a battle is off.
bool battle_hold_pregame();

// A surrender's result for the galaxy (1 or 2), or 0 for none.
int battle_forced_result();

// True if the side select's accept calls SpawnDisplay::GetTeamSelection
// where the mod expects (checked before hooking it).
bool battle_side_select_found();
// In a battle: where the player with this in-game name is, and their team.
// False if they have no soldier right now (dead, not spawned) or positions
// cannot be read.
// axes (optional, 6 floats): the soldier's right and up directions, all 0
// when they could not be read.
bool battle_player_spot(const char* name, float pos[3], int* team, float* axes = nullptr);

// This machine's faction's team in the current battle (1 or 2), or 0 if not
// known. The side select's choice is turned into it (see hooks.cpp).
int battle_want_team();

// Every frame: in a co-op GC battle, writes the team as every player's start
// team (if the field was found). Nothing otherwise.
void battle_apply_start_team();

// True if the first `len` bytes of the game function at `func` load `global`
// (checked before relying on an address).
bool battle_code_refers_to(uintptr_t func, uintptr_t global, size_t len);
