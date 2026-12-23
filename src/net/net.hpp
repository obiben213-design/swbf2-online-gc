#pragma once

// The mod's networking session: one transport, the players connected to it,
// the handshake, message checks, rate limits, and events for Lua.
//
// Main thread only. net_update() runs once per frame from the
// GameState::Update hook; there is no networking thread.

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "transport.hpp"

struct NetSettings {
   std::string backend = "steam"; // "steam" for players, "local" for development
   uint16_t local_port = 47100;
   int max_players = 4;           // the host included
   int lobby_type = 1;            // Steam: 2 public, 1 friends only
};

struct NetEvent {
   enum class Kind { Joined, Left, Text };
   Kind kind = Kind::Text;
   PeerId peer = 0;
   std::string text; // Joined: the peer's mod version; Left: the reason; Text: the text
};

void net_configure(const NetSettings& settings);

bool net_host();
bool net_join(const std::string& address);
void net_leave();
bool net_active();
bool net_is_host();

// Main thread, once per frame.
void net_update();
// How long the last net_update's Steam (or local) poll took, in ms.
double net_last_poll_ms();

bool net_send_text(PeerId peer, const std::string& text);

// Next event for Lua, oldest first. False when there are none.
bool net_pop_event(NetEvent& out);

// ---- Galaxy snapshots (Phase 5) ------------------------------------------------
// The host's whole Galactic Conquest state, as bytes (see gc/value.hpp).

// Host: remember this snapshot for each player who joins later and, with
// send_now, send it to every connected player right away.
void net_set_host_snapshot(const std::vector<uint8_t>& bytes, uint64_t checksum, bool send_now = true);

// Player: called once a whole snapshot from the host has arrived and its
// checksum matches. The bytes still have to be decoded and checked.
using SnapshotHandler = void (*)(PeerId host, const std::vector<uint8_t>& bytes, uint64_t checksum);
void net_set_snapshot_handler(SnapshotHandler handler);

// ---- Control messages (Phase 5c) ------------------------------------------------
// Small encoded gc::Values: turn state from the host, action requests from
// players. Players only accept them from the host; the host only from joined
// players. Contents are checked by the receiver (gc_sync and Lua).

bool net_send_control(PeerId peer, const std::vector<uint8_t>& value);
int net_broadcast_control(const std::vector<uint8_t>& value); // host: to every joined player
using ControlHandler = void (*)(PeerId from, const std::vector<uint8_t>& value);
void net_set_control_handler(ControlHandler handler);

// This player's ID, and a display name (made safe to show: printable ASCII,
// at most 20 characters).
PeerId net_self_id();
std::string net_display_name(PeerId peer);
// ---- Voice ---------------------------------------------------------------------
// This machine's compressed voice (at most wire::kMaxVoice bytes), to the
// host, or from the host to every player. Unreliable.
void net_send_voice(const uint8_t* data, size_t size);
// Called with each piece of someone else's voice and who is talking.
using VoiceHandler = void (*)(PeerId speaker, const uint8_t* data, size_t size);
void net_set_voice_handler(VoiceHandler handler);
// Host: whether players' voice is played and passed on (off when the host
// has turned voice chat off for everyone).
void net_set_voice_relay(bool on);

// The last round trip to a joined peer in milliseconds, or -1 (not measured).
int net_ping_ms(PeerId peer);
// The next game hosted: Steam lobby type (2 public, 1 friends only) and the
// player limit (host included, 2..64).
void net_set_host_options(int lobby_type, int max_players);
// Friends playing this game who are in a lobby (Steam only): display name
// and lobby ID.
std::vector<std::pair<std::string, uint64_t>> net_friend_lobbies();
// Host: sets a value in its lobby for searches (Steam only).
bool net_set_lobby_data(const char* key, const char* value);
// The lobby hosted or joined (0 if none).
uint64_t net_lobby_id();
// Starts a lobby search for games of this mod; see SteamTransport.
bool net_find_lobbies(const std::vector<std::pair<std::string, std::string>>& filters);
int net_lobby_results(std::vector<LobbyInfo>& out, const std::vector<std::string>& keys);
// Host: disconnects a player.
bool net_kick_player(PeerId peer, const char* why);
// The player's name the way the game stores it in a battle (the Steam persona,
// each character above 0x80 as '?', at most 31 bytes). "" if unknown.
std::string net_game_name(PeerId peer);
