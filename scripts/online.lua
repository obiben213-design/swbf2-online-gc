-- ===========================================================================
-- online.lua: the online Galactic Conquest menus (Phase 7), run after
-- shell.lua in every shell Lua environment.
--
-- An "Online Galactic Conquest" button on the Galactic Conquest page
-- (Single Player) opens the hub: host a game, or join a friend's. Hosting goes through one
-- settings screen (mode, privacy, players, AFK time) to the waiting room,
-- where players gather (and in versus pick a side) until the host starts and
-- picks the galaxy on the game's own Galactic Conquest screen. Players can
-- still drop in after that, as before.
--
-- Every screen is built the way the stock screens are (NewIFShellScreen,
-- AddVerticalButtons, AddIFScreen). The game creates a screen's elements in
-- AddIFScreen, so the new button is created on its own with AddIFObjContainer
-- under "ifs_sp_gc_main.buttons" and added to that page's layout, so the
-- stock ShowHideVerticalButtons places it with the others.
--
-- This is Lua 5.0: no # operator (use table.getn), varargs come in `arg`.
-- ===========================================================================

local function U(s)
   return ScriptCB_tounicode(s)
end

local function log(s)
   GCT_Log("online: " .. s)
end

-- Text from another player, made safe to show: printable ASCII, short.
local function safe_text(s, max)
   if type(s) ~= "string" then
      return "?"
   end
   s = string.gsub(s, "[^%w%s%p]", "?")
   if string.len(s) > (max or 24) then
      s = string.sub(s, 1, max or 24)
   end
   return s
end

local function needed(names)
   for i = 1, table.getn(names) do
      if _G[names[i]] == nil then
         log("not available here (" .. names[i] .. " missing); the online menus are off")
         return false
      end
   end
   return true
end

if not needed({ "NewIFShellScreen", "NewIFContainer", "NewIFText", "AddVerticalButtons",
                "ShowHideVerticalButtons", "AddIFScreen", "AddIFObjContainer", "ScriptCB_tounicode",
                "RoundIFButtonLabel_fnSetUString", "IFText_fnSetUString", "SetCurButton" }) then
   return
end

-- The host's settings for this session (read by shell.lua).
-- Fixed lists and labels, kept in one table: Lua 5.0 allows only 100 locals
-- in a file's main body.
local K = {}

K.kModes = { "coop", "versus" }
K.kModeNames = { coop = "Co-op", versus = "Versus" }
K.kPrivacy = { "friends", "public", "code" }
K.kPrivacyNames = { friends = "Friends only", public = "Public", code = "Join code only" }
K.kAfk = { 120, 180, 300, 600 }
K.kTimer = { 0, 1, 2, 3, 5, 10 } -- turn time limit in minutes (0: off), as in Alpha5k's MPGC

local function settings()
   local s = GCT_KeepGet("host_settings")
   if type(s) ~= "table" then
      s = { mode = "coop", privacy = "friends", players = 4, afk = 180 }
   end
   return s
end

-- Joins a game, first forgetting anything kept from an earlier one (a
-- player who used to host it kept that game's turn, seats and sides, and a
-- rejoin then mixed them in).
function gct_join_lobby(lobby)
   if gct_clear_online_state and not GCT_NetIsHost() then
      gct_clear_online_state("joining a game")
   end
   return GCT_NetJoin(lobby)
end

local function next_in(list, value, back)
   local n = table.getn(list)
   for i = 1, n do
      if list[i] == value then
         if back then
            return list[math.mod(i + n - 2, n) + 1]
         end
         return list[math.mod(i, n) + 1]
      end
   end
   return list[1]
end

-- ---- Building screens ---------------------------------------------------------

local function new_layout(title, buttons)
   local list = {}
   for i = 1, table.getn(buttons) do
      list[i] = { tag = buttons[i], string = "common.ok" }
   end
   -- A label's width is fixed when its button is built (from this width).
   return { xWidth = 520, width = 520, xSpacing = 10, ySpacing = 5, font = gMenuButtonFont,
            buttonlist = list, title = title }
end

local function set_label(screen, tag, text)
   local b = screen.buttons[tag]
   if b then
      RoundIFButtonLabel_fnSetUString(b, U(text))
   end
end

local function set_title(screen, text)
   if screen.buttons._titlebar_ then
      IFText_fnSetUString(screen.buttons._titlebar_, U(text))
   end
end

-- Shows the buttons that are not hidden. The highlight stays where it is
-- (a screen redrawn once a second, or after a setting changed, used to jump
-- back to its first button), except when the screen opens (`fresh`).
local function relayout(screen, layout, fresh)
   local keep = screen.CurButton
   local first = ShowHideVerticalButtons(screen.buttons, layout)
   local b = not fresh and keep and type(screen.buttons) == "table" and screen.buttons[keep]
   if fresh then
      screen.CurButton = first or keep
   elseif keep == nil then
      -- The mouse is on no button (the game clears the selection as the
      -- mouse moves off one). A refresh keeps it that way: picking the first
      -- button again made a click anywhere on the screen press that button
      -- (the voice screen's on/off button flipped on every click).
      screen.CurButton = nil
   elseif type(b) == "table" and b.hidden then
      screen.CurButton = first or keep -- that button went away
   else
      -- Kept, also when it is not one of these buttons: the Back button at
      -- the bottom is "_back". A refresh moved that onto the first button,
      -- so clicking Back on the voice screen turned voice chat on or off.
      screen.CurButton = keep
   end
   SetCurButton(screen.CurButton)
end

local function enter_screen(this, bFwd, layout)
   if gIFShellScreenTemplate_fnEnter then
      gIFShellScreenTemplate_fnEnter(this, bFwd)
   end
   relayout(this, layout, true)
end

local function accept_ok(this)
   -- A list page (the Remaster mod's Galactic Conquest page) acts on its
   -- entries itself and leaves the default to last, as that mod's own page
   -- does: the default takes a click on a list entry and would stop here.
   local is_list = type(this) == "table" and type(this.buttons) ~= "table" and type(this.datalist) == "table"
   if not is_list and gShellScreen_fnDefaultInputAccept and gShellScreen_fnDefaultInputAccept(this) then
      return false
   end
   if ifelm_shellscreen_fnPlaySound then
      ifelm_shellscreen_fnPlaySound(this.acceptSound)
   end
   return true
end

local function push(screen)
   if ifs_movietrans_PushScreen then
      ifs_movietrans_PushScreen(screen)
   else
      ScriptCB_PushScreen(screen.ScreenName)
   end
end

-- A screen like the stock multiplayer ones, plus `lines` text lines above the
-- buttons (the waiting room's player list, a status line).
local function make_screen(name, layout, lines, handlers, buttons_y, columns)
   local t = {
      nologo = 1,
      bg_texture = "iface_bgmeta_space",
      movieIntro = nil,
      movieBackground = nil,
      buttons = NewIFContainer({ ScreenRelativeX = 0.5, ScreenRelativeY = buttons_y or 0.62 }),
   }
   if lines and lines > 0 then
      t.lines = NewIFContainer({ ScreenRelativeX = 0.5, ScreenRelativeY = 0.1 })
      for i = 1, lines do
         t.lines["l" .. i] = NewIFText({ font = "gamefont_small", textw = 520, texth = 22, x = -260,
                                         y = (i - 1) * 24, halign = "left", valign = "top",
                                         nocreatebackground = 1, string = "" })
         -- Extra columns on each line (the waiting room's Side and Ping).
         for j, c in ipairs(columns or {}) do
            t.lines["l" .. i .. "c" .. j] = NewIFText({ font = "gamefont_small", textw = c.w, texth = 22,
                                                       x = c.x, y = (i - 1) * 24, halign = c.align or "left",
                                                       valign = "top", nocreatebackground = 1, string = "" })
         end
      end
   end
   for k, v in pairs(handlers) do
      t[k] = v
   end
   if t.fnBuild then
      t.fnBuild(t) -- more elements, made with the screen
   end
   local screen = NewIFShellScreen(t)
   screen.CurButton = AddVerticalButtons(screen.buttons, layout)
   AddIFScreen(screen, name)
   return screen
end

local function set_line(screen, i, text, column, color)
   local l = screen.lines and screen.lines["l" .. i .. (column and ("c" .. column) or "")]
   if l then
      IFText_fnSetUString(l, U(text or ""))
      if IFObj_fnSetColor then
         color = color or { 255, 255, 255 }
         IFObj_fnSetColor(l, color[1], color[2], color[3])
      end
   end
end

-- A host on another mod version: its galaxy is not loaded here.
if type(gct_apply_galaxy) == "function" and not gct_apply_galaxy_unchecked then
   gct_apply_galaxy_unchecked = gct_apply_galaxy
   gct_apply_galaxy = function(state, in_place)
      if gct_version_blocked then
         GCT_Log("online: ignored a galaxy from a host on another mod version")
         return
      end
      return gct_apply_galaxy_unchecked(state, in_place)
   end
end

-- The screen helpers, for chat.lua (it runs after this file).
gct_ui = { U = U, log = log, safe_text = safe_text, new_layout = new_layout, set_label = set_label,
           set_title = set_title, relayout = relayout, enter_screen = enter_screen, accept_ok = accept_ok,
           push = push, make_screen = make_screen, set_line = set_line }

-- ---- State ----------------------------------------------------------------------

-- The waiting room: the host's list of players and their sides, as last sent.
gct_room = gct_room or nil      -- player: the host's latest room message
local room_host                 -- player: the host's ID
local room_started              -- host: Start was pressed (the galaxy is being picked)
local room_note = ""            -- a status line for the room
local room_closed               -- player: the host closed the connection (keep its note)
local connect_wait = 0          -- player: seconds spent connecting

local function hosting()
   return GCT_NetIsHost() and true or false
end

local function room_players_host()
   local s = settings()
   local seats = GCT_KeepGet("seats") or { GCT_NetSelf() }
   local picks = GCT_KeepGet("team_picks") or {}
   local list = {}
   local have_self = false
   for i = 1, table.getn(seats) do
      have_self = have_self or seats[i] == GCT_NetSelf()
   end
   if not have_self then
      table.insert(seats, 1, GCT_NetSelf())
   end
   for i = 1, table.getn(seats) do
      local id = seats[i]
      local side = "host"
      if s.mode == "versus" and id ~= GCT_NetSelf() then
         side = picks[id] or "other"
      end
      local ping = (id ~= GCT_NetSelf() and GCT_NetPing) and GCT_NetPing(id) or nil
      table.insert(list, { id = id, name = GCT_NetName(id), side = side, ping = ping })
   end
   return list
end

-- ---- Screens ----------------------------------------------------------------------

local hub_layout = new_layout("ifs.meta.title", { "rejoin", "find", "browse", "code", "friend", "host", "voice" })
local opts_layout = new_layout("ifs.meta.title", { "mode", "privacy", "afk", "timer", "difficulty", "rules", "open" })
-- Co-op difficulties (shell.lua, gct_battle_rules, has what each does).
-- Button labels stay short: one too long for its button (0.9.92, "Difficulty:
-- Last Stand (one planet, ...)") crashed the game. What each does is on the
-- line above the buttons.
K.kDifficulties = { "normal", "hard", "commando", "laststand", "custom" }
K.kDifficultyNames = { normal = "Normal", hard = "Hard", commando = "Commando", laststand = "Last Stand",
                       custom = "Custom" }
K.kDifficultyInfo = { normal = "The maps' own tickets and units.",
                      hard = "Enemy (AI): +75 tickets, 24 units in the field.",
                      commando = "Enemy (AI): +150 tickets, 32 units in the field.",
                      laststand = "You start with one planet. Enemy (AI) as Commando.",
                      custom = "You set each side's tickets and units (Custom rules)." }
K.kMaxPlayers = 64
local room_layout = new_layout("ifs.meta.title", { "start", "advanced", "side", "voice", "leave" })
K.kFriendButtons = 8
local friend_tags = {}
for i = 1, K.kFriendButtons do
   friend_tags[i] = "f" .. i
end
table.insert(friend_tags, "refresh")
local friends_layout = new_layout("ifs.meta.title", friend_tags)

local friend_list = {}

gct_mp_room = nil
gct_mp_opts = nil
gct_mp_friends = nil

-- The waiting room, laid out like the game's own multiplayer lobby (as in
-- Alpha5k's MPGC): the game's settings, then one row per player with their
-- side and ping. Line 1 is the game, line 2 its rules (and join code),
-- line 3 the column titles, lines 4 to 10 the players, line 11 a note.
K.kRoomRows = 7
K.kSideColor = { host = { 120, 180, 255 }, other = { 255, 120, 100 } }
K.kGrey = { 170, 170, 170 }

local function ping_color(ms)
   if ms < 100 then
      return { 120, 230, 120 }
   elseif ms < 200 then
      return { 240, 220, 100 }
   end
   return { 255, 110, 100 }
end

local function room_refresh(this)
   local s = settings()
   local host = hosting()
   local players, mode, started, info
   if host then
      players, mode, started = room_players_host(), s.mode, room_started
      info = { max = s.players, timer = s.timer, afk = s.afk }
   elseif type(gct_room) == "table" then
      players, mode, started = gct_room.players or {}, gct_room.mode, gct_room.started
      info = gct_room
   else
      players, mode, info = {}, nil, {}
   end
   local head
   if host then
      head = "Your game: " .. (K.kModeNames[s.mode] or s.mode) .. ", " .. (K.kPrivacyNames[s.privacy] or s.privacy)
   elseif mode then
      head = "Waiting for the host: " .. (K.kModeNames[mode] or "?")
   else
      head = "Joining..."
   end
   -- Co-op's difficulty (0.9.92), short: the name before its brackets.
   local diff = host and s.mode == "coop" and (s.difficulty or "normal") or (not host and info.difficulty)
   if diff and K.kDifficultyNames[diff] then
      head = head .. ", " .. string.gsub(K.kDifficultyNames[diff], " %(.*", "")
   end
   if mode then
      head = head .. ", " .. table.getn(players) .. (info.max and ("/" .. info.max) or "") .. " players"
   end
   set_line(this, 1, head)
   local rules = ""
   if mode then
      rules = "Turn time limit: " .. (((info.timer or 0) > 0) and (info.timer .. " min") or "off")
      if info.afk then
         rules = rules .. "    Idle limit: " .. math.floor(info.afk / 60) .. " min"
      end
   end
   local code = host and s.privacy == "code" and GCT_KeepGet("join_code")
   if code then
      rules = rules .. "    Join code: " .. string.sub(code, 1, 4) .. "-" .. string.sub(code, 5, 8)
   end
   set_line(this, 2, rules)
   -- Column titles, as the game's lobby list has them.
   local titles = mode and table.getn(players) > 0
   set_line(this, 3, titles and "Player" or "", nil, K.kGrey)
   set_line(this, 3, titles and "Side" or "", 1, K.kGrey)
   set_line(this, 3, titles and "Ping" or "", 2, K.kGrey)
   local n = table.getn(players)
   -- Captains (0.9.93): the host, and in versus the first player on the
   -- other side; they make their side's galaxy moves.
   local other_captain
   for _, p in ipairs(players) do
      if mode == "versus" and p.side ~= "host" and not other_captain then
         other_captain = p.id
      end
   end
   for i = 1, K.kRoomRows do
      local p = players[i]
      local name, side, ping, side_color, ping_col = "", "", "", nil, nil
      if i == K.kRoomRows and n > K.kRoomRows then
         name = "and " .. (n - K.kRoomRows + 1) .. " more"
      elseif p then
         name = safe_text(p.name, 24) .. ((i == 1) and "  (host, captain)" or
                                          ((p.id == other_captain) and "  (captain)" or ""))
         if mode == "versus" then
            side = (p.side == "host") and "Host's side" or "Other side"
            side_color = K.kSideColor[p.side] or K.kSideColor.other
         else
            side = "Co-op"
         end
         if i == 1 and not host then
            ping = "host"
            ping_col = K.kGrey
         elseif i == 1 then
            ping = "-"
         elseif type(p.ping) == "number" then
            ping = p.ping .. " ms"
            ping_col = ping_color(p.ping)
         else
            ping = "..."
         end
         if p.id == GCT_NetSelf() and i > 1 and not host then
            name = name .. "  (you)"
         end
      end
      set_line(this, i + 3, name)
      set_line(this, i + 3, side, 1, side_color)
      set_line(this, i + 3, ping, 2, ping_col)
   end
   local note = room_note
   if started and not host then
      note = "The host is picking the galaxy..."
   end
   set_line(this, 11, note)
   -- Buttons: Start for the host; a side switch for versus players.
   this.buttons.start.hidden = not host
   if this.buttons.advanced then
      this.buttons.advanced.hidden = not host or not gct_mp_adv -- the galaxy setup (galaxy.lua)
   end
   this.buttons.side.hidden = host or mode ~= "versus"
   set_label(this, "start", "Start")
   set_label(this, "advanced", "Advanced")
   set_label(this, "side", "Switch side")
   set_label(this, "voice", "Voice chat")
   set_label(this, "leave", "Leave")
   set_title(this, host and "Waiting room (you are hosting)" or "Waiting room")
   relayout(this, room_layout)
end

local function leave_room()
   GCT_NetLeave()
   if gct_clear_online_state then gct_clear_online_state("left the waiting room") end
   gct_room = nil
   room_host = nil
   room_started = nil
   room_note = ""
   log("left the online game")
end

-- The host this player is connected to (chat.lua).
function gct_chat_host()
   local t = GCT_KeepGet("turn")
   return room_host or (t and type(t.seats) == "table" and t.seats[1]) or nil
end

local function open_room()
   if gct_mp_room then
      push(gct_mp_room)
   end
end

gct_mp_room = make_screen("gct_mp_room", room_layout, 11, {
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, room_layout)
      this.next_send = 0
      room_refresh(this)
   end,
   Update = function(this, fDt)
      if gIFShellScreenTemplate_fnUpdate then
         gIFShellScreenTemplate_fnUpdate(this, fDt)
      end
      this.next_send = (this.next_send or 0) - (fDt or 0)
      if this.next_send > 0 then
         return
      end
      this.next_send = 1
      if hosting() then
         local s = settings()
         local msg = { kind = "room", mode = s.mode, started = room_started and true or nil,
                       players = room_players_host(), max = s.players, timer = s.timer, afk = s.afk,
                       difficulty = (s.mode == "coop") and (s.difficulty or "normal") or nil }
         for _, p in ipairs(msg.players) do
            if p.id ~= GCT_NetSelf() then
               GCT_GcSend(p.id, msg)
            end
         end
      elseif not GCT_NetIsHost() and not room_host and not gct_room and not room_closed then
         room_note = "Connecting to the host..."
         connect_wait = connect_wait + 1
         if connect_wait > 15 then
            -- Nobody answered: the game has closed (or the lobby is gone).
            log("could not reach that game; giving up")
            GCT_NetLeave()
            room_closed = true
            room_note = "Could not reach that game (it may have closed)."
            if GCT_NetRememberGame then
               GCT_NetRememberGame()
            end
         end
      end
      room_refresh(this)
   end,
   Input_Accept = function(this)
      if not accept_ok(this) then
         return
      end
      if this.CurButton == "advanced" and hosting() and gct_mp_adv then
         push(gct_mp_adv)
      elseif this.CurButton == "start" and hosting() then
         room_started = true
         log("the host starts: picking the galaxy")
         if gct_galaxy_start_check then
            gct_galaxy_start_check() -- tells the host who is missing the setup's maps
         end
         if ifs_sp_gc_main and ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_sp_gc_main") then
            -- Back to the page the online menus came from, showing only the
            -- galaxies (the page does not refresh its buttons on the way back).
            if gct_gc_page_refresh then
               ifs_sp_gc_main.CurButton = "1"
               gct_gc_page_refresh(ifs_sp_gc_main)
            end
            ScriptCB_PopScreen("ifs_sp_gc_main")
         elseif ifs_sp_gc_main then
            push(ifs_sp_gc_main)
         else
            room_note = "Open Galactic Conquest from the single player menu to start."
         end
      elseif this.CurButton == "side" and room_host then
         local mine = "other"
         if type(gct_room) == "table" then
            for _, p in ipairs(gct_room.players or {}) do
               if p.id == GCT_NetSelf() then
                  mine = p.side
               end
            end
         end
         GCT_GcSend(room_host, { kind = "room_side", side = (mine == "host") and "other" or "host" })
      elseif this.CurButton == "voice" then
         push(gct_mp_voice)
      elseif this.CurButton == "leave" then
         leave_room()
         ScriptCB_PopScreen("gct_mp_online") -- back to the hub
      end
   end,
   Input_Back = function(this)
      leave_room()
      ScriptCB_PopScreen("gct_mp_online")
   end,
}, 0.78, -- below the player list and the chat lines
{ { x = 30, w = 140 }, { x = 170, w = 90, align = "right" } }) -- the Side and Ping columns

local opts_from_find -- the settings were opened by Find Match finding nothing


local function opts_refresh(this)
   local s = settings()
   set_label(this, "mode", "Mode: " .. (K.kModeNames[s.mode] or s.mode))
   set_label(this, "privacy", "Who can join: " .. (K.kPrivacyNames[s.privacy] or s.privacy))
   if this.prow then
      -- The player count is a slider (2 to 64) below the buttons.
      local slider = this.prow.slider
      slider.thumbposn = (s.players - 2) / (K.kMaxPlayers - 2)
      HSlider_MoveThumb(slider)
      IFText_fnSetUString(this.prow.name, U("Players: " .. s.players))
   end
   set_label(this, "afk", "Idle time before passing the turn: " .. math.floor(s.afk / 60) .. " min")
   set_label(this, "timer", "Turn time limit: " .. (((s.timer or 0) > 0) and (s.timer .. " min") or "Off"))
   -- Difficulty: co-op only. Custom rules: versus, or co-op set to Custom
   -- (the difficulties have their own rules, so none to change then).
   local diff = s.difficulty or "normal"
   this.buttons.difficulty.hidden = s.mode ~= "coop"
   set_label(this, "difficulty", "Difficulty: " .. (K.kDifficultyNames[diff] or diff))
   this.buttons.rules.hidden = not (s.mode == "versus" or diff == "custom")
   set_label(this, "rules", "Custom rules: " .. gct_rules_summary(s.rules))
   set_line(this, 1, (s.mode == "coop") and (K.kDifficultyInfo[diff] or "") or
                     "Versus: Custom rules set each side's tickets and units.")
   set_label(this, "open", "Open the game")
   set_title(this, opts_from_find and "No open game found: host one" or "Host online Galactic Conquest")
   relayout(this, opts_layout)
end

-- Host settings: one setting a step back (-1) or on (1); with no setting
-- picked, the player count (2 to 64). The others go round.
function gct_opts_step(this, dir)
   local s = settings()
   if this.CurButton == nil and this.prow then
      s.players = math.max(2, math.min(K.kMaxPlayers, (s.players or 4) + dir))
   elseif this.CurButton == "mode" then
      s.mode = next_in(K.kModes, s.mode, dir < 0)
   elseif this.CurButton == "privacy" then
      s.privacy = next_in(K.kPrivacy, s.privacy, dir < 0)
   elseif this.CurButton == "afk" then
      s.afk = next_in(K.kAfk, s.afk, dir < 0)
   elseif this.CurButton == "timer" then
      s.timer = next_in(K.kTimer, s.timer or 0, dir < 0)
   elseif this.CurButton == "difficulty" then
      s.difficulty = next_in(K.kDifficulties, s.difficulty or "normal", dir < 0)
   else
      return
   end
   GCT_KeepSet("host_settings", s) -- settings() is a copy: keep the change
   if ScriptCB_SndPlaySound then
      ScriptCB_SndPlaySound("shell_menu_enter")
   end
   opts_refresh(this)
end

gct_mp_opts = make_screen("gct_mp_opts", opts_layout, 1, {
   -- The player count: a slider below the buttons (when this game's
   -- scripts have sliders; a button otherwise would need the old layout).
   fnBuild = function(t)
      if not (NewHSlider and HSlider_MoveThumb) then
         return
      end
      t.prow = NewIFContainer({ ScreenRelativeX = 0.5, ScreenRelativeY = 0.84 })
      t.prow.name = NewIFText({ font = "gamefont_small", textw = 200, texth = 22, x = -270, y = -11,
                                halign = "left", valign = "vcenter", nocreatebackground = 1, string = "" })
      t.prow.slider = NewHSlider({ x = 50, y = 0, width = 300, height = 20,
                                   texturebg = "slider_sound", texturefg = "slider_fg" })
      t.prow.slider.tag = "players"
   end,
   -- Left and right change the highlighted setting, like the game's own
   -- option sliders (Accept still steps it forward).
   Input_GeneralLeft = function(this)
      gct_opts_step(this, -1)
   end,
   Input_GeneralRight = function(this)
      gct_opts_step(this, 1)
   end,
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, opts_layout)
      opts_refresh(this)
   end,
   Input_Accept = function(this)
      local s = settings()
      -- The player slider: a click or drag on it (this comes every frame
      -- while held, so dragging follows the mouse).
      if this.prow and gMouseOverHorz == this.prow.slider and this.prow.slider.fHitX then
         local v = 2 + math.floor(this.prow.slider.fHitX * (K.kMaxPlayers - 2) + 0.5)
         s.players = math.max(2, math.min(K.kMaxPlayers, v))
         GCT_KeepSet("host_settings", s)
         opts_refresh(this)
         return
      end
      if not accept_ok(this) then
         return
      end
      if this.CurButton == "mode" then
         s.mode = next_in(K.kModes, s.mode)
      elseif this.CurButton == "privacy" then
         s.privacy = next_in(K.kPrivacy, s.privacy)
      elseif this.CurButton == "afk" then
         s.afk = next_in(K.kAfk, s.afk)
      elseif this.CurButton == "timer" then
         s.timer = next_in(K.kTimer, s.timer or 0)
      elseif this.CurButton == "difficulty" then
         s.difficulty = next_in(K.kDifficulties, s.difficulty or "normal")
      elseif this.CurButton == "rules" then
         push(gct_mp_rules)
         return
      elseif this.CurButton == "open" then
         -- Opened from Find Match and public: other players' Find Match can
         -- join it (and two such games become one).
         s.fm = (opts_from_find and s.privacy == "public") and true or nil
         s.unlisted = nil
         opts_from_find = nil
         GCT_KeepSet("takeover_from", nil)
         GCT_KeepSet("takeover_root", nil)
         GCT_KeepSet("host_settings", s)
         GCT_KeepSet("teams", nil)      -- a new game: no sides from an old one
         GCT_KeepSet("team_picks", nil)
         GCT_KeepSet("last_stand_done", nil)
         room_started = nil
         room_note = ""
         GCT_KeepSet("join_code", (s.privacy == "code" and GCT_NetMakeCode) and GCT_NetMakeCode() or nil)
         gct_published = {}
         if GCT_NetHost(s.privacy, s.players) then
            log("hosting: " .. s.mode .. ", " .. s.privacy .. ", up to " .. s.players .. " players; " ..
                ((s.mode == "coop" and (s.difficulty or "normal") ~= "custom") and ("difficulty " .. (s.difficulty or "normal"))
                 or ("custom rules: " .. gct_rules_summary(s.rules))))
            if GCT_NetRememberGame and GCT_NetLobbyId() ~= "" then
               GCT_NetRememberGame(GCT_NetLobbyId(), safe_text(GCT_NetName(GCT_NetSelf()), 24), GCT_KeepGet("join_code"))
            end
            open_room()
         else
            log("could not host (see the Net: lines)")
            set_title(this, "Could not open the game (see gct.log)")
         end
         return
      end
      GCT_KeepSet("host_settings", s)
      opts_refresh(this)
   end,
   Input_Back = function(this)
      opts_from_find = nil
      ScriptCB_PopScreen()
   end,
}, 0.52) -- higher than the other screens: up to seven buttons above the player slider

-- ---- Custom rules (0.9.92) ---------------------------------------------------
-- Each side's tickets and units in the field, as sliders (all the way left:
-- the map's own). "Your side" is the host's; in co-op the other side is the
-- AI's. The host applies them in battles (shell.lua, gct_battle_rules).
K.kRuleRows = {
   { id = "own_t", name = "Your tickets", tickets = true },
   { id = "other_t", name = "Their tickets", tickets = true },
   { id = "own_u", name = "Your units in the field" },
   { id = "other_u", name = "Their units in the field" },
}
K.kTicketsMax, K.kUnitsMax = 1500, 75 -- 75 a side, as the game's XL battles (Phase 10; was 48)

-- The tickets that suit a number of units in the field (Phase 10): the
-- game's own battles have 150 tickets for 32 units, so about 4.7 tickets a
-- unit, to the nearest 25 (75 units: 350).
function gct_rule_tickets_for(units)
   return math.max(50, math.min(K.kTicketsMax, math.floor(units * 150 / 32 / 25 + 0.5) * 25))
end

-- A slider's 0..1 as a value: the first 3% is "the map's own" (0).
function gct_rule_value(row, x)
   if x < 0.03 then
      return 0
   end
   x = (x - 0.03) / 0.97
   if row.tickets then
      return 50 + math.floor(x * (K.kTicketsMax - 50) / 25 + 0.5) * 25
   end
   return 4 + math.floor(x * (K.kUnitsMax - 4) + 0.5)
end

function gct_rule_pos(row, v)
   if not v or v <= 0 then
      return 0
   end
   if row.tickets then
      return 0.03 + 0.97 * (v - 50) / (K.kTicketsMax - 50)
   end
   return 0.03 + 0.97 * (v - 4) / (K.kUnitsMax - 4)
end

function gct_rules_summary(r)
   if type(r) ~= "table" then
      return "the maps' own"
   end
   if (tonumber(r.own_t) or 0) <= 0 and (tonumber(r.other_t) or 0) <= 0 and (tonumber(r.own_u) or 0) <= 0 and
      (tonumber(r.other_u) or 0) <= 0 then
      return "the maps' own"
   end
   return "changed" -- short: the button has little room (see kDifficultyNames)
end

K.rules_layout = new_layout("ifs.meta.title", { "reset", "done" })

function gct_rules_refresh(this)
   local s = settings()
   local r = s.rules or {}
   local coop = s.mode == "coop"
   for i, row in ipairs(K.kRuleRows) do
      local w = this["rrow" .. i]
      if w then
         local v = tonumber(r[row.id]) or 0
         w.slider.thumbposn = gct_rule_pos(row, v)
         HSlider_MoveThumb(w.slider)
         local name = row.name
         if coop then
            name = string.gsub(name, "Their", "Enemy")
         end
         IFText_fnSetUString(w.name, U(name .. ": " .. ((v > 0) and tostring(v) or "map's own")))
      end
   end
   set_label(this, "reset", "All back to the maps' own")
   set_label(this, "done", "Done")
   set_title(this, "Custom rules")
   relayout(this, K.rules_layout)
end

function gct_rules_set(this, i, v)
   local s = settings()
   s.rules = s.rules or {}
   s.rules[K.kRuleRows[i].id] = v
   -- A side's units moved: its tickets go to the number that suits them
   -- (Phase 10); the host can move the tickets from there.
   local id = K.kRuleRows[i].id
   if v and v > 0 and (id == "own_u" or id == "other_u") then
      s.rules[string.sub(id, 1, -2) .. "t"] = gct_rule_tickets_for(v)
   end
   GCT_KeepSet("host_settings", s)
   this.rsel = i
   gct_rules_refresh(this)
end

gct_mp_rules = make_screen("gct_mp_rules", K.rules_layout, 0, {
   fnBuild = function(t)
      if not (NewHSlider and HSlider_MoveThumb) then
         return
      end
      -- Only the containers themselves go in the screen's table: the game
      -- makes every table in it into an interface element, and a plain list
      -- of them (0.9.92's t.rrows) became text with no font, which crashed
      -- the game when the screen was drawn.
      for i = 1, table.getn(K.kRuleRows) do
         local w = NewIFContainer({ ScreenRelativeX = 0.5, ScreenRelativeY = 0.22 + (i - 1) * 0.09 })
         w.name = NewIFText({ font = "gamefont_small", textw = 300, texth = 22, x = -330, y = -11,
                              halign = "left", valign = "vcenter", nocreatebackground = 1, string = "" })
         w.slider = NewHSlider({ x = 120, y = 0, width = 260, height = 20,
                                 texturebg = "slider_sound", texturefg = "slider_fg" })
         w.slider.tag = "rule" .. i
         t["rrow" .. i] = w
      end
   end,
   -- Left and right change the last slider used, one step at a time.
   Input_GeneralLeft = function(this)
      gct_rules_step(this, -1)
   end,
   Input_GeneralRight = function(this)
      gct_rules_step(this, 1)
   end,
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, K.rules_layout)
      this.rsel = this.rsel or 1
      gct_rules_refresh(this)
   end,
   Input_Accept = function(this)
      -- A click or drag on a slider (this comes every frame while held).
      for i = 1, table.getn(K.kRuleRows) do
         local w = this["rrow" .. i]
         if w and gMouseOverHorz == w.slider and w.slider.fHitX then
            gct_rules_set(this, i, gct_rule_value(K.kRuleRows[i], w.slider.fHitX))
            return
         end
      end
      if not accept_ok(this) then
         return
      end
      if this.CurButton == "reset" then
         local s = settings()
         s.rules = nil
         GCT_KeepSet("host_settings", s)
         gct_rules_refresh(this)
      elseif this.CurButton == "done" then
         ScriptCB_PopScreen()
      end
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
}, 0.72)

function gct_rules_step(this, dir)
   local i = this.rsel or 1
   local row = K.kRuleRows[i]
   local v = tonumber((settings().rules or {})[row.id]) or 0
   local step, lo, hi = 1, 4, K.kUnitsMax
   if row.tickets then
      step, lo, hi = 25, 50, K.kTicketsMax
   end
   if v <= 0 then
      v = (dir > 0) and lo or 0
   else
      v = v + dir * step
      if v < lo then
         v = 0
      end
   end
   gct_rules_set(this, i, math.min(hi, v))
end

local function friends_refresh(this)
   friend_list = GCT_NetFriendGames and GCT_NetFriendGames() or {}
   for i = 1, K.kFriendButtons do
      local f = friend_list[i]
      this.buttons["f" .. i].hidden = not f
      if f then
         set_label(this, "f" .. i, safe_text(f.name, 20))
      end
   end
   set_label(this, "refresh", "Refresh")
   set_title(this, table.getn(friend_list) > 0 and "Join a friend's game" or "No friends are hosting right now")
   relayout(this, friends_layout)
end

gct_mp_friends = make_screen("gct_mp_friends", friends_layout, 0, {
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, friends_layout)
      friends_refresh(this)
   end,
   Input_Accept = function(this)
      if not accept_ok(this) then
         return
      end
      if this.CurButton == "refresh" then
         friends_refresh(this)
         return
      end
      local i = tonumber(string.sub(this.CurButton or "", 2))
      local f = i and friend_list[i]
      if f and type(f.lobby) == "string" then
         gct_room = nil
         room_host = nil
         room_closed = nil
         connect_wait = 0
         room_note = "Connecting to " .. safe_text(f.name, 20) .. "..."
         if gct_join_lobby(f.lobby) then
            log("joining " .. safe_text(f.name, 20))
            open_room()
         else
            set_title(this, "Could not join (see gct.log)")
         end
      end
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
})

-- ---- Finding games: browser, Find Match, join code ---------------------------------
-- Public games publish gct_ values in their Steam lobby (see the frame code
-- below); searches only ever see games of the same mod protocol (the native
-- search adds that filter). A code-only game is public to Steam but not
-- listed: only its code's hash is published, and the host checks the code
-- itself when a player joins.

K.kEras = { "any", "cw", "gcw" }
K.kEraNames = { any = "Any", cw = "Clone Wars", gcw = "Galactic Civil War" }
K.kFindModes = { "any", "coop", "versus" }

-- Joins a found game and opens the waiting room; `code` is sent to the host
-- once connected (code-only games).
local join_code_pending
local join_code_sent
local function join_found(lobby, label, code)
   gct_version_blocked = nil
   gct_room = nil
   room_host = nil
   room_closed = nil
   connect_wait = 0
   join_code_sent = nil
   join_code_pending = code
   room_note = "Connecting to " .. safe_text(label, 24) .. "..."
   if gct_join_lobby(lobby) then
      log("joining " .. safe_text(label, 24))
      open_room()
      return true
   end
   return false
end

-- A found game: open, and (if given) of this mode and era.
local function fits(g, mode, era)
   if type(g) ~= "table" or type(g.lobby) ~= "string" then
      return false
   end
   if (g.max or 0) > 0 and (g.members or 0) >= g.max then
      return false -- full
   end
   if mode and mode ~= "any" and g.mode ~= mode then
      return false
   end
   if era and era ~= "any" and g.era and g.era ~= "" and g.era ~= "any" and g.era ~= era then
      return false
   end
   return true
end

-- Lobby details for the browser: the galaxy's turn, the two sides, how it is
-- won and the difficulty. Adapted from Alpha5k's MPGC host summary
-- (FC-Plugins, MIT). The victory text is caught as the galaxy is set up and
-- kept, as the setters do not run again when the galaxy reopens after a battle.
local lobby_info = {}

function lobby_info.wrap_victory()

-- Alpha5k's Multiplayer GC (Fusion Cutter's MPGC) can be installed too. The
-- two never share a game: everything here acts only in this mod's own online
-- games (a Steam session of this mod), and MPGC acts only in its own.
if type(ScriptCB_UpdateMPMetagame) == "function" then
   log("Fusion Cutter's Multiplayer GC (MPGC) is installed too; this mod only acts in its own online games")
end
   local m = ifs_freeform_main
   if type(m) ~= "table" or m.gct_victory_wrapped then
      return
   end
   m.gct_victory_wrapped = true
   local setters = {
      { name = "SetVictoryPlanetLimit", key = "ifs.meta.custom.victory_total", planets = true },
      { name = "SetVictoryBaseCapture", key = "ifs.meta.custom.victory_base" },
      { name = "SetVictoryTurnLimit", key = "ifs.meta.custom.victory_turns_val", default = 10 },
      { name = "SetVictoryResourceLimit", key = "ifs.meta.custom.victory_credits_val", default = 1000 },
   }
   for _, setter in ipairs(setters) do
      local original, key, default, planets = m[setter.name], setter.key, setter.default, setter.planets
      if type(original) == "function" then
         m[setter.name] = function(this, a, b, c, d)
            local r1, r2, r3 = original(this, a, b, c, d)
            local text
            if default and ScriptCB_usprintf then
               text = ScriptCB_ununicode(ScriptCB_usprintf(key, ScriptCB_tounicode(tostring(a or default))))
            elseif planets and a then
               text = "Capture " .. tostring(a) .. " planets"
            else
               text = ScriptCB_ununicode(ScriptCB_getlocalizestr(key))
            end
            -- Turn and credit limits call the planet one first; the last one set is the goal.
            GCT_KeepSet("gc_victory", safe_text(text, 48))
            return r1, r2, r3
         end
      end
   end
end
lobby_info.wrap_victory()

-- The details while a galaxy is open (empty strings before one is).
function lobby_info.values(playing)
   local m = ifs_freeform_main
   local prefs = ScriptCB_GetNetGameDefaults and ScriptCB_GetNetGameDefaults()
   local diff = { "ifs.difficulty.easy", "ifs.difficulty.medium", "ifs.difficulty.hard" }
   local out = { gct_turn = "", gct_sides = "", gct_win = "", gct_diff = "" }
   if type(prefs) == "table" and diff[prefs.iDifficulty] then
      out.gct_diff = safe_text(ScriptCB_ununicode(ScriptCB_getlocalizestr(diff[prefs.iDifficulty])), 16)
   end
   if playing and type(m) == "table" and type(m.teamCode) == "table" and m.teamCode[1] and m.teamCode[2] then
      local names = {}
      for team = 1, 2 do
         names[team] = ScriptCB_ununicode(ScriptCB_getlocalizestr("common.sides." .. m.teamCode[team] .. ".name"))
      end
      out.gct_sides = safe_text(names[1] .. " vs " .. names[2], 48)
      out.gct_turn = type(m.turnNumber) == "number" and tostring(m.turnNumber) or ""
      out.gct_win = GCT_KeepGet("gc_victory") or ""
   end
   return out
end

-- One line for the browser title when a game is highlighted.
function lobby_info.describe(g)
   local parts = {}
   if g.turn and g.turn ~= "" then
      table.insert(parts, "Turn " .. g.turn)
   end
   for _, k in ipairs({ "sides", "win", "diff" }) do
      local v = g[k]
      if v and v ~= "" then
         if k == "win" then
            v = string.gsub(v, "^[Vv]ictory:?%s*", "") -- the title is short; the goal speaks for itself
         end
         table.insert(parts, v)
      end
   end
   -- About 52 characters fit in the browser's title bar: whole details, in
   -- order, as long as they fit (no word cut in half).
   local text = ""
   for _, part in ipairs(parts) do
      local longer = (text == "") and part or (text .. ", " .. part)
      if string.len(longer) <= 52 then
         text = longer
      end
   end
   return text ~= "" and safe_text(text, 52) or nil
end

local function game_label(g)
   local era = K.kEraNames[g.era or ""] or "era not picked yet"
   local playing = ""
   if g.state == "playing" then
      playing = (g.turn and g.turn ~= "") and (", turn " .. g.turn) or ", playing"
   end
   return safe_text(g.name, 18) .. "  -  " .. (K.kModeNames[g.mode or ""] or "?") .. ", " .. era .. ", " ..
          (g.members or 0) .. "/" .. (g.max or 0) .. playing
end

-- The browser: public games, refreshed on entering and on Refresh.
K.kBrowseRows = 8
local browse_tags = {}
for i = 1, K.kBrowseRows do
   browse_tags[i] = "g" .. i
end
table.insert(browse_tags, "refresh")
local browse_layout = new_layout("ifs.meta.title", browse_tags)
local browse_list = {}
local browse_searching

local function browse_show(this)
   for i = 1, K.kBrowseRows do
      local g = browse_list[i]
      this.buttons["g" .. i].hidden = not g
      if g then
         set_label(this, "g" .. i, game_label(g))
      end
   end
   set_label(this, "refresh", "Refresh")
   if browse_searching then
      set_title(this, "Looking for games...")
   elseif table.getn(browse_list) == 0 then
      set_title(this, "No open games right now")
   else
      set_title(this, "Open games")
   end
   relayout(this, browse_layout)
end

local function browse_search(this)
   browse_list = {}
   browse_searching = GCT_NetFindLobbies and GCT_NetFindLobbies("gct_listed", "1") and true or nil
   browse_show(this)
end

gct_mp_browse = make_screen("gct_mp_browse", browse_layout, 0, {
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, browse_layout)
      browse_search(this)
   end,
   Update = function(this, fDt)
      if gIFShellScreenTemplate_fnUpdate then
         gIFShellScreenTemplate_fnUpdate(this, fDt)
      end
      -- The highlighted game's details (turn, sides, goal, difficulty) as the title.
      if not browse_searching and this.CurButton ~= this.gct_described then
         this.gct_described = this.CurButton
         local i = tonumber(string.sub(this.CurButton or "", 2))
         local text = i and string.sub(this.CurButton, 1, 1) == "g" and browse_list[i] and
                      lobby_info.describe(browse_list[i])
         if text then
            set_title(this, text)
         elseif table.getn(browse_list) > 0 then
            set_title(this, "Open games")
         end
      end
      if browse_searching then
         local found = GCT_NetLobbyResults()
         if found then
            browse_searching = nil
            browse_list = {}
            for _, g in ipairs(found) do
               if fits(g) and table.getn(browse_list) < K.kBrowseRows then
                  table.insert(browse_list, g)
               end
            end
            browse_show(this)
         end
      end
   end,
   Input_Accept = function(this)
      if not accept_ok(this) then
         return
      end
      if this.CurButton == "refresh" then
         browse_search(this)
         return
      end
      local i = tonumber(string.sub(this.CurButton or "", 2))
      local g = i and browse_list[i]
      if g and not join_found(g.lobby, g.name or "the host") then
         set_title(this, "Could not join (see gct.log)")
      end
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
})

-- Find Match: joins the first open public game that fits the filters (each
-- "Any" to begin with); with none, hosts a public game and waits for one.
local find_layout = new_layout("ifs.meta.title", { "mode", "era", "go" })
local find_state -- nil, "searching"

local function find_settings()
   local f = GCT_KeepGet("find_filters")
   if type(f) ~= "table" then
      f = { mode = "any", era = "any" }
   end
   return f
end

local function find_refresh(this, note)
   local f = find_settings()
   set_label(this, "mode", "Mode: " .. (f.mode == "any" and "Any" or K.kModeNames[f.mode]))
   set_label(this, "era", "Era: " .. K.kEraNames[f.era])
   set_label(this, "go", find_state and "Searching..." or "Find Match")
   set_title(this, note or "Find Match")
   relayout(this, find_layout)
end

-- Nothing open: the host settings open (public, the mode filter's mode) so
-- the player picks how to host; see opts above.
local function find_host()
   local f = find_settings()
   local s = settings()
   if f.mode ~= "any" then
      s.mode = f.mode
   end
   s.privacy = "public"
   GCT_KeepSet("host_settings", s)
   opts_from_find = true
   log("Find Match: nothing open; offering to host")
   push(gct_mp_opts)
   return true
end

gct_mp_find = make_screen("gct_mp_find", find_layout, 0, {
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, find_layout)
      find_state = nil
      find_refresh(this)
   end,
   Update = function(this, fDt)
      if gIFShellScreenTemplate_fnUpdate then
         gIFShellScreenTemplate_fnUpdate(this, fDt)
      end
      if find_state ~= "searching" then
         return
      end
      local found = GCT_NetLobbyResults()
      if not found then
         return
      end
      find_state = nil
      local f = find_settings()
      local best
      for _, g in ipairs(found) do
         -- The fullest game that fits (so players gather in fewer games).
         if fits(g, f.mode, f.era) and (not best or (g.members or 0) > (best.members or 0)) then
            best = g
         end
      end
      if best then
         log("Find Match: joining " .. safe_text(best.name, 24))
         if not join_found(best.lobby, best.name or "the host") then
            find_refresh(this, "Could not join (see gct.log)")
         end
      elseif not find_host() then
         find_refresh(this, "Could not host (see gct.log)")
      end
   end,
   Input_Accept = function(this)
      if not accept_ok(this) then
         return
      end
      local f = find_settings()
      if this.CurButton == "mode" then
         f.mode = next_in(K.kFindModes, f.mode)
      elseif this.CurButton == "era" then
         f.era = next_in(K.kEras, f.era)
      elseif this.CurButton == "go" and not find_state then
         if GCT_NetFindLobbies and GCT_NetFindLobbies("gct_listed", "1") then
            find_state = "searching"
         else
            find_refresh(this, "Searching is not available (see gct.log)")
            return
         end
      end
      GCT_KeepSet("find_filters", f)
      find_refresh(this)
   end,
   Input_Back = function(this)
      find_state = nil
      ScriptCB_PopScreen()
   end,
})

-- Join with a code: type it (8 characters; case, spaces and dashes do not
-- matter), then the game with that code's hash is found and joined.
local code_layout = new_layout("ifs.meta.title", { "join" })
local code_state -- nil, "searching"
local code_typed = ""

local function code_refresh(this, note)
   set_label(this, "join", code_state and "Looking..." or "Join")
   set_title(this, note or "Type the join code, then Join")
   relayout(this, code_layout)
end

local function code_search(this)
   if code_state then
      return
   end
   local typed = (this.box and IFEditbox_fnGetString and IFEditbox_fnGetString(this.box)) or code_typed
   code_typed = typed or ""
   local clean = string.gsub(string.upper(code_typed), "[^%w]", "")
   if string.len(clean) ~= 8 then
      code_refresh(this, "A join code has 8 letters and numbers")
      return
   end
   if GCT_NetFindLobbies and GCT_NetFindLobbies("gct_code", GCT_NetCodeHash(clean)) then
      code_state = "searching"
      code_refresh(this)
   else
      code_refresh(this, "Searching is not available (see gct.log)")
   end
end

gct_mp_code = make_screen("gct_mp_code", code_layout, 0, {
   box = (NewEditbox and NewEditbox({ ScreenRelativeX = 0.5, ScreenRelativeY = 0.4, width = 300, height = 40,
                                      font = "gamefont_medium", MaxChars = 12, string = "" })) or nil,
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, code_layout)
      code_state = nil
      code_typed = ""
      if this.box and IFEditbox_fnSetString then
         IFEditbox_fnSetString(this.box, "")
         if IFEditbox_fnHilight then
            IFEditbox_fnHilight(this.box, 1)
         end
      end
      code_refresh(this)
   end,
   Update = function(this, fDt)
      if gIFShellScreenTemplate_fnUpdate then
         gIFShellScreenTemplate_fnUpdate(this, fDt)
      end
      if code_state ~= "searching" then
         return
      end
      local found = GCT_NetLobbyResults()
      if not found then
         return
      end
      code_state = nil
      local g = found[1]
      if g and fits(g) then
         if not join_found(g.lobby, g.name or "the host", code_typed) then
            code_refresh(this, "Could not join (see gct.log)")
         end
      else
         code_refresh(this, "No open game has that code")
      end
   end,
   -- Typing goes to the code box, the way the stock join-by-IP box works.
   Input_KeyDown = function(this, key)
      if key == 10 or key == 13 then
         code_search(this)
      elseif this.box and IFEditbox_fnAddChar then
         IFEditbox_fnAddChar(this.box, key)
      end
   end,
   Input_Accept = function(this)
      if not accept_ok(this) then
         return
      end
      if this.CurButton == "join" then
         code_search(this)
      end
   end,
   Input_Back = function(this)
      code_state = nil
      ScriptCB_PopScreen()
   end,
})

-- ---- Voice chat screen ---------------------------------------------------------------
-- Voice chat on or off on this machine, push to talk or always on, the
-- talk key (press the button, then the key), how voices fade with distance
-- in battles, and sliders like the game's own sound options (drag or click):
-- "All voices" (everyone, 0 to 200%), "My mic boost" (how loud everyone
-- else hears you, 50 to 400%), then one for each other player (0 to 200%,
-- all the way left mutes). Every slider has 100%, the normal level, in the
-- middle. Player volumes are saved per Steam account. The host can also
-- turn voice chat off for everyone in its game. The screen opens from the
-- online menus, the waiting room and the galaxy's pause menu (the battle's
-- pause menu has an on/off and an All voices button). The same can be done
-- with chat commands on the galaxy (chat.lua): /voice off, /mute name,
-- /volume name 50.

K.kVoiceRows = 10
K.voice_layout = new_layout("ifs.meta.title", { "toggle", "everyone", "mic", "key", "test", "soft", "fade" })
-- Up to seven buttons above the sliders: a little closer together than on
-- the other screens (0.9.81).
K.voice_layout.yHeight = 32
K.voice_layout.ySpacing = 0
-- The first rows are this machine's own sliders; the players come after.
-- Every slider has 100% (the normal level) in the middle: below it the
-- slider runs from lo to 100, above it from 100 to hi.
K.voice_own = {
   { id = "*all", name = "All voices", lo = 0, mid = 100, hi = 200 },
   { id = "*boost", name = "My mic boost", lo = 50, mid = 100, hi = 400 },
   -- 0.9.70, the mod's own microphone: how much background noise is
   -- removed, and (open mic) how loud you must be before it sends: all the
   -- way left is automatic (the speech detector decides).
   { id = "*noise", name = "Noise suppression", lo = 0, mid = 50, hi = 100, own_mic = true,
     fmt = function(v) return (v <= 0) and "off" or (v .. "%") end },
   { id = "*sense", name = "Mic sensitivity", lo = -85, mid = -50, hi = -20, own_mic = true, open_mic = true,
     fmt = function(v) return (v <= -85) and "auto" or (v .. " dB") end },
}

-- Where on a slider (0 to 1) a value goes, and the value at a place on it.
function K.voice_pos(row, v)
   local mid = row.mid or (row.lo + row.hi) / 2
   if v <= mid then
      return 0.5 * (v - row.lo) / (mid - row.lo)
   end
   return 0.5 + 0.5 * (v - mid) / (row.hi - mid)
end

function K.voice_value(row, pos)
   local mid = row.mid or (row.lo + row.hi) / 2
   local v
   if pos <= 0.5 then
      v = row.lo + (mid - row.lo) * pos * 2
   else
      v = mid + (row.hi - mid) * (pos - 0.5) * 2
   end
   return math.floor(v / 5 + 0.5) * 5 -- in steps of 5%
end
K.kVoiceRowY = 26 -- pixels between player rows

-- The other players in this game (host: its seats; player: the host's
-- waiting room list, or the galaxy's seats), as { id, name }.
function gct_voice_players()
   local ids = {}
   if hosting() then
      for _, p in ipairs(room_players_host()) do
         table.insert(ids, p.id)
      end
   elseif type(gct_room) == "table" and type(gct_room.players) == "table" then
      for _, p in ipairs(gct_room.players) do
         table.insert(ids, p.id)
      end
   end
   local t = GCT_KeepGet("turn")
   if table.getn(ids) == 0 and type(t) == "table" and type(t.seats) == "table" then
      ids = t.seats
   end
   local list = {}
   for _, id in ipairs(ids) do
      if type(id) == "string" and id ~= GCT_NetSelf() then
         table.insert(list, { id = id, name = safe_text(GCT_NetName(id), 20) })
      end
   end
   return list
end

-- Host: tells the players whether voice chat is off for everyone (sent when
-- the host changes it, and to each player as they join).
function gct_send_voice_rule(peer)
   if not (GCT_NetIsHost() and GCT_VoiceEveryoneOff) then
      return
   end
   local msg = { kind = "voice_rule", off = GCT_VoiceEveryoneOff() and true or false }
   if peer then
      GCT_GcSend(peer, msg)
      return
   end
   for _, p in ipairs(gct_voice_players()) do
      GCT_GcSend(p.id, msg)
   end
end

-- The player rows (a name, a slider, the percent), built with the screen.
local function voice_build_rows(t)
   if not (NewHSlider and HSlider_MoveThumb and HSlider_fnSetAlpha and IFObj_fnSetVis) then
      return -- no sliders in this game's scripts: the screen keeps only its on/off button
   end
   t.rows = NewIFContainer({ ScreenRelativeX = 0.5, ScreenRelativeY = 0.5 })
   for i = 1, K.kVoiceRows do
      local y = (i - 1) * K.kVoiceRowY
      t.rows["name" .. i] = NewIFText({ font = "gamefont_small", textw = 200, texth = 22, x = -270, y = y - 11,
                                        halign = "left", valign = "vcenter", nocreatebackground = 1, string = "" })
      local slider = NewHSlider({ x = 50, y = y, width = 200, height = 20,
                                  texturebg = "slider_sound", texturefg = "slider_fg" })
      slider.tag = "v" .. i
      t.rows["slider" .. i] = slider
      t.rows["pct" .. i] = NewIFText({ font = "gamefont_small", textw = 80, texth = 22, x = 185, y = y - 11,
                                       halign = "left", valign = "vcenter", nocreatebackground = 1, string = "" })
   end
end

local function voice_refresh(this)
   local on = GCT_VoiceEnabled()
   local host_off = GCT_VoiceEveryoneOff and GCT_VoiceEveryoneOff()
   set_label(this, "toggle", "Voice chat: " .. (on and "On" or "Off"))
   -- The host can turn voice chat off for everyone in its game.
   this.buttons.everyone.hidden = not (GCT_VoiceSetEveryoneOff and GCT_NetIsHost() and GCT_NetActive and GCT_NetActive())
   set_label(this, "everyone", "Voice chat for everyone in this game: " .. (host_off and "Off" or "On"))
   on = on and not host_off
   local open_mic = GCT_VoiceOpenMic and GCT_VoiceOpenMic()
   local listening = GCT_VoiceListening and GCT_VoiceListening()
   this.buttons.mic.hidden = not (on and GCT_VoiceOpenMic)
   this.buttons.key.hidden = not (on and GCT_VoiceListenKey) or open_mic
   set_label(this, "mic", "Microphone: " .. (open_mic and "Always on" or "Push to talk"))
   set_label(this, "key", listening and "Talk key: press a key...  (click or Esc cancels)" or ("Talk key: " .. GCT_VoiceKey()))
   this.buttons.fade.hidden = not (on and GCT_VoiceFade)
   -- Test my mic: your own voice played back to you, exactly as the others
   -- would hear it (nothing is sent meanwhile). Off each time the screen opens.
   local own_test = false -- Lua 5.0: no select()
   if GCT_VoiceMicTest and GCT_VoiceMicLevel then
      local _, _, _, own = GCT_VoiceMicLevel()
      own_test = own
   end
   this.buttons.test.hidden = not (on and own_test)
   this.buttons.soft.hidden = not (on and GCT_VoiceSoftHighs)
   if GCT_VoiceSoftHighs then
      set_label(this, "soft", "Softer highs (for earbuds): " .. (GCT_VoiceSoftHighs() and "On" or "Off"))
   end
   set_label(this, "test", "Test my mic: " .. ((GCT_VoiceMicTest and GCT_VoiceMicTest() > 0) and "On (you hear yourself)" or "Off"))
   if GCT_VoiceFade then
      set_label(this, "fade", "Fade with distance: " .. (GCT_VoiceFade() == "clear" and "Clear" or "Realistic"))
   end
   local players = gct_voice_players()
   -- This machine's own sliders first (when this version has them), then
   -- one per player.
   local list = {}
   local level, sending, speech, own_mic
   if GCT_VoiceMicLevel then
      level, sending, speech, own_mic = GCT_VoiceMicLevel()
   end
   if GCT_VoiceMaster and GCT_VoiceMicBoost then
      for _, own in ipairs(K.voice_own) do
         if (not own.own_mic or (own_mic and GCT_VoiceNoise)) and (not own.open_mic or open_mic) then
            table.insert(list, own)
         end
      end
   end
   for _, p in ipairs(players) do
      table.insert(list, { id = p.id, name = p.name, lo = 0, mid = 100, hi = 200 })
   end
   this.voice_ids = {}
   this.voice_rows = {}
   for i = 1, (this.rows and K.kVoiceRows or 0) do
      local p = on and list[i]
      local rows = this.rows
      IFObj_fnSetVis(rows["name" .. i], p and true or false)
      IFObj_fnSetVis(rows["slider" .. i], p and true or false)
      IFObj_fnSetVis(rows["pct" .. i], p and true or false)
      if p then
         this.voice_ids["v" .. i] = p.id
         this.voice_rows["v" .. i] = p
         local v
         if p.id == "*all" then
            v = GCT_VoiceMaster()
         elseif p.id == "*boost" then
            v = GCT_VoiceMicBoost()
         elseif p.id == "*noise" then
            v = GCT_VoiceNoise()
         elseif p.id == "*sense" then
            v = GCT_VoiceSense()
         else
            v = GCT_VoiceVolume(p.id)
         end
         IFText_fnSetUString(rows["name" .. i], U(p.name))
         -- Green while they talk (your own boost row: while you talk).
         local talking = (p.id == "*boost" and GCT_VoiceTalking(GCT_NetSelf())) or
                         (string.sub(p.id, 1, 1) ~= "*" and GCT_VoiceTalking(p.id))
         if talking then
            IFObj_fnSetColor(rows["name" .. i], 120, 230, 120)
         elseif string.sub(p.id, 1, 1) == "*" then
            IFObj_fnSetColor(rows["name" .. i], 200, 200, 140)
         else
            IFObj_fnSetColor(rows["name" .. i], 255, 255, 255)
         end
         IFText_fnSetUString(rows["pct" .. i], U(p.fmt and p.fmt(v) or ((v <= 0) and "muted" or (v .. "%"))))
         local slider = rows["slider" .. i]
         slider.thumbposn = K.voice_pos(p, v)
         HSlider_MoveThumb(slider)
         HSlider_fnSetAlpha(slider, (gMouseOverHorz == slider) and 1.0 or 0.5)
      end
   end
   local first
   if host_off then
      first = GCT_NetIsHost() and "Voice chat is off for everyone in your game." or
              "The host turned voice chat off for everyone in this game."
   elseif not on then
      first = "Voice chat is off: nobody hears you, and you hear nobody."
   elseif listening then
      first = "Press the key (or mouse button 3, 4 or 5) to talk with."
   elseif GCT_VoiceKeyClash and GCT_VoiceKeyClash() then
      first = "The game uses " .. GCT_VoiceKey() .. " too: pick another talk key."
   elseif open_mic and own_mic then
      first = "Your microphone is always on: it sends only while it hears you talk."
   elseif open_mic then
      first = "Your microphone is always on (Steam sends only when you speak)."
   else
      first = "Hold " .. GCT_VoiceKey() .. " to talk. In battles, players near you hear you."
   end
   set_line(this, 1, first)
   -- The microphone's level (the mod's own microphone), to set the
   -- sensitivity by: what it hears now, and whether that is going out.
   local second = (on and table.getn(players) == 0) and "Other players show here once you are in a game." or ""
   if on and own_mic and level then
      local db = math.floor(level + 0.5)
      second = "Your mic: " .. ((db <= -100) and "silent" or (db .. " dB")) ..
               (sending and ((GCT_VoiceMicTest and GCT_VoiceMicTest() > 0) and ", playing back to you" or ", sending")
                        or (speech and ", hears speech" or ""))
   end
   set_line(this, 2, second)
   set_title(this, "Voice chat")
   relayout(this, K.voice_layout)
end

-- Sets the volume of the player whose slider the mouse is on, from where
-- it is on the slider (or a step left or right with the arrow keys).
local function voice_slide(this, step)
   local slider = gMouseOverHorz
   local row = slider and this.voice_rows and this.voice_rows[slider.tag]
   if not row then
      return false
   end
   local id = row.id
   local get, set = GCT_VoiceVolume, GCT_VoiceSetVolume
   if id == "*all" then
      get, set = function() return GCT_VoiceMaster() end, function(_, v) GCT_VoiceSetMaster(v) end
   elseif id == "*boost" then
      get, set = function() return GCT_VoiceMicBoost() end, function(_, v) GCT_VoiceSetMicBoost(v) end
   elseif id == "*noise" then
      get, set = function() return GCT_VoiceNoise() end, function(_, v) GCT_VoiceSetNoise(v) end
   elseif id == "*sense" then
      get, set = function() return GCT_VoiceSense() end, function(_, v) GCT_VoiceSetSense(v) end
   end
   local v
   if step then
      v = get(id) + step
   elseif slider.fHitX then
      v = K.voice_value(row, slider.fHitX)
   else
      return false
   end
   set(id, math.max(row.lo, math.min(row.hi, v)))
   voice_refresh(this)
   return true
end

gct_mp_voice = make_screen("gct_mp_voice", K.voice_layout, 2, {
   fnBuild = voice_build_rows,
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, K.voice_layout)
      if GCT_VoiceListenKey then
         GCT_VoiceListenKey(false)
      end
      if GCT_VoiceSetMicTest then
         GCT_VoiceSetMicTest(0) -- the mic test starts off
      end
      this.next_refresh = 0
      voice_refresh(this)
   end,
   Update = function(this, fDt)
      if gIFShellScreenTemplate_fnUpdate then
         gIFShellScreenTemplate_fnUpdate(this, fDt)
      end
      this.next_refresh = (this.next_refresh or 0) - (fDt or 0)
      if this.listening and not GCT_VoiceListening() then
         this.next_refresh = 0 -- the new key is in: show it now
      end
      this.listening = GCT_VoiceListening and GCT_VoiceListening()
      if this.next_refresh <= 0 then
         this.next_refresh = 0.25 -- shows who is talking
         voice_refresh(this)
      end
   end,
   Input_GeneralLeft = function(this)
      voice_slide(this, -5)
   end,
   Input_GeneralRight = function(this)
      voice_slide(this, 5)
   end,
   Input_Accept = function(this)
      if GCT_VoiceListening and GCT_VoiceListening() then
         if this.CurButton == "key" and not gMouseOverHorz then
            GCT_VoiceListenKey(false) -- clicking the button again cancels
            voice_refresh(this)
         end
         return -- waiting for the talk key
      end
      -- Held down on a slider, this comes every frame: the thumb follows.
      if voice_slide(this) then
         return
      end
      -- A held mouse button repeats this every frame, which flipped the
      -- on/off buttons back and forth while held (0.9.62). A button acts on
      -- the press only: a repeat within 0.2 s of the last one is ignored.
      local t = GCT_Clock and GCT_Clock() or 0
      local held = this.accept_t and t - this.accept_t < 0.2
      this.accept_t = t
      if held then
         return
      end
      if not accept_ok(this) then
         return
      end
      if this.CurButton == "toggle" then
         GCT_VoiceSetEnabled(not GCT_VoiceEnabled())
      elseif this.CurButton == "everyone" and GCT_NetIsHost() and GCT_VoiceSetEveryoneOff then
         GCT_VoiceSetEveryoneOff(not GCT_VoiceEveryoneOff())
         gct_send_voice_rule()
      elseif this.CurButton == "mic" then
         GCT_VoiceSetOpenMic(not GCT_VoiceOpenMic())
      elseif this.CurButton == "key" then
         GCT_VoiceListenKey(true)
         log("voice screen: waiting for a talk key")
      elseif this.CurButton == "soft" and GCT_VoiceSetSoftHighs then
         GCT_VoiceSetSoftHighs(not GCT_VoiceSoftHighs())
      elseif this.CurButton == "test" and GCT_VoiceSetMicTest then
         GCT_VoiceSetMicTest((GCT_VoiceMicTest() > 0) and 0 or 100)
      elseif this.CurButton == "fade" and GCT_VoiceSetFade then
         GCT_VoiceSetFade(GCT_VoiceFade() == "clear" and "realistic" or "clear")
      end
      voice_refresh(this)
   end,
   Input_Back = function(this)
      if GCT_VoiceListening and GCT_VoiceListening() then
         GCT_VoiceListenKey(false) -- Esc only cancels the key
         log("voice screen: Esc cancelled the talk key")
         voice_refresh(this)
         return
      end
      log("voice screen: closed")
      if GCT_VoiceSetMicTest then
         GCT_VoiceSetMicTest(0)
      end
      ScriptCB_PopScreen()
   end,
}, 0.27) -- higher than the other screens: up to six buttons above the sliders

gct_mp_online = make_screen("gct_mp_online", hub_layout, 0, {
   Enter = function(this, bFwd)
      enter_screen(this, bFwd, hub_layout)
      -- The last game joined as a player (kept on disk, so after a crash too).
      local last = GCT_NetLastGame and GCT_NetLastGame()
      this.last_game = last
      this.buttons.rejoin.hidden = not last
      if last then
         if last.name ~= "" and last.name == safe_text(GCT_NetName(GCT_NetSelf()), 24) then
            set_label(this, "rejoin", "Rejoin your last game")
         else
            set_label(this, "rejoin", "Rejoin " .. safe_text(last.name ~= "" and last.name or "the host", 20) .. "'s game")
         end
      end
      set_label(this, "find", "Find Match")
      set_label(this, "browse", "Browse games")
      set_label(this, "code", "Join with a code")
      set_label(this, "friend", "Join a friend")
      set_label(this, "host", "Host a game")
      set_label(this, "voice", "Voice chat")
      this.buttons.voice.hidden = not GCT_VoiceEnabled
      set_title(this, "Online Galactic Conquest")
      relayout(this, hub_layout)
   end,
   Input_Accept = function(this)
      if not accept_ok(this) then
         return
      end
      if this.CurButton == "voice" then
         push(gct_mp_voice)
         return
      end
      if GCT_NetIsHost() or room_host then
         open_room() -- already in an online game
         return
      end
      if this.CurButton == "host" then
         push(gct_mp_opts)
      elseif this.CurButton == "friend" then
         push(gct_mp_friends)
      elseif this.CurButton == "browse" then
         push(gct_mp_browse)
      elseif this.CurButton == "find" then
         push(gct_mp_find)
      elseif this.CurButton == "code" then
         push(gct_mp_code)
      elseif this.CurButton == "rejoin" and this.last_game then
         local last = this.last_game
         log("rejoining " .. safe_text(last.name, 24) .. "'s game")
         set_title(this, "Looking for the game...")
         gct_online_rejoin(last)
      end
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
})

-- ---- Messages ---------------------------------------------------------------------

-- Host, code-only game: players who joined and have not given the code yet
-- (ID -> frames waited). They are disconnected after about 10 seconds.
local code_waiting = {}
local code_kicked = {} -- disconnected for the code (no "left" notice for them)

-- Content checks (one table, for the same 100-local limit).
local content = {}

-- What add-on content this machine's game has: the unofficial v1.3 patch,
-- the galaxies on the Galactic Conquest page, and the patch's battle modes.
-- A player whose game differs from the host's may be sent to a battle mode
-- or galaxy their game cannot load, so both are told.
function content.info()
   local uop = type(custom_GetGCButtonList) == "function"
   local gc = {}
   local layout = ifs_sp_gc_vbutton_layout
   if type(layout) == "table" and type(layout.buttonlist) == "table" then
      for i = 1, table.getn(layout.buttonlist) do
         local b = layout.buttonlist[i]
         if type(b) == "table" and type(b.tag) == "string" and string.sub(b.tag, 1, 4) ~= "gct_" then
            table.insert(gc, b.tag)
         end
      end
   end
   local modes = {}
   if type(custom_GetFreeformBattleModeList) == "function" then
      local ok, list = pcall(custom_GetFreeformBattleModeList)
      if ok and type(list) == "table" then
         for i = 1, table.getn(list) do
            if type(list[i]) == "table" and type(list[i].tag) == "string" then
               table.insert(modes, list[i].tag)
            end
         end
      end
   end
   -- Bonus cards are kept by their place in this list (the Remaster mod adds
   -- one at the front); a player whose list differs translates by name.
   local cards = {}
   if type(ifs_purchase_tech_table_freeform) == "table" then
      for i = 1, table.getn(ifs_purchase_tech_table_freeform) do
         local c = ifs_purchase_tech_table_freeform[i]
         table.insert(cards, type(c) == "table" and tostring(c.bonus or c.name or "?") or "?")
      end
   end
   local rema = type(swbf2Remaster_settingsManager) == "function"
   return { uop = uop, rema = rema, gc = safe_text(table.concat(gc, ","), 300),
            modes = safe_text(table.concat(modes, ","), 300), cards = safe_text(table.concat(cards, ","), 300) }
end

-- The differences between two content_info tables, as short lines.
function content.diff(host, mine)
   local lines = {}
   if host.uop ~= mine.uop then
      table.insert(lines, host.uop and "The host has the unofficial v1.3 patch; you do not."
                                    or "You have the unofficial v1.3 patch; the host does not.")
   end
   if host.rema ~= mine.rema then
      table.insert(lines, host.rema and "The host has the Remaster mod; you do not."
                                     or "You have the Remaster mod; the host does not.")
   end
   -- Bonus cards are matched by name, and online battles are always
   -- Conquest, so different cards or modes need no note.
   if host.gc ~= mine.gc then
      table.insert(lines, "Your Galactic Conquest galaxies differ from the host's.")
   end
   return lines
end

-- Content sent by another machine, made safe (no Lua from peers, bounded).
function content.from(m)
   local function text(v)
      return type(v) == "string" and safe_text(v, 300) or ""
   end
   return { uop = m.uop == true, rema = m.rema == true, gc = text(m.gc), modes = text(m.modes), cards = text(m.cards) }
end

function content.message(kind)
   local c = content.info()
   return { kind = kind, uop = c.uop, rema = c.rema, gc = c.gc, modes = c.modes, cards = c.cards }
end

local shell_on_message = gct_on_gc_message
function gct_on_gc_message(from, m)
   if type(m) == "table" and m.kind == "content" then
      -- Host: a player's add-on content, sent once as they join.
      if GCT_NetIsHost() then
         local lines = content.diff(content.info(), content.from(m))
         if table.getn(lines) > 0 then
            log(GCT_NetName(from) .. "'s game content differs from this one: " .. table.concat(lines, " "))
            if gct_chat_note then
               gct_chat_note(safe_text(GCT_NetName(from), 24) .. "'s mods differ from yours; this game's are used.")
            end
         end
         if table.getn(lines) > 0 or content.from(m).cards ~= content.info().cards then
            GCT_GcSend(from, content.message("content_diff"))
         end
      end
      return
   elseif type(m) == "table" and m.kind == "content_diff" then
      -- Player: the host's content, sent because it differs from this game's.
      if not GCT_NetIsHost() and from == room_host then
         local host = content.from(m)
         -- The host's card list, for matching bonus cards by name (gct_cards).
         local names = {}
         for name in string.gfind(host.cards, "[^,]+") do
            table.insert(names, name)
         end
         if table.getn(names) > 0 and host.cards ~= content.info().cards then
            GCT_KeepSet("host_cards", names)
            log("the host's bonus cards are numbered differently; matching them by name")
         end
         local lines = content.diff(host, content.info())
         for i = 1, table.getn(lines) do
            log(lines[i])
            if gct_chat_note then
               gct_chat_note(lines[i])
            end
         end
         if table.getn(lines) > 0 and gct_chat_note then
            gct_chat_note("The host's galaxy and bonus cards are used here.")
         end
      end
      return
   elseif type(m) == "table" and m.kind == "code" then
      if GCT_NetIsHost() and code_waiting[from] then
         code_waiting[from] = nil
         if type(m.code) == "string" and GCT_NetSameCode(m.code, GCT_KeepGet("join_code") or "") then
            log(GCT_NetName(from) .. " gave the right join code")
         else
            log(GCT_NetName(from) .. " gave a wrong join code; disconnected")
            code_kicked[from] = true
            GCT_NetKick(from)
         end
      end
      return
   elseif type(m) == "table" and m.kind == "room" then
      if not GCT_NetIsHost() and (room_host == nil or room_host == from) and type(m.players) == "table" then
         room_host = from
         local players = {}
         for i = 1, math.min(table.getn(m.players), 64) do
            local p = m.players[i]
            if type(p) == "table" and type(p.id) == "string" then
               local ping = (type(p.ping) == "number" and p.ping >= 0 and p.ping < 10000) and math.floor(p.ping) or nil
               if p.id == GCT_NetSelf() and GCT_NetPing then
                  ping = GCT_NetPing(from) -- this machine's own round trip to the host
               end
               table.insert(players, { id = p.id, name = safe_text(p.name, 24),
                                       side = (p.side == "host") and "host" or "other", ping = ping })
            end
         end
         local function small(v, lo, hi)
            return (type(v) == "number" and v >= lo and v <= hi) and math.floor(v) or nil
         end
         gct_room = { mode = (m.mode == "versus") and "versus" or "coop", started = m.started and true or nil,
                      players = players, max = small(m.max, 2, 64), timer = small(m.timer, 0, 10),
                      afk = small(m.afk, 10, 3600),
                      -- Only a known name (shown in the waiting room).
                      difficulty = K.kDifficultyNames[m.difficulty or ""] and m.difficulty or nil }
         room_note = ""
      end
      return
   elseif type(m) == "table" and m.kind == "voice_rule" then
      -- Player: the host's voice setting. A player is connected to the host
      -- alone, so this can only have come from the host.
      if not GCT_NetIsHost() and GCT_VoiceSetEveryoneOff then
         GCT_VoiceSetEveryoneOff(m.off == true)
      end
      return
   elseif type(m) == "table" and m.kind == "room_side" then
      -- Host: a player picks a side in the waiting room (versus, before the
      -- galaxy has started).
      if GCT_NetIsHost() and settings().mode == "versus" and not room_started and
         (m.side == "host" or m.side == "other") then
         local picks = GCT_KeepGet("team_picks") or {}
         picks[from] = m.side
         GCT_KeepSet("team_picks", picks)
         log(GCT_NetName(from) .. " picked the " .. (m.side == "host" and "host's" or "other") .. " side")
      end
      return
   end
   if shell_on_message then
      return shell_on_message(from, m)
   end
end

local shell_on_net = gct_on_net_event
local left_turn -- player: the turn state when the host left (seats, sides)
gct_version_kick = {} -- host: peers on another mod version -> frames until disconnected
function gct_on_net_event(kind, peer, text)
   -- Everyone in a game runs the same mod version: a different one can join
   -- battles the wrong way or read the galaxy differently. The version is the
   -- text of the "joined" event (from the mod's own handshake).
   if kind == "joined" and type(text) == "string" and string.find(text, "^%d+%.%d+") and
      text ~= GCT_Version() then
      local theirs = safe_text(text, 16)
      if GCT_NetIsHost() then
         log(GCT_NetName(peer) .. " has mod " .. theirs .. ", this game needs " .. GCT_Version() .. "; disconnecting")
         gct_version_kick[peer] = 20
         code_kicked[peer] = true -- no "left the game" notice for them
      else
         log("the host has mod " .. theirs .. ", this machine " .. GCT_Version() .. "; leaving")
         gct_version_blocked = true
         GCT_NetLeave()
         gct_room = nil
         room_host = nil
         room_closed = true
         room_note = "That game uses mod " .. theirs .. "; you have " .. GCT_Version() .. "."
         if ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("gct_mp_room") then
            ScriptCB_PopScreen("gct_mp_online")
         end
         gct_online_notice("That game uses mod version " .. theirs .. " and you have " .. GCT_Version() ..
                ". Everyone needs the same version (see the mod's GitHub releases).")
      end
      return
   end
   if not GCT_NetIsHost() and kind == "left" then
      left_turn = GCT_KeepGet("turn") -- the shell clears it below
   end
   if shell_on_net then
      shell_on_net(kind, peer, text)
   end
   if GCT_NetIsHost() and kind == "joined" and GCT_VoiceEveryoneOff and GCT_VoiceEveryoneOff() then
      gct_send_voice_rule(peer)
   end
   if GCT_NetIsHost() and kind == "joined" and settings().privacy == "code" and GCT_KeepGet("join_code") then
      code_waiting[peer] = 0
   elseif GCT_NetIsHost() and kind == "left" then
      local kicked = code_kicked[peer]
      code_waiting[peer] = nil
      code_kicked[peer] = nil
      if not kicked and gct_online_player_left then
         gct_online_player_left(peer, false)
      end
   elseif not GCT_NetIsHost() and kind == "joined" then
      room_host = peer
      room_note = "Connected. Waiting for the host..."
      if GCT_NetRememberGame and GCT_NetLobbyId() ~= "" then
         GCT_NetRememberGame(GCT_NetLobbyId(), safe_text(GCT_NetName(peer), 24), join_code_pending)
      end
      if join_code_pending then
         GCT_GcSend(peer, { kind = "code", code = join_code_pending })
         join_code_sent = true
         join_code_pending = nil
      end
      GCT_GcSend(peer, content.message("content")) -- after the code, which the host checks first
   elseif not GCT_NetIsHost() and kind == "left" and (peer == room_host or room_host == nil) then
      local wrong_code = join_code_sent and not gct_room
      room_note = wrong_code and "Wrong code, or the game closed." or "The host left the game."
      room_closed = true
      join_code_sent = nil
      gct_room = nil
      room_host = nil
      if gct_online_player_left then
         gct_online_player_left(peer, true, wrong_code)
      end
   end
end

-- ---- The button on the Galactic Conquest page ----------------------------------
-- The PC game's Galactic Conquest page (Single Player) is a list of buttons
-- like the stock console menus, so the new button goes at the end of it. (The
-- PC multiplayer screen is the tabbed server browser, with no button list.)

-- The host picking the galaxy (Start in the waiting room): the page shows
-- only the galaxies and Load (no online button). In versus it also offers the
-- game's own even splits (the two-player split-screen setups: each side with
-- about half the planets and a fleet at its capital), beside the stock ones
-- where the host's side starts ahead.
-- The host's side in an even split: the setup's first faction (Rebels,
-- Republic), its second (Empire, CIS), or chosen at random.
K.kEven = {
   gct_even_gcw = { short = "GCW", sides = { "Rebels", "Empire" }, start = "ifs_freeform_start_gcw" },
   gct_even_cw = { short = "CW", sides = { "Republic", "CIS" }, start = "ifs_freeform_start_cw" },
}
K.kSides = { "first", "second", "random" }
K.kSideNames = { first = "Rebels/Republic", second = "Empire/CIS", random = "random" }
K.kOwnButtons = { "gct_even_gcw", "gct_even_cw", "gct_even_side", "gct_online", "gct_advanced", "gct_room_back" }

local function even_side()
   local s = GCT_KeepGet("even_side")
   if s == "second" or s == "random" then
      return s
   end
   return "first"
end

-- The page's buttons are a fixed width: labels stay within about 24
-- characters, like the stock galaxy names.
local function even_label(tag)
   local e = K.kEven[tag]
   local side = even_side()
   local you = (side == "random") and "random" or e.sides[(side == "second") and 2 or 1]
   return e.short .. " even split: " .. you
end

local function choosing_galaxy()
   return room_started and GCT_NetIsHost() and true or false
end

-- Back to the waiting room from picking the galaxy (the game has not started:
-- the host can talk to the players, change the setup, and press Start again).
function K.room_back()
   room_started = nil
   log("the host went back to the waiting room")
   ScriptCB_PushScreen("gct_mp_online")
   ScriptCB_PushScreen("gct_mp_room")
end

-- The Remaster mod replaces the page's buttons with a scrolling list filled
-- from ifs_sp_gc_main.datalist ({tag, string} entries; a string that is not a
-- localization key is shown as written). On that page the mod's entries are
-- list entries, rebuilt whenever they change.
local function page_is_list(this)
   return type(this) == "table" and type(this.buttons) ~= "table" and type(this.datalist) == "table" and
          type(this.buttonlist) == "table"
end

local function own_label(tag)
   if K.kEven[tag] then
      return even_label(tag)
   elseif tag == "gct_even_side" then
      return "Side: " .. K.kSideNames[even_side()]
   elseif tag == "gct_room_back" then
      return "Back to the waiting room"
   elseif tag == "gct_advanced" then
      return "Advanced (galaxy setup)"
   end
   return "Online Galactic Conquest"
end

-- Remaster sizes the list to the screen (7 rows at 600 lines tall) and the
-- page cannot scroll it, so entries past the last row could not be reached.
-- The list gets more rows, made by its own row maker below the last one, and
-- moves up by half the added height to stay centred. Its scroll bar goes, as
-- every entry now shows.
local function grow_list(this, want)
   local bl = this.buttonlist
   local lay = bl.Layout
   if type(lay) ~= "table" or type(lay.CreateFn) ~= "function" or type(lay.showcount) ~= "number" or
      want <= lay.showcount or want > 16 or not AddIFObjContainer then
      return
   end
   local first, last
   for k, v in pairs(bl) do
      if type(k) == "number" and type(v) == "table" then
         first = (first and first < k) and first or k
         last = (last and last > k) and last or k
      end
   end
   local a, b = first and bl[last - 1], last and bl[last]
   if not (a and b and last - first + 1 == lay.showcount and type(a.y) == "number" and type(b.y) == "number") then
      log("the Galactic Conquest list is not as expected; it keeps " .. tostring(lay.showcount) .. " rows")
      return
   end
   local step = b.y - a.y
   local added = want - lay.showcount
   bl.gct_stock_last = bl.gct_stock_last or last -- the list's own last row
   bl.gct_step = step
   for i = 1, added do
      local row = lay.CreateFn({ x = 0, y = 0, width = lay.width, height = lay.yHeight, iIdx = last + i,
                                 listboxlayout = lay })
      row.x = b.x
      row.y = b.y + step * i
      row.bHotspot, row.fHotspotX, row.fHotspotW = b.bHotspot, b.fHotspotX, b.fHotspotW
      row.fHotspotY, row.fHotspotH = b.fHotspotY, b.fHotspotH
      bl[last + i] = row
      AddIFObjContainer(row, "ifs_sp_gc_main.buttonlist." .. (last + i))
   end
   lay.showcount = want
   lay.FirstShownIdx = 1
   if IFObj_fnSetPos and type(bl.y) == "number" then
      IFObj_fnSetPos(bl, bl.x, bl.y - step * added / 2)
   end
   if IFObj_fnSetVis then
      if bl.sliderbg then IFObj_fnSetVis(bl.sliderbg, nil) end
      if bl.sliderfg then IFObj_fnSetVis(bl.sliderfg, nil) end
   end
   log("the Galactic Conquest list has " .. want .. " rows (was " .. (want - added) .. ")")
end

-- Rows added to the list are drawn but the game's mouse test never finds
-- them (only rows made with the page take the mouse), so a click on one
-- pressed nothing (0.9.61: the Side row). After the game's own mouse
-- handling, when the mouse is on no row, the mod asks whether the mouse
-- would be on the list's own last row if it were that many rows higher;
-- if so, it is on that added row. The mouse is in screen pixels and the
-- rows in the page's own units, so the scale between them is learned from
-- the list's own rows the first time the mouse is on one.
K.kScales = { 1 } -- until learned, every likely scale is tried
function gct_added_row_mouse(screen, x, y)
   local bl = type(screen) == "table" and screen.buttonlist
   if type(bl) ~= "table" or not bl.gct_stock_last or not page_is_list(screen) or screen.CurButton or
      gMouseListBox or type(x) ~= "number" or type(y) ~= "number" or not IFObj_fnIsMouseOver then
      return
   end
   local lay = bl.Layout
   local last = bl.gct_stock_last
   local base = bl[last]
   if type(lay) ~= "table" or type(base) ~= "table" then
      return
   end
   for k = last + 1, lay.showcount do
      local row = bl[k]
      if type(row) == "table" and IFObj_fnGetVis and IFObj_fnGetVis(row) then
         local h = gScrnH or 600
         local scales = K.kScaleLearned and K.kScales or { 1, h / 600, h / 480, 600 / h, 480 / h }
         for _, scale in ipairs(scales) do
            if IFObj_fnIsMouseOver(base, x, y - (k - last) * bl.gct_step * scale) then
               local idx = (lay.FirstShownIdx or 1) + k - 1
               local item = screen.datalist[idx]
               if type(item) ~= "table" then
                  return
               end
               if lay.CursorIdx ~= idx then
                  lay.CursorIdx = idx
                  if ListManager_fnFillContents then
                     ListManager_fnFillContents(bl, screen.datalist, lay)
                  end
               end
               gMouseListBox = bl
               if row.button and SetCurButtonTable then
                  SetCurButtonTable(row.button)
               end
               screen.CurButton = item.tag
               return
            end
         end
      end
   end
end

-- Learns the scale (see above) while the mouse is on one of the list's own
-- rows: the row's height in pixels (found by moving the test up and down a
-- pixel at a time to its edges) over its height in the page's units.
function gct_learn_row_scale(screen, x, y)
   local bl = type(screen) == "table" and screen.buttonlist
   if K.kScaleLearned or type(bl) ~= "table" or not bl.gct_stock_last or not IFObj_fnIsMouseOver or
      type(x) ~= "number" or type(y) ~= "number" then
      return
   end
   for i = 1, bl.gct_stock_last do
      local row = bl[i]
      local units = type(row) == "table" and (row.fHotspotH or (bl.Layout and bl.Layout.yHeight))
      if type(units) == "number" and units > 0 and IFObj_fnIsMouseOver(row, x, y) then
         local up, down = 0, 0
         while up < 600 and IFObj_fnIsMouseOver(row, x, y - up - 1) do
            up = up + 1
         end
         while down < 600 and IFObj_fnIsMouseOver(row, x, y + down + 1) do
            down = down + 1
         end
         if up < 600 and down < 600 then
            K.kScales = { (up + down + 1) / units }
            K.kScaleLearned = true
            log("Galactic Conquest list: mouse scale " .. string.format("%.3f", K.kScales[1]))
         end
         return
      end
   end
end

if type(gHandleMouse) == "function" and not gct_stock_handle_mouse then
   gct_stock_handle_mouse = gHandleMouse
   gHandleMouse = function(screen, x, y)
      local r = gct_stock_handle_mouse(screen, x, y)
      if screen == ifs_sp_gc_main then
         gct_learn_row_scale(screen, x, y)
         gct_added_row_mouse(screen, x, y)
      end
      return r
   end
end

-- Puts the mod's entries in the list (the ones this moment shows), after the
-- game's own, and redraws the list if it has been drawn.
local function fill_list(this)
   if gct_page_tabs then
      gct_page_tabs(this)
   end
   local keep = {}
   for i = 1, table.getn(this.datalist) do
      local item = this.datalist[i]
      if not (type(item) == "table" and type(item.tag) == "string" and string.sub(item.tag, 1, 4) == "gct_") then
         table.insert(keep, item)
      end
   end
   local choosing = choosing_galaxy()
   local even = choosing and settings().mode == "versus"
   for i = 1, table.getn(K.kOwnButtons) do
      local tag = K.kOwnButtons[i]
      local shown = (tag == "gct_online" and not choosing) or
                    ((tag == "gct_room_back" or (tag == "gct_advanced" and gct_mp_adv)) and choosing) or
                    (tag ~= "gct_online" and tag ~= "gct_room_back" and tag ~= "gct_advanced" and even)
      if shown then
         table.insert(keep, { tag = tag, string = own_label(tag) })
      end
   end
   for i = table.getn(this.datalist), 1, -1 do
      table.remove(this.datalist, i)
   end
   for i = 1, table.getn(keep) do
      table.insert(this.datalist, keep[i])
   end
   if this.buttonlist.Layout and ListManager_fnFillContents then
      grow_list(this, table.getn(this.datalist))
      ListManager_fnFillContents(this.buttonlist, this.datalist)
      -- Remaster's row filler hides a row with no entry and never shows it
      -- again, so rows empty when the page first opened (7 entries) stayed
      -- hidden once the galaxy choice added more. Each row with an entry is
      -- shown, every fill.
      if IFObj_fnSetVis then
         local first
         for k, v in pairs(this.buttonlist) do
            if type(k) == "number" and type(v) == "table" and (not first or k < first) then
               first = k
            end
         end
         local n = table.getn(this.datalist)
         for k, v in pairs(this.buttonlist) do
            if first and type(k) == "number" and type(v) == "table" and k - first < n then
               IFObj_fnSetVis(v, true)
            end
         end
      end
   end
end

local function set_own_labels(this)
   if page_is_list(this) then
      return fill_list(this)
   end
   local b = this.buttons
   for tag, _ in pairs(K.kEven) do
      if b[tag] then
         RoundIFButtonLabel_fnSetUString(b[tag], U(even_label(tag)))
      end
   end
   if b.gct_even_side then
      RoundIFButtonLabel_fnSetUString(b.gct_even_side, U("Side: " .. K.kSideNames[even_side()]))
   end
   if b.gct_online then
      RoundIFButtonLabel_fnSetUString(b.gct_online, U("Online Galactic Conquest"))
   end
   if b.gct_room_back then
      RoundIFButtonLabel_fnSetUString(b.gct_room_back, U(own_label("gct_room_back")))
   end
   if b.gct_advanced then
      RoundIFButtonLabel_fnSetUString(b.gct_advanced, U(own_label("gct_advanced")))
   end
end


-- Sets which of the page's buttons show; the page's own refresh does the rest.
-- While the host picks the galaxy for an online game, the menu's top tabs
-- (Singleplayer, Multiplayer, Options, Profile) are hidden and take no
-- clicks: going to another menu from here left the online game half set up.
K.kHiddenTabs = { "_tab_single", "_tab_multi", "_tab_options", "_tab_profile" }
-- The page's tab rows: this._Tabs is the main row (Singleplayer, Multiplayer,
-- Options, Profile, and the window's - and X, which stay), this._Tabs1 the
-- Singleplayer row (Campaign, Galactic Conquest, Instant Action, Career),
-- hidden whole.
function gct_page_tabs(this)
   local hide = choosing_galaxy()
   if not IFObj_fnSetVis or (not hide and not this.gct_tabs_hidden) then
      return
   end
   this.gct_tabs_hidden = hide or nil
   local main = this._Tabs
   if type(main) == "table" then
      for _, tag in ipairs(K.kHiddenTabs) do
         if type(main[tag]) == "table" then
            IFObj_fnSetVis(main[tag], not hide)
         end
      end
   end
   for g = 1, 3 do
      local group = this["_Tabs" .. g]
      if type(group) == "table" then
         IFObj_fnSetVis(group, not hide)
      end
   end
end

-- A tab the host cannot use while picking the galaxy (all but - and X).
function gct_tab_blocked(tag)
   return choosing_galaxy() and type(tag) == "string" and string.sub(tag, 1, 5) == "_tab_" and tag ~= "_tab_mini" and
          tag ~= "_tab_quit"
end

local function gc_page_flags(this)
   gct_page_tabs(this)
   if page_is_list(this) then
      return fill_list(this)
   end
   local b = this.buttons
   local choosing = choosing_galaxy()
   local even = choosing and settings().mode == "versus"
   if b.gct_online then
      b.gct_online.hidden = choosing or nil
   end
   if b.gct_room_back then
      b.gct_room_back.hidden = (not choosing) or nil
   end
   if b.gct_advanced then
      b.gct_advanced.hidden = (not choosing or not gct_mp_adv) or nil
   end
   for tag, _ in pairs(K.kEven) do
      if b[tag] then
         b[tag].hidden = (not even) or nil
      end
   end
   if b.gct_even_side then
      b.gct_even_side.hidden = (not even) or nil
   end
   -- Load stays: a saved game can be continued online.
end

local function gc_page_refresh(this)
   if page_is_list(this) then
      return fill_list(this)
   end
   gc_page_flags(this)
   this.CurButton = ShowHideVerticalButtons(this.buttons, ifs_sp_gc_vbutton_layout) or this.CurButton
   SetCurButton(this.CurButton)
end
gct_gc_page_refresh = gc_page_refresh

local function add_gc_button()

   local screen, layout = ifs_sp_gc_main, ifs_sp_gc_vbutton_layout
   local as_list = page_is_list(screen)
   if not as_list and (type(screen) ~= "table" or type(screen.buttons) ~= "table" or type(layout) ~= "table" or
      type(layout.buttonlist) ~= "table") then
      log("the Galactic Conquest page was not found; no online button there")
      return
   end
   if as_list then
      if screen.gct_list_ready then
         return
      end
      screen.gct_list_ready = true
      -- The page fills its list as it opens: the mod's entries go in first.
      local stock_enter = screen.Enter
      screen.Enter = function(this, a, b, c)
         fill_list(this)
         local r = stock_enter(this, a, b, c)
         fill_list(this) -- the list is drawn now: sized and filled again
         return r
      end
      fill_list(screen)
   elseif screen.buttons.gct_online then
      return
   end
   -- Built by the stock helper on a scratch container (so they look like the
   -- others), then created under the page's buttons by name.
   if not as_list then
   local list = {}
   for i = 1, table.getn(K.kOwnButtons) do
      list[i] = { tag = K.kOwnButtons[i], string = "ifs.meta.title" }
   end
   local scratch = {}
   AddVerticalButtons(scratch, { width = layout.width, font = layout.font, ySpacing = layout.ySpacing,
                                 flashy = layout.flashy, nocreatebackground = layout.nocreatebackground,
                                 buttonlist = list })
   for i = 1, table.getn(K.kOwnButtons) do
      local tag = K.kOwnButtons[i]
      local button = scratch[tag]
      if type(button) ~= "table" then
         log("could not build the online buttons")
         return
      end
      screen.buttons[tag] = button
      AddIFObjContainer(button, "ifs_sp_gc_main.buttons." .. tag)
      table.insert(layout.buttonlist, { tag = tag, string = "ifs.meta.title" })
   end
   end
   set_own_labels(screen)
   gc_page_flags(screen)

   local stock_vis = ifs_sp_gc_fnUpdateButtonVis
   if type(stock_vis) == "function" then
      ifs_sp_gc_fnUpdateButtonVis = function(this)
         gc_page_flags(this)
         return stock_vis(this)
      end
   end

   -- Esc while picking the galaxy: back to the waiting room (the stock Back
   -- left the online game half set up).
   local stock_back = screen.Input_Back
   screen.Input_Back = function(this, a, b)
      if choosing_galaxy() then
         K.room_back()
         return
      end
      if stock_back then
         return stock_back(this, a, b)
      end
   end

   local stock_accept = screen.Input_Accept
   screen.Input_Accept = function(this, a, b)
      if page_is_list(this) then
         log("Galactic Conquest page (list) pressed: " .. tostring(this.CurButton))
      end
      if gct_tab_blocked(this.CurButton) then
         return -- hidden while the host picks the galaxy
      end
      if this.CurButton == "gct_online" then
         if accept_ok(this) then
            push(gct_mp_online)
         end
         return
      end
      if this.CurButton == "gct_advanced" then
         if accept_ok(this) and choosing_galaxy() and gct_mp_adv then
            push(gct_mp_adv) -- the galaxy setup, before picking the galaxy (Phase 10)
         end
         return
      end
      if this.CurButton == "gct_room_back" then
         if accept_ok(this) and choosing_galaxy() then
            K.room_back()
         end
         return
      end
      if this.CurButton == "gct_even_side" then
         if accept_ok(this) then
            GCT_KeepSet("even_side", next_in(K.kSides, even_side()))
            set_own_labels(this)
            gc_page_refresh(this)
            this.CurButton = "gct_even_side"
            if not page_is_list(this) then
               SetCurButton("gct_even_side")
            end
         end
         return
      end
      local even = K.kEven[this.CurButton]
      if even then
         -- The page's own path for its first galaxy, with that galaxy's setup
         -- swapped for the even split for this one press.
         local setup = _G[even.start]
         if type(setup) ~= "function" then
            log("the even split " .. even.start .. " is not in this game")
            return
         end
         local side = even_side()
         if side == "random" then
            side = (math.random(2) == 2) and "second" or "first"
         end
         log("the host picks an even split (" .. even.start .. "), playing the " ..
             even.sides[(side == "second") and 2 or 1])
         local stock_first = ifs_freeform_start_all
         ifs_freeform_start_all = function(main)
            setup(main)
            if side == "second" and ifs_freeform_controllers then
               -- The game's own controller setup again, this machine's
               -- controller on the second side (the planets stay as they are).
               ifs_freeform_controllers(main, { [0] = 2, [1] = 1, [2] = 2, [3] = 1 })
            end
         end
         this.CurButton = "1"
         local ok, err = pcall(stock_accept, this, a, b)
         ifs_freeform_start_all = stock_first
         if not ok then
            log("starting the even split failed: " .. tostring(err))
         end
         return
      end
      return stock_accept(this, a, b)
   end
   log("Online Galactic Conquest button added to the Galactic Conquest page")
end

add_gc_button()

-- ---- Host: lobby values, code checks, Find Match --------------------------------
gct_published = gct_published or {} -- lobby values as last set
local host_ticks = 0
local fm_searching

local function current_era()
   local m = ifs_freeform_main
   local code = ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_freeform_main") and
                type(m) == "table" and type(m.teamCode) == "table" and m.teamCode[1]
   if code == "all" or code == "imp" then
      return "gcw"
   elseif code == "rep" or code == "cis" then
      return "cw"
   end
   return "any"
end

local function host_publish()
   local s = settings()
   local seats = GCT_KeepGet("seats") or { GCT_NetSelf() }
   local playing = room_started or (ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_freeform_main"))
   local code = s.privacy == "code" and GCT_KeepGet("join_code")
   local values = {
      gct_mode = s.mode,
      gct_name = safe_text(GCT_NetName(GCT_NetSelf()), 24),
      gct_listed = (s.privacy == "public" and not s.unlisted) and "1" or "0",
      gct_from = GCT_KeepGet("takeover_from") or "",
      gct_root = gct_game_root and gct_game_root() or "",
      gct_code = code and GCT_NetCodeHash(code) or "",
      gct_state = playing and "playing" or "room",
      gct_era = current_era(),
      gct_fm = s.fm and "1" or "0",
      gct_open = tostring(math.max(0, (s.players or 4) - table.getn(seats))),
   }
   for k, v in pairs(lobby_info.values(playing)) do
      values[k] = v
   end
   for k, v in pairs(values) do
      if gct_published[k] ~= v and GCT_NetSetLobbyData(k, v) then
         gct_published[k] = v
      end
   end
end

-- Steam lobby IDs as strings (too big for Lua numbers): the smaller one.
local function lobby_less(a, b)
   if string.len(a) ~= string.len(b) then
      return string.len(a) < string.len(b)
   end
   return a < b
end

-- Two players who both found nothing each host a Find Match game. While
-- alone in one, look for another waiting Find Match game of the same mode;
-- the one with the larger lobby ID moves to the other.
local function host_find_match()
   local s = settings()
   local seats = GCT_KeepGet("seats") or { GCT_NetSelf() }
   if not s.fm or room_started or table.getn(seats) > 1 then
      fm_searching = nil
      return
   end
   if fm_searching then
      local found = GCT_NetLobbyResults()
      if not found then
         return
      end
      fm_searching = nil
      local mine = GCT_NetLobbyId()
      for _, g in ipairs(found) do
         if g.lobby ~= mine and mine ~= "" and fits(g, s.mode) and (g.members or 0) >= 1 and
            g.state == "room" and lobby_less(g.lobby, mine) then
            log("Find Match: another player is waiting in " .. safe_text(g.name, 24) .. "; moving there")
            GCT_NetLeave()
            gct_room = nil
            room_host = nil
            room_closed = nil
            room_note = "Connecting to " .. safe_text(g.name, 24) .. "..."
            gct_join_lobby(g.lobby)
            return
         end
      end
   elseif math.mod(host_ticks, 50) == 0 then
      fm_searching = GCT_NetFindLobbies("gct_listed", "1", "gct_fm", "1") and true or nil
   end
end

local function host_frame()
   host_ticks = host_ticks + 1
   if math.mod(host_ticks, 30) == 1 then
      host_publish()
   end
   for peer, left in pairs(gct_version_kick) do
      if left <= 0 then
         gct_version_kick[peer] = nil
         GCT_NetKick(peer)
      else
         gct_version_kick[peer] = left - 1
      end
   end
   for peer, waited in pairs(code_waiting) do
      if waited >= 100 then
         code_waiting[peer] = nil
         log(GCT_NetName(peer) .. " gave no join code; disconnected")
         code_kicked[peer] = true
         GCT_NetKick(peer)
      else
         code_waiting[peer] = waited + 1
      end
   end
   host_find_match()
end

-- ---- Popups: the waiting sign and notices -----------------------------------------
-- The game's own popups draw over whatever screen is up (a line on the galaxy
-- screen did not show while the battle screens were on top of it).

-- This shell opened after a battle (the battle's state is still kept): no
-- waiting sign here, the host's galaxy comes back by itself.
local after_battle_env = GCT_KeepGet("battle_live") ~= nil
local busy_shown

local function popup_open()
   return ScriptCB_IsPopupOpen and ScriptCB_IsPopupOpen() and true or false
end

-- A player waiting for the host to load the battle sees the game's busy popup
-- (no Cancel) from the host's "battle coming" until the battle loads.
local busy_text
local function show_wait(text)
   if type(Popup_Busy) ~= "table" then
      return
   end
   if text == true then
      text = "Waiting for the host to load the battle..."
   elseif not text then
      text = nil
   end
   if busy_text and not Popup_Busy.Open then
      -- Closed by something else (the game's own screens use this popup too):
      -- open it again.
      log("waiting sign: closed by the game; opening it again")
      busy_text = nil
      busy_shown = nil
      Popup_Busy.bNoCancel = nil
   end
   if text == busy_text then
      return
   end
   if text and not busy_text then
      if popup_open() then
         if not Popup_Busy.gct_held then
            Popup_Busy.gct_held = true
            log("waiting sign: held back by another popup")
         end
         return -- another popup first; tried again next frame
      end
      Popup_Busy.gct_held = nil
      log("waiting sign: " .. text)
      Popup_Busy.fnCheckDone = function() return 0 end
      Popup_Busy.fnOnSuccess = function() end
      Popup_Busy.fnOnFail = function() end
      Popup_Busy.fnOnCancel = function() end
      Popup_Busy.bNoCancel = 1
      Popup_Busy:fnActivate(1)
      busy_shown = true
   elseif not text then
      Popup_Busy.gct_held = nil
      log("waiting sign: off")
      Popup_Busy:fnActivate(nil)
      Popup_Busy.bNoCancel = nil
      busy_shown = nil
   end
   busy_text = text
   if text and Popup_Busy.title then
      IFText_fnSetUString(Popup_Busy.title, U(text))
   end
end

-- Notices (a player left, the host left), one at a time in the game's OK
-- popup; `after` runs when OK is pressed.
local notices = {}
local function notice(text, after)
   table.insert(notices, { text = text, after = after })
   log("notice: " .. text)
end
gct_ui.notice = notice -- for galaxy.lua

local function show_notices()
   if table.getn(notices) == 0 or type(Popup_Ok) ~= "table" or busy_shown or popup_open() then
      return
   end
   local n = table.remove(notices, 1)
   if n.yesno and type(Popup_YesNo) == "table" then
      Popup_YesNo.fnDone = function(yes)
         Popup_YesNo.fnDone = nil
         if yes then
            n.after()
         elseif n.no then
            n.no()
         end
      end
      Popup_YesNo:fnActivate(1)
      if gPopup_fnSetTitleUStr then
         gPopup_fnSetTitleUStr(Popup_YesNo, U(n.text))
      end
      return
   end
   Popup_Ok.fnDone = function()
      Popup_Ok.fnDone = nil
      if n.after then
         n.after()
      end
   end
   Popup_Ok:fnActivate(1)
   if gPopup_fnSetTitleUStr then
      gPopup_fnSetTitleUStr(Popup_Ok, U(n.text))
   end
end

local host_gone -- player: the host left; nothing to wait for

-- Back to the main menu from a galaxy whose host has gone: the end of the
-- stock Galactic Conquest Quit (the galaxy, campaign and battle set-up
-- cleared, then the menus).
local function back_to_menu()
   GCT_NetLeave()
   if gct_clear_online_state then gct_clear_online_state("back to the menu") end
   if ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_freeform_main") then
      log("the host left: back to the menu")
      ScriptCB_ClearCampaignState()
      ScriptCB_ClearMetagameState()
      ScriptCB_ClearMissionSetup()
      ScriptCB_SetGameRules("instantaction")
      SetState("shell")
   end
end

gct_online_notice = notice

-- ---- When the host leaves the galaxy: a player takes over -------------------------
-- The next player in the seat order (the first to join after the host) is
-- asked to host. Their galaxy is the host's (every player has it), so they
-- open a new game from it, marked with the old game's lobby (gct_from), with
-- the same join code if there was one, and everyone keeps their side. The
-- other players look for that game for up to a minute and join it; the old
-- host finds it with Rejoin.

-- (In a function of its own: the file has used up the main chunk's locals.)
local handoff = (function()
local H = {}
-- Looking for the game that took over from `from` (a lobby ID): a search
-- every 3 s for lobbies whose `key` (gct_from, or gct_root for Rejoin) is
-- `from`; pick(list) chooses one (default: one that is not `from` itself).
-- tick(ticks), if given, runs every frame while looking.
local follow
local function follow_start(from, limit, found, none, key, pick, tick)
   follow = { from = from, ticks = 0, limit = limit, found = found, none = none,
              key = key or "gct_from", pick = pick, tick = tick }
end

local function pick_from(f, list)
   for _, g in ipairs(list) do
      if type(g) == "table" and g.from == f.from and type(g.lobby) == "string" and g.lobby ~= f.from then
         return g
      end
   end
end

local function follow_frame()
   local f = follow
   if not f then
      return
   end
   f.ticks = f.ticks + 1
   if f.searching then
      local list = GCT_NetLobbyResults()
      if list then
         f.searching = nil
         local g = (f.pick or pick_from)(f, list)
         if g then
            follow = nil
            f.found(g)
            return
         end
      end
   elseif math.mod(f.ticks, 30) == 1 then
      f.searching = GCT_NetFindLobbies and GCT_NetFindLobbies(f.key, f.from) and true or nil
   end
   if f.tick then
      f.tick(f.ticks)
      if follow ~= f then
         return -- the tick ended the search (this player took over)
      end
   end
   if f.ticks >= f.limit then
      follow = nil
      f.none()
   end
end

-- Joins without opening the waiting room (the galaxy reloads when the host
-- sends it).
local function join_quiet(lobby, label, code)
   gct_room = nil
   room_host = nil
   room_closed = nil
   join_code_sent = nil
   join_code_pending = code
   host_gone = nil
   log("joining " .. safe_text(label, 24) .. "'s game")
   return gct_join_lobby(lobby)
end

local function is_lobby_id(v)
   return type(v) == "string" and string.len(v) <= 20 and string.find(v, "^%d+$") ~= nil
end

-- Rejoin by the game's first lobby (gct_root, the same through every take
-- over): the last game itself if it is still open, else the newest game
-- that took over (one no other result took over from).
local function pick_root(f, list)
   local live = {}
   for _, g in ipairs(list) do
      if type(g) == "table" and is_lobby_id(g.lobby) and (g.members or 0) >= 1 then
         if g.lobby == f.last then
            f.limit = f.ticks -- the last game is still going: join it now
            return nil
         end
         table.insert(live, g)
      end
   end
   for _, g in ipairs(live) do
      local newest = true
      for _, o in ipairs(live) do
         if o.from == g.lobby then
            newest = false
         end
      end
      if newest then
         return g
      end
   end
end

-- The hub's Rejoin: the game that took over from the last one if there is
-- one, else the last game itself.
function gct_online_rejoin(last)
   local code = (last.code ~= "") and last.code or nil
   local function found(g)
      log("rejoin: " .. safe_text(g.name, 24) .. " took over that game")
      join_found(g.lobby, g.name or "the host", code)
   end
   local function none()
      join_found(last.lobby, last.name ~= "" and last.name or "the host", code)
   end
   if is_lobby_id(last.root) then
      follow_start(last.root, 70, found, none, "gct_root", pick_root)
      follow.last = last.lobby
   else
      follow_start(last.lobby, 70, found, none)
   end
end

local function last_lobby()
   local last = GCT_NetLastGame and GCT_NetLastGame()
   return last and last.lobby, last and (last.code ~= "") and last.code or nil
end

-- The game's first lobby: kept through every take over, so Rejoin can find
-- the game however many hosts it has had.
function gct_game_root()
   local root = GCT_KeepGet("takeover_root")
   if is_lobby_id(root) then
      return root
   end
   local id = GCT_NetLobbyId and GCT_NetLobbyId() or ""
   return id ~= "" and id or nil
end

-- Remembers the game for Rejoin once its lobby is known. (Hosting opens the
-- lobby a moment after GCT_NetHost, so the host's own game is remembered
-- here; a player's again once the host's turn says the game's first lobby.)
local remembered
local function remember_frame()
   if not GCT_NetRememberGame or not GCT_NetActive or not GCT_NetActive() then
      return
   end
   local id = GCT_NetLobbyId()
   if id == "" then
      return
   end
   local name, code, root
   if GCT_NetIsHost() then
      name = GCT_NetName(GCT_NetSelf())
      code = GCT_KeepGet("join_code")
      root = gct_game_root()
   else
      local t = GCT_KeepGet("turn")
      root = type(t) == "table" and is_lobby_id(t.root) and t.root or nil
      local last = GCT_NetLastGame and GCT_NetLastGame()
      if not room_host or not root or not last or last.lobby ~= id then
         return -- remembered when it connected; this only adds the first lobby
      end
      name = GCT_NetName(room_host)
      code = (last.code ~= "") and last.code or nil
   end
   local key = id .. ":" .. (root or "")
   if remembered ~= key then
      remembered = key
      GCT_NetRememberGame(id, safe_text(name, 24), code, root)
   end
end

-- This player hosts the galaxy as it is now.
local function take_over(t, from, code)
   follow = nil
   H.wait = nil
   GCT_NetLeave()
   local seats = (t and type(t.seats) == "table") and t.seats or {}
   local s = { mode = (t and t.mode == "versus") and "versus" or "coop",
               privacy = code and "code" or "public", unlisted = true,
               players = math.min(64, math.max(4, table.getn(seats))), afk = 180 }
   GCT_KeepSet("host_settings", s)
   GCT_KeepSet("join_code", code)
   GCT_KeepSet("takeover_from", from)
   GCT_KeepSet("takeover_root", (t and is_lobby_id(t.root)) and t.root or from)
   GCT_KeepSet("seats", nil)
   GCT_KeepSet("teams", (t and type(t.teams) == "table") and t.teams or nil) -- everyone keeps their side
   GCT_KeepSet("team_picks", nil)
   GCT_KeepSet("turn", nil)
   GCT_KeepSet("battle_live", nil)
   GCT_KeepSet("battle_soon", nil)
   gct_published = {} -- a new lobby: every value goes to it
   remembered = nil
   if not GCT_NetHost(s.privacy, s.players) then
      log("take over: could not host (see the Net: lines)")
      notice("Could not open the game (see gct.log). Back to the menu.", back_to_menu)
      return
   end
   log("took over as host (" .. s.mode .. ") from lobby " .. from)
   -- Reopen the galaxy as its host (it goes to the others when they join).
   ifs_freeform_main:SaveState()
   SetState("shell")
end

-- Each player who could host, in seat order, gets this long (25 s) to open
-- the game before the next one is asked (one who already left, or said No,
-- never opens it).
local kAskEvery = 250

local function host_left_galaxy(peer, t)
   local from, code = last_lobby()
   local order = {}
   if t and type(t.seats) == "table" then
      for i = 1, math.min(16, table.getn(t.seats)) do
         if type(t.seats[i]) == "string" and t.seats[i] ~= peer then
            table.insert(order, t.seats[i])
         end
      end
   end
   local mine
   for i = 1, table.getn(order) do
      if order[i] == GCT_NetSelf() then
         mine = i
      end
   end
   if not from or not mine then
      notice("The host left the game. Back to the menu.", back_to_menu)
      return
   end
   local function name_of(id)
      return safe_text((t.names and t.names[id]) or GCT_NetName(id), 20)
   end
   local h = { asked = false, done = false }
   local function ask()
      h.asked = true
      H.wait = nil
      table.insert(notices, { yesno = true,
         text = "The host left. Host the game so everyone can carry on?",
         after = function()
            if not h.done then
               h.done = true
               take_over(t, from, code)
            end
         end,
         no = function()
            if not h.done then
               h.done = true
               follow = nil
               log("did not take over")
               back_to_menu()
            end
         end })
      log("notice: asked to take over (" .. mine .. " in line)")
   end
   local function waiting_for(k)
      if not h.asked then
         H.wait = "The host left. Waiting for " .. name_of(order[k]) .. " to host..."
      end
   end
   if mine == 1 then
      ask()
   else
      waiting_for(1)
   end
   follow_start(from, kAskEvery * table.getn(order) + 350, function(g)
      H.wait = nil
      if h.done then
         return
      end
      h.done = true -- someone earlier in line took over (a question still open does nothing)
      join_quiet(g.lobby, g.name or "the host", code)
   end, function()
      H.wait = nil
      if not h.done then
         h.done = true
         notice("No one took over the game. Back to the menu.", back_to_menu)
      end
   end, nil, nil, function(ticks)
      if math.mod(ticks, kAskEvery) == 0 then
         local k = ticks / kAskEvery + 1 -- whose turn to be asked now
         if k == mine and not h.asked then
            ask()
         elseif k < mine then
            waiting_for(k)
         end
      end
   end)
end

-- Players who left during a battle (recorded by mission.lua), and a host who
-- left during one: shown once the galaxy is back.
local battle_left = GCT_KeepGet("battle_left")
GCT_KeepSet("battle_left", nil)
if type(battle_left) == "table" then
   for i = 1, math.min(8, table.getn(battle_left)) do
      if type(battle_left[i]) == "string" then
         notice(safe_text(battle_left[i], 24) .. " left during the battle.")
      end
   end
end
local host_left_battle = not GCT_NetIsHost() and GCT_KeepGet("host_left_battle")
GCT_KeepSet("host_left_battle", nil)
local hlb_ticks = 0
local function host_left_battle_frame()
   if type(host_left_battle) ~= "table" then
      return
   end
   hlb_ticks = hlb_ticks + 1
   local in_galaxy = ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_freeform_main")
   if in_galaxy and not popup_open() then
      local h = host_left_battle
      host_left_battle = nil
      host_gone = true
      GCT_KeepSet("turn", nil)
      if GCT_BattleIgnoreResult then
         GCT_BattleIgnoreResult(false)
      end
      log("the host left during the battle")
      notice("The host left during the battle.")
      host_left_galaxy(h.peer, h.turn)
   elseif hlb_ticks > 300 and not in_galaxy then
      host_left_battle = nil
      notice("The host left during the battle.")
   end
end

H.left_galaxy = host_left_galaxy
H.frame = function()
   host_left_battle_frame()
   follow_frame()
   remember_frame()
end
return H
end)()

-- Someone left. A player: the host left, so the galaxy (where the turn may be
-- locked to the host) goes back to the menu, and the waiting room back to the
-- hub. The host: a player left; they can join again.
function gct_online_player_left(peer, was_host, wrong_code)
   local in_galaxy = ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_freeform_main")
   local in_room = ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("gct_mp_room")
   if was_host then
      host_gone = true
      show_wait(false)
      if in_galaxy then
         handoff.left_galaxy(peer, left_turn)
      elseif in_room then
         ScriptCB_PopScreen("gct_mp_online")
         notice(wrong_code and "Wrong join code, or the game closed." or "The host left the game.")
      end
   elseif in_galaxy or in_room then
      notice(safe_text(GCT_NetName(peer), 24) .. " left the game. They can join again.")
   end
end

local shell_on_frame = gct_on_frame
function gct_on_frame()
   if shell_on_frame then
      shell_on_frame()
   end
   if GCT_NetIsHost() then
      host_frame()
   end
   if after_battle_env and not GCT_KeepGet("battle_live") then
      after_battle_env = false -- the host's galaxy is here (it can arrive as this galaxy opens)
   end
   -- The battle wait shows in the galaxy's player text (shell.lua), not in
   -- a popup: with a popup open the game never loaded the battle.
   local waiting = not GCT_NetIsHost() and not after_battle_env and not host_gone and
                   (GCT_KeepGet("battle_soon") or GCT_KeepGet("battle_live")) and
                   ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_freeform_main") and true or false
   if waiting ~= (handoff.was_waiting or false) then
      handoff.was_waiting = waiting
      if gct_refresh_player_text then
         gct_refresh_player_text()
      end
   end
   handoff.frame()
   show_wait(handoff.wait)
   show_notices()
end
