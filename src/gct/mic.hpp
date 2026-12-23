// The mod's own microphone: recording, noise suppression, voice activation,
// automatic gain and Opus compression (mic.cpp). Used from the voice thread.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace mic {

struct Options {
   int noise = 100;       // noise suppression strength, 0 (off) to 100
   int sense_db = -85;    // open mic: -85 or lower is automatic (the speech
                          // detector), otherwise the level in dBFS (-80 to -20)
   bool auto_gain = true; // evens out quiet and loud speakers
   int boost = 100;       // percent, after the automatic gain (50 to 400)
   int bitrate = 40000;   // Opus, bits per second
   int hold_ms = 350;     // open mic: how long it stays on after speech stops
   int ptt_tail_ms = 200; // push to talk: how long after the key is let go
   std::string device;    // part of the microphone's name; empty: Windows' default
};

struct Frame {
   uint16_t seq;          // counts every frame sent, so the listener sees losses
   std::string opus;      // one 20 ms Opus frame
};

constexpr int kAutoSense = -85;

bool open(const Options& o); // false if there is no microphone to record from
void close();
bool is_open();
// Waits until the microphone has 10 ms ready (or ms pass); false if none is open.
bool wait(int ms);
void set_options(const Options& o);

// Reads what the microphone recorded and processes it. open_mic: voice
// activation; talk: the talk key is down (push to talk); may_send: false
// keeps everything local (the level meter still works). Encoded frames to
// send are added to out.
void pump(bool open_mic, bool talk, bool may_send, std::vector<Frame>& out);

// The mic test's report (0.9.80): while collecting, the processing counts
// what it does; take_report gives a line for gct.log and starts again.
void collect_stats(bool on);
int take_overruns(); // times the microphone filled every buffer before they were read (sound lost)
std::string take_report();

float level_db();  // the loudest 10 ms of the last 300 ms, after noise suppression
bool speech();     // the speech detector heard speech in the last 300 ms
bool sending();    // frames are going out right now

} // namespace mic
