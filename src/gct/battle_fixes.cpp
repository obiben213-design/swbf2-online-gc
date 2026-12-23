// Fixes for the game's multiplayer, from Alpha5k's FC-Plugins (MIT, see
// CREDITS.md). They fix bugs in the game itself that GC battles run into.
//
// Each fix is checked against the exact bytes it changes (and the addresses
// they refer to) before it is applied. If the bytes are already the fixed
// ones it says so; if another mod changed them, that fix is left alone. Each
// can be turned off in gct.ini, [Fixes], with 0 (all are on by default;
// All=0 turns every one off):
//
//   InactiveWindow=1   no 10 ms sleep per frame while the window is in the
//                      background (a host who alt-tabs keeps the battle and
//                      the galaxy running at full speed)
//   HostRandomState=1  the host keeps its own random numbers when a player
//                      leaves, instead of taking that player's
//   NameBug=1          a player who drops during the warmup or right after
//                      loading is removed properly, so nobody takes their name
//                      (the mod puts players on sides by name)
//   SpawnJump=1        nobody spawns at the end of the warmup ahead of the
//                      first wave
//   MapHang=1          the host does not wait forever at the end of a battle
//                      for a player whose last data never comes
//   Bandwidth=1        no old bandwidth cap on what the game sends (16 AI a
//                      side overflowed it: lag and units jumping)
//   LateUpdates=1      a player's game uses every update from the host that
//                      arrived together, not only the newest (less warping).
//                      Players only: on the host it dulled the mouse.
//   NearbyPlayers=1    the host sends the moves of the 32 nearest players
//                      to each player, not 5
//   UpdateSize=1       more room per update for units and explosions
//   DoorCorpse=1       bodies no longer hold doors open
//   SaberSound=1       lightsaber on and off sounds are not cut off
//   InfiniteSprint=1   the stamina glitch for endless sprinting is blocked
//   Speedpack=1        detpacks can no longer be thrown at glitched speeds
//   VoteKick=1         no vote kicking (a crash exploit in public games)
//   AIBoardGoto=1      AI soldiers walk to a vehicle's spot to get in (host)
//
// Alpha's versions of NameBug, SpawnJump, MapHang, NearbyPlayers,
// UpdateSize, InfiniteSprint, Speedpack and VoteKick are for the GOG
// dedicated server; the places here are the same code in the Steam .exe
// (found by its bytes, then checked). MapHang waits 10 seconds after a team
// has won instead of Alpha's 100 checks, since a listen host checks every
// frame and the frame rate here can be anything.

#include "battle_fixes.hpp"

#include <windows.h>
#include <cstdint>
#include <cstring>
#include <algorithm>
#include <cmath>
#include <vector>
#include <detours.h>

#include "game_addrs.hpp"
#include "log.hpp"
#include "../net/net.hpp"

// The two small pieces of assembly sit outside the unnamed namespace so the
// inline assembler can name them.
static uintptr_t g_set_not_playing = 0;
static int __cdecl map_hang_net_enabled();

// Called where the game called NetComm::Disconnect (player in ECX).
// SetNotPlaying clears the player's place, then disconnects them itself.
static __declspec(naked) void name_bug_disconnect()
{
   __asm {
      push ecx
      call dword ptr [g_set_not_playing]
      add esp, 4
      ret
   }
}

// In place of "movzx eax, byte [netEnabled]" in NetGame::IsGameOver.
static __declspec(naked) void map_hang_stub()
{
   __asm {
      push ecx
      push edx
      call map_hang_net_enabled
      pop edx
      pop ecx
      ret
   }
}

static uintptr_t g_late_resume = 0;       // where ReceiveClient goes on after its updates
static uintptr_t g_late_stock = 0;        // the stock code right after the replaced instruction
static void __cdecl late_update_recover(uint8_t* frame);
static int __cdecl late_update_use();

// The game's own "this machine hosts the battle" (0x00429280 reads these
// two). Found once at start-up; until then (or if not found) every machine
// counts as the host, which keeps the player-only fixes off.
static const uint8_t* g_native_host = nullptr; // bool
static const int32_t* g_host_index = nullptr;  // >= 0 when hosting
static bool game_is_host()
{
   if (!g_native_host || !g_host_index) return true;
   return *g_native_host != 0 || *g_host_index >= 0;
}

// In place of ReceiveClient's "keep only the newest update" code.
static __declspec(naked) void late_update_stub()
{
   __asm {
      pushfd
      pushad
      call late_update_use
      test eax, eax
      jz stock
      push ebp
      call late_update_recover
      add esp, 4
      popad
      popfd
      jmp dword ptr [g_late_resume]
   stock:
      popad
      popfd
      mov edx, 1               // the instruction replaced by the jump
      jmp dword ptr [g_late_stock]
   }
}

namespace {

// Steam addresses (image base 0x400000; game_ptr() relocates them).
constexpr uintptr_t kInactiveSleepPush = 0x00617A93; // push 10 (Sleep in the message loop)
constexpr uintptr_t kRandomRestoreLoad = 0x005B7594; // mov eax, [client seed] in LeaveClient
constexpr uintptr_t kClientRandom = 0x01E64B68;
constexpr uintptr_t kServerRandom = 0x01E64B64;
constexpr uintptr_t kNetComm_Disconnect = 0x005B2AF0;   // player in ECX
constexpr uintptr_t kNetGame_SetNotPlaying = 0x005B8490; // cdecl (int player)
constexpr uintptr_t kWarmupDropCall = 0x005DCF2F;       // call Disconnect (warmup)
constexpr uintptr_t kPostLoadTimeoutCall = 0x005E3234;  // call Disconnect (after loading)
constexpr uintptr_t kWarmupBranch = 0x005C3FA5;         // jle: warmup still running
constexpr uintptr_t kWarmupVanishCall = 0x005C3FA7;     // call VanishAllPlayers
constexpr uintptr_t kVanishAllPlayers = 0x005C4140;
constexpr uintptr_t kNetGame_IsPlaying = 0x005C35A0;    // cdecl bool (int player, bool next)
constexpr uintptr_t kCharacter_GetByPlayer = 0x00429470; // fastcall (int player in ECX)
constexpr uintptr_t kMaxPlayersRef = 0x005C415B;        // cmp ecx, [player slot limit]
constexpr uintptr_t kMaxPlayers = 0x01E62F58;
constexpr uintptr_t kSpawnManagerRef = 0x0058C66E;      // mov ecx, [SpawnManager instance]
constexpr uintptr_t kIsGameOverNetCheck = 0x005B50C6;   // movzx eax, byte [netEnabled]
constexpr uintptr_t kNetEnabled = 0x01E62EA9;
constexpr uintptr_t kWinningTeams = 0x01EAFCA0;         // Team::sWinningTeams (MissionVictory sets it)

bool fix_on(const char* ini_path, const char* key)
{
   return GetPrivateProfileIntA("Fixes", key, 1, ini_path) != 0;
}

// Which machines a fix is for, as in Alpha5k's FC-Plugins: some only make
// sense on the machine hosting the battle (it decides for everyone), some
// only on a player's. Applied on the wrong one they read the network
// differently from the other side: 0.9.56 to 0.9.59 crashed joining a
// public server, at the next map (0x005BD02D, 0x005BD046).
enum class Role { Both, Host, Player };
Role g_role = Role::Both; // the role of the fix being installed

// Every byte change a fix makes, with what was there, so it can be put
// back while this machine has the other role.
struct CodePatch {
   uint8_t* at;
   uint8_t original[16];
   uint8_t fixed[16];
   size_t n;
   Role role;
};
std::vector<CodePatch> g_patches;

bool raw_write(void* where, const void* bytes, size_t n)
{
   DWORD old = 0;
   if (!VirtualProtect(where, n, PAGE_EXECUTE_READWRITE, &old)) return false;
   memcpy(where, bytes, n);
   VirtualProtect(where, n, old, &old);
   FlushInstructionCache(GetCurrentProcess(), where, n);
   return true;
}

bool write_code(void* where, const void* bytes, size_t n)
{
   CodePatch p = {};
   const bool kept = n <= sizeof(p.original);
   if (kept) {
      p.at = (uint8_t*)where;
      p.n = n;
      p.role = g_role;
      memcpy(p.original, where, n);
      memcpy(p.fixed, bytes, n);
   }
   if (!raw_write(where, bytes, n)) return false;
   if (kept) g_patches.push_back(p);
   return true;
}

uint32_t read_u32(uintptr_t unrelocated)
{
   uint32_t v = 0;
   memcpy(&v, game_ptr<const uint8_t*>(unrelocated), 4);
   return v;
}

uint32_t abs_of(uintptr_t unrelocated)
{
   return (uint32_t)(uintptr_t)game_ptr<const uint8_t*>(unrelocated);
}

// The target of the call (E8 rel32) at `site`, or 0 if it is not a call.
uintptr_t call_target(uintptr_t site)
{
   const uint8_t* p = game_ptr<const uint8_t*>(site);
   if (p[0] != 0xE8) return 0;
   int32_t rel = 0;
   memcpy(&rel, p + 1, 4);
   return (uintptr_t)(p + 5 + rel);
}

bool set_call(uintptr_t site, const void* target)
{
   uint8_t* p = game_ptr<uint8_t*>(site);
   const int32_t rel = (int32_t)((intptr_t)target - (intptr_t)(p + 5));
   return write_code(p + 1, &rel, 4);
}

bool starts_with(uintptr_t unrelocated, const uint8_t* bytes, size_t n)
{
   return memcmp(game_ptr<const uint8_t*>(unrelocated), bytes, n) == 0;
}

// ---- InactiveWindow ----

void fix_inactive_window()
{
   uint8_t* p = game_ptr<uint8_t*>(kInactiveSleepPush);
   if (p[0] == 0x6A && p[1] == 0x00) {
      log_line("Fix: background window speed: already in this exe");
      return;
   }
   if (p[0] != 0x6A || p[1] != 0x0A) {
      log_line("Fix OFF: background window speed: the code was changed by another patch");
      return;
   }
   const uint8_t zero = 0;
   if (write_code(p + 1, &zero, 1))
      log_line("Fix on:  background window speed (no 10 ms sleep per frame while alt-tabbed)");
}

// ---- HostRandomState ----

void fix_host_random_state()
{
   const uint8_t* p = game_ptr<const uint8_t*>(kRandomRestoreLoad);
   if (p[0] != 0xA1) {
      log_line("Fix OFF: host random numbers: the code was changed by another patch");
      return;
   }
   const uint32_t operand = read_u32(kRandomRestoreLoad + 1);
   if (operand == abs_of(kServerRandom)) {
      log_line("Fix: host random numbers: already in this exe");
      return;
   }
   if (operand != abs_of(kClientRandom)) {
      log_line("Fix OFF: host random numbers: the code was changed by another patch");
      return;
   }
   const uint32_t server = abs_of(kServerRandom);
   if (write_code(game_ptr<uint8_t*>(kRandomRestoreLoad + 1), &server, 4))
      log_line("Fix on:  host random numbers (kept when a player leaves)");
}

// ---- NameBug ----

void fix_name_bug()
{
   static const uint8_t kSetNotPlayingStart[] = {0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x08, 0xB8, 0x01, 0x00, 0x00, 0x00};
   const uintptr_t disconnect = (uintptr_t)game_ptr<const uint8_t*>(kNetComm_Disconnect);
   const uintptr_t mine = (uintptr_t)&name_bug_disconnect;
   const uintptr_t a = call_target(kWarmupDropCall);
   const uintptr_t b = call_target(kPostLoadTimeoutCall);
   if (a == mine && b == mine) return;
   if (a != disconnect || b != disconnect || !starts_with(kNetGame_SetNotPlaying, kSetNotPlayingStart,
                                                          sizeof(kSetNotPlayingStart))) {
      log_line("Fix OFF: player name reuse: the code was changed by another patch");
      return;
   }
   g_set_not_playing = (uintptr_t)game_ptr<const uint8_t*>(kNetGame_SetNotPlaying);
   if (set_call(kWarmupDropCall, (const void*)&name_bug_disconnect) && set_call(kPostLoadTimeoutCall, (const void*)&name_bug_disconnect))
      log_line("Fix on:  player name reuse (a player who drops during the warmup is removed properly)");
}

// ---- SpawnJump ----

using VanishAllPlayers_t = void(__cdecl*)();
using IsPlaying_t = bool(__cdecl*)(int player, bool next_state);
using CharacterByPlayer_t = uint8_t*(__fastcall*)(int player);

VanishAllPlayers_t g_vanish = nullptr;
IsPlaying_t g_is_playing = nullptr;
CharacterByPlayer_t g_character_by_player = nullptr;

constexpr int kTeams = 8;
constexpr int kMaxPlayerSlots = 64;
// SpawnManager (one float or int per team).
constexpr size_t kCycleDelay = 0x5C, kSlotDelay = 0x7C, kCycleTimer = 0x9C, kCycleIndex = 0xBC, kSlotTimer = 0xDC;
// Character.
constexpr size_t kCharacterTeam = 0x134, kCharacterSpawnCycle = 0x15C;

template <typename T> T field(uint8_t* base, size_t at)
{
   T v;
   memcpy(&v, base + at, sizeof(T));
   return v;
}
template <typename T> void set_field(uint8_t* base, size_t at, T v)
{
   memcpy(base + at, &v, sizeof(T));
}

// The warmup's players are removed: restart each team's wave timers and put
// everyone playing in the next wave, so nobody spawns before it.
void __cdecl spawn_jump_vanish()
{
   g_vanish();
   uint8_t* manager = *game_ptr<uint8_t**>(addr::SpawnManager_sInstance);
   if (!manager) return;
   for (int team = 0; team < kTeams; team++) {
      const size_t at = (size_t)team * 4;
      set_field<float>(manager, kCycleTimer + at, field<float>(manager, kCycleDelay + at));
      set_field<float>(manager, kSlotTimer + at, field<float>(manager, kSlotDelay + at));
   }
   int count = *game_ptr<const int*>(kMaxPlayers);
   if (count < 0) count = 0;
   if (count > kMaxPlayerSlots) count = kMaxPlayerSlots;
   for (int player = 0; player < count; player++) {
      if (!g_is_playing(player, false)) continue;
      uint8_t* character = g_character_by_player(player);
      if (!character) continue;
      const int team = field<int>(character, kCharacterTeam);
      if (team < 0 || team >= kTeams) continue;
      const int32_t cycle = field<int32_t>(manager, kCycleIndex + (size_t)team * 4);
      set_field<int32_t>(character, kCharacterSpawnCycle, cycle + 1);
   }
}

void fix_spawn_jump()
{
   static const uint8_t kIsPlayingStart[] = {0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x18};
   static const uint8_t kGetByPlayerStart[] = {0x8B, 0x15};
   static const uint8_t kMovEcx[] = {0x8B, 0x0D};
   static const uint8_t kCmpEcx[] = {0x3B, 0x0D};
   const uintptr_t vanish = (uintptr_t)game_ptr<const uint8_t*>(kVanishAllPlayers);
   const uint8_t* branch = game_ptr<const uint8_t*>(kWarmupBranch);
   const uintptr_t target = call_target(kWarmupVanishCall);
   if (target == (uintptr_t)&spawn_jump_vanish) return;
   const bool ok = (branch[0] == 0x7E || branch[0] == 0x7C) && branch[1] == 0x1D && target == vanish &&
                   starts_with(kNetGame_IsPlaying, kIsPlayingStart, sizeof(kIsPlayingStart)) &&
                   starts_with(kCharacter_GetByPlayer, kGetByPlayerStart, sizeof(kGetByPlayerStart)) &&
                   starts_with(kMaxPlayersRef, kCmpEcx, 2) && read_u32(kMaxPlayersRef + 2) == abs_of(kMaxPlayers) &&
                   starts_with(kSpawnManagerRef, kMovEcx, 2) &&
                   read_u32(kSpawnManagerRef + 2) == abs_of(addr::SpawnManager_sInstance);
   if (!ok) {
      log_line("Fix OFF: warmup spawn jump: the code was changed by another patch");
      return;
   }
   g_vanish = (VanishAllPlayers_t)vanish;
   g_is_playing = (IsPlaying_t)game_ptr<const uint8_t*>(kNetGame_IsPlaying);
   g_character_by_player = (CharacterByPlayer_t)game_ptr<const uint8_t*>(kCharacter_GetByPlayer);
   // The warmup counts whole seconds; jl in place of jle ends it on the
   // second it is due, not one second later.
   const uint8_t jl = 0x7C;
   if (write_code(game_ptr<uint8_t*>(kWarmupBranch), &jl, 1) && set_call(kWarmupVanishCall, (const void*)&spawn_jump_vanish))
      log_line("Fix on:  warmup spawn jump (nobody spawns ahead of the first wave)");
}

// ---- MapHang ----

constexpr DWORD kMapHangWaitMs = 10000;
DWORD g_winner_since = 0;
DWORD g_last_check = 0;
bool g_map_hang_said = false;

// NetGame::IsGameOver reads "network on" here, and with it on waits for
// every player's last data. Once a team has won and 10 s have passed, this
// says "off" to that one check (the game's own setting is not changed), so
// the battle ends.
int __cdecl map_hang_net_enabled_impl()
{
   const int net = *game_ptr<const uint8_t*>(kNetEnabled);
   const uint32_t winners = *game_ptr<const uint32_t*>(kWinningTeams);
   const DWORD now = GetTickCount();
   // No winner, or no check for 2 s (a new battle): the wait starts over.
   const bool gap = g_last_check && now - g_last_check > 2000;
   g_last_check = now ? now : 1;
   if (!winners || !net || gap) {
      g_winner_since = 0;
      g_map_hang_said = false;
      if (!winners || !net) return net;
   }
   if (!g_winner_since) g_winner_since = now ? now : 1;
   if (now - g_winner_since < kMapHangWaitMs) return net;
   if (!g_map_hang_said) {
      g_map_hang_said = true;
      log_line("Battle: a player's end-of-battle data did not come in 10 s; the battle ends without it");
   }
   return 0;
}

void fix_map_hang()
{
   uint8_t* p = game_ptr<uint8_t*>(kIsGameOverNetCheck);
   static const uint8_t kAfter[] = {0x85, 0xC0, 0x75, 0x07, 0xB0, 0x01, 0xE9, 0xC9, 0x00, 0x00, 0x00};
   if (p[0] == 0xE8 && call_target(kIsGameOverNetCheck) == (uintptr_t)&map_hang_stub) return;
   if (!(p[0] == 0x0F && p[1] == 0xB6 && p[2] == 0x05) || read_u32(kIsGameOverNetCheck + 3) != abs_of(kNetEnabled) ||
       memcmp(p + 7, kAfter, sizeof(kAfter)) != 0) {
      log_line("Fix OFF: end of battle wait: the code was changed by another patch");
      return;
   }
   uint8_t code[7] = {0xE8, 0, 0, 0, 0, 0x90, 0x90}; // call map_hang_stub; nop; nop
   const int32_t rel = (int32_t)((intptr_t)&map_hang_stub - (intptr_t)(p + 5));
   memcpy(code + 1, &rel, 4);
   if (write_code(p, code, sizeof(code)))
      log_line("Fix on:  end of battle wait (gives up on a missing player after 10 s)");
}

// ---- Small byte changes ----

struct BytePatch {
   const char* name;
   uintptr_t at;
   uint8_t stock[10];
   uint8_t fixed[10];
   size_t n;
};

// Writes `fixed` over `stock`; says so if the fix is already there.
void apply_bytes(const BytePatch* patches, size_t count, const char* label)
{
   bool all_stock = true, all_fixed = true;
   for (size_t i = 0; i < count; i++) {
      const uint8_t* p = game_ptr<const uint8_t*>(patches[i].at);
      all_stock = all_stock && memcmp(p, patches[i].stock, patches[i].n) == 0;
      all_fixed = all_fixed && memcmp(p, patches[i].fixed, patches[i].n) == 0;
   }
   if (all_fixed) {
      log_line("Fix: %s: already in this exe", label);
      return;
   }
   if (!all_stock) {
      log_line("Fix OFF: %s: the code was changed by another patch", label);
      return;
   }
   for (size_t i = 0; i < count; i++) write_code(game_ptr<uint8_t*>(patches[i].at), patches[i].fixed, patches[i].n);
   log_line("Fix on:  %s", label);
}

void fix_bandwidth()
{
   // NetComm::IsPipeFull: "return false" in place of its first instruction.
   static const BytePatch p[] = {{"", 0x005B3490, {0xF3, 0x0F, 0x10, 0x14, 0x8D}, {0x33, 0xC0, 0xC3, 0x90, 0x90}, 5}};
   const uint8_t* at = game_ptr<const uint8_t*>(0x005B3490);
   if (memcmp(at, p[0].fixed, 3) == 0) {
      log_line("Fix: bandwidth cap: already in this exe");
      return;
   }
   if (memcmp(at, p[0].stock, 5) != 0) {
      log_line("Fix OFF: bandwidth cap: the code was changed by another patch");
      return;
   }
   static const uint8_t code[9] = {0x33, 0xC0, 0xC3, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90}; // the whole 9-byte movss
   if (write_code(game_ptr<uint8_t*>(0x005B3490), code, sizeof(code))) log_line("Fix on:  bandwidth cap (removed)");
}

void fix_saber_sound()
{
   static const BytePatch p[] = {{"", 0x0068914F, {0x6A, 0x01}, {0x6A, 0x00}, 2},
                                 {"", 0x0068919C, {0x6A, 0x01}, {0x6A, 0x00}, 2}};
   apply_bytes(p, 2, "lightsaber sounds (not cut off)");
}

void fix_nearby_players()
{
   static const BytePatch p[] = {
      {"", 0x005D2935, {0xC7, 0x45, 0xE4, 0x05, 0x00, 0x00, 0x00}, {0xC7, 0x45, 0xE4, 0x20, 0x00, 0x00, 0x00}, 7}};
   apply_bytes(p, 1, "nearby players' moves (32 sent, not 5)");
}

// ---- AIBoardGoto ----
// An AI soldier going to get in a hover tank or speeder bike follows it as a
// moving target (UnitBoardAgent::EnterState, D UnitBoardAgent.cpp); in online
// battles that walk never arrives for a vehicle nobody has driven yet (seen
// in the log: soldiers 6 m away stuck "going" for 14 s). The other way the
// same code has, a walk to the vehicle's spot that leaves the vehicle's own
// obstacle out of the path, is used instead: the jump that picks it becomes
// unconditional.
void fix_ai_board_goto()
{
   static const uint8_t kStock[] = {0xE8, 0, 0, 0, 0, 0x85, 0xC0, 0x74, 0x61};
   const uint8_t* at = game_ptr<const uint8_t*>(0x006621B1);
   const bool stock = at[0] == 0xE8 && call_target(0x006621B1) == (uintptr_t)game_ptr<const uint8_t*>(0x00482000) &&
                      memcmp(at + 5, kStock + 5, 4) == 0;
   if (!stock) {
      log_line("Fix OFF: AI boarding walk: the code was changed by another patch");
      return;
   }
   static const uint8_t jmp = 0xEB;
   if (write_code(game_ptr<uint8_t*>(0x006621B8), &jmp, 1))
      log_line("Fix on:  AI boarding walk (AI soldiers walk to a vehicle's spot to get in)");
}

void fix_vote_kick()
{
   // The vote reason read from a packet becomes 0, and the script's vote
   // setting starts at 0 (no vote option) without reading it.
   const uint8_t* reason = game_ptr<const uint8_t*>(0x005D1302);
   const uint8_t* init = game_ptr<const uint8_t*>(0x00598B57);
   static const uint8_t kReason[] = {0x8A, 0x4D, 0xF8};
   static const uint8_t kInit[] = {0x6A, 0x00, 0x8D, 0x55, 0xDC, 0xB9};
   static const uint8_t kVoteName[] = {'i', 'V', 'o', 't', 'e', 0};
   const bool stock = memcmp(reason, kReason, 3) == 0 && memcmp(init, kInit, 6) == 0 &&
                      read_u32(0x00598B5D) == abs_of(0x007A9398) &&
                      memcmp(game_ptr<const uint8_t*>(0x007A9398), kVoteName, 6) == 0 &&
                      call_target(0x00598B61) == (uintptr_t)game_ptr<const uint8_t*>(0x005A1300);
   if (!stock) {
      // SWBF2 Unlocked Framerate already changes this code (its own vote fix).
      log_line("Fix OFF: vote kick: the code was changed by another patch (some exes already block it)");
      return;
   }
   static const uint8_t r[] = {0x32, 0xC9, 0x90};                                     // xor cl,cl
   static const uint8_t i[] = {0x6A, 0x00, 0xC7, 0x45, 0xDC, 0x00, 0x00, 0x00, 0x00, 0x90}; // setting = 0
   static const uint8_t nops[] = {0x90, 0x90, 0x90, 0x90, 0x90};
   if (write_code(game_ptr<uint8_t*>(0x005D1302), r, 3) && write_code(game_ptr<uint8_t*>(0x00598B57), i, 10) &&
       write_code(game_ptr<uint8_t*>(0x00598B61), nops, 5))
      log_line("Fix on:  vote kick (off; it could crash public games)");
}

// ---- UpdateSize ----

int32_t g_update_size = 2048; // the game's own is 1600 bytes

void fix_update_size()
{
   static const uint8_t kObjTail[] = {0x20, 0x03, 0x00, 0x00};
   const uint32_t stock = abs_of(0x007E8254);
   const uint32_t mine = (uint32_t)(uintptr_t)&g_update_size;
   const uint8_t* ev = game_ptr<const uint8_t*>(0x005BEEBA);
   const uint8_t* ob = game_ptr<const uint8_t*>(0x005CD79C);
   if (ev[0] != 0x8B || ev[1] != 0x0D || ob[0] != 0x69 || ob[1] != 0x05 || memcmp(ob + 6, kObjTail, 4) != 0 ||
       read_u32(0x005BEEBC) != stock || read_u32(0x005CD79E) != stock) {
      log_line("Fix OFF: update size: the code was changed by another patch");
      return;
   }
   if (write_code(game_ptr<uint8_t*>(0x005BEEBC), &mine, 4) && write_code(game_ptr<uint8_t*>(0x005CD79E), &mine, 4))
      log_line("Fix on:  update size (2048 bytes for units and explosions)");
}

// ---- DoorCorpse ----

using ObjectQuery_t = int(__cdecl*)(const float* center, float radius, uint8_t** objects, int capacity,
                                    const uint8_t* excluded, int collision_type);
ObjectQuery_t g_object_query = nullptr;
uintptr_t g_soldier_getter = 0;

// The door's "who is near me" list, without dead soldiers.
int __cdecl door_query(const float* center, float radius, uint8_t** objects, int capacity, const uint8_t* excluded,
                       int collision_type)
{
   const int count = g_object_query(center, radius, objects, capacity, excluded, collision_type);
   // Players' machines only, as in Alpha5k's fix: the host's doors decide
   // for everyone and stay the game's own.
   if (game_is_host()) return count;
   int kept = 0;
   for (int i = 0; i < count; i++) {
      uint8_t* o = objects[i];
      const uintptr_t* vtable = o ? *(const uintptr_t* const*)o : nullptr;
      const bool dead_soldier = vtable && vtable[1] == g_soldier_getter && (o[0x1FC] & 0x08) == 0;
      if (!dead_soldier) objects[kept++] = o;
   }
   return kept;
}

void fix_door_corpse()
{
   static const uint8_t kCleanup[] = {0x83, 0xC4, 0x18};
   const uintptr_t query = (uintptr_t)game_ptr<const uint8_t*>(0x005CF820);
   const uintptr_t target = call_target(0x00498A41);
   if (target == (uintptr_t)&door_query) return;
   const uint8_t* getter = game_ptr<const uint8_t*>(0x004DE050);
   if (target != query || !starts_with(0x00498A46, kCleanup, 3) || getter[0] != 0xA1 || getter[5] != 0xC3) {
      log_line("Fix OFF: door bodies: the code was changed by another patch");
      return;
   }
   g_object_query = (ObjectQuery_t)query;
   g_soldier_getter = (uintptr_t)getter;
   if (set_call(0x00498A41, (const void*)&door_query)) log_line("Fix on:  door bodies (bodies do not hold doors open)");
}

// ---- InfiniteSprint ----

using Roll_t = bool(__thiscall*)(uint8_t* soldier);
using EndSprint_t = bool(__thiscall*)(uint8_t* controllable);
Roll_t g_roll = nullptr;

// The sprint's roll request. The sprint code stops right after it, missing
// its own "out of stamina" exit, so a refused roll with the stamina bar
// overheated ends the sprint here.
bool __fastcall sprint_roll(uint8_t* soldier, void*)
{
   if (g_roll(soldier)) return true;
   uint32_t flags = 0;
   memcpy(&flags, soldier + 0xA18, 4);
   if (flags & 1) {
      uint8_t* controllable = soldier + 0x240;
      const uintptr_t* vtable = *(const uintptr_t* const*)controllable;
      ((EndSprint_t)vtable[0xB0 / 4])(controllable);
   }
   return false;
}

void fix_infinite_sprint()
{
   static const uint8_t kRollStart[] = {0x56, 0x8B, 0xF1, 0x57};
   const uintptr_t roll = (uintptr_t)game_ptr<const uint8_t*>(0x004EDD30);
   const uintptr_t target = call_target(0x004EB146);
   if (target == (uintptr_t)&sprint_roll) return;
   if (target != roll || !starts_with(0x004EDD30, kRollStart, 4)) {
      log_line("Fix OFF: endless sprint: the code was changed by another patch");
      return;
   }
   g_roll = (Roll_t)roll;
   if (set_call(0x004EB146, (const void*)&sprint_roll)) log_line("Fix on:  endless sprint glitch (blocked)");
}

// ---- Speedpack ----

using Fire_t = uint8_t*(__thiscall*)(uint8_t* dispenser);
Fire_t g_fire = nullptr;

// WeaponDispenser::Fire with the throw strength kept between 0 and 1.
uint8_t* __fastcall dispenser_fire(uint8_t* dispenser, void*)
{
   if (!game_is_host()) return g_fire(dispenser); // the host's fix (it decides the throw)
   float strength = 0;
   memcpy(&strength, dispenser + 0x114, 4);
   const float clamped = std::isfinite(strength) ? std::min(1.0f, std::max(0.0f, strength)) : 0.0f;
   memcpy(dispenser + 0x114, &clamped, 4);
   return g_fire(dispenser);
}

void fix_speedpack()
{
   static const uint8_t kStart[] = {0x55, 0x8B, 0xEC, 0x83, 0xE4, 0xF0, 0x81, 0xEC, 0xF8, 0x00, 0x00, 0x00};
   if (!starts_with(0x00683C20, kStart, sizeof(kStart))) {
      log_line("Fix OFF: detpack speed: the code was changed by another patch");
      return;
   }
   g_fire = (Fire_t)game_ptr<void*>(0x00683C20);
   LONG err = DetourTransactionBegin();
   if (err == NO_ERROR) err = DetourUpdateThread(GetCurrentThread());
   if (err == NO_ERROR) err = DetourAttach((void**)&g_fire, (void*)&dispenser_fire);
   if (err == NO_ERROR) {
      err = DetourTransactionCommit();
   } else {
      DetourTransactionAbort();
   }
   if (err == NO_ERROR) {
      log_line("Fix on:  detpack speed glitch (blocked)");
   } else {
      g_fire = nullptr;
      log_line("Fix OFF: detpack speed: Detours error %ld", err);
   }
}

// ---- LateUpdates ----

using ConstructGroup_t = void*(__fastcall*)(void* group);
using ReceiveUpdate_t = void(__cdecl*)(void* group);
using GetLastReceive_t = float*(__fastcall*)(int pipe);
using ReceiveGroup_t = bool(__fastcall*)(void* group, int packet_type);
using GetUpdateTurn_t = uint32_t(__cdecl*)(void* group);
ConstructGroup_t g_construct_group = nullptr;
ReceiveUpdate_t g_receive_update = nullptr;
GetLastReceive_t g_get_last_receive = nullptr;
ReceiveGroup_t g_receive_group = nullptr;
GetUpdateTurn_t g_get_update_turn = nullptr;
float* g_host_deadline = nullptr;
const float* g_host_extension = nullptr;

struct BufferedUpdate {
   uint8_t group[0x1C];
   uint32_t turn;
};
constexpr size_t kMaxBatch = 512;
BufferedUpdate g_updates[kMaxBatch];

constexpr uintptr_t kReceiveClient = 0x005B8F70;

bool mask_match(uintptr_t at, const uint8_t* bytes, const uint8_t* mask, size_t n)
{
   const uint8_t* p = game_ptr<const uint8_t*>(at);
   for (size_t i = 0; i < n; i++)
      if (mask[i] && p[i] != bytes[i]) return false;
   return true;
}

void fix_late_updates()
{
   static const uint8_t kPipe[22] = {0x33, 0xC9, 0xE8, 0xE0, 0x96, 0xFF, 0xFF, 0x69, 0xD0, 0x08, 0x02,
                                     0x00, 0x00, 0x8B, 0x82, 0xCC, 0xDB, 0xEC, 0x01, 0x89, 0x45, 0xEC};
   static const uint8_t kPipeMask[22] = {1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 1, 1, 1};
   static const uint8_t kTimer[41] = {0x8B, 0x4D, 0xEC, 0x83, 0xC1, 0x40, 0xE8, 0x64, 0x9B, 0xFF, 0xFF, 0xF3, 0x0F, 0x10,
                                      0x45, 0xF0, 0xF3, 0x0F, 0x11, 0x00, 0xF3, 0x0F, 0x10, 0x45, 0xF0, 0xF3, 0x0F, 0x58,
                                      0x05, 0x1C, 0x22, 0x7B, 0x00, 0xF3, 0x0F, 0x11, 0x05, 0xA0, 0x87, 0xFA, 0x01};
   static const uint8_t kTimerMask[41] = {1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
                                          1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 1, 1, 1, 1, 0, 0, 0, 0};
   static const uint8_t kLastRecv[12] = {0x8D, 0x04, 0x49, 0xC1, 0xE0, 0x05, 0x05, 0xFC, 0xC0, 0xEC, 0x01, 0xC3};
   static const uint8_t kLastRecvMask[12] = {1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 1};
   static const uint8_t kTimestamp[] = {0xF3, 0x0F, 0x11, 0x45, 0xF0};
   static const uint8_t kDrain[] = {0xBA, 0x01, 0x00, 0x00, 0x00};
   static const uint8_t kResume[] = {0xC6, 0x45, 0xFE, 0x37};
   static const uint8_t kConstruct[] = {0xC6, 0x01, 0x00};
   const uintptr_t drain = kReceiveClient + 0xBB;
   const uint8_t* d = game_ptr<const uint8_t*>(drain);
   if (d[0] == 0xE9) {
      int32_t rel = 0;
      memcpy(&rel, d + 1, 4);
      if ((uintptr_t)(d + 5 + rel) == (uintptr_t)&late_update_stub) return;
   }
   const bool ok = mask_match(kReceiveClient + 0x89, kPipe, kPipeMask, 22) &&
                   starts_with(kReceiveClient + 0xB6, kTimestamp, 5) && starts_with(drain, kDrain, 5) &&
                   starts_with(kReceiveClient + 0x1DF, kResume, 4) &&
                   mask_match(kReceiveClient + 0x1B1, kTimer, kTimerMask, 41) &&
                   read_u32(kReceiveClient + 0x1B1 + 29) == abs_of(0x007B221C) &&
                   read_u32(kReceiveClient + 0x1B1 + 37) == abs_of(0x01FA87A0) &&
                   starts_with(0x005AECA0, kConstruct, 3) && mask_match(0x005B2C90, kLastRecv, kLastRecvMask, 12);
   if (!ok) {
      log_line("Fix OFF: late updates: the code was changed by another patch");
      return;
   }
   g_construct_group = (ConstructGroup_t)game_ptr<void*>(0x005AECA0);
   g_receive_update = (ReceiveUpdate_t)game_ptr<void*>(0x005BB530);
   g_get_last_receive = (GetLastReceive_t)game_ptr<void*>(0x005B2C90);
   g_receive_group = (ReceiveGroup_t)game_ptr<void*>(0x005B2A60);
   g_get_update_turn = (GetUpdateTurn_t)game_ptr<void*>(0x005BB570);
   g_host_deadline = game_ptr<float*>(0x01FA87A0);
   g_host_extension = game_ptr<const float*>(0x007B221C);
   g_late_resume = (uintptr_t)game_ptr<const uint8_t*>(kReceiveClient + 0x1DF);
   g_late_stock = (uintptr_t)game_ptr<const uint8_t*>(drain + 5);
   uint8_t jmp[5] = {0xE9};
   const int32_t rel = (int32_t)((intptr_t)&late_update_stub - (intptr_t)(game_ptr<uint8_t*>(drain) + 5));
   memcpy(jmp + 1, &rel, 4);
   if (write_code(game_ptr<uint8_t*>(drain), jmp, 5))
      log_line("Fix on:  late updates (every update that arrives together is used)");
}

} // namespace

// Reads every complete update waiting from the host, puts them in turn order
// and hands each to the game (which skips turns it already has). The stock
// code read them all but used only the newest. `frame` is ReceiveClient's
// stack frame, where it keeps the host's pipe (-0x14) and the time (-0x10).
// The host's game also receives its own battle's updates (from itself), and
// with every queued one applied its own soldier's aim was pulled back to
// older states: the mouse felt dull and slow on the host only (0.9.39). The
// host keeps the stock "newest update only"; players get the fix.
// Only on a player's machine in one of the mod's online battles (Alpha5k's
// fix is for players, and agreed with a host that has it). A host also reads
// its own updates through this code: there, after a map change, the old
// map's updates it now used crashed the game (0x005BD046, a normal
// multiplayer match going to its next map, 0.9.56).
static int __cdecl late_update_use()
{
   return (net_active() && !net_is_host() && !game_is_host()) ? 1 : 0;
}

static void __cdecl late_update_recover(uint8_t* frame)
{
   int32_t pipe = 0;
   float stamp = 0;
   memcpy(&pipe, frame - 0x14, 4);
   memcpy(&stamp, frame - 0x10, 4);
   size_t count = 0;
   for (; count < kMaxBatch; count++) {
      BufferedUpdate& u = g_updates[count];
      g_construct_group(u.group);
      if (!g_receive_group(u.group, 0x0C)) break;
      u.turn = g_get_update_turn(u.group);
   }
   if (count == 0) return;
   const uint32_t first = g_updates[0].turn;
   std::sort(g_updates, g_updates + count, [first](const BufferedUpdate& a, const BufferedUpdate& b) {
      return (int32_t)(a.turn - first) < (int32_t)(b.turn - first);
   });
   for (size_t i = 0; i < count; i++) g_receive_update(g_updates[i].group);
   // The host was heard from: the same activity times the stock code sets.
   if (float* last = g_get_last_receive(pipe + 0x40)) *last = stamp;
   *g_host_deadline = stamp + *g_host_extension;
}

static int __cdecl map_hang_net_enabled()
{
   return map_hang_net_enabled_impl();
}

static void find_game_host_flag()
{
   static const uint8_t kHostA[] = {0x00, 0x74, 0x03, 0xB0, 0x01, 0xC3, 0x83, 0x3D};
   static const uint8_t kHostB[] = {0x00, 0x0F, 0x9D, 0xC0, 0xC3};
   static const uint8_t kHostStart[] = {0x80, 0x3D};
   if (starts_with(0x00429280, kHostStart, sizeof(kHostStart)) && starts_with(0x00429286, kHostA, sizeof(kHostA)) &&
       starts_with(0x00429292, kHostB, sizeof(kHostB)) && read_u32(0x00429282) == abs_of(0x01E57A0D) &&
       read_u32(0x0042928E) == abs_of(0x01E62F0C)) {
      g_native_host = (const uint8_t*)abs_of(0x01E57A0D);
      g_host_index = (const int32_t*)abs_of(0x01E62F0C);
   } else {
      log_line("Fix: the game's host check is not where expected; the players-only fixes stay off");
   }
}

void battle_fixes_install(const char* ini_path)
{
   find_game_host_flag();
   // [Fixes] All=0 turns every one of them off at once.
   if (GetPrivateProfileIntA("Fixes", "All", 1, ini_path) == 0) {
      log_line("Fix: all of the battle fixes are off (All=0 in gct.ini)");
      return;
   }
   // The roles are Alpha5k's (FC-Plugins README, "Client"/"Server").
   g_role = Role::Both;
   if (fix_on(ini_path, "InactiveWindow")) fix_inactive_window();
   if (fix_on(ini_path, "Bandwidth")) fix_bandwidth();
   g_role = Role::Host;
   if (fix_on(ini_path, "HostRandomState")) fix_host_random_state();
   if (fix_on(ini_path, "NameBug")) fix_name_bug();
   if (fix_on(ini_path, "SpawnJump")) fix_spawn_jump();
   if (fix_on(ini_path, "MapHang")) fix_map_hang();
   if (fix_on(ini_path, "NearbyPlayers")) fix_nearby_players();
   if (fix_on(ini_path, "UpdateSize")) fix_update_size();
   if (fix_on(ini_path, "InfiniteSprint")) fix_infinite_sprint();
   if (fix_on(ini_path, "Speedpack")) fix_speedpack();
   if (fix_on(ini_path, "VoteKick")) fix_vote_kick();
   if (fix_on(ini_path, "AIBoardGoto")) fix_ai_board_goto();
   g_role = Role::Player;
   if (fix_on(ini_path, "LateUpdates")) fix_late_updates();
   if (fix_on(ini_path, "DoorCorpse")) fix_door_corpse();
   if (fix_on(ini_path, "SaberSound")) fix_saber_sound();
   g_role = Role::Both;
   battle_fixes_frame(); // set for the menus now
}

// Each frame: when this machine starts or stops hosting, the host's fixes
// go in or out, and the players' the other way.
void battle_fixes_frame()
{
   static int applied = -1;
   const int host = game_is_host() ? 1 : 0;
   if (host == applied) return;
   applied = host;
   int on = 0, off = 0;
   auto active = [host](const CodePatch& p) { return p.role == Role::Both || (p.role == Role::Host) == (host == 1); };
   // Put back what is out (newest first, in case two changes touch the same
   // bytes), then put in what is in (oldest first).
   for (auto it = g_patches.rbegin(); it != g_patches.rend(); ++it)
      if (!active(*it)) {
         raw_write(it->at, it->original, it->n);
         off++;
      }
   for (const CodePatch& p : g_patches)
      if (active(p)) {
         raw_write(p.at, p.fixed, p.n);
         if (p.role != Role::Both) on++;
      }
   log_line("Fix: %s: %d host-only and player-only changes in, %d out", host ? "hosting" : "playing (or in the menus)",
            on, off);
}
