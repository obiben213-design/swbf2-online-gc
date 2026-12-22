// Proximity voice chat.
//
// Recording and compression are Steam's own (the microphone set in Steam's
// voice settings). The compressed voice goes over the mod's Steam connection:
// a player's to the host, the host's and the passed-on ones to every player
// (net.cpp). Each machine plays everyone through one waveOut stream, mixing
// them itself.
//
// In a battle each speaker's volume follows the distance between their
// soldier and this machine's, the way Vivox's positional voice does it:
// full volume up to FullVolume metres (its "conversational distance"), then
// fading in inverse proportion to the distance (its default model, quick at
// first and slower further out), gone at Range. Fade=1 picks the older
// "clear" fade instead (loud most of the way, dropping near Range). Voices
// are also placed left or right, by where the speaker's soldier is from the
// way this machine's soldier faces. A player with no soldier right now
// (dead, picking a class) is placed where their soldier last was; before
// anyone has spawned, everyone is heard at full volume, in the middle. On
// the galaxy and in the waiting room everyone is heard at full volume.
//
// Each piece of voice starts with one byte: the speaker's own mic boost
// (MicBoost / 5), which the listeners apply. Steam's recording has no
// gain setting the mod can change, so a quiet speaker turns themselves up
// this way.
//
// gct.ini, [Voice]:
//   Enabled=1      0 turns voice chat off on this machine
//   Key=88         the key held to talk, as a Windows key code. 88 is X,
//                  which the game does not use (B is 66, G 71, N 78). The
//                  game's own keys include C, V, Q, E, F, Z and mouse
//                  button 4 (target lock).
//   OpenMic=0      1: always on (Steam only sends when you speak)
//   FullVolume=10  metres at full volume
//   Range=100      metres where a voice is gone
//   Fade=0         0: realistic (Vivox's inverse by distance), 1: clear
//   Rolloff=100    how strongly the realistic fade drops, in percent
//   AllVoices=100  everyone's volume in percent (0 to 200; 100 is the
//                  middle of the slider and the normal level). Replaces
//                  Volume (0.9.61 and older), where 300 was this level:
//                  an old Volume is read as a third of it.
//   MicBoost=100   your own voice's level for everyone else (50 to 400)
//   SwapLeftRight=0  1 if voices come from the wrong side
//   TeamOnly=0     1: in battles, only your own team hears you near them
//                  (the other side hears nothing)
//
// Voice chat can also be turned off, the talk key and push-to-talk or open
// mic chosen, and each player's volume set (0 mutes them), on the Voice chat
// screen in the online menus (online.lua). Those are saved in gct.ini too:
// Enabled, Key, OpenMic, and [VoiceVolumes] <Steam ID>=percent.
//
// Threads: the game's main thread only does cheap things here: it hands
// incoming voice to the voice thread, sends what the voice thread recorded,
// and sets each speaker's volume from where the soldiers are. Everything
// that talks to Steam's voice (recording, compressing, decompressing), the
// talk key, and the mixing run on the voice thread, so they never hold up a
// frame (0.9.41: Steam's voice calls took up to 40 ms on the main thread).

#include "voice.hpp"

#include <windows.h>
#include <mmsystem.h>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <map>
#include <mutex>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

#include "battle.hpp"
#include "log.hpp"
#include "lua_api.hpp"
#include "../net/net.hpp"
#include "../net/steam_transport.hpp"
#include "../net/wire.hpp"

namespace {

constexpr uint32_t kRate = 24000;               // samples per second, 16-bit (decoded mono, played stereo)
constexpr size_t kFrame = kRate / 50;           // 20 ms per mixed buffer
constexpr int kDryFrames = 10;                  // 200 ms of nothing before a speaker needs a new prebuffer
constexpr int kBuffers = 4;                     // 80 ms queued in waveOut
constexpr size_t kRing = kRate * 2;             // 2 s of buffered voice per speaker
constexpr size_t kPrebuffer = kRate * 6 / 100;  // 60 ms before a speaker starts playing
constexpr DWORD kSendEveryMs = 40;
constexpr DWORD kForgetAfterMs = 15000;         // a speaker silent this long is dropped
constexpr DWORD kFlushAfterStopMs = 400;        // Steam hands over the last voice after recording stops

struct Speaker {
   int16_t ring[kRing];
   size_t read = 0, count = 0;
   bool playing = false;
   int dry = 0;           // mixed buffers in a row with nothing to play (mixer)
   float gain = 1.0f;     // wanted (main thread)
   float applied = 1.0f;  // ramped towards gain per buffer (mixer)
   float pan = 0.0f;      // -1 left .. 1 right, wanted (main thread)
   float pan_applied = 0.0f;
   int boost = 100;       // the speaker's own mic boost, percent (voice thread)
   DWORD heard = 0;       // last packet, GetTickCount
   // Where their soldier was last seen in this battle.
   bool spot_known = false;
   float spot[3] = {};
   int team = 0;
};

struct Settings {
   bool enabled = true;
   int key = 88;
   bool open_mic = false;
   float full_volume = 10.0f;
   float range = 100.0f;
   int fade = 0;          // 0 realistic, 1 clear
   float rolloff = 1.0f;
   float volume = 1.0f;   // AllVoices / 100
   int mic_boost = 100;   // percent
   bool swap_lr = false;
   bool team_only = false;
};

Settings g_settings;
char g_ini[MAX_PATH] = {};
std::map<PeerId, int> g_player_volume; // percent; read from gct.ini the first time (main thread)
std::map<PeerId, bool> g_volume_unsaved;
std::mutex g_lock;
std::map<PeerId, Speaker*> g_speakers; // under g_lock

HWAVEOUT g_out = nullptr;
HANDLE g_out_event = nullptr;
HANDLE g_worker = nullptr;
WAVEHDR g_headers[kBuffers];
int16_t g_buffers[kBuffers][kFrame * 2]; // stereo: left, right

// Between the main thread and the voice thread (under g_queue_lock).
std::mutex g_queue_lock;
struct Incoming {
   PeerId speaker;
   int boost;          // the speaker's mic boost, percent
   std::string bytes;  // Steam's compressed voice
};
std::vector<Incoming> g_incoming;            // main -> voice thread: to decode and play
std::vector<std::string> g_outgoing;         // voice thread -> main: to send
volatile bool g_online = false;              // set by the main thread each frame
// The host turned voice chat off for everyone in its game: nobody sends or
// plays voice, and the host passes none on. Set on the host from its Voice
// chat screen, on a player from the host's message (a player is connected to
// the host alone). Cleared when this machine is in no online game.
volatile bool g_host_off = false;
volatile bool g_steam_ready = false;

bool g_recording = false;
// The Voice chat screen's "Talk key": the next key pressed becomes it.
bool g_listening = false;
DWORD g_listen_since = 0;
bool g_down_at_start[256] = {};
DWORD g_stopped_at = 0;
DWORD g_last_send = 0;
bool g_said_ready = false;

// This machine's soldier, as last seen.
bool g_self_known = false;
float g_self[3] = {};
float g_self_axes[6] = {}; // this machine's soldier: right, up (all 0 if not read)
int g_self_team = 0;
bool g_was_battle = false;

// ---- Mixer thread ----

// Steam's voices come out quiet next to the game's sounds; every voice is
// raised by this much, and a soft limit keeps loud ones from crackling.
// Tuned in play: Volume=300 with a player at 180% on 0.9.56 (2.5 x 3 x 1.8)
// was the 0.9.57 normal level; testers then settled on three times that
// (Volume=300 on 0.9.61), which is now AllVoices=100 with every player at
// 100%.
constexpr float kVoiceBoost = 40.5f;

// Left and right levels for a pan (-1 left .. 1 right), equal loudness
// across (constant power). Never fully to one side: a voice beside you is
// still faintly in the other ear, as in a room.
void pan_levels(float pan, float& left, float& right)
{
   const float p = pan * 0.8f;
   const float a = (p + 1.0f) * 0.25f * 3.14159265f; // 0 .. pi/2
   left = std::cos(a) * 1.41421356f;
   right = std::sin(a) * 1.41421356f;
}

void mix_into(int16_t* out)
{
   float acc_l[kFrame] = {}, acc_r[kFrame] = {};
   {
      std::lock_guard<std::mutex> hold(g_lock);
      for (auto& entry : g_speakers) {
         Speaker& s = *entry.second;
         if (!s.playing && s.count >= kPrebuffer) {
            s.playing = true;
            s.dry = 0;
         }
         if (!s.playing) continue;
         const size_t n = s.count < kFrame ? s.count : kFrame;
         if (n == 0) {
            // A short gap (Steam sends nothing between words): keep going
            // and play the next piece the moment it comes, instead of
            // waiting for a whole new prebuffer each time.
            if (++s.dry > kDryFrames) s.playing = false;
            continue;
         }
         s.dry = 0;
         const float to = s.gain * g_settings.volume * kVoiceBoost * (float)s.boost / 100.0f;
         const float from = s.applied;
         float from_l, from_r, to_l, to_r;
         pan_levels(s.pan_applied, from_l, from_r);
         pan_levels(s.pan, to_l, to_r);
         for (size_t i = 0; i < n; i++) {
            const float t = (float)i / (float)kFrame;
            const float g = from + (to - from) * t;
            const float v = (float)s.ring[s.read] * g;
            acc_l[i] += v * (from_l + (to_l - from_l) * t);
            acc_r[i] += v * (from_r + (to_r - from_r) * t);
            s.read = (s.read + 1) % kRing;
         }
         s.count -= n;
         s.applied = to;
         s.pan_applied = s.pan;
      }
   }
   for (size_t i = 0; i < kFrame; i++) {
      // Soft limit: unchanged when quiet, rounded off towards full scale.
      out[2 * i] = (int16_t)(std::tanh(acc_l[i] / 32767.0f) * 32767.0f);
      out[2 * i + 1] = (int16_t)(std::tanh(acc_r[i] / 32767.0f) * 32767.0f);
   }
}

bool open_output()
{
   if (g_out) return true;
   WAVEFORMATEX f = {};
   f.wFormatTag = WAVE_FORMAT_PCM;
   f.nChannels = 2;
   f.nSamplesPerSec = kRate;
   f.wBitsPerSample = 16;
   f.nBlockAlign = 4;
   f.nAvgBytesPerSec = kRate * 4;
   if (!g_out_event) return false; // made at start-up (voice_init)
   if (waveOutOpen(&g_out, WAVE_MAPPER, &f, (DWORD_PTR)g_out_event, 0, CALLBACK_EVENT) != MMSYSERR_NOERROR) {
      g_out = nullptr;
      log_line("Voice: could not open the sound output; voices are not played on this machine");
      return false;
   }
   for (int b = 0; b < kBuffers; b++) {
      WAVEHDR& h = g_headers[b];
      memset(&h, 0, sizeof(h));
      memset(g_buffers[b], 0, sizeof(g_buffers[b]));
      h.lpData = (LPSTR)g_buffers[b];
      h.dwBufferLength = sizeof(g_buffers[b]);
      waveOutPrepareHeader(g_out, &h, sizeof(h));
      waveOutWrite(g_out, &h, sizeof(h)); // silence to start the stream
   }
   return true;
}

// ---- Incoming voice (main thread) ----

int player_volume(PeerId peer)
{
   auto it = g_player_volume.find(peer);
   if (it != g_player_volume.end()) return it->second;
   int v = (int)GetPrivateProfileIntA("VoiceVolumes", std::to_string(peer).c_str(), 100, g_ini);
   if (v < 0) v = 0;
   if (v > 200) v = 200;
   g_player_volume[peer] = v;
   return v;
}

std::map<PeerId, DWORD> g_heard; // last voice from each player, for "talking" (main thread)

// Main thread: a piece of someone's voice goes to the voice thread.
void on_voice(PeerId speaker, const uint8_t* data, size_t size)
{
   if (size < 2) return; // the boost byte and some voice
   g_heard[speaker] = GetTickCount();
   if (!g_settings.enabled || g_host_off || player_volume(speaker) == 0) return;
   int boost = (int)data[0] * 5;
   if (boost < 50) boost = 50;
   if (boost > 400) boost = 400;
   std::lock_guard<std::mutex> hold(g_queue_lock);
   if (g_incoming.size() < 128) g_incoming.push_back({speaker, boost, std::string((const char*)data + 1, size - 1)});
}

// Voice thread: decodes one piece into that speaker's buffer.
void play_voice(PeerId speaker, int boost, const std::string& bytes)
{
   if (!open_output()) return;
   static int16_t pcm[kRate]; // up to 1 s per piece
   const size_t n = steam_voice_decode((const uint8_t*)bytes.data(), bytes.size(), pcm, kRate, kRate);
   if (n == 0) return;
   std::lock_guard<std::mutex> hold(g_lock);
   Speaker*& s = g_speakers[speaker];
   if (!s) {
      s = new Speaker();
      if (g_speakers.size() > 32) { // never more than a game's worth
         delete s;
         g_speakers.erase(speaker);
         return;
      }
   }
   s->heard = GetTickCount();
   s->boost = boost;
   for (size_t i = 0; i < n; i++) {
      if (s->count == kRing) { // too far behind: drop the oldest
         s->read = (s->read + 1) % kRing;
         s->count--;
      }
      s->ring[(s->read + s->count) % kRing] = pcm[i];
      s->count++;
   }
}

// ---- Volume by distance (main thread) ----

float distance_gain(const float a[3], const float b[3])
{
   const float dx = a[0] - b[0], dy = a[1] - b[1], dz = a[2] - b[2];
   const float d = std::sqrt(dx * dx + dy * dy + dz * dz);
   const float full = g_settings.full_volume, range = g_settings.range;
   if (d <= full) return 1.0f;
   if (d >= range) return 0.0f;
   if (g_settings.fade == 1) { // clear: loud most of the way, dropping near the edge
      const float t = (range - d) / (range - full);
      return t * (2.0f - t);
   }
   // Realistic (Vivox's inverse by distance): quick at first, slower further
   // out, so far voices linger as quiet chatter. The last fifth of the range
   // fades that rest to nothing instead of cutting it off.
   const float g = full / (full + g_settings.rolloff * (d - full));
   const float edge = (range - d) / (range * 0.2f);
   return edge < 1.0f ? g * edge : g;
}

// Where a speaker is, left or right of this machine's soldier: -1 left, 1
// right, 0 ahead or behind (or not known).
float speaker_pan(const float spot[3], const float self[3], const float axes[6])
{
   const float* right = axes;
   const float* up = axes + 3;
   if (right[0] == 0.0f && right[1] == 0.0f && right[2] == 0.0f) return 0.0f;
   float d[3] = {spot[0] - self[0], spot[1] - self[1], spot[2] - self[2]};
   const float along_up = d[0] * up[0] + d[1] * up[1] + d[2] * up[2];
   for (int i = 0; i < 3; i++) d[i] -= along_up * up[i]; // level: height does not pan
   const float len = std::sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
   if (len < 1.0f) return 0.0f; // right on top of us
   float pan = (d[0] * right[0] + d[1] * right[1] + d[2] * right[2]) / len;
   if (pan > 1.0f) pan = 1.0f;
   if (pan < -1.0f) pan = -1.0f;
   return g_settings.swap_lr ? -pan : pan;
}

// Names as the game shows them, kept for 10 s. Asking Steam for a name
// each time took up to 8 ms, 20 times a second: frames came unevenly and
// the mouse felt off (0.9.38).
struct CachedName {
   std::string name;
   DWORD at = 0;
};
std::map<PeerId, CachedName> g_names;

const char* game_name(PeerId peer)
{
   CachedName& c = g_names[peer];
   const DWORD now = GetTickCount();
   if (c.at == 0 || now - c.at > 10000) {
      c.name = net_game_name(peer);
      c.at = now ? now : 1;
   }
   return c.name.c_str();
}

void update_gains(bool battle)
{
   if (battle != g_was_battle) { // a new battle, or back to the galaxy: forget old positions
      g_was_battle = battle;
      g_self_known = false;
      std::lock_guard<std::mutex> hold(g_lock);
      for (auto& entry : g_speakers) entry.second->spot_known = false;
   }
   if (battle) {
      float pos[3];
      int team = 0;
      if (battle_player_spot(game_name(net_self_id()), pos, &team, g_self_axes)) {
         memcpy(g_self, pos, sizeof(pos));
         g_self_team = team;
         g_self_known = true;
         static bool noted = false;
         if (!noted) {
            noted = true;
            const bool facing = g_self_axes[0] != 0.0f || g_self_axes[1] != 0.0f || g_self_axes[2] != 0.0f;
            log_line(facing ? "Voice: soldiers' facing found; voices are placed left and right in battles"
                            : "Voice: which way soldiers face could not be read; voices stay in the middle");
         }
      }
   }
   std::lock_guard<std::mutex> hold(g_lock);
   const DWORD now = GetTickCount();
   for (auto it = g_speakers.begin(); it != g_speakers.end();) {
      Speaker& s = *it->second;
      if (now - s.heard > kForgetAfterMs) {
         delete it->second;
         it = g_speakers.erase(it);
         continue;
      }
      float gain = 1.0f;
      float pan = 0.0f;
      if (battle) {
         float pos[3];
         int team = 0;
         if (battle_player_spot(game_name(it->first), pos, &team)) {
            memcpy(s.spot, pos, sizeof(pos));
            s.team = team;
            s.spot_known = true;
         }
         if (s.spot_known && g_self_known) {
            gain = distance_gain(s.spot, g_self);
            pan = speaker_pan(s.spot, g_self, g_self_axes);
            if (g_settings.team_only && s.team != g_self_team) gain = 0.0f;
         }
      }
      s.gain = gain * (float)player_volume(it->first) / 100.0f;
      s.pan = pan;
      ++it;
   }
}

// ---- Outgoing voice (main thread) ----

bool game_window_active()
{
   DWORD pid = 0;
   HWND w = GetForegroundWindow();
   if (!w) return false;
   GetWindowThreadProcessId(w, &pid);
   return pid == GetCurrentProcessId();
}

// Voice thread: records while the talk key is held and queues what Steam
// compressed, for the main thread to send.
void update_recording()
{
   const bool online = g_online;
   const bool want = online && g_settings.enabled && !g_host_off && !g_listening &&
                     (g_settings.open_mic || (game_window_active() && (GetAsyncKeyState(g_settings.key) & 0x8000)));
   if (want && !g_recording) {
      steam_voice_record(true);
      g_recording = true;
   } else if (!want && g_recording) {
      steam_voice_record(false);
      g_recording = false;
      g_stopped_at = GetTickCount();
   }
   const DWORD now = GetTickCount();
   if (!g_recording && now - g_stopped_at > kFlushAfterStopMs) return;
   if (now - g_last_send < kSendEveryMs) return;
   g_last_send = now;
   static uint8_t buf[8192];
   const size_t n = steam_voice_take(buf, sizeof(buf));
   if (!online || n == 0) return;
   std::lock_guard<std::mutex> hold(g_queue_lock);
   const char boost = (char)(g_settings.mic_boost / 5); // first byte of each piece
   const size_t room = wire::kMaxVoice - 1;
   for (size_t off = 0; off < n && g_outgoing.size() < 64; off += room) {
      const size_t part = (n - off) < room ? (n - off) : room;
      std::string piece(1, boost);
      piece.append((const char*)buf + off, part);
      g_outgoing.push_back(piece);
   }
}

void listen_for_key();

// The voice thread: the talk key, recording, decoding and mixing.
DWORD WINAPI voice_worker(void*)
{
   std::vector<Incoming> todo;
   for (;;) {
      if (g_out_event) {
         WaitForSingleObject(g_out_event, 10); // woken when a sound buffer is done
      } else {
         Sleep(10);
      }
      listen_for_key();
      if (!g_steam_ready) continue;
      update_recording();
      {
         std::lock_guard<std::mutex> hold(g_queue_lock);
         todo.swap(g_incoming);
      }
      for (const Incoming& in : todo) play_voice(in.speaker, in.boost, in.bytes);
      todo.clear();
      if (g_out) {
         for (int b = 0; b < kBuffers; b++) {
            WAVEHDR& h = g_headers[b];
            if (!(h.dwFlags & WHDR_DONE)) continue;
            mix_into(g_buffers[b]);
            h.dwFlags &= ~WHDR_DONE;
            waveOutWrite(g_out, &h, sizeof(h));
         }
      }
   }
   return 0;
}

const char* key_name(int key)
{
   switch (key) {
   case 4: return "the middle mouse button";
   case 5: return "mouse button 4";
   case 6: return "mouse button 5";
   case 20: return "Caps Lock";
   default: break;
   }
   static char name[64];
   UINT scan = MapVirtualKeyA((UINT)key, 0); // MAPVK_VK_TO_VSC
   if (!scan) return nullptr;
   LONG lparam = (LONG)(scan << 16);
   // Keys on the extended part of the keyboard (arrows, Insert, Home...).
   if ((key >= 33 && key <= 46) || key == 91 || key == 92 || key == 111 || key == 144 || key == 163 || key == 165)
      lparam |= 1 << 24;
   if (GetKeyNameTextA(lparam, name, sizeof(name)) <= 0) return nullptr;
   return name;
}

// Keys and buttons the game uses by default (its manual's control list).
bool game_uses_key(int key)
{
   static const int keys[] = {1,  2,  4,  5,  9,  13, 16,  17,  18,  20,  32,  33,  34,  35,  46,  49,
                              50, 65, 67, 68, 69, 70, 75,  77,  79,  81,  82,  83,  84,  86,  87,  89,
                              90, 96, 97, 100, 160, 161, 163, 164, 165};
   for (int k : keys)
      if (k == key) return true;
   return key >= 112 && key <= 123; // F1 to F12
}

// While listening: the first key that goes down (and was not already down)
// becomes the talk key. Esc cancels. The left and right mouse buttons are
// left out (they click the screen).
void listen_for_key()
{
   if (!g_listening || !game_window_active()) return;
   if ((GetAsyncKeyState(27) & 0x8000) || GetTickCount() - g_listen_since > 10000) { // Esc, or 10 s
      g_listening = false;
      return;
   }
   for (int vk = 3; vk < 255; vk++) {
      if (vk == 16 || vk == 17 || vk == 18 || vk == 27) continue; // Shift/Ctrl/Alt come as left or right keys
      const bool down = (GetAsyncKeyState(vk) & 0x8000) != 0;
      if (!down) {
         g_down_at_start[vk] = false;
         continue;
      }
      if (g_down_at_start[vk]) continue;
      g_settings.key = vk;
      g_listening = false;
      WritePrivateProfileStringA("Voice", "Key", std::to_string(vk).c_str(), g_ini);
      const char* n = key_name(vk);
      log_line("Voice: talk key set to %s (key code %d)%s", n ? n : "?", vk,
               game_uses_key(vk) ? "; the game uses this key too" : "");
      return;
   }
}

bool parse_peer_id(const char* s, PeerId& out)
{
   if (!s || !*s) return false;
   char* end = nullptr;
   const unsigned long long v = strtoull(s, &end, 10);
   if (!end || *end || !v) return false;
   out = (PeerId)v;
   return true;
}

// ---- Lua: the Voice chat screen ----

// GCT_VoiceEnabled(): true if voice chat is on here.
int __cdecl GCT_VoiceEnabled(lua_State* L)
{
   lua::pushboolean(L, g_settings.enabled ? 1 : 0);
   return 1;
}

// GCT_VoiceSetEnabled(on): turns voice chat on or off here, and saves it.
int __cdecl GCT_VoiceSetEnabled(lua_State* L)
{
   const bool on = lua::toboolean(L, 1) != 0;
   if (on != g_settings.enabled) {
      g_settings.enabled = on;
      WritePrivateProfileStringA("Voice", "Enabled", on ? "1" : "0", g_ini);
      log_line("Voice: turned %s on the Voice chat screen", on ? "on" : "off");
      if (!on) {
         std::lock_guard<std::mutex> hold(g_lock);
         for (auto& entry : g_speakers) entry.second->count = 0; // stop what is playing
      }
   }
   return 0;
}

// GCT_VoiceVolume(id): that player's volume in percent (100 normal, 0 muted).
int __cdecl GCT_VoiceVolume(lua_State* L)
{
   PeerId peer = 0;
   lua::pushnumber(L, parse_peer_id(lua::tostring(L, 1), peer) ? (float)player_volume(peer) : 100.0f);
   return 1;
}

// GCT_VoiceSetVolume(id, percent): 0 to 200, saved for that Steam account.
int __cdecl GCT_VoiceSetVolume(lua_State* L)
{
   PeerId peer = 0;
   if (!parse_peer_id(lua::tostring(L, 1), peer) || peer == net_self_id()) return 0;
   int v = (int)lua::tonumber(L, 2);
   if (v < 0) v = 0;
   if (v > 200) v = 200;
   g_player_volume[peer] = v;
   g_volume_unsaved[peer] = true; // saved within a second (a slider being dragged sets this every frame)
   return 0;
}

// GCT_VoiceTalking(id): true while that player's voice is coming in.
int __cdecl GCT_VoiceTalking(lua_State* L)
{
   PeerId peer = 0;
   bool talking = false;
   if (parse_peer_id(lua::tostring(L, 1), peer)) {
      if (peer == net_self_id()) {
         talking = g_recording;
      } else {
         auto it = g_heard.find(peer);
         talking = it != g_heard.end() && GetTickCount() - it->second < 400;
      }
   }
   lua::pushboolean(L, talking ? 1 : 0);
   return 1;
}

// GCT_VoiceListenKey(on): the next key pressed becomes the talk key (or stop).
int __cdecl GCT_VoiceListenKey(lua_State* L)
{
   g_listening = lua::toboolean(L, 1) != 0;
   g_listen_since = GetTickCount();
   for (int vk = 0; vk < 256; vk++) g_down_at_start[vk] = (GetAsyncKeyState(vk) & 0x8000) != 0;
   return 0;
}

// GCT_VoiceListening(): true while waiting for the new talk key.
int __cdecl GCT_VoiceListening(lua_State* L)
{
   lua::pushboolean(L, g_listening ? 1 : 0);
   return 1;
}

// GCT_VoiceKeyClash(): true if the game also uses the talk key by default.
int __cdecl GCT_VoiceKeyClash(lua_State* L)
{
   lua::pushboolean(L, (!g_settings.open_mic && game_uses_key(g_settings.key)) ? 1 : 0);
   return 1;
}

// GCT_VoiceOpenMic(): true if the microphone is always on (no talk key).
int __cdecl GCT_VoiceOpenMic(lua_State* L)
{
   lua::pushboolean(L, g_settings.open_mic ? 1 : 0);
   return 1;
}

// GCT_VoiceSetOpenMic(on): always on, or push to talk. Saved.
int __cdecl GCT_VoiceSetOpenMic(lua_State* L)
{
   g_settings.open_mic = lua::toboolean(L, 1) != 0;
   WritePrivateProfileStringA("Voice", "OpenMic", g_settings.open_mic ? "1" : "0", g_ini);
   return 0;
}

// GCT_VoiceMaster(): everyone's volume in percent (AllVoices in gct.ini;
// 100 is normal).
int __cdecl GCT_VoiceMaster(lua_State* L)
{
   lua::pushnumber(L, (float)(int)(g_settings.volume * 100.0f + 0.5f));
   return 1;
}

// GCT_VoiceSetMaster(percent): 0 to 200. Saved.
int __cdecl GCT_VoiceSetMaster(lua_State* L)
{
   int v = (int)lua::tonumber(L, 1);
   if (v < 0) v = 0;
   if (v > 200) v = 200;
   g_settings.volume = (float)v / 100.0f;
   WritePrivateProfileStringA("Voice", "AllVoices", std::to_string(v).c_str(), g_ini);
   return 0;
}

// GCT_VoiceEveryoneOff(): true if the host has turned voice chat off for
// everyone in this game.
int __cdecl GCT_VoiceEveryoneOff(lua_State* L)
{
   lua::pushboolean(L, g_host_off ? 1 : 0);
   return 1;
}

// GCT_VoiceSetEveryoneOff(off): the host's choice. On the host, from its
// Voice chat screen (the scripts then tell the players); on a player, from
// the host's message. Only works while in an online game.
int __cdecl GCT_VoiceSetEveryoneOff(lua_State* L)
{
   const bool off = lua::toboolean(L, 1) != 0;
   if (!net_active()) return 0;
   if (off != g_host_off) {
      g_host_off = off;
      log_line(off ? "Voice: the host turned voice chat off for everyone" : "Voice: the host turned voice chat back on");
      if (off) {
         std::lock_guard<std::mutex> hold(g_lock);
         for (auto& entry : g_speakers) entry.second->count = 0; // stop what is playing
      }
   }
   return 0;
}

// GCT_VoiceMicBoost(): this machine's mic boost in percent.
int __cdecl GCT_VoiceMicBoost(lua_State* L)
{
   lua::pushnumber(L, (float)g_settings.mic_boost);
   return 1;
}

// GCT_VoiceSetMicBoost(percent): 50 to 400, how loud everyone else hears
// this machine. Saved.
int __cdecl GCT_VoiceSetMicBoost(lua_State* L)
{
   int v = (int)lua::tonumber(L, 1);
   if (v < 50) v = 50;
   if (v > 400) v = 400;
   g_settings.mic_boost = v;
   WritePrivateProfileStringA("Voice", "MicBoost", std::to_string(v).c_str(), g_ini);
   return 0;
}

// GCT_VoiceFade(): "realistic" or "clear".
int __cdecl GCT_VoiceFade(lua_State* L)
{
   lua::pushstring(L, g_settings.fade == 1 ? "clear" : "realistic");
   return 1;
}

// GCT_VoiceSetFade(name): "realistic" or "clear". Saved.
int __cdecl GCT_VoiceSetFade(lua_State* L)
{
   const char* name = lua::tostring(L, 1);
   g_settings.fade = (name && strcmp(name, "clear") == 0) ? 1 : 0;
   WritePrivateProfileStringA("Voice", "Fade", g_settings.fade ? "1" : "0", g_ini);
   return 0;
}

// GCT_VoiceKey(): the talk key's name, for the screen.
int __cdecl GCT_VoiceKey(lua_State* L)
{
   char code[24];
   const char* k = key_name(g_settings.key);
   if (g_settings.open_mic) {
      k = "open mic";
   } else if (!k) {
      sprintf_s(code, "key code %d", g_settings.key);
      k = code;
   }
   lua::pushstring(L, k);
   return 1;
}

} // namespace

void voice_register(lua_State* L)
{
   lua::set_global_function(L, "GCT_VoiceEnabled", GCT_VoiceEnabled);
   lua::set_global_function(L, "GCT_VoiceSetEnabled", GCT_VoiceSetEnabled);
   lua::set_global_function(L, "GCT_VoiceVolume", GCT_VoiceVolume);
   lua::set_global_function(L, "GCT_VoiceSetVolume", GCT_VoiceSetVolume);
   lua::set_global_function(L, "GCT_VoiceTalking", GCT_VoiceTalking);
   lua::set_global_function(L, "GCT_VoiceKey", GCT_VoiceKey);
   lua::set_global_function(L, "GCT_VoiceListenKey", GCT_VoiceListenKey);
   lua::set_global_function(L, "GCT_VoiceListening", GCT_VoiceListening);
   lua::set_global_function(L, "GCT_VoiceKeyClash", GCT_VoiceKeyClash);
   lua::set_global_function(L, "GCT_VoiceOpenMic", GCT_VoiceOpenMic);
   lua::set_global_function(L, "GCT_VoiceSetOpenMic", GCT_VoiceSetOpenMic);
   lua::set_global_function(L, "GCT_VoiceMaster", GCT_VoiceMaster);
   lua::set_global_function(L, "GCT_VoiceSetMaster", GCT_VoiceSetMaster);
   lua::set_global_function(L, "GCT_VoiceEveryoneOff", GCT_VoiceEveryoneOff);
   lua::set_global_function(L, "GCT_VoiceSetEveryoneOff", GCT_VoiceSetEveryoneOff);
   lua::set_global_function(L, "GCT_VoiceMicBoost", GCT_VoiceMicBoost);
   lua::set_global_function(L, "GCT_VoiceSetMicBoost", GCT_VoiceSetMicBoost);
   lua::set_global_function(L, "GCT_VoiceFade", GCT_VoiceFade);
   lua::set_global_function(L, "GCT_VoiceSetFade", GCT_VoiceSetFade);
}

void voice_init(const char* ini_path)
{
   strcpy_s(g_ini, ini_path);
   Settings& s = g_settings;
   s.enabled = GetPrivateProfileIntA("Voice", "Enabled", 1, ini_path) != 0;
   s.key = (int)GetPrivateProfileIntA("Voice", "Key", 88, ini_path);
   if (s.key <= 0 || s.key > 254) s.key = 88;
   s.open_mic = GetPrivateProfileIntA("Voice", "OpenMic", 0, ini_path) != 0;
   s.full_volume = (float)GetPrivateProfileIntA("Voice", "FullVolume", 10, ini_path);
   s.range = (float)GetPrivateProfileIntA("Voice", "Range", 100, ini_path);
   s.fade = GetPrivateProfileIntA("Voice", "Fade", 0, ini_path) == 1 ? 1 : 0;
   int rolloff = (int)GetPrivateProfileIntA("Voice", "Rolloff", 100, ini_path);
   if (rolloff < 10) rolloff = 10;
   if (rolloff > 1000) rolloff = 1000;
   s.rolloff = (float)rolloff / 100.0f;
   s.mic_boost = (int)GetPrivateProfileIntA("Voice", "MicBoost", 100, ini_path);
   if (s.mic_boost < 50) s.mic_boost = 50;
   if (s.mic_boost > 400) s.mic_boost = 400;
   s.swap_lr = GetPrivateProfileIntA("Voice", "SwapLeftRight", 0, ini_path) != 0;
   if (s.full_volume < 0) s.full_volume = 0;
   if (s.range <= s.full_volume + 1) s.range = s.full_volume + 1;
   int volume = (int)GetPrivateProfileIntA("Voice", "AllVoices", -1, ini_path);
   if (volume < 0) {
      // 0.9.61 and older: Volume, where 300 is today's 100.
      const int old = (int)GetPrivateProfileIntA("Voice", "Volume", -1, ini_path);
      volume = old >= 0 ? (old + 1) / 3 : 100;
      if (old >= 0) log_line("Voice: Volume=%d in gct.ini read as AllVoices=%d", old, volume);
   }
   if (volume < 0) volume = 0;
   if (volume > 200) volume = 200;
   s.volume = (float)volume / 100.0f;
   s.team_only = GetPrivateProfileIntA("Voice", "TeamOnly", 0, ini_path) != 0;
   net_set_voice_handler(on_voice);
   g_out_event = CreateEventA(nullptr, FALSE, FALSE, nullptr);
   g_worker = CreateThread(nullptr, 0, voice_worker, nullptr, 0, nullptr);
   if (!s.enabled) log_line("Voice: off (Enabled=0 in gct.ini)");
}

void voice_frame(bool in_battle)
{
   g_online = net_active();
   if (!g_online && g_host_off) {
      g_host_off = false; // out of that game
      log_line("Voice: out of the online game; the host's voice setting no longer applies");
   }
   net_set_voice_relay(!g_host_off);
   g_steam_ready = steam_voice_ready();
   if (!g_steam_ready) return;
   if (!g_said_ready && g_settings.enabled) {
      g_said_ready = true;
      const char* k = key_name(g_settings.key);
      if (g_settings.open_mic) {
         log_line("Voice: on, open microphone; heard up to %.0f m in battles", g_settings.range);
      } else if (k) {
         log_line("Voice: on; hold %s to talk; heard up to %.0f m in battles", k, g_settings.range);
      } else {
         log_line("Voice: on; hold key code %d to talk; heard up to %.0f m in battles", g_settings.key, g_settings.range);
      }
   }
   // What the voice thread recorded goes out from here (the network is
   // only ever used from the main thread).
   std::vector<std::string> send;
   {
      std::lock_guard<std::mutex> hold(g_queue_lock);
      send.swap(g_outgoing);
   }
   for (const std::string& piece : send) net_send_voice((const uint8_t*)piece.data(), piece.size());
   static DWORD last_save = 0;
   if (!g_volume_unsaved.empty() && GetTickCount() - last_save > 1000) {
      last_save = GetTickCount();
      for (auto& entry : g_volume_unsaved) {
         WritePrivateProfileStringA("VoiceVolumes", std::to_string(entry.first).c_str(),
                                    std::to_string(player_volume(entry.first)).c_str(), g_ini);
      }
      g_volume_unsaved.clear();
   }
   static DWORD last_gains = 0;
   const DWORD now = GetTickCount();
   if (now - last_gains >= 50) { // 20 times a second is plenty for volume
      last_gains = now;
      update_gains(in_battle);
   }
}
