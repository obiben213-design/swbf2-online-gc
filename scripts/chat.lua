-- chat.lua: text chat for online Galactic Conquest (waiting room and galaxy).
--
-- Runs in the shell Lua environment after online.lua, which hands over its
-- screen helpers in gct_ui.
--
-- Players send their lines to the host. The host checks each one (length,
-- printable text, how often) and sends it to everyone with the sender's name,
-- taken from the connection it came on. Players show only lines that came
-- from the host. The last lines are kept in the mod, so they survive the
-- shell reloading after battles.
--
-- It looks like the battle chat: the newest lines show at the top of the
-- screen for a few seconds. T starts typing ("Say:" line), Enter sends,
-- Esc cancels. It works on the galaxy screens and in the waiting room.

local ui = gct_ui
if type(ui) ~= "table" then
   GCT_Log("chat: online.lua did not load; no chat")
   return
end

local kMaxText = 80
local kKeep = 30
-- Lines, time and place follow Alpha5k's MPGC chat HUD (FC-Plugins, MIT):
-- the battle chat's message history, 8 lines for 15 seconds, below the
-- Galactic Conquest title.
local kShow = 8          -- lines at the top of the screen
local kShowTicks = 150   -- each shows about 15 seconds (all of them while typing)
local kKeyT, kKeyt = 84, 116

local ticks = 0
local recent = {} -- host: peer ID -> list of ticks of recent lines
local shown_at = {} -- line number -> tick it arrived (lines from before this shell: none)
local dirty = true
local typing          -- the text being typed, or nil
local sent_tick = -1

-- Printable ASCII only, spaces squeezed, at most kMaxText characters.
local function clean(s)
   if type(s) ~= "string" then
      return nil
   end
   s = string.gsub(s, "[^\32-\126]", "")
   s = string.gsub(s, "%s+", " ")
   s = string.gsub(s, "^ ", "")
   s = string.gsub(s, " $", "")
   if string.len(s) > kMaxText then
      s = string.sub(s, 1, kMaxText)
   end
   if s == "" then
      return nil
   end
   return s
end

local function lines()
   local l = GCT_KeepGet("chat_log")
   if type(l) ~= "table" then
      l = {}
   end
   return l
end

local function add_line(name, text)
   local l = lines()
   table.insert(l, { name = ui.safe_text(name, 20), text = text })
   while table.getn(l) > kKeep do
      table.remove(l, 1)
      table.remove(shown_at, 1)
   end
   GCT_KeepSet("chat_log", l)
   GCT_Log("chat: " .. ui.safe_text(name, 20) .. ": " .. text)
   shown_at[table.getn(l)] = ticks
   dirty = true
end

-- Host: may this peer send a line now? At most 5 in about 10 seconds, and
-- not two within half a second.
local function rate_ok(peer)
   local r = recent[peer] or {}
   local kept = {}
   for i = 1, table.getn(r) do
      if ticks - r[i] < 100 then
         table.insert(kept, r[i])
      end
   end
   recent[peer] = kept
   local last = kept[table.getn(kept)]
   if table.getn(kept) >= 5 or (last and ticks - last < 5) then
      return false
   end
   table.insert(kept, ticks)
   return true
end

local function host_post(peer, text)
   local name = ui.safe_text(GCT_NetName(peer), 20)
   GCT_GcSend("all", { kind = "chat", name = name, text = text })
   add_line(name, text)
end

-- A line shown on this machine only (a note from the mod).
function gct_chat_note(text)
   add_line("Galactic Conquest", ui.safe_text(text, 80))
end

-- Voice chat commands, typed in the chat (handled here, never sent):
--   /voice          whether voice chat is on, and the talk key
--   /voice on|off   turns voice chat on or off on this machine
--   /mute name      mutes a player (the start of their name is enough)
--   /unmute name    their volume back to 100%
--   /volume name N  their volume, 0 to 200 percent
local function voice_player(part)
   part = string.lower(part or "")
   if part == "" or not gct_voice_players then
      return nil
   end
   for _, p in ipairs(gct_voice_players()) do
      if string.sub(string.lower(p.name), 1, string.len(part)) == part then
         return p
      end
   end
   return nil
end

local function voice_command(text)
   if not GCT_VoiceEnabled then
      return false
   end
   local _, _, cmd, rest = string.find(text, "^/(%a+)%s*(.*)$")
   cmd = cmd and string.lower(cmd)
   if cmd == "voice" then
      if rest == "on" or rest == "off" then
         GCT_VoiceSetEnabled(rest == "on")
      end
      gct_chat_note(GCT_VoiceEnabled() and ("Voice chat is on: hold " .. GCT_VoiceKey() .. " to talk.") or
                    "Voice chat is off (/voice on turns it back on).")
      return true
   elseif cmd == "mute" or cmd == "unmute" or cmd == "volume" then
      local name, number = rest, nil
      if cmd == "volume" then
         local _, _, n, v = string.find(rest, "^(.-)%s+(%d+)%%?$")
         name, number = n, tonumber(v)
      end
      local p = voice_player(name)
      if not p then
         gct_chat_note("No player whose name starts with \"" .. ui.safe_text(name or "", 20) .. "\".")
         return true
      end
      local v = (cmd == "mute" and 0) or (cmd == "unmute" and 100) or math.max(0, math.min(200, number or 100))
      GCT_VoiceSetVolume(p.id, v)
      gct_chat_note(p.name .. ": " .. ((v == 0) and "muted" or ("volume " .. v .. "%")))
      return true
   end
   return false
end

-- This machine's line.
function gct_chat_send(text)
   text = clean(text)
   if not text then
      return false
   end
   if string.sub(text, 1, 1) == "/" and voice_command(text) then
      return true -- a voice command: for this machine only
   end
   if GCT_NetIsHost() then
      if not rate_ok(GCT_NetSelf()) then
         return false
      end
      host_post(GCT_NetSelf(), text)
      return true
   end
   local host = gct_chat_host and gct_chat_host()
   if not host then
      return false
   end
   GCT_GcSend(host, { kind = "chat_say", text = text })
   return true
end

local prev_message = gct_on_gc_message
function gct_on_gc_message(from, m)
   if type(m) == "table" and m.kind == "chat_say" then
      -- Host: a player's line. The sender is the connection it came on.
      if GCT_NetIsHost() then
         local text = clean(m.text)
         if text and rate_ok(from) then
            host_post(from, text)
         end
      end
      return
   elseif type(m) == "table" and m.kind == "chat" then
      -- Player: a line from the host (players are connected only to it).
      if not GCT_NetIsHost() then
         local text = clean(m.text)
         if text then
            add_line(type(m.name) == "string" and m.name or "?", text)
         end
      end
      return
   end
   if prev_message then
      return prev_message(from, m)
   end
end

-- A new game starts with an empty chat.
for _, fname in ipairs({ "GCT_NetHost", "GCT_NetJoin" }) do
   local f = _G[fname]
   if type(f) == "function" and not _G["gct_chat_" .. fname] then
      _G["gct_chat_" .. fname] = f
      _G[fname] = function(a, b, c)
         local ok = f(a, b, c)
         if ok and not GCT_KeepGet("chat_keep") then
            GCT_KeepSet("chat_log", nil)
            shown_at = {}
            dirty = true
         end
         GCT_KeepSet("chat_keep", nil)
         return ok
      end
   end
end


-- ---- On screen, like the battle chat ------------------------------------------------
-- A few text lines added to each screen where chat works (only the top screen
-- draws, so each has its own). Galaxy screens: top left. Waiting room: under
-- the player list. (The galaxy map only: the troop and bonus screens are
-- built later by the game, see kScreens.)

-- Only screens that already exist in the game (AddIFScreen done when this
-- runs). The troop and bonus screens are built the first time they open;
-- adding lines to them before that closed the game.
local kScreens = {
   { name = "ifs_freeform_fleet", x = 0.06, y = 0.205 },
   { name = "gct_mp_room", x = 0.05, y = 0.53, hint = true },
}
local overlays = {} -- screen name -> { lines = { IFText... }, text = { last strings } }

local function add_overlay(entry)
   local screen = _G[entry.name]
   if type(screen) ~= "table" or screen.gct_chat then
      return
   end
   local box = NewIFContainer({ ScreenRelativeX = entry.x, ScreenRelativeY = entry.y })
   local o = { lines = {}, text = {}, hint = entry.hint }
   for i = 1, kShow + 1 do
      local t = NewIFText({ font = "gamefont_small", textw = 560, texth = 22, x = 0, y = (i - 1) * 22,
                            halign = "left", valign = "top", nocreatebackground = 1, string = "" })
      box["l" .. i] = t
      o.lines[i] = t
      o.text[i] = ""
   end
   screen.gct_chat = box
   AddIFObjContainer(box, entry.name .. ".gct_chat")
   overlays[entry.name] = o
end

for i = 1, table.getn(kScreens) do
   add_overlay(kScreens[i])
end

local function chat_allowed()
   return (GCT_NetIsHost() or (gct_chat_host and gct_chat_host())) and
          not (gct_battle_starting and gct_battle_starting()) and true or false
end

-- A line too long for one row goes on over the next rows (Phase 10: long
-- lines, like the captain note or a join message, were cut off at the
-- row's edge), broken between words.
local kRowChars = 68
local function wrap(text, rows)
   while string.len(text) > kRowChars do
      local cut = kRowChars
      for i = kRowChars, math.floor(kRowChars / 2), -1 do
         if string.sub(text, i, i) == " " then
            cut = i
            break
         end
      end
      table.insert(rows, string.sub(text, 1, cut))
      text = "    " .. string.gsub(string.sub(text, cut + 1), "^ +", "")
   end
   table.insert(rows, text)
end

-- What the lines say now (the newest rows, kShow at most).
local function wanted()
   local l = lines()
   local rows = {}
   local n = table.getn(l)
   local first = math.max(1, n - kShow + 1)
   for i = first, n do
      local recent_enough = shown_at[i] and ticks - shown_at[i] < kShowTicks
      if typing or recent_enough then
         wrap(l[i].name .. ": " .. l[i].text, rows)
      end
   end
   if typing then
      wrap("Say: " .. typing .. "_", rows)
   end
   local out = {}
   for i = math.max(1, table.getn(rows) - kShow + 1), table.getn(rows) do
      table.insert(out, rows[i])
   end
   return out
end

local function draw()
   local want = wanted()
   for name, o in pairs(overlays) do
      local hint = o.hint and not typing and chat_allowed() and "(T to chat)" or ""
      for i = 1, kShow + 1 do
         local s = want[i] or ""
         if s == "" and i == table.getn(want) + 1 then
            s = hint
         end
         if s ~= o.text[i] then
            o.text[i] = s
            IFText_fnSetUString(o.lines[i], ScriptCB_tounicode(s))
         end
      end
   end
   dirty = false
end

local function stop_typing()
   typing = nil
   dirty = true
end

local function finish_typing()
   if sent_tick == ticks then
      return -- Enter arrived as both a key and an accept
   end
   sent_tick = ticks
   if typing and clean(typing) then
      gct_chat_send(typing)
   end
   stop_typing()
end

-- Keys while typing (the game hands typed characters to Input_KeyDown).
local function type_key(key)
   if key == 10 or key == 13 then
      finish_typing()
   elseif key == 27 then
      stop_typing()
   elseif key == 8 then
      if string.len(typing) > 0 then
         typing = string.sub(typing, 1, string.len(typing) - 1)
      end
   elseif key >= 32 and key <= 126 and string.len(typing) < kMaxText then
      typing = typing .. string.char(key)
   end
   dirty = true
end

-- Every input on these screens goes to the chat while typing; T starts it.
for i = 1, table.getn(kScreens) do
   local name = kScreens[i].name
   local screen = _G[name]
   if type(screen) == "table" and not screen.gct_chat_inputs then
      screen.gct_chat_inputs = true
      local inputs = {}
      for k, f in pairs(screen) do
         if type(f) == "function" and string.sub(k, 1, 6) == "Input_" then
            inputs[k] = f
         end
      end
      local key_down = inputs.Input_KeyDown
      inputs.Input_KeyDown = nil
      screen.Input_KeyDown = function(this, key, a, b)
         if typing then
            type_key(key)
            return
         end
         if (key == kKeyT or key == kKeyt) and chat_allowed() then
            typing = ""
            dirty = true
            return
         end
         if key_down then
            return key_down(this, key, a, b)
         end
      end
      for k, f in pairs(inputs) do
         local original, input = f, k
         screen[input] = function(this, a, b, c)
            if typing then
               if input == "Input_Back" then
                  stop_typing()
               elseif input == "Input_Accept" then
                  finish_typing()
               end
               return
            end
            return original(this, a, b, c)
         end
      end
   end
end

local prev_frame = gct_on_frame
function gct_on_frame()
   if prev_frame then
      prev_frame()
   end
   ticks = ticks + 1
   if typing and not chat_allowed() then
      stop_typing() -- a battle is starting, or the connection went
   end
   -- A line timing out also changes what shows.
   local l = lines()
   local first = math.max(1, table.getn(l) - kShow + 1)
   for i = first, table.getn(l) do
      if shown_at[i] and ticks - shown_at[i] == kShowTicks then
         dirty = true
      end
   end
   if dirty then
      draw()
   end
end

GCT_Log("chat: ready (T to chat on the galaxy and in the waiting room)")
