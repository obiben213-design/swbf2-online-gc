-- galaxy.lua: the galaxy setup for online Galactic Conquest (the waiting
-- room's Advanced button, host only).
--
-- Runs in the shell Lua environment after chat.lua (online.lua hands over
-- its screen helpers in gct_ui).
--
-- The host can set:
--  * Side 1 and Side 2: the galaxy's two factions (Republic, CIS, Empire,
--    Rebels), two different ones. The galaxy's first faction (Republic or
--    Rebels) is Side 1. Each side keeps its own units, bonuses, fleets and
--    heroes.
--  * Each planet's battle map: any installed map with Conquest, stock or
--    custom, picked from a scrolling list like Instant Action's. The planet
--    then shows the map's name (a stock planet's map: that planet's name).
--    Planet looks, positions, income and bonuses stay the planet's own.
--    Space battles stay the stock ones.
--  * A download link for each custom map, for players who do not have it.
-- A setup can be saved to gct\galaxies\<name>.txt and loaded again, or copied
-- as a short text code (and pasted) to share it.
--
-- The setup goes to every player (when they join, and when it changes). A
-- player missing a map is told which (with the host's links, to copy), and
-- the host is told who is missing what: when it happens, when the host
-- presses Start, and before a battle on a map someone does not have. Nothing
-- can change once the game has started (the galaxy has opened online).
--
-- Battles: the galaxy's two sides are kept as "battle_sides";
-- mission_early.lua swaps a side the map loads that the galaxy does not have.
--
-- Everything from a peer is checked: map IDs (letters and digits, up to 8),
-- names (printable, up to 24), links (http or https, up to 120, shown as text
-- with a Copy button, never opened). Nothing from a peer is ever run.

local ui = gct_ui
if type(ui) ~= "table" then
   GCT_Log("galaxy: online.lua did not load; no galaxy setup")
   return
end
local U = ui.U

local function log(text)
   GCT_Log("galaxy: " .. text)
end

local function notice(text, after)
   if ui.notice then
      ui.notice(text, after)
   else
      log("notice: " .. text)
   end
end

-- ---- What there is -----------------------------------------------------------

local kPlanets = { "cor", "dag", "end", "fel", "geo", "hot", "kam", "kas", "mus", "myg", "nab", "pol", "tat",
                   "uta", "yav" }
local kPlanetSet = {}
for _, p in ipairs(kPlanets) do
   kPlanetSet[p] = true
end
-- Each planet's stock map (both galaxies use the same one).
local kOriginal = { cor = "cor1", dag = "dag1", ["end"] = "end1", fel = "fel1", geo = "geo1", hot = "hot1",
                    kam = "kam1", kas = "kas2", mus = "mus1", myg = "myg1", nab = "nab2", pol = "pol1",
                    tat = "tat2", uta = "uta1", yav = "yav1" }
local kOnly = { geo = "Clone Wars", kam = "Clone Wars", ["end"] = "Civil War", hot = "Civil War" }
local kStockMaps = { cor1 = 1, dag1 = 1, dea1 = 1, end1 = 1, fel1 = 1, geo1 = 1, hot1 = 1, kam1 = 1, kas1 = 1,
                     kas2 = 1, mus1 = 1, myg1 = 1, nab1 = 1, nab2 = 1, pol1 = 1, tan1 = 1, tat1 = 1, tat2 = 1,
                     tat3 = 1, uta1 = 1, yav1 = 1, yav2 = 1 }
local kSides = { "rep", "cis", "imp", "all" }
local kSideNames = { rep = "Republic", cis = "CIS", imp = "Empire", all = "Rebels" }
-- The galaxy's look for each faction (from the stock galaxy setups).
local kFaction = {
   rep = { name = "common.sides.rep.name", base = "ifs.freeform.base.rep", fleet = "ifs.freeform.fleet.rep",
           class = "gal_prp_assaultship", icon = "rep_fleet_normal_icon", stroke = "rep_fleet_normal_stroke",
           exp = "gal_sfx_assaultship_exp" },
   cis = { name = "common.sides.cis.name", base = "ifs.freeform.base.cis", fleet = "ifs.freeform.fleet.cis",
           class = "gal_prp_fedcruiser", icon = "cis_fleet_normal_icon", stroke = "cis_fleet_normal_stroke",
           exp = "gal_sfx_fedcruiser_exp" },
   all = { name = "common.sides.all.name", base = "ifs.freeform.base.all", fleet = "ifs.freeform.fleet.all",
           class = "gal_prp_moncalamaricruiser", icon = "all_fleet_normal_icon", stroke = "all_fleet_normal_stroke",
           exp = "gal_sfx_moncalamaricruiser_exp" },
   imp = { name = "common.sides.imp.name", base = "ifs.freeform.base.imp", fleet = "ifs.freeform.fleet.imp",
           class = "gal_prp_stardestroyer", icon = "imp_fleet_normal_icon", stroke = "imp_fleet_normal_stroke",
           exp = "gal_sfx_stardestroyer_exp" },
}

-- Printable ASCII without the code's separators, spaces squeezed, at most n.
local function clean(s, n)
   if type(s) ~= "string" then
      return nil
   end
   s = string.gsub(s, "[^\32-\126]", "")
   s = string.gsub(s, "[|,=]", "")
   s = string.gsub(s, "%s+", " ")
   s = string.gsub(s, "^ ", "")
   s = string.gsub(s, " $", "")
   if string.len(s) > n then
      s = string.sub(s, 1, n)
   end
   return s ~= "" and s or nil
end

local function map_id(s)
   if type(s) ~= "string" then
      return nil
   end
   s = string.lower(s)
   if string.len(s) < 1 or string.len(s) > 8 or not string.find(s, "^%w+$") then
      return nil
   end
   return s
end

local function clean_link(s)
   if type(s) ~= "string" then
      return nil
   end
   s = string.gsub(s, "[^\33-\126]", "")
   s = string.gsub(s, "|", "")
   if string.len(s) > 120 or not (string.find(s, "^https?://[%w]")) then
      return nil
   end
   return s
end

local stock_loc = ScriptCB_getlocalizestr

local function ascii(u)
   if u == nil then
      return nil
   end
   if type(u) == "string" and ScriptCB_ununicode then
      local ok, s = pcall(ScriptCB_ununicode, u)
      if ok and type(s) == "string" then
         return s
      end
   end
   return nil
end

local function planet_name(p)
   local ok, u = pcall(stock_loc, "planetname." .. p)
   local s = ok and ascii(u)
   if not s or s == "" or string.find(s, "^%[") then
      return string.upper(string.sub(p, 1, 1)) .. string.sub(p, 2)
   end
   return s
end

-- Installed maps with Conquest, from the game's Instant Action lists (custom
-- maps add themselves there): id -> { lua = "kas2%s_%s", c = true, g = true }.
local catalog, catalog_list
local names = {}

local function map_name(id)
   if names[id] then
      return names[id]
   end
   local s
   if missionlist_GetLocalizedMapName then
      local ok, u = pcall(missionlist_GetLocalizedMapName, id)
      s = ok and ascii(u)
   end
   s = clean(s, 32) or string.upper(id)
   names[id] = s
   return s
end

local function build_catalog()
   catalog, catalog_list = {}, {}
   for _, src in ipairs({ sp_missionselect_listbox_contents or {}, mp_missionselect_listbox_contents or {} }) do
      if type(src) == "table" then
         for _, e in ipairs(src) do
            if type(e) == "table" and type(e.mapluafile) == "string" then
               local _, n = string.gsub(e.mapluafile, "%%s", "")
               local id = map_id(string.gsub(e.mapluafile, "%%s.*$", ""))
               if n == 2 and id and (e.mode_con_c or e.mode_con_g) and not catalog[id] then
                  catalog[id] = { lua = e.mapluafile, c = e.mode_con_c and true or nil,
                                  g = e.mode_con_g and true or nil }
                  table.insert(catalog_list, id)
               end
            end
         end
      end
   end
   table.sort(catalog_list, function(a, b)
      return string.lower(map_name(a)) < string.lower(map_name(b))
   end)
   log(table.getn(catalog_list) .. " maps with Conquest installed")
   for _, id in ipairs(catalog_list) do
      if not kStockMaps[id] then
         local e = catalog[id]
         log("  custom map " .. id .. ": " .. map_name(id) .. " (" .. e.lua .. ", Conquest in " ..
             ((e.c and e.g) and "CW and GCW" or (e.c and "CW" or "GCW")) .. ")")
      end
   end
end

-- Maps seen loading their own sides (mission_early.lua), kept in
-- gct\galaxies\_ownsides.txt so they stay marked in the list (Phase 10).
local own_sides
local function load_own_sides()
   if own_sides then
      return own_sides
   end
   own_sides = {}
   local text = GCT_GalaxyLoad and GCT_GalaxyLoad("_ownsides")
   if type(text) == "string" then
      for id in string.gfind(text, "[^,]+") do
         local m = map_id(id)
         if m then
            own_sides[m] = true
         end
      end
   end
   return own_sides
end

local function mark_own_sides(id)
   local list = load_own_sides()
   if list[id] then
      return
   end
   list[id] = true
   local ids = {}
   for m, _ in pairs(list) do
      table.insert(ids, m)
   end
   table.sort(ids)
   if GCT_GalaxySave then
      GCT_GalaxySave("_ownsides", table.concat(ids, ","))
   end
end

local function have_map(id)
   if not catalog then
      build_catalog()
   end
   return catalog[id] ~= nil
end

local function eras_of(id)
   local e = catalog and catalog[id]
   if not e then
      return "?"
   end
   return (e.c and e.g) and "CW+GCW" or (e.c and "CW" or "GCW")
end

-- The Conquest mission for a map in a galaxy of this era ("c" or "g"): the
-- galaxy's era if the map has it, else the other (mission_early.lua swaps the
-- sides the map loads).
local function mission_for(id, era)
   if not have_map(id) then
      return nil
   end
   local e = catalog[id]
   local use = (e[era] and era) or (e.c and "c") or (e.g and "g")
   local ok, m = pcall(string.format, e.lua, use, "con")
   return ok and m or nil
end

-- ---- The setup -----------------------------------------------------------------
-- { side1 = "rep"|nil, side2 = "imp"|nil, planets = { kas = { map = "myg2", name = "..." } },
--   links = { myg2 = "https://..." }, titles = { myg2 = "Mygeeto Night" } }

local function clean_setup(s)
   if type(s) ~= "table" then
      return nil
   end
   local out = { planets = {}, links = {}, titles = {} }
   if kSideNames[s.side1] then
      out.side1 = s.side1
   end
   if kSideNames[s.side2] then
      out.side2 = s.side2
   end
   local count = 0
   if type(s.planets) == "table" then
      for _, p in ipairs(kPlanets) do
         local v = s.planets[p]
         if type(v) == "table" and count < 15 then
            local m = map_id(v.map)
            if m then
               out.planets[p] = { map = m }
               count = count + 1
            end
         end
      end
   end
   for _, key in ipairs({ "links", "titles" }) do
      if type(s[key]) == "table" then
         local k = 0
         for id, v in pairs(s[key]) do
            local m = map_id(id)
            local c
            if key == "links" then
               c = clean_link(v)
            else
               c = clean(v, 32)
            end
            if m and c and k < 20 then
               out[key][m] = c
               k = k + 1
            end
         end
      end
   end
   return out
end

local function empty_setup(s)
   if not s or s.side1 or s.side2 then
      return false
   end
   for _ in pairs(s.planets) do
      return false
   end
   return true
end

-- The text code: GCT1|s1=rep|s2=imp|kas=myg2,Name|L.myg2=https://...|T.myg2=Title
local function to_code(s)
   local parts = { "GCT1" }
   if s.side1 then
      table.insert(parts, "s1=" .. s.side1)
   end
   if s.side2 then
      table.insert(parts, "s2=" .. s.side2)
   end
   for _, p in ipairs(kPlanets) do
      local v = s.planets[p]
      if v then
         table.insert(parts, p .. "=" .. (v.map or ""))
      end
   end
   for id, l in pairs(s.links) do
      table.insert(parts, "L." .. id .. "=" .. l)
   end
   for id, t in pairs(s.titles) do
      table.insert(parts, "T." .. id .. "=" .. t)
   end
   return table.concat(parts, "|")
end

local function from_code(code)
   if type(code) ~= "string" or string.sub(code, 1, 5) ~= "GCT1|" or string.len(code) > 4000 then
      return nil
   end
   local s = { planets = {}, links = {}, titles = {} }
   for part in string.gfind(code .. "|", "([^|]*)|") do
      local _, _, k, v = string.find(part, "^([^=]+)=(.*)$")
      if k == "s1" then
         s.side1 = v
      elseif k == "s2" then
         s.side2 = v
      elseif k and kPlanetSet[k] then
         local _, _, m = string.find(v, "^([^,]*)")
         s.planets[k] = { map = m ~= "" and m or nil }
      elseif k and string.sub(k, 1, 2) == "L." then
         s.links[string.sub(k, 3)] = v
      elseif k and string.sub(k, 1, 2) == "T." then
         s.titles[string.sub(k, 3)] = v
      end
   end
   return clean_setup(s)
end

local cached -- the setup in use on this machine (refreshed each frame)

local function refresh_cache()
   local s = GCT_NetActive and GCT_NetActive() and GCT_KeepGet("galaxy_setup")
   cached = type(s) == "table" and s or nil
end

local function draft()
   local s = clean_setup(GCT_KeepGet("galaxy_setup")) or clean_setup({})
   return s
end

local function locked()
   return GCT_KeepGet("turn") ~= nil
end

-- The host's setup changed: kept, and sent to everyone.
local function store(s)
   s = clean_setup(s)
   for id, _ in pairs(s.titles) do
      s.titles[id] = nil
   end
   for _, v in pairs(s.planets) do
      if v.map and not kStockMaps[v.map] then
         s.titles[v.map] = clean(map_name(v.map), 32) -- so players without the map see its name
      end
   end
   if empty_setup(s) and next(s.links) == nil then
      s = nil
   end
   GCT_KeepSet("galaxy_setup", s)
   refresh_cache()
   if GCT_NetIsHost() and GCT_GcSend then
      GCT_GcSend("all", s and { kind = "galaxy_setup", setup = s } or { kind = "galaxy_setup", none = true })
   end
end

-- ---- Applying it in the galaxy -------------------------------------------------

-- Planets with a map set get its mission.
local function apply_maps(main, s, era)
   if type(main.planetMission) ~= "table" then
      return
   end
   for _, p in ipairs(kPlanets) do
      local v = s and s.planets[p]
      local modes = main.planetMission[p]
      local id = v and v.map
      if type(modes) == "table" and id then
         local mission = mission_for(id, era)
         if mission then
            main.planetMission[p] = { con = mission }
         end
      end
   end
end

local function wrap_init(name, era)
   local stock = _G and _G[name] or nil
   if type(stock) ~= "function" then
      log(name .. " is not in this game")
      return
   end
   _G[name] = function(this, t1, t2, a, b)
      stock(this, t1, t2, a, b)
      refresh_cache()
      local s = cached
      if not s or type(this) ~= "table" or type(this.teamCode) ~= "table" then
         if not s then
            GCT_KeepSet("battle_sides", nil)
         end
         return
      end
      local new1 = s.side1 or this.teamCode[t1]
      local new2 = s.side2 or this.teamCode[t2]
      local swap = (s.side1 or s.side2) and new1 ~= new2
      if (s.side1 or s.side2) and not swap then
         log("sides not changed: both would be " .. tostring(new1))
         if GCT_NetIsHost() then
            notice("Side 1 and Side 2 would both be " .. (kSideNames[new1] or tostring(new1)) ..
                   ", so this galaxy keeps its own sides.")
         end
      end
      if swap then
         this.teamCode[t1], this.teamCode[t2] = new1, new2
         log("galaxy sides: " .. new1 .. " and " .. new2)
      end
      local stock_setup = this.Setup
      this.Setup = function(main)
         if stock_setup then
            stock_setup(main)
         end
         if swap then
            for _, team in ipairs({ t1, t2 }) do
               local f = kFaction[main.teamCode[team]]
               if f then
                  if main.teamName then main.teamName[team] = f.name end
                  if main.baseName then main.baseName[team] = f.base end
                  if main.fleetName then main.fleetName[team] = f.fleet end
                  if main.fleetClass then main.fleetClass[team] = f.class end
                  if main.fleetIcon then main.fleetIcon[team] = f.icon end
                  if main.fleetStroke then main.fleetStroke[team] = f.stroke end
                  if main.fleetExplosion then main.fleetExplosion[team] = f.exp end
               end
            end
         end
         apply_maps(main, cached, era)
      end
      GCT_KeepSet("battle_sides", { this.teamCode[t1], this.teamCode[t2] })
   end
end

wrap_init("ifs_freeform_init_cw", "c")
wrap_init("ifs_freeform_init_gcw", "g")

-- A planet with another map takes that map's name on every screen (Phase
-- 10): a stock planet's map gives that planet's name (Endor's map on
-- Kashyyyk shows "Endor"); any other map, its own name up to the colon
-- ("Death Star", or a custom map's name). The game's own text lookup is used
-- by every menu: it gets exactly the arguments it was given and returns
-- everything it returns, and it only steps in for a planet name.
local function auto_name(s, p)
   local v = s and s.planets and s.planets[p]
   local id = v and v.map
   if not id then
      return nil
   end
   local code = string.sub(id, 1, 3)
   if kPlanetSet[code] then
      return code ~= p and planet_name(code) or nil
   end
   local t = (s.titles and s.titles[id]) or (catalog and catalog[id] and map_name(id)) or string.upper(id)
   local _, _, head = string.find(t, "^([^:]+):")
   return clean(head or t, 24)
end

-- The galaxy screen's planet panel sets its caption and description from
-- the text key itself (IFText_fnSetString(caption, "planetname.kas")), not
-- through the lookup above: a changed planet gets its name there too, and a
-- stock planet's map that planet's description. Every other call is passed
-- on exactly as it was made.
local stock_set_string = IFText_fnSetString
if type(stock_set_string) == "function" then
   IFText_fnSetString = function(...)
      local key = arg[2]
      if cached and type(key) == "string" then
         if string.sub(key, 1, 11) == "planetname." then
            local n = auto_name(cached, string.sub(key, 12))
            if n and IFText_fnSetUString and ScriptCB_tounicode then
               return IFText_fnSetUString(arg[1], ScriptCB_tounicode(n))
            end
         elseif string.sub(key, 1, 24) == "ifs.freeform.planetdesc." then
            local p = string.sub(key, 25)
            local v = cached.planets and cached.planets[p]
            local code = v and v.map and string.sub(v.map, 1, 3)
            if code and code ~= p and kPlanetSet[code] then
               arg[2] = "ifs.freeform.planetdesc." .. code
            end
         end
      end
      return stock_set_string(unpack(arg))
   end
end

if type(stock_loc) == "function" then
   ScriptCB_getlocalizestr = function(...)
      local key = arg[1]
      if cached and type(key) == "string" and string.sub(key, 1, 11) == "planetname." then
         local n = auto_name(cached, string.sub(key, 12))
         if n and ScriptCB_tounicode then
            return ScriptCB_tounicode(n)
         end
      end
      return stock_loc(unpack(arg))
   end
end

-- ---- Missing maps ---------------------------------------------------------------

local missing = {}      -- host: peer -> { map ids }
local reported = nil    -- player: what this machine last told the host

local function missing_here(s)
   local list = {}
   if not s then
      return list
   end
   if not catalog then
      build_catalog()
   end
   if table.getn(catalog_list) == 0 then
      return list -- the map list could not be read here: no false alarms
   end
   local seen = {}
   for _, p in ipairs(kPlanets) do
      local v = s.planets[p]
      if v and v.map and not seen[v.map] and not catalog[v.map] then
         seen[v.map] = true
         table.insert(list, v.map)
      end
   end
   table.sort(list)
   return list
end

local function title_of(s, id)
   return (s and s.titles[id]) or (have_map(id) and map_name(id)) or string.upper(id)
end

local function folder_of(id)
   return string.upper(string.sub(id, 1, 3))
end

local missing_view = {} -- player: { id, title, link } for the screen

local function show_missing(s, list)
   local lines = {}
   missing_view = {}
   local links = false
   for i, id in ipairs(list) do
      local link = s.links[id]
      links = links or link ~= nil
      table.insert(missing_view, { id = id, title = title_of(s, id), link = link })
      if i <= 5 then
         table.insert(lines, title_of(s, id) .. " (" .. string.upper(id) .. ", addon folder " .. folder_of(id) .. ")")
      end
   end
   if table.getn(list) > 5 then
      table.insert(lines, "and " .. (table.getn(list) - 5) .. " more")
   end
   notice("This game uses maps you don't have:\n" .. table.concat(lines, "\n") ..
          (links and "\nThe host's download links are next." or "\nAsk the host where to get them."),
          links and function()
             if gct_mp_missing then
                ui.push(gct_mp_missing)
             end
          end or nil)
end

local function names_missing(id)
   local seats = GCT_KeepGet("seats") or {}
   local who = {}
   for _, peer in ipairs(seats) do
      for _, m in ipairs(missing[peer] or {}) do
         if m == id then
            table.insert(who, ui.safe_text(GCT_NetName(peer), 16))
         end
      end
   end
   return who
end

-- The host pressed Start: who is missing which maps.
function gct_galaxy_start_check()
   local seats = GCT_KeepGet("seats") or {}
   local lines = {}
   for _, peer in ipairs(seats) do
      local list = missing[peer]
      if peer ~= GCT_NetSelf() and list and table.getn(list) > 0 then
         local titles = {}
         for _, id in ipairs(list) do
            table.insert(titles, title_of(cached, id))
         end
         table.insert(lines, ui.safe_text(GCT_NetName(peer), 16) .. ": " .. table.concat(titles, ", "))
      end
   end
   if table.getn(lines) > 0 then
      notice("Players missing this setup's maps:\n" .. table.concat(lines, "\n", 1, math.min(6, table.getn(lines))) ..
             "\nUse Back to the waiting room to sort it out, or carry on.")
   end
end

-- Before a battle: the host hears who does not have its map.
if ifs_freeform_main and type(ifs_freeform_main.SetLaunchMission) == "function" then
   local stock_launch = ifs_freeform_main.SetLaunchMission
   ifs_freeform_main.SetLaunchMission = function(this, mission)
      stock_launch(this, mission)
      if not GCT_NetIsHost() or not cached or type(this.launchMission) ~= "string" then
         return
      end
      log("battle on " .. tostring(this.planetSelected) .. ": " .. this.launchMission)
      local _, _, id = string.find(string.lower(this.launchMission), "^(%w-)[cg]_con$")
      GCT_KeepSet("galaxy_battle_map", id)
      local who = id and names_missing(id) or {}
      if table.getn(who) > 0 then
         notice(table.concat(who, ", ") .. " do not have " .. title_of(cached, id) ..
                ". They cannot load this battle.")
      end
   end
end

-- ---- Messages ---------------------------------------------------------------------

local prev_net = gct_on_net_event
function gct_on_net_event(kind, peer, a, b)
   if kind == "joined" and GCT_NetIsHost() and type(peer) == "string" then
      local s = GCT_KeepGet("galaxy_setup")
      if type(s) == "table" then
         GCT_GcSend(peer, { kind = "galaxy_setup", setup = s }) -- before the galaxy itself
      end
   elseif kind == "left" and GCT_NetIsHost() and type(peer) == "string" then
      missing[peer] = nil
   end
   if prev_net then
      return prev_net(kind, peer, a, b)
   end
end

local prev_msg = gct_on_gc_message
function gct_on_gc_message(from, m)
   if type(m) == "table" and m.kind == "galaxy_setup" and not GCT_NetIsHost() then
      local s = (not m.none) and clean_setup(m.setup) or nil
      GCT_KeepSet("galaxy_setup", s)
      refresh_cache()
      local list = missing_here(s)
      local key = table.concat(list, ",")
      if key ~= (reported or "") then
         reported = key
         GCT_GcSend(from, { kind = "galaxy_missing", maps = list })
         if table.getn(list) > 0 then
            log("missing maps: " .. key)
            show_missing(s, list)
         end
      end
      return
   elseif type(m) == "table" and m.kind == "galaxy_missing" and GCT_NetIsHost() then
      local s = GCT_KeepGet("galaxy_setup")
      local list, known = {}, {}
      if type(s) == "table" and type(s.planets) == "table" then
         for _, v in pairs(s.planets) do
            if type(v) == "table" and v.map then
               known[v.map] = true
            end
         end
      end
      if type(m.maps) == "table" then
         for i = 1, math.min(20, table.getn(m.maps)) do
            local id = map_id(m.maps[i])
            if id and known[id] then
               table.insert(list, id)
            end
         end
      end
      local before = table.concat(missing[from] or {}, ",")
      missing[from] = table.getn(list) > 0 and list or nil
      if table.getn(list) > 0 and table.concat(list, ",") ~= before then
         local titles = {}
         for _, id in ipairs(list) do
            table.insert(titles, title_of(s, id))
         end
         notice(ui.safe_text(GCT_NetName(from), 16) .. " does not have: " .. table.concat(titles, ", ", 1,
                math.min(6, table.getn(titles))))
      end
      return
   end
   if prev_msg then
      return prev_msg(from, m)
   end
end

local prev_frame = gct_on_frame
function gct_on_frame()
   refresh_cache()
   if prev_frame then
      prev_frame()
   end
end

-- ---- Screens ----------------------------------------------------------------------

local status = "" -- the Advanced screen's last action

local function button_text(s, n)
   s = s or ""
   if string.len(s) > (n or 30) then
      s = string.sub(s, 1, (n or 30) - 3) .. "..."
   end
   return s
end

-- The next choice for a side, skipping the other side's faction (both sides
-- the same faction is not possible: each side needs its own units, cards
-- and team in battles).
local function next_side(cur, other)
   local order = { nil, "rep", "cis", "imp", "all" }
   local at = 1
   for i = 2, 5 do
      if order[i] == cur then
         at = i
      end
   end
   for step = 1, 5 do
      local c = order[math.mod(at - 1 + step, 5) + 1]
      if c == nil or c ~= other then
         return c
      end
   end
   return nil
end

-- Text entry (a map's link, a name to save under).
local text_mode, text_target, text_after
local function ask_text(mode, target, prompt, start, after)
   text_mode, text_target, text_after = mode, target, after
   gct_mp_text.prompt = prompt
   gct_mp_text.start = start or ""
   ui.push(gct_mp_text)
end

-- The planet the map list is for, and its page.
local pick_planet = nil
local load_page, load_names = 1, {}

local function open_picker(p)
   pick_planet = p
   ui.push(gct_mp_mappick)
end

local K = {}
K.adv_layout = ui.new_layout("ifs.meta.title", { "side1", "side2", "planets", "save", "load",
                                                  "copy", "paste", "reset" })
K.planets_layout = ui.new_layout("ifs.meta.title", { "done" })
K.pick_layout = ui.new_layout("ifs.meta.title", { "original", "link" })
K.text_layout = ui.new_layout("ifs.meta.title", { "ok", "paste" })
K.load_layout = ui.new_layout("ifs.meta.title", { "g1", "g2", "g3", "g4", "g5", "g6", "g7", "g8", "more" })
K.missing_layout = ui.new_layout("ifs.meta.title", { "c1", "c2", "c3", "c4", "c5", "c6" })

local function side_label(code)
   return code and kSideNames[code] or "galaxy's own"
end

local function planet_line(s, p)
   local v = s.planets[p]
   local id = (v and v.map) or kOriginal[p]
   local name = auto_name(s, p) or planet_name(p)
   return (v and "* " or "") .. name .. ": " .. map_name(id)
end

local function adv_refresh(this)
   local s = draft()
   local count = 0
   for _ in pairs(s.planets) do
      count = count + 1
   end
   ui.set_title(this, "Advanced: galaxy setup")
   ui.set_line(this, 1, "Sides: " .. side_label(s.side1) .. " (Side 1) vs " .. side_label(s.side2) .. " (Side 2)")
   ui.set_line(this, 2, "Planets changed: " .. count .. ". Space battles stay the stock ones.")
   ui.set_line(this, 3, locked() and "The game has started: the setup can no longer change." or status)
   local lock = locked()
   for _, tag in ipairs({ "side1", "side2", "planets", "load", "paste", "reset" }) do
      this.buttons[tag].hidden = lock or nil
   end
   ui.set_label(this, "side1", "Side 1: " .. side_label(s.side1))
   ui.set_label(this, "side2", "Side 2: " .. side_label(s.side2))
   ui.set_label(this, "planets", "Planets and maps (list)")
   ui.set_label(this, "save", "Save this setup")
   ui.set_label(this, "load", "Load a saved setup")
   ui.set_label(this, "copy", "Copy as code")
   ui.set_label(this, "paste", "Paste a code")
   ui.set_label(this, "reset", "Reset all")
   ui.relayout(this, K.adv_layout)
end

gct_mp_adv = ui.make_screen("gct_mp_adv", K.adv_layout, 3, {
   Enter = function(this, bFwd)
      ui.enter_screen(this, bFwd, K.adv_layout)
      if bFwd then
         status = ""
      end
      adv_refresh(this)
   end,
   Input_Accept = function(this)
      if not ui.accept_ok(this) then
         return
      end
      local b = this.CurButton
      if locked() and b ~= "copy" and b ~= "save" then
         return
      end
      local s = draft()
      if b == "side1" then
         s.side1 = next_side(s.side1, s.side2)
         store(s)
      elseif b == "side2" then
         s.side2 = next_side(s.side2, s.side1)
         store(s)
      elseif b == "planets" then
         ui.push(gct_mp_planets)
         return
      elseif b == "save" then
         ask_text("save", nil, "Name for this setup (letters, numbers, spaces):", "", function(name)
            local n = string.gsub(name or "", "[^%w _%-]", "")
            n = string.sub(n, 1, 24)
            if n ~= "" and GCT_GalaxySave and GCT_GalaxySave(n, to_code(draft())) then
               status = "Saved as \"" .. n .. "\"."
            else
               status = "Could not save it."
            end
         end)
         return
      elseif b == "load" then
         load_page = 1
         load_names = {}
         for _, n in ipairs(GCT_GalaxyList and GCT_GalaxyList() or {}) do
            if string.sub(n, 1, 1) ~= "_" then
               table.insert(load_names, n)
            end
         end
         if table.getn(load_names) == 0 then
            status = "No saved setups yet."
         else
            ui.push(gct_mp_gload)
            return
         end
      elseif b == "copy" then
         status = (GCT_ClipboardSet and GCT_ClipboardSet(to_code(s))) and "Code copied. Paste it anywhere to share." or
                  "Could not copy it."
      elseif b == "paste" then
         local got = from_code(GCT_ClipboardGet and GCT_ClipboardGet())
         if got then
            store(got)
            status = "Setup pasted."
         else
            status = "The clipboard has no setup code (it starts with GCT1|)."
         end
      elseif b == "reset" then
         store({})
         status = "Everything is back to the galaxy's own."
      end
      adv_refresh(this)
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
}, 0.33)

-- ---- Scrolling lists, like Instant Action's map list (Phase 10) ----------------

local function list_item(layout)
   local t = NewIFContainer { x = layout.x - 0.5 * layout.width, y = layout.y }
   local fh = K.font_h or 16
   t.text = NewIFText { x = 10, y = -fh * 0.5, halign = "left", valign = "vcenter", textw = layout.width - 20,
                        texth = fh, font = "gamefont_small", nocreatebackground = 1 }
   return t
end

local function list_fill(dest, data, selected, r, g, b, alpha)
   if data then
      IFText_fnSetString(dest.text, data.text or "")
      if IFObj_fnSetColor then IFObj_fnSetColor(dest.text, r, g, b) end
      if IFObj_fnSetAlpha then IFObj_fnSetAlpha(dest.text, alpha) end
   else
      IFText_fnSetString(dest.text, "")
   end
   IFObj_fnSetVis(dest, data)
end

-- A list box in the middle of the screen (`y`: its centre, a fraction of the
-- screen's height; `tall`: its height, a fraction), with a scroll bar.
local function build_list(t, layout, y, tall)
   if not (NewButtonWindow and ListManager_fnInitList and NewIFContainer) then
      return
   end
   local w, h = 800, 600
   if ScriptCB_GetSafeScreenInfo then
      w, h = ScriptCB_GetSafeScreenInfo()
   end
   K.font_h = (ScriptCB_GetFontHeight and ScriptCB_GetFontHeight("gamefont_small")) or 16
   layout.yHeight = K.font_h + 8
   layout.ySpacing = 0
   layout.showcount = math.max(4, math.floor(h * tall / layout.yHeight))
   local width = math.min(w * 0.8, 640)
   t.listbox = NewButtonWindow { ZPos = 200, ScreenRelativeX = 0.5, ScreenRelativeY = y, width = width,
                                 height = layout.showcount * layout.yHeight + 30 }
   layout.width = width - 40
   layout.x = 0
   layout.slider = 1
   layout.CreateFn = list_item
   layout.PopulateFn = list_fill
   ListManager_fnInitList(t.listbox, layout)
end

local function list_set(this, layout, contents, selected)
   if not this.listbox then
      return
   end
   layout.SelectedIdx = selected
   layout.CursorIdx = selected
   if selected and (selected < (layout.FirstShownIdx or 1) or selected >= (layout.FirstShownIdx or 1) + layout.showcount) then
      layout.FirstShownIdx = math.max(1, selected - math.floor(layout.showcount / 2))
   end
   this.contents = contents
   ListManager_fnFillContents(this.listbox, contents, layout)
end

-- The entry a click (or Enter) picked: the one under the mouse, else the
-- highlighted one.
local function list_pick(this, layout)
   if not this.listbox or not this.contents then
      return nil
   end
   local idx
   if gMouseListBox and gMouseListBox == this.listbox then
      idx = layout.CursorIdx
   elseif not this.CurButton then
      idx = layout.SelectedIdx
   end
   return idx and this.contents[idx], idx
end

local function list_nav(this, layout, down)
   if this.listbox and this.contents then
      if down then
         ListManager_fnNavDown(this.listbox, this.contents, layout)
      else
         ListManager_fnNavUp(this.listbox, this.contents, layout)
      end
   end
end

K.planets_list = {}
K.maps_list = {}

local function planets_refresh(this)
   local s = draft()
   ui.set_title(this, "Planets and maps")
   ui.set_line(this, 1, "Click a planet to change its map. * changed. Planets keep their look, place, income and bonus.")
   local contents, sel = {}, 1
   for i, p in ipairs(kPlanets) do
      table.insert(contents, { text = planet_line(s, p) .. (kOnly[p] and ("   (" .. kOnly[p] .. " galaxy only)") or ""),
                               planet = p })
      if p == pick_planet then
         sel = i
      end
   end
   list_set(this, K.planets_list, contents, sel)
   ui.set_label(this, "done", "Done")
   ui.relayout(this, K.planets_layout)
end

gct_mp_planets = ui.make_screen("gct_mp_planets", K.planets_layout, 1, {
   fnBuild = function(t)
      build_list(t, K.planets_list, 0.5, 0.6)
   end,
   Enter = function(this, bFwd)
      ui.enter_screen(this, bFwd, K.planets_layout)
      planets_refresh(this)
   end,
   Input_GeneralUp = function(this) list_nav(this, K.planets_list, false) end,
   Input_GeneralDown = function(this) list_nav(this, K.planets_list, true) end,
   Input_Accept = function(this)
      local entry = list_pick(this, K.planets_list)
      if entry and not this.CurButton then
         if ifelm_shellscreen_fnPlaySound then ifelm_shellscreen_fnPlaySound(this.acceptSound) end
         if not locked() then
            open_picker(entry.planet)
         end
         return
      end
      if not ui.accept_ok(this) then
         return
      end
      if this.CurButton == "done" then
         ScriptCB_PopScreen()
      end
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
}, 0.9)

local function pick_refresh(this)
   if not catalog then
      build_catalog()
   end
   local s = draft()
   local p = pick_planet or "kas"
   local v = s.planets[p]
   local id = (v and v.map) or kOriginal[p]
   ui.set_title(this, "Map for " .. planet_name(p))
   ui.set_line(this, 1, "Original: " .. planet_name(p) .. ", " .. map_name(kOriginal[p]) .. " (" ..
                        string.upper(kOriginal[p]) .. ")" .. (kOnly[p] and (", " .. kOnly[p] .. " galaxy only") or ""))
   ui.set_line(this, 2, "Now: " .. map_name(id) .. " (" .. string.upper(id) .. ", " .. eras_of(id) .. ")" ..
                        (auto_name(s, p) and (", shown as " .. auto_name(s, p)) or ""))
   ui.set_line(this, 3, table.getn(catalog_list) .. " maps with Conquest. Click one to use it. Custom maps need everyone to have them.")
   ui.set_line(this, 4, (s.links[id] and ("Link: " .. s.links[id])) or "")
   local contents, sel = {}, nil
   for i, m in ipairs(catalog_list) do
      table.insert(contents, { text = ((m == id) and "> " or "   ") .. map_name(m) .. "   (" .. eras_of(m) ..
                                      (kStockMaps[m] and "" or ", custom") ..
                                      (load_own_sides()[m] and ", own sides: may not work" or "") .. ")", map = m })
      if m == id then
         sel = i
      end
   end
   list_set(this, K.maps_list, contents, sel or 1)
   this.buttons.link.hidden = kStockMaps[id] and true or nil
   ui.set_label(this, "original", "Back to the original map")
   ui.set_label(this, "link", "Download link for this map")
   ui.relayout(this, K.pick_layout)
end

-- A planet's map or name changed: kept, and sent to everyone.
local function set_planet(p, map)
   local s = draft()
   s.planets[p] = (map ~= kOriginal[p]) and { map = map } or nil
   store(s)
   log(p .. " plays " .. tostring(map) .. " (" .. (catalog and catalog[map] and catalog[map].lua or "?") ..
       "), mission in a CW galaxy " .. tostring(mission_for(map, "c")) .. ", in a GCW galaxy " ..
       tostring(mission_for(map, "g")))
end

gct_mp_mappick = ui.make_screen("gct_mp_mappick", K.pick_layout, 4, {
   fnBuild = function(t)
      build_list(t, K.maps_list, 0.55, 0.45)
   end,
   Enter = function(this, bFwd)
      ui.enter_screen(this, bFwd, K.pick_layout)
      pick_refresh(this)
   end,
   Input_GeneralUp = function(this) list_nav(this, K.maps_list, false) end,
   Input_GeneralDown = function(this) list_nav(this, K.maps_list, true) end,
   Input_Accept = function(this)
      if locked() or not pick_planet then
         return
      end
      local entry = list_pick(this, K.maps_list)
      if entry and not this.CurButton then
         if ifelm_shellscreen_fnPlaySound then ifelm_shellscreen_fnPlaySound(this.acceptSound) end
         set_planet(pick_planet, entry.map)
         pick_refresh(this)
         return
      end
      if not ui.accept_ok(this) then
         return
      end
      local b = this.CurButton
      if b == "original" then
         set_planet(pick_planet, kOriginal[pick_planet])
      elseif b == "link" then
         local s = draft()
         local v = s.planets[pick_planet]
         local id = (v and v.map) or kOriginal[pick_planet]
         ask_text("link", id, "Download link for " .. map_name(id) .. " (http or https; empty: none):",
                  s.links[id] or "", function(text)
                     local d = draft()
                     d.links[id] = clean_link(text)
                     store(d)
                  end)
         return
      end
      pick_refresh(this)
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
}, 0.88)

gct_mp_text = ui.make_screen("gct_mp_text", K.text_layout, 2, {
   box = (NewEditbox and NewEditbox({ ScreenRelativeX = 0.5, ScreenRelativeY = 0.35, width = 480, height = 40,
                                      font = "gamefont_medium", MaxChars = 120, string = "" })) or nil,
   Enter = function(this, bFwd)
      ui.enter_screen(this, bFwd, K.text_layout)
      ui.set_title(this, "Advanced")
      ui.set_line(this, 1, this.prompt or "")
      ui.set_line(this, 2, "Enter or OK to keep it, Esc to cancel.")
      ui.set_label(this, "ok", "OK")
      ui.set_label(this, "paste", "Paste")
      this.buttons.paste.hidden = (text_mode ~= "link") or nil
      ui.relayout(this, K.text_layout)
      if this.box and IFEditbox_fnSetString then
         IFEditbox_fnSetString(this.box, this.start or "")
         if IFEditbox_fnHilight then
            IFEditbox_fnHilight(this.box, 1)
         end
      end
   end,
   Done = function(this)
      local typed = (this.box and IFEditbox_fnGetString and IFEditbox_fnGetString(this.box)) or ""
      if type(typed) ~= "string" then
         typed = ascii(typed) or ""
      end
      local after = text_after
      text_after = nil
      ScriptCB_PopScreen()
      if after then
         after(typed)
      end
   end,
   Input_KeyDown = function(this, key)
      if key == 10 or key == 13 then
         this:Done()
      elseif this.box and IFEditbox_fnAddChar then
         IFEditbox_fnAddChar(this.box, key)
      end
   end,
   Input_Accept = function(this)
      if not ui.accept_ok(this) then
         return
      end
      if this.CurButton == "ok" then
         this:Done()
      elseif this.CurButton == "paste" and this.box and IFEditbox_fnSetString then
         local clip = GCT_ClipboardGet and GCT_ClipboardGet()
         if clip then
            IFEditbox_fnSetString(this.box, string.sub(clip, 1, 120))
         end
      end
   end,
   Input_Back = function(this)
      text_after = nil
      ScriptCB_PopScreen()
   end,
}, 0.5)

local function load_refresh(this)
   local first = (load_page - 1) * 8
   ui.set_title(this, "Load a saved setup")
   ui.set_line(this, 1, "Saved in gct\\galaxies (" .. table.getn(load_names) .. ")")
   for i = 1, 8 do
      local n = load_names[first + i]
      this.buttons["g" .. i].hidden = (n == nil) or nil
      if n then
         ui.set_label(this, "g" .. i, button_text(n))
      end
   end
   this.buttons.more.hidden = (table.getn(load_names) <= 8) or nil
   ui.set_label(this, "more", "More")
   ui.relayout(this, K.load_layout)
end

gct_mp_gload = ui.make_screen("gct_mp_gload", K.load_layout, 1, {
   Enter = function(this, bFwd)
      ui.enter_screen(this, bFwd, K.load_layout)
      load_refresh(this)
   end,
   Input_Accept = function(this)
      if not ui.accept_ok(this) then
         return
      end
      if this.CurButton == "more" then
         load_page = ((load_page * 8) < table.getn(load_names)) and (load_page + 1) or 1
         load_refresh(this)
         return
      end
      local _, _, i = string.find(this.CurButton or "", "^g(%d)$")
      local n = i and load_names[(load_page - 1) * 8 + tonumber(i)]
      local got = n and GCT_GalaxyLoad and from_code(GCT_GalaxyLoad(n))
      if got and not locked() then
         store(got)
         local list = missing_here(got)
         status = "Loaded \"" .. n .. "\"." ..
                  ((table.getn(list) > 0) and (" You don't have: " .. table.concat(list, ", ")) or "")
      elseif n then
         status = "Could not load \"" .. n .. "\"."
      end
      ScriptCB_PopScreen()
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
}, 0.3)

-- Player: the maps this machine is missing, with the host's links to copy.
gct_mp_missing = ui.make_screen("gct_mp_missing", K.missing_layout, 6, {
   Enter = function(this, bFwd)
      ui.enter_screen(this, bFwd, K.missing_layout)
      ui.set_title(this, "Maps you need")
      for i = 1, 6 do
         local v = missing_view[i]
         ui.set_line(this, i, v and (v.title .. " (" .. string.upper(v.id) .. "): " .. (v.link or "no link")) or "")
         this.buttons["c" .. i].hidden = not (v and v.link) or nil
         if v and v.link then
            ui.set_label(this, "c" .. i, button_text("Copy link: " .. v.title))
         end
      end
      ui.relayout(this, K.missing_layout)
   end,
   Input_Accept = function(this)
      if not ui.accept_ok(this) then
         return
      end
      local _, _, i = string.find(this.CurButton or "", "^c(%d)$")
      local v = i and missing_view[tonumber(i)]
      if v and v.link and GCT_ClipboardSet then
         GCT_ClipboardSet(v.link)
         ui.set_line(this, 6, "Copied. Paste it in your browser.")
      end
   end,
   Input_Back = function(this)
      ScriptCB_PopScreen()
   end,
}, 0.55)

-- Back from a battle whose map used its own sides (Phase 10): the host hears
-- it, and the map is marked in the list.
do
   local own = GCT_KeepGet("battle_own_sides")
   if type(own) == "table" then
      GCT_KeepSet("battle_own_sides", nil)
      local id = map_id(GCT_KeepGet("galaxy_battle_map"))
      if id then
         mark_own_sides(id)
      end
      if GCT_NetIsHost() then
         local sides = {}
         for i = 1, math.min(4, table.getn(own.sides or {})) do
            local c = map_id(own.sides[i])
            if c then
               table.insert(sides, string.upper(c))
            end
         end
         notice((id and (title_of(cached or GCT_KeepGet("galaxy_setup"), id) .. " (" .. string.upper(id) .. ")") or "That map") ..
                " uses its own sides" .. (table.getn(sides) > 0 and (" (" .. table.concat(sides, ", ") .. ")") or "") ..
                ", not the stock ones, so the galaxy's sides could not be put in. Pick another map for that planet.")
      end
   end
end

log("galaxy setup ready")
