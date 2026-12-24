// Engine hooks.
//
// Two kinds of hook, chosen to touch as little of the game as possible:
//
// 1. Native hooks (Detours) on two functions that run with no arguments:
//    LuaHelper::InitState and GameState::Update. Before patching, the first
//    bytes are compared with the .exe on disk; if anything already changed
//    them, that hook is skipped and logged.
//
// 2. Lua function wrappers. The game registers its ScriptCB_* functions from
//    tables of {name, function pointer}. Swapping a pointer in those tables
//    (before the game registers them) wraps a Lua function without changing
//    any game code, so it cannot collide with byte patches from other mods.
//    BF2GameExt, for example, patches bytes inside ScriptCB_SaveMetagameState,
//    which is why that function is never detoured here.
//
// Every hook is independent: one that fails its check is turned off alone.
//
// Phase 2 hooks only log. Later phases replace the log lines with real work.
// Anything that calls game code must run from these hooks (the game's main
// thread), never from DllMain or from the networking thread.

#include "hooks.hpp"

#include <windows.h>
#include <detours.h>
#include <cstring>

#include "exe_check.hpp"
#include "game_addrs.hpp"
#include "log.hpp"
#include "lua_bridge.hpp"
#include "gc_sync.hpp"
#include "battle.hpp"
#include "battle_fixes.hpp"
#include "voice.hpp"
#include "net_objects.hpp"
#include "lua_api.hpp"
#include "../net/net.hpp"

uintptr_t g_exe_base = 0;
static uintptr_t g_image_end = 0;
static char g_break_hook[64] = {}; // [Debug] BreakHook in gct.ini
static bool g_net_host_on_start = false; // [Debug] NetHostOnStart in gct.ini
static char g_net_join_on_start[32] = {}; // [Debug] NetJoinOnStart in gct.ini

static bool in_image(const void* p, size_t len)
{
   uintptr_t a = (uintptr_t)p;
   return a >= g_exe_base && a + len >= a && a + len <= g_image_end;
}

static bool debug_break(const char* name)
{
   return g_break_hook[0] && _stricmp(g_break_hook, name) == 0;
}

// =============================================================================
// Native hooks
// =============================================================================

using InitState_t = void(__cdecl*)();
using Update_t = bool(__cdecl*)();

static InitState_t o_InitState = nullptr;
static Update_t o_Update = nullptr;

// NetGame::HostChangePregame: the host's "start now" key in the wait before a
// battle. No arguments, nothing returned. Online the battle starts only once
// everyone has loaded, so while the mod holds the wait the key does nothing.
using HostChangePregame_t = void(__cdecl*)();
static HostChangePregame_t o_HostChangePregame = nullptr;
static void __cdecl h_HostChangePregame()
{
   if (battle_hold_pregame()) return;
   o_HostChangePregame();
}

// GameMovie::Open(): reopens the menus' background movie as the menus finish
// loading. If the menus' start-up script stopped before naming the movie (a
// script error, logged as one), the game read a null file name and closed.
// With no name the movie stays off instead; the menus work without it.
using MovieOpen_t = void(__cdecl*)();
static MovieOpen_t o_MovieOpen = nullptr;
static void __cdecl h_MovieOpen()
{
   if (!*game_ptr<char* const*>(addr::GameMovie_sFilename)) {
      log_line("Menus: no background movie was named (the menus' start-up script stopped early; "
               "see the script error above). Going on without it.");
      return;
   }
   o_MovieOpen();
}

// The server list's "remove a game" loop (CNetFindGame::RemoveGameByAddress)
// re-reads the first game every time round, so when the game to remove is
// not first it never ends and the game freezes. Players search that list for
// every online battle. This is Alpha5k's fix from FC-Plugins (MIT): the loop
// takes the next game before comparing. Applied only over the exact stock
// bytes; an exe that already has a fix, or another mod's change there, is
// left alone.
static void fix_server_list_remove_loop()
{
   static const unsigned char kStock[42] = {
      0x8B, 0x4D, 0xF4, 0x8B, 0x51, 0x0C, 0x89, 0x55, 0xE8, 0x83, 0x7D, 0xE8, 0x00, 0x74, 0x49,
      0x8B, 0x45, 0xF4, 0x8B, 0x48, 0x0C, 0x89, 0x4D, 0xFC, 0x8D, 0x95, 0x68, 0xFE, 0xFF, 0xFF,
      0x52, 0x8B, 0x4D, 0xFC, 0xE8, 0xFF, 0xE8, 0xFF, 0xFF, 0x0F, 0xB6, 0xC0};
   // Same compare call (relative, to the same target); no absolute addresses.
   static const unsigned char kFixed[42] = {
      0x8B, 0x45, 0xF4, 0x8B, 0x48, 0x0C, 0x85, 0xC9, 0x74, 0x4E, 0x89, 0x4D, 0xFC, 0x8B, 0x50,
      0x04, 0x89, 0x55, 0xF4, 0x8D, 0x95, 0x68, 0xFE, 0xFF, 0xFF, 0x52, 0xE8, 0x07, 0xE9, 0xFF,
      0xFF, 0x0F, 0xB6, 0xC0, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90};
   unsigned char* code = game_ptr<unsigned char*>(addr::NetFindGame_RemoveLoop);
   if (memcmp(code, kFixed, sizeof(kFixed)) == 0) {
      log_line("Server list: the remove-a-game fix is already in this exe");
      return;
   }
   // SWBF2 Unlocked Framerate changes one byte here (the loop's jz becomes
   // jnz). 0.9.36 replaced that with Alpha's loop, and on that
   // exe every menu stuttered from start-up; this was the only change there
   // for that exe, so its own change is left alone again, as in 0.9.35.
   if (memcmp(code, kStock, sizeof(kStock)) != 0) {
      log_line("Server list: the remove-a-game code is not the stock code (another patch); left alone");
      return;
   }
   DWORD old = 0;
   if (!VirtualProtect(code, sizeof(kFixed), PAGE_EXECUTE_READWRITE, &old)) {
      log_line("Server list: could not apply the remove-a-game fix");
      return;
   }
   memcpy(code, kFixed, sizeof(kFixed));
   VirtualProtect(code, sizeof(kFixed), old, &old);
   FlushInstructionCache(GetCurrentProcess(), code, sizeof(kFixed));
   log_line("Server list: fixed the freeze when a listed game goes away (Alpha5k's fix)");
}

// SpawnDisplay::GetTeamSelection: the side select's choice, read when it is
// clicked (1 team 1, 2 team 2, 3 Auto, 4 spectate, 0 none). The choice is the
// button the mouse was last over, so passing over the other side just before
// the click picked it. In a GC battle the only side this machine may pick is
// its faction's: any team choice becomes that team. Spectate is kept.
using GetTeamSelection_t = int(__thiscall*)(void*);
static GetTeamSelection_t o_GetTeamSelection = nullptr;
static int __fastcall h_GetTeamSelection(void* self, void* /*edx*/)
{
   const int got = o_GetTeamSelection(self);
   const int want = battle_want_team();
   if (want && (got == 1 || got == 2 || got == 3) && got != want) {
      static DWORD last = 0;
      const DWORD now = GetTickCount();
      if (now - last > 1000) {
         log_line("Battle: the side select read %s; this machine's side is team %d, so team %d it is",
                  got == 3 ? "Auto" : (got == 1 ? "team 1" : "team 2"), want, want);
         last = now;
      }
      return want;
   }
   return got;
}

// InitState returns early when the Lua state is already open, so it is a new
// Lua environment only when mbInitialized goes from false to true.
static void __cdecl h_InitState()
{
   bool* initialized = game_ptr<bool*>(addr::LuaHelper_mbInitialized);
   const bool was_open = *initialized;
   o_InitState();
   if (!was_open && *initialized)
      lua_bridge_on_new_state(*game_ptr<lua_State**>(addr::LuaHelper_mState));
}

static const char* state_name(unsigned hash)
{
   if (hash == addr::kStateHashShell) return "shell (menus / Galactic Conquest map)";
   if (hash == addr::kStateHashMission) return "mission (battle)";
   if (hash == 0) return "none";
   return "unknown";
}

// ---- Frame timing ----
// How long the mod's own work takes each frame, and how long frames take.
// Logged (at most every 5 s) only when a frame was slow, so a stutter shows
// in gct.log with what the mod was doing at the time.
struct FrameTiming {
   LARGE_INTEGER freq{}, last{};
   double window_start = 0;
   int frames = 0;
   double worst_frame = 0, mod_sum = 0, mod_worst = 0;
   double net_worst = 0, voice_worst = 0, lua_worst = 0, game_worst = 0, poll_worst = 0;
   // Frame pacing in battles: frames well over the usual length show as
   // choppiness even when the frame rate is fine.
   double frame_sum = 0, game_sum = 0;
   int over12 = 0, over20 = 0, over33 = 0;
};
static bool g_timing_battle = false; // this frame is in a battle
static FrameTiming g_timing;

static double seconds_now()
{
   if (!g_timing.freq.QuadPart) QueryPerformanceFrequency(&g_timing.freq);
   LARGE_INTEGER t;
   QueryPerformanceCounter(&t);
   return (double)t.QuadPart / (double)g_timing.freq.QuadPart;
}

static void timing_frame(double frame_start, double game_s, double net_s, double voice_s, double lua_s)
{
   FrameTiming& t = g_timing;
   const double now = seconds_now();
   static double last_frame = 0;
   const double frame = last_frame ? frame_start - last_frame : 0;
   last_frame = frame_start;
   if (!t.window_start) t.window_start = now;
   const double mod = net_s + voice_s + lua_s;
   t.frames++;
   if (frame > t.worst_frame) t.worst_frame = frame;
   t.frame_sum += frame;
   t.game_sum += game_s;
   if (frame > 0.012) t.over12++;
   if (frame > 0.020) t.over20++;
   if (frame > 0.033) t.over33++;
   t.mod_sum += mod;
   if (mod > t.mod_worst) t.mod_worst = mod;
   if (net_s > t.net_worst) t.net_worst = net_s;
   const double poll = net_last_poll_ms() / 1000.0;
   if (poll > t.poll_worst) t.poll_worst = poll;
   if (voice_s > t.voice_worst) t.voice_worst = voice_s;
   if (lua_s > t.lua_worst) t.lua_worst = lua_s;
   if (game_s > t.game_worst) t.game_worst = game_s;
   if (now - t.window_start < 5.0) return;
   if (g_timing_battle && t.frames > 1 && t.worst_frame < 1.0) {
      log_line("Battle frame pacing (last 5 s): %d frames, %.1f ms average; %d over 12 ms, %d over 20 ms, %d over 33 ms; "
               "longest %.1f ms; the game's own update avg %.2f ms; mod work avg %.3f ms",
               t.frames, t.frame_sum / t.frames * 1000, t.over12, t.over20, t.over33, t.worst_frame * 1000,
               t.game_sum / t.frames * 1000, t.mod_sum / t.frames * 1000);
   }
   if (t.worst_frame > 0.05 || t.mod_worst > 0.004) {
      log_line("Frame timing (last 5 s): %d frames, slowest frame %.0f ms (the game's own update up to %.1f ms); "
               "mod work per frame avg %.2f ms, worst %.1f ms (network %.1f of which Steam %.1f, voice %.1f, Lua %.1f)",
               t.frames, t.worst_frame * 1000, t.game_worst * 1000, t.mod_sum / t.frames * 1000, t.mod_worst * 1000,
               t.net_worst * 1000, t.poll_worst * 1000, t.voice_worst * 1000, t.lua_worst * 1000);
   }
   const LARGE_INTEGER keep = t.freq;
   t = FrameTiming();
   t.freq = keep;
   t.window_start = now;
}

static double g_game_update_s = 0; // the game's own GameState::Update, this frame
static double g_frame_start = 0;

// Runs once per frame on the main thread, after the game's own update.
static void on_frame()
{
   static bool first = true;
   static unsigned last_state = 0xFFFFFFFF;
   static int last_metagame = -1;

   if (first) {
      first = false;
      log_line("Hook fired: GameState::Update (first frame, main thread %lu)", GetCurrentThreadId());
      log_crashes();
      log_line("BF2GameExt loaded now: %s", GetModuleHandleA("BF2GameExt.dll") ? "yes" : "no");
      if (g_net_host_on_start) {
         log_line("Debug: NetHostOnStart=1 in gct.ini, hosting now");
         net_host();
      } else if (g_net_join_on_start[0]) {
         log_line("Debug: NetJoinOnStart=%s in gct.ini, joining now", g_net_join_on_start);
         net_join(g_net_join_on_start);
      }
   }

   const double t0 = seconds_now();
   net_update();
   const double t1 = seconds_now();

   const unsigned state = *game_ptr<const unsigned*>(addr::GameState_mCurrentStateHash);
   battle_fixes_frame();
   net_objects_frame();
   voice_frame(state == addr::kStateHashMission);
   g_timing_battle = state == addr::kStateHashMission;
   const double t2 = seconds_now();
   if (state != last_state) {
      last_state = state;
      log_line("Game state: %s (0x%08X)", state_name(state), state);
   }

   const int metagame = *game_ptr<const bool*>(addr::GameLoop_mbMetagameRules) ? 1 : 0;
   if (metagame != last_metagame) {
      last_metagame = metagame;
      log_line("Galactic Conquest rules: %s", metagame ? "on" : "off");
   }

   lua_bridge_on_frame(state, *game_ptr<lua_State**>(addr::LuaHelper_mState));
   const double t3 = seconds_now();
   timing_frame(g_frame_start, g_game_update_s, t1 - t0, t2 - t1, t3 - t2);
}

static bool __cdecl h_Update()
{
   g_frame_start = seconds_now();
   battle_apply_start_team();
   const bool keep_running = o_Update();
   battle_apply_start_team();
   g_game_update_s = seconds_now() - g_frame_start;
   on_frame();
   return keep_running;
}

// Points the game loop's call to GameState::Update at h_Update instead of
// patching the function's first bytes, which other mods hook too (Fusion
// Cutter checks them and hooks there). Only over the stock call; if another
// mod changed it, the mod hooks the function as before.
static bool redirect_update_call()
{
   unsigned char* at = game_ptr<unsigned char*>(addr::GameLoop_CallUpdate);
   if (at[0] != 0xE8) return false;
   int32_t rel = 0;
   memcpy(&rel, at + 1, 4);
   const uintptr_t target = (uintptr_t)at + 5 + rel;
   if (target != (uintptr_t)game_ptr<void*>(addr::GameState_Update)) return false;
   const int32_t new_rel = (int32_t)((uintptr_t)&h_Update - ((uintptr_t)at + 5));
   DWORD old = 0;
   if (!VirtualProtect(at + 1, 4, PAGE_EXECUTE_READWRITE, &old)) return false;
   o_Update = (Update_t)target;
   memcpy(at + 1, &new_rel, 4);
   VirtualProtect(at + 1, 4, old, &old);
   FlushInstructionCache(GetCurrentProcess(), at, 5);
   log_line("Hook on:  GameState::Update (its call in the game loop, at 0x%08X)", (unsigned)(uintptr_t)at);
   return true;
}

struct NativeHook {
   const char* name;
   uintptr_t address;
   void** original;
   void* detour;
};

static void install_native(const NativeHook& h)
{
   // 16 bytes covers the 5-byte jump Detours writes plus the instructions it moves.
   constexpr size_t kCheckLen = 16;

   if (debug_break(h.name)) {
      log_line("Hook OFF: %s (Debug: BreakHook=%s in gct.ini)", h.name, g_break_hook);
      return;
   }
   if (!exe_code_matches_disk(g_exe_base, h.address, kCheckLen)) {
      log_line("Hook OFF: %s at 0x%08X: bytes differ from the .exe on disk "
               "(another mod changed them). This feature is disabled.",
               h.name, (unsigned)h.address);
      return;
   }

   *h.original = game_ptr<void*>(h.address);
   LONG err = DetourTransactionBegin();
   if (err == NO_ERROR) err = DetourUpdateThread(GetCurrentThread());
   if (err == NO_ERROR) err = DetourAttach(h.original, h.detour);
   if (err == NO_ERROR) {
      err = DetourTransactionCommit();
   } else {
      DetourTransactionAbort();
   }

   if (err == NO_ERROR) {
      log_line("Hook on:  %s at 0x%08X", h.name, (unsigned)(uintptr_t)game_ptr<void*>(h.address));
   } else {
      *h.original = nullptr;
      log_line("Hook OFF: %s: Detours error %ld. This feature is disabled.", h.name, err);
   }
}

// =============================================================================
// Lua function wrappers
// =============================================================================

struct LuaHook {
   const char* name;
   uintptr_t address;   // where the table entry should point (unrelocated)
   const char* event;   // what it means, for the log
   lua_CFunction wrapper;
   lua_CFunction original;
   void (*before)(lua_State*); // runs before the game's function, if set
};

static int call_lua_hook(int index, lua_State* L);

template <int I>
static int __cdecl lua_wrapper(lua_State* L)
{
   return call_lua_hook(I, L);
}

static LuaHook g_lua_hooks[] = {
   {"ScriptCB_EnterMission", addr::ScriptCB_EnterMission, "battle launch", lua_wrapper<0>, nullptr, nullptr},
   {"ScriptCB_GetLastBattleVictory", addr::ScriptCB_GetLastBattleVictory, "battle result read", lua_wrapper<1>, nullptr, nullptr},
   {"ScriptCB_SaveMetagameState", addr::ScriptCB_SaveMetagameState, "Galactic Conquest save", lua_wrapper<2>, nullptr, gc_sync_on_save_metagame},
   {"ScriptCB_LoadMetagameState", addr::ScriptCB_LoadMetagameState, "Galactic Conquest load", lua_wrapper<3>, nullptr, lua_bridge_run_shell_early},
   {"ScriptCB_BeginLobby", addr::ScriptCB_BeginLobby, "multiplayer lobby, hosting or joining", lua_wrapper<4>, nullptr, nullptr},
   {"ScriptCB_LaunchLobby", addr::ScriptCB_LaunchLobby, "multiplayer match starts", lua_wrapper<5>, nullptr, nullptr},
   {"ReadDataFile", addr::ReadDataFile, "data file read", lua_wrapper<6>, nullptr, lua_bridge_mission_early},
};

// Reads the save without changing it (the game's load only copies the
// stored values onto the stack).
// What a read of the saved galaxy would return, looked at without keeping it:
// true when it is not a galaxy (the Remaster mod's settings in front, or
// fewer values than a galaxy, or values that are almost all empty, as the
// Remaster mod leaves after a multiplayer match).
static bool not_a_galaxy_stored(lua_CFunction load, lua_State* L)
{
   const int top = lua::gettop(L);
   const int n = load(L);
   bool rema = false;
   if (n > 0 && lua::type(L, top + 1) == addr::LUA_TTABLE) {
      lua::pushstring(L, "isRemaDatabase");
      lua::gettable(L, top + 1);
      rema = lua::toboolean(L, -1) != 0;
      lua::settop(L, top + n);
   }
   int filled = 0;
   for (int i = 1; i <= n; i++)
      if (lua::type(L, top + i) != addr::LUA_TNIL) filled++;
   lua::settop(L, top);
   return rema || n < 26 || filled < 10;
}

static int call_lua_hook(int index, lua_State* L)
{
   LuaHook& h = g_lua_hooks[index];
   // Some are called every frame while waiting (LaunchLobby); log those once
   // every few seconds.
   static DWORD last_logged[sizeof(g_lua_hooks) / sizeof(g_lua_hooks[0])] = {};
   const DWORD now = GetTickCount();
   if (index != 6 && (last_logged[index] == 0 || now - last_logged[index] > 3000)) { // 6: every data file (not logged)
      log_line("Hook fired: %s (%s)", h.name, h.event);
      last_logged[index] = now ? now : 1;
   }
   // The Remaster mod stores its own settings through the Galactic Conquest
   // save, in front of the galaxy (a table with isRemaDatabase set), and
   // reads them back as the menus load. That read is not the galaxy opening,
   // so the galaxy-load work waits for the real one.
   if (index == 3 && h.before && not_a_galaxy_stored(h.original, L)) {
      static bool noted = false;
      if (!noted) {
         log_line("Galactic Conquest load: no galaxy saved (another mod's settings); not the galaxy opening");
         noted = true;
      }
   } else if (h.before) {
      h.before(L);
   }
   // A player back from an online battle does not apply the battle result
   // itself: the host's galaxy, with the result in it, is the one that counts.
   if (index == 1 && battle_forced_result()) {
      lua::pushnumber(L, (float)battle_forced_result());
      return 1;
   }
   if (index == 1 && battle_ignore_result()) {
      // Read the real result (kept for the mod), give the galaxy "none".
      const int top = lua::gettop(L);
      const int n = h.original(L);
      battle_note_real_result(n > 0 ? lua::tonumber(L, -n) : -1.0f);
      lua::settop(L, top);
      lua::pushnumber(L, -1.0f);
      return 1;
   }
   const int results = h.original(L);
   if (index == 1 && results > 0) {
      static float last = -2.0f;
      const float winner = lua::tonumber(L, -results);
      if (winner != last) {
         log_line("Battle result read: %s", winner > 0 ? (winner < 1.5f ? "team 1 won" : "team 2 won")
                                                       : "no result");
         last = winner;
      }
   }
   return results;
}

struct CallbackEntry {
   const char* name;
   lua_CFunction fn;
};

struct CallbackTable {
   const char* label;
   uintptr_t address;
   unsigned count;
};

static const CallbackTable kTables[] = {
   {"sCallbacks", addr::sCallbacks, addr::sCallbacksCount},
   {"sLoadSaveCallbacks", addr::sLoadSaveCallbacks, addr::sLoadSaveCallbacksCount},
   {"sNetCallbacks", addr::sNetCallbacks, addr::sNetCallbacksCount},
   {"sMissionCallbacks", addr::sMissionCallbacks, addr::sMissionCallbacksCount},
};

// Finds the single table entry for this hook. Returns null if the name is
// missing, appears more than once, or points somewhere unexpected.
static CallbackEntry* find_entry(const LuaHook& h, const char** why)
{
   const size_t name_len = strlen(h.name) + 1;
   const lua_CFunction expected = game_ptr<lua_CFunction>(h.address);
   CallbackEntry* found = nullptr;
   int matches = 0;

   for (const CallbackTable& t : kTables) {
      auto entries = game_ptr<CallbackEntry*>(t.address);
      if (!in_image(entries, sizeof(CallbackEntry) * t.count)) {
         *why = "table outside the .exe";
         return nullptr;
      }
      for (unsigned i = 0; i < t.count; i++) {
         const char* name = entries[i].name;
         if (!in_image(name, name_len) || memcmp(name, h.name, name_len) != 0) continue;
         ++matches;
         found = &entries[i];
      }
   }

   if (matches == 0) {
      *why = "name not found in the ScriptCB tables";
      return nullptr;
   }
   if (matches > 1) {
      *why = "name found more than once";
      return nullptr;
   }
   if (found->fn != expected) {
      *why = "entry points to a different function (another mod changed it)";
      return nullptr;
   }
   return found;
}

static void install_lua(LuaHook& h)
{
   if (debug_break(h.name)) {
      log_line("Hook OFF: %s (Debug: BreakHook=%s in gct.ini)", h.name, g_break_hook);
      return;
   }

   const char* why = "";
   CallbackEntry* entry = find_entry(h, &why);
   if (!entry) {
      log_line("Hook OFF: %s: %s. This feature is disabled.", h.name, why);
      return;
   }

   DWORD old_protect = 0;
   if (!VirtualProtect(&entry->fn, sizeof(entry->fn), PAGE_READWRITE, &old_protect)) {
      log_line("Hook OFF: %s: could not make its table entry writable.", h.name);
      return;
   }
   h.original = entry->fn;
   entry->fn = h.wrapper;
   VirtualProtect(&entry->fn, sizeof(entry->fn), old_protect, &old_protect);

   log_line("Hook on:  %s (Lua wrapper)", h.name);
}

// =============================================================================

void hooks_install(uintptr_t exe_base, const char* ini_path)
{
   g_exe_base = exe_base;
   // The game's Lua functions, found now: they are at fixed places in the
   // .exe, and the mod must not depend on its Lua start-up hook to find them.
   lua::resolve();
   auto dos = (const IMAGE_DOS_HEADER*)exe_base;
   auto nt = (const IMAGE_NT_HEADERS32*)(exe_base + dos->e_lfanew);
   g_image_end = exe_base + nt->OptionalHeader.SizeOfImage;

   GetPrivateProfileStringA("Debug", "BreakHook", "", g_break_hook, sizeof(g_break_hook), ini_path);
   g_net_host_on_start = GetPrivateProfileIntA("Debug", "NetHostOnStart", 0, ini_path) != 0;
   GetPrivateProfileStringA("Debug", "NetJoinOnStart", "", g_net_join_on_start, sizeof(g_net_join_on_start),
                            ini_path);

   const NativeHook native[] = {
      {"LuaHelper::InitState", addr::LuaHelper_InitState, (void**)&o_InitState, (void*)h_InitState},
      {"NetGame::HostChangePregame", addr::NetGame_HostChangePregame, (void**)&o_HostChangePregame,
       (void*)h_HostChangePregame},
   };
   for (const NativeHook& h : native) install_native(h);
   if (!redirect_update_call()) {
      install_native({"GameState::Update", addr::GameState_Update, (void**)&o_Update, (void*)h_Update});
   }
   fix_server_list_remove_loop();
   battle_fixes_install(ini_path);
   // Only if it really reads the movie's file name where expected.
   if (battle_code_refers_to(addr::GameMovie_Open, addr::GameMovie_sFilename, 16)) {
      install_native({"GameMovie::Open", addr::GameMovie_Open, (void**)&o_MovieOpen, (void*)h_MovieOpen});
   } else {
      log_line("Hook OFF: GameMovie::Open: not as expected");
   }
   // Only if the side select's accept really calls it here.
   if (battle_side_select_found()) {
      install_native({"SpawnDisplay::GetTeamSelection", addr::SpawnDisplay_GetTeamSelection,
                      (void**)&o_GetTeamSelection, (void*)h_GetTeamSelection});
   } else {
      log_line("Hook OFF: SpawnDisplay::GetTeamSelection: not where the side select calls it");
   }
   for (LuaHook& h : g_lua_hooks) install_lua(h);
}
