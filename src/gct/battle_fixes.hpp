#pragma once

// Fixes for the game's multiplayer from Alpha5k's FC-Plugins (battle_fixes.cpp).
// Call once from hooks_install, after the exe is recognized.
void battle_fixes_install(const char* ini_path);

// Each frame: puts in the fixes for this machine's role (hosting or playing).
void battle_fixes_frame();
