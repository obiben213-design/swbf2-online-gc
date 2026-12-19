#pragma once

// Proximity voice chat (voice.cpp).
struct lua_State;
void voice_init(const char* ini_path);   // once, at start-up
void voice_register(lua_State* L);      // each new Lua environment (the Voice chat screen)
void voice_frame(bool in_battle);        // main thread, every frame
