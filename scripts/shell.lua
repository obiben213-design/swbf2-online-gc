-- Online Galactic Conquest: shell script.
--
-- Runs in the shell Lua environment (main menu and Galactic Conquest map),
-- once each time that environment opens: at game start and after every
-- battle. It runs after the game has loaded all of its own menu scripts, so
-- stock screens such as ifs_freeform_main already exist here.
--
-- Functions from the mod: GCT_Log(text), GCT_Version(), GCT_Ping(),
-- GCT_NetHost(), GCT_NetJoin(address), GCT_NetLeave(), GCT_NetSend(peer, text),
-- GCT_NetIsHost(), GCT_NetSelf(), GCT_NetName(id), GCT_GcSend(target, table),
-- GCT_KeepSet(name, value), GCT_KeepGet(name).
--
-- This is Lua 5.0: no # operator (use table.getn), varargs come in `arg`.

GCT_Log("shell.lua: mod " .. GCT_Version() .. ", ping -> " .. GCT_Ping())

-- Script errors: the game reports a failed script through _ALERT, which
-- writes nowhere we can read. They go to gct.log too (a menus start-up script
-- that failed left the game with no menu movie, and it crashed).
if not gct_stock_alert then
   gct_stock_alert = _ALERT or function() end
   _ALERT = function(msg)
      GCT_Log("script error: " .. tostring(msg))
      return gct_stock_alert(msg)
   end
end

-- Out of a battle: the side select is the game's own again.
if GCT_BattleWantTeam then
   GCT_BattleWantTeam(0)
end

-- Phase 5b: a player loads the host's galaxy. `state` holds the 26 values the
-- host's ifs_freeform_main:SaveState passed to ScriptCB_SaveMetagameState,
-- as {[1] = ..., [26] = ..., n = 26}. Storing them with the game's own save
-- function and restarting the shell makes the game open Galactic Conquest
-- from them, the same way it does after loading a saved campaign.
function gct_apply_galaxy(state, in_place)
   GCT_KeepSet("need_ready", true) -- tell the host once this galaxy is open
   GCT_KeepSet("battle_live", nil) -- the host's galaxy, battle result included
   GCT_KeepSet("battle_soon", nil)
   -- Value 3 maps local profile names to teams. This player's profile is not
   -- in the host's table: put it on this player's team (versus), or the
   -- host's team (co-op).
   local team = state[13]
   if state[3] then
      for _, t in pairs(state[3]) do
         team = t
         break
      end
   end
   local turn = GCT_KeepGet("turn")
   if turn and turn.teams and turn.teams[GCT_NetSelf()] then
      team = turn.teams[GCT_NetSelf()]
   end
   local controller = (ScriptCB_GetPrimaryController() or 0) + 1
   local me = ScriptCB_ununicode(ScriptCB_GetProfileName(controller))
   state[3] = {}
   state[3][me] = team or 1

   -- Value 15 is the screen to reopen. Open the galaxy map instead of, say,
   -- the host's battle screens; battles are Phase 6.
   state[15] = nil
   -- Live updates restart from this galaxy.
   GCT_KeepSet("delta_seq", nil)
   gct_queued_deltas = {}

   -- Bonus cards in this game's numbering (see gct_cards).
   for i = 11, 12 do
      gct_cards.keep_host(i, state[i])
      state[i] = gct_cards.to_local(i, state[i])
   end

   GCT_Log("applying the host's galaxy: turn " .. tostring(state[14]) .. ", team " .. tostring(team))
   ScriptCB_SaveMetagameState(unpack(state))
   if not in_place then
      SetState("shell")
   end
end

-- ===========================================================================
-- Online turns (Phases 5c to 5e)
--
-- The host owns the turn order. Players sit in seats (the host first, then in
-- join order) and each seat belongs to team 1 or 2.
--
-- Co-op ([Net] Mode=coop, the default): everyone is on the human faction.
--   That team's leader (the host) makes all of its galaxy moves; teammates
--   watch and join the battles (Phase 6). The AI plays on the host, and the
--   host answers its attacks.
-- Versus ([Net] Mode=versus): the two factions are two human teams and there
--   is no AI. Each team's leader (its first player) makes its galaxy moves.
--
-- Only the "actor" (the leader whose turn it is) can use the Galactic
-- Conquest screens; everyone else is locked and sees whose turn it is.
-- A host actor plays directly. A player actor plays on their own screen; the
-- values they change are proposed to the host, which checks them against the
-- rules (gct_check_proposal) and applies them, and they reach everyone as
-- live updates. A rejected proposal sends the player the host's galaxy again.
--
-- AFK: if the actor does nothing for [Net] AfkSeconds (default 180), everyone
-- is warned; 30 seconds later the next active player on that team becomes
-- leader. If there is none, the turn waits for them.
--
-- Turn state is kept in the mod (GCT_KeepSet) because the shell's Lua state is
-- wiped after every battle and every galaxy load.
-- ===========================================================================

local function turn_state()
   return GCT_KeepGet("turn")
end

-- Forgets every piece of online state this game keeps between screens, so
-- that single-player Galactic Conquest and Instant Action are the game as
-- normal again after an online game (a turn left behind locked the galaxy's
-- buttons as "not this machine's turn").
local kOnlineKeys = {
   "turn", "turn_start", "seats", "teams", "team_picks", "even_side", "battle_live",
   "battle_soon", "battle_left", "battle_side", "bscreen", "host_left_battle",
   "need_ready", "net_changes", "delta_seq", "takeover_from", "takeover_root", "host_cards", "cards_host", "gc_victory", "turn_clock", "mouse_prefs",
   "last_stand_done", "galaxy_setup", "battle_sides",
}
function gct_clear_online_state(why)
   for i = 1, table.getn(kOnlineKeys) do
      GCT_KeepSet(kOnlineKeys[i], nil)
   end
   if GCT_BattleIgnoreResult then
      GCT_BattleIgnoreResult(false)
   end
   -- A connection error left from an online battle (a join that failed or
   -- was cancelled) stays in the game: Instant Action's mission list checks
   -- it as it opens and closes itself again, leaving a black screen with a
   -- back button.
   if ScriptCB_ClearError then
      ScriptCB_ClearError()
   end
   if ifs_missionselect then
      ifs_missionselect.bForMP = nil
   end
   gct_clock = nil
   gct_pick_clock = nil
   GCT_Log("online state cleared (" .. tostring(why) .. ")")
end

-- On loading: a turn kept from an online game this machine is no longer
-- connected to (the game was left, or the connection dropped) is cleared.
if GCT_KeepGet("turn") ~= nil and GCT_NetActive and not GCT_NetActive() then
   gct_clear_online_state("no longer in an online game")
end

-- Player: says which side this machine plays when it first gets one or it
-- changes (a player who joins part way through is put on the smaller side).
function gct_note_my_side(was, t)
   local me = GCT_NetSelf()
   local mine = t and t.mode == "versus" and type(t.teams) == "table" and t.teams[me]
   local before = was and type(was.teams) == "table" and was.teams[me]
   if not mine or mine == before or not gct_chat_note then
      return
   end
   local names = { rep = "the Republic", cis = "the CIS", all = "the Rebels", imp = "the Empire" }
   local code = ifs_freeform_main and ifs_freeform_main.teamCode and ifs_freeform_main.teamCode[mine]
   gct_chat_note("You play " .. (names[code] or ("team " .. mine)) .. ".")
end

-- Says in the chat who captains this player's side (0.9.93): when the
-- galaxy starts, and when it changes (the idle rule passing it on). The
-- captain makes the side's galaxy moves: the host in co-op; in versus the
-- host for its side and the first player to join the other side.
function gct_note_captain(was, t)
   local me = GCT_NetSelf()
   local team = t and type(t.teams) == "table" and t.teams[me]
   local cap = team and type(t.leaders) == "table" and t.leaders[team]
   if not cap or cap == "" or not gct_chat_note then
      return
   end
   local before = was and type(was.teams) == "table" and was.teams[me] == team and type(was.leaders) == "table" and
                  was.leaders[team]
   if before == cap then
      return
   end
   if cap == me then
      gct_chat_note("You are your side's captain: you make its galaxy moves.")
   else
      local name = (type(t.names) == "table" and t.names[cap]) or (GCT_NetName and GCT_NetName(cap)) or "?"
      gct_chat_note(tostring(name) .. " is your side's captain: they make its galaxy moves.")
   end
end

-- True when this machine is in an online campaign.
function gct_online()
   return GCT_NetIsHost() or turn_state() ~= nil
end

-- Seconds, real time. (The game's mission clock restarts when the galaxy
-- reopens after a battle, which would stall any wait started before it.)
local function now()
   if GCT_Clock then
      return GCT_Clock()
   end
   return ScriptCB_GetMissionTime and ScriptCB_GetMissionTime() or 0
end

-- Wrapping keeps every stock function; ours only runs around it.
local function wrap(owner, name, make)
   local original = owner and owner[name]
   if type(original) == "function" then
      owner[name] = make(original)
   end
end

-- True when this machine may use the Galactic Conquest screens right now.
function gct_may_act()
   local t = turn_state()
   if not t then
      return true -- offline play: the game as normal
   end
   if gct_host_choosing then
      return true -- the host carrying out a player's battle choice
   end
   if gct_battle_starting() then
      -- From the last card until the battle has loaded, nobody moves: the
      -- galaxy is the one the battle was set up from. Like any turn that is
      -- not yours: watch, chat and the pause menu only.
      return false
   end
   if gct_pick then
      -- A battle screen belongs to the leader of the team choosing, until
      -- they have made their choice.
      return gct_pick.actor == GCT_NetSelf() and not gct_pick.sent
   end
   if GCT_NetIsHost() and not gct_players_loaded() then
      return false -- a player is still loading the galaxy: turns wait for them
   end
   if gct_waiting_for_host then
      return false
   end
   if t.actor == "" then
      -- AI turn: the AI plays on the host, and the host answers its attacks.
      return GCT_NetIsHost()
   end
   return t.actor == GCT_NetSelf()
end

-- True from the moment a battle is being started until it has loaded (and,
-- after it, until this machine has the galaxy with its result).
function gct_battle_starting()
   return (gct_battle_active and gct_battle_active()) or GCT_KeepGet("battle_live") ~= nil
      or GCT_KeepGet("battle_soon") ~= nil
end

local function host_id()
   local t = turn_state()
   return t and t.seats and t.seats[1]
end

-- ---- Host side ----------------------------------------------------------------

-- The host's choices on the online settings screen (online.lua), kept for
-- the session; gct.ini [Net] is the fallback (debug hosting).
local function host_setting(name)
   local s = GCT_KeepGet("host_settings")
   return type(s) == "table" and s[name] or nil
end

local function game_mode()
   local m = host_setting("mode") or GCT_Config("Mode")
   if m == "versus" then
      return "versus"
   end
   return "coop"
end

local function afk_seconds()
   local n = tonumber(host_setting("afk") or GCT_Config("AfkSeconds") or "")
   if n and n >= 10 then
      return n
   end
   return 180
end

local function host_seats()
   return GCT_KeepGet("seats") or { GCT_NetSelf() }
end

local function host_teams()
   return GCT_KeepGet("teams") or {}
end

local function names_for(seats)
   local names = {}
   for i = 1, table.getn(seats) do
      names[seats[i]] = GCT_NetName(seats[i])
   end
   return names
end

-- The human team of the host's own controller.
local function host_team()
   local m = ifs_freeform_main
   local t = host_teams()[GCT_NetSelf()]
   if t then
      return t
   end
   if m.controllerTeam and m.startController and m.controllerTeam[m.startController] then
      return m.controllerTeam[m.startController]
   end
   return m.playerTeam or 1
end

-- ===========================================================================
-- Difficulty and custom battle rules (0.9.92), chosen by the host when it
-- opens the game (online.lua). Co-op has four difficulties, which only make
-- the AI's side harder:
--   Normal      the game's own tickets and units
--   Hard        the AI side gets 75 more tickets and 24 units in the field
--   Commando    150 more tickets and 32 units in the field
--   Last Stand  as Commando, and the players start with a single planet
-- or Custom, and versus always: the host sets each side's tickets and units
-- in the field (up to 75 a side, Phase 10) itself; 0 keeps the map's own. "own" is the
-- host's side, "other" the other side (in co-op, the AI's). The host applies
-- them when a battle starts (mission.lua), as it runs the battle and the AI.
-- ===========================================================================
-- A global, not a local: this chunk is at Lua 5.0's limit of 100 locals
-- (0.9.92 went over it and the whole file stopped loading).
gct_kDifficulty = {
   hard = { add = 75, units = 24 },
   commando = { add = 150, units = 32 },
   laststand = { add = 150, units = 32 },
}

-- The most units in the field either side has under the host's rules (nil:
-- the map's own), so every machine can make room for them (Phase 10).
function gct_battle_units_max()
   local r = gct_battle_rules()
   local n = 0
   if type(r) == "table" then
      for _, side in pairs({ r.own, r.other }) do
         if type(side) == "table" and type(side.units) == "number" and side.units > n then
            n = side.units
         end
      end
   end
   return n > 0 and math.min(75, n) or nil
end

function gct_battle_rules()
   local diff = host_setting("difficulty") or "normal"
   if game_mode() == "coop" and diff ~= "custom" then
      local d = gct_kDifficulty[diff]
      if not d then
         return nil
      end
      return { name = diff, other = { add = d.add, units = d.units } }
   end
   local r = host_setting("rules")
   if type(r) ~= "table" then
      return nil
   end
   local function side(t, u)
      t, u = tonumber(t) or 0, tonumber(u) or 0
      if t <= 0 and u <= 0 then
         return nil
      end
      return { tickets = (t > 0) and math.min(5000, t) or nil, units = (u > 0) and math.min(75, u) or nil }
   end
   local own, other = side(r.own_t, r.own_u), side(r.other_t, r.other_u)
   if not own and not other then
      return nil
   end
   return { name = "custom", own = own, other = other }
end

-- Gives every seat a team: co-op all on the host's team; versus the other
-- team first, then whichever team is smaller.
local function assign_teams(seats)
   local teams = host_teams()
   local home = host_team()
   teams[GCT_NetSelf()] = home
   for i = 1, table.getn(seats) do
      local id = seats[i]
      local pick = (GCT_KeepGet("team_picks") or {})[id] -- chosen in the waiting room (versus)
      if not teams[id] and game_mode() == "versus" and (pick == "host" or pick == "other") then
         teams[id] = (pick == "host") and home or (3 - home)
      elseif not teams[id] then
         if game_mode() == "versus" then
            local count = { 0, 0 }
            for _, tm in pairs(teams) do
               count[tm] = count[tm] + 1
            end
            teams[id] = (count[3 - home] <= count[home]) and (3 - home) or home
         else
            teams[id] = home
         end
      end
   end
   GCT_KeepSet("teams", teams)
   return teams
end

-- Each team's leader: the one set by the AFK rule, else its first seat.
local function leaders_for(seats, teams, old)
   local leaders = {}
   for team = 1, 2 do
      local keep = old and old[team]
      local valid = false
      for i = 1, table.getn(seats) do
         if seats[i] == keep and teams[keep] == team then
            valid = true
         end
      end
      if valid then
         leaders[team] = keep
      else
         for i = 1, table.getn(seats) do
            if not leaders[team] and teams[seats[i]] == team then
               leaders[team] = seats[i]
            end
         end
      end
   end
   return leaders
end

-- Builds the turn state for turn `turn_no` of `team`.
local function make_turn(turn_no, team)
   local seats = host_seats()
   local teams = assign_teams(seats)
   local old = turn_state()
   local leaders = leaders_for(seats, teams, old and old.leaders)
   local actor = leaders[team] or "" -- no leader: the AI plays that team
   if game_mode() == "coop" and team ~= host_team() then
      actor = ""
   end
   return {
      kind = "turn",
      mode = game_mode(),
      turn = turn_no,
      team = team,
      actor = actor,
      seats = seats,
      names = names_for(seats),
      teams = teams,
      leaders = leaders,
      root = gct_game_root and gct_game_root() or nil, -- the game's first lobby (for Rejoin)
   }
end

local function broadcast_turn(t)
   local was = turn_state()
   GCT_KeepSet("turn", t)
   gct_note_captain(was ~= t and was or nil, t)
   GCT_GcSend("all", t)
   gct_active_since = now()
   gct_afk_warned = nil
   -- A player who just joined gets the turn clock too.
   if gct_turn_clock and gct_clock and gct_clock.key == tostring(t.turn) .. ":" .. tostring(t.team) then
      gct_turn_clock.send()
   end
   GCT_Log("turn " .. tostring(t.turn) .. ": team " .. tostring(t.team) .. ", " ..
           (t.actor == "" and "AI" or GCT_NetName(t.actor)) .. " (" .. tostring(t.mode) .. ")")
end

-- Sends a fresh galaxy snapshot (ifs_freeform_main:SaveState is captured by the mod).
-- Host: the players whose galaxy is open (turns wait for everyone).
gct_loaded = gct_loaded or {}

-- Host: true once every player in the game has the galaxy open.
function gct_players_loaded()
   local t = turn_state()
   for _, peer in ipairs((t and t.seats) or {}) do
      if peer ~= GCT_NetSelf() and not gct_loaded[peer] then
         return false, peer
      end
   end
   return true
end

local function send_galaxy()
   if GCT_NetIsHost() then
      gct_loaded = {} -- every player loads this galaxy
   end
   if ScriptCB_IsScreenInStack("ifs_freeform_main") then
      GCT_GcSendNextSave()
      ifs_freeform_main:SaveState()
      -- A battle screen up: players reload the galaxy, then show it again.
      if gct_pick and gct_last_bscreen then
         if gct_last_bscreen.left and gct_pick_clock then
            gct_last_bscreen.left = math.max(1, math.ceil(gct_pick_clock.left - (now() - gct_pick_clock.at)))
         end
         GCT_GcSend("all", gct_last_bscreen)
      end
   end
end

-- Remembers the galaxy as the turn starts; proposals are checked against it.
local function remember_turn_start()
   GCT_KeepSet("turn_start", gct_shared_state())
end

local function host_player_joined(id)
   local seats = host_seats()
   for i = 1, table.getn(seats) do
      if seats[i] == id then
         return
      end
   end
   table.insert(seats, id)
   GCT_KeepSet("seats", seats)
   local t = turn_state()
   if t then
      local fresh = make_turn(t.turn, t.team)
      broadcast_turn(fresh)
      send_galaxy()
   end
end

local function host_player_left(id)
   local seats = host_seats()
   local kept = {}
   for i = 1, table.getn(seats) do
      if seats[i] ~= id then
         table.insert(kept, seats[i])
      end
   end
   GCT_KeepSet("seats", kept)
   local teams = host_teams()
   teams[id] = nil
   GCT_KeepSet("teams", teams)
   local t = turn_state()
   if t then
      broadcast_turn(make_turn(t.turn, t.team))
   end
end

-- ---- AFK (host) ---------------------------------------------------------------

local function host_note_activity(id)
   local t = turn_state()
   if t and id == t.actor then
      gct_active_since = now()
      if gct_afk_warned then
         gct_afk_warned = nil
         t.warn = nil
         broadcast_turn(t)
      end
   end
end

local function host_check_afk()
   local t = turn_state()
   if not t or t.actor == "" then
      return
   end
   if gct_pick or gct_battle_starting() then
      -- Battle screens and battles: nobody is idle while waiting on them.
      gct_active_since = now()
      return
   end
   local idle = now() - (gct_active_since or now())
   local limit = afk_seconds()
   if idle >= limit and not gct_afk_warned then
      gct_afk_warned = true
      t.warn = t.actor
      GCT_KeepSet("turn", t)
      GCT_GcSend("all", t)
      GCT_Log(GCT_NetName(t.actor) .. " has been idle for " .. limit .. " s; leadership passes in 30 s")
   elseif idle >= limit + 30 and gct_afk_warned ~= "done" then
      gct_afk_warned = "done"
      local team = (t.teams or {})[t.actor]
      local next_leader
      for i = 1, table.getn(t.seats) do
         local id = t.seats[i]
         if not next_leader and id ~= t.actor and t.teams[id] == team then
            next_leader = id
         end
      end
      if next_leader then
         GCT_Log(GCT_NetName(next_leader) .. " now leads team " .. tostring(team))
         t.leaders[team] = next_leader
         t.actor = next_leader
         t.warn = nil
         broadcast_turn(t)
      else
         GCT_Log("no one else on team " .. tostring(team) .. "; waiting for " .. GCT_NetName(t.actor))
      end
   end
end

-- ---- Turn and card time limits ------------------------------------------------
-- From Alpha5k's MPGC (MIT): the host may give each turn a time limit
-- (1 to 10 minutes, set on the host settings screen; off by default), and
-- each bonus card pick has 60 seconds. The host keeps the clocks and ends
-- the turn, or plays no card, when time is up; every machine shows the time
-- left next to whose turn it is. The turn clock stops on the battle screens
-- and in battles, and goes on where it was after them.
--   gct_clock       the turn's clock, as { key, deadline } running or
--                   { key, left } stopped (host: kept for the session;
--                   player: as last sent, with `at`, this machine's time)
--   gct_pick_clock  a card pick's clock, { left, at }
local clock = { kCardSeconds = 60, kMaxSeconds = 600 }
gct_clock = GCT_KeepGet("turn_clock")
gct_pick_clock = nil

-- The host's turn limit in seconds, or nil (off).
function clock.limit()
   local m = tonumber(host_setting("timer") or "")
   if m and m >= 1 and m <= 10 then
      return math.floor(m) * 60
   end
   return nil
end

-- Seconds left on the turn clock (player: counted from when it was sent).
function clock.left(c)
   if type(c) ~= "table" then
      return nil
   end
   if c.left then
      if c.at and not c.paused then
         return math.max(0, c.left - (now() - c.at))
      end
      return math.max(0, c.left)
   end
   return math.max(0, (c.deadline or 0) - now())
end

function clock.set(c)
   gct_clock = c
   GCT_KeepSet("turn_clock", c)
end

-- Host: tells everyone the turn clock (when it starts, stops or goes on).
function clock.send()
   local c = gct_clock
   if GCT_NetIsHost() and turn_state() then
      GCT_GcSend("all", { kind = "clock", left = c and math.floor(clock.left(c) + 0.5) or nil,
                          paused = (c and c.left ~= nil) and true or nil })
   end
end

-- Host, every frame on the galaxy: starts, stops and checks the turn clock.
function clock.host_frame(t)
   local limit = clock.limit()
   if not limit or not t or t.actor == "" then
      if gct_clock then
         clock.set(nil)
         clock.send()
      end
      return
   end
   local key = tostring(t.turn) .. ":" .. tostring(t.team)
   local c = gct_clock
   if not c or c.key ~= key then
      clock.set({ key = key, deadline = now() + limit })
      clock.send()
      GCT_Log("turn timer: " .. (limit / 60) .. " min for team " .. tostring(t.team))
      return
   end
   local hold = gct_pick ~= nil or gct_battle_starting()
   if hold and not c.left then
      clock.set({ key = key, left = clock.left(c) })
      clock.send()
      return
   elseif not hold and c.left then
      clock.set({ key = key, deadline = now() + c.left })
      clock.send()
      return
   end
   if hold or c.up or now() < c.deadline then
      return
   end
   c.up = true
   clock.set(c)
   local who = (t.actor == GCT_NetSelf()) and "the host" or GCT_NetName(t.actor)
   GCT_Log("turn timer: time is up for " .. who .. "; the turn ends")
   if gct_chat_note then
      gct_chat_note("Time is up: the turn ends.")
   end
   GCT_GcSend("all", { kind = "clock", left = 0, up = true })
   ifs_freeform_main:NextTurn()
end

-- Player: the host's turn clock.
function clock.player_message(m)
   if m.left ~= nil and (type(m.left) ~= "number" or m.left < 0 or m.left > clock.kMaxSeconds) then
      return
   end
   if m.left == nil then
      gct_clock = nil
   else
      gct_clock = { left = m.left, at = now(), paused = m.paused and true or nil }
   end
   if m.up and gct_chat_note then
      gct_chat_note("Time is up: the turn ends.")
   end
   gct_timer_text_at = nil -- shown again at once
end

-- A card pick's time limit (host: as it opens; player: from the host).
function clock.pick_from(m)
   if type(m) == "table" and m.screen == "card" and type(m.left) == "number" and m.left > 0
      and m.left <= clock.kCardSeconds then
      gct_pick_clock = { left = m.left, at = now() }
   else
      gct_pick_clock = nil
   end
   gct_timer_text_at = nil
end

-- "1:42", or nil when no clock is running.
function clock.text()
   local p = gct_pick_clock
   if p then
      local s = math.ceil(math.max(0, p.left - (now() - p.at)))
      return "card " .. math.floor(s / 60) .. ":" .. string.format("%02d", math.mod(s, 60))
   end
   local left = clock.left(gct_clock)
   if not left then
      return nil
   end
   local s = math.ceil(left)
   return math.floor(s / 60) .. ":" .. string.format("%02d", math.mod(s, 60))
end

-- Every frame: redraws the turn text when the shown second changes.
function clock.refresh()
   local text = clock.text()
   if text == gct_timer_text_at then
      return
   end
   gct_timer_text_at = text
   if gct_player_elem and gct_turn_label then
      gct_turn_label(gct_player_elem) -- only the text, not the whole player panel
   end
end
gct_turn_clock = clock

-- ---- Checking a player's proposal (host) ------------------------------------
-- The values a leader may change on their turn. Everything else (planet
-- owners, the turn, battle results) only changes on the host.
local proposable = { [4] = 1, [5] = 1, [7] = 1, [8] = 1, [9] = 1, [10] = 1, [11] = 1, [12] = 1,
                     [16] = 1, [17] = 1, [18] = 1 }

local function same(a, b)
   if type(a) ~= type(b) then
      return false
   end
   if type(a) ~= "table" then
      return a == b
   end
   for k, v in pairs(a) do
      if not same(v, b[k]) then
         return false
      end
   end
   for k, _ in pairs(b) do
      if a[k] == nil then
         return false
      end
   end
   return true
end

local function has_fleet(fleets, planet, team)
   local f = fleets and fleets[planet]
   return f == team or f == 0
end

local function is_lane(from, to)
   local lanes = ifs_freeform_main.planetDestination and ifs_freeform_main.planetDestination[from]
   if type(lanes) ~= "table" then
      return false
   end
   for _, p in ipairs(lanes) do
      if p == to then
         return true
      end
   end
   return false
end

local function max_tech_cost(i)
   local entry = ifs_purchase_tech_table and ifs_purchase_tech_table[i]
   local most = 0
   if entry and type(entry.cost) == "table" then
      for _, c in pairs(entry.cost) do
         if type(c) == "number" and c > most then
            most = c
         end
      end
   end
   return most
end

-- `start` and `cand` are shared-state tuples. Returns true, or false and why.
function gct_check_proposal(team, start, cand)
   local other = 3 - team
   local main = ifs_freeform_main

   -- Credits: only the acting team spends, and never below zero.
   local s9, c9 = start[9] or {}, cand[9] or {}
   if c9[other] ~= s9[other] then
      return false, "changed the other team's credits"
   end
   local spent = (s9[team] or 0) - (c9[team] or 0)
   if type(c9[team]) ~= "number" or c9[team] < 0 then
      return false, "credits below zero"
   end

   -- Units: only bought for the acting team, only known units, never removed.
   local s10, c10 = start[10] or {}, cand[10] or {}
   if not same(s10[other], c10[other]) then
      return false, "changed the other team's units"
   end
   local unit_cost = 0
   for unit, _ in pairs(s10[team] or {}) do
      if not (c10[team] or {})[unit] then
         return false, "removed a unit"
      end
   end
   for unit, v in pairs(c10[team] or {}) do
      if not (s10[team] or {})[unit] then
         local cost = ifs_purchase_unit_cost and ifs_purchase_unit_cost[unit]
         if v ~= true or type(cost) ~= "number" then
            return false, "bought an unknown unit"
         end
         unit_cost = unit_cost + cost
      end
   end

   -- Bonus cards: only the acting team's, only known cards.
   local s11, c11, s12, c12 = start[11] or {}, cand[11] or {}, start[12] or {}, cand[12] or {}
   if not same(s11[other], c11[other]) or not same(s12[other], c12[other]) then
      return false, "changed the other team's bonuses"
   end
   local tech_max = 0
   for i, v in pairs(c11[team] or {}) do
      if not same(v, (s11[team] or {})[i]) then
         if not (ifs_purchase_tech_table and ifs_purchase_tech_table[i]) then
            return false, "bought an unknown bonus"
         end
         tech_max = tech_max + max_tech_cost(i)
      end
   end
   for _, i in pairs(c12[team] or {}) do
      if i ~= 0 and not (ifs_purchase_tech_table and ifs_purchase_tech_table[i]) then
         return false, "equipped an unknown bonus"
      end
   end
   -- Putting a card into a battle slot costs credits too, and taking one out
   -- gives them back (the game's own prices).
   local tech_refund = 0
   local slots = {}
   for k, _ in pairs(s12[team] or {}) do slots[k] = true end
   for k, _ in pairs(c12[team] or {}) do slots[k] = true end
   for k, _ in pairs(slots) do
      local was, now_card = (s12[team] or {})[k] or 0, (c12[team] or {})[k] or 0
      if was ~= now_card then
         if now_card ~= 0 then
            tech_max = tech_max + max_tech_cost(now_card)
         end
         if was ~= 0 then
            tech_refund = tech_refund + max_tech_cost(was)
         end
      end
   end

   -- Fleets: the other team's are untouched; at most one of ours moved one
   -- lane; any other new fleets are builds on our own planets.
   local sf, cf = start[7] or {}, cand[7] or {}
   local planets = {}
   for p, _ in pairs(sf) do planets[p] = true end
   for p, _ in pairs(cf) do planets[p] = true end
   local gone, new = {}, {}
   for p, _ in pairs(planets) do
      if not (main.planetDestination and main.planetDestination[p]) then
         return false, "a fleet on an unknown planet"
      end
      if has_fleet(sf, p, other) ~= has_fleet(cf, p, other) then
         return false, "changed the other team's fleets"
      end
      local before, after = has_fleet(sf, p, team), has_fleet(cf, p, team)
      if before and not after then table.insert(gone, p) end
      if after and not before then table.insert(new, p) end
   end
   if table.getn(gone) > 1 then
      return false, "moved more than one fleet"
   end
   local moved_to, attack
   if table.getn(gone) == 1 then
      for i = 1, table.getn(new) do
         if not moved_to and is_lane(gone[1], new[i]) then
            moved_to = new[i]
         end
      end
      if not moved_to then
         return false, "moved a fleet where no lane goes"
      end
      if main.planetTeam and main.planetTeam[moved_to] == other or has_fleet(cf, moved_to, other) then
         attack = moved_to -- a battle follows, run by the host
      end
   end
   local builds = 0
   for i = 1, table.getn(new) do
      local p = new[i]
      if p ~= moved_to then
         if not (main.planetTeam and main.planetTeam[p] == team) then
            return false, "built a fleet on a planet it does not own"
         end
         builds = builds + 1
      end
   end
   -- A fleet's price depends on how many the team has; allow the range of
   -- the game's own price list rather than guess which step applied.
   local cheapest, dearest = 0, 0
   if type(ifs_freeform_fleet_cost) == "table" then
      cheapest = nil
      for _, c in pairs(ifs_freeform_fleet_cost) do
         if type(c) == "number" then
            if not cheapest or c < cheapest then cheapest = c end
            if c > dearest then dearest = c end
         end
      end
      cheapest = cheapest or 0
   end

   -- Every credit spent is paid for something, and nothing is free.
   local least = unit_cost + builds * cheapest - tech_refund
   local most = unit_cost + builds * dearest + tech_max
   if spent < least or spent > most then
      return false, "spent " .. spent .. " credits; purchases cost " .. least .. " to " .. most
   end
   return true, nil, attack, attack and gone[1]
end

local function host_handle_proposal(from, m)
   local t = turn_state()
   if not t or t.actor ~= from then
      GCT_Log("rejected changes from " .. GCT_NetName(from) .. ": not their turn")
      return
   end
   if type(m.values) ~= "table" then
      return
   end
   if gct_pick or gct_battle_active() or GCT_KeepGet("battle_live") then
      -- A battle is being set up: the galaxy waits for it, and a reload now
      -- would pull the player out of joining it.
      GCT_Log("ignored changes from " .. GCT_NetName(from) .. " while a battle is set up")
      return
   end
   local fleets_before = ifs_freeform_main.planetFleet
   local cand = gct_shared_state()
   local ignored = {}
   for i, v in pairs(m.values) do
      -- 19 and 22 (the battle to launch, the fleet battle) come with an
      -- attack on a fleet: the game sets them as the fleet arrives. They
      -- are checked below, once the attack is known.
      if not proposable[i] and i ~= 19 and i ~= 22 then
         -- Not theirs to change (a player's galaxy can differ in values such
         -- as 2, the scenario, as it opens): left out, and every value sent
         -- back to them. Sending the whole galaxy here reloaded the player's
         -- galaxy, which sent the same value again: the player kept reloading.
         table.insert(ignored, tostring(i))
      else
         cand[i] = v
      end
   end
   if table.getn(ignored) > 0 then
      GCT_Log("left out changes from " .. GCT_NetName(from) .. " to value(s) " .. table.concat(ignored, ", ") ..
              " (not theirs to change)")
      for _, i in ipairs(ignored) do
         m.values[tonumber(i)] = nil
      end
      GCT_GcResendAll()
   end
   if type(m.cleared) == "table" then
      for i, _ in pairs(m.cleared) do
         if not proposable[i] then
            send_galaxy()
            return
         end
         cand[i] = nil
      end
   end
   local start = GCT_KeepGet("turn_start") or gct_shared_state()
   local ok, why, attack, attack_from = gct_check_proposal(t.team, start, cand)
   if not ok then
      GCT_Log("rejected changes from " .. GCT_NetName(from) .. ": " .. why .. "; sending the galaxy again")
      send_galaxy()
      return
   end
   if (m.values[19] ~= nil or m.values[22] ~= nil) and not attack then
      GCT_Log("rejected changes from " .. GCT_NetName(from) .. ": started a battle without an attack; sending the galaxy again")
      send_galaxy()
      return
   end
   for i, v in pairs(m.values) do
      gct_value_setters[i](v)
   end
   if type(m.cleared) == "table" then
      for i, _ in pairs(m.cleared) do
         gct_value_setters[i](nil)
      end
   end
   if m.values[7] or (m.cleared and m.cleared[7]) then
      gct_rebuild_fleets()
      gct_focus_fleet_change(fleets_before, ifs_freeform_main.planetFleet)
   end
   gct_refresh_player_text()
   host_note_activity(from)
   if attack and m.values[7] and not gct_attack and not ScriptCB_IsScreenInStack("ifs_freeform_battle") then
      -- The player attacked (this proposal moved the fleet): the battle screens run here, with the player
      -- choosing on their own machine.
      GCT_Log(GCT_NetName(from) .. " attacks " .. attack)
      gct_attack = { team = t.team, from = attack_from, to = attack }
      ifs_freeform_main:SelectPlanet(nil, attack)
      ScriptCB_PushScreen("ifs_freeform_battle")
   end
end

-- ---- Bonus cards between different card lists ---------------------------------
-- The galaxy keeps bonus cards by their place in the game's card list: value
-- 11 is each team's owned cards ({[team] = {[place] = true}}), value 12 its
-- battle slots ({[team] = {place or 0, ...}}). The Remaster mod puts a card
-- (surveillance, the game's own sensor_array bonus) in front of the list, so
-- a host with it and a player without it number every card differently.
-- A player keeps these two values in the host's numbering for everything it
-- shares (proposals, checksums, updates) and in its own for its screens. A
-- card the player's game does not have stays in the host's copy, untouched
-- (and a slot holding one shows empty here).
gct_cards = {}

-- This game's card list: card names in order.
function gct_cards.mine()
   local out = {}
   local list = ifs_purchase_tech_table_freeform
   if type(list) == "table" then
      for i = 1, table.getn(list) do
         local c = list[i]
         table.insert(out, type(c) == "table" and tostring(c.bonus or c.name or "?") or "?")
      end
   end
   return out
end

-- host place -> this game's place, and back; nil when the numbering is the
-- same (or this machine is the host).
function gct_cards.maps()
   local host = GCT_KeepGet("host_cards")
   if GCT_NetIsHost() or type(host) ~= "table" then
      return nil
   end
   local mine = gct_cards.mine()
   local by_name = {}
   for i = 1, table.getn(mine) do
      by_name[mine[i]] = by_name[mine[i]] or i
   end
   local h2l, l2h, same = {}, {}, table.getn(host) == table.getn(mine)
   for i = 1, table.getn(host) do
      local l = by_name[host[i]]
      if l then
         h2l[i] = l
         l2h[l] = i
      end
      if l ~= i then
         same = false
      end
   end
   if same then
      return nil
   end
   return h2l, l2h
end

-- Value 11 or 12 in the host's numbering -> this game's.
function gct_cards.to_local(i, v)
   local h2l = gct_cards.maps()
   if not h2l or type(v) ~= "table" then
      return v
   end
   local out = {}
   for team, cards in pairs(v) do
      if type(cards) == "table" then
         out[team] = {}
         for place, x in pairs(cards) do
            if i == 11 and type(place) == "number" then
               if h2l[place] then
                  out[team][h2l[place]] = x
               end
            elseif i == 12 then
               out[team][place] = (type(x) == "number" and x ~= 0) and (h2l[x] or 0) or x
            else
               out[team][place] = x
            end
         end
      else
         out[team] = cards
      end
   end
   return out
end

-- Value 11 or 12 in this game's numbering -> the host's, with the cards this
-- game does not have taken from the host's last copy (`host_v`).
function gct_cards.to_host(i, v, host_v)
   local h2l, l2h = gct_cards.maps()
   if not h2l or type(v) ~= "table" then
      return v
   end
   if type(host_v) ~= "table" then
      host_v = {}
   end
   local out = {}
   for team, cards in pairs(v) do
      if type(cards) == "table" then
         out[team] = {}
         local hv = type(host_v[team]) == "table" and host_v[team] or {}
         for place, x in pairs(cards) do
            if i == 11 and type(place) == "number" then
               if l2h[place] then
                  out[team][l2h[place]] = x
               end
            elseif i == 12 then
               local h = (type(x) == "number" and x ~= 0) and l2h[x] or nil
               local was = hv[place]
               if h then
                  out[team][place] = h
               elseif type(was) == "number" and was ~= 0 and not h2l[was] then
                  out[team][place] = was -- a card this game lacks, still in its slot
               else
                  out[team][place] = (type(x) == "number") and 0 or x
               end
            else
               out[team][place] = x
            end
         end
         if i == 11 then
            for place, x in pairs(hv) do
               if type(place) == "number" and not h2l[place] then
                  out[team][place] = x -- owned, but not a card in this game
               end
            end
         end
      else
         out[team] = cards
      end
   end
   return out
end

-- The host's copies of values 11 and 12, as last received.
function gct_cards.keep_host(i, v)
   if gct_cards.maps() then
      local kept = GCT_KeepGet("cards_host") or {}
      kept[i] = v
      GCT_KeepSet("cards_host", kept)
   end
end

function gct_cards.host_copy(i)
   local kept = GCT_KeepGet("cards_host")
   return type(kept) == "table" and kept[i] or nil
end

-- ---- Live galaxy updates (Phase 5d) ---------------------------------------------
-- The 26 shared values, in the order ifs_freeform_main:SaveState saves them.
-- 3 (local profile names) and 15 (screen to reopen) belong to each machine,
-- so they are left out of syncing and checksums.

function gct_shared_state()
   local m = ifs_freeform_main
   local f = ifs_freeform_fleet or {}
   return {
      m.custom, m.scenario, nil, m.lastSelected, m.lastFleet, m.planetTeam, m.planetFleet,
      m.planetNext, m.teamResources, ifs_purchase_unit_owned,
      gct_cards.to_host(11, ifs_purchase_tech_cards, gct_cards.host_copy(11)),
      gct_cards.to_host(12, ifs_purchase_tech_using, gct_cards.host_copy(12)), m.playerTeam, m.turnNumber, nil, f.turnNumber, f.planetStart,
      f.planetNext, m.launchMission, m.activeBonus, m.winnerTeam, m.fleetBattle,
      m.recentPlanets, m.planetResources, m.battleResources, m.soakMode,
      n = 26,
   }
end

-- Where each shared value lives. nil entries are the per-machine values.
gct_value_setters = {
   function(v) ifs_freeform_main.custom = v end,
   function(v) ifs_freeform_main.scenario = v end,
   nil,
   function(v) ifs_freeform_main.lastSelected = v end,
   function(v) ifs_freeform_main.lastFleet = v end,
   function(v) ifs_freeform_main.planetTeam = v end,
   function(v) ifs_freeform_main.planetFleet = v end,
   function(v) ifs_freeform_main.planetNext = v end,
   function(v) ifs_freeform_main.teamResources = v end,
   function(v) ifs_purchase_unit_owned = v end,
   function(v) gct_cards.keep_host(11, v) ifs_purchase_tech_cards = gct_cards.to_local(11, v) end,
   function(v) gct_cards.keep_host(12, v) ifs_purchase_tech_using = gct_cards.to_local(12, v) end,
   function(v) ifs_freeform_main.playerTeam = v end,
   function(v) ifs_freeform_main.turnNumber = v end,
   nil,
   function(v) if ifs_freeform_fleet then ifs_freeform_fleet.turnNumber = v end end,
   function(v) if ifs_freeform_fleet then ifs_freeform_fleet.planetStart = v end end,
   function(v) if ifs_freeform_fleet then ifs_freeform_fleet.planetNext = v end end,
   function(v) ifs_freeform_main.launchMission = v end,
   function(v) ifs_freeform_main.activeBonus = v end,
   function(v) ifs_freeform_main.winnerTeam = v end,
   function(v) ifs_freeform_main.fleetBattle = v end,
   function(v) ifs_freeform_main.recentPlanets = v end,
   function(v) ifs_freeform_main.planetResources = v end,
   function(v) ifs_freeform_main.battleResources = v end,
   function(v) ifs_freeform_main.soakMode = v end,
}

-- Rebuilds the fleet models from planetFleet, the way ifs_freeform_main.Enter
-- places them. (Planet colours are redrawn every frame from planetTeam.)
function gct_rebuild_fleets()
   local m = ifs_freeform_main
   if not (m.fleetPtr and m.modelMatrix and m.fleetClass and m.planetFleet) then
      return
   end
   for _, ptrs in pairs(m.fleetPtr) do
      for _, entity in pairs(ptrs) do
         DeleteEntity(entity)
      end
   end
   m.fleetPtr = { {}, {} }
   for planet, team in pairs(m.planetFleet) do
      local matrices = m.modelMatrix[planet]
      if matrices then
         if team == 0 then
            m.fleetPtr[1][planet] = CreateEntity(m.fleetClass[1], matrices[1])
            m.fleetPtr[2][planet] = CreateEntity(m.fleetClass[2], matrices[2])
         elseif team == 1 or team == 2 then
            m.fleetPtr[team][planet] = CreateEntity(m.fleetClass[team], matrices[team])
         end
      end
   end
end

-- Shows the current turn and credits on whichever GC screen is open.
function gct_refresh_player_text()
   -- Not before the galaxy is set up (the game's own UpdatePlayerText reads
   -- the team names it makes then; a player still in the waiting room has none).
   if type(ifs_freeform_main.teamName) ~= "table" then
      return
   end
   local screens = { ifs_freeform_fleet, ifs_freeform_purchase_unit, ifs_freeform_purchase_tech,
                     ifs_freeform_battle_mode, ifs_freeform_battle_card }
   for i = 1, table.getn(screens) do
      local sc = screens[i]
      if sc and sc.player then
         ifs_freeform_main:UpdatePlayerText(sc.player)
      end
   end
end

local last_resync_request = -100

local last_soft_resync = -100

-- Out of step: first the host sends every value again and this machine puts
-- them in place (no reload). Only if that does not fix it, the whole galaxy
-- is reloaded.
local function request_resync(why)
   local now = now()
   if now - last_resync_request < 5 then
      return -- one request is enough; the galaxy is on its way
   end
   last_resync_request = now
   local soft = now - last_soft_resync > 20
   local t = turn_state()
   if soft then
      last_soft_resync = now
      GCT_Log("galaxy out of step (" .. why .. "), asking the host for every value again")
   else
      GCT_Log("galaxy still out of step (" .. why .. "), asking the host for the whole galaxy")
   end
   if t and t.seats and t.seats[1] then
      GCT_GcSend(t.seats[1], { kind = "resync", soft = soft })
   end
end

-- The value numbers where `values` differs from this machine's galaxy.
local function differing_values(values)
   local here = gct_shared_state()
   local out = {}
   for i, v in pairs(values) do
      if type(i) == "number" then
         local a, b = { n = 26 }, { n = 26 }
         a[i] = here[i]
         b[i] = v
         if GCT_GcChecksum(a) ~= GCT_GcChecksum(b) then
            table.insert(out, i)
         end
      end
   end
   table.sort(out)
   return table.concat(out, ", ")
end

gct_queued_deltas = {}

-- Player: the updates that came while the galaxy was opening.
function gct_apply_queued_deltas()
   if table.getn(gct_queued_deltas) == 0 or not ScriptCB_IsScreenInStack("ifs_freeform_main") then
      return
   end
   local queued = gct_queued_deltas
   gct_queued_deltas = {}
   GCT_Log("applying " .. table.getn(queued) .. " galaxy update(s) that came while the galaxy was opening")
   for i = 1, table.getn(queued) do
      gct_apply_delta(queued[i])
   end
end

-- Player: applies one live update from the host.
function gct_apply_delta(m)
   if type(m.seq) ~= "number" or type(m.values) ~= "table" or type(m.sum) ~= "string" then
      GCT_Log("ignored a malformed galaxy update")
      return
   end
   if not ScriptCB_IsScreenInStack("ifs_freeform_main") then
      -- Not on the galaxy map yet (it is opening): kept and applied once it
      -- is up. Dropping them left this machine with an old galaxy.
      if table.getn(gct_queued_deltas) < 64 then
         table.insert(gct_queued_deltas, m)
      end
      return
   end
   local last = GCT_KeepGet("delta_seq")
   if last and m.seq ~= last + 1 then
      request_resync("update " .. m.seq .. " came after " .. last)
      return
   end
   GCT_KeepSet("delta_seq", m.seq)

   -- While this player is acting, a value it changed and has not yet had
   -- confirmed is newer than the host's copy, so the host's copy is skipped.
   -- Everything else (like the other team's credits) comes from the host.
   local t = turn_state()
   local acting = t and t.actor == GCT_NetSelf() and not gct_waiting_for_host
   local changed = acting and GCT_GcLocalChanges(gct_shared_state()) or {}
   local function mine(i)
      return acting and proposable[i] and changed[i]
   end

   if m.full then
      local diff = differing_values(m.values)
      GCT_Log("every value from the host; different here: " .. (diff ~= "" and diff or "none"))
   end
   local fleets_before = ifs_freeform_main.planetFleet
   local fleets_changed = false
   local turn_changed = m.values[13] ~= nil and m.values[13] ~= ifs_freeform_main.playerTeam
   for i, v in pairs(m.values) do
      local set = type(i) == "number" and gct_value_setters[i]
      if set and not mine(i) then
         set(v)
         if i == 7 then
            fleets_changed = true
         end
      end
   end
   if type(m.cleared) == "table" then
      for i, _ in pairs(m.cleared) do
         local set = type(i) == "number" and gct_value_setters[i]
         if set and not mine(i) then
            set(nil)
            if i == 7 then
               fleets_changed = true
            end
         end
      end
   end
   if fleets_changed then
      gct_rebuild_fleets()
      gct_focus_fleet_change(fleets_before, ifs_freeform_main.planetFleet)
   end
   if turn_changed then
      -- The same screen change the host's NextTurn makes: back to the map,
      -- then the human team's screen or the AI's (which only watches here).
      gct_versus_controllers()
      ifs_freeform_main:SetActiveTeam(ifs_freeform_main.playerTeam)
      ScriptCB_PopScreen("ifs_freeform_main")
      if ifs_freeform_main.joystick then
         ScriptCB_PushScreen("ifs_freeform_fleet")
      else
         ScriptCB_PushScreen("ifs_freeform_ai")
      end
   end
   gct_refresh_player_text()

   if acting and next(changed) ~= nil then
      -- The host's values become the starting point for everything except this
      -- player's unsent changes, so they are not sent back as if the player
      -- made them. The checksum is checked again once the turn has passed.
      GCT_GcProposeState(gct_shared_state(), nil, true, changed)
      return
   end
   if GCT_KeepGet("battle_live") then
      return -- back from a battle: the host sends the whole galaxy next
   end
   if gct_mirroring then
      -- Showing the host's battle screens changes this machine's active team
      -- and battle values for display; the battle's own galaxy follows.
      return
   end
   local now_state = gct_shared_state()
   -- The host's values are the new starting point for this player's proposals.
   GCT_GcProposeState(now_state, nil, true)
   local sum = GCT_GcChecksum(now_state)
   if sum ~= m.sum then
      request_resync("checksum " .. tostring(sum) .. " instead of " .. m.sum)
   end
end

-- The camera goes to a fleet that just moved or was built, like the game does
-- for the AI; the rest of the time everyone can look around freely.
function gct_focus_fleet_change(before, after)
   before = before or {}
   for planet, team in pairs(after or {}) do
      if before[planet] ~= team then
         MoveCameraToEntity(planet)
         return
      end
   end
end

-- ---- Messages -------------------------------------------------------------------

-- Cleans text from the network before it is shown: printable ASCII, 20 chars.
local function clean_name(s)
   if type(s) ~= "string" then
      return "Player"
   end
   s = string.gsub(s, "[^%w%s%p]", "?")
   return string.sub(s, 1, 20)
end

-- Checks a turn message from the host. Anything odd rejects the whole message.
local function valid_turn(m)
   if type(m.turn) ~= "number" or (m.team ~= 1 and m.team ~= 2) or type(m.actor) ~= "string" or
      type(m.seats) ~= "table" or type(m.names) ~= "table" then
      return false
   end
   local n = table.getn(m.seats)
   if n < 1 or n > 64 then
      return false
   end
   for i = 1, n do
      if type(m.seats[i]) ~= "string" then
         return false
      end
   end
   if m.teams ~= nil and type(m.teams) ~= "table" then
      return false
   end
   if m.root ~= nil and not (type(m.root) == "string" and string.len(m.root) <= 20 and string.find(m.root, "^%d+$")) then
      m.root = nil
   end
   for id, name in pairs(m.names) do
      m.names[id] = clean_name(name)
   end
   return true
end

function gct_on_gc_message(from, m)
   if GCT_NetIsHost() then
      if m.kind == "end_turn" then
         local t = turn_state()
         if not t or t.actor ~= from then
            GCT_Log("rejected end_turn from " .. GCT_NetName(from) .. ": not their turn")
            return
         end
         if not ScriptCB_IsScreenInStack("ifs_freeform_main") then
            GCT_Log("rejected end_turn: the host is not on the galaxy map")
            return
         end
         GCT_Log(GCT_NetName(from) .. " ended their turn")
         ifs_freeform_main:NextTurn()
      elseif m.kind == "propose" then
         host_handle_proposal(from, m)
      elseif m.kind == "alive" then
         host_note_activity(from)
      elseif m.kind == "resync" then
         if m.soft == true then
            GCT_Log(GCT_NetName(from) .. " is out of step; sending every value again")
            GCT_GcResendAll()
         else
            GCT_Log(GCT_NetName(from) .. " asked for the whole galaxy again")
            send_galaxy()
         end
      elseif m.kind == "galaxy_ready" then
         if not gct_loaded[from] then
            gct_loaded[from] = true
            GCT_Log(GCT_NetName(from) .. " has the galaxy open")
         end
      elseif m.kind == "pick_done" then
         gct_host_pick_message(from, m)
      elseif m.kind == "view" then
         local t = turn_state()
         if t and t.actor == from and type(m.planet) == "string" then
            GCT_GcSend("all", { kind = "view", planet = m.planet }) -- passed on to the others
            gct_apply_view(m.planet)
         end
      elseif m.kind == "battle_ready" then
         gct_battle_note_ready(from)
      elseif m.kind == "battle_seek" then
         gct_battle_note_seek(from)
      elseif m.kind == "battle_loaded" or m.kind == "battle_left" or m.kind == "battle_out" then
         -- Sent to a battle that has already ended here; nothing to do.
      else
         GCT_Log("ignored message \"" .. tostring(m.kind) .. "\" from a player")
      end
      return
   end

   -- Player side: only the host sends these (the mod accepts nothing else).
   local host = host_id()
   if host and from ~= host then
      return
   end
   if m.kind == "battle" or m.kind == "battle_soon" or m.kind == "battle_off" or m.kind == "battle_prep" then
      gct_battle_message(from, m)
   elseif m.kind == "bscreen" then
      clock.pick_from(m)
      gct_player_battle_screen(m)
   elseif m.kind == "bpick" then
      clock.pick_from(nil)
      gct_player_battle_pick(m)
   elseif m.kind == "bscreen_end" then
      clock.pick_from(nil)
      gct_mirror_end()
   elseif m.kind == "clock" then
      clock.player_message(m)
   elseif m.kind == "view" then
      gct_apply_view(m.planet)
   elseif m.kind == "delta" then
      gct_apply_delta(m)
   elseif m.kind == "turn" then
      if not valid_turn(m) then
         GCT_Log("ignored a malformed turn message from the host")
         return
      end
      local was = turn_state()
      gct_waiting_for_host = nil
      GCT_KeepSet("turn", m)
      gct_note_my_side(was, m)
      gct_note_captain(was, m)
      GCT_BattleIgnoreResult(true) -- battle results come in the host's galaxy
      if m.actor == GCT_NetSelf() and not (was and was.actor == GCT_NetSelf()) then
         -- Our turn starts: proposals count from the galaxy as it is now.
         GCT_GcProposeState(gct_shared_state(), nil, true)
         if gct_versus_controllers() and ScriptCB_IsScreenInStack("ifs_freeform_ai") then
            ifs_freeform_main:SetActiveTeam(ifs_freeform_main.playerTeam)
            ScriptCB_PopScreen("ifs_freeform_main")
            ScriptCB_PushScreen("ifs_freeform_fleet")
         end
      end
      gct_refresh_player_text()
      GCT_Log("turn " .. m.turn .. ": " .. (m.actor == "" and "AI" or
              (m.actor == GCT_NetSelf() and "your turn" or (m.names[m.actor] or "?") .. "'s turn")) ..
              (m.warn and " (idle warning)" or ""))
   end
end

function gct_on_net_event(kind, peer, text)
   GCT_Log("net " .. kind .. " from peer " .. peer .. ": " .. text)
   if GCT_NetIsHost() then
      if kind == "joined" then
         host_player_joined(peer)
      elseif kind == "left" then
         host_player_left(peer)
      end
   elseif kind == "left" then
      GCT_KeepSet("turn", nil) -- the host is gone; play goes back to normal
      GCT_BattleIgnoreResult(false)
      gct_waiting_for_host = nil
   end
end


-- ---- Battles (Phase 6) ---------------------------------------------------------
-- A Galactic Conquest battle becomes a multiplayer battle hosted by the host,
-- through the same game functions the multiplayer menus use. The host's game
-- creates the session; its ID and password go to the players over the mod's
-- own connection, and each player's game joins it from the game's own
-- server browser.

local battle -- the battle being set up on this machine, if any
-- The online part started early, while the bonus cards are being picked
-- (logging in, and on the host the battle session), so the battle can load as
-- soon as the last card is played.
local battle_pre
local pre_drop -- below

local function battle_log(text)
   GCT_Log("battle: " .. text)
end

local function battle_rules()
   local r = GCT_Config("BattleRules")
   if r == "mp" then
      return "mp"
   end
   return "metagame"
end

local function battle_password()
   local letters = "abcdefghijkmnpqrstuvwxyz23456789"
   local out = ""
   for i = 1, 10 do
      local k = math.random(1, string.len(letters))
      out = out .. string.sub(letters, k, k)
   end
   return out
end

-- The battle's name in the server list: players find it there by this name
-- (they know the password; the name shows 4 of its 10 letters).
local function battle_session_name(pass)
   if string.len(pass or "") < 10 then
      return "Galactic Conquest" -- the testing password (see battle_password)
   end
   return "Galactic Conquest " .. string.upper(string.sub(pass or "", 7, 10))
end

-- [Net] SoloOnline=1 in gct.ini (for testing): a host on its own still
-- fights its battles as an online game, as it would with players in.
local function players_connected()
   local t = turn_state()
   if t and t.seats and table.getn(t.seats) > 1 then
      return true
   end
   return t and GCT_Config("SoloOnline") == "1" or false
end

-- Leaves the multiplayer setup and goes back to the galaxy as it was.
-- Host: the battle is called off before it starts (a player never made it
-- in). Nobody plays it: everyone leaves the session and the galaxy goes back
-- to before the attack, so the attacker can try again.
local function battle_call_off(why)
   battle_log("called off (" .. why .. "); back to before the attack")
   local attack = battle and battle.attack
   battle = nil
   if ScriptCB_CancelLobby then ScriptCB_CancelLobby() end
   if ScriptCB_CloseNetShell then ScriptCB_CloseNetShell(1) end
   if ScriptCB_CancelLogin then ScriptCB_CancelLogin() end
   if ScriptCB_SetInNetGame then ScriptCB_SetInNetGame(nil) end
   ScriptCB_SetGameRules("metagame")
   GCT_KeepSet("battle_live", nil)
   GCT_KeepSet("net_open", nil)
   GCT_GcSend("all", { kind = "battle_off", called_off = true })
   gct_attack = attack
   ifs_freeform_main.activeBonus = {}
   ifs_freeform_main.launchMission = nil
   gct_host_cancel_attack()
end

-- Player: while the mod joins the host's battle through the game's own server
-- browser, the browser is covered: its list, buttons and filters are hidden,
-- "Joining the host's battle..." shows instead, and it takes no input (keys,
-- mouse, or Cancel on the game's busy popup). The mod does the join itself.
function gct_join_cover(on)
   local s = ifs_mp_sessionlist
   if type(s) ~= "table" or not IFObj_fnSetVis or not IFObj_fnGetVis then
      return
   end
   if on and not s.gct_cover and NewIFContainer and NewIFText and AddIFObjContainer then
      local box = NewIFContainer({ ScreenRelativeX = 0.5, ScreenRelativeY = 0.4 })
      box.text = NewIFText({ font = "gamefont_large", textw = 600, texth = 40, x = -300, y = -20,
                             halign = "hcenter", valign = "vcenter", nocreatebackground = 1,
                             string = "" })
      s.gct_cover = box
      AddIFObjContainer(box, "ifs_mp_sessionlist.gct_cover")
      IFText_fnSetUString(box.text, ScriptCB_tounicode("Joining the host's battle..."))
      IFObj_fnSetVis(box, nil)
   end
   if on then
      s.gct_hid = s.gct_hid or {}
      for k, v in pairs(s) do
         if type(v) == "table" and v.cp and k ~= "gct_cover" and IFObj_fnGetVis(v) then
            IFObj_fnSetVis(v, nil)
            s.gct_hid[k] = true
         end
      end
      if s.gct_cover then
         IFObj_fnSetVis(s.gct_cover, 1)
      end
      if type(Popup_Busy) == "table" then
         Popup_Busy.bNoCancel = 1
         Popup_Busy.gct_cover = true
         if type(Popup_Busy.buttons) == "table" then
            IFObj_fnSetVis(Popup_Busy.buttons, nil)
         end
      end
   elseif s.gct_hid then
      for k, _ in pairs(s.gct_hid) do
         if type(s[k]) == "table" then
            IFObj_fnSetVis(s[k], 1)
         end
      end
      s.gct_hid = nil
      if s.gct_cover then
         IFObj_fnSetVis(s.gct_cover, nil)
      end
      if type(Popup_Busy) == "table" and Popup_Busy.gct_cover then
         Popup_Busy.gct_cover = nil
         Popup_Busy.bNoCancel = nil
      end
   end
end

-- The browser's own input does nothing while it is covered; its Update
-- covers again whatever the browser showed this frame.
if type(ifs_mp_sessionlist) == "table" and not ifs_mp_sessionlist.gct_wrapped then
   ifs_mp_sessionlist.gct_wrapped = true
   for _, name in ipairs({ "Input_Accept", "Input_Back", "Input_KeyDown", "Input_GeneralUp", "Input_GeneralDown",
                           "Input_GeneralLeft", "Input_GeneralRight", "Input_LTrigger", "Input_RTrigger",
                           "Input_Misc", "Input_Misc2" }) do
      local stock = ifs_mp_sessionlist[name]
      if type(stock) == "function" then
         ifs_mp_sessionlist[name] = function(this, a, b, c)
            if gct_browser_open then
               return
            end
            return stock(this, a, b, c)
         end
      end
   end
   if type(ifs_mp_sessionlist.Update) == "function" then
      local stock_update = ifs_mp_sessionlist.Update
      ifs_mp_sessionlist.Update = function(this, dt)
         stock_update(this, dt)
         if gct_browser_open then
            gct_join_cover(true)
         end
      end
   end
end

-- Player: closes the game's own server browser and lobby screens if the mod
-- opened them, back to the galaxy.
function gct_battle_close_browser()
   if not gct_browser_open then
      return
   end
   gct_browser_open = nil
   gct_join_cover(false)
   if Popup_Busy and Popup_Busy.fnActivate then
      Popup_Busy:fnActivate(nil)
   end
   if ScriptCB_IsScreenInStack then
      for i = 1, 3 do
         if ScriptCB_IsScreenInStack("ifs_mp_lobby_quick") or ScriptCB_IsScreenInStack("ifs_mp_sessionlist") then
            ScriptCB_PopScreen()
         end
      end
   end
   if ScriptCB_CancelSessionList then ScriptCB_CancelSessionList() end
   if ScriptCB_ClearError then ScriptCB_ClearError() end -- a cancelled join's error
end

local function battle_fail(why)
   battle_log("could not start (" .. why .. "); the battle is played here, single player")
   battle_pre = nil
   local role = battle and battle.role
   battle = nil
   gct_battle_close_browser()
   if ScriptCB_CancelLobby then ScriptCB_CancelLobby() end
   if ScriptCB_CloseNetShell then ScriptCB_CloseNetShell(1) end
   if ScriptCB_CancelLogin then ScriptCB_CancelLogin() end
   ScriptCB_SetGameRules("metagame")
   GCT_KeepSet("battle_live", nil)
   if role == "host" then
      GCT_GcSend("all", { kind = "battle_off" })
      gct_stock_enter_mission()
   end
end

-- The game saves each battle's setup (the units each side bought, the planet)
-- just before the battle; the host passes it on so every player's game uses
-- the same limits.
local last_mission_setup
gct_stock_save_mission_setup = gct_stock_save_mission_setup or ScriptCB_SaveMissionSetup
ScriptCB_SaveMissionSetup = function(setup)
   last_mission_setup = setup
   return gct_stock_save_mission_setup(setup)
end

local function safe_word(v)
   return type(v) == "string" and string.len(v) <= 48 and string.find(v, "^[%w_]+$") ~= nil
end

-- Keeps only names, numbers and true/false, up to `depth` tables deep.
local function clean_setup(v, depth, budget)
   if type(v) == "number" or type(v) == "boolean" then
      return v
   end
   if safe_word(v) then
      return v
   end
   if type(v) ~= "table" or depth <= 0 then
      return nil
   end
   local out = {}
   for k, item in pairs(v) do
      budget.n = budget.n - 1
      if budget.n < 0 then
         return out
      end
      if type(k) == "number" or safe_word(k) then
         out[k] = clean_setup(item, depth - 1, budget)
      end
   end
   return out
end

local function clean_bonus(b)
   local out = {}
   if type(b) == "table" then
      for team = 1, 2 do
         if safe_word(b[team]) then
            out[team] = b[team]
         end
      end
   end
   return out
end

-- Each machine sets its own faction. With metagame rules on, the game's side
-- select "Auto" choice puts the player on that faction's team, the way the
-- original game planned online Galactic Conquest battles.
local function battle_set_side()
   local t = turn_state()
   local team = t and t.teams and t.teams[GCT_NetSelf()]
   local code = team and ifs_freeform_main.teamCode and ifs_freeform_main.teamCode[team]
   if type(code) == "string" and GCT_Config("MetagameSide") == "0" then
      GCT_KeepSet("battle_side", code)
      battle_log("MetagameSide=0: the faction is not set for the game (a test); team " .. team .. " (" .. code .. ")")
   elseif type(code) == "string" then
      ScriptCB_MetagameSetSide(0, code)
      GCT_KeepSet("battle_side", code)
      battle_log("this machine fights for team " .. team .. " (" .. code .. ")")
   else
      battle_log("no faction found for this machine; the game will pick a team")
   end
end

local function battle_step(step)
   battle.step = step
   battle.since = now()
   battle_log(step)
end

local function battle_timed_out(seconds)
   return now() - battle.since > seconds
end

-- Login and the network shell, the same calls the multiplayer menu makes.
local function battle_login_tick(next_step)
   if battle.step == "login" then
      local done = ScriptCB_IsLoginDone()
      if done == 1 then
         ScriptCB_OpenNetShell(1)
         battle_step(next_step)
      elseif done == -1 then
         battle_fail("online login failed")
      elseif battle_timed_out(30) then
         battle_fail("online login timed out")
      end
      return true
   end
   return false
end

local function battle_begin_login()
   GCT_KeepSet("net_open", true)
   ScriptCB_SetConnectType("wan")
   ScriptCB_StartLogin()
   battle_step("login")
end

function gct_battle_start_host()
   local attack = gct_attack
   gct_attack = nil
   gct_pick = nil
   gct_last_bscreen = nil
   battle = { role = "host", pass = battle_password(), map = ifs_freeform_main.launchMission, attack = attack }
   battle_log("hosting " .. tostring(battle.map) .. " for " .. (table.getn(turn_state().seats) - 1) .. " player(s)")
   local codes = ifs_freeform_main.teamCode or {}
   local era = { rep = "clone wars", cis = "clone wars", all = "civil war", imp = "civil war" }
   if era[codes[1]] and era[codes[2]] and era[codes[1]] ~= era[codes[2]] then
      battle_log("cross-era matchup " .. codes[1] .. " vs " .. codes[2] .. " (test: does the map load both sides?)")
   end
   for _, peer in ipairs(turn_state().seats) do
      if peer ~= GCT_NetSelf() then
         GCT_GcSend(peer, { kind = "battle_soon", map = tostring(battle.map) })
      end
   end
   local p = battle_pre
   if p and p.role == "host" and p.map == battle.map then
      battle_pre = nil
      battle.pass = p.pass
      battle_log("the online setup was started during the cards (" .. p.step .. ")")
      if p.step == "ready" or p.step == "session" then
         battle_step("session") -- sends the players in as soon as the session is there
      elseif p.step == "create" then
         battle_step("create")
      else
         battle_step("login") -- already logging in
      end
      return
   end
   pre_drop("the battle is on another map")
   battle_begin_login()
end

-- Tickets: the map's count times the game's ticket multiplier for the rules
-- the battle uses. Other mods' options can set that multiplier (150% with the
-- Remaster mod and the v1.3 patch: 225 tickets instead of 150); stock Galactic
-- Conquest is 100%. Host only, after the battle's rules are set; the old value
-- comes back on the galaxy (gct_ticket_mult_restore).
function gct_ticket_mult_battle()
   local prefs = ScriptCB_GetNetGameDefaults()
   if type(prefs) ~= "table" or type(prefs.iCONMult) ~= "number" or
      (prefs.iCONMult == 100 and (prefs.iDMMult == nil or prefs.iDMMult == 100)) then
      return
   end
   if not GCT_KeepGet("ticket_mult_was") then
      GCT_KeepSet("ticket_mult_was", { con = prefs.iCONMult, dm = prefs.iDMMult, rules = battle_rules() })
   end
   battle_log("ticket multiplier " .. prefs.iCONMult .. "% (another mod's setting); 100% for this battle")
   prefs.iCONMult = 100
   prefs.iDMMult = 100
   ScriptCB_SetNetGameDefaults(prefs)
end

-- Back on the galaxy (its rules are the battle's): the multiplier as it was.
function gct_ticket_mult_restore()
   local was = GCT_KeepGet("ticket_mult_was")
   local prefs = type(was) == "table" and was.rules == "metagame" and ScriptCB_GetNetGameDefaults()
   if type(prefs) == "table" then
      prefs.iCONMult = was.con
      prefs.iDMMult = was.dm
      ScriptCB_SetNetGameDefaults(prefs)
      battle_log("ticket multiplier back to " .. tostring(was.con) .. "%")
   end
   GCT_KeepSet("ticket_mult_was", nil)
end

-- The galaxy hands its screens to one controller (ScriptCB_SetHotController,
-- in ifs_freeform_main's SetActiveTeam) and only gives that back when the
-- galaxy is left for the menus. An online battle starts from the galaxy, so
-- the battle began with the controller still held, as no battle from the
-- multiplayer menu does; the host's aim felt slow and dull there. Given back
-- before the battle, as leaving the galaxy does. The galaxy takes it again
-- when it opens after the battle. [Net] HotController=keep in gct.ini skips
-- this (a test).
local function battle_release_controller()
   if ScriptCB_SetHotController and GCT_Config("HotController") ~= "keep" then
      ScriptCB_SetHotController(nil)
      battle_log("galaxy controller hold released for the battle")
   end
end

-- Host: creates the battle's game and opens its session (the calls the
-- multiplayer menu makes).
local function host_create_game(map, pass)
   ScriptCB_SetAmHost(1)
   ScriptCB_SetDedicated(nil)
   ScriptCB_SetGameName(battle_session_name(pass))
   local prefs = ScriptCB_GetNetGameDefaults()
   if type(prefs) == "table" then
      -- The player counts (iNumPlayers, iMaxPlayers) stay the game's own. An
      -- older MPGC hid its games by listing 0 players, and the server list
      -- froze every game that read such an entry.
      -- Room in the battle for every player in the galaxy, if the game's own
      -- count is lower (games of more than its usual 26).
      local t = turn_state()
      local n = t and type(t.seats) == "table" and table.getn(t.seats) or 0
      if n > 0 and type(prefs.iNumPlayers) == "number" and prefs.iNumPlayers < n then
         prefs.iNumPlayers = math.min(64, n)
      end
      if n > 0 and type(prefs.iMaxPlayers) == "number" and prefs.iMaxPlayers < n then
         prefs.iMaxPlayers = math.min(64, n)
      end
      prefs.PasswordStr = pass
      -- Public (listed in the server browser, behind the password). A private
      -- session never connected a player over the internet, while the same
      -- player joined a public match from the same host at once: the game's
      -- online service seems to link players only to listed sessions.
      prefs.bIsPrivate = 0
      -- [Net] BattlePrefs=0 in gct.ini (a test): the game's own settings
      -- otherwise, as a match hosted from the multiplayer menu.
      local stock = GCT_Config("BattlePrefs") == "0"
      -- Teams are not balanced by the server: with that on, the first
      -- player in gets team 1, whatever the map calls team 1. Off, each
      -- machine's "Auto" side choice uses its own faction.
      if not stock then prefs.bAutoAssignTeams = 0 end
      if stock then
         battle_log("BattlePrefs=0: bots, warmup and team balance left as the game has them (a test)")
      elseif not prefs.iNumBots or prefs.iNumBots < 16 then
         prefs.iNumBots = 16 -- AI fills both armies
      end
      local bots = tonumber(GCT_Config("BattleBots") or "")
      if bots and bots >= 0 and bots <= 32 and not stock then
         prefs.iNumBots = math.floor(bots) -- [Net] BattleBots in gct.ini (a test)
      end
      -- The battle waits for everyone to load, up to this long; the mod
      -- starts it as soon as they have (mission.lua).
      if not stock then prefs.iWarmUp = 120 end
      ScriptCB_SetNetGameDefaults(prefs)
      local shown = {}
      for k, v in pairs(prefs) do
         if k ~= "PasswordStr" and (type(v) == "number" or type(v) == "boolean") then
            table.insert(shown, tostring(k) .. "=" .. tostring(v))
         end
      end
      table.sort(shown)
      battle_log("game settings " .. table.concat(shown, " ") .. ", rules " .. battle_rules())
   end
   battle_set_side()
   ScriptCB_SetGameRules(battle_rules())
   gct_ticket_mult_battle()
   ScriptCB_SetMissionNames(map, nil)
   battle_release_controller()
   if GCT_Config("MissionSetup") == "0" and ScriptCB_ClearMissionSetup then
      ScriptCB_ClearMissionSetup() -- [Net] MissionSetup=0 in gct.ini (a test)
      battle_log("MissionSetup=0: the galaxy's battle setup (units bought, planet) cleared for this battle (a test)")
   end
   ScriptCB_BeginLobby()
end

-- ---- Early setup, during the bonus cards ----

local function pre_step(step)
   battle_pre.step = step
   battle_pre.since = now()
   battle_log("early setup: " .. step)
end

local function pre_timed_out(seconds)
   return now() - battle_pre.since > seconds
end

-- Gives the early setup up; the battle then does it all after the cards.
pre_drop = function(why)
   if not battle_pre then
      return
   end
   battle_log("early setup stopped (" .. why .. ")")
   battle_pre = nil
   if ScriptCB_CancelLobby then ScriptCB_CancelLobby() end
   if ScriptCB_CloseNetShell then ScriptCB_CloseNetShell(1) end
   if ScriptCB_CancelLogin then ScriptCB_CancelLogin() end
   if ScriptCB_SetInNetGame then ScriptCB_SetInNetGame(nil) end
   ScriptCB_SetGameRules("metagame")
   GCT_KeepSet("net_open", nil)
end

local function pre_begin(role)
   battle_pre = { role = role }
   if role == "host" then
      battle_pre.pass = battle_password()
      battle_pre.map = ifs_freeform_main.launchMission
   end
   GCT_KeepSet("net_open", true)
   ScriptCB_SetConnectType("wan")
   ScriptCB_StartLogin()
   pre_step("login")
end

-- Host: the bonus cards are on screen (the battle's map is known). Starts the
-- online setup and tells the players to log in too.
function gct_battle_prepare()
   if battle or battle_pre or not (GCT_NetIsHost() and turn_state() and players_connected() and GCT_BattleReady())
      or type(ifs_freeform_main.launchMission) ~= "string" then
      return
   end
   pre_begin("host")
   GCT_GcSend("all", { kind = "battle_prep" })
end

local function pre_tick()
   if not battle_pre or battle then
      return
   end
   local p = battle_pre
   if p.step == "login" then
      local done = ScriptCB_IsLoginDone()
      if done == 1 then
         ScriptCB_OpenNetShell(1)
         pre_step(p.role == "host" and "create" or "ready")
      elseif done == -1 then
         pre_drop("online login failed")
      elseif pre_timed_out(30) then
         pre_drop("online login timed out")
      end
   elseif p.step == "create" then
      host_create_game(p.map, p.pass)
      pre_step("session")
   elseif p.step == "session" then
      ScriptCB_UpdateLobby(nil)
      local id = GCT_BattleSession()
      if id then
         p.session = id
         pre_step("ready")
      elseif pre_timed_out(30) then
         pre_drop("no session was created")
      end
   elseif p.step == "ready" then
      if p.role == "host" then
         ScriptCB_UpdateLobby(nil)
      end
      if pre_timed_out(300) then
         pre_drop("no battle came")
      end
   end
end

local function battle_host_tick()
   if battle_login_tick("create") then
      return
   end
   if battle.step == "create" then
      host_create_game(battle.map, battle.pass)
      battle_step("session")
   elseif battle.step == "session" then
      ScriptCB_UpdateLobby(nil)
      local id = GCT_BattleSession()
      if id then
         battle.session = id
         local t = turn_state()
         local msg = { kind = "battle", session = id, pass = battle.pass, mode = t.mode,
                       setup = last_mission_setup, bonus = ifs_freeform_main.activeBonus,
                       units = gct_battle_units_max() }
         GCT_KeepSet("battle_units_max", msg.units) -- room for them (mission_early.lua)
         -- Voice distances for this map, the same for everyone.
         if GCT_VoiceMapDistances then
            local full, range, walls = GCT_VoiceMapDistances(tostring(battle.map))
            msg.voice = { full = full, range = range, walls = walls and true or false }
         end
         local players = {}
         for _, peer in ipairs(t.seats) do
            if peer ~= GCT_NetSelf() then
               table.insert(players, peer)
               GCT_GcSend(peer, msg)
            end
         end
         GCT_KeepSet("battle_live", { host = GCT_NetSelf(), players = players, teams = t.teams, mode = t.mode,
                                      host_team = t.teams and t.teams[GCT_NetSelf()], msg = msg,
                                      codes = ifs_freeform_main.teamCode, voice = msg.voice,
                                      rules = gct_battle_rules() })
         battle_log("session ready, players told to join")
         battle.ready = {}
         battle_step("wait")
      elseif battle_timed_out(30) then
         battle_fail("no session was created")
      end
   elseif battle.step == "wait" then
      -- Everyone loads together: wait until each player is in the session.
      ScriptCB_UpdateLobby(nil)
      local all, near = true, true
      for _, peer in ipairs(turn_state().seats) do
         if peer ~= GCT_NetSelf() and not battle.ready[peer] then
            all = false
            if not (battle.seeking and battle.seeking[peer]) then
               near = false
            end
         end
      end
      if not all and near then
         -- Everyone is in the session or looking for it in the server list.
         -- A game may only be listed once it has started, so after a while
         -- start it; they join it as players join any running game.
         battle.near_at = battle.near_at or now()
         if now() - battle.near_at > 15 then
            battle_log("players are still looking for the battle in the server list; starting it so it is listed")
            battle_step("launch")
            return
         end
      end
      if all then
         -- Each player said they joined; start once their game has actually
         -- connected to this session (their name is in the game's own player
         -- list). Over the internet that takes longer than the message.
         battle.all_at = battle.all_at or now()
         local missing
         if GCT_BattleTableHas then
            for _, peer in ipairs(turn_state().seats) do
               if peer ~= GCT_NetSelf() and GCT_BattleTableHas(peer) == false then
                  missing = missing or peer
               end
            end
         end
         local waited = now() - battle.all_at
         if not missing then
            if waited > 0.5 then
               battle_log("everyone is in the game's player list after " .. math.floor(waited) .. " s")
            end
            battle_step("launch")
         elseif waited > 20 then
            battle_log(GCT_NetName(missing) .. " is not in the game's player list after 20 s; starting anyway")
            GCT_BattleTableLog()
            battle_step("launch")
         elseif waited - (battle.table_logged or 0) >= 5 then
            battle.table_logged = waited
            battle_log("waiting for " .. GCT_NetName(missing) .. "'s game to connect")
            GCT_BattleTableLog()
         end
      elseif not near and battle_timed_out(30) then
         -- A battle never starts without everyone.
         battle_call_off("not every player was in the session after 30 s")
      elseif battle_timed_out(90) then
         battle_call_off("not every player found the battle in 90 s")
      end
   elseif battle.step == "launch" then
      -- The players are in the session and load as soon as the host starts.
      if not battle.rema_packed then
         battle.rema_packed = true
         gct_rema_pack_save()
         battle_release_controller() -- again: the cards screen may have taken it
         if GCT_Config("MissionSetup") == "0" and ScriptCB_ClearMissionSetup then
            ScriptCB_ClearMissionSetup() -- again: the cards save it before the battle
            battle_log("MissionSetup=0: battle setup cleared again before the launch (a test)")
         end
      end
      ScriptCB_UpdateLobby(nil)
      ScriptCB_LaunchLobby()
      if battle_timed_out(60) then
         battle_fail("the battle did not launch")
      end
   end
end

-- The Remaster mod keeps its settings in the galaxy save while a battle runs:
-- its own battle start (ScriptCB_EnterMission) puts a settings table in front
-- of the galaxy, its battle script takes it out, and its "quit to the menus"
-- puts it back for the menus to take out again. An online battle starts from
-- the multiplayer lobby instead, so the table was never there: the quit saved
-- nothing in front of the galaxy, the menus did not take it out, and the
-- galaxy read every value one place off (its start-up script failed and the
-- game was left with no galaxy). Done here as Remaster's battle start does.
function gct_rema_pack_save()
   if GCT_Config("GalaxyState") == "0" and ScriptCB_IsMetagameStateSaved and ScriptCB_IsMetagameStateSaved() then
      -- [Net] GalaxyState=0 in gct.ini (a test): the battle starts with no
      -- galaxy saved, as a match from the multiplayer menu does. The galaxy
      -- does not come back after this battle.
      if type(rema_database) == "table" then
         ScriptCB_SaveMetagameState({ isRemaDatabase = true, data = rema_database.data,
                                      scripts_IF = rema_database.scripts_IF, scripts_IG = rema_database.scripts_IG })
      elseif ScriptCB_ClearMetagameState then
         ScriptCB_ClearMetagameState()
      end
      GCT_Log("battle: GalaxyState=0: no galaxy saved during this battle (a test; quit the game after it)")
      return
   end
   if type(rema_database) ~= "table" or not ScriptCB_IsMetagameStateSaved or not ScriptCB_IsMetagameStateSaved() then
      return
   end
   local function pack(...)
      return arg
   end
   local v = pack(ScriptCB_LoadMetagameState())
   if type(v[1]) == "table" and v[1].isRemaDatabase then
      return -- already there
   end
   if v.n ~= 26 then
      GCT_Log("battle: the galaxy save has " .. tostring(v.n) .. " values; the Remaster settings were not added")
      return
   end
   -- [Net] RemaPack in gct.ini (a test): 2 leaves out the addon battle
   -- scripts the Remaster mod would run in the battle.
   local game_scripts = rema_database.scripts_IG
   if GCT_Config("RemaPack") == "2" then
      game_scripts = {}
   end
   local names = {}
   for _, name in ipairs(type(rema_database.scripts_IG) == "table" and rema_database.scripts_IG or {}) do
      table.insert(names, tostring(name))
   end
   ScriptCB_SaveMetagameState({ isRemaDatabase = true, data = rema_database.data,
                                scripts_IF = rema_database.scripts_IF, scripts_IG = game_scripts },
                              unpack(v))
   GCT_Log("battle: the Remaster mod's settings put in front of the galaxy, as its own battle start does; addon battle scripts: " ..
           (table.getn(names) > 0 and table.concat(names, ", ") or "none") ..
           (game_scripts ~= rema_database.scripts_IG and " (left out for this test)" or ""))
end

-- Player: this machine's side, the units each side may use and the bonuses,
-- before joining the host's battle.
local function battle_prepare_join()
   gct_rema_pack_save()
   battle_set_side()
   if battle.setup then
      gct_stock_save_mission_setup(battle.setup) -- the units each side may use
   end
   for team, bonus in pairs(battle.bonus or {}) do
      if string.sub(bonus, 1, 11) ~= "team_bonus_" then
         bonus = "team_bonus_" .. bonus -- the name the battle checks
      end
      if string.find(bonus, "leader", 1, true) then
         -- The leader bonus runs the hero rules (who is the hero, when it
         -- unlocks) on the machine that has it. In a multiplayer battle those
         -- belong to the host, which sends the hero to everyone; a player's
         -- game running them too froze as the battle began when the player's
         -- own team had it (co-op, or two players on one side). The host
         -- alone plays it; the hero still shows on every machine.
         battle_log("team " .. team .. " plays " .. bonus .. " (run by the host)")
      else
         ActivateBonus(team, bonus)
         battle_log("team " .. team .. " plays " .. bonus)
      end
   end
end

-- Player: joined; the lobby, as the game's own joins do (ifs_mp_lobby_quick
-- calls ScriptCB_BeginLobby on the joining player too), then wait there.
-- Text from the online list for the log: printable characters, 40 at most.
function gct_log_text(t)
   if type(t) ~= "string" then
      return "?"
   end
   t = string.gsub(t, "[^ %w%p]", "")
   return string.sub(t, 1, 40)
end

-- Player: logs (every 2 s) which online lobby this machine's game is in and
-- whether it is the host's.
function battle_log_lobby()
   if not GCT_BattleGalaxyState or (battle.lobby_logged and now() - battle.lobby_logged < 2) then
      return
   end
   battle.lobby_logged = now()
   local state, entered, result = GCT_BattleGalaxyState()
   if state == nil then
      return
   end
   local whose = "none"
   if entered then
      whose = entered == battle.session and "the host's" or ("NOT the host's (" .. entered .. ")")
   end
   battle_log("online lobby: " .. whose .. ", join " .. (state == 3 and "pending" or ("result " .. tostring(result))))
end

local function battle_join_tick()
   if battle_login_tick("find") then
      return
   end
   if battle.step == "find" then
      -- Joins through the game's own server browser, opened over the galaxy:
      -- it sets the search up itself and joins with its own popup and lobby.
      ScriptCB_SetAmHost(nil)
      ScriptCB_SetDedicated(nil)
      if not (ifs_mp_sessionlist and ifs_mp_sessionlist_fnStartJoin and ScriptCB_PushScreen) then
         battle_fail("the game's server browser screen is missing")
         return
      end
      if GCT_BattlePrepareJoin then GCT_BattlePrepareJoin() end
      battle_prepare_join()
      battle_release_controller()
      gct_browser_open = true
      ScriptCB_PushScreen("ifs_mp_sessionlist")
      gct_join_cover(true)
      battle.list_name = battle_session_name(battle.pass)
      battle.list_since = now()
      battle_log("opened the server browser; looking for " .. battle.list_name)
      battle_step("browser")
   elseif battle.step == "browser" then
      gct_join_cover(true) -- also after the game's popups show their Cancel
      -- The browser screen updates its own list; find the battle in it and
      -- join it with the browser's own join (its popup, then its lobby).
      if not battle.told or now() - battle.told >= 2 then
         battle.told = now()
         GCT_GcSend(host_id(), { kind = "battle_seek" })
      end
      if not battle.list_checked or now() - battle.list_checked >= 1 then
         battle.list_checked = now()
         local list = mpsessionlist_listbox_contents or {}
         local found
         for i = 1, table.getn(list) do
            if type(list[i]) == "table" and type(list[i].namestr) == "string" and
               string.find(list[i].namestr, battle.list_name, 1, true) then
               found = i
            end
         end
         if found then
            mpsessionlist_listbox_layout = mpsessionlist_listbox_layout or {}
            mpsessionlist_listbox_layout.SelectedIdx = found
            mpsessionlist_listbox_layout.CursorIdx = found
            battle_log("found it in the server browser (" .. table.getn(list) .. " games listed); joining")
            ifs_mp_sessionlist_fnStartJoin(ifs_mp_sessionlist, battle.pass)
            battle_step("browser_join")
            return
         end
         if not battle.list_logged or now() - battle.list_logged >= 5 then
            battle.list_logged = now()
            local names = {}
            for i = 1, math.min(table.getn(list), 6) do
               if type(list[i]) == "table" then
                  table.insert(names, gct_log_text(list[i].namestr))
               end
            end
            battle_log("server browser: " .. table.getn(list) .. " game(s)" ..
                       (table.getn(names) > 0 and (": " .. table.concat(names, ", ")) or ""))
         end
         if now() - battle.list_since > 60 then
            battle_fail("the host's battle never showed in the server browser")
         elseif not battle.refreshed or now() - battle.refreshed > 15 then
            if battle.refreshed and ifs_mp_sessionlist_fnDoRefresh then
               ifs_mp_sessionlist_fnDoRefresh(ifs_mp_sessionlist) -- as its refresh button
            end
            battle.refreshed = now()
         end
      end
   elseif battle.step == "browser_join" then
      gct_join_cover(true) -- also after the game's popups show their Cancel
      -- The browser's join popup connects, then opens the game's own lobby
      -- screen, which loads the battle when the host starts it.
      ScriptCB_SetGameRules("metagame")
      if ifs_missionselect then
         ifs_missionselect.bForMP = 1
      end
      if not battle.told or now() - battle.told >= 2 then
         battle.told = now()
         local in_lobby = ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_mp_lobby_quick")
         GCT_GcSend(host_id(), { kind = in_lobby and "battle_ready" or "battle_seek" })
         if in_lobby and not battle.lobby_said then
            battle.lobby_said = true
            battle_log("in the host's battle lobby; it loads when the host starts")
         end
      end
      battle_log_lobby()
      local in_lobby = ScriptCB_IsScreenInStack and ScriptCB_IsScreenInStack("ifs_mp_lobby_quick")
      if not in_lobby and battle_timed_out(20) and (battle.join_tries or 1) < 3 and
         ifs_sessionlist_joinpopup_fnOnCancel then
         -- The online service sometimes never answers a join (seen once over
         -- the internet: no reply in a minute). Cancel it, as the popup's
         -- cancel button does, and join again from the list.
         battle.join_tries = (battle.join_tries or 1) + 1
         battle_log("the join did not connect in 20 s; trying again (" .. battle.join_tries .. " of 3)")
         ifs_sessionlist_joinpopup_fnOnCancel()
         battle.list_since = now()
         battle.list_checked = nil
         battle.refreshed = now()
         battle_step("browser")
      elseif battle_timed_out(60) then
         battle_fail("joining from the server browser timed out")
      end
   end
end

-- Player: leaves a battle session it was joining (or an early login).
function battle_drop_join()
   if battle or battle_pre then
      battle = nil
      battle_pre = nil
      gct_battle_close_browser()
         if ScriptCB_CloseNetShell then ScriptCB_CloseNetShell(1) end
      if ScriptCB_CancelLogin then ScriptCB_CancelLogin() end
      if ScriptCB_SetInNetGame then ScriptCB_SetInNetGame(nil) end
      ScriptCB_SetGameRules("metagame")
      GCT_KeepSet("net_open", nil)
   end
end

function gct_battle_note_ready(from)
   if battle and battle.ready and not battle.ready[from] then
      battle.ready[from] = true
      battle_log(GCT_NetName(from) .. " is in the session")
   end
end

-- Host: a player is still looking for the battle in the server list.
function gct_battle_note_seek(from)
   if battle and battle.ready and not battle.ready[from] then
      battle.seeking = battle.seeking or {}
      if not battle.seeking[from] then
         battle.seeking[from] = true
         battle_log(GCT_NetName(from) .. " is looking for the battle in the server list")
      end
   end
end

function gct_battle_active()
   return battle ~= nil
end

local function battle_tick()
   pre_tick()
   if not battle then
      return
   end
   if battle.role == "host" then
      battle_host_tick()
   else
      battle_join_tick()
   end
end

function gct_battle_message(from, m)
   if from ~= host_id() then
      return
   end
   if m.kind == "battle_off" then
      GCT_KeepSet("battle_soon", nil)
      gct_mirror_end()
      GCT_KeepSet("battle_live", nil)
      battle_drop_join()
      if m.called_off == true then
         battle_log("the host called the battle off; back to before the attack")
      else
         battle_log("the host is playing this battle single player")
      end
   elseif m.kind == "battle_prep" then
      if not battle and not battle_pre then
         pre_begin("player") -- log in now, so joining the battle later is quick
      end
   elseif m.kind == "battle_soon" then
      GCT_KeepSet("battle_soon", true) -- locked until the battle (see gct_may_act)
      gct_mirror_end() -- the last card is played; back to the galaxy, watching
      battle_log("the host is starting a battle on " .. clean_name(m.map))
   elseif m.kind == "battle" then
      if battle then
         return -- already on the way
      end
      if type(m.session) ~= "string" or type(m.pass) ~= "string" or string.len(m.pass) > 16 or
         not string.find(m.pass, "^[%w]+$") then
         battle_log("ignored a malformed battle message")
         return
      end
      battle = { role = "join", session = m.session, pass = m.pass,
                 setup = clean_setup(m.setup, 4, { n = 400 }), bonus = clean_bonus(m.bonus) }
      -- The most units a side has in the field: every machine makes room for
      -- that many soldiers before the map loads (mission_early.lua).
      GCT_KeepSet("battle_units_max", (type(m.units) == "number" and m.units >= 1 and m.units <= 75) and
                                      math.floor(m.units) or nil)
      local t = turn_state()
      local voice = nil
      if type(m.voice) == "table" and type(m.voice.full) == "number" and type(m.voice.range) == "number" then
         voice = { full = m.voice.full, range = m.voice.range, walls = m.voice.walls == true } -- checked again where it is used
      end
      GCT_KeepSet("battle_live", { host = from, mode = t and t.mode, teams = t and t.teams,
                                   codes = ifs_freeform_main and ifs_freeform_main.teamCode,
                                   bonus = battle.bonus, voice = voice })
      gct_mirror_end()
      battle_log("joining the host's battle")
      local p = battle_pre
      battle_pre = nil
      if p and p.step == "ready" then
         battle_step("find") -- logged in during the cards
      elseif p then
         GCT_KeepSet("net_open", true)
         battle_step("login") -- the login is under way
      else
         battle_begin_login()
      end
   end
end

-- The galaxy calls ScriptCB_EnterMission to start a battle. Online, the host
-- starts a multiplayer battle instead; offline it is the game as normal.
gct_stock_enter_mission = gct_stock_enter_mission or ScriptCB_EnterMission
-- The game's ScriptCB_EnterMission starts a battle only when it is called
-- with no arguments at all; passing them on as (a, b, c) handed it three
-- nils, so it did nothing: Instant Action and single-player Galactic Conquest
-- sat on a black screen. The arguments are passed on exactly as given.
ScriptCB_EnterMission = function(...)
   if battle then
      return -- the online battle is already starting
   end
   if GCT_NetIsHost() and players_connected() and GCT_BattleReady() then
      gct_battle_start_host()
      return
   end
   return gct_stock_enter_mission(unpack(arg))
end

-- ---- Battle screens on every machine -----------------------------------------
-- The host runs the battle screens (the attack, the mode, each side's bonus
-- card) and every player's game shows the same screen. The screen belongs to
-- the leader of the team choosing, who picks on their own machine; everyone
-- else watches, with the other side's cards faded, and sees the card played.
-- The order is the game's: the defender picks the mode, then the attacker
-- and the defender each pick a card.

local pick_since = 0
local kPickSeconds = 90

local function team_leader(team)
   local t = turn_state()
   local leader = t and t.leaders and t.leaders[team]
   if leader then
      return leader
   end
   if t and t.mode == "versus" then
      return "" -- no player on that team: the AI's choice
   end
   return GCT_NetSelf()
end

local function cards_for(team)
   local using = ifs_purchase_tech_using and ifs_purchase_tech_using[team]
   if type(using) ~= "table" then
      return false
   end
   for _, card in pairs(using) do
      if type(card) == "number" and card > 0 then
         return true
      end
   end
   return false
end

local function count_keys(t)
   local n = 0
   for _, _ in pairs(t or {}) do
      n = n + 1
   end
   return n
end

local function broadcast(m)
   if GCT_NetIsHost() and turn_state() then
      GCT_GcSend("all", m)
   end
end

local function fade_cards(screen)
   for _, item in pairs(screen.useActive or {}) do
      if type(item) == "table" and IFObj_fnSetAlpha then
         IFObj_fnSetAlpha(item, 0.3)
      end
   end
end

-- Host: a battle screen opens for `team`.
local function host_screen_opens(screen, team, extra, actor_override)
   if not (GCT_NetIsHost() and turn_state()) or battle then
      return nil
   end
   local actor = actor_override or team_leader(team)
   local m = { kind = "bscreen", screen = screen, team = team, actor = actor }
   for k, v in pairs(extra or {}) do
      m[k] = v
   end
   if screen == "card" and actor ~= "" then
      m.left = clock.kCardSeconds -- a player picks: 60 s, as in Alpha5k's MPGC
   end
   clock.pick_from(m)
   broadcast(m)
   gct_last_bscreen = m
   gct_pick = { screen = screen, team = team, actor = actor }
   pick_since = now()
   GCT_Log("battle screen " .. screen .. " for team " .. team .. ": " ..
           (actor == "" and "moves on by itself" or (actor == GCT_NetSelf() and "the host" or GCT_NetName(actor))))
   return actor
end

local function host_finish_pick(choice)
   local p = gct_pick
   gct_pick = nil
   clock.pick_from(nil)
   GCT_Log("battle screen " .. p.screen .. " done (" .. tostring(choice) .. ")")
   if p.screen == "intro" then
      local screen = ifs_freeform_battle
      gct_host_choosing = true
      screen.CurButton = "_accept" -- on PC the screen acts only on its accept button
      screen:Input_Accept()
      gct_host_choosing = nil
   elseif p.screen == "mode" then
      local screen = ifs_freeform_battle_mode
      local modes = screen and screen.modes
      if type(modes) ~= "table" or not modes[choice] then
         choice = nil
         for tag, _ in pairs(modes or {}) do
            choice = choice or tag -- not valid: the first mode there is
         end
      end
      if not choice then
         return
      end
      broadcast({ kind = "bpick", screen = "mode", team = p.team, choice = choice })
      screen.CurButton = choice
      ifs_freeform_main:SetLaunchMission(modes[choice])
      ScriptCB_PushScreen("ifs_freeform_battle_card")
   elseif p.screen == "result" then
      gct_host_choosing = true
      ifs_freeform_result.CurButton = "_accept" -- on PC the screen acts only on its accept button
      ifs_freeform_result:Input_Accept()
      gct_host_choosing = nil
   else
      local screen = ifs_freeform_battle_card
      if gct_hold_card then
         gct_hold_card = nil
         broadcast({ kind = "bpick", screen = "card", team = p.team, choice = 0 })
         screen:Next() -- no cards: on to the next side, as the game does
         return
      end
      screen.selected = nil
      for i, item in pairs(screen.useActive or {}) do
         if type(choice) == "number" and choice > 0 and item.slot == choice then
            screen.selected = i
         end
      end
      screen:AcceptBonus() -- the game's own; tells everyone (see below)
   end
end

function gct_host_pick_message(from, m)
   local p = gct_pick
   if not p or from ~= p.actor or m.screen ~= p.screen then
      GCT_Log("ignored a battle choice from " .. GCT_NetName(from) .. ": not theirs to make")
      return
   end
   if p.screen == "mode" and type(m.choice) ~= "string" then
      m.choice = nil
   elseif p.screen == "card" and type(m.choice) ~= "number" then
      m.choice = 0
   end
   GCT_Log(GCT_NetName(from) .. " chose " .. tostring(m.choice))
   if p.screen == "intro" and m.choice == "cancel" then
      gct_host_cancel_attack()
      return
   end
   host_finish_pick(m.choice)
end

function gct_host_check_pick()
   -- A card pick has 60 s; a player who dropped (and may be coming back)
   -- gets longer.
   local limit = (gct_pick and gct_pick.screen == "card") and clock.kCardSeconds or kPickSeconds
   if gct_pick and gct_pick.actor ~= "" then
      local here = false
      for _, peer in ipairs((turn_state() or {}).seats or {}) do
         here = here or peer == gct_pick.actor
      end
      if not here then
         limit = 300
      end
   end
   -- The host's own picks wait for it, except its card (the card clock is
   -- for everyone).
   if gct_pick and GCT_NetIsHost() and (gct_pick.actor ~= GCT_NetSelf() or gct_pick.screen == "card")
      and gct_pick.actor ~= "" and gct_pick.screen ~= "summary" and gct_pick.screen ~= "result"
      and now() - pick_since > limit then
      local who = gct_pick.actor == GCT_NetSelf() and "the host" or GCT_NetName(gct_pick.actor)
      GCT_Log("no battle choice from " .. who .. " in " .. limit .. " s; the host goes on" ..
              (gct_pick.screen == "card" and " with no card" or ""))
      host_finish_pick(nil)
   end
end

-- The attack screen ("Battle at ...").
wrap(ifs_freeform_battle, "Enter", function(original)
   return function(self, a, b)
      local r = original(self, a, b)
      -- The AI's attack (a versus side with no player): the defending
      -- player presses on, as against the AI in single player. It waited on
      -- the AI before, which never presses anything, and the galaxy stuck.
      local team = ifs_freeform_main.playerTeam
      local actor = team and team_leader(team)
      if actor == "" then
         actor = team_leader(3 - team)
      end
      host_screen_opens("intro", team, { planet = ifs_freeform_main.planetSelected }, actor)
      return r
   end
end)

-- The mode screen: the defender chooses if a player or controller has that
-- team, else the attacker. One mode only: the game goes on by itself.
-- True on a player when a battle screen opening is not one of the host's
-- (the game opening it by itself): it is closed again.
local function player_stray_screen(name)
   if GCT_NetIsHost() or not turn_state() then
      return false
   end
   for _, open in ipairs(gct_mirrored_names()) do
      if open == name then
         return false
      end
   end
   GCT_Log("closed a battle screen the game opened by itself here (" .. name .. "); the host runs them")
   ScriptCB_PopScreen()
   return true
end

wrap(ifs_freeform_battle_mode, "Enter", function(original)
   return function(self, a, b)
      if player_stray_screen("ifs_freeform_battle_mode") then
         return
      end
      local main = ifs_freeform_main
      local modes = main.planetMission and main.planetMission[main.planetSelected]
      -- Online Galactic Conquest battles are always Conquest: the other modes
      -- are taken off the list, so the game picks Conquest by itself.
      if turn_state() and type(modes) == "table" and modes.con then
         modes = { con = modes.con }
         main.planetMission[main.planetSelected] = modes
      end
      if GCT_NetIsHost() and turn_state() then
         GCT_Log("mode screen for " .. tostring(main.planetSelected) .. ": " .. count_keys(modes) ..
                 " mode(s), team " .. tostring(main.playerTeam) .. " attacking" ..
                 (main.joystick_other and ", the defender chooses" or ""))
      end
      if GCT_NetIsHost() and count_keys(modes) > 1 then
         local team = main.joystick_other and (3 - main.playerTeam) or main.playerTeam
         local tags = {}
         for tag, _ in pairs(modes) do
            table.insert(tags, tag)
         end
         host_screen_opens("mode", team, { planet = main.planetSelected, modes = tags })
      end
      if GCT_NetIsHost() and turn_state() and not gct_pick then
         -- One mode: the game picks it by itself as the screen opens. That
         -- is the game's step, not a click, so it goes through even on a
         -- player's turn.
         gct_host_choosing = true
         local r = original(self, a, b)
         gct_host_choosing = nil
         return r
      end
      if gct_mirroring then
         -- A player's copy: the team choosing is already set.
         local other = main.joystick_other
         main.joystick_other = nil
         local r = original(self, a, b)
         main.joystick_other = other
         return r
      end
      return original(self, a, b)
   end
end)

-- A bonus card screen. Told to everyone before the game shows it, because an
-- AI side picks during Enter.
wrap(ifs_freeform_battle_card, "Enter", function(original)
   return function(self, a, b)
      if player_stray_screen("ifs_freeform_battle_card") then
         return
      end
      local team = ifs_freeform_main.playerTeam
      local leader = team_leader(team)
      local t = turn_state()
      if t and t.mode == "coop" and t.teams and t.seats and team ~= t.teams[t.seats[1]] then
         leader = "" -- co-op: the AI's team; the AI picks, and everyone sees it
      end
      local player_picks = t and leader ~= GCT_NetSelf() and leader ~= ""
      if GCT_NetIsHost() and (cards_for(team) or player_picks) then
         host_screen_opens("card", team, { mission = ifs_freeform_main.launchMission }, leader)
         -- With no cards the game goes straight on; wait for the player to
         -- look and press on (skip) on their own machine instead.
         gct_hold_card = player_picks and not cards_for(team)
      end
      local host_auto = GCT_NetIsHost() and turn_state() and not (gct_pick and gct_pick.screen == "card")
      if host_auto then
         gct_host_choosing = true -- the game's own steps as the screen opens (an AI pick, no cards)
      end
      local r = original(self, a, b)
      if host_auto then
         gct_host_choosing = nil
      end
      if gct_pick and gct_pick.actor ~= GCT_NetSelf() and ScriptCB_IsScreenInStack("ifs_freeform_battle_card") then
         fade_cards(self)
      end
      -- This player's own card screen: skip is always there, cards or not
      -- (the game shows it only to a team with a controller here).
      if not GCT_NetIsHost() and gct_pick and gct_pick.actor == GCT_NetSelf() and gct_pick.screen == "card"
         and ifs_freeform_SetButtonVis then
         -- The screen showing the other side's card can leave its timer
         -- running, which hides the buttons; this screen is a new choice.
         self.displayTimer = nil
         ifs_freeform_SetButtonVis(self, "misc", true)
         local any = false
         for _, _ in pairs(self.useActive or {}) do any = true end
         ifs_freeform_SetButtonVis(self, "accept", any)
      end
      return r
   end
end)

-- Host: every card played (by the host, a player or the AI) is shown to all.
wrap(ifs_freeform_battle_card, "AcceptBonus", function(original)
   return function(self)
      if not gct_online() then
         return original(self) -- offline (single player): the game as normal
      end
      if GCT_NetIsHost() then
         local item = self.selected and self.useActive and self.useActive[self.selected]
         broadcast({ kind = "bpick", screen = "card", team = ifs_freeform_main.playerTeam,
                     choice = item and item.slot or 0 })
         return original(self)
      end
      if gct_showing_pick then
         return original(self) -- a player's copy showing the card played
      end
      if gct_pick and gct_pick.actor == GCT_NetSelf() and gct_pick.screen == "card" then
         local item = self.selected and self.useActive and self.useActive[self.selected]
         gct_player_send_pick(item and item.slot or 0)
      end
   end
end)

-- Host: the attacker's and defender's own choices on the host machine.
wrap(ifs_freeform_battle_mode, "Input_Accept", function(original)
   return function(self, a, b)
      -- Online players only: offline (single player) the screen works as normal.
      if gct_online() and not GCT_NetIsHost() then
         if gct_pick and gct_pick.actor == GCT_NetSelf() and gct_pick.screen == "mode" then
            local modes = self.modes or {}
            local choice = (modes[self.CurButton] and self.CurButton) or (modes[self.PrevButton] and self.PrevButton)
            if choice then
               gct_player_send_pick(choice)
            end
         end
         return
      end
      local r = original(self, a, b)
      local modes = self.modes or {}
      if modes[self.CurButton] and ScriptCB_IsScreenInStack("ifs_freeform_battle_card") then
         broadcast({ kind = "bpick", screen = "mode", team = ifs_freeform_main.playerTeam, choice = self.CurButton })
      end
      return r
   end
end)

wrap(ifs_freeform_battle, "Input_Accept", function(original)
   return function(self, a, b)
      -- Online players only: offline (single player) the screen works as normal.
      if gct_online() and not GCT_NetIsHost() then
         if gct_pick and gct_pick.actor == GCT_NetSelf() and gct_pick.screen == "intro" then
            gct_player_send_pick(self.CurButton == "_back" and "cancel" or "go")
         end
         return
      end
      return original(self, a, b)
   end
end)

-- The attacker can call the battle off on the attack screen, before any
-- choice is made: the fleet goes back where it came from, on every machine.
-- Going back to the fleet screen undoes the last fleet move (that is how the
-- game backs out of an attack). Online only the machine whose turn it is may
-- do that: on anyone else, the last move is someone else's, and undoing it
-- here put this galaxy out of step (seen as the move playing twice).
wrap(ifs_freeform_fleet, "AttemptUndo", function(original)
   return function(self, a, b)
      if turn_state() and not gct_may_act() then
         return nil
      end
      return original(self, a, b)
   end
end)

function gct_host_cancel_attack()
   local main = ifs_freeform_main
   if ScriptCB_IsScreenInStack("ifs_freeform_battle") then
      ScriptCB_PopScreen()
   end
   local a = gct_attack
   if a and a.from and a.to then
      main:MoveFleet(a.team, a.to, a.from) -- a player's attack
      main:SelectPlanet(nil, a.from)
   elseif ifs_freeform_fleet and ifs_freeform_fleet.planetStart then
      gct_host_choosing = true
      ifs_freeform_fleet:AttemptUndo(main.playerTeam) -- the host's own attack
      gct_host_choosing = nil
   end
   gct_attack = nil
   gct_pick = nil
   gct_last_bscreen = nil
   broadcast({ kind = "bscreen_end" })
   GCT_Log("the attack was called off")
end

wrap(ifs_freeform_battle, "Input_Back", function(original)
   return function(self, a, b)
      if not turn_state() then
         return original(self, a, b)
      end
      if not (gct_pick and gct_pick.screen == "intro" and gct_pick.actor == GCT_NetSelf()) then
         return
      end
      if GCT_NetIsHost() then
         gct_host_cancel_attack()
      else
         gct_player_send_pick("cancel")
      end
   end
end)

wrap(ifs_freeform_battle_card, "Next", function(original)
   return function(self)
      if battle then
         return -- the online battle is already starting
      end
      if gct_hold_card and GCT_NetIsHost() then
         return -- waiting for the player to skip on their machine
      end
      if gct_mirroring then
         -- A player's copy goes no further; the host says what comes next.
         -- (The game also calls this on a timer after showing a card played,
         -- so it is never taken as this player's choice.)
         return
      end
      return original(self)
   end
end)

-- A player's own card screen: clicking a card highlights it (the game's
-- own selection); "Pick bonus" sends the highlighted card to the host, "Skip
-- bonus" or Back sends none. Only the choice goes to the host; the host
-- plays it and everyone sees it.
local function my_card_screen()
   return gct_mirroring and not GCT_NetIsHost() and gct_pick and gct_pick.actor == GCT_NetSelf()
      and gct_pick.screen == "card"
end

wrap(ifs_freeform_battle_card, "Input_Accept", function(original)
   return function(self, a, b)
      if not (gct_mirroring and not GCT_NetIsHost()) then
         return original(self, a, b)
      end
      if not my_card_screen() then
         return
      end
      if self.rollover and self.CurButton ~= "_accept" and self.CurButton ~= "_next" then
         self:SetSelected(self.rollover) -- a click on a card: highlight it
         return
      end
      if self.CurButton == "_next" then
         gct_player_send_pick(0)
         return
      end
      local item = self.selected and self.useActive and self.useActive[self.selected]
      gct_player_send_pick(item and item.slot or 0)
   end
end)

wrap(ifs_freeform_battle_card, "Input_Misc", function(original)
   return function(self, a, b)
      if gct_mirroring and not GCT_NetIsHost() then
         if my_card_screen() then
            gct_player_send_pick(0) -- "Skip bonus"
         end
         return
      end
      return original(self, a, b)
   end
end)

wrap(ifs_freeform_battle_card, "Input_Back", function(original)
   return function(self, a, b)
      if gct_mirroring and not GCT_NetIsHost() then
         if my_card_screen() then
            gct_player_send_pick(0)
         end
         return
      end
      return original(self, a, b)
   end
end)

-- After a battle: the battle result screen shows on every machine for a few
-- seconds and moves on by itself; then the turn summary shows on every
-- machine, and only the player whose turn it is (who started the battle)
-- presses Done, which ends their turn.
local kResultSeconds = 5

-- The result screen names each side after the local profile when the game
-- thinks two controllers play (split screen), so online it showed this
-- machine's player on both sides. Online it names each side after its
-- players instead (else the team's own name).
function gct_result_side_name(team)
   local t = turn_state()
   local names = {}
   if t and type(t.seats) == "table" and type(t.teams) == "table" then
      for i = 1, table.getn(t.seats) do
         local id = t.seats[i]
         if t.teams[id] == team and table.getn(names) < 3 then
            table.insert(names, gct_log_text((t.names and t.names[id]) or GCT_NetName(id)))
         end
      end
   end
   if table.getn(names) == 0 then
      local tn = ifs_freeform_main.teamName and ifs_freeform_main.teamName[team]
      return nil, tn
   end
   return table.concat(names, ", "), nil
end

function gct_result_names(self)
   if not turn_state() or not IFText_fnSetUString then
      return
   end
   local mine = ifs_freeform_main.playerTeam
   local sides = { { self.player_result, mine }, { self.enemy_result, mine and (3 - mine) } }
   for i = 1, 2 do
      local box, team = sides[i][1], sides[i][2]
      if type(box) == "table" and box.name and team then
         local players, team_name = gct_result_side_name(team)
         if players then
            IFText_fnSetUString(box.name, ScriptCB_tounicode(players))
         elseif team_name and IFText_fnSetString then
            IFText_fnSetString(box.name, team_name)
         end
      end
   end
end

wrap(ifs_freeform_result, "Enter", function(original)
   return function(self, a, b)
      local r = original(self, a, b)
      gct_result_names(self)
      if GCT_NetIsHost() and turn_state() then
         host_screen_opens("result", ifs_freeform_main.playerTeam, {}, "")
      end
      return r
   end
end)

wrap(ifs_freeform_result, "Input_Accept", function(original)
   return function(self, a, b)
      if turn_state() and not gct_host_choosing then
         return -- moves on by itself
      end
      return original(self, a, b)
   end
end)

-- Never while a game popup (a yes/no box) is open over the galaxy, and not
-- until a second after it closes: moving on under an open popup closed it
-- unanswered, and the mouse then did nothing on the galaxy's buttons (every
-- Galactic Conquest menu click was "resume").
local popup_closed_at = -100
function gct_host_result_timer()
   if gct_popup_was then
      popup_closed_at = now()
      return
   end
   if gct_pick and gct_pick.screen == "result" and GCT_NetIsHost() and now() - pick_since >= kResultSeconds
      and now() - popup_closed_at >= 1 then
      host_finish_pick("go")
   end
end

wrap(ifs_freeform_summary, "Enter", function(original)
   return function(self, a, b)
      local main = ifs_freeform_main
      if gct_mirroring and not GCT_NetIsHost() and not main.joystick then
         -- A player's copy: the game would end the turn at once for a team
         -- with no controller here; the host ends it.
         main.joystick = 0
         local r = original(self, a, b)
         main.joystick = nil
         return r
      end
      local r = original(self, a, b)
      if GCT_NetIsHost() and turn_state() and ScriptCB_IsScreenInStack("ifs_freeform_summary") then
         host_screen_opens("summary", ifs_freeform_main.playerTeam, {})
      end
      return r
   end
end)

-- ---- Player: the copy of the host's battle screens ------------------------------
local mirror_team_before
local mirrored = {}

local function mirror_close()
   for i = table.getn(mirrored), 1, -1 do
      if ScriptCB_IsScreenInStack(mirrored[i]) then
         ScriptCB_PopScreen()
      end
   end
   mirrored = {}
end

local function mirror_end()
   GCT_KeepSet("bscreen", nil)
   mirror_close()
   gct_pick = nil
   gct_mirroring = nil
   if mirror_team_before then
      ifs_freeform_main:SetActiveTeam(mirror_team_before)
      mirror_team_before = nil
   end
   -- What showing the host's screens changed here (the mission, the cards
   -- shown) is not this player's to send.
   GCT_GcProposeState(gct_shared_state(), nil, true)
end

function gct_mirrored_names()
   return mirrored
end

function gct_mirror_end()
   mirror_end()
end

function gct_player_send_pick(choice)
   local p = gct_pick
   if not p or p.sent then
      return
   end
   p.sent = true
   GCT_GcSend(host_id(), { kind = "pick_done", screen = p.screen, choice = choice })
   GCT_Log("sent the battle " .. p.screen .. " choice: " .. tostring(choice))
end

local screen_names = { intro = "ifs_freeform_battle", mode = "ifs_freeform_battle_mode", card = "ifs_freeform_battle_card",
                       result = "ifs_freeform_result", summary = "ifs_freeform_summary" }

function gct_player_battle_screen(m)
   if (m.team ~= 1 and m.team ~= 2) or not screen_names[m.screen] or type(m.actor) ~= "string" then
      GCT_Log("ignored a malformed battle screen message")
      return
   end
   -- Kept until the host closes it: if this machine reloads the galaxy, the
   -- screen opens again once the galaxy is up.
   GCT_KeepSet("bscreen", m)
   if not ScriptCB_IsScreenInStack("ifs_freeform_main") then
      return
   end
   local main = ifs_freeform_main
   mirror_close()
   gct_mirroring = true
   mirror_team_before = mirror_team_before or main.playerTeam
   gct_pick = { screen = m.screen, team = m.team, actor = m.actor }
   if main.playerTeam ~= m.team then
      main:SetActiveTeam(m.team)
   end
   if type(m.planet) == "string" and main.planetDestination and main.planetDestination[m.planet] then
      main.planetSelected = m.planet
      main.planetNext = m.planet
   end
   if type(m.mission) == "string" and string.len(m.mission) < 64 then
      main.launchMission = m.mission
   end
   local name = screen_names[m.screen]
   table.insert(mirrored, name)
   ScriptCB_PushScreen(name)
   if m.actor == GCT_NetSelf() then
      GCT_Log("your battle " .. m.screen .. " choice")
   end
end

function gct_player_battle_pick(m)
   if not gct_mirroring or not gct_pick or m.screen ~= "card" or m.team ~= gct_pick.team then
      return
   end
   local screen = ifs_freeform_battle_card
   if not ScriptCB_IsScreenInStack("ifs_freeform_battle_card") or type(screen.useActive) ~= "table" then
      return -- the card screen is not showing here (it is reopened after a reload)
   end
   screen.selected = nil
   for i, item in pairs(screen.useActive) do
      if type(m.choice) == "number" and item.slot == m.choice then
         screen.selected = i
         if IFObj_fnSetAlpha then
            IFObj_fnSetAlpha(item, 1)
         end
      end
   end
   if not screen.selected and type(m.choice) == "number" and m.choice ~= 0 then
      GCT_Log("the host played a bonus card this game does not have (slot " .. m.choice .. ")")
      return
   end
   gct_showing_pick = true
   screen:AcceptBonus() -- shows (and plays the sound of) the card played
   gct_showing_pick = nil
end

-- A player's attack: the host runs the battle screens, so this machine does not
-- open its own; it shows the host's. No undo once the attack is made.
wrap(ifs_freeform_fleet, "AttemptMove", function(original)
   return function(self, a, b, c)
      local r = original(self, a, b, c)
      if r and turn_state() and not GCT_NetIsHost() and self.nextScreen == "ifs_freeform_battle" then
         self.nextScreen = nil
         self.displayTimer = nil
         self.turnNumber = nil
         GCT_Log("attack sent to the host")
      end
      return r
   end
end)

-- ---- Watching: the camera follows the player acting -------------------------
-- When it is not your turn the galaxy cannot be scrolled or hovered; it shows
-- what the acting player selects. The pause menu still opens.
local view_sent

local function looking_locked()
   return turn_state() ~= nil and not gct_may_act()
end

local mouse_screens = { "ifs_freeform_fleet", "ifs_freeform_purchase_unit", "ifs_freeform_purchase_tech",
                        "ifs_freeform_battle_card", "ifs_freeform_summary", "ifs_freeform_result" }
for i = 1, table.getn(mouse_screens) do
   wrap(_G[mouse_screens[i]], "HandleMouse", function(original)
      return function(self, a, b)
         if looking_locked() then
            self.scrollX = 0
            self.scrollZ = 0
            return
         end
         return original(self, a, b)
      end
   end)
end

wrap(ifs_freeform_main, "UpdateNextPlanet", function(original)
   return function(self)
      if looking_locked() then
         return
      end
      return original(self)
   end
end)

wrap(ifs_freeform_main, "SelectPlanet", function(original)
   return function(self, info, planet)
      local r = original(self, info, planet)
      local t = turn_state()
      if t and gct_may_act() and planet and planet ~= view_sent and not gct_applying_view then
         view_sent = planet
         if GCT_NetIsHost() then
            GCT_GcSend("all", { kind = "view", planet = planet })
         else
            GCT_GcSend(host_id(), { kind = "view", planet = planet })
         end
      end
      return r
   end
end)

function gct_apply_view(planet)
   local main = ifs_freeform_main
   if type(planet) ~= "string" or not (main.planetDestination and main.planetDestination[planet]) then
      return
   end
   if not looking_locked() then
      return
   end
   local info = ifs_freeform_fleet and ScriptCB_IsScreenInStack("ifs_freeform_fleet") and ifs_freeform_fleet.info
   gct_applying_view = true
   main:SelectPlanet(info, planet)
   gct_applying_view = nil
end

-- Back from an online battle. Host: send everyone the galaxy with the result
-- (or, if the battle was cancelled, as it was before). Player: if the host is
-- still in the battle, say so (versus may cancel it; co-op lets you back in).
local after_battle_done

local function after_battle()
   if after_battle_done or battle then
      return
   end
   -- Leave the battle's network game, the way the multiplayer menu does.
   if GCT_KeepGet("net_open") and ScriptCB_IsScreenInStack("ifs_freeform_main") then
      GCT_KeepSet("net_open", nil)
      ScriptCB_CancelLogin()
      ScriptCB_CloseNetShell(1)
      ScriptCB_SetInNetGame(nil)
   end
   local live = GCT_KeepGet("battle_live")
   if type(live) ~= "table" then
      after_battle_done = true
      return
   end
   if not ScriptCB_IsScreenInStack("ifs_freeform_main") then
      return
   end
   after_battle_done = true
   -- Leaving a battle from its countdown screen can leave the game's mouse
   -- stuck (clicks hit only the selected button); turn the cursor on again.
   if ScriptCB_EnableCursor then
      ScriptCB_EnableCursor(1)
   end
   if GCT_NetIsHost() then
      GCT_BattleForceResult(0) -- a surrender's result has been read
      gct_ticket_mult_restore()
      if live.cancelled then
         GCT_BattleIgnoreResult(false)
         battle_log("the battle was cancelled; it starts again from the attack")
      end
      GCT_KeepSet("battle_live", nil)
      -- The galaxy first: a player still in the battle holds the turn
      -- message until that galaxy has loaded.
      send_galaxy()
      local t = turn_state()
      if t then
         broadcast_turn(t)
      end
   elseif type(live.host) == "string" then
      -- The battle's real result (the player does not apply it): if it has a
      -- winner the battle ended; otherwise this player left it early.
      local winner = GCT_BattleRealResult and GCT_BattleRealResult() or -1
      -- Clear the game's own copy of the result, as the galaxy does after it
      -- applies one: left stored with Galactic Conquest rules on, the game
      -- crashed on exit (it looks up the battle's teams, gone by then).
      if ScriptCB_SetLastBattleVictoryValid then
         ScriptCB_SetLastBattleVictoryValid(false)
      end
      GCT_GcSend(live.host, { kind = "battle_left", winner = winner })
      battle_log("back from the battle; waiting for the host's galaxy")
   end
end

local last_alive = -100

local function battle_screens_open()
   return ScriptCB_IsScreenInStack("ifs_freeform_battle") or ScriptCB_IsScreenInStack("ifs_freeform_battle_mode")
      or ScriptCB_IsScreenInStack("ifs_freeform_battle_card") or ScriptCB_IsScreenInStack("ifs_freeform_result")
      or ScriptCB_IsScreenInStack("ifs_freeform_summary")
end

-- This player's mouse settings from their profile (sensitivity, turn
-- assist), kept for the battle (mission.lua puts them back in place). A
-- battle the mod starts skips the game's multiplayer menus, which apply
-- them, and the host's battles felt dull to aim; normal multiplayer was fine.
function gct_note_mouse_prefs()
   if not (ScriptCB_GetMouseSensitivity and gct_online()) then
      return
   end
   local sens = ScriptCB_GetMouseSensitivity()
   local assist = ScriptCB_GetMouseTurnAssist and ScriptCB_GetMouseTurnAssist() or nil
   if sens ~= gct_mouse_sens or assist ~= gct_mouse_assist then
      gct_mouse_sens, gct_mouse_assist = sens, assist
      GCT_KeepSet("mouse_prefs", { sens = sens, assist = assist })
      GCT_Log("mouse settings in the menus: sensitivity " .. tostring(sens) .. ", turn assist " .. tostring(assist))
   end
end

function gct_on_frame()
   gct_note_mouse_prefs()
   if GCT_NetIsHost() and not battle and ScriptCB_IsScreenInStack("ifs_freeform_battle_card") then
      gct_battle_prepare() -- the online setup starts while the cards are picked
   end
   battle_tick()
   after_battle()
   -- A player whose galaxy reloaded while the host had a battle screen open.
   if not GCT_NetIsHost() and not gct_mirroring and GCT_KeepGet("bscreen")
      and ScriptCB_IsScreenInStack("ifs_freeform_main") then
      gct_player_battle_screen(GCT_KeepGet("bscreen"))
   end
   if gct_pick and GCT_NetIsHost() and not battle and not battle_screens_open() then
      -- The battle screens closed without a battle (backed out before it).
      gct_pick = nil
      gct_last_bscreen = nil
      broadcast({ kind = "bscreen_end" })
   end
   if not ScriptCB_IsScreenInStack("ifs_freeform_main") then
      return
   end
   -- A game popup (for example a network message) takes the input; log it.
   local popup = ScriptCB_IsPopupOpen and ScriptCB_IsPopupOpen() and true or false
   if popup ~= (gct_popup_was or false) then
      gct_popup_was = popup
      GCT_Log(popup and "a game popup opened over the galaxy" or "the game popup closed")
   end
   if turn_state() then
      gct_update_controls()
   end
   if GCT_NetIsHost() then
      GCT_GcSyncState(gct_shared_state())
      gct_host_check_pick()
      gct_host_result_timer()
      host_check_afk()
      clock.host_frame(turn_state())
      clock.refresh()
      return
   end
   clock.refresh()
   gct_apply_queued_deltas()
   if GCT_KeepGet("need_ready") and ScriptCB_IsScreenInStack("ifs_freeform_main") and host_id() then
      GCT_KeepSet("need_ready", nil)
      GCT_GcSend(host_id(), { kind = "galaxy_ready" })
      GCT_Log("the galaxy is open here; told the host")
   end
   local t = turn_state()
   if t and t.actor == GCT_NetSelf() and not gct_waiting_for_host then
      -- The shop screens take the credits first and hand over what was bought
      -- when the screen closes; send the changes once they are complete.
      local shopping = ScriptCB_IsScreenInStack("ifs_freeform_purchase_tech") or
                       ScriptCB_IsScreenInStack("ifs_freeform_purchase_unit")
      -- On the host's battle screens the galaxy here is only a copy for
      -- showing them (the team choosing is made active); nothing to send.
      if not shopping and not gct_mirroring and not gct_pick and not gct_battle_active()
         and not GCT_KeepGet("battle_live") then
         GCT_GcProposeState(gct_shared_state(), host_id())
      end
      if gct_last_input and gct_last_input > last_alive + 10 then
         last_alive = gct_last_input
         GCT_GcSend(host_id(), { kind = "alive" })
      end
   end
end

-- ---- Wrapping the stock screens ----------------------------------------------
-- Wrapping keeps every stock function; ours only runs around it.


-- Lock every input handler of the GC screens except Input_Start (the pause
-- menu) and mouse movement (hover and edge scrolling only look around).
gct_locked_screens = { -- a global: this chunk is at Lua 5.0's limit of 100 locals
   "ifs_freeform_fleet", "ifs_freeform_purchase_unit", "ifs_freeform_purchase_tech",
   "ifs_freeform_battle", "ifs_freeform_battle_mode", "ifs_freeform_battle_card",
   "ifs_freeform_result", "ifs_freeform_summary", "ifs_freeform_focus",
   "ifs_freeform_cheat", "ifs_freeform_end", "ifs_freeform_ai",
}
for i = 1, table.getn(gct_locked_screens) do
   local screen = _G[gct_locked_screens[i]]
   if screen then
      local names = {}
      for name, f in pairs(screen) do
         if type(f) == "function" and string.sub(name, 1, 6) == "Input_" and name ~= "Input_Start" then
            table.insert(names, name)
         end
      end
      for j = 1, table.getn(names) do
         local screen_name, input_name = gct_locked_screens[i], names[j]
         wrap(screen, names[j], function(original)
            return function(a, b, c, d)
               if not gct_may_act() then
                  -- Noted (once a few seconds per screen), so a stuck screen shows why.
                  local key = screen_name
                  ignored_note = ignored_note or {}
                  if now() - (ignored_note[key] or -100) > 5 then
                     ignored_note[key] = now()
                     GCT_Log("ignored " .. input_name .. " on " .. key .. " (not this machine's turn)")
                  end
                  return
               end
               gct_last_input = now()
               if GCT_NetIsHost() then
                  host_note_activity(GCT_NetSelf())
               end
               return original(a, b, c, d)
            end
         end)
      end
   end
end

-- Controls are hidden when it is not your turn, like split-screen co-op on
-- PS2: the screen's buttons disappear and the tabs are dimmed, and they come
-- back as they were when your turn starts.
local tab_screens = { ifs_freeform_fleet = 1, ifs_freeform_purchase_unit = 1, ifs_freeform_purchase_tech = 1 }

local function set_controls(name, screen, show)
   if not screen or type(screen.action) ~= "table" then
      return
   end
   if not show and not screen.gct_hidden then
      screen.gct_hidden = {}
      for key, obj in pairs(screen.action) do
         if type(obj) == "table" then
            screen.gct_hidden[key] = IFObj_fnGetVis(obj)
            IFObj_fnSetVis(obj, nil)
         end
      end
      if tab_screens[name] and ifelem_tabmanager_SetDimmed then
         ifelem_tabmanager_SetDimmed(screen, ifs_freeform_tab_layout, "_tab_fleet", true)
         ifelem_tabmanager_SetDimmed(screen, ifs_freeform_tab_layout, "_tab_bonus", true)
         ifelem_tabmanager_SetDimmed(screen, ifs_freeform_tab_layout, "_tab_units", true)
      end
   elseif show and screen.gct_hidden then
      for key, vis in pairs(screen.gct_hidden) do
         if screen.action[key] then
            IFObj_fnSetVis(screen.action[key], vis)
         end
      end
      screen.gct_hidden = nil
      -- What was saved can itself be hidden (the galaxy reopened during an
      -- AI turn, when the game hides them); the screen sets them for the
      -- player again, and the fleet screen's end-turn button is always there
      -- on your turn.
      -- Only for the screen that is open: a screen not shown yet has nothing
      -- set up to update (that was a Lua error).
      if ScriptCB_IsScreenInStack(name) then
         if type(screen.UpdateAction) == "function" then
            local ok = pcall(screen.UpdateAction, screen)
            if not ok then
               GCT_Log("could not refresh the buttons of " .. name)
            end
         end
         if name == "ifs_freeform_fleet" and ifs_freeform_SetButtonVis then
            pcall(ifs_freeform_SetButtonVis, screen, "misc", 1)
         end
      end
      if tab_screens[name] and ifelem_tabmanager_SetDimmed then
         ifelem_tabmanager_SetDimmed(screen, ifs_freeform_tab_layout, "_tab_fleet", false)
         ifelem_tabmanager_SetDimmed(screen, ifs_freeform_tab_layout, "_tab_bonus",
                                     not (ifs_freeform_purchase_tech and ifs_freeform_purchase_tech:CanEnter()))
         ifelem_tabmanager_SetDimmed(screen, ifs_freeform_tab_layout, "_tab_units",
                                     not (ifs_freeform_purchase_unit and ifs_freeform_purchase_unit:CanEnter()))
      end
   end
end

function gct_update_controls()
   local show = gct_may_act()
   for i = 1, table.getn(gct_locked_screens) do
      set_controls(gct_locked_screens[i], _G[gct_locked_screens[i]], show)
   end
end

-- A screen sets its own buttons when it opens, so check again after that.
for i = 1, table.getn(gct_locked_screens) do
   wrap(_G[gct_locked_screens[i]], "Enter", function(original)
      return function(self, a, b)
         -- Put back what was hidden so the screen starts from its own state.
         set_controls(gct_locked_screens[i], self, true)
         local r = original(self, a, b)
         if turn_state() then
            gct_update_controls()
         end
         return r
      end
   end)
end

-- The pause menu: online players other than the host cannot load or cheat.
-- In an online game its Friends button (unused on PC) opens the Voice chat
-- screen instead.
wrap(ifs_freeform_menu, "Input_Accept", function(original)
   return function(self, a, b)
      if turn_state() and not GCT_NetIsHost() and (self.CurButton == "load" or self.CurButton == "cheat") then
         return
      end
      if turn_state() and self.CurButton == "friends" and gct_mp_voice then
         if ifelm_shellscreen_fnPlaySound then
            ifelm_shellscreen_fnPlaySound(self.acceptSound)
         end
         GCT_Log("Galactic Conquest menu: voice chat")
         -- A plain push: the menus' movie transition screen stayed under the
         -- voice screen here and put it straight back on Esc.
         ScriptCB_PushScreen("gct_mp_voice")
         return
      end
      return original(self, a, b)
   end
end)

-- Shows the menu's Friends button as "Voice chat" in an online game (and
-- puts it back as it was otherwise).
function gct_menu_voice_button(menu, layout)
   local b = type(menu) == "table" and type(menu.buttons) == "table" and menu.buttons.friends
   if type(b) ~= "table" or type(layout) ~= "table" or not ShowHideVerticalButtons then
      return
   end
   if turn_state() and gct_mp_voice then
      b.hidden = nil
      if RoundIFButtonLabel_fnSetUString then
         RoundIFButtonLabel_fnSetUString(b, ScriptCB_tounicode("Voice chat"))
      end
      b.gct_voice = true
   elseif b.gct_voice then
      b.gct_voice = nil
      if RoundIFButtonLabel_fnSetString then
         RoundIFButtonLabel_fnSetString(b, "ifs.onlinelobby.friendslist")
      end
      return -- the menu's own Enter set it hidden or not already
   else
      return
   end
   local cur = menu.CurButton
   local first = ShowHideVerticalButtons(menu.buttons, layout)
   menu.CurButton = cur or first
   if SetCurButton then
      SetCurButton(menu.CurButton)
   end
end

-- The AI's turn runs only on the host. Players just watch.
wrap(ifs_freeform_ai, "Enter", function(original)
   return function(self, a, b)
      if turn_state() and not GCT_NetIsHost() then
         -- No AI decisions here, but keep its drawing: the planets' colors
         -- and the fleets (without it the whole galaxy looked grey).
         self.Update = function(this, dt)
            if this.UpdateCommon then
               this:UpdateCommon(dt)
            end
         end
         return
      end
      return original(self, a, b)
   end
end)

-- Versus: both factions are human, so give both teams a controller. The game
-- then opens the map screen (not the AI) on either team's turn, everywhere.
function gct_versus_controllers()
   local main = ifs_freeform_main
   local t = turn_state()
   local versus = (GCT_NetIsHost() and game_mode() == "versus") or (t and t.mode == "versus")
   if versus and main and main.teamController then
      local c = main.startController or 0
      main.teamController[1] = main.teamController[1] or c
      main.teamController[2] = main.teamController[2] or c
   end
   return versus
end
local controllers_original = ifs_freeform_controllers
if type(controllers_original) == "function" then
   ifs_freeform_controllers = function(main, map)
      controllers_original(main, map)
      gct_versus_controllers()
   end
end

-- Leaving Galactic Conquest: each step is logged (a quit that did nothing
-- left no trace before).
wrap(ifs_freeform_menu, "Enter", function(original)
   return function(self, a, b)
      GCT_Log("the Galactic Conquest menu opened")
      gct_menu_choice = nil
      local r = original(self, a, b)
      gct_menu_voice_button(self, ifsfreeformmenu_vbutton_layout)
      return r
   end
end)
wrap(ifs_freeform_menu, "Input_Accept", function(original)
   return function(self, a, b)
      GCT_Log("Galactic Conquest menu: " .. tostring(self.CurButton))
      gct_menu_choice = self.CurButton
      return original(self, a, b)
   end
end)
if type(ScriptCB_QuitToWindows) == "function" and not gct_stock_quit_windows then
   gct_stock_quit_windows = ScriptCB_QuitToWindows
   ScriptCB_QuitToWindows = function(...)
      GCT_Log("quitting the game (asked from the menu)")
      return gct_stock_quit_windows(unpack(arg))
   end
end
if type(SetState) == "function" and not gct_stock_set_state then
   gct_stock_set_state = SetState
   SetState = function(state, a, b)
      GCT_Log("leaving Galactic Conquest for " .. tostring(state))
      return gct_stock_set_state(state, a, b)
   end
end
if type(Popup_YesNo) == "table" then
   wrap(Popup_YesNo, "Input_Accept", function(original)
      return function(self, a, b)
         GCT_Log("yes/no box: " .. tostring(self.CurButton))
         -- Quitting Galactic Conquest leaves the online game too: players see
         -- the host leave (and one is offered the game), the host sees a
         -- player leave, and Rejoin starts from a clean connection.
         if self.CurButton == "yes" and gct_menu_choice == "quit" and gct_online() then
            gct_menu_choice = nil
            GCT_Log("left the online game (quit Galactic Conquest)")
            GCT_NetLeave()
            gct_clear_online_state("quit Galactic Conquest")
         end
         return original(self, a, b)
      end
   end)
end

-- The galaxy's colors are the game's "as seen by the team whose turn it is".
-- Online, every machine sees it as its own team, on every turn: seen as the AI
-- (its turn in co-op) the game has no colors and every planet was grey.
-- The galaxy asks for team colours several times per planet every frame
-- (more with the Remaster mod), and each turn_state() builds a new table: the
-- garbage made the galaxy stutter. This machine's team is looked up again at
-- most every half second.
local color_team = { at = -1 }
wrap(ifs_freeform_main, "GetTeamColor", function(original)
   return function(self, team)
      local clock = now()
      if clock < color_team.at or clock - color_team.at > 0.5 then
         local t = turn_state()
         color_team.mine = t and t.teams and t.teams[GCT_NetSelf()]
         color_team.at = clock
      end
      local mine = color_team.mine
      local colors = self.teamColor
      if mine and type(colors) == "table" and type(colors[mine]) == "table" and type(colors[mine][team]) == "table" then
         local c = colors[mine][team]
         return c.r, c.g, c.b
      end
      return original(self, team)
   end
end)

-- Show whose turn it is in the player text of every GC screen.
wrap(ifs_freeform_main, "UpdatePlayerText", function(original)
   return function(self, elem)
      if type(self.teamName) ~= "table" then
         return -- the galaxy is not set up yet
      end
      original(self, elem)
      gct_player_elem = elem -- the screen on top shows this one; the clock redraws its name
      gct_turn_label(elem)
   end
end)

-- Whose turn it is (and the time left), in the player text's name line.
-- The clock calls only this every second: the game's whole UpdatePlayerText
-- also sets the faction seal's texture, and doing that every second made
-- the galaxy stutter (a 100 ms hitch each time, 0.9.36).
function gct_turn_label(elem)
   local t = turn_state()
   if not (t and elem and elem.name) then
      return
   end
   if not GCT_NetIsHost() and (GCT_KeepGet("battle_soon") or GCT_KeepGet("battle_live")) then
      -- A player waiting for the host's battle (not a popup: an open popup
      -- keeps the game from loading the battle).
      IFText_fnSetUString(elem.name, ScriptCB_tounicode("Waiting for the battle..."))
   elseif t.actor ~= "" then
      local text
      if t.actor == GCT_NetSelf() and not gct_waiting_for_host then
         text = "Your turn (captain)"
      else
         text = "Captain " .. clean_name(t.names and t.names[t.actor]) .. "'s turn"
      end
      if t.warn == t.actor then
         text = text .. " (idle)"
      end
      local time_left = gct_turn_clock and gct_turn_clock.text()
      if time_left then
         text = text .. "  " .. time_left
      end
      IFText_fnSetUString(elem.name, ScriptCB_tounicode(text))
   end
end

-- Ending a turn: the host does it for real and tells everyone; a player asks
-- the host, after sending the last of their changes.
wrap(ifs_freeform_main, "NextTurn", function(original)
   return function(self)
      if not gct_online() then
         return original(self)
      end
      if not GCT_NetIsHost() then
         if gct_may_act() then
            GCT_GcProposeState(gct_shared_state(), host_id())
            gct_waiting_for_host = true
            GCT_GcSend(host_id(), { kind = "end_turn" })
            GCT_Log("asked the host to end the turn")
         end
         return
      end
      local t = make_turn((self.turnNumber or 0) + 1, 3 - self.playerTeam)
      GCT_KeepSet("turn", t)
      gct_versus_controllers()
      original(self)
      remember_turn_start()
      broadcast_turn(t) -- the galaxy itself follows as live updates
   end
end)

-- Last Stand (co-op difficulty, 0.9.92): when a new galaxy first opens, the
-- players' side keeps a single planet, the one with their fleet if one has
-- it; the rest of their planets go to the AI side, and their fleets there
-- are removed. Once per game (kept, so the galaxy opening again after a
-- battle or a load does not do it again).
function gct_last_stand(main)
   if game_mode() ~= "coop" or host_setting("difficulty") ~= "laststand" or GCT_KeepGet("last_stand_done") then
      return
   end
   if (main.turnNumber or 1) > 1 or type(main.planetTeam) ~= "table" then
      return
   end
   GCT_KeepSet("last_stand_done", true)
   local us = host_team()
   local ai = 3 - us
   local planets, keep = {}, nil
   for p, team in pairs(main.planetTeam) do
      if team == us then
         table.insert(planets, p)
      end
   end
   table.sort(planets) -- the same choice every time for the same galaxy
   for _, p in ipairs(planets) do
      local f = main.planetFleet and main.planetFleet[p]
      if not keep and (f == us or f == 0) then
         keep = p
      end
   end
   keep = keep or planets[1]
   if not keep then
      return
   end
   for _, p in ipairs(planets) do
      if p ~= keep then
         main.planetTeam[p] = ai
         local f = main.planetFleet and main.planetFleet[p]
         if (f == us or f == 0) and main.DestroyFleet then
            main:DestroyFleet(us, p)
         end
      end
   end
   local f = main.planetFleet and main.planetFleet[keep]
   if not (f == us or f == 0) and main.CreateFleet then
      main:CreateFleet(us, keep)
   end
   GCT_Log("Last Stand: the players keep " .. tostring(keep) .. "; " .. (table.getn(planets) - 1) ..
           " planet(s) went to the AI")
end

-- The host starts the turn order when Galactic Conquest opens, and sends the
-- galaxy every time it opens (for example after a battle).
wrap(ifs_freeform_main, "Enter", function(original)
   return function(self, bFwd)
      original(self, bFwd)
      if not bFwd or not GCT_NetIsHost() then
         return
      end
      if GCT_KeepGet("battle_live") then
         gct_versus_controllers()
         return -- back from a battle: the galaxy goes out once, from after_battle
      end
      gct_versus_controllers()
      gct_last_stand(self)
      local t = make_turn(self.turnNumber or 1, self.playerTeam)
      remember_turn_start()
      broadcast_turn(t)
      send_galaxy()
   end
end)

-- Players who joined or left while the host was in a battle (recorded by
-- mission.lua): applied now that the galaxy's scripts run again.
if GCT_NetIsHost() then
   local changes = GCT_KeepGet("net_changes")
   if type(changes) == "table" then
      GCT_KeepSet("net_changes", nil)
      for _, c in ipairs(changes) do
         if type(c) == "table" and type(c.peer) == "string" then
            if c.kind == "joined" then
               host_player_joined(c.peer)
            elseif c.kind == "left" then
               host_player_left(c.peer)
            end
         end
      end
   end
end
