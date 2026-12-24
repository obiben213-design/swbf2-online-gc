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
local want = GCT_KeepGet("battle_sides")
local kSides = { rep = true, cis = true, imp = true, all = true }
if type(want) ~= "table" or not kSides[want[1]] or not kSides[want[2]] or want[1] == want[2] then
   return
end

local function log(text)
   GCT_Log("mission_early: " .. text)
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
