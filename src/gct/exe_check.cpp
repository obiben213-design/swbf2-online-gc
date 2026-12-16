#include "exe_check.hpp"

#include <windows.h>
#include <bcrypt.h>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <utility>
#include <vector>

// Supported builds.
//
// kSteamFileSha256 is the canonical Steam BattlefrontII.exe (matches the
// SWBF2 Memory Map and BF2GameExt). A clean install passes on this alone.
//
// kKnownTextSha256 lists code-section hashes. The first launch logs the
// .text hash; copy it in here so header-only patches such as the 4GB patch,
// which change the file hash but not the code, are still recognized.
static const char* const kSteamFileSha256 =
   "3bfdb0931885de776126957aa4883b691fc391b58126ff639e36592309d75e90";

static const char* const kKnownTextSha256[] = {
   // Steam BattlefrontII.exe code section, logged on first launch.
   "0a8dbb5770c303d383272037414380954457fc7ee96411f58583086aef561924",
};

static std::string sha256_hex(const unsigned char* data, size_t size)
{
   BCRYPT_ALG_HANDLE alg = nullptr;
   BCRYPT_HASH_HANDLE hash = nullptr;
   unsigned char digest[32] = {};
   std::string hex;

   if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) != 0) return hex;
   if (BCryptCreateHash(alg, &hash, nullptr, 0, nullptr, 0, 0) == 0 &&
       BCryptHashData(hash, (PUCHAR)data, (ULONG)size, 0) == 0 &&
       BCryptFinishHash(hash, digest, sizeof(digest), 0) == 0) {
      char buf[65];
      for (int i = 0; i < 32; i++) sprintf_s(buf + i * 2, 3, "%02x", digest[i]);
      hex.assign(buf, 64);
   }
   if (hash) BCryptDestroyHash(hash);
   BCryptCloseAlgorithmProvider(alg, 0);
   return hex;
}

static bool read_file(const char* path, std::vector<unsigned char>& out)
{
   FILE* f = nullptr;
   if (fopen_s(&f, path, "rb") != 0 || !f) return false;
   fseek(f, 0, SEEK_END);
   long size = ftell(f);
   fseek(f, 0, SEEK_SET);
   if (size <= 0 || size > 64 * 1024 * 1024) {
      fclose(f);
      return false;
   }
   out.resize((size_t)size);
   bool ok = fread(out.data(), 1, out.size(), f) == out.size();
   fclose(f);
   return ok;
}

// A bounds-checked view of the PE headers inside the file bytes.
struct PeView {
   const IMAGE_NT_HEADERS32* nt = nullptr;
   const IMAGE_SECTION_HEADER* sections = nullptr;
   size_t count = 0;
};

static bool parse_pe(const std::vector<unsigned char>& file, PeView& pe)
{
   if (file.size() < sizeof(IMAGE_DOS_HEADER)) return false;
   auto dos = (const IMAGE_DOS_HEADER*)file.data();
   if (dos->e_magic != IMAGE_DOS_SIGNATURE) return false;
   if (dos->e_lfanew < 0 || (size_t)dos->e_lfanew + sizeof(IMAGE_NT_HEADERS32) > file.size()) return false;

   auto nt = (const IMAGE_NT_HEADERS32*)(file.data() + dos->e_lfanew);
   if (nt->Signature != IMAGE_NT_SIGNATURE) return false;
   if (nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR32_MAGIC) return false;

   size_t sections_at = (size_t)dos->e_lfanew + offsetof(IMAGE_NT_HEADERS32, OptionalHeader) +
                        nt->FileHeader.SizeOfOptionalHeader;
   size_t count = nt->FileHeader.NumberOfSections;
   if (sections_at + count * sizeof(IMAGE_SECTION_HEADER) > file.size()) return false;

   pe.nt = nt;
   pe.sections = (const IMAGE_SECTION_HEADER*)(file.data() + sections_at);
   pe.count = count;
   return true;
}

// Finds the raw bytes of the .text section.
static bool find_text_section(const std::vector<unsigned char>& file, size_t& offset, size_t& size)
{
   PeView pe;
   if (!parse_pe(file, pe)) return false;
   for (size_t i = 0; i < pe.count; i++) {
      if (memcmp(pe.sections[i].Name, ".text", 6) == 0) {
         offset = pe.sections[i].PointerToRawData;
         size = pe.sections[i].SizeOfRawData;
         return offset + size <= file.size() && size > 0;
      }
   }
   return false;
}

// Converts an RVA range to a file offset, if the whole range is stored in the file.
static bool rva_to_offset(const std::vector<unsigned char>& file, const PeView& pe, uint32_t rva,
                          size_t len, size_t& offset)
{
   for (size_t i = 0; i < pe.count; i++) {
      const IMAGE_SECTION_HEADER& s = pe.sections[i];
      if (rva >= s.VirtualAddress && (size_t)(rva - s.VirtualAddress) + len <= s.SizeOfRawData) {
         offset = (size_t)s.PointerToRawData + (rva - s.VirtualAddress);
         return offset + len <= file.size();
      }
   }
   return false;
}

// Michael's "SWBF2 Unlocked Framerate" (ModDB) ships the Steam exe with the
// frame cap changed. Its only edits, checked against the 144 fps file:
//  - GameState::UpdateTime: "push 80" (the built-in cap) becomes a jump into
//    the filler bytes just before the function, which push the new cap and
//    jump back. Each version differs only in that number.
//  - CNetFindGame::RemoveGameByAddress: one jump flipped, so the server list
//    no longer drops entries (the stock loop there never moves past the first
//    game, and froze the game when the one to drop was not first).
// The mod uses none of these bytes. An exe whose code is the Steam code once
// these bytes are put back is the Steam build with a frame cap patch, whatever
// the cap.
struct PatchSpot {
   uint32_t va;               // Unrelocated address.
   unsigned char original[12];
   size_t len;
};
static const PatchSpot kFrameCapSpots[] = {
   {0x0053AB14, {0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC}, 12}, // filler
   {0x0053AB7B, {0x6A, 0x50}, 2},                                                                // push 80
   {0x005DED97, {0x74}, 1},                                                                      // je
};

// True if the file is the Steam code with only kFrameCapSpots changed; sets
// `cap` to the frame cap it pushes (0 if it cannot be read).
static bool is_steam_with_frame_cap_patch(const std::vector<unsigned char>& file, size_t text_offset,
                                          size_t text_size, unsigned& cap)
{
   cap = 0;
   PeView pe;
   if (!parse_pe(file, pe)) return false;
   const uint32_t image_base = pe.nt->OptionalHeader.ImageBase;
   std::vector<unsigned char> text(file.begin() + text_offset, file.begin() + text_offset + text_size);
   bool changed = false;
   for (const PatchSpot& spot : kFrameCapSpots) {
      size_t offset = 0;
      if (spot.va < image_base || !rva_to_offset(file, pe, spot.va - image_base, spot.len, offset)) return false;
      if (offset < text_offset || offset + spot.len > text_offset + text_size) return false;
      unsigned char* at = text.data() + (offset - text_offset);
      if (memcmp(at, spot.original, spot.len) != 0) changed = true;
      if (spot.va == 0x0053AB14 && at[0] == 0x68) { // push imm32: the new cap
         cap = (unsigned)at[1] | ((unsigned)at[2] << 8) | ((unsigned)at[3] << 16) | ((unsigned)at[4] << 24);
      }
      memcpy(at, spot.original, spot.len);
   }
   if (!changed) return false;
   const std::string restored = sha256_hex(text.data(), text.size());
   for (const char* known : kKnownTextSha256) {
      if (known && restored == known) return true;
   }
   return false;
}

// The file bytes from the last identify_exe call, kept for exe_code_matches_disk.
static std::vector<unsigned char> g_file;

ExeIdentity identify_exe(const char* exe_path)
{
   ExeIdentity id;
   std::vector<unsigned char> file;
   if (!read_file(exe_path, file)) return id;

   id.file_sha256 = sha256_hex(file.data(), file.size());

   size_t text_offset = 0, text_size = 0;
   if (find_text_section(file, text_offset, text_size))
      id.text_sha256 = sha256_hex(file.data() + text_offset, text_size);

   id.read_ok = !id.file_sha256.empty();

   if (id.file_sha256 == kSteamFileSha256) {
      id.recognized = true;
      id.build_name = "Steam (original file)";
   } else if (!id.text_sha256.empty()) {
      for (const char* known : kKnownTextSha256) {
         if (known && id.text_sha256 == known) {
            id.recognized = true;
            id.build_name = "Steam (code matches, header modified)";
            break;
         }
      }
      unsigned cap = 0;
      if (!id.recognized && is_steam_with_frame_cap_patch(file, text_offset, text_size, cap)) {
         id.recognized = true;
         static char name[96];
         if (cap)
            sprintf_s(name, "Steam with a frame cap patch (SWBF2 Unlocked Framerate, %u fps)", cap);
         else
            sprintf_s(name, "Steam with a frame cap patch (SWBF2 Unlocked Framerate)");
         id.build_name = name;
      }
   }
   if (id.recognized) g_file = std::move(file);
   return id;
}

bool exe_code_matches_disk(uintptr_t exe_base, uintptr_t unrelocated_va, size_t len)
{
   constexpr size_t kMaxLen = 64;
   if (g_file.empty() || len == 0 || len > kMaxLen) return false;

   PeView pe;
   if (!parse_pe(g_file, pe)) return false;

   const uint32_t image_base = pe.nt->OptionalHeader.ImageBase;
   if (unrelocated_va < image_base) return false;
   const uint32_t rva = (uint32_t)(unrelocated_va - image_base);

   size_t offset = 0;
   if (!rva_to_offset(g_file, pe, rva, len, offset)) return false;

   unsigned char expected[kMaxLen];
   memcpy(expected, g_file.data() + offset, len);

   // Windows moved the .exe, so absolute addresses inside the code were
   // rewritten in memory. Apply the same fix-ups to the disk copy before
   // comparing, using the .exe's own relocation table.
   const uint32_t delta = (uint32_t)exe_base - image_base;
   if (delta != 0) {
      const IMAGE_DATA_DIRECTORY& dir =
         pe.nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_BASERELOC];
      size_t dir_offset = 0;
      if (dir.Size == 0 || !rva_to_offset(g_file, pe, dir.VirtualAddress, dir.Size, dir_offset))
         return false;

      size_t pos = 0;
      while (pos + sizeof(IMAGE_BASE_RELOCATION) <= dir.Size) {
         auto block = (const IMAGE_BASE_RELOCATION*)(g_file.data() + dir_offset + pos);
         if (block->SizeOfBlock < sizeof(IMAGE_BASE_RELOCATION) || pos + block->SizeOfBlock > dir.Size)
            return false;

         const size_t entries = (block->SizeOfBlock - sizeof(IMAGE_BASE_RELOCATION)) / sizeof(WORD);
         auto entry = (const WORD*)(block + 1);
         for (size_t i = 0; i < entries; i++) {
            if ((entry[i] >> 12) != IMAGE_REL_BASED_HIGHLOW) continue;
            const uint32_t fix_rva = block->VirtualAddress + (entry[i] & 0x0FFF);
            if (fix_rva + 4 <= rva || fix_rva >= rva + len) continue;

            size_t fix_offset = 0;
            if (!rva_to_offset(g_file, pe, fix_rva, 4, fix_offset)) return false;
            uint32_t value;
            memcpy(&value, g_file.data() + fix_offset, 4);
            value += delta;

            const unsigned char* bytes = (const unsigned char*)&value;
            for (uint32_t k = 0; k < 4; k++) {
               const uint32_t at = fix_rva + k;
               if (at >= rva && at < rva + len) expected[at - rva] = bytes[k];
            }
         }
         pos += block->SizeOfBlock;
      }
   }

   return memcmp((const void*)(exe_base + rva), expected, len) == 0;
}

void exe_release_file()
{
   std::vector<unsigned char>().swap(g_file);
}
