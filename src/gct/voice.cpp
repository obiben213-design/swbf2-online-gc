// Proximity voice chat.
//
// Recording and compression are the mod's own (mic.cpp, 0.9.70): Windows'
// microphone, noise suppression and voice detection with RNNoise, automatic
// gain, and Opus, as Discord, Mumble and the proximity chat mods do it.
// MicSource=steam in gct.ini goes back to Steam's recording (the
// microphone set in Steam's voice settings), which is also used if the
// mod's microphone cannot be opened. The compressed voice goes over the
// mod's Steam connection:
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
// Each piece of voice starts with one byte. 0xFE: the mod's own (Opus)
// voice, then one or more 20 ms frames, each [number, 2 bytes][length,
// 1 byte][the frame]; the numbers let a listener notice a lost frame and
// fill it in (Opus's error correction and concealment). Any other value:
// Steam's voice, the byte being the speaker's own mic boost (MicBoost / 5),
// which the listeners apply. With the mod's microphone the boost is applied
// before sending.
//
// gct.ini, [Voice]:
//   Enabled=1      0 turns voice chat off on this machine
//   Key=88         the key held to talk, as a Windows key code. 88 is X,
//                  which the game does not use (B is 66, G 71, N 78). The
//                  game's own keys include C, V, Q, E, F, Z and mouse
//                  button 4 (target lock).
//   OpenMic=0      1: always on (Steam only sends when you speak)
//   FullVolume=2   metres at full volume, outside online battles' own
//   Range=60       metres where a voice is gone, distances (below; 40 before 0.9.82)
//   DistanceScale=100  host: percent applied to every map's distances
//                  (50 halves how far voices carry, 200 doubles it)
//   Walls=1        host: 0 stops walls muffling voices in its battles
//
// Distances in online battles: the host sends its own (FullVolume, Range,
// DistanceScale) with the battle, so everyone hears everyone the same way.
// They are the same on every map (0.9.75; before, 25 m indoors, 60 m on the
// big open maps and 300 m in space). Based on what other games use (Vivox's
// default: full volume up to 1, gone at 32; VRChat: gone at 25 m;
// Battlefield REDSEC: about 60 m; Rust: 5 to 100 m to choose from): full
// volume up to 2 m, gone at 60 m (40 m before 0.9.82). Far voices also sound duller (high sounds
// fade first, as VRChat does), which helps pick out who is near.
//   Fade=0         0: realistic (Vivox's inverse by distance), 1: clear
//   Rolloff=100    how strongly the realistic fade drops, in percent
//   AllVoices=100  everyone's volume in percent (0 to 200; 100 is the
//                  middle of the slider and the normal level). Replaces
//                  Volume (0.9.61 and older), where 300 was this level:
//                  an old Volume is read as a third of it.
//   MicBoost=100   your own voice's level for everyone else (50 to 400)
//   SwapLeftRight=0  1 if voices come from the wrong side (0.9.63 flipped
//                  the sides, so set it back to 0 if you set it to 1)
//   TeamOnly=0     1: in battles, only your own team hears you near them
//                  (the other side hears nothing)
//   MicSource=mod  mod: the mod's own microphone; steam: Steam's recording
//   MicDevice=     part of the microphone's name (gct.log lists them);
//                  empty: Windows' default recording device
//   NoiseSuppression=100  0 (off) to 100, how much background noise is
//                  removed (RNNoise); lower if your voice sounds watery
//   MicSensitivity=-85   open mic: -85 is automatic (the speech detector
//                  decides, like Discord's automatic sensitivity);
//                  -80 to -20 sends when louder than that many dB
//   AutoGain=1     evens out your voice's loudness for everyone
//   VoiceHold=350  open mic: ms it stays on after you stop (150 to 1000)
//   SoftHighs=0    1: voices you hear have their highs turned down (about
//                  -8 dB above 3.5 kHz), for cheap earbuds that make them
//                  shrill. Only what you hear; set on the Voice chat screen.
//   Bitrate=40     Opus kbit/s (16 to 64). 0.9.79: 40 (was 24), so the
//                  highest sounds (8 to 12 kHz) are not coded so coarsely
//                  that they sizzle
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
#include <cctype>
#include <cstring>
#include <map>
#include <atomic>
#include <mutex>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

#include <opus.h>

#include "battle.hpp"
#include "game_addrs.hpp"
#include "log.hpp"
#include "lua_api.hpp"
#include "mic.hpp"
#include "mic_dsp.hpp"
#include "../net/net.hpp"
#include "../net/steam_transport.hpp"
#include "../net/wire.hpp"

// The game's own "is anything in the way" test (CollisionManager::RayTest,
// swbf2decomp, at 0x0045E400): start in ECX, end in EDX, then on the stack
// the objects to ignore, how many, and which kinds of things count; the
// caller takes the three back off. AL: true if something is in the way.
static uintptr_t g_ray_test = 0;
static bool __cdecl game_ray_test(const float* from, const float* to, int filter)
{
   const void* ignore[1] = {nullptr};
   bool hit = false;
   __asm {
      push filter
      push 0
      lea eax, ignore
      push eax
      mov ecx, from
      mov edx, to
      call dword ptr [g_ray_test]
      add esp, 12
      mov hit, al
   }
   return hit;
}

namespace {

constexpr uint32_t kRate = 24000;               // samples per second, 16-bit (decoded mono, played stereo)
constexpr size_t kFrame = kRate / 50;           // 20 ms per mixed buffer
constexpr int kDryFrames = 10;                  // 200 ms of nothing before a speaker needs a new prebuffer
constexpr int kBuffers = 5;                     // 100 ms queued in waveOut (80 before 0.9.84)
constexpr size_t kRing = kRate * 2;             // 2 s of buffered voice per speaker
constexpr size_t kMaxBuffer = kRate / 5;        // the most a speaker's jitter buffer grows to: 200 ms
constexpr size_t kPrebuffer = kRate * 8 / 100;  // 80 ms before a speaker starts playing (60 before 0.9.82; the mod sends 40 ms at a time)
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
   float dull = 1.0f;     // low-pass amount for distance: 1 clear .. small duller (main thread)
   float wall = 0.0f;     // 0 nothing in the way .. 1 behind a wall (main thread, eased)
   DWORD wall_at = 0;     // last wall check, GetTickCount
   float lp = 0.0f;       // low-pass state (mixer)
   int boost = 100;       // the speaker's own mic boost, percent (voice thread)
   float level = 1.0f;    // how loud this kind of voice decodes (Steam's is quiet)
   OpusDecoder* dec = nullptr; // the mod's own voice (voice thread, under g_lock)
   size_t target = 0;     // the mod's voice: how much to have before playing (0: kPrebuffer); grows after running out
   DWORD underran_at = 0; // when it last ran out (mixer)
   int steady = 0;        // 20 ms mixes since then without running out (mixer)
   bool seq_known = false;
   uint16_t next_seq = 0;
   ~Speaker()
   {
      if (dec) opus_decoder_destroy(dec);
   }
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
   float full_volume = 2.0f;
   float range = 60.0f;
   int distance_scale = 100; // host: percent on every map's distances
   bool walls = true;        // host: walls muffle voices in its battles
   int fade = 0;          // 0 realistic, 1 clear
   float rolloff = 1.0f;
   float volume = 1.0f;   // AllVoices / 100
   int mic_boost = 100;   // percent
   bool swap_lr = false;
   bool team_only = false;
   bool own_mic = true;   // MicSource=mod
   bool soft_highs = false; // SoftHighs: voices you hear with their top end rounded off (earbuds)
   mic::Options mic;      // the mod's microphone (mic.hpp)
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
   std::string bytes;  // Steam's compressed voice, or the mod's frames
   bool opus;          // the mod's own voice (frames after the 0xFE byte)
};
constexpr uint8_t kOpusMark = 0xFE;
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
// This battle's distances, from the host (0: none, use the settings).
float g_battle_full = 0.0f, g_battle_range = 0.0f;
bool g_battle_walls = false; // this battle muffles voices behind walls (from the host)
int g_ray_state = -1;        // -1 not checked, 0 not usable here, 1 ok

// Walls between two soldiers: three lines at head height, straight and half
// a metre either side, through buildings and the ground (the game's own
// test, only things that do not move: COLL_STATIC | COLL_TERRAIN, 0x90, as
// its player controller uses). The share of lines blocked: 0, 1/3, 2/3, 1.
// A voice round a corner is partly muffled, one behind a wall fully.
float wall_between(const float a[3], const float b[3])
{
   if (g_ray_state < 0) {
      // The function's first bytes, and its check of the collision manager
      // (0x01E3036C), must be the stock ones before the mod calls it.
      const uint8_t* f = game_ptr<const uint8_t*>(0x0045E400);
      const bool start = f[0] == 0x55 && f[1] == 0x8B && f[2] == 0xEC && f[3] == 0x83 && f[4] == 0xEC && f[5] == 0x1C;
      g_ray_state = start && battle_code_refers_to(0x0045E406, 0x01E3036C, 7) ? 1 : 0;
      if (g_ray_state) g_ray_test = (uintptr_t)f;
      log_line(g_ray_state ? "Voice: wall test found; voices behind walls are muffled"
                           : "Voice: the game's wall test is not the stock code here; no muffling behind walls");
   }
   if (g_ray_state != 1) return 0.0f;
   float from[3] = {b[0], b[1] + 1.6f, b[2]};
   float to[3] = {a[0], a[1] + 1.6f, a[2]};
   const float dx = to[0] - from[0], dz = to[2] - from[2];
   const float flat = std::sqrt(dx * dx + dz * dz);
   if (flat < 0.5f) return 0.0f;
   const float sx = -dz / flat * 0.5f, sz = dx / flat * 0.5f; // half a metre to the side
   int blocked = 0;
   for (int k = -1; k <= 1; k++) {
      float f2[3] = {from[0] + sx * k, from[1], from[2] + sz * k};
      float t2[3] = {to[0] + sx * k, to[1], to[2] + sz * k};
      if (game_ray_test(f2, t2, 0x90)) blocked++;
   }
   return (float)blocked / 3.0f;
}

// ---- Mixer thread ----

// Steam's voices come out quiet next to the game's sounds; every voice is
// raised by this much, and a soft limit keeps loud ones from crackling.
// Tuned in play: Volume=300 with a player at 180% on 0.9.56 (2.5 x 3 x 1.8)
// was the 0.9.57 normal level; testers then settled on three times that
// (Volume=300 on 0.9.61), which is now AllVoices=100 with every player at
// 100%.
constexpr float kVoiceBoost = 40.5f;
// The mod's own voice is sent at a normal level (automatic gain: about
// -16 dBFS while talking, then compressed and kept under -1 dBFS, 0.9.78).
// Played 1.8 times louder (+5 dB), so it sits with the game's sounds; the
// mix's own limiter (mix_into) catches what goes over. 0.9.75 to 0.9.77
// played it 2.7 to 4.3 times louder with nothing to stop its peaks, so they
// were clipped, which sounded shrill.
constexpr float kOpusLevel = 1.8f;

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

// What went wrong with sound, counted for gct.log (0.9.82): the mic test's
// report and, online, a line every 30 s when anything happened. Voice thread
// (mixer and decoding), read on the voice thread too.
// Counted from the voice thread and the microphone thread (0.9.84), so atomic.
struct Glitches {
   std::atomic<int> concealed{0};   // lost frames filled in by Opus (repeats a "buzz" if overdone)
   std::atomic<int> skipped{0};     // lost frames left silent (too many in a row to fill in)
   std::atomic<int> restarted{0};   // a big jump in a speaker's frame numbers: started afresh
   std::atomic<int> late{0};        // frames older than what was already played
   std::atomic<int> ran_dry{0};     // a speaker's sound ran out mid-word (it came too late)
   std::atomic<int> slow_loops{0};  // the mixing took over 15 ms once (sound may have come out late)
   std::atomic<int> slowest{0};     // its slowest, ms
   std::atomic<int> mic_slow{0};    // the microphone's processing took over 15 ms once (harmless unless overruns)
   std::atomic<int> mic_slowest{0};
   std::atomic<int> mic_overruns{0}; // the microphone filled every buffer before it was read
};
Glitches g_glitch;

// Milliseconds, precisely (GetTickCount moves in 15.6 ms steps, which made
// 0.9.82 and 0.9.83 count many ordinary rounds as late).
double now_ms()
{
   static LARGE_INTEGER freq = {};
   if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
   LARGE_INTEGER t;
   QueryPerformanceCounter(&t);
   return (double)t.QuadPart * 1000.0 / (double)freq.QuadPart;
}

void note_slow(std::atomic<int>& count, std::atomic<int>& slowest, double took)
{
   if (took <= 15.0) return;
   count++;
   int ms = (int)took, was = slowest.load();
   while (ms > was && !slowest.compare_exchange_weak(was, ms)) {
   }
}

void mix_into(int16_t* out)
{
   float acc_l[kFrame] = {}, acc_r[kFrame] = {};
   {
      std::lock_guard<std::mutex> hold(g_lock);
      for (auto& entry : g_speakers) {
         Speaker& s = *entry.second;
         // The mod's own voice (0.9.86): a jitter buffer that adapts, as
         // Discord's and Mumble's do. Voice comes over the internet unevenly,
         // and a busy computer sends it unevenly too (up to 100 ms late, seen
         // on a laptop). Before, when a speaker's sound ran out mid-word, each
         // piece that came was played at once and ran out again, so the voice
         // broke up into a dull, repeating stutter. Now, running out, what is
         // left fades out and the speaker waits until their buffer is full
         // again; running out mid-word (more comes within 250 ms) also makes
         // that speaker's buffer 40 ms bigger, up to 200 ms, and after 10 s
         // without running out it shrinks back 20 ms at a time.
         const bool own = s.level == kOpusLevel;
         const DWORD now_tick = GetTickCount();
         if (own && s.target == 0) s.target = kPrebuffer;
         if (!s.playing && s.count >= (own ? s.target : kPrebuffer)) {
            if (own && s.underran_at && now_tick - s.underran_at < 250) {
               g_glitch.ran_dry++;
               s.target = s.target + kRate / 25 < kMaxBuffer ? s.target + kRate / 25 : kMaxBuffer;
            }
            s.underran_at = 0;
            s.steady = 0;
            s.playing = true;
            s.dry = 0;
         }
         if (!s.playing) continue;
         const size_t n = s.count < kFrame ? s.count : kFrame;
         const bool cut = own && n < kFrame; // running out now: fade out, then wait to fill again
         if (cut) {
            s.playing = false;
            s.underran_at = now_tick;
            if (n == 0) continue;
         } else if (own && ++s.steady >= 500 && s.target > kPrebuffer) { // 10 s without running out
            s.steady = 0;
            s.target = s.target - kRate / 50 > kPrebuffer ? s.target - kRate / 50 : kPrebuffer;
         }
         if (n == 0) {
            // A short gap (Steam sends nothing between words): keep going
            // and play the next piece the moment it comes, instead of
            // waiting for a whole new prebuffer each time.
            if (++s.dry > kDryFrames) s.playing = false;
            continue;
         }
         s.dry = 0;
         const float to = s.gain * g_settings.volume * s.level * (float)s.boost / 100.0f;
         const float from = s.applied;
         float from_l, from_r, to_l, to_r;
         pan_levels(s.pan_applied, from_l, from_r);
         pan_levels(s.pan, to_l, to_r);
         const float a = s.dull;
         for (size_t i = 0; i < n; i++) {
            const float t = (float)i / (float)kFrame;
            const float g = from + (to - from) * t;
            s.lp += a * ((float)s.ring[s.read] - s.lp); // a = 1: unchanged
            float v = s.lp * g;
            if (cut && i + 48 > n) v *= (float)(n - i) / 48.0f; // 2 ms fade, no click
            acc_l[i] += v * (from_l + (to_l - from_l) * t);
            acc_r[i] += v * (from_r + (to_r - from_r) * t);
            s.read = (s.read + 1) % kRing;
         }
         s.count -= n;
         s.applied = to;
         s.pan_applied = s.pan;
      }
   }
   // A look-ahead peak limiter on the mix (mic_dsp.hpp, 0.9.79), so loud
   // voices or several at once never clip: the volume slides down just
   // before a peak, the same on both sides so voices stay where they are.
   // Unchanged when nothing is that loud.
   static mic::Limiter<48> lim(0.891f * 32767.0f, 0.0005f); // 2 ms at 24 kHz, 80 ms release
   // Softer highs (0.9.81, SoftHighs): two gentle steps down above 3.5 kHz,
   // about 8 dB at the top, for earbuds that are loudest up there. Each step
   // splits the sound with a first-order filter (low + high is the sound
   // again) and turns the high part down.
   static float sh_x[2][2] = {}, sh_y[2][2] = {};
   const bool soft = g_settings.soft_highs;
   for (size_t i = 0; i < kFrame; i++) {
      float ol = acc_l[i], orr = acc_r[i];
      if (soft) {
         const float a = 0.5218f; // 3.5 kHz at 24 kHz: RC / (RC + dt)
         float* side[2] = {&ol, &orr};
         for (int c = 0; c < 2; c++) {
            for (int st = 0; st < 2; st++) {
               const float x = *side[c];
               sh_y[c][st] = a * (sh_y[c][st] + x - sh_x[c][st]);
               sh_x[c][st] = x;
               *side[c] = (x - sh_y[c][st]) + 0.45f * sh_y[c][st];
            }
         }
      }
      lim.process2(ol, orr);
      if (ol > 32767.0f) ol = 32767.0f;
      if (ol < -32767.0f) ol = -32767.0f;
      if (orr > 32767.0f) orr = 32767.0f;
      if (orr < -32767.0f) orr = -32767.0f;
      out[2 * i] = (int16_t)ol;
      out[2 * i + 1] = (int16_t)orr;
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

// "Hear my mic" on the Voice chat screen: your own voice, after all the
// processing and Opus, played back to you at this percent (0: off). Nothing
// is sent meanwhile. It ends by itself once the screen stops asking for the
// level (the screen is closed).
volatile int g_test_pct = 0;
constexpr PeerId kTestPeer = 1; // not a Steam ID: your own voice, played back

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
   if (size < 2 || speaker == kTestPeer) return; // the first byte and some voice; 1 is never a player
   g_heard[speaker] = GetTickCount();
   if (!g_settings.enabled || g_host_off || player_volume(speaker) == 0) return;
   const bool opus = data[0] == kOpusMark;
   int boost = opus ? 100 : (int)data[0] * 5; // the mod's own voice comes with the boost applied
   if (boost < 50) boost = 50;
   if (boost > 400) boost = 400;
   std::lock_guard<std::mutex> hold(g_queue_lock);
   if (g_incoming.size() < 128) g_incoming.push_back({speaker, boost, std::string((const char*)data + 1, size - 1), opus});
}

// Voice thread: that speaker (made if new), under g_lock.
Speaker* speaker_for(PeerId speaker)
{
   Speaker*& s = g_speakers[speaker];
   if (!s) {
      s = new Speaker();
      if (g_speakers.size() > 32) { // never more than a game's worth
         delete s;
         g_speakers.erase(speaker);
         return nullptr;
      }
   }
   return s;
}

// Under g_lock: adds decoded sound to a speaker's buffer.
void add_samples(Speaker* s, const int16_t* pcm, size_t n)
{
   for (size_t i = 0; i < n; i++) {
      if (s->count == kRing) { // too far behind: drop the oldest
         s->read = (s->read + 1) % kRing;
         s->count--;
      }
      s->ring[(s->read + s->count) % kRing] = pcm[i];
      s->count++;
   }
}

// Voice thread: the mod's own voice, 20 ms Opus frames, decoded at the
// mixer's rate. A lost frame (seen from the numbers) is filled in from the
// error correction carried in the next frame, and one before that by Opus's
// concealment; with more lost in a row, the rest stay silent (0.9.82:
// concealing up to five, 100 ms, made a dull sound repeat). More than five
// lost, or a frame from before the last one played: it starts afresh.
void play_opus(PeerId speaker, const std::string& bytes)
{
   constexpr int kOut = (int)kRate / 50; // 20 ms
   static int16_t pcm[kOut];
   std::lock_guard<std::mutex> hold(g_lock);
   Speaker* s = speaker_for(speaker);
   if (!s) return;
   if (!s->dec) {
      int err = 0;
      s->dec = opus_decoder_create((opus_int32)kRate, 1, &err);
      if (!s->dec || err != OPUS_OK) {
         s->dec = nullptr;
         return;
      }
   }
   s->heard = GetTickCount();
   s->boost = 100;
   s->level = kOpusLevel;
   const uint8_t* p = (const uint8_t*)bytes.data();
   size_t left = bytes.size();
   while (left >= 3) {
      const uint16_t seq = (uint16_t)(p[0] | (p[1] << 8));
      const size_t len = p[2];
      if (len == 0 || left < 3 + len) break; // cut short: the rest is dropped
      const unsigned char* frame = p + 3;
      p += 3 + len;
      left -= 3 + len;
      const uint16_t gap = (uint16_t)(seq - s->next_seq);
      if (s->seq_known && gap >= 0x8000) { // older than what was played
         g_glitch.late++;
         continue;
      }
      if (s->seq_known && gap > 0 && gap <= 5) {
         static const int16_t silence[kOut] = {};
         for (uint16_t i = 1; i < gap; i++) {
            if (i == gap - 1) { // the one just before the error-corrected one
               const int n = opus_decode(s->dec, nullptr, 0, pcm, kOut, 0);
               if (n > 0) add_samples(s, pcm, (size_t)n);
               g_glitch.concealed++;
            } else {
               add_samples(s, silence, (size_t)kOut);
               g_glitch.skipped++;
            }
         }
         const int n = opus_decode(s->dec, frame, (opus_int32)len, pcm, kOut, 1);
         if (n > 0) add_samples(s, pcm, (size_t)n);
         g_glitch.concealed++;
      } else if (s->seq_known && gap > 5) {
         opus_decoder_ctl(s->dec, OPUS_RESET_STATE);
         g_glitch.restarted++;
      }
      s->seq_known = true;
      s->next_seq = (uint16_t)(seq + 1);
      const int n = opus_decode(s->dec, frame, (opus_int32)len, pcm, kOut, 0);
      if (n > 0) add_samples(s, pcm, (size_t)n);
   }
}

// Voice thread: decodes one piece into that speaker's buffer.
void play_voice(PeerId speaker, int boost, const std::string& bytes, bool opus)
{
   if (!open_output()) return;
   if (opus) {
      play_opus(speaker, bytes);
      return;
   }
   if (!g_steam_ready) return;
   static int16_t pcm[kRate]; // up to 1 s per piece
   const size_t n = steam_voice_decode((const uint8_t*)bytes.data(), bytes.size(), pcm, kRate, kRate);
   if (n == 0) return;
   std::lock_guard<std::mutex> hold(g_lock);
   Speaker* s = speaker_for(speaker);
   if (!s) return;
   s->heard = GetTickCount();
   s->boost = boost;
   s->level = kVoiceBoost;
   add_samples(s, pcm, n);
}

// ---- Volume by distance (main thread) ----

float distance_gain(const float a[3], const float b[3])
{
   const float dx = a[0] - b[0], dy = a[1] - b[1], dz = a[2] - b[2];
   const float d = std::sqrt(dx * dx + dy * dy + dz * dz);
   const float full = g_battle_range > 0 ? g_battle_full : g_settings.full_volume;
   const float range = g_battle_range > 0 ? g_battle_range : g_settings.range;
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

// How clear a voice is at a distance, as the share of each sample let
// through by a one-pole low-pass: clear (1) up to the full volume distance,
// then the cut-off slides from 12 kHz down to 1.5 kHz at the edge.
float distance_clarity(const float a[3], const float b[3])
{
   const float dx = a[0] - b[0], dy = a[1] - b[1], dz = a[2] - b[2];
   const float d = std::sqrt(dx * dx + dy * dy + dz * dz);
   const float full = g_battle_range > 0 ? g_battle_full : g_settings.full_volume;
   const float range = g_battle_range > 0 ? g_battle_range : g_settings.range;
   if (d <= full) return 1.0f;
   float t = (d - full) / (range - full);
   if (t > 1.0f) t = 1.0f;
   const float cutoff = 12000.0f * std::pow(1500.0f / 12000.0f, t);
   return 1.0f - std::exp(-2.0f * 3.14159265f * cutoff / (float)kRate);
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
   // The soldier's matrix row at pos-0x30 points to the soldier's left, not
   // its right: in play (0.9.62) every voice came from the wrong side.
   pan = -pan;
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
      if (!battle && g_battle_range > 0) {
         g_battle_full = g_battle_range = 0.0f; // that battle's distances end with it
         g_battle_walls = false;
      }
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
      if (it->first == kTestPeer) { // your own voice, testing: in the middle, at the test level
         s.gain = (float)g_test_pct / 100.0f;
         s.pan = 0.0f;
         s.dull = 1.0f;
         ++it;
         continue;
      }
      float gain = 1.0f;
      float pan = 0.0f;
      float clear = 1.0f;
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
            clear = distance_clarity(s.spot, g_self);
            if (g_battle_walls && gain > 0.0f) {
               // Walls, checked 10 times a second per voice and eased in
               // and out so a voice does not jump going round a corner.
               if (now - s.wall_at >= 100) {
                  s.wall_at = now;
                  const float want = wall_between(s.spot, g_self);
                  s.wall += (want - s.wall) * 0.5f;
               }
               // Behind a wall: quieter and muffled, as through a door. Half
               // as strong from 0.9.82 (-3.6 dB, and halfway to high sounds
               // cut down to 700 Hz); before, a third as loud (-10 dB) and
               // fully muffled.
               gain *= 1.0f - 0.34f * s.wall;
               const float muffled = 1.0f - std::exp(-2.0f * 3.14159265f * 700.0f / (float)kRate);
               clear = clear + (muffled - clear) * s.wall * 0.5f;
            } else {
               s.wall = 0.0f;
            }
            if (g_settings.team_only && s.team != g_self_team) gain = 0.0f;
         }
      }
      s.gain = gain * (float)player_volume(it->first) / 100.0f;
      s.pan = pan;
      s.dull = clear;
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

// The Voice chat screen shows the microphone's level; while it asks (about
// every quarter second), the microphone stays on even outside a game.
volatile DWORD g_meter_asked = 0;
bool g_mic_failed = false;   // the mod's microphone would not open: Steam's is used
DWORD g_mic_failed_at = 0;   // tried again after 30 s (a microphone plugged in)
DWORD g_mic_unwanted_since = 0;
std::vector<mic::Frame> g_pending; // the mod's frames waiting to go out together (voice thread)
void play_opus(PeerId speaker, const std::string& bytes);

// Voice thread: what went wrong since the last report, as text ("" if nothing).
std::string take_glitches()
{
   g_glitch.mic_overruns += mic::take_overruns();
   Glitches& g = g_glitch;
   const int c = g.concealed.exchange(0), sk = g.skipped.exchange(0), r = g.restarted.exchange(0),
             l = g.late.exchange(0), d = g.ran_dry.exchange(0), sl = g.slow_loops.exchange(0),
             sw = g.slowest.exchange(0), ms = g.mic_slow.exchange(0), mw = g.mic_slowest.exchange(0),
             mo = g.mic_overruns.exchange(0);
   if (!(c || sk || r || l || d || sl || ms || mo)) return "";
   char line[480];
   sprintf_s(line,
             "lost frames filled in %d, left silent %d; restarts %d; late frames %d; voice ran out mid-word %d; "
             "mixing late %d times (slowest %d ms); microphone processing slow %d times (slowest %d ms); "
             "microphone overruns %d",
             c, sk, r, l, d, sl, sw, ms, mw, mo);
   return line;
}

// Voice thread: queues the frames waiting, as one piece (or plays them back
// here, testing).
void send_pending(bool test = false)
{
   if (g_pending.empty()) return;
   std::string piece(1, (char)kOpusMark);
   for (const mic::Frame& f : g_pending) {
      piece.push_back((char)(f.seq & 0xFF));
      piece.push_back((char)(f.seq >> 8));
      piece.push_back((char)f.opus.size());
      piece.append(f.opus);
   }
   g_pending.clear();
   if (test) { // decoded and played on the voice thread, like anyone's voice
      std::lock_guard<std::mutex> hold(g_queue_lock);
      if (g_incoming.size() < 128) g_incoming.push_back({kTestPeer, 100, piece.substr(1), true});
      return;
   }
   if (piece.size() > wire::kMaxVoice) return; // cannot happen with 255-byte frames, two at a time
   std::lock_guard<std::mutex> hold(g_queue_lock);
   if (g_outgoing.size() < 64) g_outgoing.push_back(piece);
}

// Voice thread: the mod's own microphone. It is on while in an online game
// with voice chat on (so its noise suppression and gain are settled before
// the first word), or while the Voice chat screen shows its level. Frames go
// out two at a time (every 40 ms, as Steam's did), or at once when speech ends.
bool update_own_mic(bool online, bool key_down)
{
   const DWORD now = GetTickCount();
   const bool meter = now - g_meter_asked < 1500;
   const bool want = g_settings.enabled && ((online && !g_host_off) || meter);
   if (!want) {
      if (!g_mic_unwanted_since) g_mic_unwanted_since = now;
      if (mic::is_open() && now - g_mic_unwanted_since > 2000) mic::close();
      g_pending.clear();
      g_recording = false;
      return true;
   }
   g_mic_unwanted_since = 0;
   if (!mic::is_open() && !mic::open(g_settings.mic)) {
      if (!g_mic_failed) log_line("Voice: using Steam's recording until the microphone opens");
      g_mic_failed = true;
      g_mic_failed_at = now;
      return false;
   }
   // Testing: open mic works as it does for real (so the sensitivity can be
   // tried); push to talk plays everything, no key needed.
   const bool test = g_test_pct > 0 && meter;
   // The mic test's report in gct.log: every 10 s while it is on, and when it ends.
   static bool was_test = false;
   static DWORD report_at = 0;
   if (test != was_test) {
      if (was_test) {
         const std::string r = mic::take_report();
         if (!r.empty()) log_line("Voice: mic test: %s", r.c_str());
         const std::string g = take_glitches();
         log_line("Voice: mic test: sound glitches: %s", g.empty() ? "none" : g.c_str());
      } else {
         mic::take_report(); // start counting afresh
         take_glitches();
         report_at = now;
      }
      mic::collect_stats(test);
      was_test = test;
   } else if (test && now - report_at >= 10000) {
      report_at = now;
      const std::string r = mic::take_report();
      if (!r.empty()) log_line("Voice: mic test: %s", r.c_str());
      const std::string g = take_glitches();
      log_line("Voice: mic test: sound glitches: %s", g.empty() ? "none" : g.c_str());
   }
   mic::collect_stats(test); // also after the microphone opens again
   const bool may_send = (online && !g_host_off && !g_listening) || test;
   std::vector<mic::Frame> frames;
   mic::pump(g_settings.open_mic, key_down || (test && !g_settings.open_mic), may_send, frames);
   for (mic::Frame& f : frames) {
      g_pending.push_back(f);
      if (g_pending.size() >= 2) send_pending(test);
   }
   if (!mic::sending()) send_pending(test);
   g_recording = mic::sending();
   return true;
}

// Voice thread: records while the talk key is held and queues what was
// compressed, for the main thread to send.
void update_recording()
{
   const bool online = g_online;
   const bool key_down = game_window_active() && (GetAsyncKeyState(g_settings.key) & 0x8000);
   if (g_mic_failed && GetTickCount() - g_mic_failed_at > 30000) g_mic_failed = false; // try again
   if (g_settings.own_mic && !g_mic_failed) {
      if (g_recording && !mic::is_open()) g_recording = false;
      if (update_own_mic(online, key_down)) return;
   }
   if (!g_steam_ready) return;
   const bool want = online && g_settings.enabled && !g_host_off && !g_listening &&
                     (g_settings.open_mic || key_down);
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

// The microphone thread (0.9.84): recording and its processing (noise
// suppression, gain, Opus), woken whenever the microphone hands over 10 ms.
// Until 0.9.83 this ran on the voice thread between mixes; on a slower
// computer the processing could take long enough that the next mix came out
// late, and the sound device repeated or broke up (a dull repeating sound).
DWORD WINAPI mic_worker(void*)
{
   for (;;) {
      if (!mic::wait(20)) Sleep(10); // false: no microphone open
      const double start = now_ms();
      update_recording();
      note_slow(g_glitch.mic_slow, g_glitch.mic_slowest, now_ms() - start);
   }
   return 0;
}

// The voice thread: the talk key, decoding and mixing.
DWORD WINAPI voice_worker(void*)
{
   std::vector<Incoming> todo;
   for (;;) {
      if (g_out_event) {
         WaitForSingleObject(g_out_event, 10); // woken when a sound buffer is done
      } else {
         Sleep(10);
      }
      const double loop_start = now_ms();
      listen_for_key();
      {
         std::lock_guard<std::mutex> hold(g_queue_lock);
         todo.swap(g_incoming);
      }
      for (const Incoming& in : todo) play_voice(in.speaker, in.boost, in.bytes, in.opus);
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
      // How long this round took (decoding, the microphone, mixing): over
      // 15 ms, sound may have come out late. Online, a line in gct.log every
      // 30 s if anything went wrong (the mic test reports its own).
      note_slow(g_glitch.slow_loops, g_glitch.slowest, now_ms() - loop_start);
      static DWORD glitch_report = GetTickCount();
      if (GetTickCount() - glitch_report >= 30000) {
         glitch_report = GetTickCount();
         if (g_online && !(g_test_pct > 0)) {
            const std::string g = take_glitches();
            if (!g.empty()) log_line("Voice: sound glitches in the last 30 s: %s", g.c_str());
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

// GCT_VoiceMapDistances(map): host. The full volume and silent distances
// for a map ("kas2g_con"), from the table above and DistanceScale.
int __cdecl GCT_VoiceMapDistances(lua_State* L)
{
   const char* map = lua::tostring(L, 1);
   // 0.9.75: the same on every map, the host's FullVolume and Range (2 m and
   // 40 m unless changed), instead of shorter indoors and longer outside.
   const float full = g_settings.full_volume, range = g_settings.range;
   const float k = (float)g_settings.distance_scale / 100.0f;
   lua::pushnumber(L, full * k);
   lua::pushnumber(L, range * k);
   // Walls: the host's Walls setting, never in space (ships, no walls).
   const bool space = map && tolower((unsigned char)map[0]) == 's' && tolower((unsigned char)map[1]) == 'p' &&
                      tolower((unsigned char)map[2]) == 'a';
   lua::pushboolean(L, g_settings.walls && !space ? 1 : 0);
   return 3;
}

// GCT_VoiceSetBattleDistances(full, range, walls): this battle's distances
// and whether walls muffle voices, from the host's battle message. They end
// with the battle.
int __cdecl GCT_VoiceSetBattleDistances(lua_State* L)
{
   float full = (float)lua::tonumber(L, 1), range = (float)lua::tonumber(L, 2);
   g_battle_walls = lua::toboolean(L, 3) != 0;
   if (!(full >= 0.0f && full <= 100.0f) || !(range >= 5.0f && range <= 2000.0f)) return 0;
   if (range <= full + 1.0f) range = full + 1.0f;
   g_battle_full = full;
   g_battle_range = range;
   log_line("Voice: this battle's distances: full volume up to %.0f m, gone at %.0f m; walls %s", full, range,
            g_battle_walls ? "muffle voices" : "off");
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
   g_settings.mic.boost = v;
   mic::set_options(g_settings.mic);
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

// GCT_VoiceNoise(): noise suppression, 0 (off) to 100.
int __cdecl GCT_VoiceNoise(lua_State* L)
{
   lua::pushnumber(L, (float)g_settings.mic.noise);
   return 1;
}

// GCT_VoiceSetNoise(percent): 0 to 100. Saved.
int __cdecl GCT_VoiceSetNoise(lua_State* L)
{
   int v = (int)lua::tonumber(L, 1);
   if (v < 0) v = 0;
   if (v > 100) v = 100;
   g_settings.mic.noise = v;
   mic::set_options(g_settings.mic);
   WritePrivateProfileStringA("Voice", "NoiseSuppression", std::to_string(v).c_str(), g_ini);
   return 0;
}

// GCT_VoiceSense(): open mic sensitivity, dB (-85: automatic).
int __cdecl GCT_VoiceSense(lua_State* L)
{
   lua::pushnumber(L, (float)g_settings.mic.sense_db);
   return 1;
}

// GCT_VoiceSetSense(dB): -85 (automatic) to -20. Saved.
int __cdecl GCT_VoiceSetSense(lua_State* L)
{
   int v = (int)lua::tonumber(L, 1);
   if (v <= mic::kAutoSense) v = mic::kAutoSense;
   if (v > -20) v = -20;
   g_settings.mic.sense_db = v;
   mic::set_options(g_settings.mic);
   WritePrivateProfileStringA("Voice", "MicSensitivity", std::to_string(v).c_str(), g_ini);
   return 0;
}

// GCT_VoiceMicLevel(): the microphone's level in dB (-120: nothing or off),
// whether it is sending, whether it heard speech, and whether it is the
// mod's own microphone (false: Steam's, which shows no level). Asking keeps
// the microphone on for a moment, so the screen's meter works outside a game.
int __cdecl GCT_VoiceMicLevel(lua_State* L)
{
   g_meter_asked = GetTickCount();
   const bool own = g_settings.own_mic && !g_mic_failed;
   lua::pushnumber(L, own ? mic::level_db() : -120.0f);
   lua::pushboolean(L, g_recording ? 1 : 0);
   lua::pushboolean(L, (own && mic::speech()) ? 1 : 0);
   lua::pushboolean(L, own ? 1 : 0);
   return 4;
}

// GCT_VoiceMicTest(): "Hear my mic" in percent (0: off).
int __cdecl GCT_VoiceMicTest(lua_State* L)
{
   lua::pushnumber(L, (float)g_test_pct);
   return 1;
}

// GCT_VoiceSetMicTest(percent): 0 (off) to 200. Not saved: it is off each
// time the screen opens.
int __cdecl GCT_VoiceSetMicTest(lua_State* L)
{
   int v = (int)lua::tonumber(L, 1);
   if (v < 0) v = 0;
   if (v > 200) v = 200;
   if ((v > 0) != (g_test_pct > 0)) log_line("Voice: mic test %s", v > 0 ? "on (you hear yourself; nothing is sent)" : "off");
   g_test_pct = v;
   g_meter_asked = GetTickCount();
   return 0;
}

// GCT_VoiceSoftHighs(): true if voices you hear have softer highs.
int __cdecl GCT_VoiceSoftHighs(lua_State* L)
{
   lua::pushboolean(L, g_settings.soft_highs ? 1 : 0);
   return 1;
}

// GCT_VoiceSetSoftHighs(on): saved.
int __cdecl GCT_VoiceSetSoftHighs(lua_State* L)
{
   g_settings.soft_highs = lua::toboolean(L, 1) != 0;
   WritePrivateProfileStringA("Voice", "SoftHighs", g_settings.soft_highs ? "1" : "0", g_ini);
   log_line("Voice: softer highs %s", g_settings.soft_highs ? "on" : "off");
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
   lua::set_global_function(L, "GCT_VoiceMapDistances", GCT_VoiceMapDistances);
   lua::set_global_function(L, "GCT_VoiceSetBattleDistances", GCT_VoiceSetBattleDistances);
   lua::set_global_function(L, "GCT_VoiceSetEveryoneOff", GCT_VoiceSetEveryoneOff);
   lua::set_global_function(L, "GCT_VoiceMicBoost", GCT_VoiceMicBoost);
   lua::set_global_function(L, "GCT_VoiceSetMicBoost", GCT_VoiceSetMicBoost);
   lua::set_global_function(L, "GCT_VoiceFade", GCT_VoiceFade);
   lua::set_global_function(L, "GCT_VoiceSetFade", GCT_VoiceSetFade);
   lua::set_global_function(L, "GCT_VoiceNoise", GCT_VoiceNoise);
   lua::set_global_function(L, "GCT_VoiceSetNoise", GCT_VoiceSetNoise);
   lua::set_global_function(L, "GCT_VoiceSense", GCT_VoiceSense);
   lua::set_global_function(L, "GCT_VoiceSetSense", GCT_VoiceSetSense);
   lua::set_global_function(L, "GCT_VoiceMicLevel", GCT_VoiceMicLevel);
   lua::set_global_function(L, "GCT_VoiceMicTest", GCT_VoiceMicTest);
   lua::set_global_function(L, "GCT_VoiceSoftHighs", GCT_VoiceSoftHighs);
   lua::set_global_function(L, "GCT_VoiceSetSoftHighs", GCT_VoiceSetSoftHighs);
   lua::set_global_function(L, "GCT_VoiceSetMicTest", GCT_VoiceSetMicTest);
}

void voice_init(const char* ini_path)
{
   strcpy_s(g_ini, ini_path);
   Settings& s = g_settings;
   s.enabled = GetPrivateProfileIntA("Voice", "Enabled", 1, ini_path) != 0;
   s.key = (int)GetPrivateProfileIntA("Voice", "Key", 88, ini_path);
   if (s.key <= 0 || s.key > 254) s.key = 88;
   s.open_mic = GetPrivateProfileIntA("Voice", "OpenMic", 0, ini_path) != 0;
   s.full_volume = (float)GetPrivateProfileIntA("Voice", "FullVolume", 2, ini_path);
   s.range = (float)GetPrivateProfileIntA("Voice", "Range", 60, ini_path);
   s.walls = GetPrivateProfileIntA("Voice", "Walls", 1, ini_path) != 0;
   s.distance_scale = (int)GetPrivateProfileIntA("Voice", "DistanceScale", 100, ini_path);
   if (s.distance_scale < 25) s.distance_scale = 25;
   if (s.distance_scale > 400) s.distance_scale = 400;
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
   // The mod's own microphone.
   char source[16] = {};
   GetPrivateProfileStringA("Voice", "MicSource", "mod", source, sizeof(source), ini_path);
   s.own_mic = _stricmp(source, "steam") != 0;
   char device[128] = {};
   GetPrivateProfileStringA("Voice", "MicDevice", "", device, sizeof(device), ini_path);
   s.mic.device = device;
   auto clamp = [](int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); };
   s.mic.noise = clamp((int)GetPrivateProfileIntA("Voice", "NoiseSuppression", 100, ini_path), 0, 100);
   // A negative number, so read as text (GetPrivateProfileInt gives 0 for one).
   char sense[16] = {};
   GetPrivateProfileStringA("Voice", "MicSensitivity", "-85", sense, sizeof(sense), ini_path);
   s.mic.sense_db = clamp(atoi(sense), mic::kAutoSense, -20);
   if (s.mic.sense_db > -20 || !sense[0]) s.mic.sense_db = mic::kAutoSense;
   s.mic.auto_gain = GetPrivateProfileIntA("Voice", "AutoGain", 1, ini_path) != 0;
   s.soft_highs = GetPrivateProfileIntA("Voice", "SoftHighs", 0, ini_path) != 0;
   s.mic.hold_ms = clamp((int)GetPrivateProfileIntA("Voice", "VoiceHold", 350, ini_path), 150, 1000);
   s.mic.bitrate = clamp((int)GetPrivateProfileIntA("Voice", "Bitrate", 40, ini_path), 16, 64) * 1000;
   s.mic.boost = s.mic_boost;
   log_line("Voice: microphone: %s", s.own_mic ? "the mod's own (noise suppression, voice detection, Opus)"
                                                : "Steam's recording (MicSource=steam)");
   net_set_voice_handler(on_voice);
   g_out_event = CreateEventA(nullptr, FALSE, FALSE, nullptr);
   g_worker = CreateThread(nullptr, 0, voice_worker, nullptr, 0, nullptr);
   HANDLE mic_thread = CreateThread(nullptr, 0, mic_worker, nullptr, 0, nullptr);
   // Both ahead of the game's own threads, so a busy battle does not hold up
   // the sound (0.9.86: the microphone's processing waited up to 100 ms on
   // a laptop). They use little time, so the game does not notice.
   if (g_worker) SetThreadPriority(g_worker, THREAD_PRIORITY_HIGHEST);
   if (mic_thread) SetThreadPriority(mic_thread, THREAD_PRIORITY_ABOVE_NORMAL);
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
   if (!g_steam_ready && !(g_settings.own_mic && !g_mic_failed)) return;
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
