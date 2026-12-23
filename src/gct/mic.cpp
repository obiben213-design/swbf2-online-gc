// The mod's own microphone (mic.hpp): records with Windows' waveIn at 48 kHz,
// processes each 10 ms (mic_dsp.hpp: high-pass, RNNoise, voice activation,
// automatic gain, limit) and compresses 20 ms at a time with Opus, the way
// Discord, Mumble and the popular proximity chat mods do. Settings: for
// speech (Opus "VoIP" mode), 40 kbit/s by default (Opus is near its best
// for speech from about 24 kbit/s; 40 by default from 0.9.79, which keeps
// the highest sounds clean), in-band error correction on, so a
// lost frame can mostly be rebuilt from the next one.
//
// Everything here runs on the voice thread (voice.cpp).

#include "mic.hpp"

#include <windows.h>
#include <mmsystem.h>
#include <opus.h>
#include <rnnoise.h>

#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>

#include "log.hpp"
#include "mic_dsp.hpp"

namespace mic {
namespace {

constexpr int kBuffers = 10; // 100 ms queued with Windows

HWAVEIN g_in = nullptr;
HANDLE g_event = nullptr;
WAVEHDR g_hdr[kBuffers];
int16_t g_buf[kBuffers][kHop];
int g_next = 0;

OpusEncoder* g_enc = nullptr;
DenoiseState* g_rnn = nullptr;
Chain* g_chain = nullptr;
uint16_t g_seq = 0;
int g_overruns = 0;

std::mutex g_opt_lock;
Options g_opt;          // under g_opt_lock (set from the main thread)
bool g_opt_changed = false;

UINT find_device(const std::string& want)
{
   const UINT n = waveInGetNumDevs();
   UINT found = WAVE_MAPPER;
   for (UINT i = 0; i < n; i++) {
      WAVEINCAPSA caps = {};
      if (waveInGetDevCapsA(i, &caps, sizeof(caps)) != MMSYSERR_NOERROR) continue;
      log_line("Voice: microphone %u: %s", i, caps.szPname);
      if (!want.empty() && found == WAVE_MAPPER) {
         // Case-insensitive "contains", so MicDevice=Yeti finds "Yeti Stereo Microphone".
         std::string a = caps.szPname, b = want;
         for (char& c : a) c = (char)tolower((unsigned char)c);
         for (char& c : b) c = (char)tolower((unsigned char)c);
         if (a.find(b) != std::string::npos) found = i;
      }
   }
   if (!want.empty() && found == WAVE_MAPPER) {
      log_line("Voice: no microphone named like \"%s\"; using Windows' default", want.c_str());
   }
   return found;
}

void apply_options()
{
   Options o;
   {
      std::lock_guard<std::mutex> hold(g_opt_lock);
      o = g_opt;
      g_opt_changed = false;
   }
   if (!g_chain) return;
   int noise = o.noise < 0 ? 0 : (o.noise > 100 ? 100 : o.noise);
   g_chain->strength = (float)noise / 100.0f;
   g_chain->sense_db = o.sense_db;
   g_chain->auto_gain = o.auto_gain;
   g_chain->boost = (float)o.boost / 100.0f;
   g_chain->hold_ms = o.hold_ms;
   g_chain->ptt_tail_ms = o.ptt_tail_ms;
   if (g_enc) opus_encoder_ctl(g_enc, OPUS_SET_BITRATE(o.bitrate));
}

} // namespace

bool open(const Options& o)
{
   if (g_in) return true;
   set_options(o);
   if (!g_event) g_event = CreateEventA(nullptr, FALSE, FALSE, nullptr);
   WAVEFORMATEX f = {};
   f.wFormatTag = WAVE_FORMAT_PCM;
   f.nChannels = 1;
   f.nSamplesPerSec = kRate;
   f.wBitsPerSample = 16;
   f.nBlockAlign = 2;
   f.nAvgBytesPerSec = kRate * 2;
   const UINT dev = find_device(o.device);
   const MMRESULT r = waveInOpen(&g_in, dev, &f, (DWORD_PTR)g_event, 0, CALLBACK_EVENT);
   if (r != MMSYSERR_NOERROR) {
      g_in = nullptr;
      log_line("Voice: could not open the microphone (waveIn error %u)", (unsigned)r);
      return false;
   }
   int err = 0;
   if (!g_enc) {
      g_enc = opus_encoder_create(kRate, 1, OPUS_APPLICATION_VOIP, &err);
      if (!g_enc || err != OPUS_OK) {
         log_line("Voice: Opus could not start (%d)", err);
         g_enc = nullptr;
         waveInClose(g_in);
         g_in = nullptr;
         return false;
      }
      opus_encoder_ctl(g_enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
      opus_encoder_ctl(g_enc, OPUS_SET_INBAND_FEC(1));
      opus_encoder_ctl(g_enc, OPUS_SET_PACKET_LOSS_PERC(10));
      opus_encoder_ctl(g_enc, OPUS_SET_COMPLEXITY(5)); // 0.9.86: from 8, lighter on slower computers
      // Listeners mix at 24 kHz, so nothing above 12 kHz is sent.
      opus_encoder_ctl(g_enc, OPUS_SET_MAX_BANDWIDTH(OPUS_BANDWIDTH_SUPERWIDEBAND));
   }
   if (!g_rnn) g_rnn = rnnoise_create(nullptr);
   if (!g_chain) g_chain = new Chain();
   *g_chain = Chain();
   apply_options();
   for (int b = 0; b < kBuffers; b++) {
      WAVEHDR& h = g_hdr[b];
      memset(&h, 0, sizeof(h));
      h.lpData = (LPSTR)g_buf[b];
      h.dwBufferLength = sizeof(g_buf[b]);
      waveInPrepareHeader(g_in, &h, sizeof(h));
      waveInAddBuffer(g_in, &h, sizeof(h));
   }
   g_next = 0;
   waveInStart(g_in);
   log_line("Voice: the mod's microphone is on (noise suppression %d%%, %s, %d kbit/s)", o.noise,
            o.sense_db <= kAutoSense ? "automatic voice detection" : "voice level set by hand", o.bitrate / 1000);
   return true;
}

void close()
{
   if (!g_in) return;
   waveInStop(g_in);
   waveInReset(g_in); // hands back every buffer
   for (int b = 0; b < kBuffers; b++) waveInUnprepareHeader(g_in, &g_hdr[b], sizeof(g_hdr[b]));
   waveInClose(g_in);
   g_in = nullptr;
   if (g_chain) g_chain->open = false;
   log_line("Voice: the mod's microphone is off");
}

bool wait(int ms)
{
   if (!g_in || !g_event) return false;
   WaitForSingleObject(g_event, (DWORD)ms);
   return true;
}

bool is_open()
{
   return g_in != nullptr;
}

void set_options(const Options& o)
{
   std::lock_guard<std::mutex> hold(g_opt_lock);
   g_opt = o;
   g_opt_changed = true;
}

void pump(bool open_mic, bool talk, bool may_send, std::vector<Frame>& out)
{
   if (!g_in || !g_chain) return;
   bool changed;
   {
      std::lock_guard<std::mutex> hold(g_opt_lock);
      changed = g_opt_changed;
   }
   if (changed) apply_options();
   auto denoise = [](float* in, float* den) -> float {
      if (!g_rnn) {
         memcpy(den, in, sizeof(float) * kHop);
         return 1.0f;
      }
      return rnnoise_process_frame(g_rnn, den, in);
   };
   // Every buffer full before this read: the voice thread was late, and what
   // the microphone heard meanwhile is lost (a gap in the voice).
   int done = 0;
   for (int b = 0; b < kBuffers; b++)
      if (g_hdr[b].dwFlags & WHDR_DONE) done++;
   if (done == kBuffers) g_overruns++;
   // Windows fills the buffers in the order they were given.
   for (int guard = 0; guard < kBuffers; guard++) {
      WAVEHDR& h = g_hdr[g_next];
      if (!(h.dwFlags & WHDR_DONE)) break;
      const bool full = h.dwBytesRecorded == sizeof(g_buf[g_next]);
      if (full && g_chain->add_hop(g_buf[g_next], denoise)) {
         static int16_t pcm[3][kFrame];
         bool reset = false;
         const int n = g_chain->finish(open_mic, talk, may_send, pcm, reset);
         if (reset) opus_encoder_ctl(g_enc, OPUS_RESET_STATE);
         for (int i = 0; i < n; i++) {
            unsigned char bytes[255];
            const opus_int32 len = opus_encode(g_enc, pcm[i], kFrame, bytes, sizeof(bytes));
            if (len > 0) out.push_back({g_seq++, std::string((const char*)bytes, (size_t)len)});
         }
      }
      h.dwFlags &= ~WHDR_DONE;
      h.dwBytesRecorded = 0;
      waveInAddBuffer(g_in, &h, sizeof(h));
      g_next = (g_next + 1) % kBuffers;
   }
}

void collect_stats(bool on)
{
   if (g_chain) g_chain->collect = on;
}

int take_overruns()
{
   const int n = g_overruns;
   g_overruns = 0;
   return n;
}

std::string take_report()
{
   if (!g_chain) return "";
   Stats t = g_chain->stats;
   g_chain->stats = Stats();
   if (t.frames == 0) return "";
   Options o;
   {
      std::lock_guard<std::mutex> hold(g_opt_lock);
      o = g_opt;
   }
   char line[640];
   const double secs = t.frames * 0.02;
   const double out_db = t.out_peak > 0 ? 20.0 * log10((double)t.out_peak / 32767.0) : -120.0;
   sprintf_s(line,
             "%.1f s: talking %d%% of it, sent %d%%; mic level while talking %.0f dB (loudest %.0f dB); "
             "auto gain %+.1f dB; compressor down %.1f dB on average, %.1f dB at most; de-esser on %.0f%% of "
             "the time, %.1f dB at most; limiter on %.1f%% of the time, %.1f dB at most; loudest sent %.1f dBFS%s. "
             "Settings: noise suppression %d%%, %s, mic boost %d%%, auto gain %s, %d kbit/s",
             secs, t.speech * 100 / t.frames, t.sent * 100 / t.frames,
             t.speech_db_n ? t.speech_db_sum / t.speech_db_n : -120.0, t.in_peak_db, t.agc_db,
             t.comp_n ? t.comp_sum_db / t.comp_n : 0.0, t.comp_max_db,
             t.samples ? 100.0 * t.deess_samples / t.samples : 0.0, t.deess_max_db,
             t.samples ? 100.0 * t.limit_samples / t.samples : 0.0, -t.limit_min_db, out_db,
             t.in_peak_db < -50.0f ? " (very quiet mic)" : (t.in_peak_db > -3.0f ? " (mic near clipping)" : ""),
             o.noise, o.sense_db <= kAutoSense ? "automatic voice detection" : "voice level set by hand", o.boost,
             o.auto_gain ? "on" : "off", o.bitrate / 1000);
   return line;
}

float level_db()
{
   return g_chain && g_in ? g_chain->level() : -120.0f;
}

bool speech()
{
   return g_chain && g_in && g_chain->heard_speech();
}

bool sending()
{
   return g_chain && g_in && g_chain->open;
}

} // namespace mic
