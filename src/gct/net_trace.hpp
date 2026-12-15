#pragma once

// Watches where the game's own network traffic goes (battles use the game's
// multiplayer, not the mod's Steam connection). Logging only.

struct lua_State;

void net_trace_install();
void net_trace_dump();
void net_trace_register(lua_State* L);
