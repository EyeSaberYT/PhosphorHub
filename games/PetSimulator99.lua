--!nocheck
-- Pet Simulator 99 - auto farm hub on the phosphor UI.
-- Stands in your best area (your pets farm it on their own), walks over to the orbs and lootbags out of
-- pickup range, buys the next area as soon as its share of your coins covers it, rebirths when the game
-- offers one, hatches your best egg with the other share (the game's own auto hatch), equips your best
-- pets, keeps your potions and fruits running and claims free gifts, rank rewards and the login streak.
--
-- Only the game's own client functions, and remote names its current code sends: PS99 keeps its old
-- remote names around (Pets_EquipBest, Ranks_ClaimAll, ...) though the game no longer uses them, so a
-- call to one of those marks you as a script. No paid features you don't own (auto farm, auto tapper),
-- and the game's input tracker (Turing) is left alone: switching it off would stand out on its own.

-- Phosphor UI: whichever is newer, the GitHub copy or the one in the workspace
local PHOSPHOR_URL = "https://raw.githubusercontent.com/EyeSaberYT/Phosphor/refs/heads/main/Phosphor.lua"
local function loadPhosphor()
	local best, bestVersion
	local function consider(getSource)
		local ok, lib = pcall(function() return loadstring(getSource())() end)
		if ok and type(lib) == "table" then
			local v = tonumber(lib.Version) or 0
			if not bestVersion or v > bestVersion then best, bestVersion = lib, v end
		end
	end
	consider(function() return game:HttpGet(PHOSPHOR_URL .. "?t=" .. os.time()) end) -- ?t= skips GitHub's cache
	if type(isfile) == "function" and isfile("phosphor/ui.lua") then
		consider(function() return readfile("phosphor/ui.lua") end)
	end
	assert(best, "[ps99 hub] couldn't load the Phosphor UI")
	return best
end
local Phosphor = loadPhosphor()

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local PathfindingService = game:GetService("PathfindingService")
local VirtualUser = game:GetService("VirtualUser")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local LocalPlayer = Players.LocalPlayer

-- game code we call can hand this thread back with lower permissions; put them back
local function E() if setthreadidentity then pcall(setthreadidentity, 8) end end
E()

local Window -- the phosphor window (made further down, used by the loops)

---------------------------------------------------------------- the game's modules

local Library = ReplicatedStorage:WaitForChild("Library", 15)
assert(Library and Library:FindFirstChild("Client"), "[ps99 hub] this isn't Pet Simulator 99 (no Library.Client)")

-- call game code the way game scripts do (identity 2): a lot of it requires modules lazily, which fails
-- at the executor's identity ("Cannot require a non-RobloxScript module from a RobloxScript")
local function G(f, ...)
	if type(f) ~= "function" then return false, "missing" end
	if setthreadidentity then pcall(setthreadidentity, 2) end
	local res = table.pack(pcall(f, ...))
	E()
	return table.unpack(res, 1, res.n)
end
-- the same for a call with one result we need: that result, or nil when the call failed
local function V(f, ...)
	local ok, v = G(f, ...)
	if ok then return v end
	return nil
end
-- game code that waits on the server (teleports, hatching, purchases): never longer than `limit` seconds
-- (the call keeps going on its own thread; the loops move on)
local function timed(limit, f, ...)
	local args = table.pack(...)
	local done, res = false, nil
	task.spawn(function()
		res = table.pack(G(f, table.unpack(args, 1, args.n)))
		done = true
	end)
	local started = os.clock()
	while not done and os.clock() - started < limit do task.wait(0.05) end
	E()
	if not done then return false, "timeout" end
	return table.unpack(res, 1, res.n)
end

local M = {} -- the game's modules, in one table (Luau allows only 200 locals per function)
local function req(inst)
	if not inst then return nil end
	local ok, m = G(require, inst)
	return ok and m or nil
end
do
	local Client, Util, Types = Library.Client, Library:FindFirstChild("Util"), Library:FindFirstChild("Types")
	for _, name in ipairs({"Save", "Network", "ZoneCmds", "MapCmds", "TeleportMapCmds", "AutoFarmCmds", "BoostCmds", "DaycareCmds",
		"ConsumableCmds", "EventPassCmds", "AchievementCmds", "LootableCmds", "RebirthCmds", "EggCmds", "HatchingCmds",
		"PetCmds", "PotionCmds", "FruitCmds", "CurrencyCmds", "UpgradeCmds", "EnchantCmds", "LoginStreakCmds", "InstancingCmds",
		"TradingPlazaCmds", "FFlags", "MasteryCmds", "FlexibleFlagCmds", "RankCmds", "HoverboardCmds", "MachineCmds",
		"ChristmasRngCmds", "ChristmasRngTreeCmds", "LuckyDiceCmds", "RngEggCmds", "InstanceZoneCmds"}) do
		M[name] = req(Client:FindFirstChild(name))
	end
	for _, name in ipairs({"ZonesUtil", "WorldsUtil", "RanksUtil"}) do
		M[name] = req(Util and Util:FindFirstChild(name))
	end
	local rng = Client:FindFirstChild("ChristmasRngCmds")
	M.RngDiceMerchant = req(rng and rng:FindFirstChild("DiceMerchant"))
	M.Directory = req(Library:FindFirstChild("Directory"))
	M.Balancing = req(Library:FindFirstChild("Balancing"))
	M.Variables = req(Library:FindFirstChild("Variables"))
	M.ChristmasRngTree = req(Util and Util:FindFirstChild("ChristmasRngTree"))
	M.Hatching = req(Types and Types:FindFirstChild("Hatching"))
	local bal = Library:FindFirstChild("Balancing")
	local priceFn = req(bal and bal:FindFirstChild("CalcEggPricePlayer"))
	M.CalcEggPricePlayer = type(priceFn) == "function" and priceFn or nil
end
assert(M.Save and M.Network and M.Directory and M.Balancing and M.ZoneCmds and M.EggCmds and M.HatchingCmds,
	"[ps99 hub] game modules not found - the game changed?")
local AUTO_HATCH = M.Hatching and M.Hatching.Options and M.Hatching.Options.AUTO or 1

-- remotes, through the game's own Network module (the same path, checks and logging as the game's calls)
local function invoke(name, ...) return timed(10, M.Network.Invoke, name, ...) end -- ok, results...
local function fire(name, ...) G(M.Network.Fire, name, ...) end

-- a feature flag the game checks before the same action ("Sorry! This is disabled right now")
local function flagOn(key)
	local F = M.FFlags
	if not (F and F.Keys and F.Keys[key] ~= nil) then return true end -- can't tell: let the server decide
	local ok, v = G(F.Get, F.Keys[key])
	return not ok or v and true or false
end

local function save()
	local ok, d = G(M.Save.Get)
	return ok and type(d) == "table" and d or nil
end
local function coins(currency)
	return tonumber(V(M.CurrencyCmds and M.CurrencyCmds.Get, currency)) or 0
end
local function worldNumber()
	return tonumber(V(M.WorldsUtil and M.WorldsUtil.GetWorldNumber)) or 1
end

local function things() return workspace:FindFirstChild("__THINGS") end
local function character() return LocalPlayer.Character end
local function rootPart() local c = character() return c and c:FindFirstChild("HumanoidRootPart") end
local function humanoid() local c = character() return c and c:FindFirstChildOfClass("Humanoid") end
local function flat(v) return Vector3.new(v.X, 0, v.Z) end

local function short(n)
	n = tonumber(n) or 0
	if n ~= n or n == math.huge then return "?" end
	local units = {{1e18, "Qi"}, {1e15, "Qa"}, {1e12, "T"}, {1e9, "B"}, {1e6, "M"}, {1e3, "K"}}
	for _, u in ipairs(units) do
		if math.abs(n) >= u[1] then return (("%.2f%s"):format(n / u[1], u[2]):gsub("%.?0+([A-Za-z]+)$", "%1")) end
	end
	return tostring(math.floor(n))
end

---------------------------------------------------------------- settings (the UI below keeps these in sync)

local alive = true
local S = {
	bestArea = true, collect = true, -- farming
	autoFarm = true, -- use the game's own AutoFarm command when the current build makes it free
	rngRoll = true, rngDice = true, rngCraft = true, rngTree = true, rngZones = true, rngElf = true, -- current Christmas RNG client commands
	zones = true, rebirth = true, -- progress
	hatch = true, hatchShare = 50, equipBest = true, -- hatching: % of your coins + income eggs may use
	potions = true, potionMaxTier = 10, fruits = true, rewards = true,
	afkMode = true, afkAlways = false, -- no 3D + low fps while Roblox isn't the focused window (or always)
	rankQuests = true,
	machines = true, machineReserve = 50000, -- upgrade machines: combine up, always keeping this many diamonds
	magnet = true, -- keep a Magnet Flag up where the farming stands
	instantOrbs = false, -- every orb picked up as it spawns (Super Magnet style; riskier, so off by default)
}
local stats = {zones = 0, rebirths = 0, sweeps = 0, batches = 0, eggs = 0, equips = 0, potions = 0, fruits = 0,
	gifts = 0, rankRewards = 0, streaks = 0, questItems = 0, magnets = 0, instantOrbs = 0, machines = 0,
	rngCrafts = 0, rngTree = 0, rngZones = 0, rngElf = 0}
local info = {} -- what the loops found out, for the labels
local activity = "starting"
local reported = {}
local rngNextRoll = 0
local rngNextElf = 0
local elfAttemptDay
local function report(name, err)
	local key = name .. tostring(err)
	if not reported[key] then
		reported[key] = true
		warn("[ps99 hub] " .. name .. ": " .. tostring(err))
	end
end

local function freeAutoFarm()
	local I = M.InstancingCmds
	local cfg = I and V(I.Get)
	return type(cfg) == "table" and type(cfg.config) == "table" and cfg.config.FreeAutoFarm == true
end

local function autoFarmStep()
	if not S.autoFarm or not M.AutoFarmCmds then return end
	if not freeAutoFarm() then
		info.autoFarm = "gamepass/locked in this build"
		return
	end
	info.autoFarm = "game command enabled"
	if V(M.AutoFarmCmds.IsEnabled) ~= true then
		G(M.AutoFarmCmds.Enable)
	end
end

-- Christmas RNG: these are the live client commands used by the event UI.  No old
-- Christmas remotes are guessed here; every action is gated by the event instance.
local function christmasRngStep()
	local I, C = M.InstancingCmds, M.ChristmasRngCmds
	if not (I and C and V(C.Instance) and V(I.IsInInstance, "ChristmasRng")) then
		info.rng = "return to Christmas RNG"
		if M.RngEggCmds and V(M.RngEggCmds.IsRollingHidden) == true then G(M.RngEggCmds.SetHiddenRolls, false) end
		return
	end
	local d = save()
	local r = d and d.ChristmasRng
	info.rng = ("rolls %s · bells G%s S%s"):format(short(r and r.Rolls), short(r and r.BellRolls), short(r and r.Bells and r.Bells.Silver))
	local stationWork = 0
	for _ in pairs(r and r.Stations or {}) do stationWork += 1 end
	local pass = nil
	local stage = 1
	for i, node in ipairs({400, 401, 402, 403}) do
		if M.ChristmasRngTreeCmds and V(M.ChristmasRngTreeCmds.IsUnlocked, node) then stage = i + 1 end
	end
	info.rngDetails = ("points %s · coins %s · tree %s/%s · egg stage %s · stations %s · bell due %s · pass %s"):format(
		short(r and r.Points), short(coins("ChristmasRngCoins")), short(M.ChristmasRngTreeCmds and V(M.ChristmasRngTreeCmds.GetUnlockedCount)),
		short(M.ChristmasRngTreeCmds and V(M.ChristmasRngTreeCmds.GetTotal)), tostring(stage),
		tostring(stationWork), tostring(r and r.Bells and "active" or "-"), tostring(pass and pass.Sign or "-"))
	if S.rngZones and M.InstanceZoneCmds and M.FFlags then
		local nextZone, price
		local priceKeys = {[2] = "ChristmasRng_GatePriceZ2", [3] = "ChristmasRng_GatePriceZ3", [4] = "ChristmasRng_GatePriceZ4", [5] = "ChristmasRng_GatePriceZ5"}
		for n = 2, 5 do
			if not V(M.InstanceZoneCmds.IsUnlocked, n) then
				nextZone = n
				local key = M.FFlags.Keys and M.FFlags.Keys[priceKeys[n]]
				price = key and tonumber(V(M.FFlags.Get, key))
				break
			end
		end
		if nextZone and price and coins("ChristmasRngCoins") >= price then
			local ok, done = timed(10, M.Network.Invoke, "InstanceZones_RequestPurchase", "ChristmasRng", nextZone, price)
			if ok and done then stats.rngZones += 1 end
		end
	end
	if S.rngElf and M.InstancingCmds and os.clock() >= rngNextElf
		and elfAttemptDay ~= (r and r.ElfDay) then
		local instance = V(M.InstancingCmds.Get)
		if instance and type(instance.InvokeCustom) == "function" then
			local ok, found = G(instance.InvokeCustom, instance, "WG_Ack")
			rngNextElf = os.clock() + 10
			if ok and found then
				elfAttemptDay = r and r.ElfDay
				stats.rngElf += 1
			end
		end
	end
	if M.RngEggCmds then
		if S.rngRoll then G(M.RngEggCmds.SetHiddenRolls, true) else G(M.RngEggCmds.SetHiddenRolls, false) end
		if S.rngRoll and os.clock() >= rngNextRoll and V(M.RngEggCmds.IsRevealing) ~= true
			and V(M.RngEggCmds.UpgradesOpen) ~= true then
			local ok = G(M.RngEggCmds.Roll, "ChristmasRng")
			local egg = M.Directory.RngEggs and M.Directory.RngEggs.ChristmasRng
			local cooldown = egg and tonumber(V(M.RngEggCmds.ComputeCooldown, egg)) or 4
			rngNextRoll = os.clock() + math.max(0.25, cooldown or 4)
			if not ok then rngNextRoll = os.clock() + 0.5 end
		end
	end
	if S.rngDice and M.RngDiceMerchant and M.ChristmasRngTreeCmds
		and V(M.ChristmasRngTreeCmds.GetPower, "AutoDiceBuy") > 0
		and V(M.RngDiceMerchant.AutoDiceBuyOn) ~= true then
		G(M.RngDiceMerchant.Toggle)
	end
	if S.rngCraft and M.LuckyDiceCmds then
		local maxIndex = tonumber(V(M.LuckyDiceCmds.ComputeLargestStandardIndex)) or 0
		for i = 1, math.max(0, maxIndex - 1) do
			local item = V(M.LuckyDiceCmds.GetStandardItem, i)
			local id = item and V(item.GetId, item)
			local n = id and tonumber(V(M.LuckyDiceCmds.ComputeMaxCraftable, id)) or 0
			if id and n > 0 then
				local ok = G(M.LuckyDiceCmds.Craft, id, n)
				if ok then stats.rngCrafts += n end
			end
		end
	end
	if S.rngTree and M.ChristmasRngTree and M.ChristmasRngTreeCmds then
		-- Unlocking a node can make its children affordable immediately. Drain the
		-- current chain in one pass, with a cap to avoid hammering the event server.
		for _ = 1, 12 do
			local best, bestPrice
			for id, node in pairs(V(M.ChristmasRngTree.All) or {}) do
				if type(node) == "table" and not node.Root and not V(M.ChristmasRngTreeCmds.IsUnlocked, id)
					and V(M.ChristmasRngTreeCmds.IsUnlockable, id) and V(M.ChristmasRngTreeCmds.CanAfford, id) then
					local price = tonumber(V(M.ChristmasRngTreeCmds.Price, id)) or math.huge
					if not bestPrice or price < bestPrice then best, bestPrice = id, price end
				end
			end
			if not best then break end
			local ok = G(M.ChristmasRngTreeCmds.Unlock, best)
			if ok then stats.rngTree += 1 else break end
		end
	end
end

---------------------------------------------------------------- areas

local zonesByNumber = {}
for _, z in pairs(M.Directory.Zones or {}) do
	if type(z) == "table" and tonumber(z.ZoneNumber) and z._id then zonesByNumber[z.ZoneNumber] = z end
end
local function ownsZone(d, id) return d and d.UnlockedZones and d.UnlockedZones[id] == true end
-- your highest area in the world you're in
local function bestZone(d)
	local world, best = worldNumber(), nil
	for n, z in pairs(zonesByNumber) do
		if z.WorldNumber == world and ownsZone(d, z._id) and (not best or n > best.ZoneNumber) then best = z end
	end
	if not best then -- a world's spawn isn't always listed as bought: the area you're in, then
		local here = V(M.MapCmds and M.MapCmds.GetCurrentZone)
		local z = here and M.Directory.Zones[here]
		if type(z) == "table" and z.WorldNumber == world then best = z end
	end
	return best
end
local function highestOwnedNumber(d)
	local best = 0
	for n, z in pairs(zonesByNumber) do
		if n > best and ownsZone(d, z._id) then best = n end
	end
	return best
end
-- the next area to buy, if it's in this world (the game won't sell another world's areas from here)
local function nextZone()
	local ok, _, dir = G(M.ZoneCmds.GetNextZone)
	if ok and type(dir) == "table" and dir._id and dir.WorldNumber == worldNumber() then return dir end
	return nil
end

local function inside(part, pos, margin)
	local rel = part.CFrame:PointToObjectSpace(pos)
	return math.abs(rel.X) <= part.Size.X / 2 + margin and math.abs(rel.Z) <= part.Size.Z / 2 + margin
end

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
pcall(function() rayParams.RespectCanCollide = true end) -- the invisible area boxes aren't floors
local function groundAt(pos)
	local ignore = {}
	local c = character()
	if c then table.insert(ignore, c) end
	for _, n in ipairs({"__THINGS", "__DEBRIS"}) do
		local f = workspace:FindFirstChild(n)
		if f then table.insert(ignore, f) end
	end
	rayParams.FilterDescendantsInstances = ignore
	local hit = workspace:Raycast(pos + Vector3.new(0, 25, 0), Vector3.new(0, -120, 0), rayParams)
	return hit and hit.Position or nil
end

-- the area box to stand in. Spawn areas have a second box far away, so: the nearest box when you're
-- around (the area teleport lands you by its main one), else the one with the most of the area's coins
local function pickFarmPart(zoneId)
	local folder = V(M.ZonesUtil and M.ZonesUtil.GetBreakableZones, zoneId)
	if typeof(folder) ~= "Instance" then return nil end
	local brk = things() and things():FindFirstChild("Breakables")
	local root = rootPart()
	local parts = {}
	for _, p in ipairs(folder:GetChildren()) do
		if p:IsA("BasePart") then table.insert(parts, p) end
	end
	local nearest, nearestD
	for _, p in ipairs(parts) do
		local d = root and flat(p.Position - root.Position).Magnitude or math.huge
		if not nearestD or d < nearestD then nearest, nearestD = p, d end
	end
	if nearest and nearestD <= 300 then return nearest end
	local best, bestN
	for _, p in ipairs(parts) do
		local n = 0
		if brk then
			for _, b in ipairs(brk:GetChildren()) do
				if b:IsA("Model") and b:GetAttribute("ParentID") == zoneId and inside(p, b:GetPivot().Position, 8) then n += 1 end
			end
		end
		if not best or n > bestN then best, bestN = p, n end
	end
	return best
end

local farm = {zone = nil, part = nil, spot = nil, at = 0}
local function refreshFarm(d)
	local z = bestZone(d)
	if not z then return nil end
	if farm.zone ~= z._id or not (farm.part and farm.part.Parent) or os.clock() - farm.at > 30 then
		local part = pickFarmPart(z._id)
		farm.zone, farm.part, farm.at = z._id, part, os.clock()
		farm.spot = part and ((groundAt(part.Position) or part.Position) + Vector3.new(0, 3, 0)) or nil
	end
	return z
end

---------------------------------------------------------------- moving (walking, and the game's own area teleport)

-- on a hoverboard the board's physics moves you and walking does nothing: get off the way the game's own
-- button does (unless the game holds you on it right now)
local function getOffBoard()
	if LocalPlayer:GetAttribute("UsingHoverboard") ~= true then return true end
	local HB = M.HoverboardCmds
	if not HB or V(HB.IsPreventUnequip) == true then return false end
	G(HB.RequestUnequip)
	local t0 = os.clock()
	while os.clock() - t0 < 3 and LocalPlayer:GetAttribute("UsingHoverboard") == true do task.wait(0.1) end
	E()
	return LocalPlayer:GetAttribute("UsingHoverboard") ~= true
end

-- normal walking along a computed path; returns true on arrival (or when stopWhen() says so)
local function walkTo(goal, arrive, timeout, stopWhen)
	arrive = arrive or 3
	if not getOffBoard() then return false end
	if LocalPlayer:GetAttribute("UsingCannon") == true then return false end -- flying: wait for the landing
	local hum, root = humanoid(), rootPart()
	if not (hum and root) then return false end
	local started = os.clock()
	local best, bestAt = math.huge, os.clock()
	local wps, wi, planning = nil, 0, false
	local function plan()
		if planning then return end
		planning = true
		local from = root.Position
		task.spawn(function()
			local to = goal
			local v = goal - from
			if flat(v).Magnitude > 250 then to = from + v.Unit * 250 end -- long trips: plan in pieces
			local path = PathfindingService:CreatePath({AgentRadius = 2, AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 6})
			local ok = pcall(function() path:ComputeAsync(from, to) end)
			E()
			if ok and path.Status == Enum.PathStatus.Success then wps, wi = path:GetWaypoints(), 1 else wps = nil end
			planning = false
		end)
	end
	plan()
	while alive do
		hum, root = humanoid(), rootPart()
		if not (hum and root) or hum.Health <= 0 then return false end
		if stopWhen and stopWhen() then hum:MoveTo(root.Position) return true end
		local pos = root.Position
		local d = flat(goal - pos).Magnitude
		if d <= arrive then hum:MoveTo(pos) return true end
		if os.clock() - started > (timeout or 30) then hum:MoveTo(pos) return false end
		if d < best - 1 then best, bestAt = d, os.clock() end
		local stuck = os.clock() - bestAt
		if stuck > 1 then hum.Jump = true end
		if stuck > 2.5 and not planning then bestAt = os.clock() plan() end
		local aim = goal
		if wps then
			while wi <= #wps and flat(wps[wi].Position - pos).Magnitude < 4 do wi += 1 end
			if wi > #wps then
				wps = nil
				if d > 20 then plan() end
			else
				aim = wps[wi].Position
				if wps[wi].Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
			end
		end
		hum:MoveTo(aim)
		task.wait(0.1)
		E()
	end
	return false
end

-- the teleport map's own area teleport (what the map button does); unlocked at rebirth 1
local lastTeleport = 0
local function zoneTeleport(zoneId)
	local T = M.TeleportMapCmds
	if not T or os.clock() - lastTeleport < 6 then return false end
	if V(M.MapCmds and M.MapCmds.GetCurrentZone) == zoneId then return false end -- "You're already here!"
	if V(T.UnlockedTeleport) == false then return false end
	local okC, can = G(T.CanTeleportTo, zoneId)
	if okC and can == false then return false end
	lastTeleport = os.clock()
	local root = rootPart()
	local before = root and root.Position
	local ok, res = timed(15, T.TeleportZones, zoneId)
	local t0 = os.clock()
	while os.clock() - t0 < 6 do -- the server moves the character a moment later
		root = rootPart()
		if root and before and (root.Position - before).Magnitude > 40 then break end
		task.wait(0.2)
	end
	task.wait(1)
	E()
	return ok and res and true or false
end

---------------------------------------------------------------- orbs + lootbags

-- what the game's orb code uses: 20 studs, plus the Magnet upgrade and enchant (Super Magnet = the whole area)
local function pickupRange()
	local up = tonumber(V(M.UpgradeCmds and M.UpgradeCmds.GetPower, "Magnet")) or 0
	local en = tonumber(V(M.EnchantCmds and M.EnchantCmds.GetPower, "Magnet")) or 0
	local super = (tonumber(V(M.EnchantCmds and M.EnchantCmds.GetPower, "Super Magnet")) or 0) > 0
	return 20 + up + en, super
end

local orbTries = setmetatable({}, {__mode = "k"}) -- orb -> walks toward it (some sit where nobody gets)
local function strayOrbs(part, range)
	local root = rootPart()
	local th = things()
	local list = {}
	if not (root and th and part) then return list end
	for _, folderName in ipairs({"Orbs", "Lootbags"}) do
		local f = th:FindFirstChild(folderName)
		if f then
			for _, o in ipairs(f:GetChildren()) do
				local p = (o:IsA("BasePart") and o.Position) or (o:IsA("Model") and o:GetPivot().Position) or nil
				if p and (orbTries[o] or 0) < 2 and inside(part, p, 12) and flat(p - root.Position).Magnitude > range - 4 then
					table.insert(list, {orb = o, pos = p})
				end
			end
		end
	end
	return list
end

-- walk over to the orbs out of reach (nearest first) until the magnet pulls them in; pets follow along
local function sweep(range)
	local t0 = os.clock()
	local counted = false
	while alive and S.collect and os.clock() - t0 < 25 do
		local root = rootPart()
		if not root then return end
		local stray = strayOrbs(farm.part, range)
		if #stray == 0 then return end
		if not counted then counted = true stats.sweeps += 1 end
		local target, bestD
		for _, s in ipairs(stray) do
			local dd = flat(s.pos - root.Position).Magnitude
			if not bestD or dd < bestD then target, bestD = s, dd end
		end
		activity = ("collecting %d orbs out of reach"):format(#stray)
		orbTries[target.orb] = (orbTries[target.orb] or 0) + 1
		walkTo(target.pos, math.max(4, range - 12), 8)
		task.wait(0.4)
	end
end

---------------------------------------------------------------- hatching

local hatchBudget -- coins eggs may still use (nil until the first reading)
local function eggPrice(egg)
	local p = M.CalcEggPricePlayer and tonumber(V(M.CalcEggPricePlayer, egg, LocalPlayer))
	return p or tonumber(V(M.Balancing.CalcEggPrice, egg)) or math.huge
end
-- your best egg in this world: the highest one the game says you can buy
local function bestEgg()
	local top = tonumber(V(M.EggCmds.GetHighestEggNumberAvailable)) or 0
	local world, best = worldNumber(), nil
	for _, e in pairs(M.Directory.Eggs or {}) do
		if type(e) == "table" and tonumber(e.eggNumber) and e.eggNumber <= top and e.worldNumber == world and e.currency
			and not e.isCardPack and (not best or e.eggNumber > best.eggNumber) then
			best = e
		end
	end
	return best
end
local function eggStand(egg)
	local th = things()
	local eggs = th and th:FindFirstChild("Eggs")
	local name = V(M.WorldsUtil and M.WorldsUtil.GetEggsModelName)
	local folder = eggs and name and eggs:FindFirstChild(tostring(name))
	if not folder then return nil end
	local prefix = tostring(egg.eggNumber) .. " "
	for _, m in ipairs(folder:GetChildren()) do
		if m:IsA("Model") and m.Name:sub(1, #prefix) == prefix then return m, folder end
	end
	return nil
end
local function standPos(m) return m.PrimaryPart and m.PrimaryPart.Position or m:GetPivot().Position end
-- where to stand: within the game's 20-stud auto hatch reach, and clearly nearer this egg than its
-- neighbours (the game stops auto hatch when another egg is the nearest one)
local function hatchSpot(m, folder)
	local mine = standPos(m)
	local others = {}
	for _, o in ipairs(folder:GetChildren()) do
		if o ~= m and o:IsA("Model") then table.insert(others, standPos(o)) end
	end
	local root = rootPart()
	local from = root and root.Position or mine
	local bestP, bestScore
	for i = 0, 15 do
		local a = i / 16 * math.pi * 2
		for _, r in ipairs({6, 9, 12}) do
			local g = groundAt(mine + Vector3.new(math.cos(a) * r, 0, math.sin(a) * r))
			if g then
				local p = g + Vector3.new(0, 3, 0)
				local dMine = (p - mine).Magnitude
				local dOther = math.huge
				for _, o in ipairs(others) do dOther = math.min(dOther, (p - o).Magnitude) end
				if dMine <= 15 and dOther - dMine >= 3 then
					local score = flat(p - from).Magnitude
					if not bestScore or score < bestScore then bestP, bestScore = p, score end
				end
			end
		end
	end
	return bestP
end
local function nearEgg(m)
	local root = rootPart()
	return root and m and m.Parent and (root.Position - standPos(m)).Magnitude <= 18
end

-- the coins buying areas may use: everything but the hatch budget (when hatching is on)
local function zoneShare(currency)
	local c = coins(currency)
	return c - ((S.hatch and hatchBudget) or 0)
end

local lastZoneTry = 0
local function zoneStep()
	info.zoneBlock = nil
	local dir = nextZone()
	info.nextZone = dir
	if not dir then return false end
	local price = tonumber(V(M.Balancing.CalcGatePrice, dir)) or math.huge
	info.nextPrice = price
	if not S.zones then return false end
	if S.hatch and hatchBudget == nil then return false end -- the split isn't known yet (first second)
	local have = coins(dir.Currency)
	local wipe = M.Variables and M.Variables.WipeCoinsGateNumber
	if wipe and dir.ZoneNumber == wipe and have > price * 3 then
		-- this gate takes whatever you have above 3x its price: spend the rest on eggs first
		info.zoneBlock = "gate takes your extra coins: hatching first"
		hatchBudget = math.max(hatchBudget or 0, have - price * 3)
		return false
	end
	if zoneShare(dir.Currency) < price then return false end
	if V(M.ZoneCmds.HasCompletedNextZoneQuests) == false then info.zoneBlock = "the area's quests come first" return false end
	if flagOn("Zones_RequireRebirth") and M.RebirthCmds then
		local nr = V(M.RebirthCmds.GetNextRebirth)
		if type(nr) == "table" and nr.ZoneNumberRequired and nr.ZoneNumberRequired < dir.ZoneNumber then
			info.zoneBlock = ("needs rebirth %s first"):format(tostring(nr.RebirthNumber))
			return false
		end
	end
	if not flagOn("ZoneUnlocking") or os.clock() - lastZoneTry < 3 then return false end
	lastZoneTry = os.clock()
	local ok, bought, msg = invoke("Zones_RequestPurchase", dir._id)
	if ok and bought then
		stats.zones += 1
		farm.at = 0
		if Window then Window:Notify(("bought area %d: %s"):format(dir.ZoneNumber, dir._id), "ok", 4) end
		return true
	end
	info.zoneBlock = tostring(msg or (ok and "refused" or bought) or "refused")
	return false
end

local lastRebirthTry = 0
local function rebirthStep(d)
	if not (S.rebirth and M.RebirthCmds) then return end
	local nr = V(M.RebirthCmds.GetNextRebirth)
	info.nextRebirth = type(nr) == "table" and nr or nil
	if not info.nextRebirth or not nr.ZoneNumberRequired or highestOwnedNumber(d) < nr.ZoneNumberRequired then return end
	if os.clock() - lastRebirthTry < 15 then return end
	lastRebirthTry = os.clock()
	local ok, done, msg = timed(10, M.RebirthCmds.Rebirth, nr._id)
	if ok and done then
		stats.rebirths += 1
		farm.at = 0
		if Window then Window:Notify("rebirth " .. tostring(nr.RebirthNumber), "ok", 5) end
	else
		report("rebirth", msg or done)
	end
end

local lastEquip = 0
local function equipBest(force)
	if not (S.equipBest and M.PetCmds) then return end
	if V(M.PetCmds.IsAutoEquipEnabled) then return end -- the game does it already
	if not force and os.clock() - lastEquip < 600 then return end
	lastEquip = os.clock()
	G(M.PetCmds.EquipBest)
	stats.equips += 1
end

local function batchCost(egg)
	local amount = math.max(1, tonumber(V(M.EggCmds.GetMaxHatch)) or 1)
	return eggPrice(egg) * amount, amount
end

-- one trip to the egg: walk there, hatch with the game's auto hatch until the budget's spent, come back
local hatchHold = 0 -- os.clock() until which no new trip starts (after a refusal)
local function hatchTrip(egg)
	local m, folder = eggStand(egg)
	if not m then info.hatchBlock = "egg stand not loaded" hatchHold = os.clock() + 30 return end
	local spot = hatchSpot(m, folder)
	if not spot then info.hatchBlock = "no spot near the egg" hatchHold = os.clock() + 60 return end
	local cur = egg.currency
	activity = "walking to the " .. tostring(egg.name or egg._id)
	if not walkTo(spot, 2, 60) or not nearEgg(m) then
		info.hatchBlock = "couldn't reach the egg"
		hatchHold = os.clock() + 60
		return
	end
	-- a new egg stands green until you unlock it at the stand (one unlock opens every egg your areas reached);
	-- the game only offers hatching after that, so do the same
	if V(M.EggCmds.IsEggLocked, egg._id) == true and M.EggCmds.RequestUnlock then
		activity = "unlocking the " .. tostring(egg.name or egg._id)
		local ok, unlocked = timed(10, M.EggCmds.RequestUnlock, egg.name or egg._id)
		task.wait(3) -- the unlock animation
		E()
		if not (ok and unlocked) or V(M.EggCmds.IsEggLocked, egg._id) == true then
			info.hatchBlock = "couldn't unlock the egg"
			hatchHold = os.clock() + 120
			return
		end
	end
	local cost, amount = batchCost(egg)
	local function start()
		if not V(M.HatchingCmds.IsEnabled, AUTO_HATCH) then G(M.HatchingCmds.Enable, AUTO_HATCH) end
		G(M.HatchingCmds.SetupEgg, egg, amount)
		local ok, hatched, msg = timed(15, M.HatchingCmds.AttemptHatch)
		if not (ok and hatched) then info.hatchBlock = tostring(msg or hatched or "refused") end
		return ok and hatched
	end
	info.hatchBlock = nil
	local last = coins(cur)
	local lastSpend = os.clock()
	local fails = 0
	if not start() then fails += 1 end
	while alive and S.hatch and fails < 3 do
		activity = ("hatching %s x%d · %s budget left"):format(tostring(egg.name or egg._id), amount, short(hatchBudget))
		local c = coins(cur)
		if c < last then
			local spent = last - c
			hatchBudget = (hatchBudget or 0) - spent
			local n = math.floor(spent / math.max(1, eggPrice(egg)) + 0.5)
			stats.eggs += n
			stats.batches += math.max(1, math.floor(n / amount + 0.5))
			lastSpend = os.clock()
		end
		last = c
		if (hatchBudget or 0) < cost or c < cost then break end
		if not nearEgg(m) then info.hatchBlock = "moved away from the egg" break end
		-- the game keeps hatching on its own while auto hatch is on; if it stopped, start the next batch
		if not V(M.HatchingCmds.IsHatching) or os.clock() - lastSpend > 15 then
			if start() then lastSpend = os.clock() else fails += 1 task.wait(2) end
		end
		task.wait(0.5)
		E()
	end
	if fails >= 3 then hatchHold = os.clock() + 120 end
	if V(M.HatchingCmds.IsHatching) then G(M.HatchingCmds.StopHatching) end
	task.wait(1)
	equipBest(true)
end

---------------------------------------------------------------- rewards + items (no walking)

local lastGift, lastRank, lastStreak, lastItem = 0, 0, 0, 0
local rankTried = {}
local function rewardStep(d)
	if not S.rewards then return end
	-- playtime gifts (the gift button): each one once its wait is over
	if flagOn("FreeGifts") and os.clock() - lastGift > 2 then
		local gifts = {}
		for _, g in pairs(M.Directory.FreeGifts or {}) do
			if type(g) == "table" and g.Id then gifts[g.Id] = g end
		end
		local played = tonumber(d.FreeGiftsTime) or 0
		for id, g in pairs(gifts) do
			if played >= (tonumber(g.WaitTime) or math.huge) and not table.find(d.FreeGiftsRedeemed or {}, id) then
				lastGift = os.clock()
				local ok, got = invoke("Redeem Free Gift", id)
				if ok and got then stats.gifts += 1 end
				return
			end
		end
	end
	-- rank rewards you've earned the stars for (the rank-up itself is the server's)
	if M.RanksUtil and flagOn("RankRewards") and os.clock() - lastRank > 2 then
		local rankId = V(M.RanksUtil.RankIDFromNumber, d.Rank)
		local rank = rankId and M.Directory.Ranks and M.Directory.Ranks[rankId]
		if type(rank) == "table" and type(rank.Rewards) == "table" then
			local sum, stars = 0, tonumber(d.RankStars) or 0
			for i, r in ipairs(rank.Rewards) do
				sum += tonumber(r.StarsRequired) or 0
				local key = tostring(d.Rank) .. ":" .. i
				if sum <= stars and (d.RedeemedRankRewards or {})[tostring(i)] == nil and os.clock() - (rankTried[key] or -99) > 30 then
					lastRank, rankTried[key] = os.clock(), os.clock()
					fire("Ranks_ClaimReward", i)
					stats.rankRewards += 1
					return
				end
			end
		end
	end
	-- the daily login streak
	if M.LoginStreakCmds and os.clock() - lastStreak > 30 and V(M.LoginStreakCmds.GetStreak) and V(M.LoginStreakCmds.CanClaim) then
		lastStreak = os.clock()
		local ok, got = invoke("Login Streaks: Claim")
		if ok and got then stats.streaks += 1 end
	end
end

local potionTried = {} -- potion kind -> os.clock() of the last try (one that didn't start waits 5 minutes)
local tierAllowed = {} -- tier -> can you drink it (Potions Mastery gates the high tiers)
local function canDrink(tier)
	if tierAllowed[tier] == nil then
		-- the game's own check before its Consume button sends anything
		if M.MasteryCmds and M.MasteryCmds.CanUsePotion then
			local ok, can = G(M.MasteryCmds.CanUsePotion, tier)
			tierAllowed[tier] = ok and can == true
		else
			tierAllowed[tier] = tier <= 7 -- can't ask: stay with the tiers everyone may drink
		end
		task.delay(300, function() tierAllowed[tier] = nil end) -- mastery levels go up
	end
	return tierAllowed[tier]
end
local function itemStep(d)
	if os.clock() - lastItem < 2 then return end
	local inv = d.Inventory or {}
	-- potions: one of each kind running, the best tier you're allowed to drink (and allow in the slider)
	if S.potions and M.PotionCmds then
		local best = {}
		for uid, it in pairs(inv.Potion or {}) do
			local tier = tonumber(it.tn) or 1
			if it.id and tier <= S.potionMaxTier and (not best[it.id] or tier > best[it.id].tier) and canDrink(tier) then
				best[it.id] = {uid = uid, tier = tier}
			end
		end
		local active = d.Potions or {}
		for id, b in pairs(best) do
			local running = false
			for _, left in pairs(active[id] or {}) do
				if (tonumber(left) or 0) > 0 then running = true end
			end
			if not running and os.clock() - (potionTried[id] or -1e9) > 300 then
				lastItem, potionTried[id] = os.clock(), os.clock()
				G(M.PotionCmds.Consume, b.uid, 1)
				stats.potions += 1
				return
			end
		end
	end
	-- fruits: fill each fruit's queue (the game says how many more fit)
	if S.fruits and M.FruitCmds and flagOn("EatingFruits") then
		for uid in pairs(inv.Fruit or {}) do
			local n = tonumber(V(M.FruitCmds.GetMaxConsume, uid)) or 0
			if n > 0 then
				lastItem = os.clock()
				G(M.FruitCmds.Consume, uid, n)
				stats.fruits += n
				return
			end
		end
	end
end

---------------------------------------------------------------- rank quests

local GOAL = {} -- quest type number -> its name in the game's own list (BEST_COIN_JAR, USE_FLAG, ...)
do
	local Types = Library:FindFirstChild("Types")
	local QT = req(Types and Types:FindFirstChild("Quests"))
	local list = type(QT) == "table" and (QT.Goals or QT.GoalTypes or QT.Types) or nil
	if type(list) == "table" then
		for name, n in pairs(list) do
			if type(n) == "number" then GOAL[n] = name end
		end
	end
end

local function inDottedBox() return V(M.MapCmds and M.MapCmds.IsInDottedBox) == true end
local function invStack(d, cat, id)
	for uid, it in pairs(((d.Inventory or {})[cat]) or {}) do
		if it.id == id and (tonumber(it._am) or 1) > 0 then return uid, tonumber(it._am) or 1 end
	end
	return nil, 0
end

-- what each item's own Spawn button sends, after the same checks (in an area's play box, not in an instance)
local SPAWN = {
	coinJar = {{id = "Basic Coin Jar", remote = "CoinJar_Spawn", flag = "Item_CoinJar"},
		{id = "Giant Coin Jar", remote = "CoinJar_Spawn", flag = "Item_GiantCoinJar"}},
	comet = {{id = "Comet", remote = "Comet_Spawn"}},
	pinata = {{id = "Mini Pinata", remote = "MiniPinata_Consume"}},
	luckyBlock = {{id = "Mini Lucky Block", remote = "MiniLuckyBlock_Consume"}},
}
local QUEST_SPAWN = {
	BEST_COIN_JAR = "coinJar", COIN_JAR = "coinJar", RANDOM_COIN_JAR = "coinJar",
	BEST_COMET = "comet", COMET = "comet", RANDOM_COMET = "comet",
	BEST_PINATA = "pinata", PINATA = "pinata", RANDOM_PINATA = "pinata",
	BEST_LUCKYBLOCK = "luckyBlock", LUCKYBLOCK = "luckyBlock", RANDOM_LUCKYBLOCK = "luckyBlock",
}
-- quests the farming, hatching and claiming finish on their own
local QUEST_PASSIVE = {
	BREAKABLE = true, CURRENT_BREAKABLE = true, DIAMOND_BREAKABLE = true, CURRENCY = true, OBTAIN_CURRENCY = true,
	COLLECT_POTION = true, COLLECT_ENCHANT = true, COLLECT_FRUIT = true, COLLECT_LOOTBAG = true, FREE_GIFT = true,
	EGG = true, BEST_EGG = true, HATCH_RARE_PET = true, ZONE = true, GET_CRITICAL = true,
	MINI_CHEST = true, BEST_MINI_CHEST = true, RANDOM_MINI_CHEST = true,
	SUPERIOR_MINI_CHEST = true, BEST_SUPERIOR_MINI_CHEST = true, RANDOM_SUPERIOR_MINI_CHEST = true,
}
-- flags fine to use up for a quest (the hatching ones - rainbow, shiny - stay put)
local COMMON_FLAGS = {"Coins Flag", "Diamonds Flag", "Hasty Flag", "Magnet Flag", "Strength Flag"}

local function spawnItem(d, kind)
	if M.InstancingCmds and V(M.InstancingCmds.IsInInstance) then return false, "not here" end
	if not inDottedBox() then return false, "not in the area" end
	for _, s in ipairs(SPAWN[kind] or {}) do
		local uid = invStack(d, "Misc", s.id)
		if uid and (not s.flag or flagOn(s.flag)) then
			local ok, done, msg = invoke(s.remote, uid)
			if ok and done then return true end
			return false, tostring(msg or done or "refused")
		end
	end
	return false, "none in your inventory"
end

local function useFlag(d)
	local F = M.FlexibleFlagCmds
	if not (F and flagOn("Item_Flags") and inDottedBox()) then return false, "not in the area" end
	local best, bestN, bestUid
	for _, id in ipairs(COMMON_FLAGS) do
		local uid, n = invStack(d, "Misc", id)
		if uid and n > (bestN or 0) and (tonumber(V(F.GetMaxPlaceAutomaticContext, id)) or 0) > 0 then
			best, bestN, bestUid = id, n, uid
		end
	end
	if not best then return false, "no flag fits here right now" end
	local ok, done, msg = timed(10, F.Consume, best, bestUid, 1)
	if ok and done then return true end
	return false, tostring(msg or done or "refused")
end

local function drinkCheapPotion(d)
	if not M.PotionCmds then return false, "no potions" end
	local pick, pickTier
	for uid, it in pairs((d.Inventory or {}).Potion or {}) do
		local tier = tonumber(it.tn) or 1
		if (not pickTier or tier < pickTier) and canDrink(tier) then pick, pickTier = uid, tier end
	end
	if not pick then return false, "no potions you can drink" end
	G(M.PotionCmds.Consume, pick, 1)
	return true
end

-- the next area is nearly paid: a flag or quest item placed now would be left behind in a moment
local function aboutToMove()
	local nz, price = info.nextZone, info.nextPrice
	if not (S.zones and nz and price and price < math.huge) or info.zoneBlock then return false end
	return zoneShare(nz.Currency) >= price * 0.85
end

local questWait = {} -- quest uid -> {progress, untilAt}: one item at a time, the next once it's broken
local questNext = 0
local function questStep(d)
	if not S.rankQuests then info.quests = nil return end
	if os.clock() < questNext then return end
	questNext = os.clock() + 3
	-- the 'best area' quests count in your best area's play box: where the farming stands
	local inBest = farm.zone ~= nil and V(M.MapCmds and M.MapCmds.GetCurrentZone) == farm.zone and inDottedBox()
	local lines, acted = {}, false
	for _, g in pairs(d.Goals or {}) do
		local name = GOAL[tonumber(g.Type)] or ("TYPE_" .. tostring(g.Type))
		local need, have = tonumber(g.Amount) or 0, tonumber(g.Progress) or 0
		if have < need then
			local note
			local kind = QUEST_SPAWN[name]
			if kind then
				local w = questWait[g.UID]
				if w and have > w.progress then w = nil questWait[g.UID] = nil end -- that one broke
				if not inBest then
					note = "waits for your best area"
				elseif aboutToMove() then
					note = "waits: the next area is nearly paid"
				elseif w and os.clock() < w.untilAt then
					note = "your pets are on it"
				elseif acted then
					note = "next"
				else
					local done, why = spawnItem(d, kind)
					acted = true
					if done then
						stats.questItems += 1
						questWait[g.UID] = {progress = have, untilAt = os.clock() + 45}
						note = "spawned one"
					else
						note = why
					end
				end
			elseif name == "USE_FLAG" then
				if acted then note = "next" else
					local done, why = useFlag(d)
					acted = true
					note = done and "used one" or why
					if done then stats.questItems += 1 end
				end
			elseif name == "USE_POTION" then
				if acted then note = "next" else
					local done, why = drinkCheapPotion(d)
					acted = true
					note = done and "drank one" or why
					if done then stats.potions += 1 end
				end
			elseif name == "USE_FRUIT" and S.fruits then
				note = "the fruit queue does it"
			elseif QUEST_PASSIVE[name] then
				note = "happens on its own"
			else
				note = "not automated yet"
			end
			table.insert(lines, ("%s %s/%s · %s"):format(name:lower():gsub("_", " "), short(have), short(need), tostring(note)))
		end
	end
	info.quests = lines
end

---------------------------------------------------------------- magnet flags: orbs without walking

-- the game's orb code pulls every orb within 150 studs of a Magnet Flag into the flag and counts it as
-- collected, so one flag in the middle of the area collects the whole area. 5 minutes each; one at a time
-- (a flag stays in its area, so stacking them would waste the rest once a new area gets bought)
local MAGNET = "Magnet Flag"
local lastMagnet = 0
local function magnetLeft(pos)
	local F = M.FlexibleFlagCmds
	if not (F and F.SpatialQuery) then return 0 end
	local f = V(F.SpatialQuery, pos)
	if type(f) ~= "table" then return 0 end
	if f.FlagId ~= MAGNET then return -1 end -- another kind of flag holds this area
	return (tonumber(f.EndTime) or 0) - workspace:GetServerTimeNow()
end
-- true while a magnet covers the farm spot (placing the next one in its last seconds)
local function keepMagnet(d)
	if not (S.magnet and farm.spot and M.FlexibleFlagCmds) then return false end
	local left = magnetLeft(farm.spot)
	info.magnetLeft = left
	if left > 15 then return true end
	if left < 0 then return false end
	if os.clock() - lastMagnet < 8 or aboutToMove() then return left > 0 end
	local uid, n = invStack(d, "Misc", MAGNET)
	info.magnets = n
	if not uid then return left > 0 end
	-- what the flag's own Place button checks first
	if not (flagOn("Item_Flags") and inDottedBox()) then return left > 0 end
	if (tonumber(V(M.FlexibleFlagCmds.GetMaxPlaceAutomaticContext, MAGNET)) or 0) <= 0 then return left > 0 end
	lastMagnet = os.clock()
	local ok, done = timed(10, M.FlexibleFlagCmds.Consume, MAGNET, uid, 1)
	if ok and done then
		stats.magnets += 1
		info.magnets = n - 1
		return true
	end
	return left > 0
end

---------------------------------------------------------------- instant orbs (the Super Magnet way)

-- The game's orb code has a Super Magnet mode (the Super Magnet enchant, or a flag the server sets on an
-- orb): such an orb flies to you from any distance, and one more than 150 studs out is collected on the
-- spot. Marking every new orb that way has the game's own code pick everything up right after it spawns -
-- no walking, no flags, and the same "Orbs: Collect" a Super Magnet player sends. You don't own the
-- enchant though, so a server that checks for it would notice: that's why it's off by default.
local instant = {pc = nil, up = nil, triedAt = -1e9}
local function liveOrbs()
	-- OrbCmds keeps its live orbs in an upvalue of ProcessCreate (re-read every time: "Orbs: Clear" swaps it)
	if not instant.pc and os.clock() - instant.triedAt > 30 then
		instant.triedAt = os.clock()
		for _, f in ipairs(getgc(false)) do
			if type(f) == "function" and islclosure(f) and debug.info(f, "n") == "ProcessCreate"
				and tostring(debug.info(f, "s")):find("OrbCmds") then
				instant.pc = f
				break
			end
		end
	end
	local pc = instant.pc
	if not pc then return nil end
	if instant.up then
		local ok, t = pcall(debug.getupvalue, pc, instant.up)
		if ok and type(t) == "table" then return t end
	end
	local ok, ups = pcall(debug.getupvalues, pc)
	if not ok or type(ups) ~= "table" then return nil end
	for i, v in pairs(ups) do
		if type(v) == "table" then
			local _, s = next(v)
			if type(s) == "table" and rawget(s, "_part") ~= nil and rawget(s, "_pickupDelay") ~= nil then
				instant.up = i
				return v
			end
		end
	end
	return nil
end
local function markOrbs()
	local t = liveOrbs()
	if not t then return 0 end
	local n = 0
	for _, o in pairs(t) do
		if type(o) == "table" and not o._superMagnet and not o._collected then
			o._superMagnet = true
			n += 1
		end
	end
	return n
end

---------------------------------------------------------------- upgrade machines

-- The game's upgrade machines combine stacks into the next tier for diamonds: potions/enchants take a
-- fixed number per tier (less with Potions/Enchants "Better Crafting" mastery), fruits combine into
-- Rainbow fruits. The singular machine calls below are the same ones its buttons send. Your
-- Supercomputer Radio lets you use the machines from anywhere; without it, this walks to the machine
-- (within the game's 80-stud range) first. Equipped enchants are never consumed.
local lastMachines = 0
local dirCache = {}
local function dirMaxTier(cat, id, fallback)
	local key = cat .. "/" .. tostring(id)
	if dirCache[key] == nil then
		local v = fallback
		local ok, dir = pcall(function() return M.Directory[cat][id] end)
		E()
		if ok and type(dir) == "table" then
			if dir.PreventUpgrade then v = 0 elseif tonumber(dir.MaxTier) then v = tonumber(dir.MaxTier) end
		end
		dirCache[key] = v
	end
	return dirCache[key]
end
local function perTier(fnName, tier)
	return tonumber(V(M.Balancing and M.Balancing[fnName], tier))
end
local function upgradeCost(kind, resultTier)
	local fn = kind == "potion" and "CalcPotionUpgradeCost" or "CalcEnchantUpgradeCost"
	return tonumber(V(M.Balancing and M.Balancing[fn], math.min(resultTier, 9))) or math.huge
end
local function diamonds() return coins("Diamonds") end
local function fruitsPerRainbow()
	local per = tonumber(M.Balancing and M.Balancing.Constants and M.Balancing.Constants.FruitsPerRainbowFruit) or 12
	local perk = tonumber(V(M.MasteryCmds and M.MasteryCmds.GetPerkPower, "Fruit", "LessFruitRequired")) or 0
	return math.max(1, per - perk)
end
local function invStacks(d, cat)
	local t = {}
	for uid, it in pairs(((d.Inventory or {})[cat]) or {}) do
		if it.id then table.insert(t, {uid = uid, id = it.id, tier = tonumber(it.tn) or 1, amount = tonumber(it._am) or 1}) end
	end
	table.sort(t, function(a, b)
		if a.tier ~= b.tier then return a.tier < b.tier end
		return a.amount > b.amount
	end)
	return t
end
local function equippedSet(d)
	local s = {}
	for _, uid in pairs(d.EquippedEnchants or {}) do s[uid] = true end
	return s
end
local function machineNear(name)
	local MC = M.MachineCmds
	if not MC then return false end
	if V(MC.CanUse, name) == true then return true end -- close enough, or the radio
	local entry = V(MC.GetClosestMachine, name)
	if type(entry) ~= "table" then entry = V(MC.GetClosestMachine, "SuperMachine") end
	local target
	local ok, t = pcall(function()
		local e = entry
		if type(e) ~= "table" then return nil end
		if e.InteractPart then return e.InteractPart.Position end
		if e.Pad and e.Pad.pad then return e.Pad.pad:GetPivot().Position end
		if e.Position then return e.Position end
		if e.Model then return e.Model:GetPivot().Position end
		return nil
	end)
	E()
	target = ok and t or nil
	if not target then return false end
	activity = "walking to the upgrade machine"
	walkTo((groundAt(target) or target) + Vector3.new(0, 3, 0), 12, 45)
	return V(MC.CanUse, name) == true
end

local function craftableNow(d)
	for _, s in ipairs(invStacks(d, "Potion")) do
		local req = perTier("CalcPotionsPerTierRequired", s.tier)
		if req and s.tier < dirMaxTier("Potions", s.id, 11) and s.amount >= req then return "potions" end
	end
	if flagOn("UpgradeEnchants") then
		local eq = equippedSet(d)
		for _, s in ipairs(invStacks(d, "Enchant")) do
			local req = perTier("CalcEnchantsPerTierRequired", s.tier)
			if req and not eq[s.uid] and s.tier < dirMaxTier("Enchants", s.id, 10) and s.amount >= req then return "enchants" end
		end
	end
	local total = 0
	for _, it in pairs((d.Inventory or {}).Fruit or {}) do
		if it.id ~= "Rainbow" then total += tonumber(it._am) or 0 end
	end
	if total >= fruitsPerRainbow() then return "fruits" end
	return nil
end

local function craftKind(kind)
	local cat = kind == "potion" and "Potion" or "Enchant"
	local dirCat = kind == "potion" and "Potions" or "Enchants"
	local reqFn = kind == "potion" and "CalcPotionsPerTierRequired" or "CalcEnchantsPerTierRequired"
	local remote = kind == "potion" and "UpgradePotionsMachine_Activate" or "UpgradeEnchantsMachine_Activate"
	local machine = kind == "potion" and "UpgradePotionsMachine" or "UpgradeEnchantsMachine"
	if kind == "enchant" and not flagOn("UpgradeEnchants") then
		info.machineNote = "enchant machine is off right now"
		return 0
	end
	local made, near, failed = 0, false, {}
	for _ = 1, 80 do
		if not alive or not S.machines then break end
		local d = save()
		if not d then break end
		local equipped = kind == "enchant" and equippedSet(d) or {}
		local cand, candReq
		for _, s in ipairs(invStacks(d, cat)) do
			local req = perTier(reqFn, s.tier)
			if req and not failed[s.id .. ":" .. s.tier] and not equipped[s.uid]
				and s.tier < dirMaxTier(dirCat, s.id, kind == "potion" and 11 or 10) and s.amount >= req then
				cand, candReq = s, req
				break
			end
		end
		if not cand then break end
		if diamonds() - S.machineReserve < upgradeCost(kind, cand.tier + 1) then break end -- keep the reserve
		if not near then
			near = machineNear(machine)
			if not near then info.machineNote = "couldn't reach the " .. kind .. " machine" break end
		end
		local crafts = math.floor(cand.amount / candReq)
		local per = upgradeCost(kind, cand.tier + 1)
		local budget = diamonds() - S.machineReserve
		if per > 0 and budget < per * crafts then crafts = math.floor(budget / per) end
		if crafts <= 0 then break end -- lowest tier first: higher ones cost the same or more
		activity = ("upgrading %s tier %d → %d (x%d)"):format(cand.id, cand.tier, cand.tier + 1, crafts)
		local consumed = 0
		for attempt = 1, 3 do
			local okF, done, msg = invoke(remote, cand.uid, crafts)
			if not (okF and done ~= false) then info.machineNote = tostring(msg or done) end
			local t0 = os.clock()
			while os.clock() - t0 < 2 do -- the server updates your save a moment later
				local d2 = save()
				local after = d2 and d2.Inventory[cat] and d2.Inventory[cat][cand.uid]
				consumed = cand.amount - ((after and tonumber(after._am)) or 0)
				if consumed > 0 then break end
				task.wait(0.25)
			end
			if consumed > 0 then break end
			task.wait(1.2) -- the machine needs a moment between crafts; a refusal isn't final
		end
		if consumed > 0 then
			local n = math.max(1, math.floor(consumed / candReq))
			made += n
			stats.machines += n
		else
			failed[cand.id .. ":" .. cand.tier] = true
		end
	end
	return made
end

local function craftFruits()
	if not S.machines then return 0 end
	if not flagOn("UpgradeFruitsMachine") then
		info.machineNote = "fruit machine is off right now"
		return 0
	end
	local d = save()
	if not d then return 0 end
	local per = fruitsPerRainbow()
	local sel, total = {}, 0
	for uid, it in pairs((d.Inventory or {}).Fruit or {}) do
		if it.id ~= "Rainbow" then
			local a = tonumber(it._am) or 0
			if a > 0 then sel[uid] = a total += a end
		end
	end
	local crafts = math.floor(total / per)
	if crafts <= 0 then return 0 end
	local dia = diamonds() - S.machineReserve
	if dia < crafts * 10 then crafts = math.floor(dia / 10) end -- CalcFruitUpgradeCost is 10 per Rainbow fruit
	if crafts <= 0 then return 0 end
	if total > crafts * per then -- take only what the affordable batch needs
		local left, trimmed = crafts * per, {}
		for uid, a in pairs(sel) do
			if left > 0 then trimmed[uid] = math.min(a, left) left -= trimmed[uid] end
		end
		sel = trimmed
	end
	if not machineNear("UpgradeFruitsMachine") then
		info.machineNote = "couldn't reach the fruit machine"
		return 0
	end
	activity = ("combining fruits into %d Rainbow fruits"):format(crafts)
	local okF, done = invoke("UpgradeFruitsMachine_Activate", sel)
	task.wait(0.8)
	if okF and done ~= false then
		stats.machines += crafts
		return crafts
	end
	info.machineNote = "the fruit machine refused"
	return 0
end

local function machinesTrip()
	info.machineNote = nil
	local parts = {}
	local n = craftKind("potion")
	if n > 0 then table.insert(parts, "potions +" .. n) end
	n = craftKind("enchant")
	if n > 0 then table.insert(parts, "enchants +" .. n) end
	n = craftFruits()
	if n > 0 then table.insert(parts, "rainbow fruits +" .. n) end
	info.machines = #parts > 0 and table.concat(parts, " · ") or nil
	if Window and #parts > 0 then Window:Notify("upgraded: " .. table.concat(parts, ", "), "ok", 4) end
end

---------------------------------------------------------------- income (what the hatch budget grows by)

local income = {last = nil, currency = nil, rate = 0}
local function trackIncome(d)
	local z = bestZone(d)
	local cur = z and z.Currency
	if not cur then return end
	local c = coins(cur)
	if hatchBudget == nil or income.currency ~= cur then
		-- the first reading in this world: this share of what you have
		hatchBudget = c * S.hatchShare / 100
		income.last, income.currency = c, cur
		return
	end
	local delta = c - income.last
	if delta > 0 then
		hatchBudget += delta * S.hatchShare / 100
		income.rate = income.rate * 0.9 + delta * 0.1
	else
		income.rate = income.rate * 0.9
	end
	hatchBudget = math.clamp(hatchBudget, 0, c)
	income.last = c
	info.currency, info.coins = cur, c
end

---------------------------------------------------------------- the brain: one thing at a time

local lastSweep = 0
local function pausedReason()
	if M.InstancingCmds and V(M.InstancingCmds.IsInInstance) then return "inside an instance (back in the world it goes on)" end
	if M.TradingPlazaCmds and V(M.TradingPlazaCmds.IsOnTradingPlaza) then return "on the trading plaza" end
	if not rootPart() then return "waiting for your character" end
	return nil
end

local function brainStep()
	local why = pausedReason()
	if why then activity = "paused: " .. why return end
	local d = save()
	if not d then activity = "waiting for your save" return end
	-- (buying areas and rebirths run in the chores loop: they need no walking, so no walk holds them up)
	-- hatching: once the budget covers a couple of full hatches of your best egg
	local egg = bestEgg()
	info.egg = egg
	if egg then info.batchCost = batchCost(egg) end
	if S.hatch and egg and os.clock() > hatchHold and hatchBudget and info.batchCost
		and hatchBudget >= info.batchCost * 2 and coins(egg.currency) >= info.batchCost then
		hatchTrip(egg)
		return
	end
	-- upgrade machines: combine duplicates up when there's something to combine (at most every 2 minutes;
	-- with the radio it needs no walking, otherwise it walks to the machine and back via the farm below)
	if S.machines and os.clock() - lastMachines > 120 and craftableNow(d) then
		lastMachines = os.clock()
		machinesTrip()
		return
	end
	-- farming: stand in your best area
	if not S.bestArea then activity = "farming where you stand" return end
	local z = refreshFarm(d)
	if not (z and farm.spot) then activity = "no area to farm in this world" return end
	local root = rootPart()
	local dist = flat(farm.spot - root.Position).Magnitude
	local target = farm.zone
	local function moved() return farm.zone ~= target or farm.at == 0 end -- a new area got bought meanwhile
	if dist > 300 then
		activity = "teleporting to " .. z._id
		if not zoneTeleport(z._id) then walkTo(farm.spot, 6, 30, moved) end
		farm.at = 0 -- choose the area box again once it's loaded
		return
	end
	root = rootPart()
	if root and flat(farm.spot - root.Position).Magnitude > 10 then
		activity = "walking to " .. z._id
		walkTo(farm.spot, 5, 40, moved)
		return
	end
	activity = "farming " .. z._id
	if os.clock() - lastSweep > 4 and not S.instantOrbs then -- (instant_orbs picks them all up already)
		lastSweep = os.clock()
		-- orbs: a Magnet Flag collects the whole area by itself; walking over is the fallback (no flags
		-- left, or another kind of flag holds the area)
		local magnetUp = keepMagnet(d)
		local range, super = pickupRange()
		if S.collect and not magnetUp and not super and #strayOrbs(farm.part, range) > 0 then sweep(range) end
	end
end

local function choresStep()
	local okRng, errRng = pcall(christmasRngStep)
	if not okRng then report("Christmas RNG", errRng) end
	if pausedReason() then return end
	local d = save()
	if not d then return end
	autoFarmStep()
	trackIncome(d)
	zoneStep()
	rebirthStep(d)
	rewardStep(d)
	itemStep(d)
	questStep(d)
	equipBest(false)
end

---------------------------------------------------------------- UI

Window = Phosphor:CreateWindow({
	Name = "ps99_hub",
	ConfigName = "ps99hub", -- workspace/phosphor/ps99hub_<slot>.json
	-- what auto_reload runs after a teleport (world changes are teleports too): the latest version from
	-- GitHub (?t= skips GitHub's 5-minute cache)
	Reload = 'loadstring(game:HttpGet("https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/main/games/PetSimulator99.lua?t=" .. os.time()))()',
	HideKey = Enum.KeyCode.RightShift,
	Width = 470,
	Height = 500,
})
getgenv().__ps99hub = {} -- the controls (also the debug handle)
local H = getgenv().__ps99hub
local UI = {}

do
	local Farm = Window:Tab("farm")
	Farm:Section("farming")
	H.bestArea = Farm:Toggle({Name = "best_area", Desc = "stands in your best area (your pets farm it)", Default = true, Callback = function(on) S.bestArea = on end})
	H.autoFarm = Farm:Toggle({Name = "game_auto_farm", Desc = "uses the current build's own AutoFarm command when free", Default = true, Callback = function(on)
		S.autoFarm = on
		if not on and M.AutoFarmCmds and V(M.AutoFarmCmds.IsEnabled) == true then G(M.AutoFarmCmds.Disable) end
	end})
	H.instantOrbs = Farm:Toggle({Name = "instant_orbs", Desc = "picks up every orb as it spawns (Super Magnet style, riskier)", Default = false, Callback = function(on) S.instantOrbs = on end})
	H.magnet = Farm:Toggle({Name = "magnet_flags", Desc = "keeps a Magnet Flag up: it collects every orb", Default = true, Callback = function(on) S.magnet = on end})
	H.collect = Farm:Toggle({Name = "collect_orbs", Desc = "walks to orbs out of reach (when no magnet is up)", Default = true, Callback = function(on) S.collect = on end})
	Farm:Section("progress")
	H.zones = Farm:Toggle({Name = "buy_areas", Desc = "buys the next area with its share of your coins", Default = true, Callback = function(on) S.zones = on end})
	H.rebirth = Farm:Toggle({Name = "auto_rebirth", Desc = "rebirths when the game offers one", Default = true, Callback = function(on) S.rebirth = on end})
	Farm:Section("live")
	UI.status = Farm:Label("status: -")
	UI.coins = Farm:Label("coins: -")
	UI.area = Farm:Label("area: -")
	UI.orbs = Farm:Label("orbs: -")
	UI.session = Farm:Label("session: -")
end

do
	local Teleports = Window:Tab("teleport")
	Teleports:Section("worlds (game teleport)")
	local worldNames = {"main_world", "tech_world", "trading_world", "doodle_world"}
	for i, name in ipairs(worldNames) do
		local worldNumber = i
		Teleports:Button({Name = "teleport_" .. name, Desc = "uses TeleportMapCmds.TeleportWorlds(" .. tostring(worldNumber) .. ")", Callback = function()
			local T = M.TeleportMapCmds
			if T and type(T.TeleportWorlds) == "function" then
				G(T.TeleportWorlds, worldNumber)
			end
		end})
	end
	Teleports:Label("Area and machine teleports use the game's current teleport map and unlock checks.")
end

do
	local Hatch = Window:Tab("hatch")
	Hatch:Section("eggs (the game's own auto hatch)")
	H.hatch = Hatch:Toggle({Name = "auto_hatch", Desc = "hatches your best egg, then walks back", Default = true, Callback = function(on) S.hatch = on end})
	Hatch:Slider({Name = "hatch_share", Desc = "% of your coins + income eggs may use", Min = 5, Max = 95, Step = 5, Default = 50,
		Callback = function(v)
			if hatchBudget and income.last and v ~= S.hatchShare then hatchBudget = income.last * v / 100 end -- a new split, from now on
			S.hatchShare = v
		end})
	H.equipBest = Hatch:Toggle({Name = "equip_best", Desc = "equips your best pets after hatching", Default = true, Callback = function(on) S.equipBest = on end})
	Hatch:Section("live")
	UI.egg = Hatch:Label("egg: -")
	UI.hatch = Hatch:Label("hatched: -")
end

do
	local RNG = Window:Tab("rng_event")
	RNG:Section("Christmas RNG (current event)")
	H.rngRoll = RNG:Toggle({Name = "auto_roll", Desc = "calls the current Christmas RNG egg roll with hidden results", Default = true, Callback = function(on)
		S.rngRoll = on
		if not on and M.RngEggCmds then G(M.RngEggCmds.SetHiddenRolls, false) end
	end})
	H.rngDice = RNG:Toggle({Name = "auto_dice", Desc = "enables the event's own Dice Merchant auto-buy after its tree node is unlocked", Default = true, Callback = function(on) S.rngDice = on end})
	H.rngCraft = RNG:Toggle({Name = "craft_dice", Desc = "crafts every available standard dice recipe through LuckyDiceCmds", Default = true, Callback = function(on) S.rngCraft = on end})
	H.rngTree = RNG:Toggle({Name = "buy_tree_upgrades", Desc = "drains all currently affordable Christmas RNG tree upgrades", Default = true, Callback = function(on) S.rngTree = on end})
	H.rngZones = RNG:Toggle({Name = "buy_event_zones", Desc = "buys the next Christmas RNG area through InstanceZones_RequestPurchase", Default = true, Callback = function(on) S.rngZones = on end})
	H.rngElf = RNG:Toggle({Name = "find_secret_elf", Desc = "acknowledges the current secret elf through the live WG_Ack action", Default = true, Callback = function(on) S.rngElf = on end})
	RNG:Section("live")
	UI.rng = RNG:Label("rng: -")
	UI.rngTree = RNG:Label("tree: -")
	UI.rngDetails = RNG:Label("event details: -")
	RNG:Label("Stations, bells, weather, chests, elf, pet merchant and pass use the event's own UI/state; no stale remotes are forced.")
end

-- afk mode: while you're tabbed out (or always), no 3D rendering and 15 fps, so Roblox barely uses your PC;
-- back in the window, both come back as they were (your own fps cap included)
local afk = {applied = false, cap = nil}
local function robloxFocused()
	for _, f in ipairs({isrbxactive, iswindowactive}) do
		if type(f) == "function" then
			local ok, v = pcall(f)
			if ok and type(v) == "boolean" then return v end
		end
	end
	return true -- can't tell: treat it as focused
end
-- with 3D off Roblox shows an empty white screen, which looks like a crash: cover it with a dark screen
-- that says what's going on
local function afkScreen(show)
	if show and not (afk.gui and afk.gui.Parent) then
		local gui = Instance.new("ScreenGui")
		gui.Name = "ps99_hub_afk"
		gui.IgnoreGuiInset = true
		gui.DisplayOrder = 1e6
		gui.ResetOnSpawn = false
		local bg = Instance.new("Frame")
		bg.Size = UDim2.fromScale(1, 1)
		bg.BackgroundColor3 = Color3.fromRGB(12, 14, 18)
		bg.BorderSizePixel = 0
		bg.Parent = gui
		local text = Instance.new("TextLabel")
		text.Size = UDim2.fromScale(1, 1)
		text.BackgroundTransparency = 1
		text.Font = Enum.Font.Code
		text.TextSize = 20
		text.TextColor3 = Color3.fromRGB(140, 220, 160)
		text.Text = "ps99_hub · afk mode\n\nthe game keeps farming - only the picture is paused to save your PC\nclick into this window to see it again (or switch afk_mode off in the items tab)"
		text.Parent = bg
		local ok = pcall(function() gui.Parent = (gethui and gethui()) or game:GetService("CoreGui") end)
		if not ok then gui.Parent = LocalPlayer:WaitForChild("PlayerGui") end
		afk.gui = gui
	elseif not show and afk.gui then
		afk.gui:Destroy()
		afk.gui = nil
	end
end
local function applyAfk()
	local want = alive and S.afkMode and (S.afkAlways or not robloxFocused()) or false
	if want == afk.applied then return end
	afk.applied = want
	afkScreen(want)
	pcall(function() RunService:Set3dRenderingEnabled(not want) end)
	if type(setfpscap) == "function" then
		if want then
			afk.cap = afk.cap or (type(getfpscap) == "function" and tonumber(getfpscap())) or 60
			pcall(setfpscap, 15)
		elseif afk.cap then
			pcall(setfpscap, afk.cap)
			afk.cap = nil
		end
	end
end

do
	local Quests = Window:Tab("quests")
	Quests:Section("rank quests")
	H.rankQuests = Quests:Toggle({Name = "rank_quests", Desc = "spawns coin jars, comets... + uses flags, potions for them", Default = true,
		Callback = function(on) S.rankQuests = on end})
	UI.rank = Quests:Label("rank: -")
	UI.quest = {}
	for i = 1, 5 do UI.quest[i] = Quests:Label("") end
	Quests:Section("slots (the next ones come with rank-ups)")
	UI.slots = Quests:Label("slots: -")
end

local afkConn
local function setAntiAfk(on)
	if afkConn then afkConn:Disconnect() afkConn = nil end
	if on then
		afkConn = LocalPlayer.Idled:Connect(function()
			VirtualUser:CaptureController()
			VirtualUser:ClickButton2(Vector2.new())
		end)
	end
end

do
	local Items = Window:Tab("items")
	Items:Section("boosts from your inventory")
	H.potions = Items:Toggle({Name = "potions", Desc = "keeps one potion of each kind running", Default = true, Callback = function(on) S.potions = on end})
	Items:Slider({Name = "potion_max_tier", Desc = "never uses potions above this tier", Min = 1, Max = 10, Step = 1, Default = 10, Callback = function(v) S.potionMaxTier = v end})
	H.fruits = Items:Toggle({Name = "fruits", Desc = "keeps every fruit's queue full", Default = true, Callback = function(on) S.fruits = on end})
	Items:Section("upgrade machines")
	H.machines = Items:Toggle({Name = "upgrade_machines", Desc = "combines potions, enchants, fruits up (diamonds)", Default = true,
		Callback = function(on) S.machines = on end})
	Items:Slider({Name = "machine_diamond_reserve", Desc = "diamonds upgrades must always keep", Min = 0, Max = 500000, Step = 5000, Default = 50000,
		Callback = function(v) S.machineReserve = v end})
	UI.machines = Items:Label("machines: -")
	Items:Section("rewards")
	H.rewards = Items:Toggle({Name = "claim_rewards", Desc = "free gifts, rank rewards, login streak", Default = true, Callback = function(on) S.rewards = on end})
	Items:Section("afk")
	H.afk = Items:Toggle({Name = "anti_afk", Desc = "no idle kick", Default = true, Callback = setAntiAfk})
	H.afkMode = Items:Toggle({Name = "afk_mode", Desc = "no 3D + 15 fps while you're tabbed out", Default = true,
		Callback = function(on) S.afkMode = on applyAfk() end})
	H.afkAlways = Items:Toggle({Name = "afk_always", Desc = "...also while you're in the window (blank screen)", Default = false,
		Callback = function(on) S.afkAlways = on applyAfk() end})
	Items:Section("live")
	UI.items = Items:Label("items: -")
end
setAntiAfk(true)

-- debug helpers (getgenv().__ps99hub)
H.stats, H.S, H.info, H.farm = stats, S, info, farm
function H.debug()
	local range, super = pickupRange()
	return {
		activity = activity, world = worldNumber(), zone = farm.zone, budget = hatchBudget, rate = income.rate,
		next = info.nextZone and info.nextZone._id, nextPrice = info.nextPrice, zoneBlock = info.zoneBlock,
		egg = info.egg and info.egg._id, batchCost = info.batchCost, hatchBlock = info.hatchBlock,
		range = range, super = super, stray = farm.part and #strayOrbs(farm.part, range) or -1,
		magnetLeft = info.magnetLeft, magnets = info.magnets, quests = info.quests, afk = afk.applied,
		machines = info.machines, machineNote = info.machineNote,
		autoFarm = info.autoFarm,
	}
end

local function infoStep()
	applyAfk()
	local cur = info.currency
	local c = info.coins or 0
	UI.status.Text = "status: " .. activity
	UI.coins.Text = ("coins: %s %s · ~+%s/s"):format(short(c), tostring(cur or "?"), short(income.rate))
	local nz = info.nextZone
	local z = farm.zone and M.Directory.Zones[farm.zone]
	UI.area.Text = ("area: %s%s · next: %s"):format(z and (z.ZoneNumber .. " ") or "", tostring(farm.zone or "-"),
		nz and ("%s for %s%s"):format(nz._id, short(info.nextPrice), info.zoneBlock and (" (" .. info.zoneBlock .. ")") or "") or "none in this world")
	local ml = info.magnetLeft
	UI.orbs.Text = S.instantOrbs and ("orbs: instant · %d picked up as they spawned"):format(stats.instantOrbs) or ("orbs: %s · %d magnets placed%s · %d walks"):format(
		not S.magnet and "magnet_flags off"
			or (ml and ml > 0) and ("magnet up, %d:%02d left"):format(math.floor(ml / 60), math.floor(ml % 60))
			or (ml and ml < 0) and "another flag holds this area"
			or (info.magnets == 0) and "no Magnet Flags left"
			or "no magnet up yet",
		stats.magnets, info.magnets and (" (" .. info.magnets .. " left)") or "", stats.sweeps)
	UI.session.Text = ("session: %d areas · %d rebirths · %d gifts · %d rank rewards"):format(
		stats.zones, stats.rebirths, stats.gifts, stats.rankRewards)
	local egg = info.egg
	UI.egg.Text = egg and ("egg: %s · %s a hatch · budget %s%s"):format(tostring(egg.name or egg._id), short(info.batchCost),
		short(hatchBudget), info.hatchBlock and (" (" .. info.hatchBlock .. ")") or "") or "egg: none in this world"
	UI.hatch.Text = ("hatched: %d eggs in %d hatches · equip best x%d"):format(stats.eggs, stats.batches, stats.equips)
	UI.items.Text = ("items: %d potions · %d fruits used · %d login streaks"):format(stats.potions, stats.fruits, stats.streaks)
	UI.machines.Text = ("machines: %d upgrades crafted%s%s"):format(stats.machines,
		info.machines and (" · " .. info.machines) or "", info.machineNote and (" (" .. info.machineNote .. ")") or "")
	local d = save()
	if d then
		local need
		local rankId = M.RanksUtil and V(M.RanksUtil.RankIDFromNumber, d.Rank)
		if rankId then need = tonumber(V(M.RanksUtil.GetTotalStarsRequired, rankId)) end
		UI.rank.Text = ("rank: %s · %s%s stars · %d quest items used"):format(tostring(d.Rank), tostring(d.RankStars),
			need and ("/" .. need) or "", stats.questItems)
		local maxPet = M.RankCmds and tonumber(V(M.RankCmds.GetMaxPurchasableEquipSlots))
		local maxEgg = M.RankCmds and tonumber(V(M.RankCmds.GetMaxPurchasableEggSlots))
		UI.slots.Text = ("slots: pets %s/%s · eggs %s/%s bought (of what your rank allows)"):format(tostring(d.PetSlotsPurchased),
			tostring(maxPet or "?"), tostring(d.EggSlotsPurchased), tostring(maxEgg or "?"))
	end
	UI.rng.Text = "rng: " .. tostring(info.rng or "loading")
	local rd = d and d.ChristmasRng
	UI.rngTree.Text = ("tree: %s upgrades · %s%% unlocked · crafts %d · zones %d · elves %d"):format(stats.rngTree,
		rd and M.ChristmasRngTreeCmds and short(V(M.ChristmasRngTreeCmds.GetUnlockedPercent)) or "?", stats.rngCrafts, stats.rngZones, stats.rngElf)
	UI.rngDetails.Text = "event details: " .. tostring(info.rngDetails or "loading")
	local q = info.quests or {}
	for i = 1, #UI.quest do
		UI.quest[i].Text = q[i] and ("  " .. q[i]) or (i == 1 and (S.rankQuests and "  (reading your quests)" or "  rank_quests is off") or "")
	end
	Window:SetStatus(("%s %s · %s"):format(short(c), tostring(cur or ""), tostring(farm.zone or "-")))
end

-- the loops wait a moment first: the library applies your saved settings right after the window is
-- built, and acting before that means acting on the defaults
local SETTINGS_SETTLE = 0.5
task.spawn(function()
	task.wait(SETTINGS_SETTLE)
	while alive do
		E()
		local ok, err = pcall(brainStep)
		if not ok then report("brain", err) task.wait(1) end
		task.wait(0.2)
	end
end)
task.spawn(function()
	task.wait(SETTINGS_SETTLE)
	while alive do
		E()
		local ok, err = pcall(choresStep)
		if not ok then report("chores", err) end
		task.wait(1)
	end
end)
Window:Track(RunService.Heartbeat:Connect(function()
	E()
	local now = os.clock()
	if S.instantOrbs and now - (H._orbs or 0) >= 0.05 then -- new orbs: marked within a frame or so of spawning
		H._orbs = now
		local ok, n = pcall(markOrbs)
		if ok then stats.instantOrbs += n else report("instant orbs", n) end
	end
	if now - (H._info or 0) >= 0.5 then
		H._info = now
		local ok, err = pcall(infoStep)
		if not ok then report("info", err) end
	end
end))

Window:Track(LocalPlayer.CharacterAdded:Connect(function()
	activity = "respawned"
	farm.at = 0
end))

Window:OnUnload(function()
	alive = false
	setAntiAfk(false)
	applyAfk() -- rendering and your fps cap back
	if M.AutoFarmCmds and V(M.AutoFarmCmds.IsEnabled) == true then
		G(M.AutoFarmCmds.Disable)
	end
	if M.RngEggCmds and V(M.RngEggCmds.IsRollingHidden) == true then
		G(M.RngEggCmds.SetHiddenRolls, false)
	end

	if V(M.HatchingCmds.IsHatching) then G(M.HatchingCmds.StopHatching) end
	local hum, root = humanoid(), rootPart()
	if hum and root then hum:MoveTo(root.Position) end
end)

Window:Notify("ps99_hub loaded · " .. Phosphor.KeyName(Window.hideKey) .. " to hide", "ok", 5)
