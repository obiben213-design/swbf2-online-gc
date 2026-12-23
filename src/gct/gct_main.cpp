// gct.dll: the mod itself. Loaded by the dsound.dll proxy, which calls GCT_Init.
//
// GCT_Init runs inside the loader's DllMain, under the Windows loader lock,
// before the game's code is runnable. Rules for anything added here:
//   - never call game functions (they fault on Steam at this point)
//   - never wait on another thread
//   - only set things up (read files, install hooks); real work runs from the
//     hooks in hooks.cpp, on the game's main thread

#include <windows.h>
#include <intrin.h>
#include <cstdio>
#include <cstring>
#include <detours.h>

#include "net_trace.hpp"
#include "exe_check.hpp"
#include "hooks.hpp"
#include "lua_bridge.hpp"
#include "gc_sync.hpp"
#include "battle.hpp"
#include "voice.hpp"
#include "net_objects.hpp"
#include "../net/net.hpp"
#include "log.hpp"
#include "version.hpp"

static bool g_enabled = false;

static LPTOP_LEVEL_EXCEPTION_FILTER g_prev_filter = nullptr;

static LONG WINAPI crash_filter(EXCEPTION_POINTERS* info)
{
   const EXCEPTION_RECORD* rec = info ? info->ExceptionRecord : nullptr;
   if (rec) {
      HMODULE mod = nullptr;
      char name[MAX_PATH] = "?";
      const uintptr_t at = (uintptr_t)rec->ExceptionAddress;
      if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                             (LPCSTR)rec->ExceptionAddress, &mod) && mod) {
         GetModuleFileNameA(mod, name, sizeof(name));
      }
      const char* base = strrchr(name, '\\');
      log_line("CRASH: exception 0x%08lX at %s+0x%lX (address 0x%08lX)", (unsigned long)rec->ExceptionCode,
               base ? base + 1 : name, (unsigned long)(mod ? at - (uintptr_t)mod : 0), (unsigned long)at);
   }
   return g_prev_filter ? g_prev_filter(info) : EXCEPTION_CONTINUE_SEARCH;
}

// Which code ended the game: logged from ExitProcess / TerminateProcess, with
// the module and offset that called it.
static void log_caller(const char* what, unsigned code, void* ret)
{
   HMODULE mod = nullptr;
   char name[MAX_PATH] = "?";
   if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                          (LPCSTR)ret, &mod) && mod) {
      GetModuleFileNameA(mod, name, sizeof(name));
   }
   const char* base = strrchr(name, '\\');
   log_line("Game closing: %s(%u) called from %s+0x%lX", what, code, base ? base + 1 : name,
            (unsigned long)(mod ? (uintptr_t)ret - (uintptr_t)mod : 0));
}

static VOID(WINAPI* real_ExitProcess)(UINT) = ExitProcess;
static BOOL(WINAPI* real_TerminateProcess)(HANDLE, UINT) = TerminateProcess;

static VOID WINAPI hook_ExitProcess(UINT code)
{
   log_caller("ExitProcess", code, _ReturnAddress());
   real_ExitProcess(code);
}

static BOOL WINAPI hook_TerminateProcess(HANDLE process, UINT code)
{
   if (process == GetCurrentProcess() || GetProcessId(process) == GetCurrentProcessId()) {
      log_caller("TerminateProcess", code, _ReturnAddress());
   }
   return real_TerminateProcess(process, code);
}

static void log_exits()
{
   if (DetourTransactionBegin() != NO_ERROR) return;
   DetourUpdateThread(GetCurrentThread());
   DetourAttach(&(PVOID&)real_ExitProcess, hook_ExitProcess);
   DetourAttach(&(PVOID&)real_TerminateProcess, hook_TerminateProcess);
   if (DetourTransactionCommit() != NO_ERROR) log_line("Could not watch for the game closing");
}

// The game catches access violations on its main thread and quits without a
// word, so the mod looks at them first (it only logs; the game carries on as
// it would). Only the first few are written.
static LONG WINAPI first_look(EXCEPTION_POINTERS* info)
{
   static volatile LONG count = 0;
   const EXCEPTION_RECORD* rec = info ? info->ExceptionRecord : nullptr;
   if (!rec) return EXCEPTION_CONTINUE_SEARCH;
   const DWORD code = rec->ExceptionCode;
   if (code != EXCEPTION_ACCESS_VIOLATION && code != EXCEPTION_ILLEGAL_INSTRUCTION &&
       code != EXCEPTION_STACK_OVERFLOW && code != EXCEPTION_INT_DIVIDE_BY_ZERO) {
      return EXCEPTION_CONTINUE_SEARCH;
   }
   if (InterlockedIncrement(&count) > 5) return EXCEPTION_CONTINUE_SEARCH;
   HMODULE mod = nullptr;
   char name[MAX_PATH] = "?";
   const uintptr_t at = (uintptr_t)rec->ExceptionAddress;
   if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                          (LPCSTR)rec->ExceptionAddress, &mod) && mod) {
      GetModuleFileNameA(mod, name, sizeof(name));
   }
   const char* base = strrchr(name, '\\');
   const unsigned long target = rec->NumberParameters >= 2 ? (unsigned long)rec->ExceptionInformation[1] : 0;
   log_line("Fault: exception 0x%08lX at %s+0x%lX (%s 0x%08lX)", (unsigned long)code, base ? base + 1 : name,
            (unsigned long)(mod ? at - (uintptr_t)mod : 0),
            rec->NumberParameters >= 1 && rec->ExceptionInformation[0] ? "writing" : "reading", target);
   if (mod && mod == GetModuleHandleA(nullptr)) net_objects_on_fault(info, (unsigned long)(at - (uintptr_t)mod));
   return EXCEPTION_CONTINUE_SEARCH;
}

void log_crashes()
{
   static bool done = false;
   if (done) return;
   done = true;
   g_prev_filter = SetUnhandledExceptionFilter(crash_filter);
   AddVectoredExceptionHandler(1, first_look);
   log_exits();
}

static bool file_exists(const char* path)
{
   DWORD attrs = GetFileAttributesA(path);
   return attrs != INVALID_FILE_ATTRIBUTES && !(attrs & FILE_ATTRIBUTE_DIRECTORY);
}

// Logs which other DLL-based mods are installed, for compatibility reports.
static void log_other_mods(const char* game_dir)
{
   struct Known { const char* file; const char* what; };
   static const Known known[] = {
      {"BF2GameExt.dll", "BF2GameExt"},
      {"dinput8.dll", "dinput8.dll proxy (BF2GameExt or other)"},
      {"d3d9.dll", "d3d9.dll proxy (Shader Patch, ReShade or DXVK)"},
      {"winmm.dll", "winmm.dll (leftover; Windows never loads it from GameData)"},
   };
   for (const Known& k : known) {
      char path[MAX_PATH];
      sprintf_s(path, "%s%s", game_dir, k.file);
      if (file_exists(path)) log_line("Found %s: %s", k.file, k.what);
   }

   char pattern[MAX_PATH];
   sprintf_s(pattern, "%sdsound_*.dll", game_dir);
   WIN32_FIND_DATAA fd;
   HANDLE find = FindFirstFileA(pattern, &fd);
   if (find != INVALID_HANDLE_VALUE) {
      log_line("Found %s: chained in place of the system dsound.dll", fd.cFileName);
      FindClose(find);
   }

   // BF2GameExt may load before or after us, depending on the import order.
   // The first-frame hook checks again once the game is running.
   log_line("BF2GameExt loaded at this moment: %s", GetModuleHandleA("BF2GameExt.dll") ? "yes" : "no");
}

static DWORD WINAPI show_unknown_exe_message(LPVOID)
{
   MessageBoxA(nullptr,
               "Online Galactic Conquest is turned off: this BattlefrontII.exe is not a "
               "version the mod supports.\n\nThe rest of the game runs normally. See "
               "GameData\\gct\\gct.log for details.",
               "Online Galactic Conquest", MB_OK | MB_ICONWARNING);
   return 0;
}

extern "C" __declspec(dllexport) BOOL __cdecl GCT_Init(uintptr_t exe_base, const char* gct_dir)
{
   char log_path[MAX_PATH];
   sprintf_s(log_path, "%sgct.log", gct_dir);
   log_open(log_path);
   log_line("Online Galactic Conquest %s (protocol %d), built %s %s", GCT_VERSION,
            GCT_PROTOCOL_VERSION, __DATE__, __TIME__);

   char exe_path[MAX_PATH];
   GetModuleFileNameA(nullptr, exe_path, MAX_PATH);
   log_line("Game executable: %s", exe_path);
   log_line("Executable loaded at 0x%08X", (unsigned)exe_base);

   // GameData folder = the folder above gct\.
   char game_dir[MAX_PATH];
   strcpy_s(game_dir, exe_path);
   char* slash = strrchr(game_dir, '\\');
   if (slash) slash[1] = '\0';
   log_other_mods(game_dir);

   ExeIdentity id = identify_exe(exe_path);
   if (!id.read_ok) {
      log_line("Could not read the executable from disk. Mod disabled.");
   } else {
      log_line("Executable SHA-256: %s", id.file_sha256.c_str());
      log_line("Code section (.text) SHA-256: %s", id.text_sha256.c_str());
      log_line("Identified as: %s", id.build_name);
   }

   g_enabled = id.recognized;

   // For testing the unknown-exe path without swapping executables:
   // gct\gct.ini, [Debug] ForceUnknownExe=1
   char ini_path[MAX_PATH];
   sprintf_s(ini_path, "%sgct.ini", gct_dir);
   if (GetPrivateProfileIntA("Debug", "ForceUnknownExe", 0, ini_path)) {
      log_line("Debug: ForceUnknownExe=1 in gct.ini, treating the executable as unknown.");
      g_enabled = false;
   }
   if (g_enabled) {
      log_line("Executable recognized. Mod enabled.");
      NetSettings net;
      char backend[32];
      GetPrivateProfileStringA("Net", "Backend", "steam", backend, sizeof(backend), ini_path);
      net.backend = backend;
      net.local_port = (uint16_t)GetPrivateProfileIntA("Net", "LocalPort", 47100, ini_path);
      net.max_players = (int)GetPrivateProfileIntA("Net", "MaxPlayers", 4, ini_path);
      if (net.max_players < 2) net.max_players = 2;
      if (net.max_players > 64) net.max_players = 64;
      net_configure(net);
      lua_bridge_init(gct_dir, ini_path);
      gc_sync_init(ini_path);
      voice_init(ini_path);
      hooks_install(exe_base, ini_path);
      battle_init();
      battle_start_teams_config(ini_path);
      net_trace_install();
   } else {
      log_line("Executable not recognized. Mod disabled; the game runs normally.");
      // A message box cannot be shown under the loader lock, so use a thread.
      HANDLE t = CreateThread(nullptr, 0, show_unknown_exe_message, nullptr, 0, nullptr);
      if (t) CloseHandle(t);
   }
   exe_release_file();
   return TRUE;
}

extern "C" __declspec(dllexport) void __cdecl GCT_Shutdown()
{
   log_line("Shutting down.");
   log_close();
}

BOOL APIENTRY DllMain(HMODULE module, DWORD reason, LPVOID)
{
   if (reason == DLL_PROCESS_ATTACH) DisableThreadLibraryCalls(module);
   return TRUE;
}
