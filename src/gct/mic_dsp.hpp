// The microphone's sound processing, step by step for each 10 ms (mic.cpp).
// No Windows or library calls here, so it can be tested on its own.
//
// The steps, and where each comes from:
// 1. A high-pass filter at 80 Hz takes out rumble and hum (WebRTC's audio
//    processing, which Discord and browsers use, starts the same way).
// 2. RNNoise removes background noise (fans, keyboards, breathing) and says
//    how likely each 10 ms is to be speech. Simple Voice Chat, Plasmo Voice
//    and Lethal Company's voice (Dissonance) all use it. Below 100%, strength
//    mixes the cleaned sound with the original, as Dissonance's intensity
//    does: less risk of a "watery" voice, but the original's noise comes
//    back with it (at 80%, a fifth of it), so 100% is the default (0.9.77).
// 3. Voice activation (open mic) sends only while there is speech: either
//    RNNoise's speech detector (automatic, like Discord's "automatically
//    determine input sensitivity"), or a level in dB (Simple Voice Chat's
//    default is -50 dB). It stays on for a moment after speech stops so
//    words are not cut off between them (350 ms, the BetterVoice default
//    for Lethal Company; vanilla's 150 ms chopped sentences), and the 20 ms
//    before speech starts goes out too, so first sounds are not clipped.
// 4. Between words, what RNNoise leaves of the noise (a faint hiss) is
//    turned down further, by 45 dB at full strength (0.9.77; 26 dB in
//    0.9.76), which is as good as silent: a noise gate that
//    follows RNNoise's speech detector, opening at once when speech starts
//    and closing over about 150 ms after it stops (as Discord's and OBS's
//    noise gates do). 0.9.76: with voices played louder, that hiss was heard
//    as static between words.
// 5. Automatic gain brings every speaker to about the same loudness (-16
//    dBFS while talking), turning down quickly and up slowly, as WebRTC's
//    gain control does; then the player's own mic boost.
// 6. Softer highs and a de-esser (Highs, below), so "s" sounds and the
//    top of the voice are not harsh (0.9.79).
// 7. A compressor (3:1 above -22 dBFS, 3 ms attack, 100 ms release, +4 dB
//    after, +7 dB from 0.9.81) evens out loud and quiet syllables, the way radio and game voice
//    chat is processed, so the voice is loud without its peaks being cut.
//    Then a look-ahead peak limiter (Limiter, below) holds every peak under
//    -1 dBFS, lowering the volume smoothly just before a peak rather than
//    bending the waveform. Before (0.9.75 to 0.9.78) peaks were rounded off
//    or cut in a jump, which added harsh, shrill overtones (heard most on
//    cheap earbuds).
#pragma once

#include <cmath>
#include <cstdint>
#include <cstring>

namespace mic {

constexpr int kRate = 48000;
constexpr int kHop = 480;               // 10 ms, RNNoise's frame
constexpr int kFrame = 960;             // 20 ms, one Opus frame
constexpr float kSpeechProb = 0.70f;    // RNNoise's speech probability that counts as speech
constexpr float kAutoFloorDb = -62.0f;  // automatic: also needs at least this level
constexpr float kAgcTargetDb = -16.0f;  // 0.9.76: from -20, so less needs adding on the listener's side
constexpr float kGateOpenProb = 0.5f;   // speech probability that opens the gate between words
constexpr float kGateRelease = 0.25f;   // per 10 ms closing (most of the way in about 150 ms)
constexpr float kAgcMaxDb = 18.0f;      // the most automatic gain adds
constexpr float kAgcMinDb = -8.0f;      // the most it takes away
constexpr float kAgcDownPer20ms = 1.0f; // dB: quick down (50 dB a second)
constexpr float kAgcUpPer20ms = 0.12f;  // dB: slow up (6 dB a second)

inline float db_of_rms(const float* x, int n)
{
   double sum = 0.0;
   for (int i = 0; i < n; i++) sum += (double)x[i] * x[i];
   const double rms = std::sqrt(sum / n) / 32768.0;
   if (rms < 1e-6) return -120.0f;
   return (float)(20.0 * std::log10(rms));
}

constexpr float kCompThresholdDb = -22.0f;
constexpr float kCompRatio = 3.0f;
constexpr float kExpandBelowDb = -40.0f;
constexpr float kCompMakeupDb = 7.0f; // 0.9.81: from 4; the loudest sent was still 5 dB under the limit
constexpr float kLimitCeiling = 0.891f * 32767.0f; // -1 dBFS

// A look-ahead peak limiter (0.9.79), the kind music players and broadcast
// use: it sees each peak a moment (L samples) before it plays and lowers the
// volume smoothly ahead of it, instead of jumping down on the peak itself.
// The jump (0.9.78) and the rounding off before it (0.9.75) both bent the
// waveform, which adds harsh high overtones. How: for each sample, the gain
// it needs to stay under the ceiling; the lowest of the last L of those
// (so the gain is down before the peak arrives); averaged over L (so it
// slides down instead of stepping); held 20 ms, then let back up slowly
// (about 80 ms).
// The sound comes out L samples (2 ms) late.
template <int L>
struct Limiter {
   float ceiling;
   float delay[L] = {};
   float need[L];
   float avg_sum = (float)L;
   float avg_buf[L];
   int pos = 0;
   float gain = 1.0f;
   float release;
   int hold = 0, hold_len;
   Limiter(float ceil_, float release_per_sample) : ceiling(ceil_), release(release_per_sample)
   {
      hold_len = L * 10; // 20 ms (L is 2 ms)
      for (int i = 0; i < L; i++) {
         need[i] = 1.0f;
         avg_buf[i] = 1.0f;
      }
   }
   float delay_r[L] = {};
   float process(float x) { return step(x < 0 ? -x : x, x, nullptr); }
   // Both sides with one gain (the louder decides), so voices keep their place.
   void process2(float& l, float& r)
   {
      const float al = l < 0 ? -l : l, ar = r < 0 ? -r : r;
      l = step(al > ar ? al : ar, l, &r);
   }
   float step(float a, float x, float* r)
   {
      need[pos] = a > ceiling ? ceiling / a : 1.0f;
      float lowest = 1.0f;
      for (int i = 0; i < L; i++)
         if (need[i] < lowest) lowest = need[i];
      avg_sum += lowest - avg_buf[pos];
      avg_buf[pos] = lowest;
      const float smooth = avg_sum / (float)L;
      // Held for a moment after going down (about 20 ms), so it does not
      // ripple up and down with each wave of a voice, then let back up.
      if (smooth < gain) {
         gain = smooth;
         hold = hold_len;
      } else if (hold > 0) {
         hold--;
      } else {
         gain += (smooth - gain) * release;
      }
      const float out = delay[pos] * gain;
      delay[pos] = x;
      if (r) {
         const float rr = delay_r[pos] * gain;
         delay_r[pos] = *r;
         *r = rr;
      }
      pos = (pos + 1) % L;
      return out;
   }
};

// Softer highs (0.9.79): above about 4.5 kHz the voice is turned down 3 dB,
// and further (to -9 dB) while those highs are loud next to the rest, as on
// "s", "sh" and "t" (a de-esser, as radio and podcast voices use). The
// automatic gain and compressor bring those sounds up with the rest of a
// quiet voice, and cheap earbuds, loudest around there, made them shrill.
// The split is a first-order filter, so low + high adds back to the voice
// exactly where nothing is turned down; two of them in a row (Dynamics), as
// one alone is too gentle a slope to reach the "s" sounds.
struct Highs {
   float hp_x = 0.0f, hp_y = 0.0f;   // the highs, from a 4.5 kHz high-pass
   float env_hi = 0.0f, env_all = 0.0f;
   float dyn = 1.0f; // the de-esser's own turning down now (1: none)
   float process(float x)
   {
      const float a = 0.6286f; // 4.5 kHz at 48 kHz: RC / (RC + dt)
      hp_y = a * (hp_y + x - hp_x);
      hp_x = x;
      const float hi = hp_y, low = x - hi;
      const float att = 0.0206f, rel = 0.00042f; // 1 ms, 50 ms
      const float ah = hi < 0 ? -hi : hi, ax = x < 0 ? -x : x;
      env_hi += (ah > env_hi ? att : rel) * (ah - env_hi);
      env_all += (ax > env_all ? att : rel) * (ax - env_all);
      float g = 0.841f; // -1.5 dB (two in a row: -3 dB)
      dyn = 1.0f;
      if (env_all > 1.0f) {
         const float share = env_hi / env_all;
         if (share > 0.3f) {
            float d = 0.3f / share;
            if (d < 0.5f) d = 0.5f; // at most 6 dB more
            g *= d;
            dyn = d;
         }
      }
      return low + hi * g;
   }
};

// What the processing did, for the mic test's report in gct.log (0.9.80).
struct Stats {
   int frames = 0;            // 20 ms frames processed
   int speech = 0;            // ... the speech detector called speech
   int sent = 0;              // ... that went out (or were played back, testing)
   float in_peak_db = -120.0f;  // loudest 10 ms from the microphone, after noise suppression
   double speech_db_sum = 0.0;  // average level while talking (before gain)
   int speech_db_n = 0;
   float agc_db = 0.0f;         // automatic gain at the end
   float comp_max_db = 0.0f;    // most the compressor turned down
   double comp_sum_db = 0.0;
   long long comp_n = 0;
   float deess_max_db = 0.0f;   // most the de-esser turned "s" sounds down (beyond the 3 dB)
   long long deess_samples = 0; // samples it was turning down
   long long limit_samples = 0; // samples the peak limiter was turning down
   float limit_min_db = 0.0f;   // most it turned down
   long long samples = 0;
   int out_peak = 0;            // loudest sample sent
};

// Compressor and peak limiter state, carried from frame to frame.
struct Dynamics {
   Stats* stats = nullptr;
   Highs highs, highs2;
   float env = 0.0f;     // the voice's level, followed sample by sample
   float env_fast = 0.0f; // the same, letting go quicker (the expander)
   float boost_db = 0.0f; // the player's mic boost, which the expander's level moves with
   Limiter<96> limit{kLimitCeiling, 0.00026f}; // 2 ms look-ahead at 48 kHz, 80 ms release
   float process(float x)
   {
      x = highs2.process(highs.process(x));
      if (stats) {
         const float d = highs.dyn * highs2.dyn; // the de-esser's own part, both stages
         if (d < 0.999f) {
            stats->deess_samples++;
            const float db = -20.0f * std::log10(d);
            if (db > stats->deess_max_db) stats->deess_max_db = db;
         }
      }
      const float att = 0.0069f;  // 3 ms at 48 kHz: 1 - exp(-1 / (0.003 * 48000))
      const float rel = 0.00021f; // 100 ms
      const float a = x < 0 ? -x : x;
      env += (a > env ? att : rel) * (a - env);
      float gain_db = kCompMakeupDb;
      const float env_db = env > 1.0f ? 20.0f * std::log10(env / 32768.0f) : -90.0f;
      if (env_db > kCompThresholdDb) {
         gain_db -= (env_db - kCompThresholdDb) * (1.0f - 1.0f / kCompRatio);
      }
      // The expander's own, quicker measure (20 ms to let go), so it acts in
      // the short pauses between syllables, not only after 300 ms of quiet.
      env_fast += (a > env_fast ? att : 0.00104f) * (a - env_fast);
      const float fast_db = env_fast > 1.0f ? 20.0f * std::log10(env_fast / 32768.0f) : -90.0f;
      // The mic boost raises the noise too, so the level moves up with it
      // (a 175% boost had lifted the noise over a fixed level).
      const float expand_below = kExpandBelowDb + boost_db;
      if (fast_db < expand_below && env_db <= kCompThresholdDb) {
         // 0.9.91: below -40 dBFS (what is left between syllables and words
         // is noise, not voice) the compressor's +7 dB is taken away and the
         // sound is turned down further, 1 dB more for each dB lower (a
         // downward expander, as broadcast voice chains use with their
         // compressor). From 0.9.78 the +7 dB raised that noise along with
         // the quiet parts of the voice, so it was heard again behind speech.
         const float under = expand_below - fast_db;
         gain_db -= (under < 10.0f ? kCompMakeupDb * under / 10.0f : kCompMakeupDb) + under;
         if (gain_db < -30.0f) gain_db = -30.0f;
      }
      const float y = limit.process(x * std::pow(10.0f, gain_db / 20.0f));
      if (stats) {
         stats->samples++;
         const float gr = kCompMakeupDb - gain_db;
         if (gr > 0.0f) {
            stats->comp_sum_db += gr;
            stats->comp_n++;
            if (gr > stats->comp_max_db) stats->comp_max_db = gr;
         }
         if (limit.gain < 0.999f) {
            stats->limit_samples++;
            const float db = 20.0f * std::log10(limit.gain);
            if (db < stats->limit_min_db) stats->limit_min_db = db;
         }
      }
      return y;
   }
};

inline float soft_limit(float v)
{
   const float knee = 0.7f * 32767.0f, room = 0.3f * 32767.0f;
   const float a = v < 0 ? -v : v;
   if (a <= knee) return v;
   const float out = knee + room * std::tanh((a - knee) / room);
   return v < 0 ? -out : out;
}

// Everything that carries over from one 10 ms to the next.
struct Chain {
   // Settings (copied in by the caller).
   float strength = 1.0f;   // 0..1
   int sense_db = -85;      // <= -85: automatic
   bool auto_gain = true;
   float boost = 1.0f;
   int hold_ms = 350;
   int ptt_tail_ms = 200;

   // High-pass state.
   float hp_x = 0.0f, hp_y = 0.0f;
   // The original sound one hop back: RNNoise's output is 10 ms behind its
   // input, so the original is mixed in from the same moment.
   float dry[kHop] = {};
   // The 20 ms being built, and the one before it (sent first when speech starts).
   float cur[kFrame] = {};
   int cur_n = 0;
   float prev[kFrame] = {};   // the 20 ms before this one
   float prev2[kFrame] = {};  // and the 20 ms before that
   int have_prev = 0;         // how many of those there are
   int speech_run = 0;        // 20 ms frames of speech in a row (open mic)
   float cur_peak_db = -120.0f, cur_vad = 0.0f;

   float gain_db = 0.0f;    // automatic gain now
   Dynamics dyn;            // steps 6 and 7
   Stats stats;             // for the mic test's report
   bool collect = false;    // gathering stats (the mic test is on)
   float gate = 1.0f;       // the noise gate between words, 1 open .. floor
   bool gate_open = false;  // the gate's own idea of speech (with its two thresholds)
   int gate_hold_ms = 0;    // how much longer it stays open
   int gate_run = 0;        // 10 ms in a row that count as speech
   float gate_delay[kHop] = {}; // the 10 ms the gate is deciding about
   int quiet_ms = 1000000;  // since the last speech (open mic)
   int released_ms = 1000000; // since the talk key was let go
   bool open = false;       // sending
   // For the meter.
   float meter_db[30] = {};
   float meter_vad[30] = {};
   int meter_i = 0;

   Chain()
   {
      for (int i = 0; i < 30; i++) meter_db[i] = -120.0f;
   }

   // Step 1, then RNNoise (by the caller: denoise(in, out) returns speech
   // probability), then the mix. Returns false while the 20 ms is not full.
   template <typename Denoise>
   bool add_hop(const int16_t* in, Denoise denoise)
   {
      const float a = 0.98958f; // 80 Hz at 48 kHz: RC / (RC + dt)
      float x[kHop], den[kHop];
      for (int i = 0; i < kHop; i++) {
         const float s = (float)in[i];
         hp_y = a * (hp_y + s - hp_x);
         hp_x = s;
         x[i] = hp_y;
      }
      const float vad = denoise(x, den);
      float* out = cur + cur_n;
      for (int i = 0; i < kHop; i++) out[i] = strength * den[i] + (1.0f - strength) * dry[i];
      if (strength <= 0.0f) memcpy(out, x, sizeof(x)); // off: the sound as it is, no delay
      memcpy(dry, x, sizeof(x));
      const float db = db_of_rms(out, kHop);
      // The noise gate (step 4), only with noise suppression on. It opens
      // once speech (or, with the level set by hand, anything above it) has
      // lasted 20 ms, and stays fully open 120 ms after the last of it, as
      // OBS's and Discord's noise gates do. 0.9.87 and before opened on any
      // single 10 ms, so background noise at the threshold opened and closed
      // it many times a second: a dull sound repeating while nobody talked.
      // 0.9.88 also kept it open on anything a little under the threshold,
      // which let the background noise through again; 0.9.89 uses the one
      // threshold and relies on the 20 ms and the hold.
      if (strength > 0.0f) {
         // 0.9.90: the gate follows RNNoise's speech detector always, also
         // with the open mic level set by hand (that level still decides
         // when the mic sends). A level is only loudness: background noise
         // that reached it held the gate open, and the noise came through.
         // The speech detector tells the noise from a voice whatever its level.
         const bool voice = vad >= kGateOpenProb;
         gate_run = voice ? gate_run + 1 : 0;
         if (gate_run >= 2 || (gate_open && voice)) {
            gate_open = true;
            gate_hold_ms = 120;
         } else if (gate_hold_ms > 0) {
            gate_hold_ms -= 10;
         } else {
            gate_open = false;
         }
         const float floor = std::pow(10.0f, -45.0f * strength / 20.0f); // 100%: -45 dB, 50%: -22 dB
         const bool on = gate_open || gate_hold_ms > 0;
         const float from = gate;
         gate = on ? 1.0f : gate + (floor - gate) * kGateRelease;
         // Applied to the 10 ms before this one (a 10 ms delay), so when
         // speech opens it 20 ms in, the first 10 ms of the word is let through
         // too. Ramped within the 10 ms, opening and closing, so it never clicks.
         float held[kHop];
         memcpy(held, gate_delay, sizeof(held));
         memcpy(gate_delay, out, sizeof(held));
         for (int i = 0; i < kHop; i++) out[i] = held[i] * (from + (gate - from) * (float)i / kHop);
      } else {
         gate = 1.0f;
      }
      meter_db[meter_i] = db;
      meter_vad[meter_i] = vad;
      meter_i = (meter_i + 1) % 30;
      if (cur_n == 0) {
         cur_peak_db = db;
         cur_vad = vad;
      } else {
         if (db > cur_peak_db) cur_peak_db = db;
         if (vad > cur_vad) cur_vad = vad;
      }
      cur_n += kHop;
      return cur_n == kFrame;
   }

   bool is_speech() const
   {
      if (sense_db <= -85) return cur_vad >= kSpeechProb && cur_peak_db >= kAutoFloorDb;
      return cur_peak_db >= (float)sense_db;
   }

   // Steps 3 and 4 for the full 20 ms. Writes up to three frames to send to
   // out (the two before, when speech has just started, then this one) and
   // returns how many. reset: true when this starts a new stretch of speech.
   //
   // Open mic, 0.9.87: it only switches on after 40 ms of speech in a row
   // (two frames), not on a single 20 ms, so a click, a bump or a moment of
   // game music in the mic no longer sends a short burst (heard by others as
   // a dull sound now and then while nobody talked). The 40 ms before it went
   // on are sent first, so the start of a word is still there.
   int finish(bool open_mic, bool talk, bool may_send, int16_t out[3][kFrame], bool& reset)
   {
      cur_n = 0;
      reset = false;
      const bool speech = is_speech();
      speech_run = speech ? speech_run + 1 : 0;
      if (open_mic) {
         if (speech && (open || speech_run >= 2)) quiet_ms = 0;
         else quiet_ms += 20;
      } else {
         released_ms = talk ? 0 : released_ms + 20;
      }
      const bool want = may_send && (open_mic ? quiet_ms <= hold_ms : released_ms <= ptt_tail_ms);
      // Automatic gain follows speech only (not the noise between words).
      if (auto_gain && speech && cur_peak_db > -70.0f) {
         const float level = db_of_rms(cur, kFrame);
         float wanted = kAgcTargetDb - level;
         if (wanted > kAgcMaxDb) wanted = kAgcMaxDb;
         if (wanted < kAgcMinDb) wanted = kAgcMinDb;
         if (wanted < gain_db) {
            gain_db -= (gain_db - wanted) < kAgcDownPer20ms ? (gain_db - wanted) : kAgcDownPer20ms;
         } else {
            gain_db += (wanted - gain_db) < kAgcUpPer20ms ? (wanted - gain_db) : kAgcUpPer20ms;
         }
      } else if (!auto_gain) {
         gain_db = 0.0f;
      }
      const float g = std::pow(10.0f, gain_db / 20.0f) * boost;
      dyn.boost_db = boost > 1.0f ? 20.0f * std::log10(boost) : 0.0f;
      int n = 0;
      if (want && !open) {
         reset = true;
         if (open_mic && have_prev >= 2) {
            for (int i = 0; i < kFrame; i++) out[n][i] = (int16_t)soft_limit(dyn.process(prev2[i] * g));
            n++;
         }
         if (have_prev >= 1) {
            for (int i = 0; i < kFrame; i++) out[n][i] = (int16_t)soft_limit(dyn.process(prev[i] * g));
            n++;
         }
      }
      if (want) {
         for (int i = 0; i < kFrame; i++) out[n][i] = (int16_t)soft_limit(dyn.process(cur[i] * g));
         n++;
      }
      open = want;
      memcpy(prev2, prev, sizeof(prev));
      memcpy(prev, cur, sizeof(cur));
      if (have_prev < 2) have_prev++;
      dyn.stats = collect ? &stats : nullptr;
      if (collect) {
         stats.frames++;
         if (speech) {
            stats.speech++;
            stats.speech_db_sum += cur_peak_db;
            stats.speech_db_n++;
         }
         stats.sent += n;
         if (cur_peak_db > stats.in_peak_db) stats.in_peak_db = cur_peak_db;
         stats.agc_db = gain_db;
         for (int k = 0; k < n; k++)
            for (int i = 0; i < kFrame; i++) {
               const int a = out[k][i] < 0 ? -out[k][i] : out[k][i];
               if (a > stats.out_peak) stats.out_peak = a;
            }
      }
      return n;
   }

   float level() const
   {
      float m = -120.0f;
      for (int i = 0; i < 30; i++)
         if (meter_db[i] > m) m = meter_db[i];
      return m;
   }

   bool heard_speech() const
   {
      for (int i = 0; i < 30; i++)
         if (meter_vad[i] >= kSpeechProb && meter_db[i] >= kAutoFloorDb) return true;
      return false;
   }
};

} // namespace mic
