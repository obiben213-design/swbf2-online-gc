// net_objects.cpp: logs the game's list of networked map objects.
//
// When a map loads, each machine numbers the map's networked objects in the
// order it finds them (0x5C9B20 fills the list). Updates from the server name
// an object by that number (0x5BCFC0 and 0x5BD340 read it as 8 bits and look
// it up with no check). If a player's game numbers a map differently from the
// server, the lookup finds nothing and the game crashes. This file only logs
// the list, so two machines' lists for the same map can be compared.
//
// Layout (Steam exe): a table object at 0x1ED5D58, its count at 0x1ED655C and
// its array of node pointers at 0x1ED6560. Each node is
// { object, entity, key, index }.

#include "net_objects.hpp"

#include <windows.h>
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "game_addrs.hpp"
#include "battle.hpp"
#include "log.hpp"

namespace {

constexpr uintptr_t kCount = 0x1ED655C;
constexpr uintptr_t kArray = 0x1ED6560;
constexpr uintptr_t kReadCheck = 0x5CFE69; // cmp edx,[0x1ED655C]
constexpr uintptr_t kLookup1 = 0x5BD00A;   // mov ecx,[eax*4+0x1ED6560]
constexpr uintptr_t kLookup2 = 0x5BD36B;
constexpr uint32_t kMax = 256;

int g_found = -1; // -1 not checked, 0 not this exe, 1 ok
uint32_t g_last_count = 0;
uint32_t g_last_sum = 0;
bool g_fault_logged = false;

bool found()
{
   if (g_found < 0) {
      g_found = battle_code_refers_to(kReadCheck, kCount, 6) && battle_code_refers_to(kLookup1, kArray, 7) &&
                        battle_code_refers_to(kLookup2, kArray, 7)
                   ? 1
                   : 0;
      if (!g_found) log_line("Map object list: not found in this exe, not logging it");
   }
   return g_found == 1;
}

bool readable(const void* p, size_t n)
{
   if (!p) return false;
   MEMORY_BASIC_INFORMATION mbi;
   if (!VirtualQuery(p, &mbi, sizeof(mbi))) return false;
   if (mbi.State != MEM_COMMIT) return false;
   const DWORD ok = PAGE_READONLY | PAGE_READWRITE | PAGE_WRITECOPY | PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE |
                    PAGE_EXECUTE_WRITECOPY;
   if (!(mbi.Protect & ok) || (mbi.Protect & PAGE_GUARD)) return false;
   const uintptr_t end = (uintptr_t)mbi.BaseAddress + mbi.RegionSize;
   return (uintptr_t)p + n <= end;
}

bool printable(unsigned char c)
{
   return c >= 0x20 && c < 0x7F;
}

// A short string at p, if p points at one (4 to 47 printable characters).
bool read_string(uintptr_t p, char* out, size_t out_len)
{
   if (!readable((const void*)p, 48)) return false;
   const unsigned char* s = (const unsigned char*)p;
   size_t n = 0;
   while (n < 47 && printable(s[n])) n++;
   if (n < 4 || s[n] != 0) return false;
   if (n >= out_len) n = out_len - 1;
   memcpy(out, s, n);
   out[n] = 0;
   return true;
}

uint32_t exe_rel(uint32_t v)
{
   const uintptr_t base = g_exe_base;
   if (v >= base && v < base + 0x2000000) return v - (uint32_t)base + addr::kUnrelocatedBase;
   return 0;
}

// Strings the entity points at or holds, which usually include its name.
void log_entity_strings(uint32_t entity)
{
   if (!readable((const void*)(uintptr_t)entity, 0x400)) return;
   const unsigned char* e = (const unsigned char*)(uintptr_t)entity;
   int shown = 0;
   char text[64];
   for (uint32_t off = 0; off < 0x400 && shown < 6; off += 4) {
      uint32_t v;
      memcpy(&v, e + off, 4);
      if (v < 0x10000) continue;
      if (read_string(v, text, sizeof(text))) {
         log_line("      +0x%03X -> \"%s\"", off, text);
         shown++;
      }
   }
   for (uint32_t off = 0; off < 0x400 && shown < 8;) {
      uint32_t n = 0;
      while (off + n < 0x400 && printable(e[off + n])) n++;
      if (n >= 5 && off + n < 0x400 && e[off + n] == 0) {
         const uint32_t len = n < sizeof(text) - 1 ? n : (uint32_t)sizeof(text) - 1;
         memcpy(text, e + off, len);
         text[len] = 0;
         log_line("      +0x%03X \"%s\"", off, text);
         shown++;
      }
      off += n ? n : 1;
   }
}

void dump(const char* why)
{
   const uint32_t count = *game_ptr<const uint32_t*>(kCount);
   const uint32_t* arr = game_ptr<const uint32_t*>(kArray);
   log_line("Map object list (%s): %u objects", why, count);
   const uint32_t n = count < kMax ? count : kMax;
   for (uint32_t i = 0; i < n; i++) {
      const uint32_t node = arr[i];
      if (!readable((const void*)(uintptr_t)node, 16)) {
         log_line("   %3u: (none, 0x%08X)", i, node);
         continue;
      }
      const uint32_t* nd = (const uint32_t*)(uintptr_t)node;
      const uint32_t object = nd[0], entity = nd[1], key = nd[2], index = nd[3];
      uint32_t evt = 0, ovt = 0;
      if (readable((const void*)(uintptr_t)entity, 4)) evt = exe_rel(*(const uint32_t*)(uintptr_t)entity);
      if (readable((const void*)(uintptr_t)object, 4)) ovt = exe_rel(*(const uint32_t*)(uintptr_t)object);
      log_line("   %3u: key 0x%08X index %u entity class 0x%06X object class 0x%06X", i, key, index, evt, ovt);
      log_entity_strings(entity);
   }
}

} // namespace

void net_objects_frame()
{
   if (g_found == 0) return;
   if (!found()) return;
   const uint32_t count = *game_ptr<const uint32_t*>(kCount);
   const uint32_t* arr = game_ptr<const uint32_t*>(kArray);
   uint32_t sum = count;
   const uint32_t n = count < kMax ? count : kMax;
   for (uint32_t i = 0; i < n; i++) sum = sum * 31 + arr[i];
   if (count == g_last_count && sum == g_last_sum) return;
   g_last_count = count;
   g_last_sum = sum;
   if (count) dump("map loaded");
}

void net_objects_on_fault(_EXCEPTION_POINTERS* info, unsigned long exe_offset)
{
   if (g_fault_logged || !info || !info->ContextRecord) return;
   const unsigned long at = exe_offset + (unsigned long)addr::kUnrelocatedBase;
   int slot = 0;
   if (at >= 0x5BD000 && at < 0x5BD060) slot = 0x4C;
   else if (at >= 0x5BD360 && at < 0x5BD3A0) slot = 0x10;
   if (!slot || !found()) return;
   g_fault_logged = true;
   const uintptr_t ebp = (uintptr_t)info->ContextRecord->Ebp;
   uint32_t asked = 0xFFFFFFFF;
   if (readable((const void*)(ebp - slot), 4)) asked = *(const uint32_t*)(ebp - slot);
   log_line("Map object list: the server named object %u, which this game does not have", asked);
   dump("at the crash");
}
