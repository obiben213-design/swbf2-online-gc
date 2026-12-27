-- mission_early.lua: runs in a battle's Lua environment as its mission script
-- reads its first data file (before the script loads its sides).
--
-- The galaxy setup (Advanced, galaxy.lua) can give the galaxy sides from
-- another era (Republic vs Empire), and a planet can get a map from the other
-- era (a Civil War map in a Clone Wars galaxy). The map's script still loads
-- its own two sides. galaxy.lua keeps the galaxy's two sides as "battle_sides";
-- here, each side the map loads that the galaxy does not have becomes one it
-- does: its side file, its units (by role: rifleman, rocketeer, engineer,
-- sniper, officer, special), its hero and its team name. Its vehicles become
-- the other side's own (the vehicle spawns pick a side's vehicles by its
-- name). Sounds and music stay the map's.
--
-- Nothing changes when the map already loads the galaxy's two sides.

if not GCT_KeepGet then
   return
end

local function log(text)
   GCT_Log("mission_early: " .. text)
end

-- Room for dropped health and ammo packs (Phase 10). Every pack on the
-- ground, from an engineer's dispenser or from a dead soldier, takes a place
-- in one pool the game makes 25 big. With bigger armies the dead soldiers'
-- packs filled it, and an engineer's drop then did nothing (the game makes no
-- pack while the pool is full). The pool is made big enough for the battle's
-- soldiers on every machine; the map's own size stays if it is bigger.
do
   local units = GCT_KeepGet("battle_units_max")
   if type(units) ~= "number" or units < 1 or units > 75 then
      units = 32
   end
   local items = 2 * math.floor(units) + 16
   local stock_pool = SetMemoryPoolSize
   if type(stock_pool) == "function" then
      SetMemoryPoolSize = function(...)
         if arg[1] == "PowerupItem" and type(arg[2]) == "number" and arg[2] < items then
            arg[2] = items
         end
         return stock_pool(unpack(arg))
      end
      stock_pool("PowerupItem", items)
      log("room for " .. items .. " health and ammo packs on the ground")
   end
end

-- Room for more soldiers (Phase 10). The host's rules can put up to 75 units
-- a side in the field (the game's own battles have 32, its XL battles about
-- 75). The map's script sizes the game's memory for its own count, so with
-- more units every machine makes the per-soldier memory big enough before
-- the map loads: the map's own size, or enough for the larger count,
-- whichever is bigger.
do
   local units = GCT_KeepGet("battle_units_max")
   local stock_pool = SetMemoryPoolSize
   if type(units) == "number" and units >= 1 and units <= 75 and type(stock_pool) == "function" then
      local soldiers = 2 * math.floor(units) + 16 -- both sides, and room for players and heroes
      local need = {
         UnitAgent = soldiers, UnitController = soldiers, Navigator = soldiers, PathFollower = soldiers,
         Aimer = soldiers + 40, EnergyBar = soldiers * 4, AmmoCounter = soldiers * 4, Weapon = soldiers * 4,
      }
      local scale = units / 32
      if units > 32 then -- the map's own memory is enough for 32 a side
         SetMemoryPoolSize = function(...)
            local name, size = arg[1], arg[2]
            if type(name) == "string" and need[name] and type(size) == "number" then
               arg[2] = math.max(size, need[name], math.floor(size * scale + 0.5))
            end
            return stock_pool(unpack(arg))
         end
         for name, n in pairs(need) do
            stock_pool(name, n)
         end
      end
      -- The game makes every soldier a battle can have while the map loads,
      -- from each side's unit count at that moment (the map's own, set by
      -- its script); raising the count later (10.0.7 did it as the battle
      -- started) cannot add soldiers that were never made. So each army's
      -- count is raised here, as the script sets it; the host's rules then
      -- set each side's exact count when the battle starts (mission.lua).
      local stock_count = SetUnitCount
      if type(stock_count) == "function" then
         SetUnitCount = function(...)
            local team, n = arg[1], arg[2]
            if (team == 1 or team == 2) and type(n) == "number" and n < units then
               gct_map_unit_counts = gct_map_unit_counts or {}
               gct_map_unit_counts[team] = n -- the map's own, for a side the rules leave alone (mission.lua)
               log("team " .. team .. ": the map has " .. n .. " units; made " .. math.floor(units))
               arg[2] = math.floor(units)
            end
            return stock_count(unpack(arg))
         end
      end
      -- Each soldier class also has a most-at-once count from the map
      -- (AddUnitClass: riflemen up to 25, snipers up to 4 ...), and the game
      -- spawns no AI soldier once every class is full; one less per class
      -- while a player is on the side. Those add up to about 40 on most
      -- maps, so 10.0.8 still stopped there (Phase 10). Each class's limits
      -- are kept as the script sets them and, once the map has loaded,
      -- raised by the same share as its army, with the rest given to its
      -- biggest class, so the classes can always hold the whole army.
      local stock_class = AddUnitClass
      local classes = { [1] = {}, [2] = {} }
      if type(stock_class) == "function" then
         AddUnitClass = function(...)
            local team, name, lo, hi = arg[1], arg[2], arg[3], arg[4]
            if classes[team] and type(name) == "string" then
               local list = classes[team]
               local found
               for _, c in ipairs(list) do
                  if c.name == name then
                     found = c
                  end
               end
               if not found then
                  found = { name = name }
                  table.insert(list, found)
               end
               found.lo = type(lo) == "number" and lo or 0
               found.hi = type(hi) == "number" and hi or nil
            end
            return stock_class(unpack(arg))
         end
      end
      local stock_post = ScriptPostLoad
      if type(stock_post) == "function" and type(stock_class) == "function" then
         ScriptPostLoad = function(...)
            for team = 1, 2 do
               local list = classes[team]
               local map_count = type(gct_map_unit_counts) == "table" and gct_map_unit_counts[team]
               if map_count and map_count > 0 and table.getn(list) > 0 then
                  local share = units / map_count
                  local room, biggest = 0, nil
                  for _, c in ipairs(list) do
                     if c.hi and c.hi < 1000 then
                        c.new = math.max(c.hi, math.ceil(c.hi * share))
                        room = room + c.new - 1 -- one kept back while a player is on the side
                        if not biggest or c.new > biggest.new then
                           biggest = c
                        end
                     elseif not c.hi then
                        room = room + units -- no limit on this class
                     end
                  end
                  if biggest and room < units + 2 then
                     biggest.new = biggest.new + (units + 2 - room)
                  end
                  -- A Galactic Conquest battle starts with only the basic
                  -- trooper (the others are bought on the galaxy), so the
                  -- trooper class alone can hold the whole army; one more
                  -- for the one held back while a player is on the side.
                  local trooper
                  for _, c in ipairs(list) do
                     if not trooper and c.new and (string.find(c.name, "rifleman", 1, true) or string.find(c.name, "soldier", 1, true)) then
                        trooper = c
                     end
                  end
                  trooper = trooper or (list[1] and list[1].new and list[1])
                  if trooper and trooper.new < units + 1 then
                     trooper.new = math.floor(units) + 1
                  end
                  local total = 0
                  for _, c in ipairs(list) do
                     if c.new then
                        stock_class(team, c.name, c.lo, c.new)
                        total = total + c.new
                     end
                  end
                  log("team " .. team .. ": soldier class limits raised to " .. total .. " in all for " ..
                      math.floor(units) .. " units")
               end
            end
            return stock_post(unpack(arg))
         end
      end
      log("room for " .. math.floor(units) .. " units a side (" .. soldiers .. " soldiers)")
   end
end

local want = GCT_KeepGet("battle_sides")
local kSides = { rep = true, cis = true, imp = true, all = true }
if type(want) ~= "table" or not kSides[want[1]] or not kSides[want[2]] or want[1] == want[2] then
   return
end

-- Each side's stock classes (the galaxy's unit cards buy these by role).
local kClasses = {
   rep = { soldier = "rep_inf_ep3_rifleman", assault = "rep_inf_ep3_rocketeer", engineer = "rep_inf_ep3_engineer",
           sniper = "rep_inf_ep3_sniper", officer = "rep_inf_ep3_officer", special = "rep_inf_ep3_jettrooper",
           hero = "rep_hero_macewindu",
           vehicles = { "rep_hover_fightertank", "rep_hover_barcspeeder", "rep_walk_atte" } },
   cis = { soldier = "cis_inf_rifleman", assault = "cis_inf_rocketeer", engineer = "cis_inf_engineer",
           sniper = "cis_inf_sniper", officer = "cis_inf_officer", special = "cis_inf_droideka",
           hero = "cis_hero_grievous",
           vehicles = { "cis_hover_aat", "cis_tread_snailtank", "cis_hover_stap" } },
   imp = { soldier = "imp_inf_rifleman", assault = "imp_inf_rocketeer", engineer = "imp_inf_engineer",
           sniper = "imp_inf_sniper", officer = "imp_inf_officer", special = "imp_inf_dark_trooper",
           hero = "imp_hero_darthvader",
           vehicles = { "imp_hover_fightertank", "imp_hover_speederbike", "imp_walk_atst" } },
   all = { soldier = "all_inf_rifleman", assault = "all_inf_rocketeer", engineer = "all_inf_engineer",
           sniper = "all_inf_sniper", officer = "all_inf_officer", special = "all_inf_wookiee",
           hero = "all_hero_luke_jedi",
           vehicles = { "all_hover_combatspeeder" } },
}
local kKind = { rep = "light", all = "light", cis = "dark", imp = "dark" }
local kEra = { rep = "cw", cis = "cw", all = "gcw", imp = "gcw" }

local wanted = { [want[1]] = true, [want[2]] = true }
local swap = {} -- a side the map loads -> the side it becomes (itself when wanted)
local loaded = {} -- the factions this battle ended up loading (after the swap)
local others = {} -- side files the swap does not know (a map's own sides, or locals)

-- Which side a side the map loads becomes. A wanted side stays. Another
-- takes a wanted side not yet taken, not from its own era (its era partner
-- may load next and keep that side), the same kind (light or dark) first.
local function decide(code)
   if swap[code] ~= nil or not kSides[code] then
      return swap[code]
   end
   if wanted[code] then
      swap[code] = code
      return code
   end
   local used = {}
   for _, v in pairs(swap) do
      used[v] = true
   end
   local pick
   for _, pass in ipairs({ 1, 2, 3 }) do
      for f, _ in pairs(wanted) do
         if not pick and not used[f] and
            (pass == 3 or (kEra[f] ~= kEra[code] and (pass == 2 or kKind[f] == kKind[code]))) then
            pick = f
         end
      end
   end
   swap[code] = pick or code
   if pick then
      log("the map's " .. code .. " side plays as " .. pick)
   end
   return swap[code]
end

local function role_of(class)
   local c = string.lower(class)
   if string.find(c, "_hero_") then return "hero" end
   if string.find(c, "_hover_") or string.find(c, "_walk_") or string.find(c, "_tread_") or
      string.find(c, "_fly_") then
      return "vehicle"
   end
   if not string.find(c, "_inf_") then return nil end
   if string.find(c, "sniper") or string.find(c, "marks") or string.find(c, "scout") then return "sniper" end
   if string.find(c, "rocket") or string.find(c, "heavy") or string.find(c, "vanguard") or
      string.find(c, "shock") then
      return "assault"
   end
   if string.find(c, "engineer") or string.find(c, "pilot") then return "engineer" end
   if string.find(c, "officer") or string.find(c, "commander") then return "officer" end
   if string.find(c, "droideka") or string.find(c, "jet") or string.find(c, "dark") or string.find(c, "wook") or
      string.find(c, "magna") or string.find(c, "bothan") then
      return "special"
   end
   return "soldier"
end

-- The class a swapped side uses instead (nil: none; a vehicle is replaced by
-- the new side's vehicles when its side file loads). Any other class stays.
local function map_class(class)
   if type(class) ~= "string" then
      return class
   end
   local code = string.lower(string.sub(class, 1, 3))
   local to = kSides[code] and string.sub(class, 4, 4) == "_" and swap[code]
   if not to or to == code then
      return class
   end
   local role = role_of(class)
   if role == "vehicle" or role == nil then
      return nil
   end
   return kClasses[to][role]
end

-- ReadDataFile("SIDE\\cis.lvl", classes...): the new side's file and classes.
local stock_read = ReadDataFile
if type(stock_read) == "function" then
   ReadDataFile = function(path, ...)
      local lower = type(path) == "string" and string.lower(path) or ""
      local _, _, code = string.find(lower, "side\\(%w+)%.lvl$")
      local to = code and decide(code)
      if code and not kSides[code] then
         others[code] = true
      end
      if to then
         loaded[to] = true
      end
      if not to or to == code then
         return stock_read(path, unpack(arg))
      end
      local list, seen, vehicles = {}, {}, false
      for i = 1, arg.n or table.getn(arg) do
         local c = arg[i]
         if type(c) == "string" and role_of(c) == "vehicle" then
            vehicles = true
         else
            c = map_class(c)
            if c and not seen[c] then
               seen[c] = true
               table.insert(list, c)
            end
         end
      end
      if vehicles then
         for _, v in ipairs(kClasses[to].vehicles) do
            if not seen[v] then
               seen[v] = true
               table.insert(list, v)
            end
         end
      end
      log("loads SIDE\\" .. to .. ".lvl instead of " .. path .. " (" .. table.getn(list) .. " classes)")
      return stock_read("SIDE\\" .. to .. ".lvl", unpack(list))
   end
end

local function wrap_global(name, make)
   local f = _G and _G[name] or nil
   if f == nil then
      f = getglobal and getglobal(name)
   end
   if type(f) == "function" then
      local new = make(f)
      if setglobal then
         setglobal(name, new)
      else
         _G[name] = new
      end
   end
end

-- The game's functions get exactly the arguments the script gave (a C
-- function can read how many it got), with only the class or name changed.
wrap_global("AddUnitClass", function(stock)
   return function(...)
      local c = map_class(arg[2])
      if c then
         arg[2] = c
         return stock(unpack(arg))
      end
   end
end)

wrap_global("SetHeroClass", function(stock)
   return function(...)
      local c = map_class(arg[2])
      if c then
         arg[2] = c
         return stock(unpack(arg))
      end
   end
end)

wrap_global("SetTeamName", function(stock)
   return function(...)
      local name = arg[2]
      local code = type(name) == "string" and string.lower(name)
      local to = code and swap[code]
      if to and to ~= code then
         arg[2] = to
      end
      return stock(unpack(arg))
   end
end)

wrap_global("SetTeamIcon", function(stock)
   return function(...)
      local icon = arg[2]
      if type(icon) == "string" then
         local code = string.lower(string.sub(icon, 1, 3))
         local to = swap[code]
         if to and to ~= code then
            arg[2] = to .. string.sub(icon, 4)
         end
      end
      return stock(unpack(arg))
   end
end)

-- SetupTeams{ cis = { team = CIS, soldier = { "cis_inf_rifleman", 9, 25 }, ... } }
wrap_global("SetupTeams", function(stock)
   return function(teams)
      if type(teams) == "table" then
         local out = {}
         for key, data in pairs(teams) do
            local code = type(key) == "string" and string.lower(key)
            local to = code and swap[code]
            if to and to ~= code and type(data) == "table" then
               for role, entry in pairs(data) do
                  if kClasses[to][role] and type(entry) == "table" and type(entry[1]) == "string" then
                     entry[1] = kClasses[to][role]
                  end
               end
               out[to] = data
            else
               out[key] = data
            end
         end
         teams = out
      end
      return stock(teams)
   end
end)

-- Once the map has loaded (Phase 10): if either galaxy side is missing, the
-- map uses its own sides (not the stock Republic, CIS, Empire or Rebels),
-- which the swap cannot change. The galaxy is told (galaxy.lua), so the host
-- hears it and the map is marked in the list.
wrap_global("ScriptPostLoad", function(stock)
   return function(...)
      if not (loaded[want[1]] and loaded[want[2]]) then
         local list = {}
         for c, _ in pairs(others) do
            table.insert(list, c)
         end
         table.sort(list)
         log("this map uses its own sides (" .. (table.getn(list) > 0 and table.concat(list, ", ") or "none known") ..
             "); the galaxy's " .. want[1] .. " and " .. want[2] .. " could not both be swapped in")
         if GCT_KeepSet then
            GCT_KeepSet("battle_own_sides", { sides = list })
         end
      end
      return stock(unpack(arg))
   end
end)

log("ready (galaxy sides " .. want[1] .. " and " .. want[2] .. ")")
