#pragma once

// Fixes for the game's multiplayer from Alpha5k's FC-Plugins (battle_fixes.cpp).
// Call once from hooks_install, after the exe is recognized.
void battle_fixes_install(const char* ini_path);
