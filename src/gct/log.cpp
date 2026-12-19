#include "log.hpp"

#include <windows.h>
#include <cstdarg>
#include <cstdio>
#include <cstring>

static FILE* g_log = nullptr;
static CRITICAL_SECTION g_lock;
static bool g_lock_ready = false;

void log_open(const char* path)
{
   if (!g_lock_ready) {
      InitializeCriticalSection(&g_lock);
      g_lock_ready = true;
   }
   // The last run's log is kept as gct_previous.log, so a problem is not lost
   // when the game is started again before the log was saved.
   char previous[MAX_PATH];
   const size_t n = strlen(path);
   if (n > 4 && n + 9 < sizeof(previous)) {
      memcpy(previous, path, n - 4); // without ".log"
      strcpy_s(previous + (n - 4), sizeof(previous) - (n - 4), "_previous.log");
      MoveFileExA(path, previous, MOVEFILE_REPLACE_EXISTING);
   }
   if (fopen_s(&g_log, path, "w") != 0) g_log = nullptr;
}

void log_close()
{
   if (!g_lock_ready) return;
   EnterCriticalSection(&g_lock);
   if (g_log) {
      fclose(g_log);
      g_log = nullptr;
   }
   LeaveCriticalSection(&g_lock);
}

void log_line(const char* fmt, ...)
{
   if (!g_lock_ready || !g_log) return;

   SYSTEMTIME t;
   GetLocalTime(&t);

   EnterCriticalSection(&g_lock);
   fprintf(g_log, "[%02u:%02u:%02u.%03u] ", t.wHour, t.wMinute, t.wSecond, t.wMilliseconds);
   va_list args;
   va_start(args, fmt);
   vfprintf(g_log, fmt, args);  // fmt is always a literal in our code, never peer text.
   va_end(args);
   fputc('\n', g_log);
   fflush(g_log);
   LeaveCriticalSection(&g_lock);
}
