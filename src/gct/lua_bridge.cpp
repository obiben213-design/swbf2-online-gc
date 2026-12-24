#include "net_trace.hpp"
#include "lua_bridge.hpp"

#include <windows.h>
#include <cstdio>
#include <cstring>
#include <vector>
#include <algorithm>

#include <cstdlib>
#include <random>
#include <string>

#include "../net/net.hpp"
#include "game_addrs.hpp"
#include "lua_api.hpp"
#include "gc_sync.hpp"
#include "voice.hpp"
#include "battle.hpp"
#include "log.hpp"
#include "version.hpp"


// ---- Settings ----------------------------------------------------------------

static char g_scripts_dir[MAX_PATH] = {};
static char g_last_game_path[MAX_PATH] = {}; // gct\\last_game.ini
static char g_galaxies_dir[MAX_PATH] = {};   // gct\\galaxies\\ (saved galaxy setups)
static bool g_mission_early_done = false;    // mission_early.lua ran for this battle
static bool g_lua_error_test = false; // [Debug] LuaErrorTest=1 in gct.ini
static bool g_mission_lua = true;      // [Debug] MissionLua=0 in gct.ini: battles run without mission.lua (a test)

static unsigned g_env_count = 0;
static bool g_scripts_pending = false;

void lua_bridge_init(const char* gct_dir, const char* ini_path)
{
   sprintf_s(g_scripts_dir, "%sscripts\\", gct_dir);
   sprintf_s(g_last_game_path, "%slast_game.ini", gct_dir);
   sprintf_s(g_galaxies_dir, "%sgalaxies\\", gct_dir);
   g_lua_error_test = GetPrivateProfileIntA("Debug", "LuaErrorTest", 0, ini_path) != 0;
   g_mission_lua = GetPrivateProfileIntA("Debug", "MissionLua", 1, ini_path) != 0;
   if (!g_mission_lua) log_line("Debug: MissionLua=0 in gct.ini; battles run without mission.lua");
}

// ---- Functions Lua can call --------------------------------------------------
// Every global the mod adds starts with GCT_.

// GCT_Log(text): writes a line to gct.log.
static int __cdecl GCT_Log(lua_State* L)
{
   const char* text = lua::tostring(L, 1);
   log_line("[lua] %s", text ? text : "(not a string)");
   return 0;
}

// GCT_Version(): the mod version, for example "0.3.0".
static int __cdecl GCT_Version(lua_State* L)
{
   lua::pushstring(L, GCT_VERSION);
   return 1;
}

// GCT_Ping(): returns "pong". Shows the bridge works both ways.
static int __cdecl GCT_Ping(lua_State* L)
{
   lua::pushstring(L, "pong");
   return 1;
}

// ---- Networking ------------------------------------------------------------------
// Peer IDs go to Lua as strings: Lua numbers are floats here and would lose
// the digits of a Steam ID.

static bool parse_peer(const char* s, PeerId& out)
{
   if (!s || !*s) return false;
   for (const char* c = s; *c; c++)
      if (*c < '0' || *c > '9') return false;
   char* end = nullptr;
   out = strtoull(s, &end, 10);
   return *end == '\0';
}

// GCT_NetHost(): starts hosting. Returns true if hosting.
// GCT_NetHost([privacy, players]): hosts. privacy "public", "code" (a
// public lobby kept out of the browser, found by its code) or "friends" (the
// default); players 2..16 (default 4).
static int __cdecl GCT_NetHost(lua_State* L)
{
   const char* privacy = lua::tostring(L, 1);
   const int players = (int)lua::tonumber(L, 2);
   if (privacy)
      net_set_host_options(strcmp(privacy, "public") == 0 || strcmp(privacy, "code") == 0 ? 2 : 1,
                           players ? players : 4);
   lua::pushboolean(L, net_host() ? 1 : 0);
   return 1;
}

// GCT_NetSetLobbyData(key, value): host only; what searches see. Keys are
// "gct_" and lower-case letters or '_' (at most 32), values printable (at
// most 64).
static int __cdecl GCT_NetSetLobbyData(lua_State* L)
{
   const char* key = lua::tostring(L, 1);
   const char* value = lua::tostring(L, 2);
   bool ok = key && value && strncmp(key, "gct_", 4) == 0 && strlen(key) <= 32 && strlen(value) <= 64;
   for (const char* c = key; ok && *c; c++) ok = (*c >= 'a' && *c <= 'z') || *c == '_';
   for (const char* c = value; ok && *c; c++) ok = (unsigned char)*c >= 0x20 && (unsigned char)*c < 0x7F;
   lua::pushboolean(L, ok && net_set_lobby_data(key, value) ? 1 : 0);
   return 1;
}

// GCT_NetFindLobbies(key1, value1, key2, value2, ...): starts a search for
// games of this mod with those values (up to 6 pairs). False if one is
// running or search is off.
static int __cdecl GCT_NetFindLobbies(lua_State* L)
{
   std::vector<std::pair<std::string, std::string>> filters;
   const int n = lua::gettop(L);
   for (int i = 1; i + 1 <= n && filters.size() < 6; i += 2) {
      const char* k = lua::tostring(L, i);
      const char* v = lua::tostring(L, i + 1);
      if (k && v && strncmp(k, "gct_", 4) == 0 && strlen(k) <= 32 && strlen(v) <= 64) filters.emplace_back(k, v);
   }
   lua::pushboolean(L, net_find_lobbies(filters) ? 1 : 0);
   return 1;
}

// GCT_NetLobbyResults(): nil while the search runs (or none was started),
// else { {lobby = "id", members = n, max = m, mode = ..., era = ..., ...}, ... }
// with the gct_ values (without the "gct_").
static int __cdecl GCT_NetLobbyResults(lua_State* L)
{
   static const std::vector<std::string> keys = {"gct_protocol", "gct_version", "gct_mode", "gct_era",
                                                 "gct_name",     "gct_state",   "gct_listed", "gct_fm",
                                                 "gct_code",     "gct_open",    "gct_from",
                                                 "gct_turn",     "gct_sides",   "gct_win",    "gct_diff",
                                                 "gct_root"};
   std::vector<LobbyInfo> found;
   const int n = net_lobby_results(found, keys);
   if (n < 0) {
      lua::pushnil(L);
      return 1;
   }
   lua::newtable(L);
   int i = 0;
   for (const LobbyInfo& f : found) {
      lua::pushnumber(L, (float)++i);
      lua::newtable(L);
      lua::pushstring(L, "lobby");
      lua::pushstring(L, std::to_string(f.id).c_str());
      lua::rawset(L, -3);
      lua::pushstring(L, "members");
      lua::pushnumber(L, (float)f.members);
      lua::rawset(L, -3);
      lua::pushstring(L, "max");
      lua::pushnumber(L, (float)f.max);
      lua::rawset(L, -3);
      for (const auto& kv : f.data) {
         std::string safe;
         for (unsigned char c : kv.second) safe += (c >= 0x20 && c <= 0x7E) ? (char)c : '?';
         lua::pushstring(L, kv.first.c_str() + 4);
         lua::pushstring(L, safe.c_str());
         lua::rawset(L, -3);
      }
      lua::rawset(L, -3);
   }
   return 1;
}

// GCT_NetActive(): true while hosting or connected to an online game.
static int __cdecl GCT_NetActive(lua_State* L)
{
   lua::pushboolean(L, net_active());
   return 1;
}

// GCT_NetLobbyId(): the lobby hosted or joined, as a string ("" if none).
static int __cdecl GCT_NetLobbyId(lua_State* L)
{
   const uint64_t id = net_lobby_id();
   lua::pushstring(L, id ? std::to_string(id).c_str() : "");
   return 1;
}

// GCT_NetKick(peer): host only; disconnects that player.
static int __cdecl GCT_NetKick(lua_State* L)
{
   const char* id = lua::tostring(L, 1);
   char* end = nullptr;
   const unsigned long long v = id ? strtoull(id, &end, 10) : 0;
   lua::pushboolean(L, v && end && !*end && net_kick_player((PeerId)v, "wrong join code") ? 1 : 0);
   return 1;
}

// Join codes: 8 characters with no look-alikes (no 0/O, 1/I/L).
static const char kCodeChars[] = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";

static std::string normalize_code(const char* in)
{
   std::string out;
   for (const char* c = in ? in : ""; *c && out.size() < 16; c++) {
      char ch = *c;
      if (ch >= 'a' && ch <= 'z') ch = (char)(ch - 'a' + 'A');
      if ((ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) out += ch;
   }
   return out;
}

// GCT_NetMakeCode(): a new random join code.
static int __cdecl GCT_NetMakeCode(lua_State* L)
{
   std::random_device rd;
   std::string code;
   for (int i = 0; i < 8; i++) code += kCodeChars[rd() % (sizeof(kCodeChars) - 1)];
   lua::pushstring(L, code.c_str());
   return 1;
}

// GCT_NetCodeHash(code): what a code lobby publishes instead of the code
// (16 hex digits; case, spaces and dashes in the typed code do not matter).
static int __cdecl GCT_NetCodeHash(lua_State* L)
{
   const std::string code = "gct-code:" + normalize_code(lua::tostring(L, 1));
   uint64_t h = 1469598103934665603ULL;
   for (unsigned char c : code) {
      h ^= c;
      h *= 1099511628211ULL;
   }
   char hex[17];
   snprintf(hex, sizeof(hex), "%016llx", (unsigned long long)h);
   lua::pushstring(L, hex);
   return 1;
}

// GCT_NetSameCode(a, b): true if two typed codes are the same code.
static int __cdecl GCT_NetSameCode(lua_State* L)
{
   const std::string a = normalize_code(lua::tostring(L, 1));
   lua::pushboolean(L, a.size() == 8 && a == normalize_code(lua::tostring(L, 2)) ? 1 : 0);
   return 1;
}

// The last game joined as a player, kept in gct\last_game.ini so it survives
// a crash. GCT_NetRememberGame(lobby, name[, code[, root]]) saves it (each
// value is checked: lobby and root digits, a printable name, a code of letters
// and digits; root is the game's first lobby, the same through every take
// over); GCT_NetRememberGame() clears it. GCT_NetLastGame() returns
// {lobby = ..., name = ..., code = ..., root = ...} or nil.
static bool only(const char* s, size_t max, bool (*ok)(char))
{
   if (!s || strlen(s) > max) return false;
   for (; *s; s++)
      if (!ok(*s)) return false;
   return true;
}
static bool is_digit(char c) { return c >= '0' && c <= '9'; }
static bool is_code_char(char c) { return is_digit(c) || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '-'; }
static bool is_name_char(char c) { return c >= 0x20 && c < 0x7F; }

static int __cdecl GCT_NetRememberGame(lua_State* L)
{
   if (!g_last_game_path[0]) return 0;
   const char* lobby = lua::tostring(L, 1);
   if (!lobby) {
      WritePrivateProfileStringA("LastGame", nullptr, nullptr, g_last_game_path);
      return 0;
   }
   const char* name = lua::tostring(L, 2);
   const char* code = lua::tostring(L, 3);
   const char* root = lua::tostring(L, 4);
   if (!lobby[0] || !only(lobby, 20, is_digit) || !only(name ? name : "", 24, is_name_char) ||
       !only(code ? code : "", 16, is_code_char) || !only(root ? root : "", 20, is_digit)) {
      lua::pushboolean(L, 0);
      return 1;
   }
   WritePrivateProfileStringA("LastGame", "Lobby", lobby, g_last_game_path);
   WritePrivateProfileStringA("LastGame", "Name", name ? name : "", g_last_game_path);
   WritePrivateProfileStringA("LastGame", "Code", code ? code : "", g_last_game_path);
   WritePrivateProfileStringA("LastGame", "Root", root ? root : "", g_last_game_path);
   lua::pushboolean(L, 1);
   return 1;
}

static int __cdecl GCT_NetLastGame(lua_State* L)
{
   char lobby[32] = {}, name[32] = {}, code[32] = {}, root[32] = {};
   if (g_last_game_path[0]) {
      GetPrivateProfileStringA("LastGame", "Root", "", root, sizeof(root), g_last_game_path);
      GetPrivateProfileStringA("LastGame", "Lobby", "", lobby, sizeof(lobby), g_last_game_path);
      GetPrivateProfileStringA("LastGame", "Name", "", name, sizeof(name), g_last_game_path);
      GetPrivateProfileStringA("LastGame", "Code", "", code, sizeof(code), g_last_game_path);
   }
   // Read back with the same checks (the file can be edited by hand).
   if (!lobby[0] || !only(lobby, 20, is_digit) || !only(name, 24, is_name_char) || !only(code, 16, is_code_char)) {
      lua::pushnil(L);
      return 1;
   }
   lua::newtable(L);
   lua::pushstring(L, "lobby");
   lua::pushstring(L, lobby);
   lua::rawset(L, -3);
   lua::pushstring(L, "name");
   lua::pushstring(L, name);
   lua::rawset(L, -3);
   lua::pushstring(L, "code");
   lua::pushstring(L, code);
   lua::rawset(L, -3);
   lua::pushstring(L, "root");
   lua::pushstring(L, only(root, 20, is_digit) ? root : ""); // a bad root is dropped, not the game
   lua::rawset(L, -3);
   return 1;
}

// GCT_NetFriendGames(): { {name = ..., lobby = "id"}, ... } for friends in
// a lobby for this game (names made safe to show).
static int __cdecl GCT_NetFriendGames(lua_State* L)
{
   const auto list = net_friend_lobbies();
   lua::newtable(L);
   int i = 0;
   for (const auto& f : list) {
      std::string safe;
      for (unsigned char c : f.first) {
         if (safe.size() >= 20) break;
         safe += (c >= 0x20 && c <= 0x7E) ? (char)c : '?';
      }
      lua::pushnumber(L, (float)++i);
      lua::newtable(L);
      lua::pushstring(L, "name");
      lua::pushstring(L, safe.empty() ? "Friend" : safe.c_str());
      lua::rawset(L, -3);
      lua::pushstring(L, "lobby");
      lua::pushstring(L, std::to_string(f.second).c_str());
      lua::rawset(L, -3);
      lua::rawset(L, -3);
   }
   return 1;
}

// GCT_NetJoin(address): joins a host. Local backend: the port, as a string.
static int __cdecl GCT_NetJoin(lua_State* L)
{
   const char* address = lua::tostring(L, 1);
   lua::pushboolean(L, address && net_join(address) ? 1 : 0);
   return 1;
}

// GCT_NetLeave(): disconnects from everyone.
static int __cdecl GCT_NetLeave(lua_State*)
{
   net_leave();
   return 0;
}

// GCT_NetIsHost(): true while hosting.
static int __cdecl GCT_NetIsHost(lua_State* L)
{
   lua::pushboolean(L, net_is_host() ? 1 : 0);
   return 1;
}

// GCT_NetSend(peer, text): sends text to one peer. Returns true if queued.
static int __cdecl GCT_NetSend(lua_State* L)
{
   PeerId peer = 0;
   const char* text = lua::tostring(L, 2);
   const bool ok = parse_peer(lua::tostring(L, 1), peer) && text && net_send_text(peer, text);
   lua::pushboolean(L, ok ? 1 : 0);
   return 1;
}

// Calls Lua's gct_on_net_event(kind, peer, text) for each waiting event, if
// the current environment defines it. Errors are logged, never thrown.
static void deliver_net_events(lua_State* L)
{
   for (int i = 0; i < 64; i++) {
      const int top = lua::gettop(L);
      lua::pushstring(L, "gct_on_net_event");
      lua::gettable(L, addr::LUA_GLOBALSINDEX);
      const bool has_handler = lua::type(L, -1) == addr::LUA_TFUNCTION;
      if (!has_handler) {
         lua::settop(L, top);
         return; // events wait until an environment with a handler runs
      }

      NetEvent e;
      if (!net_pop_event(e)) {
         lua::settop(L, top);
         return;
      }
      const char* kind = e.kind == NetEvent::Kind::Joined ? "joined"
                       : e.kind == NetEvent::Kind::Left   ? "left"
                                                          : "text";
      const std::string peer = std::to_string(e.peer);
      lua::pushstring(L, kind);
      lua::pushstring(L, peer.c_str());
      lua::pushlstring(L, e.text.data(), e.text.size());
      if (lua::pcall(L, 3, 0, 0) != 0) {
         const char* msg = lua::tostring(L, -1);
         log_line("Lua error in gct_on_net_event (the game keeps running): %s", msg ? msg : "(no message)");
      }
      lua::settop(L, top);
   }
}

// Stands in for Lua's _ALERT while the mod's own code runs, so its errors
// reach gct.log instead of disappearing.
static int __cdecl gct_alert(lua_State* L)
{
   const char* msg = lua::tostring(L, 1);
   log_line("Lua error (the game keeps running): %s", msg ? msg : "(no message)");
   return 0;
}

// GCT_Clock(): seconds since the mod started, real time (for the scripts'
// waits; the game's mission clock restarts with each screen state).
static int __cdecl GCT_Clock(lua_State* L)
{
   static const ULONGLONG start = GetTickCount64();
   lua::pushnumber(L, (float)((GetTickCount64() - start) / 1000.0));
   return 1;
}

// The Lua environment the GCT_ functions were last put in (see ensure_registered).
static lua_State* g_registered_state = nullptr;
// ---- Clipboard and saved galaxy setups (galaxy.lua) -----------------------------

// Text only: printable ASCII, at most 4000 characters (a galaxy code).
static bool clean_text(const char* s, size_t max_len)
{
   if (!s) return false;
   size_t n = 0;
   for (; s[n]; n++) {
      if (n >= max_len) return false;
      const unsigned char c = (unsigned char)s[n];
      if (c < 32 || c > 126) return false;
   }
   return true;
}

// GCT_ClipboardSet(text): puts the text on the Windows clipboard.
static int __cdecl GCT_ClipboardSet(lua_State* L)
{
   const char* text = lua::tostring(L, 1);
   bool ok = false;
   if (clean_text(text, 4000) && OpenClipboard(nullptr)) {
      const size_t n = strlen(text) + 1;
      HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, n);
      if (mem) {
         void* p = GlobalLock(mem);
         if (p) {
            memcpy(p, text, n);
            GlobalUnlock(mem);
            EmptyClipboard();
            ok = SetClipboardData(CF_TEXT, mem) != nullptr;
         }
         if (!ok) GlobalFree(mem);
      }
      CloseClipboard();
   }
   lua::pushboolean(L, ok ? 1 : 0);
   return 1;
}

// GCT_ClipboardGet(): the clipboard's text (printable characters only, at
// most 4000), or nil.
static int __cdecl GCT_ClipboardGet(lua_State* L)
{
   char buf[4001] = {};
   size_t n = 0;
   if (OpenClipboard(nullptr)) {
      HANDLE h = GetClipboardData(CF_TEXT);
      const char* p = h ? (const char*)GlobalLock(h) : nullptr;
      if (p) {
         const size_t cap = GlobalSize(h);
         for (size_t i = 0; i < cap && p[i] && n < 4000; i++) {
            const unsigned char c = (unsigned char)p[i];
            if (c >= 32 && c <= 126) buf[n++] = (char)c;
         }
         GlobalUnlock(h);
      }
      CloseClipboard();
   }
   if (n == 0) {
      lua::pushnil(L);
   } else {
      lua::pushlstring(L, buf, n);
   }
   return 1;
}

// A saved setup's name: letters, digits, spaces, - and _, 1 to 24 characters.
static bool galaxy_name_ok(const char* name)
{
   if (!name || !name[0]) return false;
   size_t n = 0;
   for (; name[n]; n++) {
      const char c = name[n];
      if (n >= 24) return false;
      if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == ' ' ||
            c == '-' || c == '_'))
         return false;
   }
   return name[0] != ' ';
}

// GCT_GalaxySave(name, code): saves a galaxy setup as gct\galaxies\<name>.txt.
static int __cdecl GCT_GalaxySave(lua_State* L)
{
   const char* name = lua::tostring(L, 1);
   const char* code = lua::tostring(L, 2);
   bool ok = false;
   if (galaxy_name_ok(name) && clean_text(code, 4000) && g_galaxies_dir[0]) {
      CreateDirectoryA(g_galaxies_dir, nullptr);
      char path[MAX_PATH];
      sprintf_s(path, "%s%s.txt", g_galaxies_dir, name);
      FILE* f = nullptr;
      if (fopen_s(&f, path, "wb") == 0 && f) {
         ok = fwrite(code, 1, strlen(code), f) == strlen(code);
         fclose(f);
      }
   }
   lua::pushboolean(L, ok ? 1 : 0);
   return 1;
}

// GCT_GalaxyLoad(name): a saved setup's code, or nil.
static int __cdecl GCT_GalaxyLoad(lua_State* L)
{
   const char* name = lua::tostring(L, 1);
   char buf[4001] = {};
   size_t n = 0;
   if (galaxy_name_ok(name) && g_galaxies_dir[0]) {
      char path[MAX_PATH];
      sprintf_s(path, "%s%s.txt", g_galaxies_dir, name);
      FILE* f = nullptr;
      if (fopen_s(&f, path, "rb") == 0 && f) {
         n = fread(buf, 1, 4000, f);
         fclose(f);
      }
   }
   buf[n] = 0;
   if (n == 0 || !clean_text(buf, 4000)) {
      lua::pushnil(L);
   } else {
      lua::pushlstring(L, buf, n);
   }
   return 1;
}

// GCT_GalaxyList(): the saved setups' names, sorted (at most 64).
static int __cdecl GCT_GalaxyList(lua_State* L)
{
   std::vector<std::string> names;
   if (g_galaxies_dir[0]) {
      char pattern[MAX_PATH];
      sprintf_s(pattern, "%s*.txt", g_galaxies_dir);
      WIN32_FIND_DATAA fd;
      HANDLE h = FindFirstFileA(pattern, &fd);
      if (h != INVALID_HANDLE_VALUE) {
         do {
            if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
            std::string n = fd.cFileName;
            if (n.size() < 5) continue;
            n.resize(n.size() - 4);
            if (galaxy_name_ok(n.c_str()) && names.size() < 64) names.push_back(n);
         } while (FindNextFileA(h, &fd));
         FindClose(h);
      }
   }
   std::sort(names.begin(), names.end());
   lua::newtable(L);
   for (size_t i = 0; i < names.size(); i++) {
      lua::pushnumber(L, (float)(i + 1));
      lua::pushstring(L, names[i].c_str());
      lua::rawset(L, -3);
   }
   return 1;
}


void lua_bridge_on_new_state(lua_State* L)
{
   if (!L) return;
   lua::resolve();

   lua::set_global_function(L, "GCT_Log", GCT_Log);
   lua::set_global_function(L, "GCT_Version", GCT_Version);
   lua::set_global_function(L, "GCT_Ping", GCT_Ping);
   lua::set_global_function(L, "GCT_NetHost", GCT_NetHost);
   lua::set_global_function(L, "GCT_NetJoin", GCT_NetJoin);
   lua::set_global_function(L, "GCT_NetFriendGames", GCT_NetFriendGames);
   lua::set_global_function(L, "GCT_NetRememberGame", GCT_NetRememberGame);
   lua::set_global_function(L, "GCT_NetLastGame", GCT_NetLastGame);
   lua::set_global_function(L, "GCT_NetSetLobbyData", GCT_NetSetLobbyData);
   lua::set_global_function(L, "GCT_NetFindLobbies", GCT_NetFindLobbies);
   lua::set_global_function(L, "GCT_NetLobbyResults", GCT_NetLobbyResults);
   lua::set_global_function(L, "GCT_NetLobbyId", GCT_NetLobbyId);
   lua::set_global_function(L, "GCT_NetActive", GCT_NetActive);
   lua::set_global_function(L, "GCT_NetKick", GCT_NetKick);
   lua::set_global_function(L, "GCT_NetMakeCode", GCT_NetMakeCode);
   lua::set_global_function(L, "GCT_NetCodeHash", GCT_NetCodeHash);
   lua::set_global_function(L, "GCT_NetSameCode", GCT_NetSameCode);
   lua::set_global_function(L, "GCT_NetLeave", GCT_NetLeave);
   lua::set_global_function(L, "GCT_NetSend", GCT_NetSend);
   lua::set_global_function(L, "GCT_NetIsHost", GCT_NetIsHost);
   lua::set_global_function(L, "GCT_Clock", GCT_Clock);
   lua::set_global_function(L, "GCT_ClipboardSet", GCT_ClipboardSet);
   lua::set_global_function(L, "GCT_ClipboardGet", GCT_ClipboardGet);
   lua::set_global_function(L, "GCT_GalaxySave", GCT_GalaxySave);
   lua::set_global_function(L, "GCT_GalaxyLoad", GCT_GalaxyLoad);
   lua::set_global_function(L, "GCT_GalaxyList", GCT_GalaxyList);
   gc_sync_register(L);
   battle_register(L);
   voice_register(L);
   net_trace_register(L);

   g_registered_state = L;
   ++g_env_count;
   g_scripts_pending = true;
   log_line("Lua environment #%u opened: registered GCT_ functions", g_env_count);
}

// ---- Running the mod's scripts -------------------------------------------------

// Runs Lua source with errors logged, never thrown at the game. The game's
// _ALERT is swapped out only for the length of this call, then put back.
static void run_protected(lua_State* L, const char* code, size_t size, const char* chunk_name)
{
   const int top = lua::gettop(L);

   lua::pushstring(L, "_ALERT");
   lua::gettable(L, addr::LUA_GLOBALSINDEX); // the game's _ALERT, kept at top + 1
   lua::set_global_function(L, "_ALERT", gct_alert);

   const int status = lua::dobuffer(L, code, size, chunk_name);

   lua::settop(L, top + 1);       // drop anything the chunk returned
   lua::pushstring(L, "_ALERT");
   lua::insert(L, -2);            // stack: "_ALERT", original
   lua::settable(L, addr::LUA_GLOBALSINDEX);
   lua::settop(L, top);

   if (status != 0) log_line("Script %s stopped early (status %d).", chunk_name, status);
}

static bool read_text_file(const char* path, std::vector<char>& out)
{
   FILE* f = nullptr;
   if (fopen_s(&f, path, "rb") != 0 || !f) return false;
   fseek(f, 0, SEEK_END);
   long size = ftell(f);
   fseek(f, 0, SEEK_SET);
   if (size < 0 || size > 1024 * 1024) {
      fclose(f);
      return false;
   }
   out.resize((size_t)size);
   bool ok = fread(out.data(), 1, out.size(), f) == out.size();
   fclose(f);
   return ok;
}

static void run_script_file(lua_State* L, const char* file_name)
{
   char path[MAX_PATH];
   sprintf_s(path, "%s%s", g_scripts_dir, file_name);

   std::vector<char> code;
   if (!read_text_file(path, code)) {
      log_line("Script not found or unreadable: gct\\scripts\\%s", file_name);
      return;
   }

   // A leading '@' makes Lua report errors as "scripts/shell.lua:12: ...".
   char chunk_name[MAX_PATH];
   sprintf_s(chunk_name, "@scripts/%s", file_name);
   log_line("Running gct\\scripts\\%s", file_name);
   run_protected(L, code.data(), code.size(), chunk_name);
}

// The galaxy screen loads its saved state while it opens, before the first
// frame. shell.lua runs then (at that load) instead, so its wrappers are in
// place for the rest of the opening, like the screen the galaxy opens with.
// The mod notices a new Lua environment through its hook on the game's Lua
// start-up. When that hook is off (another mod hooked the same place first,
// as BF2GameExt does when it loads before this mod), a new environment is
// found here instead: one without the GCT_ functions gets them now.
static bool has_gct_functions(lua_State* L)
{
   const int top = lua::gettop(L);
   lua::pushstring(L, "GCT_Ping");
   lua::gettable(L, addr::LUA_GLOBALSINDEX);
   const bool found = lua::type(L, -1) == addr::LUA_TFUNCTION;
   lua::settop(L, top);
   return found;
}

static void ensure_registered(lua_State* L)
{
   if (L == g_registered_state && has_gct_functions(L)) return;
   if (has_gct_functions(L)) {
      g_registered_state = L;
      return;
   }
   static bool noted = false;
   if (!noted) {
      noted = true;
      log_line("Lua: the start-up hook is off; new Lua environments are found each frame instead");
   }
   lua_bridge_on_new_state(L);
}

// The galaxy screen is defined: the menus' start-up script got that far.
static bool galaxy_screen_defined(lua_State* L)
{
   const int top = lua::gettop(L);
   lua::pushstring(L, "ifs_freeform_main");
   lua::gettable(L, addr::LUA_GLOBALSINDEX);
   const bool found = lua::type(L, -1) == addr::LUA_TTABLE;
   lua::settop(L, top);
   return found;
}

void lua_bridge_run_shell_early(lua_State* L)
{
   if (!L) return;
   ensure_registered(L);
   if (*game_ptr<const unsigned*>(addr::GameState_mCurrentStateHash) != addr::kStateHashShell) return;
   // A read of the saved galaxy before the galaxy screen exists comes from
   // the menus' own start-up (another mod reading its settings, back from a
   // multiplayer match). Running shell.lua in the middle of that start-up
   // stopped it and left a black screen; shell.lua runs after it instead.
   if (g_scripts_pending && !galaxy_screen_defined(L)) {
      static bool noted = false;
      if (!noted) {
         noted = true;
         log_line("Galactic Conquest load during the menus' start-up (not the galaxy opening); scripts run after it");
      }
      return;
   }
   if (g_scripts_pending) {
      g_scripts_pending = false;
      log_line("Galaxy opening: running shell.lua before it does");
      run_script_file(L, "shell.lua");
      run_script_file(L, "online.lua");
      run_script_file(L, "chat.lua");
      run_script_file(L, "galaxy.lua");
   }
   gc_sync_apply_pending_in_place(L);
}

// A battle's mission script reads its first data file: mission_early.lua runs
// before it, once per battle, so it can wrap the functions the mission script
// uses to load its sides (a galaxy setup with other sides, or a map from the
// other era). mission.lua runs later, on the battle's first frame.
void lua_bridge_mission_early(lua_State* L)
{
   if (!L || g_mission_early_done) return;
   // A mission script defines both (the menus' scripts do not define
   // ScriptPostLoad).
   const int top = lua::gettop(L);
   lua::pushstring(L, "ScriptInit");
   lua::gettable(L, addr::LUA_GLOBALSINDEX);
   lua::pushstring(L, "ScriptPostLoad");
   lua::gettable(L, addr::LUA_GLOBALSINDEX);
   const bool mission = lua::type(L, -2) == addr::LUA_TFUNCTION && lua::type(L, -1) == addr::LUA_TFUNCTION;
   lua::settop(L, top);
   if (!mission) return;
   g_mission_early_done = true;
   ensure_registered(L);
   run_script_file(L, "mission_early.lua");
}

void lua_bridge_on_frame(unsigned state_hash, lua_State* L)
{
   if (state_hash != addr::kStateHashMission) g_mission_early_done = false;
   if (!L) return;
   ensure_registered(L);
   if (!g_scripts_pending) {
      deliver_net_events(L);
      gc_sync_on_frame(state_hash, L);
      return;
   }
   g_scripts_pending = false;

   if (state_hash == addr::kStateHashShell) {
      run_script_file(L, "shell.lua");
      run_script_file(L, "online.lua"); // the online menus (Phase 7)
      run_script_file(L, "chat.lua");   // chat (waiting room, galaxy)
      run_script_file(L, "galaxy.lua"); // the galaxy setup (Advanced): sides, planet maps
   } else if (state_hash == addr::kStateHashMission) {
      if (!g_mission_lua) return;
      run_script_file(L, "mission.lua");
   } else {
      return;
   }

   if (g_lua_error_test) {
      static const char kBroken[] =
         "GCT_Log(\"LuaErrorTest: calling a function that does not exist\")\n"
         "gct_function_that_does_not_exist()\n"
         "GCT_Log(\"LuaErrorTest: this line must never run\")\n";
      run_protected(L, kBroken, sizeof(kBroken) - 1, "@LuaErrorTest");
   }
}
