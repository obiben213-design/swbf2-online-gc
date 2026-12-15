// net_trace.cpp: a record of where the game's own network traffic goes.
//
// Battles use the game's own multiplayer, not the mod's Steam connection. When
// a player over the internet cannot get into the host's battle, this shows
// which addresses and ports each side's game sends to and hears from: whether
// the player's packets reach the host at all, and which address the player
// was given. It only watches (the Winsock calls go through unchanged).
//
// Each new address and direction is logged once; GCT_NetTraceDump() logs the
// packet counts so far (called when a battle join gives up).

#include "net_trace.hpp"

#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <detours.h>
#include <cstdio>
#include <cstring>

#include "log.hpp"
#include "lua_api.hpp"

namespace {

struct Endpoint {
   char dir;           // 'S' sent, 'R' received, 'B' bound, 'C' connected
   unsigned long ip;   // network order
   unsigned short port;
   unsigned long count;
   unsigned long bytes;
};

const int kMax = 64;
Endpoint g_seen[kMax];
int g_count = 0;
unsigned long g_dropped = 0;
CRITICAL_SECTION g_lock;
bool g_ready = false;

using sendto_t = int(WSAAPI*)(SOCKET, const char*, int, int, const sockaddr*, int);
using recvfrom_t = int(WSAAPI*)(SOCKET, char*, int, int, sockaddr*, int*);
using bind_t = int(WSAAPI*)(SOCKET, const sockaddr*, int);
using connect_t = int(WSAAPI*)(SOCKET, const sockaddr*, int);
using WSASendTo_t = int(WSAAPI*)(SOCKET, LPWSABUF, DWORD, LPDWORD, DWORD, const sockaddr*, int,
                                 LPWSAOVERLAPPED, LPWSAOVERLAPPED_COMPLETION_ROUTINE);
using WSARecvFrom_t = int(WSAAPI*)(SOCKET, LPWSABUF, DWORD, LPDWORD, LPDWORD, sockaddr*, LPINT,
                                   LPWSAOVERLAPPED, LPWSAOVERLAPPED_COMPLETION_ROUTINE);

sendto_t o_sendto = nullptr;
recvfrom_t o_recvfrom = nullptr;
bind_t o_bind = nullptr;
connect_t o_connect = nullptr;
WSASendTo_t o_WSASendTo = nullptr;
WSARecvFrom_t o_WSARecvFrom = nullptr;

const char* dir_name(char d)
{
   switch (d) {
   case 'S': return "sends to";
   case 'R': return "hears from";
   case 'B': return "listens on";
   default: return "connects to";
   }
}

void note(char dir, const sockaddr* a, int alen, long bytes)
{
   if (!g_ready || !a || alen < (int)sizeof(sockaddr_in) || a->sa_family != AF_INET) {
      return;
   }
   const sockaddr_in* in = reinterpret_cast<const sockaddr_in*>(a);
   EnterCriticalSection(&g_lock);
   for (int i = 0; i < g_count; ++i) {
      Endpoint& e = g_seen[i];
      if (e.dir == dir && e.ip == in->sin_addr.s_addr && e.port == in->sin_port) {
         e.count++;
         if (bytes > 0) e.bytes += (unsigned long)bytes;
         LeaveCriticalSection(&g_lock);
         return;
      }
   }
   if (g_count >= kMax) {
      g_dropped++;
      LeaveCriticalSection(&g_lock);
      return;
   }
   Endpoint& e = g_seen[g_count++];
   e.dir = dir;
   e.ip = in->sin_addr.s_addr;
   e.port = in->sin_port;
   e.count = 1;
   e.bytes = bytes > 0 ? (unsigned long)bytes : 0;
   char ip[INET_ADDRSTRLEN] = "?";
   InetNtopA(AF_INET, (void*)&in->sin_addr, ip, sizeof(ip));
   unsigned port = ntohs(in->sin_port);
   LeaveCriticalSection(&g_lock);
   log_line("Net trace: the game %s %s:%u", dir_name(dir), ip, port);
}

int WSAAPI h_sendto(SOCKET s, const char* buf, int len, int flags, const sockaddr* to, int tolen)
{
   int r = o_sendto(s, buf, len, flags, to, tolen);
   note('S', to, tolen, r > 0 ? r : 0);
   return r;
}

int WSAAPI h_recvfrom(SOCKET s, char* buf, int len, int flags, sockaddr* from, int* fromlen)
{
   int r = o_recvfrom(s, buf, len, flags, from, fromlen);
   if (r > 0 && from && fromlen) {
      note('R', from, *fromlen, r);
   }
   return r;
}

int WSAAPI h_bind(SOCKET s, const sockaddr* a, int alen)
{
   int r = o_bind(s, a, alen);
   if (r == 0) {
      note('B', a, alen, 0);
   }
   return r;
}

int WSAAPI h_connect(SOCKET s, const sockaddr* a, int alen)
{
   note('C', a, alen, 0);
   return o_connect(s, a, alen);
}

int WSAAPI h_WSASendTo(SOCKET s, LPWSABUF bufs, DWORD n, LPDWORD sent, DWORD flags, const sockaddr* to,
                       int tolen, LPWSAOVERLAPPED ov, LPWSAOVERLAPPED_COMPLETION_ROUTINE cr)
{
   int r = o_WSASendTo(s, bufs, n, sent, flags, to, tolen, ov, cr);
   note('S', to, tolen, (r == 0 && sent) ? (long)*sent : 0);
   return r;
}

int WSAAPI h_WSARecvFrom(SOCKET s, LPWSABUF bufs, DWORD n, LPDWORD got, LPDWORD flags, sockaddr* from,
                         LPINT fromlen, LPWSAOVERLAPPED ov, LPWSAOVERLAPPED_COMPLETION_ROUTINE cr)
{
   int r = o_WSARecvFrom(s, bufs, n, got, flags, from, fromlen, ov, cr);
   // Overlapped receives fill the address later; only completed ones count.
   if (r == 0 && !ov && from && fromlen) {
      note('R', from, *fromlen, got ? (long)*got : 0);
   }
   return r;
}

template <typename T>
bool attach(HMODULE ws, const char* name, T& original, T detour)
{
   original = reinterpret_cast<T>(GetProcAddress(ws, name));
   if (!original) {
      return false;
   }
   if (DetourTransactionBegin() != NO_ERROR) {
      original = nullptr;
      return false;
   }
   DetourUpdateThread(GetCurrentThread());
   LONG err = DetourAttach(reinterpret_cast<PVOID*>(&original), reinterpret_cast<PVOID>(detour));
   if (err == NO_ERROR) {
      err = DetourTransactionCommit();
   } else {
      DetourTransactionAbort();
   }
   if (err != NO_ERROR) {
      log_line("Net trace: could not watch %s (Detours error %ld)", name, err);
      original = nullptr;
      return false;
   }
   return true;
}

int __cdecl GCT_NetTraceDump(lua_State* /*L*/)
{
   net_trace_dump();
   return 0;
}

} // namespace

void net_trace_install()
{
   InitializeCriticalSection(&g_lock);
   // Already loaded (gct.dll links it); no LoadLibrary here, as this runs
   // while the game is still loading DLLs.
   HMODULE ws = GetModuleHandleA("ws2_32.dll");
   if (!ws) {
      log_line("Net trace: ws2_32.dll not found; not watching the game's network traffic");
      return;
   }
   int n = 0;
   n += attach(ws, "sendto", o_sendto, h_sendto);
   n += attach(ws, "recvfrom", o_recvfrom, h_recvfrom);
   n += attach(ws, "bind", o_bind, h_bind);
   n += attach(ws, "connect", o_connect, h_connect);
   n += attach(ws, "WSASendTo", o_WSASendTo, h_WSASendTo);
   n += attach(ws, "WSARecvFrom", o_WSARecvFrom, h_WSARecvFrom);
   g_ready = true;
   log_line("Net trace: watching the game's own network traffic (%d of 6 calls)", n);
}

void net_trace_dump()
{
   if (!g_ready) {
      return;
   }
   EnterCriticalSection(&g_lock);
   Endpoint copy[kMax];
   int count = g_count;
   unsigned long dropped = g_dropped;
   memcpy(copy, g_seen, sizeof(Endpoint) * (size_t)count);
   LeaveCriticalSection(&g_lock);
   log_line("Net trace: %d address(es) so far%s", count, dropped ? " (more not listed)" : "");
   for (int i = 0; i < count; ++i) {
      char ip[INET_ADDRSTRLEN] = "?";
      in_addr a;
      a.s_addr = copy[i].ip;
      InetNtopA(AF_INET, &a, ip, sizeof(ip));
      log_line("Net trace:   %s %s:%u, %lu time(s), %lu bytes", dir_name(copy[i].dir), ip,
               (unsigned)ntohs(copy[i].port), copy[i].count, copy[i].bytes);
   }
}

void net_trace_register(lua_State* L)
{
   lua::set_global_function(L, "GCT_NetTraceDump", GCT_NetTraceDump);
}
