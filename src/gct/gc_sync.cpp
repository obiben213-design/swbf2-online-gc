#include "gc_sync.hpp"

#include <cstdio>
#include <cstdlib>
#include <chrono>
#include <deque>
#include <map>
#include <string>
#include <vector>

#include "../gc/value.hpp"
#include "../net/net.hpp"
#include "../net/wire.hpp"
#include "log.hpp"
#include "lua_api.hpp"

#ifdef GCT_LUA_TEST
void read_ini_string(const char*, const char*, char* out, unsigned size, const char*);
#else
#include <windows.h>
static void read_ini_string(const char* section, const char* key, char* out, unsigned size, const char* path)
{
   GetPrivateProfileStringA(section, key, "", out, size, path);
}
#endif

namespace {

struct ReadStats {
   size_t items = 0;
   size_t skipped = 0; // functions and other values that cannot be data
   bool too_big = false;
};

const gc::Limits kLimits;

// Turn and action messages are small: tighter limits than a whole galaxy.
gc::Limits control_limits()
{
   gc::Limits l;
   l.max_depth = 6;
   l.max_items = 1024;
   l.max_string = 256;
   l.max_bytes = wire::kMaxControl;
   return l;
}

// Copies the Lua value at stack index `idx` (absolute) into `out`. Values
// that are not data (functions, userdata, threads) are skipped and counted.
bool read_lua(lua_State* L, int idx, gc::Value& out, size_t depth, ReadStats& st)
{
   if (++st.items > kLimits.max_items || depth >= kLimits.max_depth) {
      st.too_big = true;
      return false;
   }
   switch (lua::type(L, idx)) {
   case addr::LUA_TNIL:
      out = gc::Value::nil();
      return true;
   case addr::LUA_TBOOLEAN:
      out = gc::Value::boolean(lua::toboolean(L, idx) != 0);
      return true;
   case addr::LUA_TNUMBER:
      out = gc::Value::num(lua::tonumber(L, idx));
      return true;
   case addr::LUA_TSTRING: {
      size_t len = 0;
      const char* s = lua::tolstring(L, idx, &len);
      if (!s || len > kLimits.max_string) {
         st.too_big = true;
         return false;
      }
      out = gc::Value::string(std::string(s, len));
      return true;
   }
   case addr::LUA_TTABLE: {
      if (!lua::checkstack(L, 4)) {
         st.too_big = true;
         return false;
      }
      out = gc::Value::table();
      lua::pushnil(L);
      while (lua::next(L, idx) != 0) {
         // Stack: ... key value. Keys are copied before anything reads them as
         // strings, so lua_next never sees a changed key.
         const int top = lua::gettop(L);
         const int kt = lua::type(L, top - 1);
         gc::Value k, v;
         const bool key_ok = (kt == addr::LUA_TNUMBER || kt == addr::LUA_TSTRING) &&
                             read_lua(L, top - 1, k, depth + 1, st);
         const int vt = lua::type(L, top);
         const bool data = vt == addr::LUA_TNIL || vt == addr::LUA_TBOOLEAN || vt == addr::LUA_TNUMBER ||
                           vt == addr::LUA_TSTRING || vt == addr::LUA_TTABLE;
         if (key_ok && data && read_lua(L, top, v, depth + 1, st)) {
            out.entries.push_back(gc::Entry{std::move(k), std::move(v)});
         } else if (st.too_big) {
            lua::settop(L, top - 2); // drop key and value: the table walk ends here
            return false;
         } else {
            ++st.skipped;
         }
         lua::settop(L, top - 1); // keep the key for lua_next
      }
      return true;
   }
   default:
      ++st.skipped;
      out = gc::Value::nil();
      return true;
   }
}

// Builds the Lua version of a checked Value on top of the stack.
bool push_lua(lua_State* L, const gc::Value& v, size_t depth)
{
   if (depth >= kLimits.max_depth || !lua::checkstack(L, 4)) return false;
   switch (v.kind) {
   case gc::Value::Kind::Nil: lua::pushnil(L); return true;
   case gc::Value::Kind::False: lua::pushboolean(L, 0); return true;
   case gc::Value::Kind::True: lua::pushboolean(L, 1); return true;
   case gc::Value::Kind::Number: lua::pushnumber(L, v.number); return true;
   case gc::Value::Kind::String: lua::pushlstring(L, v.str.data(), v.str.size()); return true;
   case gc::Value::Kind::Table: {
      lua::newtable(L);
      const int t = lua::gettop(L);
      for (const gc::Entry& e : v.entries) {
         if (!push_lua(L, e.key, depth + 1)) return false;
         if (!push_lua(L, e.value, depth + 1)) return false;
         lua::rawset(L, t);
      }
      return true;
   }
   }
   return false;
}

gc::Value g_pending;        // the newest galaxy from the host, not yet applied
bool g_has_pending = false;

void on_snapshot(PeerId host, const std::vector<uint8_t>& bytes, uint64_t checksum)
{
   gc::Value state;
   if (!gc::decode(bytes.data(), bytes.size(), state, kLimits) || state.kind != gc::Value::Kind::Table) {
      log_line("GC: snapshot from host %llu is not valid galaxy data, ignored", (unsigned long long)host);
      return;
   }
   float count = 0;
   for (const auto& [k, v] : state.entries)
      if (k.kind == gc::Value::Kind::String && k.str == "n" && v.kind == gc::Value::Kind::Number) count = v.number;
   log_line("GC: received the galaxy from host %llu: %u bytes, %d values, checksum %016llx, valid",
            (unsigned long long)host, (unsigned)bytes.size(), (int)count, (unsigned long long)checksum);
   g_pending = std::move(state);
   g_has_pending = true; // applied on the next frame in the shell
}

// ---- Control messages (5c) ---------------------------------------------------

struct ControlMsg {
   PeerId from;
   gc::Value value;
};
std::deque<ControlMsg> g_control;
constexpr size_t kMaxControlQueue = 256;

void on_control(PeerId from, const std::vector<uint8_t>& bytes)
{
   gc::Value v;
   if (!gc::decode(bytes.data(), bytes.size(), v, control_limits()) || v.kind != gc::Value::Kind::Table) {
      log_line("GC: dropped a control message from %llu: not valid data", (unsigned long long)from);
      return;
   }
   if (g_control.size() >= kMaxControlQueue) {
      log_line("GC: control queue full, dropping the oldest message");
      g_control.pop_front();
   }
   g_control.push_back({from, std::move(v)});
}

// Values Lua keeps across shell restarts (each battle and each galaxy load
// restarts the shell and wipes its Lua state). Data only, like messages.
std::map<std::string, gc::Value> g_keep;
constexpr size_t kMaxKeep = 32;

bool parse_peer(const char* s, PeerId& out)
{
   if (!s || !*s) return false;
   for (const char* c = s; *c; c++)
      if (*c < '0' || *c > '9') return false;
   out = strtoull(s, nullptr, 10);
   return true;
}

// Reads the Lua value at idx into an encoded control message.
bool encode_arg(lua_State* L, int idx, std::vector<uint8_t>& out)
{
   gc::Value v;
   ReadStats st;
   if (lua::type(L, idx) != addr::LUA_TTABLE || !read_lua(L, idx, v, 0, st)) return false;
   return gc::encode(v, out, control_limits());
}

// GCT_GcSend(target, msg): target is a peer ID string, or "all" (host only).
int __cdecl GCT_GcSend(lua_State* L)
{
   const char* target = lua::tostring(L, 1);
   std::vector<uint8_t> bytes;
   bool ok = false;
   if (target && encode_arg(L, 2, bytes)) {
      PeerId peer = 0;
      if (strcmp(target, "all") == 0)
         ok = net_broadcast_control(bytes) >= 0;
      else if (parse_peer(target, peer))
         ok = net_send_control(peer, bytes);
   }
   lua::pushboolean(L, ok ? 1 : 0);
   return 1;
}

// GCT_KeepSet(name, value): remembers a data value for the rest of the session.
int __cdecl GCT_KeepSet(lua_State* L)
{
   size_t len = 0;
   const char* name = lua::type(L, 1) == addr::LUA_TSTRING ? lua::tolstring(L, 1, &len) : nullptr;
   if (!name || len == 0 || len > 32) return 0;
   gc::Value v;
   ReadStats st;
   if (!read_lua(L, 2, v, 0, st)) return 0;
   std::vector<uint8_t> check;
   if (!gc::encode(v, check, control_limits())) return 0;
   if (g_keep.size() >= kMaxKeep && !g_keep.count(name)) return 0;
   g_keep[std::string(name, len)] = std::move(v);
   return 0;
}

// GCT_KeepGet(name): the value stored with GCT_KeepSet, or nil.
int __cdecl GCT_KeepGet(lua_State* L)
{
   size_t len = 0;
   const char* name = lua::type(L, 1) == addr::LUA_TSTRING ? lua::tolstring(L, 1, &len) : nullptr;
   auto it = name ? g_keep.find(std::string(name, len)) : g_keep.end();
   if (it == g_keep.end() || !push_lua(L, it->second, 0)) lua::pushnil(L);
   return 1;
}

// GCT_NetSelf(): this player's ID as a string.
int __cdecl GCT_NetSelf(lua_State* L)
{
   const std::string id = std::to_string(net_self_id());
   lua::pushstring(L, id.c_str());
   return 1;
}

// GCT_NetName(id): a display name safe to show on screen.
int __cdecl GCT_NetName(lua_State* L)
{
   PeerId peer = 0;
   const std::string name = parse_peer(lua::tostring(L, 1), peer) ? net_display_name(peer) : "Player";
   lua::pushstring(L, name.c_str());
   return 1;
}

// GCT_NetPing(id): the last round trip to that player in milliseconds, or nil.
int __cdecl GCT_NetPing(lua_State* L)
{
   PeerId peer = 0;
   const int ms = parse_peer(lua::tostring(L, 1), peer) ? net_ping_ms(peer) : -1;
   if (ms < 0) {
      lua::pushnil(L);
   } else {
      lua::pushnumber(L, (float)ms);
   }
   return 1;
}

// ---- Live galaxy deltas (5d) -------------------------------------------------
// The host's Lua hands over the shared galaxy values ~10 times a second. Only
// values whose encoding changed are sent, so nothing goes out while nothing
// happens. Players apply them in place and compare checksums.

constexpr int kStateValues = 26;
std::vector<uint8_t> g_last_sent[kStateValues + 1]; // encoding of each value as last sent
uint32_t g_delta_seq = 0;

// The value at index i of a {[1]=..., n=26} table, or nil.
const gc::Value* tuple_at(const gc::Value& t, int i)
{
   for (const gc::Entry& e : t.entries)
      if (e.key.kind == gc::Value::Kind::Number && e.key.number == (float)i) return &e.value;
   return nullptr;
}

// Values 16-18 are the fleet screen's undo memory. They are synced for the
// acting player, but each screen resets them on its own, so they are left
// out of the checksum.
bool in_checksum(int i)
{
   return i < 16 || i > 18;
}

bool encode_tuple(const gc::Value& t, std::vector<uint8_t> (&parts)[kStateValues + 1], uint64_t& sum)
{
   std::vector<uint8_t> all;
   for (int i = 1; i <= kStateValues; i++) {
      const gc::Value* v = tuple_at(t, i);
      if (!gc::encode(v ? *v : gc::Value::nil(), parts[i], kLimits)) return false;
      if (in_checksum(i)) all.insert(all.end(), parts[i].begin(), parts[i].end());
   }
   sum = gc::checksum(all.data(), all.size());
   return true;
}

std::string hex64(uint64_t v)
{
   char buf[17];
   snprintf(buf, sizeof(buf), "%016llx", (unsigned long long)v);
   return buf;
}

bool read_tuple(lua_State* L, int idx, gc::Value& out)
{
   ReadStats st;
   return lua::type(L, idx) == addr::LUA_TTABLE && read_lua(L, idx, out, 0, st);
}

// GCT_GcChecksum(state): checksum of the 26 shared values, as a hex string.
int __cdecl GCT_GcChecksum(lua_State* L)
{
   gc::Value t;
   std::vector<uint8_t> parts[kStateValues + 1];
   uint64_t sum = 0;
   if (!read_tuple(L, 1, t) || !encode_tuple(t, parts, sum)) {
      lua::pushnil(L);
      return 1;
   }
   lua::pushstring(L, hex64(sum).c_str());
   return 1;
}

std::vector<uint8_t> g_last_proposed[kStateValues + 1]; // player: baseline for proposals

// Builds {values = {[i] = v}, cleared = {[i] = true}} for the values whose
// encoding differs from `baseline`, then moves the baseline forward.
int diff_tuple(const gc::Value& t, std::vector<uint8_t> (&parts)[kStateValues + 1],
               std::vector<uint8_t> (&baseline)[kStateValues + 1], gc::Value& values, gc::Value& cleared)
{
   int changed = 0;
   values = gc::Value::table();
   cleared = gc::Value::table();
   for (int i = 1; i <= kStateValues; i++) {
      if (parts[i] == baseline[i]) continue;
      const gc::Value* v = tuple_at(t, i);
      if (v && v->kind != gc::Value::Kind::Nil)
         values.entries.push_back(gc::Entry{gc::Value::num((float)i), *v});
      else // a table cannot hold nil, so nil values are listed separately
         cleared.entries.push_back(gc::Entry{gc::Value::num((float)i), gc::Value::boolean(true)});
      ++changed;
   }
   return changed;
}

bool g_send_full = false; // the next update carries every value

// GCT_GcResendAll(): host only. The next update sends every shared value, not
// only the changed ones, marked full. A player out of step applies it in
// place, without reloading the galaxy.
int __cdecl GCT_GcResendAll(lua_State*)
{
   if (net_is_host()) {
      for (int i = 1; i <= kStateValues; i++) g_last_sent[i].clear();
      g_send_full = true;
   }
   return 0;
}

// GCT_GcSyncState(state): host only. Sends the values that changed since the
// last call to every player. Returns the number of values sent.
int __cdecl GCT_GcSyncState(lua_State* L)
{
   gc::Value t;
   std::vector<uint8_t> parts[kStateValues + 1];
   uint64_t sum = 0;
   int changed = 0;
   if (net_is_host() && read_tuple(L, 1, t) && encode_tuple(t, parts, sum)) {
      gc::Value values, cleared;
      changed = diff_tuple(t, parts, g_last_sent, values, cleared);
      if (changed) {
         gc::Value msg = gc::Value::table();
         msg.entries.push_back(gc::Entry{gc::Value::string("kind"), gc::Value::string("delta")});
         msg.entries.push_back(gc::Entry{gc::Value::string("seq"), gc::Value::num((float)++g_delta_seq)});
         msg.entries.push_back(gc::Entry{gc::Value::string("sum"), gc::Value::string(hex64(sum))});
         msg.entries.push_back(gc::Entry{gc::Value::string("values"), std::move(values)});
         msg.entries.push_back(gc::Entry{gc::Value::string("cleared"), std::move(cleared)});
         if (g_send_full)
            msg.entries.push_back(gc::Entry{gc::Value::string("full"), gc::Value::boolean(true)});
         std::vector<uint8_t> bytes;
         if (gc::encode(msg, bytes, control_limits())) {
            net_broadcast_control(bytes);
            for (int i = 1; i <= kStateValues; i++) g_last_sent[i] = parts[i];
            log_line("GC: delta %u sent: %d value(s) changed%s, checksum %s", g_delta_seq, changed,
                     g_send_full ? " (every value, for a player out of step)" : "", hex64(sum).c_str());
            g_send_full = false;
         } else {
            log_line("GC: a delta was too large to send; players will resync");
            changed = 0;
         }
      }
   }
   lua::pushnumber(L, (float)changed);
   return 1;
}

// GCT_GcProposeState(state, host, reset): a player who is acting sends the
// values they changed to the host, which checks and applies them. With
// reset = true it only records the current state as the starting point. A
// fourth argument, a table of value numbers, keeps those values' starting
// points as they were (the acting player's own changes not yet sent).
int __cdecl GCT_GcProposeState(lua_State* L)
{
   gc::Value t;
   std::vector<uint8_t> parts[kStateValues + 1];
   uint64_t sum = 0;
   PeerId host = 0;
   const bool reset = lua::toboolean(L, 3) != 0;
   int changed = 0;
   if (!net_is_host() && read_tuple(L, 1, t) && encode_tuple(t, parts, sum)) {
      if (reset) {
         const bool has_keep = lua::type(L, 4) == addr::LUA_TTABLE;
         for (int i = 1; i <= kStateValues; i++) {
            bool keep = false;
            if (has_keep) {
               lua::pushnumber(L, (float)i);
               lua::gettable(L, 4);
               keep = lua::toboolean(L, -1) != 0;
               lua::settop(L, -2);
            }
            if (!keep) g_last_proposed[i] = parts[i];
         }
      } else if (parse_peer(lua::tostring(L, 2), host)) {
         gc::Value values, cleared;
         changed = diff_tuple(t, parts, g_last_proposed, values, cleared);
         if (changed) {
            gc::Value msg = gc::Value::table();
            msg.entries.push_back(gc::Entry{gc::Value::string("kind"), gc::Value::string("propose")});
            msg.entries.push_back(gc::Entry{gc::Value::string("values"), std::move(values)});
            msg.entries.push_back(gc::Entry{gc::Value::string("cleared"), std::move(cleared)});
            std::vector<uint8_t> bytes;
            if (gc::encode(msg, bytes, control_limits()) && net_send_control(host, bytes)) {
               for (int i = 1; i <= kStateValues; i++) g_last_proposed[i] = parts[i];
               log_line("GC: proposed %d changed value(s) to the host", changed);
            } else {
               changed = 0;
            }
         }
      }
   }
   lua::pushnumber(L, (float)changed);
   return 1;
}

// GCT_GcLocalChanges(state): on a player, the value numbers that differ from
// what was last sent to the host (or last received from it), as {[i] = true}.
int __cdecl GCT_GcLocalChanges(lua_State* L)
{
   gc::Value t;
   std::vector<uint8_t> parts[kStateValues + 1];
   uint64_t sum = 0;
   lua::newtable(L);
   const int out = lua::gettop(L);
   if (!net_is_host() && read_tuple(L, 1, t) && encode_tuple(t, parts, sum)) {
      for (int i = 1; i <= kStateValues; i++) {
         if (parts[i] != g_last_proposed[i]) {
            lua::pushnumber(L, (float)i);
            lua::pushboolean(L, 1);
            lua::settable(L, out);
         }
      }
   }
   return 1;
}

// GCT_Config(name): a setting from [Net] in gct.ini ("Mode", "AfkSeconds",
// "BattleRules").
char g_ini_path[260] = {};
int __cdecl GCT_Config(lua_State* L)
{
   const char* name = lua::tostring(L, 1);
   char value[64] = {};
   if (name && (strcmp(name, "Mode") == 0 || strcmp(name, "AfkSeconds") == 0 ||
                strcmp(name, "BattleRules") == 0 || strcmp(name, "BattleBots") == 0 || strcmp(name, "RemaPack") == 0 || strcmp(name, "BattlePrefs") == 0 ||
                strcmp(name, "HotController") == 0 || strcmp(name, "SoloOnline") == 0 || strcmp(name, "MissionSetup") == 0 ||
                strcmp(name, "MetagameSide") == 0 || strcmp(name, "GalaxyState") == 0) && g_ini_path[0])
      read_ini_string("Net", name, value, sizeof(value), g_ini_path);
   if (value[0])
      lua::pushstring(L, value);
   else
      lua::pushnil(L);
   return 1;
}

uint64_t g_next_tick_us = 0;

uint64_t now_us()
{
   using namespace std::chrono;
   return (uint64_t)duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count();
}

// Calls Lua's gct_on_frame() about 10 times a second, if it is defined.
void tick_lua(lua_State* L)
{
   const uint64_t t = now_us();
   if (t < g_next_tick_us) return;
   g_next_tick_us = t + 100 * 1000;
   const int top = lua::gettop(L);
   lua::pushstring(L, "gct_on_frame");
   lua::gettable(L, addr::LUA_GLOBALSINDEX);
   if (lua::type(L, -1) == addr::LUA_TFUNCTION && lua::pcall(L, 0, 0, 0) != 0) {
      const char* msg = lua::tostring(L, -1);
      log_line("Lua error in gct_on_frame (the game keeps running): %s", msg ? msg : "(no message)");
   }
   lua::settop(L, top);
}

void deliver_control(lua_State* L)
{
   for (int i = 0; i < 32 && !g_control.empty(); i++) {
      const int top = lua::gettop(L);
      lua::pushstring(L, "gct_on_gc_message");
      lua::gettable(L, addr::LUA_GLOBALSINDEX);
      if (lua::type(L, -1) != addr::LUA_TFUNCTION) {
         lua::settop(L, top);
         return;
      }
      ControlMsg m = std::move(g_control.front());
      g_control.pop_front();
      const std::string from = std::to_string(m.from);
      lua::pushstring(L, from.c_str());
      if (!push_lua(L, m.value, 0)) {
         lua::settop(L, top);
         continue;
      }
      if (lua::pcall(L, 2, 0, 0) != 0) {
         const char* msg = lua::tostring(L, -1);
         log_line("Lua error in gct_on_gc_message (the game keeps running): %s", msg ? msg : "(no message)");
      }
      lua::settop(L, top);
   }
}

} // namespace

void gc_sync_init(const char* ini_path)
{
   snprintf(g_ini_path, sizeof(g_ini_path), "%s", ini_path ? ini_path : "");
   net_set_snapshot_handler(on_snapshot);
   net_set_control_handler(on_control);
}

int __cdecl GCT_GcSendNextSave(lua_State*);

void gc_sync_register(lua_State* L)
{
   lua::set_global_function(L, "GCT_GcSend", GCT_GcSend);
   lua::set_global_function(L, "GCT_KeepSet", GCT_KeepSet);
   lua::set_global_function(L, "GCT_KeepGet", GCT_KeepGet);
   lua::set_global_function(L, "GCT_NetSelf", GCT_NetSelf);
   lua::set_global_function(L, "GCT_NetName", GCT_NetName);
   lua::set_global_function(L, "GCT_NetPing", GCT_NetPing);
   lua::set_global_function(L, "GCT_GcChecksum", GCT_GcChecksum);
   lua::set_global_function(L, "GCT_GcSyncState", GCT_GcSyncState);
   lua::set_global_function(L, "GCT_GcProposeState", GCT_GcProposeState);
   lua::set_global_function(L, "GCT_Config", GCT_Config);
   lua::set_global_function(L, "GCT_GcLocalChanges", GCT_GcLocalChanges);
   lua::set_global_function(L, "GCT_GcSendNextSave", GCT_GcSendNextSave);
   lua::set_global_function(L, "GCT_GcResendAll", GCT_GcResendAll);
}

bool g_send_next_save = false;

// GCT_GcSendNextSave(): the game's next Galactic Conquest save goes to every
// player as the whole galaxy.
int __cdecl GCT_GcSendNextSave(lua_State*)
{
   g_send_next_save = true;
   return 0;
}

// A Galactic Conquest save holds 26 values (ifs_freeform_main:SaveState).
constexpr int kGalaxyValues = 26;

void gc_sync_on_save_metagame(lua_State* L)
{
   const int top = lua::gettop(L);

   // The Remaster mod saves its settings table in front of the galaxy when a
   // battle starts, and saves its settings alone at other times. Its table is
   // skipped, and a save with fewer values than a galaxy is not one.
   int first = 1;
   if (top >= 1 && lua::type(L, 1) == addr::LUA_TTABLE) {
      lua::pushstring(L, "isRemaDatabase");
      lua::gettable(L, 1);
      if (lua::toboolean(L, -1)) first = 2;
      lua::settop(L, top);
   }
   const int n = top - first + 1;
   if (n < kGalaxyValues) {
      log_line("GC: a save with %d value(s) is not a galaxy (another mod's settings); ignored", n);
      return;
   }

   // The state is the galaxy's values 1..n, stored as {[1]=..., ..., n=n}.
   gc::Value state = gc::Value::table();
   ReadStats st;
   for (int i = 1; i <= n; i++) {
      gc::Value v;
      if (!read_lua(L, first + i - 1, v, 1, st)) break;
      state.entries.push_back(gc::Entry{gc::Value::num((float)i), std::move(v)});
   }
   state.entries.push_back(gc::Entry{gc::Value::string("n"), gc::Value::num((float)n)});

   std::vector<uint8_t> bytes;
   if (st.too_big || !gc::encode(state, bytes, kLimits)) {
      log_line("GC: the Galactic Conquest state is over the mod's size limits; not sent");
      return;
   }
   const uint64_t sum = gc::checksum(bytes.data(), bytes.size());
   log_line("GC: galaxy saved by the game: %d values, %u bytes, checksum %016llx%s", n, (unsigned)bytes.size(),
            (unsigned long long)sum, st.skipped ? " (non-data values skipped)" : "");
   // Only the saves the scripts ask to send (a join, a resync, a rejected
   // change) go out; the game also saves before every battle, and players
   // already have that galaxy from the live updates.
   if (net_is_host()) net_set_host_snapshot(bytes, sum, g_send_next_save);
   g_send_next_save = false;
}

void gc_sync_apply_pending_in_place(lua_State* L)
{
   net_update(); // a galaxy that arrived while the game was loading
   if (!g_has_pending) return;
   const int top = lua::gettop(L);
   lua::pushstring(L, "gct_apply_galaxy");
   lua::gettable(L, addr::LUA_GLOBALSINDEX);
   if (lua::type(L, -1) != addr::LUA_TFUNCTION) {
      lua::settop(L, top);
      return;
   }
   if (!push_lua(L, g_pending, 0)) {
      lua::settop(L, top);
      return;
   }
   lua::pushboolean(L, 1); // in place: the galaxy is opening right now
   g_has_pending = false;
   log_line("GC: the host's galaxy is here as the galaxy opens; opening that one");
   if (lua::pcall(L, 2, 0, 0) != 0) {
      const char* msg = lua::tostring(L, -1);
      log_line("Lua error in gct_apply_galaxy (the game keeps running): %s", msg ? msg : "(no message)");
   }
   lua::settop(L, top);
}

void gc_sync_on_frame(unsigned state_hash, lua_State* L)
{
   if (state_hash == addr::kStateHashMission) {
      // Battles: mission.lua handles the battle messages (who has loaded).
      if (!g_has_pending) deliver_control(L);
      tick_lua(L);
      return;
   }
   if (state_hash != addr::kStateHashShell) return;
   // A waiting galaxy goes first: messages sent after it belong to the shell
   // that opens once it is loaded, so they wait until then.
   if (!g_has_pending) {
      deliver_control(L);
      tick_lua(L);
      return;
   }

   const int top = lua::gettop(L);
   lua::pushstring(L, "gct_apply_galaxy");
   lua::gettable(L, addr::LUA_GLOBALSINDEX);
   if (lua::type(L, -1) != addr::LUA_TFUNCTION) {
      lua::settop(L, top); // shell.lua has not defined it (yet)
      return;
   }
   g_has_pending = false;
   if (!push_lua(L, g_pending, 0)) {
      log_line("GC: could not build the galaxy in Lua, not applied");
      lua::settop(L, top);
      return;
   }
   log_line("GC: applying the host's galaxy");
   if (lua::pcall(L, 1, 0, 0) != 0) {
      const char* msg = lua::tostring(L, -1);
      log_line("Lua error in gct_apply_galaxy (the game keeps running): %s", msg ? msg : "(no message)");
   }
   lua::settop(L, top);
}
