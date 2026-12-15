#pragma once

// Plain-text log at GameData\gct\gct.log, rewritten every launch.
// Safe to call from DllMain: it only uses the C runtime, never game code.

void log_open(const char* path);
void log_close();
void log_line(const char* fmt, ...);

// Writes a line to the log if the game crashes (which module and where), then
// lets the game's own crash handling run. Call on the game's first frame, so
// it is installed after the game's own handler.
void log_crashes();
