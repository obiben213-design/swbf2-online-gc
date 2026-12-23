#include "battle.hpp"

#include <windows.h>
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "game_addrs.hpp"
#include "log.hpp"
#include "lua_api.hpp"
#include "../net/net.hpp"

namespace {

bool g_ready = false;
bool g_spawn_ready = false;
// Offsets of SpawnManager::mCycleDelay and mSlotDelay, read from the game's
// own SetSpawnDelay code (the mod writes the values; it does not call game
// functions, whose calling conventions the optimizer may have changed).
uint32_t g_cycle_off = 0;
uint32_t g_slot_off = 0;
bool g_pregame_ready = false;
bool g_hold_pregame = false; // the host's "start now" is ignored
bool g_hero_ready = false;    // the hero slots were found
bool g_heroes_flag_ready = false; // the heroes-enabled flag was found
bool g_sides_ready = false;   // the auto-assign setting was found
int g_sides_lock = -1;        // last value written (-1 none)
int g_want_team = 0;          // this machine's team in the battle (0 unknown)
bool g_want_all = false;      // co-op: every human player belongs on that team

// The start-team field, found in the game's code by battle_init.
uintptr_t g_start_field = 0;   // relocated address of netPlayers[0].isTeam1
uint32_t g_start_stride = 0;   // bytes per player entry
uintptr_t g_name_field = 0;    // relocated address of netPlayers[0].name

// Versus: each player's side, by the name the game gives them in a battle.
struct NamedTeam { char name[32]; int team; bool seen; };
NamedTeam g_named[64];
int g_named_count = 0;

// MemoryPool layout (D RedMemoryPool.h): a list node, then char mLabel[32],
// then mSize, mCount, mGrow, mUsed, mHeap, mPool. The game names the pool as
// it starts up (after this mod loads), so the name is looked for when it is
// needed, not at load.
constexpr unsigned kJoinTurrets = 32; // more than any map has command posts
static const char kPoolName[] = "EntityDefenseGridTurret";

// Where the pool's name starts, or -1 if it is not there.
static int find_pool_label(const uint8_t* pool)
{
   for (int at = 0; at <= 64; at += 4) {
      if (memcmp(pool + at, kPoolName, sizeof(kPoolName)) == 0) return at;
   }
   return -1;
}

// A joining machine: room for the host's auto-turrets, set before the battle
// loads (the game builds its pools from these counts as the battle loads;
// only the battle host's game sizes this one itself).
void prepare_turret_pool()
{
   uint8_t* pool = game_ptr<uint8_t*>(addr::EntityDefenseGridTurret_sMemoryPool);
   const int label = find_pool_label(pool);
   if (label < 0) {
      log_line("Battle: auto-turret pool not found; joining without room for auto-turrets");
      return;
   }
   const unsigned size = *(const unsigned*)(pool + label + 32);
   unsigned* count = (unsigned*)(pool + label + 36);
   void* memory = *(void**)(pool + label + 52);
   if (size == 0 || size > 0x10000) {
      log_line("Battle: auto-turret pool looks wrong (item size %u); left alone", size);
      return;
   }
   if (memory != nullptr) {
      log_line("Battle: auto-turret pool already made (room for %u); left alone", *count);
   } else if (*count < kJoinTurrets) {
      log_line("Battle: room for %u auto-turrets made here (was %u)", kJoinTurrets, *count);
      *count = kJoinTurrets;
   } else {
      log_line("Battle: room for %u auto-turrets here already", *count);
   }
}
bool g_ignore_result = false;
float g_real_result = -1.0f;
int g_forced_result = 0; // a surrender: the winning team, or 0

// True if the first `len` bytes of the function at `func` contain the
// relocated address of `global` as a 4-byte operand. Every game function the
// mod relies on here is a few instructions long and loads the global directly.
bool code_refers_to(uintptr_t func, uintptr_t global, size_t len)
{
   const uint8_t* code = game_ptr<const uint8_t*>(func);
   const uint32_t want = (uint32_t)game_ptr<uintptr_t>(global);
   for (size_t i = 0; i + 4 <= len; i++) {
      uint32_t v;
      memcpy(&v, code + i, 4);
      if (v == want) return true;
   }
   return false;
}

// True if the function at `func` calls `target` (E8 rel32) in its first `len`
// bytes.
bool code_calls(uintptr_t func, uintptr_t target, size_t len)
{
   const uint8_t* code = game_ptr<const uint8_t*>(func);
   const uintptr_t want = game_ptr<uintptr_t>(target);
   for (size_t i = 0; i + 5 <= len; i++) {
      if (code[i] != 0xE8) continue;
      int32_t rel;
      memcpy(&rel, code + i + 1, 4);
      if ((uintptr_t)(code + i + 5) + (intptr_t)rel == want) return true;
   }
   return false;
}

uint64_t created_lobby()
{
   uint64_t id;
   memcpy(&id, game_ptr<const void*>(addr::netCreatedLobbyId), sizeof(id));
   return id;
}

// GCT_BattleSession(): the session this machine is hosting, as a decimal
// string (Lua numbers cannot hold 64 bits), or nil if there is none yet.
int __cdecl GCT_BattleSession(lua_State* L)
{
   const uint64_t id = g_ready ? created_lobby() : 0;
   if (id == 0) {
      lua::pushnil(L);
      return 1;
   }
   char text[24];
   snprintf(text, sizeof(text), "%llu", (unsigned long long)id);
   lua::pushstring(L, text);
   return 1;
}

// GCT_BattlePrepareJoin(): what a joining machine needs before it joins a
// battle from the server list.
int __cdecl GCT_BattlePrepareJoin(lua_State* /*L*/)
{
   prepare_turret_pool();
   return 0;
}

static bool g_galaxy_ready = false;
static bool g_listed_ready = false;

// GCT_BattleGalaxyState(): the game's Galaxy lobby state on this machine, for
// the log: lobby state (3 = a join is pending), the lobby entered (decimal
// string, nil if none), the join result (0 = joined) and how many games the
// online service returned for the last server list (nil if not readable).
// Nothing if the addresses do not check out.
int __cdecl GCT_BattleGalaxyState(lua_State* L)
{
   if (!g_galaxy_ready) return 0;
   int state, result;
   uint64_t entered;
   memcpy(&state, game_ptr<const void*>(addr::netLobbyState), sizeof(state));
   memcpy(&entered, game_ptr<const void*>(addr::netEnteredLobbyId), sizeof(entered));
   memcpy(&result, game_ptr<const void*>(addr::netConnectState), sizeof(result));
   lua::pushnumber(L, (float)state);
   if (entered) {
      char text[24];
      snprintf(text, sizeof(text), "%llu", (unsigned long long)entered);
      lua::pushstring(L, text);
   } else {
      lua::pushnil(L);
   }
   lua::pushnumber(L, (float)result);
   if (g_listed_ready) {
      unsigned int listed;
      memcpy(&listed, game_ptr<const void*>(addr::gListedLobbyCount), sizeof(listed));
      lua::pushnumber(L, (float)listed);
   } else {
      lua::pushnil(L);
   }
   return 4;
}

// GCT_BattleIgnoreResult(on): while on, ScriptCB_GetLastBattleVictory reads -1
// (no result), so a player's own copy of the galaxy does not apply a battle
// result; the host sends the galaxy with the result in it.
int __cdecl GCT_BattleIgnoreResult(lua_State* L)
{
   const bool on = lua::toboolean(L, 1) != 0;
   if (on == g_ignore_result) return 0;
   g_ignore_result = on;
   log_line("Battle: own battle results %s", g_ignore_result ? "ignored (the host's count)" : "used");
   return 0;
}

// GCT_BattleSpawnDelay(seconds): respawn wait for both teams in this battle.
// Clamped to 1..15 s.
int __cdecl GCT_BattleSpawnDelay(lua_State* L)
{
   float seconds = lua::tonumber(L, 1);
   if (!(seconds >= 1.0f)) seconds = 1.0f;
   if (seconds > 15.0f) seconds = 15.0f;
   uint8_t* spawns = g_spawn_ready ? *game_ptr<uint8_t**>(addr::SpawnManager_sInstance) : nullptr;
   if (!spawns) {
      lua::pushboolean(L, 0);
      return 1;
   }
   for (int team = 1; team <= 2; team++) {
      float* cycle = reinterpret_cast<float*>(spawns + g_cycle_off) + team;
      *cycle = seconds;
   }
   lua::pushboolean(L, 1);
   return 1;
}

// Finds the two array stores in SetSpawnDelay: [reg + reg*4 + disp32], first
// mCycleDelay then mSlotDelay, 8 floats apart (Team::kMaxTeams = 8).
bool find_spawn_offsets()
{
   const uint8_t* code = game_ptr<const uint8_t*>(addr::SpawnManager_SetSpawnDelay);
   uint32_t found[4] = {};
   int n = 0;
   for (int i = 0; i + 4 <= 32 && n < 4; i++) {
      // The store instruction: movss [..],xmm (F3 0F 11), mov [..],reg (89) or
      // fstp [..] (D9 /3).
      int at = -1;
      if (code[i] == 0xF3 && code[i + 1] == 0x0F && code[i + 2] == 0x11) {
         at = i + 3;
      } else if (code[i] == 0x89 || (code[i] == 0xD9 && ((code[i + 1] >> 3) & 7) == 3)) {
         at = i + 1;
      }
      if (at < 0 || at + 2 >= 32) continue;
      const uint8_t modrm = code[at], sib = code[at + 1];
      if ((modrm & 7) != 4 || (sib >> 6) != 2) continue; // [base + index*4 + disp]
      const uint8_t mod = modrm >> 6;
      if (mod == 1) {
         found[n++] = code[at + 2]; // disp8
         i = at + 2;
      } else if (mod == 2 && at + 6 <= 32) {
         memcpy(&found[n++], code + at + 2, 4); // disp32
         i = at + 5;
      }
   }
   if (n >= 2 && found[1] == found[0] + 32 && found[0] > 0 && found[0] < 0x4000) {
      g_cycle_off = found[0];
      g_slot_off = found[1];
      return true;
   }
   char hex[32 * 3 + 1] = {};
   for (int i = 0; i < 32; i++) snprintf(hex + i * 3, 4, "%02X ", code[i]);
   log_line("Battle respawn time: SetSpawnDelay code not as expected: %s", hex);
   return false;
}

// GCT_BattleHero(team): the team's hero slots: unlocked (true/false), and the
// player, next player and AI character that hold it (-1 for none).
int __cdecl GCT_BattleHero(lua_State* L)
{
   const int team = (int)lua::tonumber(L, 1);
   if (!g_hero_ready || team < 1 || team > 2) return 0;
   lua::pushboolean(L, game_ptr<const bool*>(addr::netHeroUnlocked)[team] ? 1 : 0);
   lua::pushnumber(L, (float)game_ptr<const int*>(addr::netHeroPlayerID)[team]);
   lua::pushnumber(L, (float)game_ptr<const int*>(addr::netHeroNextPlayerID)[team]);
   lua::pushnumber(L, (float)game_ptr<const int*>(addr::netHeroAIID)[team]);
   return 4;
}

// GCT_BattleBlockHero(team): host only, called every frame for a team with no
// leader bonus. The leader bonus turns on the game's multiplayer hero system,
// whose own rules unlocked a hero for the other team too (0.9.61: the CIS got
// Count Dooku when only the Republic had bought the bonus). This keeps that
// team's hero locked: no hero is waiting for a player to spawn as. A
// hero already on the field is left alone (it ends when it dies).
int __cdecl GCT_BattleBlockHero(lua_State* L)
{
   static bool logged[3] = {};
   const int team = (int)lua::tonumber(L, 1);
   if (!g_hero_ready || team < 1 || team > 2) return 0;
   bool* unlocked = game_ptr<bool*>(addr::netHeroUnlocked);
   int* next = game_ptr<int*>(addr::netHeroNextPlayerID);
   if (unlocked[team] || next[team] != -1) {
      if (!logged[team]) {
         logged[team] = true;
         log_line("Battle: team %d has no leader bonus; its hero is kept locked", team);
      }
      unlocked[team] = false;
      next[team] = -1;
   }
   return 0;
}

// GCT_BattleSetAIHero(team, character): host only. Makes an AI character the
// team's hero; the game gives it the hero class the next time it spawns, and
// clears the slot when the hero dies. Only into an empty slot.
int __cdecl GCT_BattleSetAIHero(lua_State* L)
{
   const int team = (int)lua::tonumber(L, 1);
   const int who = (int)lua::tonumber(L, 2);
   bool ok = g_hero_ready && (team == 1 || team == 2) && who >= 0 && who < 600;
   int* ai = game_ptr<int*>(addr::netHeroAIID);
   ok = ok && ai[team] == -1 && game_ptr<const int*>(addr::netHeroPlayerID)[team] == -1 &&
        game_ptr<const int*>(addr::netHeroNextPlayerID)[team] == -1;
   if (ok) {
      ai[team] = who;
      log_line("Battle: AI character %d is team %d's leader (it spawns as the hero)", who, team);
   }
   lua::pushboolean(L, ok ? 1 : 0);
   return 1;
}



// GCT_BattleHeroesOn(): a player's game, in a battle where a side has the
// leader bonus. Turns on the hero part of the battle's network data, as the
// leader bonus does on the host, so both read and write the same packets.
// Returns true if it is on.
int __cdecl GCT_BattleHeroesOn(lua_State* L)
{
   if (!g_heroes_flag_ready) {
      lua::pushboolean(L, 0);
      return 1;
   }
   // GCT_BattleHeroesOn(false): off, at the start of a battle without the
   // leader bonus (a flag left on from the last battle would read data the
   // host does not send).
   const bool on = lua::gettop(L) < 1 || lua::toboolean(L, 1);
   bool* flag = game_ptr<bool*>(addr::netHeroesEnabled);
   if (*flag != on) {
      *flag = on;
      log_line("Battle: hero data turned %s here (%s)", on ? "on" : "off",
               on ? "a side has the leader bonus" : "no side has the leader bonus");
   }
   lua::pushboolean(L, on ? 1 : 0);
   return 1;
}

// GCT_BattleSetHeroPlayer(team, peer): host only. Gives the team's unlocked,
// empty hero slot to that player, by their entry in the game's player table.
// With one player on the team the game picks that player itself; with two or
// more it picks among equal scores at random each frame until one has
// spawned, and battles with the leader bonus on such a team froze. The game
// then makes this player the hero when they spawn. Returns true if set.
int __cdecl GCT_BattleSetHeroPlayer(lua_State* L)
{
   const int team = (int)lua::tonumber(L, 1);
   const char* id = lua::tostring(L, 2);
   bool ok = g_hero_ready && g_name_field && g_start_stride && (team == 1 || team == 2) && id;
   int index = -1;
   if (ok) {
      char* end = nullptr;
      const unsigned long long v = strtoull(id, &end, 10);
      const std::string name = (end && !*end && v) ? net_game_name((PeerId)v) : std::string();
      for (int i = 0; i < 64 && !name.empty() && index < 0; i++) {
         char entry[32];
         memcpy(entry, reinterpret_cast<const char*>(g_name_field + (uintptr_t)i * g_start_stride), 31);
         entry[31] = 0;
         if (name == entry) index = i;
      }
   }
   int* next = game_ptr<int*>(addr::netHeroNextPlayerID);
   ok = ok && index >= 0 && game_ptr<const bool*>(addr::netHeroUnlocked)[team] &&
        game_ptr<const int*>(addr::netHeroPlayerID)[team] == -1 && next[team] == -1 &&
        game_ptr<const int*>(addr::netHeroAIID)[team] == -1;
   if (ok) {
      next[team] = index;
      log_line("Battle: player entry %d is team %d's leader (the hero when they spawn)", index, team);
   }
   lua::pushboolean(L, ok ? 1 : 0);
   return 1;
}

// GCT_BattleHoldPregame(on): host only. While on, the game's own "start now"
// (the host pressing jump in the wait before the battle) does nothing.
int __cdecl GCT_BattleHoldPregame(lua_State* L)
{
   const bool on = lua::toboolean(L, 1) != 0;
   if (on != g_hold_pregame) {
      g_hold_pregame = on;
      log_line(on ? "Battle: the host's start key is off until everyone has loaded"
                  : "Battle: the host's start key is back on");
   }
   return 0;
}

// GCT_BattleLockSides(on): on stops this machine's player from changing sides
// (and, on the host, makes the host keep each player on the side they first
// spawned on); off lets the side select offer both sides. The game puts the
// setting back when the battle ends. Returns true if it was set.
int __cdecl GCT_BattleLockSides(lua_State* L)
{
   const bool on = lua::toboolean(L, 1) != 0;
   if (g_sides_ready) {
      volatile uint8_t* flag = game_ptr<volatile uint8_t*>(addr::netAutoAssignTeams);
      if ((*flag != 0) != on) *flag = on ? 1 : 0;
      if (g_sides_lock != (on ? 1 : 0)) {
         g_sides_lock = on ? 1 : 0;
         log_line(on ? "Battle: sides locked (no switching sides from here on)"
                     : "Battle: sides open for the side select");
      }
   }
   lua::pushboolean(L, g_sides_ready ? 1 : 0);
   return 1;
}

// GCT_BattleWantTeam(team): this machine's faction's team on the battle map
// (1 or 2); 0 or nil clears it. The side select can then only pick that team
// (or spectate), whatever the mouse was over when it was clicked.
// GCT_BattleWantTeam(team, everyone): with everyone true (co-op, every
// human on one side), every player's start team is that team too.
int __cdecl GCT_BattleWantTeam(lua_State* L)
{
   const int team = (int)lua::tonumber(L, 1);
   g_want_team = (team == 1 || team == 2) ? team : 0;
   if (!g_want_team) g_named_count = 0; // out of a battle
   const bool all = g_want_team != 0 && lua::toboolean(L, 2) != 0;
   if (all != g_want_all) {
      g_want_all = all;
      if (all) log_line("Battle: every player's start team is team %d (co-op, one side)", g_want_team);
   }
   return 0;
}

// GCT_BattleEndPregame(): host only; starts the battle now instead of waiting
// out the pre-game time, the same as the host pressing jump.
int __cdecl GCT_BattleEndPregame(lua_State* L)
{
   if (g_pregame_ready) {
      const int max = *game_ptr<const int*>(addr::netPreGameTimeMax);
      *game_ptr<volatile float*>(addr::netPreGameStartTime) = -(float)max - 1.0f;
      log_line("Battle: everyone is in, starting now");
   }
   return 0;
}

// GCT_BattleRealResult(): the last battle's winner (1 or 2, -1 none) as the
// game had it, even on a player whose galaxy ignores it.
int __cdecl GCT_BattleRealResult(lua_State* L)
{
   lua::pushnumber(L, g_real_result);
   return 1;
}

// GCT_BattleForceResult(team): the next battle result the galaxy reads is a
// win for `team` (1 or 2), whatever the battle's own state (a surrender).
// 0 or nil clears it.
int __cdecl GCT_BattleForceResult(lua_State* L)
{
   const int team = (int)lua::tonumber(L, 1);
   g_forced_result = (team == 1 || team == 2) ? team : 0;
   if (g_forced_result) log_line("Battle: result set to a win for team %d (surrender)", g_forced_result);
   return 0;
}

// GCT_BattleReady(): true if battle handoff can be used on this .exe.
int __cdecl GCT_BattleReady(lua_State* L)
{
   lua::pushboolean(L, g_ready ? 1 : 0);
   return 1;
}

} // namespace

bool battle_code_refers_to(uintptr_t func, uintptr_t global, size_t len)
{
   return code_refers_to(func, global, len);
}

// GCT_BattlePlayerTeam(peer, team): in versus, that player's side on the
// battle map (1 or 2). GCT_BattlePlayerTeam() clears every one.
int __cdecl GCT_BattlePlayerTeam(lua_State* L)
{
   PeerId peer = 0;
   const char* id = lua::tostring(L, 1);
   const int team = (int)lua::tonumber(L, 2);
   if (!id) {
      g_named_count = 0;
      return 0;
   }
   if ((team != 1 && team != 2) || g_named_count >= 64) return 0;
   char* end = nullptr;
   const unsigned long long v = strtoull(id, &end, 10);
   if (!end || *end || !v) return 0;
   peer = (PeerId)v;
   const std::string name = net_game_name(peer);
   if (name.empty()) return 0;
   for (int n = 0; n < g_named_count; n++) {
      if (name == g_named[n].name) {
         g_named[n].team = team;
         return 0;
      }
   }
   NamedTeam& p = g_named[g_named_count++];
   strncpy(p.name, name.c_str(), 31);
   p.name[31] = 0;
   p.team = team;
   p.seen = false;
   return 0;
}

// The names in the game's own multiplayer player table (netPlayers), which
// the game fills as players connect to its session.
static int table_names(char out[][32], int max)
{
   if (!g_name_field || !g_start_stride) return 0;
   int n = 0;
   for (int i = 0; i < 64 && n < max; i++) {
      const char* raw = reinterpret_cast<const char*>(g_name_field + (uintptr_t)i * g_start_stride);
      memcpy(out[n], raw, 31);
      out[n][31] = 0;
      if (out[n][0]) n++;
   }
   return n;
}

// GCT_BattleTableHas(peer): true if that player's name is in the game's own
// player table (their game has connected to this machine's session), false if
// not, nil if the table cannot be read.
static int __cdecl GCT_BattleTableHas(lua_State* L)
{
   const char* id = lua::tostring(L, 1);
   if (!id || !g_name_field || !g_start_stride) {
      lua::pushnil(L);
      return 1;
   }
   char* end = nullptr;
   const unsigned long long v = strtoull(id, &end, 10);
   if (!end || *end || !v) {
      lua::pushnil(L);
      return 1;
   }
   const std::string name = net_game_name((PeerId)v);
   char names[64][32];
   const int n = table_names(names, 64);
   bool found = false;
   for (int i = 0; i < n && !found; i++) {
      found = !name.empty() && name == names[i];
   }
   lua::pushboolean(L, found ? 1 : 0);
   return 1;
}

// GCT_BattleTableLog(): logs the names in the game's own player table.
static int __cdecl GCT_BattleTableLog(lua_State* /*L*/)
{
   if (!g_name_field || !g_start_stride) {
      log_line("Battle: the game's player list cannot be read here");
      return 0;
   }
   char names[64][32];
   const int n = table_names(names, 64);
   std::string list;
   for (int i = 0; i < n; i++) {
      if (i) list += ", ";
      list += names[i];
   }
   log_line("Battle: the game's own player list has %d name(s)%s%s", n, n ? ": " : "", list.c_str());
   return 0;
}

// GCT_BattlePlayerTeamsCheck(): logs any versus player not found in the
// battle's player entries (their side was left to the game).
int __cdecl GCT_BattlePlayerTeamsCheck(lua_State* L)
{
   if (g_named_count && !g_name_field)
      log_line("Battle: player names not found in the game's code; versus sides left to the game");
   for (int n = 0; n < g_named_count; n++)
      if (!g_named[n].seen) log_line("Battle: %s was not found among the battle's players; side left to the game", g_named[n].name);
   return 0;
}

int battle_want_team()
{
   return g_want_team;
}


// The size of an entry: an "imul reg, r/m, imm32" in the first bytes.
static uint32_t find_stride(const uint8_t* code, size_t len)
{
   for (size_t i = 0; i + 6 <= len; i++) {
      if (code[i] != 0x69) continue;
      const uint8_t m = code[i + 1];
      size_t at = 0;
      if ((m & 0xC0) == 0xC0) at = i + 2;                                       // reg, reg
      else if ((m & 0xC7) == 0x45) at = i + 3;                                  // reg, [ebp+d8] (this game)
      else if ((m & 0xC7) == 0x44 && i + 8 <= len && code[i + 2] == 0x24) at = i + 4; // reg, [esp+d8]
      if (!at || at + 4 > len) continue;
      uint32_t v;
      memcpy(&v, code + at, 4);
      if (v >= 0x100 && v <= 0x1000) return v;
   }
   return 0;
}

static bool contains_u32(const uint8_t* code, size_t len, uint32_t v)
{
   for (size_t i = 0; i + 4 <= len; i++) {
      uint32_t w;
      memcpy(&w, code + i, 4);
      if (w == v) return true;
   }
   return false;
}

// Finds netPlayers[0].isTeam1: an address inside the first entry that
// GetStartTeam reads and SetStartTeam also uses, with the same entry size in
// both. False (nothing written later) if the code is not as expected.
static bool find_start_team_field()
{
   g_start_field = 0;
   g_start_stride = 0;
   g_name_field = 0;
   const uint8_t* get = game_ptr<const uint8_t*>(addr::NetGame_GetStartTeam);
   const uint8_t* set = game_ptr<const uint8_t*>(addr::NetGame_SetStartTeam);
   // Confirmed either in SetStartTeam (it asks for the spectator first; its
   // write comes further in) or by GetStartTeam itself being the whole
   // "return isTeam1 ? 1 : 2" (both return values in its few bytes).
   const uint32_t stride = find_stride(get, 48);
   if (!stride) return false;
   const bool set_same = find_stride(set, 160) == stride;
   static const uint8_t ret1[5] = { 0xB8, 1, 0, 0, 0 }, ret2[5] = { 0xB8, 2, 0, 0, 0 };
   bool has1 = false, has2 = false;
   for (size_t i = 0; i + 5 <= 48; i++) {
      has1 = has1 || !memcmp(get + i, ret1, 5);
      has2 = has2 || !memcmp(get + i, ret2, 5);
   }
   const uint32_t base = (uint32_t)game_ptr<uintptr_t>(addr::netPlayers);
   for (size_t i = 0; i + 4 <= 48; i++) {
      uint32_t v;
      memcpy(&v, get + i, 4);
      if (v < base || v >= base + stride) continue;
      if (!(set_same && contains_u32(set, 160, v)) && !(has1 && has2)) continue;
      g_start_field = game_ptr<uintptr_t>(addr::netPlayers) + (v - base);
      g_start_stride = stride;
      // The name: an address in the first entry, before the start team, in
      // GetPlayerName (which returns it), with the same entry size.
      const uint8_t* name = game_ptr<const uint8_t*>(addr::NetGame_GetPlayerName);
      if (find_stride(name, 32) == stride) {
         for (size_t k = 0; k + 4 <= 32; k++) {
            uint32_t w;
            memcpy(&w, name + k, 4);
            if (w >= base && w + 32 <= v) {
               g_name_field = game_ptr<uintptr_t>(addr::netPlayers) + (w - base);
               break;
            }
         }
      }
      return true;
   }
   return false;
}

// Every frame of a co-op GC battle: every player's start team is the team.
// Versus: every entry whose name is a player's gets that player's side.
// Writes of a start team the game had changed back, counted for the log: the
// game setting them again each frame would mean the two fight each frame.
static int g_start_writes = 0;
static DWORD g_start_writes_since = 0;

static void count_start_write()
{
   g_start_writes++;
   const DWORD now = GetTickCount();
   if (!g_start_writes_since) g_start_writes_since = now;
   if (now - g_start_writes_since >= 5000) {
      if (g_start_writes > 4)
         log_line("Battle: start teams written %d times in the last 5 s (the game keeps changing them back)",
                  g_start_writes);
      g_start_writes = 0;
      g_start_writes_since = now;
   }
}

static void apply_named_teams()
{
   for (int i = 0; i < 64; i++) {
      const char* raw = reinterpret_cast<const char*>(g_name_field + (uintptr_t)i * g_start_stride);
      char name[32];
      memcpy(name, raw, 31);
      name[31] = 0;
      if (!name[0]) continue;
      for (int n = 0; n < g_named_count; n++) {
         NamedTeam& p = g_named[n];
         if (strcmp(p.name, name) != 0) continue;
         volatile uint8_t* f = reinterpret_cast<volatile uint8_t*>(g_start_field + (uintptr_t)i * g_start_stride);
         const uint8_t team1 = p.team == 1 ? 1 : 0;
         if (*f != team1) {
            *f = team1;
            count_start_write();
         }
         if (!p.seen) {
            p.seen = true;
            log_line("Battle: %s is in player entry %d; their side is team %d", p.name, i, p.team);
         }
         break;
      }
   }
}

static bool g_start_teams_on = true; // [Debug] StartTeams=0 in gct.ini (a test)
static bool g_hover_orders = true;   // [Battle] AIVehicleOrders=0 in gct.ini turns them off

void battle_start_teams_config(const char* ini_path)
{
   g_start_teams_on = GetPrivateProfileIntA("Debug", "StartTeams", 1, ini_path) != 0;
   if (!g_start_teams_on) log_line("Debug: StartTeams=0 in gct.ini; battle start teams are left to the game");
   g_hover_orders = GetPrivateProfileIntA("Battle", "AIVehicleOrders", 1, ini_path) != 0;
   if (!g_hover_orders) log_line("Battle: AIVehicleOrders=0 in gct.ini; the host does not send AI soldiers to hover vehicles");
}

void battle_apply_start_team()
{
   if (!g_start_teams_on) return;
   if (!g_want_all && g_named_count && g_start_field && g_name_field) {
      apply_named_teams();
      return;
   }
   if (!g_want_all || !g_start_field) return;
   const uint8_t team1 = g_want_team == 1 ? 1 : 0;
   for (int i = 0; i < 64; i++) {
      volatile uint8_t* f = reinterpret_cast<volatile uint8_t*>(g_start_field + (uintptr_t)i * g_start_stride);
      if (*f != team1) {
         *f = team1;
         count_start_write();
      }
   }
}

// ---- Where a player is (proximity voice) ----
// Character::FindPlayer (0x00429470) reads the character array and its size
// from these; it is checked to do so before they are used.
constexpr uintptr_t kCharacter_FindPlayer = 0x00429470;
constexpr uintptr_t kCharacters = 0x01E30334;     // Character* (0x1B0 bytes each)
constexpr uintptr_t kCharacterLimit = 0x01E30330; // int
constexpr size_t kCharacterSize = 0x1B0, kCharacterPlayerId = 0x130, kCharacterTeam = 0x134, kCharacterUnit = 0x148;
constexpr size_t kSoldierControllable = 0x240, kSoldierPosition = 0x120;
static int g_spot_ready = -1;

static bool spot_check()
{
   if (g_spot_ready < 0) {
      const uint8_t* f = game_ptr<const uint8_t*>(kCharacter_FindPlayer);
      uint32_t a = 0, b = 0;
      memcpy(&a, f + 2, 4);
      memcpy(&b, f + 0x10, 4);
      g_spot_ready = f[0] == 0x8B && f[1] == 0x15 && f[0xE] == 0x3B && f[0xF] == 0x0D &&
                     a == (uint32_t)(uintptr_t)game_ptr<const uint8_t*>(kCharacters) &&
                     b == (uint32_t)(uintptr_t)game_ptr<const uint8_t*>(kCharacterLimit) && g_name_field && g_start_stride;
      log_line("Voice: player positions %s", g_spot_ready ? "found (proximity on in battles)"
                                                          : "not found; everyone is heard at full volume");
   }
   return g_spot_ready == 1;
}

// Reads a soldier's position; a soldier going away while read is caught.
// The soldier's position, and, when axes is given, its right and up
// directions. The position is the last row of the soldier's 4x4 matrix
// (right, up, forward, position, 16 bytes each). The directions are only
// used when they look like one (unit length, at right angles).
static bool read_position(const uint8_t* unit, float pos[3], float* axes = nullptr)
{
   __try {
      const float* p = reinterpret_cast<const float*>(unit - kSoldierControllable + kSoldierPosition);
      pos[0] = p[0];
      pos[1] = p[1];
      pos[2] = p[2];
      if (!(pos[0] == pos[0] && pos[1] == pos[1] && pos[2] == pos[2])) return false; // NaN
      if (axes) {
         const float* r = p - 12; // right
         const float* u = p - 8;  // up
         const float rr = r[0] * r[0] + r[1] * r[1] + r[2] * r[2];
         const float uu = u[0] * u[0] + u[1] * u[1] + u[2] * u[2];
         const float ru = r[0] * u[0] + r[1] * u[1] + r[2] * u[2];
         const bool ok = rr > 0.9f && rr < 1.1f && uu > 0.9f && uu < 1.1f && ru > -0.1f && ru < 0.1f;
         for (int i = 0; i < 3; i++) {
            axes[i] = ok ? r[i] : 0.0f;
            axes[3 + i] = ok ? u[i] : 0.0f;
         }
      }
      return true;
   } __except (1) {
      return false;
   }
}

bool battle_player_spot(const char* name, float pos[3], int* team, float* axes)
{
   if (!name || !name[0] || !spot_check()) return false;
   int index = -1;
   for (int i = 0; i < 64 && index < 0; i++) {
      char entry[32];
      memcpy(entry, reinterpret_cast<const char*>(g_name_field + (uintptr_t)i * g_start_stride), 31);
      entry[31] = 0;
      if (strcmp(entry, name) == 0) index = i;
   }
   if (index < 0) return false;
   const uint8_t* characters = *game_ptr<const uint8_t* const*>(kCharacters);
   const int limit = *game_ptr<const int*>(kCharacterLimit);
   if (!characters || index >= limit) return false;
   const uint8_t* c = characters + (size_t)index * kCharacterSize;
   int id = -1;
   memcpy(&id, c + kCharacterPlayerId, 4);
   if (id != index) return false;
   if (team) memcpy(team, c + kCharacterTeam, 4);
   const uint8_t* unit = nullptr;
   memcpy(&unit, c + kCharacterUnit, sizeof(unit));
   return unit && read_position(unit, pos, axes); // no unit: dead or not spawned yet
}


// ---- Hover vehicles for the AI (0.9.98) ---------------------------------
// In the stock game's online battles the AI never take a hover tank or
// speeder bike that nobody has touched since it spawned (Kashyyyk, Naboo,
// Felucia, Mygeeto...; known since 2018, no fix anywhere). Once a player has
// been in one, or it has moved, they use it. mission.lua puts a nearby AI
// soldier in such a vehicle itself; this lists the hover vehicles for it.
// VehicleManager's host list (D VehicleManager.cpp): ListPool of
// {GameObject*, handle id}, 1200 entries.
static constexpr uintptr_t kHostVehicles = 0x007EC3CC;   // ListPool<PblHandle<GameObject>,int>
static constexpr uintptr_t kClientVehicles = 0x007EC3DC;
static constexpr uintptr_t kVehicleList = 0x01EAFCF4;     // VehicleManager::sVehicles
static constexpr uintptr_t kHoverVtable = 0x0079B960;     // EntityHover (EntityEx part)
static constexpr uintptr_t kLuaPushLightUserdata = 0x0069BFE0;
static bool g_vehicles_ready = false;
using PushLightUserdata_t = void(__cdecl*)(lua_State*, void*);
static PushLightUserdata_t g_push_light = nullptr;

struct VehicleListPool {
   struct Entry {
      uint8_t* object;
      uint32_t handle;
   }* elements;
   int length;
   int peak;
   int pool_size;
};

static constexpr uintptr_t kLuaGetCharacterVehicle = 0x0058FD50; // calls lua_pushlightuserdata

static bool find_vehicle_list()
{
   const VehicleListPool* host = game_ptr<const VehicleListPool*>(kHostVehicles);
   const VehicleListPool* client = game_ptr<const VehicleListPool*>(kClientVehicles);
   const uintptr_t current = *game_ptr<const uintptr_t*>(kVehicleList);
   // lua_pushlightuserdata: the game's GetCharacterVehicle calls it.
   const bool push = code_calls(kLuaGetCharacterVehicle, kLuaPushLightUserdata, 96);
   const bool sizes = host->pool_size == 1200 && client->pool_size == 1200;
   const bool cur = current == 0 || current == (uintptr_t)host || current == (uintptr_t)client;
   if (!push || !sizes || !cur) {
      log_line("Battle hover vehicles: checks: light userdata call %s, list sizes %d/%d, current list %s",
               push ? "found" : "not found", host->pool_size, client->pool_size, cur ? "matches" : "does not match");
      return false;
   }
   g_push_light = game_ptr<PushLightUserdata_t>(kLuaPushLightUserdata);
   return true;
}

// GCT_BattleHovers(): host only. A table of the hover vehicles (as the game's
// own light userdata for them, as GetCharacterVehicle gives), or nil.
int __cdecl GCT_BattleHovers(lua_State* L)
{
   if (!g_vehicles_ready || !g_hover_orders) return 0;
   const VehicleListPool* host = game_ptr<const VehicleListPool*>(kHostVehicles);
   int n = host->length;
   if (n < 0 || n > host->pool_size || !host->elements) return 0;
   const uintptr_t hover = game_ptr<uintptr_t>(kHoverVtable);
   lua::newtable(L);
   int k = 0;
   for (int i = 0; i < n && k < 128; i++) {
      uint8_t* o = host->elements[i].object;
      if (!o || *(const uintptr_t*)o != hover) continue;
      lua::pushnumber(L, (float)++k);
      g_push_light(L, o);
      lua::settable(L, -3);
   }
   return 1;
}

// GCT_BattleBoard(character, vehicle): host only. Tells an AI soldier to go
// to the vehicle and get in, the way the game's squad command "get in" does
// (AI::EVT_SC_GetIntoVehicle to its UnitController): the soldier runs to it
// and boards. Returns true if the soldier took the order.
static constexpr uintptr_t kSquadVehicleGetIn = 0x00650050;   // SquadCommands::VehicleGetIn
static constexpr uintptr_t kVehicleManagerUpdate = 0x0066DF90;
static constexpr uintptr_t kUnitControllerPtr = 0x00663120;   // UnitControllerPtr(Controllable*)
static constexpr uintptr_t kUnitControllerSendEvent = 0x006640D0;
static constexpr uintptr_t kEventInfoCtor = 0x0043EDF0;       // AI::EventInfo(EventType, GameObject*)
static constexpr int kEvtGetIntoVehicle = 19;
static constexpr uintptr_t kSoldierCanEnterVehicle = 0x004F09A0;   // EntitySoldier::CanEnterVehicle
static constexpr uintptr_t kSoldierCanEnterVehicleInternal = 0x004F09C0;
static bool g_can_enter_ready = false;
using CanEnterVehicle_t = bool(__thiscall*)(void*, void*);
static constexpr uintptr_t kLuaToUserdata = 0x0069C640;
static bool g_board_ready = false;
using ToUserdata_t = void*(__cdecl*)(lua_State*, int);
using UnitControllerPtr_t = void*(__fastcall*)(void*); // takes the Controllable in ECX (seen in the exe)
using SendEvent_t = int(__thiscall*)(void*, void*);
using EventInfoCtor_t = void*(__thiscall*)(void*, int, void*);

static bool find_board()
{
   const bool ptr = code_calls(kSquadVehicleGetIn, kUnitControllerPtr, 0x6D0);
   const bool send = code_calls(kSquadVehicleGetIn, kUnitControllerSendEvent, 0x6D0);
   const bool ctor = code_calls(kSquadVehicleGetIn, kEventInfoCtor, 0x6D0) ||
                     code_calls(kVehicleManagerUpdate, kEventInfoCtor, 0x3F0);
   // EntitySoldier::CanEnterVehicle is a virtual call everywhere; it is a
   // few bytes that call or jump to CanEnterVehicleInternal.
   {
      const uint8_t* f = game_ptr<const uint8_t*>(kSoldierCanEnterVehicle);
      const uintptr_t want = game_ptr<uintptr_t>(kSoldierCanEnterVehicleInternal);
      g_can_enter_ready = false;
      for (int i = 0; i + 5 <= 32 && !g_can_enter_ready; i++) {
         if (f[i] != 0xE8 && f[i] != 0xE9) continue;
         int32_t rel;
         memcpy(&rel, f + i + 1, 4);
         g_can_enter_ready = (uintptr_t)(f + i + 5) + (intptr_t)rel == want;
      }
   }
   if (!(ptr && send && ctor))
      log_line("Battle hover vehicles: get-in order checks: controller %s, send %s, order %s", ptr ? "found" : "not found",
               send ? "found" : "not found", ctor ? "found" : "not found");
   return ptr && send && ctor;
}

int __cdecl GCT_BattleBoard(lua_State* L)
{
   if (!g_board_ready || !g_vehicles_ready || !spot_check()) return 0;
   const int index = (int)lua::tonumber(L, 1);
   if (lua::type(L, 2) != 2) return 0; // light userdata, as GCT_BattleHovers gives
   void* vehicle = game_ptr<ToUserdata_t>(kLuaToUserdata)(L, 2);
   if (!vehicle || index < 0) return 0;
   const uint8_t* characters = *game_ptr<const uint8_t* const*>(kCharacters);
   const int limit = *game_ptr<const int*>(kCharacterLimit);
   if (!characters || index >= limit) return 0;
   int player = 0;
   memcpy(&player, characters + (size_t)index * kCharacterSize + kCharacterPlayerId, 4);
   if (player >= 0) return 0; // AI soldiers only
   void* unit = nullptr;
   memcpy(&unit, characters + (size_t)index * kCharacterSize + kCharacterUnit, sizeof(unit));
   if (!unit) return 0;
   void* ctrl = game_ptr<UnitControllerPtr_t>(kUnitControllerPtr)(unit);
   if (!ctrl) return 0;
   // The game's own "may this soldier get in" check (the boarding gives up
   // at once when it says no): no order then.
   int can_enter = -1;
   if (g_can_enter_ready) {
      // A virtual of Controllable: called on the soldier's Controllable part.
      can_enter = game_ptr<CanEnterVehicle_t>(kSoldierCanEnterVehicle)(unit, vehicle) ? 1 : 0;
   }
   if (can_enter == 0) return 0;
   alignas(16) uint8_t info[512] = {};
   game_ptr<EventInfoCtor_t>(kEventInfoCtor)(info, kEvtGetIntoVehicle, vehicle);
   const int handled = game_ptr<SendEvent_t>(kUnitControllerSendEvent)(ctrl, info);
   lua::pushboolean(L, handled == 1 ? 1 : 0);
   return 1;
}

bool battle_side_select_found()
{
   return code_calls(addr::SpawnDisplay_AcceptSideSelect, addr::SpawnDisplay_GetTeamSelection, 64);
}

bool battle_init()
{
   g_ready = code_refers_to(addr::NetMatch_GetSessionId, addr::netCreatedLobbyId, 32);
   g_galaxy_ready = code_refers_to(addr::Galaxy_OnLobbyEntered, addr::netLobbyState, 64) &&
                    code_refers_to(addr::Galaxy_OnLobbyEntered, addr::netEnteredLobbyId, 64) &&
                    code_refers_to(addr::Galaxy_OnLobbyEntered, addr::netConnectState, 64);
   g_listed_ready = code_refers_to(addr::Galaxy_OnLobbyList, addr::gListedLobbyCount, 64) &&
                    code_refers_to(addr::Galaxy_OnLobbyList, addr::netLobbyState, 64);
   log_line("Battle server list count: %s", g_listed_ready ? "readable" : "not readable");
   log_line("Battle lobby state: %s", g_galaxy_ready ? "readable" : "not readable (addresses not found)");
   log_line(g_ready ? "Battle handoff: session addresses check out"
                    : "Battle handoff: session addresses do not match this .exe; battles stay single player");
   // These game functions make several calls before using the globals, so
   // look through their first few hundred bytes.
   const bool spawn_ref = code_refers_to(addr::Lua_SetSpawnDelayTeam, addr::SpawnManager_sInstance, 320);
   const bool spawn_call = code_calls(addr::Lua_SetSpawnDelayTeam, addr::SpawnManager_SetSpawnDelay, 320);
   const bool pre_start = code_refers_to(addr::NetGame_HostChangePregame, addr::netPreGameStartTime, 320);
   const bool pre_max = code_refers_to(addr::NetGame_HostChangePregame, addr::netPreGameTimeMax, 320);
   g_spawn_ready = spawn_ref && spawn_call && find_spawn_offsets();
   g_pregame_ready = pre_start && pre_max;
   log_line("Battle respawn time: %s (spawn manager %s, set function %s, delay at +0x%X)",
            g_spawn_ready ? "available" : "not available", spawn_ref ? "found" : "not found",
            spawn_call ? "found" : "not found", g_cycle_off);
   log_line("Battle start when everyone is in: %s (start time %s, wait time %s)",
            g_pregame_ready ? "available" : "not available", pre_start ? "found" : "not found",
            pre_max ? "found" : "not found");
   const uintptr_t leader = addr::BonusManager_UpdateTeamBonusLeader;
   g_hero_ready = code_refers_to(leader, addr::netHeroUnlocked, 256) && code_refers_to(leader, addr::netHeroPlayerID, 256) &&
                  code_refers_to(leader, addr::netHeroAIID, 256) && code_refers_to(leader, addr::netHeroFirstUnlocked, 256);
   log_line("Battle AI leader bonus: %s", g_hero_ready ? "available" : "not available (hero slots not found)");
   g_heroes_flag_ready = code_refers_to(leader, addr::netHeroesEnabled, 256) &&
                         code_refers_to(addr::AloHeroData_Read, addr::netHeroesEnabled, 24);
   log_line("Battle hero data for players: %s", g_heroes_flag_ready ? "available" : "not available (flag not found)");
   g_sides_ready = code_refers_to(addr::GameLoop_GetCanSwitchSides, addr::netAutoAssignTeams, 64) &&
                   code_refers_to(addr::ScriptCB_GetAutoAssignTeams, addr::netAutoAssignTeams, 32);
   log_line("Battle side lock: %s", g_sides_ready ? "available" : "not available (setting not found)");
   if (find_start_team_field()) {
      log_line("Battle start teams: available (player entries of %u bytes, field at +0x%X)",
               (unsigned)g_start_stride, (unsigned)(g_start_field - game_ptr<uintptr_t>(addr::netPlayers)));
      if (g_name_field) {
         log_line("Battle player names: available (at +0x%X); versus sides can be set",
                  (unsigned)(g_name_field - game_ptr<uintptr_t>(addr::netPlayers)));
      } else {
         const uint8_t* code = game_ptr<const uint8_t*>(addr::NetGame_GetPlayerName);
         char hex[32 * 3 + 1];
         for (int i = 0; i < 32; i++) snprintf(hex + i * 3, 4, "%02X ", code[i]);
         log_line("Battle player names: not available; versus sides left to the game. GetPlayerName code: %s", hex);
      }
   } else {
      log_line("Battle start teams: not available (not found in the game's code)");
      // The code as it is in this game, so the next version can read it.
      const char* names[2] = { "GetStartTeam", "SetStartTeam" };
      const uintptr_t funcs[2] = { addr::NetGame_GetStartTeam, addr::NetGame_SetStartTeam };
      for (int f = 0; f < 2; f++) {
         const uint8_t* code = game_ptr<const uint8_t*>(funcs[f]);
         char hex[64 * 3 + 1];
         for (int i = 0; i < 64; i++) snprintf(hex + i * 3, 4, "%02X ", code[i + (f == 1 ? 64 : 0)]);
         log_line("  %s code%s: %s", names[f], f == 1 ? " (from byte 64)" : "", hex);
      }
   }
   g_vehicles_ready = find_vehicle_list();
   g_board_ready = g_vehicles_ready && find_board();
   // The auto-turret pool is checked when a battle is joined (its name is
   // only there once the game has started up).
   return g_ready;
}

void battle_register(lua_State* L)
{
   lua::set_global_function(L, "GCT_BattleSession", GCT_BattleSession);
   lua::set_global_function(L, "GCT_BattleTableHas", GCT_BattleTableHas);
   lua::set_global_function(L, "GCT_BattleTableLog", GCT_BattleTableLog);
   lua::set_global_function(L, "GCT_BattleGalaxyState", GCT_BattleGalaxyState);
   lua::set_global_function(L, "GCT_BattlePrepareJoin", GCT_BattlePrepareJoin);
   lua::set_global_function(L, "GCT_BattleReady", GCT_BattleReady);
   lua::set_global_function(L, "GCT_BattleIgnoreResult", GCT_BattleIgnoreResult);
   lua::set_global_function(L, "GCT_BattleSpawnDelay", GCT_BattleSpawnDelay);
   lua::set_global_function(L, "GCT_BattleEndPregame", GCT_BattleEndPregame);
   lua::set_global_function(L, "GCT_BattleHoldPregame", GCT_BattleHoldPregame);
   lua::set_global_function(L, "GCT_BattleLockSides", GCT_BattleLockSides);
   lua::set_global_function(L, "GCT_BattleWantTeam", GCT_BattleWantTeam);
   lua::set_global_function(L, "GCT_BattlePlayerTeam", GCT_BattlePlayerTeam);
   lua::set_global_function(L, "GCT_BattlePlayerTeamsCheck", GCT_BattlePlayerTeamsCheck);
   lua::set_global_function(L, "GCT_BattleHero", GCT_BattleHero);
   lua::set_global_function(L, "GCT_BattleSetAIHero", GCT_BattleSetAIHero);
   lua::set_global_function(L, "GCT_BattleSetHeroPlayer", GCT_BattleSetHeroPlayer);
   lua::set_global_function(L, "GCT_BattleBlockHero", GCT_BattleBlockHero);
   lua::set_global_function(L, "GCT_BattleHeroesOn", GCT_BattleHeroesOn);
   lua::set_global_function(L, "GCT_BattleRealResult", GCT_BattleRealResult);
   lua::set_global_function(L, "GCT_BattleForceResult", GCT_BattleForceResult);
   lua::set_global_function(L, "GCT_BattleHovers", GCT_BattleHovers);
   lua::set_global_function(L, "GCT_BattleBoard", GCT_BattleBoard);
}

bool battle_ignore_result()
{
   return g_ignore_result;
}

void battle_note_real_result(float winner)
{
   if (winner != g_real_result) log_line("Battle: the game's own result: %s", winner > 0 ? (winner < 1.5f ? "team 1 won" : "team 2 won") : "none");
   g_real_result = winner;
}

int battle_forced_result()
{
   return g_forced_result;
}

bool battle_hold_pregame()
{
   return g_hold_pregame;
}
