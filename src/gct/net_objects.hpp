#pragma once

// Logs the game's list of networked map objects (the numbered list the server
// and players use to name turrets, command posts and the like in updates).
// Logging only: used to compare one map's list between two machines.

struct _EXCEPTION_POINTERS;

// Call every frame: logs the list once each time a map builds a new one.
void net_objects_frame();

// Call from the first-look fault handler: if the game faulted reading this
// list, logs the number it was asked for and the list.
void net_objects_on_fault(_EXCEPTION_POINTERS* info, unsigned long exe_offset);
