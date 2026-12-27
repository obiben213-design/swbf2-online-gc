-- Online Galactic Conquest: mission script.
--
-- Runs in each battle's Lua environment, once, on the first frame after the
-- battle has loaded. In an online Galactic Conquest battle it also:
--   * sets the respawn time (the game forces 15 s online; ours is 5 s),
--   * tells the host this machine has loaded, and on the host starts the
--     battle once every player is in (or after a time limit).
--
-- Functions from the mod: GCT_Log(text), GCT_Version(), GCT_Ping(),
-- GCT_NetIsHost(), GCT_NetSelf(), GCT_NetName(id), GCT_GcSend(peer, table),
-- GCT_KeepGet(name), GCT_KeepSet(name, value), GCT_BattleSpawnDelay(seconds),
-- GCT_BattleEndPregame().

GCT_Log("mission.lua: mod " .. GCT_Version() .. ", ping -> " .. GCT_Ping())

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

local kRespawnSeconds = 5
local kWaitSeconds = 150 -- the most the host waits for players to load (a join may be tried 3 times)

local live = GCT_KeepGet("battle_live")
local function now()
   if GCT_Clock then
      return GCT_Clock() -- real time
   end
   return ScriptCB_GetMissionTime and ScriptCB_GetMissionTime() or 0
end

if type(live) == "table" then
   local started = now()
   local respawn_set = 0
   local loaded = {}
   -- (begun: declared with the quit rules below)
   local all_in_at -- when everyone had loaded (the battle starts 5 s later)
   local last_note = now()
   local gone = {}
   local gone_at = {} -- host: when a player surrendered (still leaving the session)
   local out = {} -- players who have left the end-of-battle stats
   local surrendered = {} -- co-op players who quit on purpose

   -- The leader bonus turns on the hero part of the battle's network data on
   -- the host. A player whose game had it off read the host's hero data as
   -- other data and froze as the battle began (a player on the side with the
   -- bonus). Players turn it on too, from the start of the battle.
   -- Every machine sets it from the battle's bonuses as the battle opens, so
   -- one left on from the last battle does not stay on.
   -- The bonuses: the host's from the battle message it sent, a player's from
   -- that message as received (before 0.9.28 a player's had none, so a
   -- player's hero data stayed off and its game froze or crashed in battles
   -- with the leader bonus).
   local heroes_on = false
   local bonuses = (type(live.msg) == "table" and live.msg.bonus) or live.bonus
   if type(bonuses) == "table" then
      for _, bonus in pairs(bonuses) do
         if type(bonus) == "string" and string.find(bonus, "leader", 1, true) then
            heroes_on = true
         end
      end
   end
   if GCT_BattleHeroesOn then
      GCT_BattleHeroesOn(heroes_on)
   end
   heroes_on = heroes_on and not GCT_NetIsHost() -- the host's bonus keeps its own on

   local respawn_tries = 0
   local function set_respawn()
      respawn_tries = respawn_tries + 1
      if GCT_BattleSpawnDelay(kRespawnSeconds) then
         if respawn_set == 0 then
            GCT_Log("battle: respawn time " .. kRespawnSeconds .. " s")
         end
         respawn_set = respawn_set + 1
      end
   end
   set_respawn()

   -- This player's own mouse settings, as they were in the menus (shell.lua,
   -- gct_note_mouse_prefs): the battle the mod starts can come up with the
   -- defaults. Again a few seconds in, in case loading set them later.
   local mouse_checks = 0
   local function keep_mouse_prefs()
      mouse_checks = mouse_checks + 1
      local want = GCT_KeepGet("mouse_prefs")
      if type(want) ~= "table" or not (ScriptCB_GetMouseSensitivity and ScriptCB_SetMouseSensitivity) then
         return
      end
      local sens = ScriptCB_GetMouseSensitivity()
      local assist = ScriptCB_GetMouseTurnAssist and ScriptCB_GetMouseTurnAssist() or nil
      if mouse_checks == 1 or sens ~= want.sens or assist ~= want.assist then
         GCT_Log("battle: mouse sensitivity " .. tostring(sens) .. " here (" .. tostring(want.sens) ..
                 " in the menus), turn assist " .. tostring(assist) .. " here (" .. tostring(want.assist) .. " in the menus)")
      end
      if type(want.sens) == "number" and sens ~= want.sens then
         pcall(ScriptCB_SetMouseSensitivity, want.sens)
         GCT_Log("battle: mouse sensitivity put back to " .. want.sens)
      end
      if type(want.assist) == "number" and assist ~= want.assist and ScriptCB_SetMouseTurnAssist then
         pcall(ScriptCB_SetMouseTurnAssist, want.assist)
         GCT_Log("battle: turn assist put back to " .. want.assist)
      end
   end
   keep_mouse_prefs()

   -- Which team this machine's faction is on this map (logged, so a wrong
   -- side shows in the log).
   local side_ids = { all = 1, imp = 2, rep = 3, cis = 4 }
   local code = GCT_KeepGet("battle_side")
   local my_team -- this machine's faction's team on this map
   if GetTeamFactionId and type(code) == "string" then
      local f1, f2 = GetTeamFactionId(1), GetTeamFactionId(2)
      local want = side_ids[code]
      my_team = (f1 == want and 1) or (f2 == want and 2) or nil
      GCT_Log("battle: on this map team 1 is faction " .. tostring(f1) .. ", team 2 is faction " ..
              tostring(f2) .. "; this machine (" .. code .. ") belongs on team " .. tostring(my_team))
   end
   -- The side select can only pick this machine's team (or spectate): the
   -- game reads whichever button the mouse was last over when it is clicked.
   -- In co-op every human is on that side, so it is every player's start
   -- team too (the game's own balancing split two players across the sides).
   if GCT_BattleWantTeam then
      GCT_BattleWantTeam(my_team or 0, live.mode == "coop")
   end
   -- Versus: each player's side, by their galaxy team's faction. The game's
   -- own balancing gave the host team 2 and the first player team 1 whatever
   -- their factions, and put them there on spawns and hero respawns.
   if live.mode == "versus" and GCT_BattlePlayerTeam and GetTeamFactionId and type(live.teams) == "table"
      and type(live.codes) == "table" then
      GCT_BattlePlayerTeam()
      local f1, f2 = GetTeamFactionId(1), GetTeamFactionId(2)
      for peer, gc_team in pairs(live.teams) do
         local id = side_ids[live.codes[gc_team]]
         local team = (f1 == id and 1) or (f2 == id and 2) or nil
         if team and type(peer) == "string" then
            GCT_BattlePlayerTeam(peer, team)
            GCT_Log("battle: " .. GCT_NetName(peer) .. " (" .. tostring(live.codes[gc_team]) .. ") is on team " .. team)
         end
      end
   end

   -- The leader bonus for a team with no human player: the game never makes
   -- an AI soldier the hero in an online battle. The host does: once the
   -- bonus has unlocked the leader, the next soldier of that team waiting to
   -- respawn comes back as the hero (the game picks the hero class for it).
   -- After the hero dies, the next one comes after the bonus's 120 s.
   local ai_leaders = {} -- battle team -> { died_at = time the hero died }
   if GCT_NetIsHost() and GCT_BattleHero and GetTeamFactionId and type(live.codes) == "table"
      and type(live.msg) == "table" and type(live.msg.bonus) == "table" then
      local human = {}
      if live.host_team then
         human[live.host_team] = true
      end
      for _, peer in ipairs(live.players or {}) do
         if type(live.teams) == "table" and live.teams[peer] then
            human[live.teams[peer]] = true
         end
      end
      for gc_team = 1, 2 do
         local bonus = live.msg.bonus[gc_team]
         local id = side_ids[live.codes[gc_team]]
         if type(bonus) == "string" and string.find(bonus, "leader$") and not human[gc_team] and id then
            local team = (GetTeamFactionId(1) == id and 1) or (GetTeamFactionId(2) == id and 2) or nil
            if team then
               ai_leaders[team] = {}
               GCT_Log("battle: team " .. team .. " (the AI) has the leader bonus; the host gives it its hero")
            end
         end
      end
   end

   -- The leader bonus for a team with two or more human players: the host
   -- picks the hero itself, taking turns down the team's players (the host
   -- first if it is on the team). The game's own pick draws among the
   -- players at random every frame until one has spawned; battles with the
   -- bonus on such a team froze every player as they began.
   gct_human_leaders = {} -- battle team -> { peers = {...}, next = index }
   if GCT_NetIsHost() and GCT_BattleSetHeroPlayer and GCT_BattleHero and GetTeamFactionId and
      type(live.codes) == "table" and type(live.msg) == "table" and type(live.msg.bonus) == "table" then
      for gc_team = 1, 2 do
         local bonus = live.msg.bonus[gc_team]
         local id = side_ids[live.codes[gc_team]]
         if type(bonus) == "string" and string.find(bonus, "leader$") and id then
            local peers = {}
            if live.host_team == gc_team then
               table.insert(peers, GCT_NetSelf())
            end
            for _, peer in ipairs(live.players or {}) do
               if type(live.teams) == "table" and live.teams[peer] == gc_team then
                  table.insert(peers, peer)
               end
            end
            local team = (GetTeamFactionId(1) == id and 1) or (GetTeamFactionId(2) == id and 2) or nil
            if team and table.getn(peers) >= 2 then
               gct_human_leaders[team] = { peers = peers, next = 1 }
               GCT_Log("battle: team " .. team .. " has the leader bonus and " .. table.getn(peers) ..
                       " players; the host picks the hero, in turn")
            end
         end
      end
   end

   -- The leader bonus on one side turns on the game's multiplayer hero
   -- system, which unlocked a hero for the other side too. The host keeps
   -- the hero of a side without the bonus locked.
   local no_leader = {} -- battle team -> true
   if GCT_NetIsHost() and GCT_BattleBlockHero and GetTeamFactionId and type(live.codes) == "table" and
      type(live.msg) == "table" and type(live.msg.bonus) == "table" then
      local any = false
      for gc_team = 1, 2 do
         local bonus = live.msg.bonus[gc_team]
         if type(bonus) == "string" and string.find(bonus, "leader$") then
            any = true
         end
      end
      for gc_team = 1, 2 do
         local bonus = live.msg.bonus[gc_team]
         local id = side_ids[live.codes[gc_team]]
         local team = id and ((GetTeamFactionId(1) == id and 1) or (GetTeamFactionId(2) == id and 2)) or nil
         if any and team and not (type(bonus) == "string" and string.find(bonus, "leader$")) then
            no_leader[team] = true
            GCT_Log("battle: team " .. team .. " has no leader bonus; the host keeps its hero locked")
         end
      end
   end

   local function tend_human_leaders()
      for team, state in pairs(gct_human_leaders) do
         local unlocked, player, next_player, ai = GCT_BattleHero(team)
         if unlocked and player == -1 and next_player == -1 and ai == -1 then
            local n = table.getn(state.peers)
            for k = 0, n - 1 do
               local i = math.mod(state.next - 1 + k, n) + 1
               if GCT_BattleSetHeroPlayer(team, state.peers[i]) then
                  GCT_Log("battle: " .. GCT_NetName(state.peers[i]) .. " is team " .. team .. "'s leader")
                  state.next = math.mod(i, n) + 1
                  break
               end
            end
         end
      end
   end

   local kHeroRespawn = 120 -- the leader bonus's wait after its hero dies

   local function waiting_soldier(team)
      if not (GetTeamSize and GetTeamMember and GetCharacterUnit) then
         return nil
      end
      for i = 0, GetTeamSize(team) - 1 do
         local who = GetTeamMember(team, i)
         if who and not GetCharacterUnit(who) and not (IsCharacterHuman and IsCharacterHuman(who)) then
            return who
         end
      end
      return nil
   end

   local function tend_ai_leaders()
      for team, state in pairs(ai_leaders) do
         local unlocked, player, next_player, ai = GCT_BattleHero(team)
         if ai ~= nil and ai >= 0 then
            state.had_hero = true
         elseif state.had_hero then
            state.had_hero = nil
            state.died_at = now()
            GCT_Log("battle: team " .. team .. "'s AI leader died; the next comes in " .. kHeroRespawn .. " s")
         end
         if unlocked and ai == -1 and player == -1 and next_player == -1
            and (not state.died_at or now() - state.died_at >= kHeroRespawn) then
            local who = waiting_soldier(team)
            if who and GCT_BattleSetAIHero(team, who) then
               state.died_at = nil
               state.had_hero = true
            end
         end
      end
   end

   -- The side select: "Auto" (and the other side) mean this machine's
   -- faction. The game's own Auto hands the choice to the server's team
   -- balancing in an online game, which put players on the wrong side.
   local side_noted
   local buttons_noted

   -- Hides the side select's Auto button and the other side's button, so the
   -- only side to click is this machine's faction (and spectate). Setting the
   -- choice alone lost to the mouse: passing over Auto just before the click
   -- made the game read Auto.
   -- The unofficial v1.3 patch shows "fakeTeam1"/"fakeTeam2" instead on maps
   -- with custom era sides (its Update turns a click on one into team1/team2),
   -- so the other side's fake button is hidden too.
   -- The buttons to hide, found once (walking the screen each tick and
   -- hiding them again each time made the side select stutter, with the
   -- mouse cursor jumping).
   local side_targets
   local function hide_side_buttons(screen)
      if side_targets then
         for _, v in ipairs(side_targets) do
            if not (IFObj_fnGetVis and not IFObj_fnGetVis(v)) then
               IFObj_fnSetVis(v, nil) -- shown again (the screen opened again)
            end
         end
         return
      end
      local other = "team" .. (3 - my_team)
      local other_fake = "fakeTeam" .. (3 - my_team)
      local found, hidden = {}, {}
      local targets = {}
      local function visit(t, depth, seen)
         if depth > 3 or seen[t] then
            return
         end
         seen[t] = true
         for key, v in pairs(t) do
            if type(v) == "table" then
               local tag = (type(v.tag) == "string" and v.tag) or (type(key) == "string" and key) or nil
               if tag == "auto" or tag == "team1" or tag == "team2" or tag == "spec" or
                  tag == "fakeTeam1" or tag == "fakeTeam2" then
                  found[tag] = true
               end
               if (tag == "auto" or tag == other or tag == other_fake) and IFObj_fnSetVis then
                  IFObj_fnSetVis(v, nil)
                  hidden[tag] = true
                  table.insert(targets, v)
               else
                  visit(v, depth + 1, seen)
               end
            end
         end
      end
      visit(screen, 1, {})
      if table.getn(targets) > 0 then
         side_targets = targets
      end
      if not buttons_noted then
         buttons_noted = true
         local f, h = {}, {}
         for k, _ in pairs(found) do table.insert(f, k) end
         for k, _ in pairs(hidden) do table.insert(h, k) end
         GCT_Log("battle: side select buttons found: " .. table.concat(f, ", ") .. "; hidden: " ..
                 (table.getn(h) > 0 and table.concat(h, ", ") or "none"))
      end
   end

   -- Once this machine's player has picked a side (the class screen opens),
   -- the sides are locked: the game otherwise lets a player change sides at
   -- any time in an online battle (a click on the other side's emblem on the
   -- class screen, or Back to the side select), and the host takes it.
   -- Before the pick the lock stays off, or the side select offers only Auto.
   local side_picked
   local class_screen_wrapped
   local function wrap_class_screen()
      local screen = ifs_pc_SpawnSelect
      if class_screen_wrapped or type(screen) ~= "table" or type(screen.Enter) ~= "function" then
         return
      end
      class_screen_wrapped = true
      local enter = screen.Enter
      screen.Enter = function(this, a, b, c)
         if my_team and not side_picked then
            side_picked = true
            GCT_Log("battle: side picked here; locking sides")
         end
         return enter(this, a, b, c)
      end
   end
   wrap_class_screen()

   local function keep_side()
      wrap_class_screen()
      local locked = false
      if my_team and GCT_BattleLockSides then
         locked = GCT_BattleLockSides(side_picked and true or false) and side_picked
      end
      local screen = my_team and not locked and ifs_sideselect1
      if type(screen) ~= "table" then
         return
      end
      hide_side_buttons(screen)
      local want = "team" .. my_team
      local cur = screen.CurButton
      -- For the log: the side select still up long after loading (0.9.96).
      if not side_picked and now() >= (gct_side_wait_note or 0) then
         if gct_side_wait_note then
            GCT_Log("battle: side select still open here, selected: " .. tostring(cur))
         end
         gct_side_wait_note = now() + 10
      end
      -- Only off a hidden button (Auto or the other side, from the keyboard
      -- or a click just before they were hidden). Setting it every tick while
      -- the mouse was over nothing fought the mouse. The side the game reads
      -- is made this machine's anyway (hooks.cpp, GetTeamSelection).
      if cur == "auto" or cur == "team" .. (3 - my_team) or cur == "fakeTeam" .. (3 - my_team) then
         screen.CurButton = want
         if not side_noted then
            side_noted = true
            GCT_Log("battle: side select set to this machine's faction (team " .. my_team .. ")")
         end
      end
   end
   keep_side()

   if GCT_NetIsHost() then
      -- The host's game offers "Space to start" in the wait before the
      -- battle; online the battle starts only once everyone has loaded.
      GCT_BattleHoldPregame(true)
   end
   if not GCT_NetIsHost() and type(live.host) == "string" then
      GCT_GcSend(live.host, { kind = "battle_loaded" })
      GCT_Log("battle: loaded, told the host")
   end

   local function everyone_in()
      if type(live.players) ~= "table" then
         return true
      end
      for _, peer in ipairs(live.players) do
         if not loaded[peer] then
            return false
         end
      end
      return true
   end

   -- Leaving on purpose (Quit in the pause menu) before the battle is over
   -- is a surrender: that side loses. Leaving by accident (a crash, closing
   -- the game, a lost connection) restarts the battle instead (below).
   stock_quit_to_shell = ScriptCB_QuitToShell
   local player_leaving -- a player told to leave by the host
   local surrender_since -- host: when a surrender ended the battle (it leaves once the players have)
   local host_left -- host: has left the battle
   local pause_closed -- host: its pause menu was closed before it leaves

   local function battle_over()
      return ScriptCB_IsGameOver and ScriptCB_IsGameOver()
   end

   local begun -- the battle has started (set below); declared here for the quit rules

   -- Before the battle has started (someone has not loaded), leaving calls it
   -- off: no winner, the galaxy goes back to the attack. The players leave
   -- first, then the host.
   local function host_call_off(who)
      GCT_Log("battle: " .. who .. " left before the battle started; it is called off (no winner)")
      live.cancelled = true
      GCT_KeepSet("battle_live", live)
      GCT_BattleIgnoreResult(true)
      surrender_since = now()
      for _, peer in ipairs(live.players or {}) do
         GCT_GcSend(peer, { kind = "battle_end_now" })
      end
   end

   local function host_surrender(team, who)
      if not begun then
         return host_call_off(who)
      end
      local winner = 3 - team
      GCT_Log("battle: " .. who .. " surrendered; team " .. winner .. " wins")
      GCT_BattleForceResult(winner)
      -- The players leave first, then the host: the host leaving first
      -- closes the battle under them (they were dropped).
      surrender_since = now()
      for _, peer in ipairs(live.players or {}) do
         GCT_GcSend(peer, { kind = "battle_end_now" })
      end
   end

   if type(stock_quit_to_shell) == "function" then
      ScriptCB_QuitToShell = function(...)
         if GCT_NetIsHost() and surrender_since then
            return -- already leaving, once the players are out
         end
         if not battle_over() then
            if GCT_NetIsHost() then
               host_surrender(live.host_team or 1, "the host")
               return -- the host leaves once the players have (gct_on_frame)
            elseif type(live.host) == "string" then
               GCT_GcSend(live.host, { kind = "battle_surrender" })
               GCT_Log("battle: surrendered")
            end
         end
         return stock_quit_to_shell(unpack(arg))
      end
   end

   -- A player's connection to the host dropped during the battle (a crash,
   -- the game closed): an accident.
   function gct_on_net_event(kind, peer, text)
      -- The galaxy's scripts are not running during a battle: players who
      -- join or leave now are applied when the galaxy opens again.
      if GCT_NetIsHost() and peer and (kind == "joined" or kind == "left") then
         local changes = GCT_KeepGet("net_changes") or {}
         if table.getn(changes) < 64 then
            table.insert(changes, { kind = kind, peer = peer })
            GCT_KeepSet("net_changes", changes)
         end
         if kind == "joined" then
            GCT_Log("battle: " .. GCT_NetName(peer) .. " joined the game; they come in after the battle")
         end
      end
      if kind == "left" and GCT_NetIsHost() and peer then
         GCT_Log("battle: " .. GCT_NetName(peer) .. " lost the connection")
         gct_battle_player_left(peer)
      end
      -- Shown in the galaxy after the battle (online.lua). A player whose
      -- host left: the galaxy offers the next player the game.
      local was_player = peer == live.host
      for _, p in ipairs(live.players or {}) do
         if p == peer then
            was_player = true
         end
      end
      if kind == "left" and peer and was_player then
         local t = GCT_KeepGet("turn")
         if not GCT_NetIsHost() and t and type(t.seats) == "table" and t.seats[1] == peer then
            GCT_Log("battle: the host left")
            GCT_KeepSet("host_left_battle", { peer = peer, turn = t })
         else
            local names = GCT_KeepGet("battle_left") or {}
            if table.getn(names) < 8 then
               table.insert(names, GCT_NetName(peer))
               GCT_KeepSet("battle_left", names)
            end
         end
      end
   end

   function gct_on_gc_message(from, m)
      if type(m) ~= "table" then
         return
      end
      if m.kind == "voice_rule" and not GCT_NetIsHost() then
         -- The host's voice setting (a player is connected to the host alone).
         if GCT_VoiceSetEveryoneOff then
            GCT_VoiceSetEveryoneOff(m.off == true)
         end
         return
      end
      if m.kind == "battle_loaded" and GCT_NetIsHost() then
         loaded[from] = true
         GCT_Log("battle: " .. GCT_NetName(from) .. " has loaded")
      elseif m.kind == "battle_surrender" and GCT_NetIsHost() then
         gone[from] = true
         gone_at[from] = gone_at[from] or now()
         if live.mode == "versus" and type(live.teams) == "table" and live.teams[from] then
            host_surrender(live.teams[from], GCT_NetName(from))
         else
            GCT_Log("battle: " .. GCT_NetName(from) .. " left the battle (co-op: it goes on)")
            surrendered[from] = true
         end
      elseif m.kind == "battle_end_now" and not GCT_NetIsHost() and from == live.host then
         if not player_leaving then
            player_leaving = true
            GCT_GcSend(live.host, { kind = "battle_out" })
            GCT_Log("battle: the host ended the battle (a surrender); leaving first")
            stock_quit_to_shell()
         end
      elseif m.kind == "battle_out" and GCT_NetIsHost() then
         out[from] = out[from] or now()
         GCT_Log("battle: " .. GCT_NetName(from) .. " is leaving the stats")
      elseif m.kind == "battle_left" and GCT_NetIsHost() then
         if type(m.winner) == "number" and m.winner > 0 then
            GCT_Log("battle: " .. GCT_NetName(from) .. " saw the battle end")
            return
         end
         GCT_Log("battle: " .. GCT_NetName(from) .. " left the battle")
         gct_battle_player_left(from)
      end
   end

   -- Versus: a team with no player left in the battle cancels it; the galaxy
   -- goes back to before the battle and it starts again from the attack.
   -- Co-op: the battle goes on and the player can join again.
   function gct_battle_player_left(peer)
      local in_battle = false
      for _, p in ipairs(live.players or {}) do
         if p == peer then
            in_battle = true
         end
      end
      if not in_battle then
         -- Joined the game during the battle (they come in after it), so not
         -- one of its players: their leaving changes nothing here. (A player
         -- who rejoined mid-battle and left again cancelled the battle.)
         GCT_Log("battle: " .. GCT_NetName(peer) .. " was not in this battle; it goes on")
         return
      end
      if ScriptCB_IsGameOver and ScriptCB_IsGameOver() then
         return -- the battle is over; everyone is leaving
      end
      if surrender_since then
         return -- already ending (a surrender)
      end
      gone[peer] = true
      if live.mode ~= "versus" then
         -- Co-op: the battle goes on; a player who dropped by accident is
         -- let back in (one who quit on purpose is not pulled back).
         if type(live.msg) == "table" and not surrendered[peer] then
            GCT_GcSend(peer, live.msg)
            GCT_Log("battle: " .. GCT_NetName(peer) .. " can join again")
         end
         return
      end
      if type(live.teams) ~= "table" then
         return
      end
      local team = live.teams[peer]
      for _, other in ipairs(live.players or {}) do
         if not gone[other] and live.teams[other] == team then
            return -- a teammate is still in
         end
      end
      if team == live.host_team then
         return
      end
      GCT_Log("battle: team " .. tostring(team) .. " has no player left; the battle is cancelled")
      live.cancelled = true
      GCT_KeepSet("battle_live", live)
      GCT_BattleIgnoreResult(true) -- no winner: the galaxy goes back to the attack
      if stock_quit_to_shell then
         stock_quit_to_shell()
      end
   end

   -- The end-of-battle stats: the game can leave them at once (it did on the
   -- host). Hold them on screen for a few seconds on every machine first.
   -- Counted in mod ticks (10 a second, real time): the battle clock may stop
   -- once it is over.
   -- Players leave first (each tells the host), then the host: a host that
   -- leaves first ends the session under the players ("connection lost").
   local kStatsTicks = 50
   local kHostWaitTicks = 150 -- the most the host waits for players to leave
   local stats_ticks -- ticks left before the stats close
   local left -- this machine has left the stats

   -- A player who says they are leaving (or surrendered) is still in the
   -- game's session for a moment while their game closes the battle; the
   -- host waits a little longer, or it ended the session under them and
   -- they saw "connection lost" (0.9.61: the host left 0.1 s after a
   -- player's surrender). A player whose connection dropped is out at once.
   local kOutGrace = 3 -- seconds
   -- The host's difficulty or custom rules (shell.lua, gct_battle_rules), set
   -- as the battle starts: each side's tickets (a number to have, or more on
   -- top of the map's own) and how many units it has in the field. The host
   -- runs the battle and the AI, so the game passes these on to the players.
   function gct_apply_battle_rules()
      local r = live.rules
      if type(r) ~= "table" then
         return
      end
      if not my_team then
         GCT_Log("battle: " .. tostring(r.name) .. " rules not used: this machine's team on this map is not known")
         return
      end
      local by_team = { [my_team] = r.own, [3 - my_team] = r.other }
      for team = 1, 2 do
         local side = by_team[team]
         -- Both armies were made big as the map loaded (mission_early.lua);
         -- a side these rules give no unit count goes back to the map's own.
         local own_count = type(gct_map_unit_counts) == "table" and gct_map_unit_counts[team]
         if own_count and SetUnitCount and not (type(side) == "table" and type(side.units) == "number") then
            SetUnitCount(team, own_count)
            GCT_Log("battle: team " .. team .. " keeps the map's own " .. own_count .. " units in the field")
         end
         if type(side) == "table" then
            local before = GetReinforcementCount and GetReinforcementCount(team)
            if SetReinforcementCount and type(side.tickets) == "number" then
               SetReinforcementCount(team, side.tickets)
            elseif SetReinforcementCount and type(side.add) == "number" and type(before) == "number" and before >= 0 then
               SetReinforcementCount(team, before + side.add)
            end
            if SetUnitCount and type(side.units) == "number" then
               SetUnitCount(team, math.max(1, math.min(75, side.units)))
            end
            GCT_Log("battle: " .. tostring(r.name) .. " rules: team " .. team .. " (" ..
                    ((team == my_team) and "the host's side" or "the other side") .. ") tickets " .. tostring(before) ..
                    " -> " .. tostring(GetReinforcementCount and GetReinforcementCount(team)) .. ", units in the field " ..
                    tostring(side.units or "the map's own"))
         end
      end
   end

   -- No more soldiers in the field than a side has tickets for (0.9.96),
   -- and the players get the last of them. The host lets a side's AI
   -- soldiers spawn only while it has fewer alive than its tickets, less
   -- one ticket kept for each human player on that side; so a side never
   -- has more soldiers fighting than it has tickets, and when its tickets
   -- run low only the players can still come back.
   gct_spawn_humans = nil -- battle team -> human players on it (worked out once)
   gct_spawn_allowed = {} -- what AllowAISpawn was last set to, per team
   gct_spawn_check_at = 0
   function gct_ticket_spawn_cap()
      if not (AllowAISpawn and GetReinforcementCount and GetNumTeamMembersAlive) then
         return
      end
      if now() < gct_spawn_check_at then
         return
      end
      gct_spawn_check_at = now() + 0.25
      if not gct_spawn_humans then
         gct_spawn_humans = { [1] = 0, [2] = 0 }
         local players = 1 + table.getn(live.players or {}) -- the host and the players
         if live.mode == "versus" and type(live.teams) == "table" and type(live.codes) == "table" and GetTeamFactionId then
            local f1, f2 = GetTeamFactionId(1), GetTeamFactionId(2)
            local seen_host = false
            for peer, gc_team in pairs(live.teams) do
               local id = side_ids[live.codes[gc_team]]
               local team = (f1 == id and 1) or (f2 == id and 2) or nil
               if team then
                  gct_spawn_humans[team] = gct_spawn_humans[team] + 1
               end
               if peer == live.host then
                  seen_host = true
               end
            end
            if not seen_host and my_team then
               gct_spawn_humans[my_team] = gct_spawn_humans[my_team] + 1
            end
         elseif my_team then
            gct_spawn_humans[my_team] = players
         end
         GCT_Log("battle: soldiers capped by tickets; players kept the last tickets (team 1: " ..
                 gct_spawn_humans[1] .. ", team 2: " .. gct_spawn_humans[2] .. ")")
      end
      -- How many are really fighting, every 30 s (Phase 10).
      if now() - (gct_alive_logged or -100) >= 30 then
         gct_alive_logged = now()
         GCT_Log("battle: in the field now: team 1 " .. tostring(GetNumTeamMembersAlive(1)) ..
                 ", team 2 " .. tostring(GetNumTeamMembersAlive(2)))
      end
      for team = 1, 2 do
         local tickets = GetReinforcementCount(team)
         if type(tickets) == "number" and tickets >= 0 then
            local alive = GetNumTeamMembersAlive(team) or 0
            local allow = alive < tickets - (gct_spawn_humans[team] or 0)
            if gct_spawn_allowed[team] ~= allow then
               gct_spawn_allowed[team] = allow
               AllowAISpawn(team, allow)
               -- Logged at most every 10 s a team (it can switch with every death).
               gct_spawn_logged = gct_spawn_logged or {}
               if now() - (gct_spawn_logged[team] or -100) >= 10 then
                  gct_spawn_logged[team] = now()
                  GCT_Log("battle: team " .. team .. " AI soldiers " .. (allow and "spawn again" or "held back") ..
                          " (" .. alive .. " alive, " .. tickets .. " tickets)")
               end
            end
         end
      end
   end

   -- Hover tanks and speeder bikes for the AI (0.9.98 on). With the host's
   -- "AI boarding walk" fix (battle_fixes.cpp) soldiers can reach these
   -- vehicles; on top of that the host sends the
   -- nearest AI soldier (within 50 m, of the vehicle's side or any side for
   -- a vehicle of no side) to an empty hover vehicle that has sat still for
   -- 8 s, with the game's own "get in" order; another is sent if it is still
   -- empty 15 s later. AIVehicleOrders=0 under [Battle] in gct.ini turns
   -- this off (GCT_BattleHovers gives nothing then).
   gct_hover_seen = {} -- vehicle -> { x, z, since = time it has sat still from }
   gct_hover_sent = {} -- vehicle -> { who = character, at = time }
   gct_hover_check_at = 0
   function gct_tend_hovers()
      if not (GCT_BattleHovers and GCT_BattleBoard and GetWorldPosition and GetTeamSize and GetTeamMember
              and GetCharacterUnit and GetCharacterVehicle and IsObjectAlive and GetObjectTeam) then
         return
      end
      if now() < gct_hover_check_at then
         return
      end
      gct_hover_check_at = now() + 1
      local hovers = GCT_BattleHovers()
      if type(hovers) ~= "table" or table.getn(hovers) == 0 then
         return
      end
      if not gct_hover_noted then
         gct_hover_noted = true
         GCT_Log("battle: AI vehicle orders on: " .. table.getn(hovers) .. " hover vehicle(s)")
      end
      -- Occupied vehicles, and AI soldiers on foot not already sent.
      local busy, ai, going = {}, {}, {}
      for _, sent in pairs(gct_hover_sent) do
         going[sent.who] = true
      end
      for team = 1, 2 do
         for i = 0, (GetTeamSize(team) or 0) - 1 do
            local who = GetTeamMember(team, i)
            if who then
               local in_vehicle = GetCharacterVehicle(who)
               if in_vehicle then
                  busy[in_vehicle] = true
               else
                  local unit = GetCharacterUnit(who)
                  if unit and IsObjectAlive(unit) then
                     local x, y, z = GetWorldPosition(unit)
                     if x and not (IsCharacterHuman and IsCharacterHuman(who)) and not going[who] then
                        table.insert(ai, { who = who, team = team, x = x, z = z })
                     end
                  end
               end
            end
         end
      end
      local seen, sent = {}, {}
      for _, v in ipairs(hovers) do
         local x, y, z = GetWorldPosition(v)
         if x and IsObjectAlive(v) and not busy[v] then
            local was = gct_hover_seen[v]
            if not was or math.abs(was.x - x) > 0.5 or math.abs(was.z - z) > 0.5 then
               was = { x = x, z = z, since = now() }
            end
            seen[v] = was
            local pending = gct_hover_sent[v]
            if pending and now() - pending.at < 15 then
               sent[v] = pending
            elseif now() - was.since >= 8 then
               local vteam = GetObjectTeam(v) or 0
               local best, best_d
               for _, s in ipairs(ai) do
                  if (vteam == 0 or vteam == s.team) and not going[s.who] then
                     local d = (s.x - x) * (s.x - x) + (s.z - z) * (s.z - z)
                     if d <= 2500 and (not best_d or d < best_d) then
                        best, best_d = s, d
                     end
                  end
               end
               if best and GCT_BattleBoard(best.who, v) then
                  going[best.who] = true -- one vehicle per soldier
                  sent[v] = { who = best.who, at = now() }
               end
            end
         end
      end
      gct_hover_seen = seen
      gct_hover_sent = sent
   end

   local function all_out()
      for _, peer in ipairs(live.players or {}) do
         local at = out[peer] or gone_at[peer]
         if not (gone[peer] and not gone_at[peer]) and not (at and now() - at >= kOutGrace) then
            return false
         end
      end
      return true
   end

   local function may_leave()
      if stats_ticks > 0 then
         return false
      end
      if GCT_NetIsHost() then
         return all_out() or stats_ticks <= -kHostWaitTicks
      end
      return true
   end

   local function leave_stats(quit)
      if not GCT_NetIsHost() and type(live.host) == "string" then
         GCT_GcSend(live.host, { kind = "battle_out" })
      end
      GCT_Log("battle: leaving the stats")
      if GCT_NetIsHost() then
         quit()
      else
         -- A player's stats screen never closes by itself (the host's game
         -- ends it); a player leaves the battle the way Quit does.
         stock_quit_to_shell()
      end
   end

   local function stats_start()
      if not stats_ticks then
         stats_ticks = kStatsTicks
         GCT_Log("battle: over; stats for 5 s")
      end
   end
   local stock_quit_from_stats = ScriptCB_QuitFromStats
   if type(stock_quit_from_stats) == "function" then
      ScriptCB_QuitFromStats = function(...)
         stats_start()
         if not left and may_leave() and stock_quit_from_stats then
            left = true
            local quit = stock_quit_from_stats
            stock_quit_from_stats = nil
            local args = arg
            return leave_stats(function() return quit(unpack(args)) end)
         end
      end
   end

   -- The host's voice distances for this map (C checks the numbers).
   if type(live.voice) == "table" and GCT_VoiceSetBattleDistances then
      GCT_VoiceSetBattleDistances(tonumber(live.voice.full) or 2, tonumber(live.voice.range) or 40,
                                  live.voice.walls == true)
   end

   -- Voice chat in the battle's pause menu. Its Friends and Recent buttons
   -- (unused on PC in these battles) become "Voice chat: On/Off" and "All
   -- voices: N%" (each press a step louder, round to muted). Existing buttons
   -- are reused: the menu is built before this script runs.
   local kVoiceSteps = { 0, 25, 50, 75, 100, 125, 150, 175, 200 }
   local function pause_voice_labels(menu)
      local b = type(menu) == "table" and type(menu.buttons) == "table" and menu.buttons
      if not (b and b.friends and b.recent and RoundIFButtonLabel_fnSetUString and GCT_VoiceEnabled) then
         return false
      end
      local host_off = GCT_VoiceEveryoneOff and GCT_VoiceEveryoneOff()
      local text
      if host_off then
         text = "Voice chat: off (the host turned it off)"
      else
         text = "Voice chat: " .. (GCT_VoiceEnabled() and "On" or "Off")
      end
      RoundIFButtonLabel_fnSetUString(b.friends, ScriptCB_tounicode(text))
      local v = GCT_VoiceMaster and GCT_VoiceMaster() or 100
      RoundIFButtonLabel_fnSetUString(b.recent, ScriptCB_tounicode("All voices: " .. ((v <= 0) and "muted" or (v .. "%"))))
      return true
   end
   if type(ifs_pausemenu) == "table" and type(ifs_pausemenu.Enter) == "function" and ShowHideVerticalButtons
      and type(ifspausemenu_vbutton_layout) == "table" and GCT_VoiceEnabled then
      local stock_enter = ifs_pausemenu.Enter
      ifs_pausemenu.Enter = function(this, a, b, c)
         local r = stock_enter(this, a, b, c)
         if pause_voice_labels(this) then
            this.buttons.friends.hidden = nil
            this.buttons.recent.hidden = nil
            local cur = this.CurButton
            local first = ShowHideVerticalButtons(this.buttons, ifspausemenu_vbutton_layout)
            this.CurButton = cur or first
            if SetCurButton then
               SetCurButton(this.CurButton)
            end
         end
         return r
      end
      local stock_accept = ifs_pausemenu.Input_Accept
      ifs_pausemenu.Input_Accept = function(this, a, b)
         if this.CurButton == "friends" or this.CurButton == "recent" then
            -- A held mouse button repeats this every frame: act on the press.
            local t = now()
            local held = this.gct_accept_t and t - this.gct_accept_t < 0.2
            this.gct_accept_t = t
            if held then
               return
            end
            if ifelm_shellscreen_fnPlaySound then
               ifelm_shellscreen_fnPlaySound(this.acceptSound)
            end
            if this.CurButton == "friends" and not (GCT_VoiceEveryoneOff and GCT_VoiceEveryoneOff()) then
               GCT_VoiceSetEnabled(not GCT_VoiceEnabled())
            elseif this.CurButton == "recent" and GCT_VoiceMaster then
               local v = GCT_VoiceMaster()
               local nxt = 0
               for _, step in ipairs(kVoiceSteps) do
                  if step > v then
                     nxt = step
                     break
                  end
               end
               GCT_VoiceSetMaster(nxt)
               GCT_Log("battle: all voices " .. nxt .. "% (pause menu)")
            end
            pause_voice_labels(this)
            return
         end
         if stock_accept then
            return stock_accept(this, a, b)
         end
      end
      GCT_Log("battle: voice chat buttons in the pause menu")
   end

   function gct_on_frame()
      -- The host's Quit leaves its pause menu open while it waits for the
      -- players. Close it the game's own way first (the way Resume does), so
      -- the host does not leave the battle with the pause menu still up: its
      -- mouse did not work in the galaxy afterwards.
      if surrender_since and GCT_NetIsHost() and not host_left and not pause_closed then
         pause_closed = true
         if ScriptCB_Unpause then
            local ok = pcall(ScriptCB_Unpause)
            GCT_Log("battle: closed the host's pause menu before leaving" .. (ok and "" or " (failed)"))
         end
         return -- leave on a later frame
      end
      if surrender_since and GCT_NetIsHost() and not host_left
         and (all_out() or now() - surrender_since > 10) then
         host_left = true
         GCT_Log("battle: the players are out; the host leaves")
         stock_quit_to_shell()
      end
      -- The end is seen on every machine (a player's game is not asked to
      -- close the stats, so it does not wait for that).
      if not stats_ticks and battle_over() then
         stats_start()
      end
      if stats_ticks and not left then
         stats_ticks = stats_ticks - 1
         if may_leave() then
            left = true
            local quit = stock_quit_from_stats or stock_quit_to_shell
            stock_quit_from_stats = nil
            leave_stats(quit)
         end
      end
      -- Some missions set the respawn time again after loading.
      if respawn_tries < 3 and now() - started > 5 * respawn_tries then
         set_respawn()
      end
      if mouse_checks < 3 and now() - started > 5 * mouse_checks then
         keep_mouse_prefs()
      end
      -- A line now and then, so a log that stops shows when.
      if now() - (last_note or 0) >= 60 then
         last_note = now()
         GCT_Log("battle: still in, " .. math.floor(now() - started) .. " s")
      end
      keep_side()
      if heroes_on then
         GCT_BattleHeroesOn() -- stays on (no-op once set)
      end
      if begun then
         tend_ai_leaders()
         tend_human_leaders()
         if GCT_NetIsHost() then
            gct_ticket_spawn_cap()
            gct_tend_hovers()
         end
      end
      for team, _ in pairs(no_leader) do
         GCT_BattleBlockHero(team)
      end
      if GCT_NetIsHost() and not begun then
         if everyone_in() and not all_in_at then
            all_in_at = now()
            GCT_Log("battle: everyone has loaded; starting in 5 s")
         end
         if all_in_at and now() - all_in_at >= 5 then
            begun = true
            GCT_BattleHoldPregame(false)
            GCT_BattleEndPregame()
            -- The tickets each side starts with, and the game's ticket
            -- multiplier for these rules (a battle had more than expected).
            if GetReinforcementCount then
               local prefs = ScriptCB_GetNetGameDefaults and ScriptCB_GetNetGameDefaults()
               GCT_Log("battle: tickets: team 1 " .. tostring(GetReinforcementCount(1)) .. ", team 2 " ..
                       tostring(GetReinforcementCount(2)) .. "; conquest multiplier " ..
                       tostring(type(prefs) == "table" and prefs.iCONMult) .. "%")
            end
            if live.mode == "versus" and GCT_BattlePlayerTeamsCheck then
               GCT_BattlePlayerTeamsCheck() -- logs anyone whose side could not be set
            end
            gct_apply_battle_rules()
         elseif not all_in_at and now() - started > kWaitSeconds then
            -- A battle never starts without everyone: it is called off and
            -- the galaxy goes back to the attack.
            begun = true
            GCT_BattleHoldPregame(false)
            GCT_Log("battle: not everyone loaded in " .. kWaitSeconds .. " s; the battle is called off")
            if GCT_NetTraceDump then
               GCT_NetTraceDump() -- whether the players' packets reached this machine
            end
            live.cancelled = true
            GCT_KeepSet("battle_live", live)
            GCT_BattleIgnoreResult(true)
            stock_quit_to_shell()
         end
      end
   end
end
