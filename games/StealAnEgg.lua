--!nocheck
-- Steal An Egg - auto farm hub on the phosphor UI.
-- Steals field eggs, carries them home, plants them on your plot, hatches the grown ones, keeps the
-- best pets equipped, sells the surplus and buys the base + treadmill upgrades. Everything goes
-- through the game's own modules and remotes (EggState, PetSatchel, Haul, Homestead, Treadmill).
--
-- Movement uses short, verified hops rather than one large CFrame jump. The server accepts the
-- gameplay-area transition when the hops are small enough, while a large jump is corrected back.

-- Phosphor UI: whichever is newer, the GitHub copy or the one in the workspace (needs 1.1+ for configs)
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
	assert(best, "[egg hub] couldn't load the Phosphor UI")
	return best
end
local Phosphor = loadPhosphor()

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local PathfindingService = game:GetService("PathfindingService")
local VirtualUser = game:GetService("VirtualUser")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local LocalPlayer = Players.LocalPlayer
local myId = LocalPlayer.UserId

-- game code we call can hand this thread back with lower permissions; put them back
local function E() if setthreadidentity then pcall(setthreadidentity, 8) end end
E()

local Window -- the phosphor window (made further down, used by the loops)

---------------------------------------------------------------- the game's modules + remotes

local Shared = ReplicatedStorage:WaitForChild("Shared", 15)
assert(Shared, "[egg hub] this isn't Steal An Egg (no Shared folder)")
local Client = ReplicatedStorage:WaitForChild("Client", 15)
local Data = ReplicatedStorage:WaitForChild("Data", 15)

-- require the way the game does: some modules require lazily, which fails at the executor's identity
local function G(f, ...)
	if type(f) ~= "function" then return false end
	if setthreadidentity then pcall(setthreadidentity, 2) end
	local res = table.pack(pcall(f, ...))
	E()
	return table.unpack(res, 1, res.n)
end

local function req(parent, name)
	local mod = parent and parent:FindFirstChild(name)
	if not mod then return nil end
	local ok, res = G(require, mod)
	return ok and res or nil
end

local Save = req(Shared, "Save")
local Remotes = req(Shared, "Remotes")
local EggState = req(Client, "EggState")
local PlotState = req(Client, "PlotState")
local AssetRoster = req(Client, "AssetRoster")
local BaseUpgrade = req(Client, "BaseUpgrade")
local SlotIdentity = req(Shared:FindFirstChild("Util"), "AreaEggSlotIdentity")
local Bases = req(Data, "Bases")
local AssetsData = req(Data, "Assets")
local Treadmills = req(Data, "Treadmills")
assert(Save and Remotes and EggState and PlotState and AssetsData, "[egg hub] the game's modules are missing - did it change?")

local function profile()
	local ok, p = pcall(Save.Peek)
	E()
	if ok and type(p) == "table" then return p end
	return nil
end
local function money()
	local p = profile()
	return p and tonumber(p.Money) or 0
end

---------------------------------------------------------------- small helpers

local function character() return LocalPlayer.Character end
local function rootPart() local c = character() return c and c:FindFirstChild("HumanoidRootPart") end
local function humanoid() local c = character() return c and c:FindFirstChildOfClass("Humanoid") end
local function flat(v) return Vector3.new(v.X, 0, v.Z) end

local function short(n)
	n = tonumber(n) or 0
	local units = {{1e15, "Qa"}, {1e12, "T"}, {1e9, "B"}, {1e6, "M"}, {1e3, "K"}}
	for _, u in ipairs(units) do
		if math.abs(n) >= u[1] then return (("%.2f%s"):format(n / u[1], u[2]):gsub("%.?0+([A-Za-z]+)$", "%1")) end
	end
	return tostring(math.floor(n))
end

local function assetInfo(category)
	local dir = AssetsData and AssetsData.Directory
	return dir and category and dir[category] or nil
end
local function earning(category) local a = assetInfo(category) return a and tonumber(a.EarningRate) or 0 end
local function rarityRank(category) local a = assetInfo(category) local r = a and a.Rarity return r and tonumber(r.Rank) or 0 end
local function rarityName(category)
	local a = assetInfo(category)
	local r = a and a.Rarity
	return r and tostring(r.DisplayName or r._id) or "?"
end
local function growthTime(category)
	local a = assetInfo(category)
	local e = a and a.Egg
	return e and tonumber(e.GrowthTime) or nil
end

---------------------------------------------------------------- your plot

local function myPlot()
	local ok, plot = pcall(function() return PlotState.ResolvePlot() end)
	E()
	if ok and type(plot) == "table" then return plot end
	return nil
end
local function plotPoint()
	local plot = myPlot()
	local c = plot and plot.CenterPoint
	return c and c.Position or nil
end

local stats = {
	stolen = 0, failed = 0, planted = 0, hatched = 0, sold = 0, upgrades = 0,
	carriedHome = 0, hatchFails = 0, plantFails = 0, sells = 0,
}
local activity = "starting"
local skip = {} -- field egg uid -> os.clock() until we leave it alone
local carryingUid, carrySince
local rejections = 0 -- placements refused in a row (the game wants the count)
local lastSteal, lastHatchError, lastCarryError, lastPlantError

local reported = {}
local function report(name, err)
	local key = name .. tostring(err)
	if not reported[key] then
		reported[key] = true
		warn("[egg hub] " .. name .. ": " .. tostring(err))
	end
end

---------------------------------------------------------------- settings (the UI below keeps these in sync)

local alive = true
local autoSteal, autoPlant, autoHatch = true, true, true
local autoWear, autoSellPets = true, true
local keepPets = 7
local autoBase, autoTreadmill = true, true
local reserveMoney = 0
local minEarning = 1
local moveSpeed = 160
local speedBoost = true
local antiAfk = true
-- Long cross-map runs attract guards and are corrected by the server. Keep automated hops in
-- the practical near-field range; the next cycle can pick another egg after the area refreshes.
local maxStealDistance = 1400
local nearAreas = {Forest = true, Lake = true, Desert = true, Jungle = true, Snow = true}

---------------------------------------------------------------- moving

-- reading before moving: walkTo slows down while an egg is in hand
local function carrying()
	local ok, res = pcall(function() return EggState.ReadCarryState() end)
	E()
	return ok and type(res) == "table" and res.IsCarrying == true
end
local function isReady(uid)
	local ok, res = pcall(function() return EggState.IsReadyToHatch(uid) end)
	E()
	return ok and res == true
end

-- the game anchors the character while it loads you in; a stuck walk means it's still on
local function freeRoot()
	local root = rootPart()
	if root and root.Anchored then root.Anchored = false end
end
local anchorAt = 0

-- normal walking along a computed path; returns true on arrival (or when stopWhen() says so)
local function walkTo(goal, arrive, timeout, stopWhen)
	arrive = arrive or 4
	local hum, root = humanoid(), rootPart()
	if not (hum and root) then return false end
	local started = os.clock()
	local best, bestAt = math.huge, os.clock()
	local wps, wi, planning = nil, 0, false
	local function plan()
		if planning then return end
		planning = true
		local from = rootPart() and rootPart().Position or goal
		task.spawn(function()
			local v = goal - from
			local to = goal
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
		if stopWhen and stopWhen() then return true end
		local pos = root.Position
		local d = flat(goal - pos).Magnitude
		if d <= arrive then hum:MoveTo(pos) return true end
		if os.clock() - started > (timeout or 45) then hum:MoveTo(pos) return false end
		if d < best - 1 then best, bestAt = d, os.clock() end
		local stuck = os.clock() - bestAt
		if stuck > 0.6 and stuck < 0.8 and root.Anchored then freeRoot() end
		if stuck > 1 then hum.Jump = true end
		if stuck > 2.5 and not planning then bestAt = os.clock() plan() end
		local aim = goal
		if wps then
			while wi <= #wps and flat(wps[wi].Position - pos).Magnitude < 6 do wi += 1 end
			if wi > #wps then
				wps = nil
				if d > 20 then plan() end
			else
				aim = wps[wi].Position
				if wps[wi].Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
			end
		end
		if speedBoost and not carrying() and hum.WalkSpeed < moveSpeed then hum.WalkSpeed = moveSpeed end
		hum:MoveTo(aim)
		task.wait(0.1)
		E()
	end
	return false
end

-- A single long CFrame jump is server-corrected. Short hops are accepted, but can occasionally
-- be rewound, so every hop is followed by a settle and the next hop starts at the real position.
-- Keep the final approach outside the egg's interaction radius; the server's carry check is more
-- reliable at roughly 10-12 studs than when the root is pushed directly into the egg.
local function hopTo(goal, arrive, timeout, stopWhen)
	arrive = arrive or 12
	timeout = timeout or 30
	local started = os.clock()
	while alive do
		local root, hum = rootPart(), humanoid()
		if not (root and hum) or hum.Health <= 0 then return false end
		if stopWhen and stopWhen() then return true end
		local delta = flat(goal - root.Position)
		local distance = delta.Magnitude
		if distance <= arrive then return true end
		if os.clock() - started > timeout then return false end
		if root.Anchored then root.Anchored = false end

		local step = math.min(82, math.max(0, distance - arrive))
		local destination = root.Position + delta.Unit * step
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = {character()}
		local hit = workspace:Raycast(
			Vector3.new(destination.X, root.Position.Y + 55, destination.Z),
			Vector3.new(0, -180, 0),
			params
		)
		if hit then destination = hit.Position + Vector3.new(0, 3.5, 0) end
		root.CFrame = CFrame.new(destination)
		task.wait(0.1)
		E()
	end
	return false
end

local function goPlot()
	local p = plotPoint()
	if not p then return end
	local root = rootPart()
	if root and flat(p - root.Position).Magnitude <= 6 then return end
	hopTo(p + Vector3.new(0, 2, 0), 6, 35)
end

-- wait (frame by frame) until cond() is true; false after timeout seconds
local function waitUntil(cond, timeout)
	local started = os.clock()
	while not cond() do
		if os.clock() - started > timeout or not alive then return false end
		RunService.Heartbeat:Wait()
	end
	return true
end

---------------------------------------------------------------- eggs: reading

local function fieldFolder() return workspace:FindFirstChild("AreaEggSlotsClient") end

local function fieldEggs()
	local ok, res = pcall(function() return EggState.ReadFieldEggs() end)
	E()
	if ok and type(res) == "table" and type(res.Records) == "table" then return res.Records end
	return {}
end

local function fieldRecord(uid)
	for _, rec in ipairs(fieldEggs()) do
		if rec.Uid == uid then return rec end
	end
	return nil
end

local function ownedEggs()
	local ok, rows = pcall(function() return EggState.ReadOwnerEggs(myId) end)
	E()
	if ok and type(rows) == "table" then return rows end
	return {}
end

local function eggPosition(rec, folder)
	local model = folder and rec.Uid and folder:FindFirstChild(rec.Uid)
	local hit = model and (model:FindFirstChild("Hitbox", true) or model:FindFirstChildWhichIsA("BasePart", true))
	if hit then return hit.Position end
	local cf = rec.BoundsCFrame
	if typeof(cf) == "CFrame" then return cf.Position end
	return nil
end

-- the second argument AskFieldEggCarry wants for the fixed nests ("<Area>:Slot_00N")
local function slotKeyOf(rec)
	if not (SlotIdentity and rec and rec.Uid and rec.NestId) then return nil end
	local ok, first = pcall(function() return SlotIdentity.LooksLikeFirstAreaUid(rec.Uid) end)
	if not ok or not first then return nil end
	local ok2, key = pcall(function() return SlotIdentity.SlotKey(rec.AreaId, rec.NestId) end)
	if ok2 then return key end
	return nil
end

---------------------------------------------------------------- eggs: picking

local function pickFieldEgg()
	local root = rootPart()
	local here = root and root.Position or Vector3.zero
	local folder = fieldFolder()
	local now = os.clock()
	local best, bestScore
	for _, rec in ipairs(fieldEggs()) do
		if rec.State == "Slot" and type(rec.Uid) == "string" and not (skip[rec.Uid] and skip[rec.Uid] > now) then
			local value = earning(rec.AssetCategory)
			if value >= minEarning then
				local pos = eggPosition(rec, folder)
				if pos then
					local dist = (pos - here).Magnitude
					if dist > maxStealDistance or not nearAreas[rec.AreaId] then
						continue
					end
					-- worth per second of running: a far egg has to be much better to be worth the trip
					local score = value / (1 + dist / 350)
					if not bestScore or score > bestScore then
						best = {uid = rec.Uid, category = rec.AssetCategory, area = rec.AreaId, pos = pos, value = value, dist = dist, slotKey = slotKeyOf(rec)}
						bestScore = score
					end
				end
			end
		end
	end
	return best
end

local function hatchTarget()
	local best
	for uid, rec in pairs(ownedEggs()) do
		if rec.Placement ~= nil and isReady(uid) then
			local v = earning(rec.AssetCategory)
			if not best or v > best.value then
				best = {uid = uid, category = rec.AssetCategory, value = v, rec = rec}
			end
		end
	end
	return best
end

---------------------------------------------------------------- eggs: steal

local function stealOne(t)
	local folder = fieldFolder()
	local function gone() return folder == nil or folder:FindFirstChild(t.uid) == nil end
	activity = ("stealing a %s egg in %s (%s/s, %d studs)"):format(t.category, tostring(t.area), short(t.value), math.floor(t.dist))
	local t0 = os.clock()
	-- Cross the line with short hops, then let the server see a stable, natural position.
	hopTo(t.pos, 12, 45, gone)
	local arrived = (rootPart() and flat(t.pos - rootPart().Position).Magnitude <= 14) or false
	if gone() then
		lastSteal = {result = "gone", egg = t.category, total = os.clock() - t0}
		return false, "gone"
	end
	if not arrived then
		lastSteal = {result = "unreachable", egg = t.category, total = os.clock() - t0}
		return false, "unreachable"
	end
	local rec = fieldRecord(t.uid)
	if not rec or rec.State ~= "Slot" then
		lastSteal = {result = "taken", egg = t.category, total = os.clock() - t0}
		return false, "taken"
	end
	local slotKey = slotKeyOf(rec) or t.slotKey
	local err
	for attempt = 1, 6 do
		local ok, res, e = pcall(function() return EggState.CarryFieldEgg(t.uid, slotKey) end)
		E()
		if ok and res then
			task.wait(0.2)
			carryingUid, carrySince = t.uid, os.clock()
			lastSteal = {result = "carried", egg = t.category, area = t.area, value = t.value, distance = t.dist, tries = attempt, total = os.clock() - t0}
			return true
		end
		err = e or res
		local text = tostring(err)
		if text == "Get closer to the egg" then
			-- Move only a couple of studs; pushing through the egg makes the check less reliable.
			local root = rootPart()
			local hum = humanoid()
			if root and hum then hum:MoveTo(t.pos) end
		elseif text == "Enter the gameplay area first" then
			-- Re-cross the boundary with one short hop and settle before retrying.
			local root = rootPart()
			if root then
				root.Anchored = false
				local direction = flat(t.pos - root.Position)
				if direction.Magnitude > 0 then
					root.CFrame = CFrame.new(root.Position + direction.Unit * 2)
				end
			end
		end
		task.wait(0.45)
	end
	lastCarryError = tostring(err)
	lastSteal = {result = "refused", egg = t.category, error = tostring(err), total = os.clock() - t0}
	return false, err or "refused"
end

---------------------------------------------------------------- eggs: plant

local function plotCells()
	local plot = myPlot()
	if not plot then return {} end
	local pa, center = plot.PetArea, plot.CenterPoint
	if not (pa and center) then return {} end
	local taken = {}
	for _, rec in pairs(ownedEggs()) do
		local cf = rec and rec.Placement and rec.Placement.LocalCFrame
		if typeof(cf) == "CFrame" then
			local ok, p = pcall(function() return (center.CFrame * cf).Position end)
			if ok and p then taken[#taken + 1] = p end
		end
	end
	local root = rootPart()
	local here = root and root.Position or pa.Position
	local half = math.min(pa.Size.X, pa.Size.Z) / 2 - 2
	local cells = {}
	for x = -half, half, 4.2 do
		for z = -half, half, 4.2 do
			local pos = Vector3.new(pa.Position.X + x, pa.Position.Y + 0.4, pa.Position.Z + z)
			local free = true
			for _, p in ipairs(taken) do
				if flat(pos - p).Magnitude < 3.4 then free = false break end
			end
			if free then
				cells[#cells + 1] = {pos = pos, localCF = center.CFrame:ToObjectSpace(CFrame.new(pos)), d = (pos - here).Magnitude}
			end
		end
	end
	table.sort(cells, function(a, b) return a.d < b.d end)
	return cells
end

-- the uid of the egg we're carrying; our own record if the hub was restarted mid-carry
local function carriedUid()
	if carryingUid then return carryingUid end
	for _, rec in ipairs(fieldEggs()) do
		if rec.State == "Carried" and tostring(rec.CarrierUserId) == tostring(myId) then
			carryingUid = rec.Uid
			return carryingUid
		end
	end
	local ch = character()
	if ch then
		for _, d in ipairs(ch:GetDescendants()) do
			if type(d.Name) == "string" and d.Name:find("^FirstAreaEgg_") then
				carryingUid = d.Name
				return carryingUid
			end
		end
	end
	return nil
end

local function plantOne()
	if not carrying() then
		carryingUid = nil
		return false, "not carrying"
	end
	local uid = carriedUid()
	if not uid then return false, "unknown egg" end
	activity = "carrying the egg home"
	goPlot()
	if not carrying() then
		carryingUid = nil
		stats.carriedHome += 1
		return false, "dropped"
	end
	local cells = plotCells()
	if #cells == 0 then return false, "no room" end
	-- Carry creates the egg tool asynchronously. PlantEgg validates that tool UID, so explicitly
	-- wear it and give the character a moment to receive it before sending placement requests.
	pcall(function() return EggState.WearEggTool(uid) end)
	E()
	task.wait(0.25)
	local wore = false
	for i = 1, math.min(#cells, 24) do
		local ok, placed, err = pcall(function() return EggState.PlantEgg(uid, cells[i].localCF, rejections) end)
		E()
		if ok and placed then
			stats.planted += 1
			carryingUid, rejections = nil, 0
			lastPlantError = nil
			return true
		end
		lastPlantError = tostring(err or "refused")
		-- the game places through the egg you're holding: make sure it's in hand
		if not wore then
			wore = true
			pcall(function() return EggState.WearEggTool(uid) end)
			E()
		end
		rejections += 1
		local text = tostring(err or ""):lower()
		if text:find("no room") or text:find("full") or text:find("too many") then break end
		task.wait(0.08)
	end
	stats.plantFails += 1
	if rejections > 16 then -- nothing on this plot will take it: put it down and stop holding the loop
		pcall(function() return EggState.DropFieldEgg(nil) end)
		E()
		carryingUid, rejections = nil, 0
		return false, "dropped"
	end
	local plot = myPlot()
	if plot and plot.CenterPoint then
		-- the raycast target moves with the plot: stand on the plot and try again next step
		local root = rootPart()
		if root and flat(plot.CenterPoint.Position - root.Position).Magnitude > 8 then goPlot() end
	end
	return false, "retry"
end

---------------------------------------------------------------- eggs: hatch

local function hatchOne(t)
	local plot = myPlot()
	local pos
	local cf = t.rec and t.rec.Placement and t.rec.Placement.LocalCFrame
	if plot and plot.CenterPoint and typeof(cf) == "CFrame" then
		local ok, p = pcall(function() return (plot.CenterPoint.CFrame * cf).Position end)
		if ok then pos = p end
	end
	activity = ("hatching a %s egg (%s/s)"):format(t.category, short(t.value))
	if pos then walkTo(pos, 5, 30, function() return not isReady(t.uid) end) end
	local ok, started, err = pcall(function() return EggState.BeginHatch(t.uid) end)
	E()
	if not ok or not started then
		stats.hatchFails += 1
		lastHatchError = tostring(err or "hatch refused")
		return false, lastHatchError
	end
	local t0 = os.clock()
	repeat
		task.wait(0.25)
		local ok2, done, e2, granted = pcall(function() return EggState.FinishHatch(t.uid) end)
		E()
		if ok2 and done then
			stats.hatched += 1
			lastHatchError = nil
			return true, granted
		end
		if e2 then lastHatchError = tostring(e2) end
	until os.clock() - t0 > 8
	stats.hatchFails += 1
	return false, lastHatchError or "hatch timed out"
end

---------------------------------------------------------------- pets

local function petList()
	local p = profile()
	local inv = p and p.Inventory or {}
	local equipped = {}
	for _, uid in pairs((p and p.EquippedAssets) or {}) do
		if type(uid) == "string" then equipped[uid] = true end
	end
	local list = {}
	for uid, rec in pairs(inv) do
		if type(rec) == "table" and type(uid) == "string" then
			local cat = rec.Category or rec.AssetCategory
			list[#list + 1] = {
				uid = uid, category = cat, earning = earning(cat), rank = rarityRank(cat),
				equipped = equipped[uid] == true,
				favourite = rec.Favourite == true or rec.IsFavourite == true,
				mutation = rec.BaseMutation or rec.Mutation,
			}
		end
	end
	table.sort(list, function(a, b)
		if a.earning ~= b.earning then return a.earning > b.earning end
		return a.rank > b.rank
	end)
	return list
end

local function wearBest()
	local ok, res = pcall(function() return Remotes.Haul.WearBest:InvokeServer() end)
	E()
	return ok and res == true, res
end

local function sellExtras()
	local list = petList()
	local keep = math.max(1, keepPets)
	local uids, kept = {}, 0
	for _, pet in ipairs(list) do
		if pet.favourite or pet.equipped then
			-- never sell what we're wearing or what you favourited
		elseif kept < keep then
			kept += 1
		else
			uids[#uids + 1] = pet.uid
		end
	end
	if #uids == 0 then return false, "nothing to sell" end
	local before = #list
	local ok, err = pcall(function() return Remotes.PetSatchel.SellEveryPet:FireServer(uids) end)
	E()
	if not ok then return false, tostring(err) end
	stats.sold += #uids
	stats.sells += 1
	local done = waitUntil(function()
		local p = profile()
		local n = 0
		for _ in pairs(p and p.Inventory or {}) do n += 1 end
		return n < before
	end, 3)
	return true, #uids, done
end

---------------------------------------------------------------- upgrades

local function tryBaseUpgrade()
	local p = profile()
	if not p then return false, "no profile" end
	local level = (tonumber(p.BaseUpgradeLevel) or 0) + 1
	local tier = Bases and Bases.BASES and Bases.BASES[level]
	if not tier then return false, "max" end
	local cost = tonumber(tier.Cost) or math.huge
	local ok, quoted = pcall(function() return Bases.GetCost(LocalPlayer, level) end)
	E()
	if ok and tonumber(quoted) then cost = tonumber(quoted) end
	if money() - reserveMoney < cost then return false, "too expensive", cost end
	if BaseUpgrade and BaseUpgrade.PurchaseNextTier then
		local ok2, done, err = pcall(function() return BaseUpgrade.PurchaseNextTier() end)
		E()
		if ok2 and done then stats.upgrades += 1 return true, level, cost end
		if not ok2 then report("base", err) end
		return false, "refused"
	end
	local ok3 = pcall(function() return Remotes.Homestead.AskBaseTierRaise:FireServer() end)
	E()
	if ok3 then stats.upgrades += 1 return true, level, cost end
	return false, "refused"
end

local function treadmillNext()
	local p = profile()
	if not (p and Treadmills and Treadmills.GetByUpgradeLevel) then return nil end
	local level = (tonumber(p.TreadmillUpgradeLevel) or 0) + 1
	local ok, cfg = pcall(function() return Treadmills.GetByUpgradeLevel(level) end)
	E()
	if ok and type(cfg) == "table" then return level, cfg end
	return nil
end

local function tryTreadmillUpgrade()
	local level, cfg = treadmillNext()
	if not level then return false, "max" end
	local price = tonumber(cfg.Price) or math.huge
	if money() - reserveMoney < price then return false, "too expensive", price end
	local ok, res, err = pcall(function() return Remotes.Treadmill.AskTierRaise:InvokeServer(cfg._id) end)
	E()
	if ok and res == true then stats.upgrades += 1 return true, level, price end
	return false, tostring(err or res or "refused")
end

---------------------------------------------------------------- the loops

local nextChore = {}
local function chore(name, every, fn)
	local now = os.clock()
	if (nextChore[name] or 0) > now then return end
	nextChore[name] = now + every
	local ok, a, b = pcall(fn)
	if not ok then report(name, a) end
end

local function brainStep()
	local hum, root = humanoid(), rootPart()
	if not (hum and root) or hum.Health <= 0 then activity = "waiting for character" return end
	if root.Anchored and not carrying() then
		-- the game anchors us while it streams the area in; walking frees it
		if (os.clock() - anchorAt) > 1.5 then root.Anchored = false anchorAt = os.clock() end
	else
		anchorAt = os.clock()
	end

	if carrying() then
		activity = "carrying the egg home"
		local ok, why = plantOne()
		if ok then activity = ("planted (%d so far)"):format(stats.planted) end
		return
	end

	if autoHatch then
		local t = hatchTarget()
		if t then hatchOne(t) return end
	end

	if autoSteal then
		local t = pickFieldEgg()
		if t then
			local ok, why = stealOne(t)
			if ok then stats.stolen += 1 else
				stats.failed += 1
				skip[t.uid] = os.clock() + (why == "refused" and 12 or 45)
			end
			return
		end
	end

	activity = "idle"
end

local function choresStep()
	if autoWear then chore("wear", 20, function() wearBest() end) end
	if autoSellPets then chore("sell", 25, function() sellExtras() end) end
	if autoBase then chore("base", 15, function() tryBaseUpgrade() end) end
	if autoTreadmill then chore("treadmill", 15, function() tryTreadmillUpgrade() end) end
end

---------------------------------------------------------------- UI

Window = Phosphor:CreateWindow({
	Name = "egg_hub",
	ConfigName = "egghub", -- workspace/phosphor/egghub_<slot>.json
	Reload = 'loadstring(game:HttpGet("https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/main/games/StealAnEgg.lua?t=" .. os.time()))()',
	HideKey = Enum.KeyCode.RightShift,
	Width = 470,
	Height = 520,
})
getgenv().__egghub = {}
local H = getgenv().__egghub
local UI = {}

do
	local Farm = Window:Tab("farm")
	Farm:Section("eggs")
	H.steal = Farm:Toggle({Name = "auto_steal", Desc = "runs out, steals field eggs, carries them home", Default = true, Callback = function(on) autoSteal = on end})
	H.plant = Farm:Toggle({Name = "auto_plant", Desc = "plants the carried egg on your plot", Default = true, Callback = function(on) autoPlant = on end})
	H.hatch = Farm:Toggle({Name = "auto_hatch", Desc = "hatches eggs the moment they grow", Default = true, Callback = function(on) autoHatch = on end})
	Farm:Slider({Name = "min_earning", Desc = "only steal eggs worth this much a second", Min = 1, Max = 2000, Step = 1, Default = 1,
		Callback = function(v) minEarning = v end})
	Farm:Label("  1 chicken · 45 raccoon · higher areas pay far more")

	Farm:Section("pets")
	H.wear = Farm:Toggle({Name = "equip_best", Desc = "keeps your best pets in the pen", Default = true, Callback = function(on) autoWear = on end})
	H.sellPets = Farm:Toggle({Name = "sell_extra_pets", Desc = "sells the pets you aren't wearing", Default = true, Callback = function(on) autoSellPets = on end})
	H.keep = Farm:Slider({Name = "keep_pets", Desc = "how many of the best pets to keep", Min = 1, Max = 30, Step = 1, Default = 7,
		Callback = function(v) keepPets = v end})

	Farm:Section("live")
	UI.status = Farm:Label("status: -")
	UI.money = Farm:Label("money: -")
	UI.plot = Farm:Label("plot: -")
	UI.pets = Farm:Label("pets: -")
	UI.session = Farm:Label("session: -")
end

do
	local Up = Window:Tab("upgrades")
	Up:Section("plot + treadmill")
	H.base = Up:Toggle({Name = "upgrade_base", Desc = "bigger pen = more pets", Default = true, Callback = function(on) autoBase = on end})
	H.treadmill = Up:Toggle({Name = "upgrade_treadmill", Desc = "faster treadmill tiers, cash only", Default = true, Callback = function(on) autoTreadmill = on end})
	Up:Slider({Name = "reserve", Desc = "money the upgrades must leave you", Min = 0, Max = 50000000, Step = 50000, Default = 0,
		Callback = function(v) reserveMoney = v end})
	UI.next = Up:Label("next: -")
	Up:Section("movement")
	H.speedBoost = Up:Toggle({Name = "walk_speed", Desc = "sets your walk speed while running", Default = true, Callback = function(on) speedBoost = on end})
	Up:Slider({Name = "move_speed", Desc = "studs per second", Min = 16, Max = 300, Step = 4, Default = 120, Callback = function(v) moveSpeed = v end})
	Up:Label("  uses short verified hops; avoids long cross-map jumps and guard resets")
	Up:Section("afk")
	H.afk = Up:Toggle({Name = "anti_afk", Desc = "no idle kick", Default = true, Callback = function(on) antiAfk = on end})
end

do
	local Debug = Window:Tab("debug")
	Debug:Button({Name = "steal_best", Desc = "one run to the best egg and back", Callback = function()
		local t = pickFieldEgg()
		if t then Window:Notify(("stealing %s (%s/s)"):format(t.category, short(t.value)), "info", 4) stealOne(t) end
	end})
	Debug:Button({Name = "plant_now", Desc = "plant whatever you're carrying", Callback = function() plantOne() end})
	Debug:Button({Name = "hatch_now", Desc = "hatch the nearest grown egg", Callback = function()
		local t = hatchTarget()
		if t then hatchOne(t) end
	end})
	Debug:Button({Name = "wear_and_sell", Desc = "equip best then sell the rest", Callback = function()
		wearBest()
		sellExtras()
	end})
	UI.debug = Debug:Label("debug: -")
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
setAntiAfk(true)

H.stats = stats
H.lastSteal = function() return lastSteal end
H.carry = function()
	local ok, res = pcall(function() return EggState.ReadCarryState() end)
	E()
	return {state = ok and res or nil, uid = carryingUid, since = carrySince}
end
H.debug = function()
	local p = profile()
	local eggs = ownedEggs()
	local placed, ready = 0, 0
	for uid, rec in pairs(eggs) do
		if rec.Placement then placed += 1 end
		if rec.Placement and isReady(uid) then ready += 1 end
	end
	local pets = petList()
	local worn = 0
	for _, pet in ipairs(pets) do if pet.equipped then worn += 1 end end
	local level, cfg = treadmillNext()
	return {
		activity = activity,
		money = p and math.floor(tonumber(p.Money) or 0) or nil,
		baseLevel = p and p.BaseUpgradeLevel,
		treadmill = cfg and cfg._id or "max",
		treadmillPrice = cfg and cfg.Price,
		eggsPlaced = placed, eggsReady = ready, eggInventory = p and (function() local n = 0 for _ in pairs(p.EggInventory or {}) do n += 1 end return n end)() or nil,
		pets = #pets, petsWorn = worn,
		carrying = carrying(), carryingUid = carryingUid,
		lastSteal = lastSteal, lastHatch = lastHatchError, lastCarry = lastCarryError, lastPlant = lastPlantError,
		stats = stats,
	}
end

local function infoStep()
	local p = profile()
	local eggs = ownedEggs()
	local placed, ready = 0, 0
	for uid, rec in pairs(eggs) do
		if rec.Placement then
			placed += 1
			if isReady(uid) then ready += 1 end
		end
	end
	local pets = petList()
	local worn, bestEarning = 0, 0
	for _, pet in ipairs(pets) do
		if pet.equipped then worn += 1 end
		if pet.earning > bestEarning then bestEarning = pet.earning end
	end
	local moneyNow = p and tonumber(p.Money) or 0
	local rate = tonumber(LocalPlayer:GetAttribute("MoneyPerSecond")) or 0
	UI.status.Text = "status: " .. activity .. (carrying() and (" · carrying " .. tostring(carryingUid or "?"):sub(1, 12)) or "")
	UI.money.Text = ("money: $%s · +$%s/s"):format(short(moneyNow), short(rate))
	UI.plot.Text = ("plot: %d eggs placed (%d ready) · base %s"):format(placed, ready, tostring(p and p.BaseUpgradeLevel or "?"))
	UI.pets.Text = ("pets: %d owned · %d worn · best %s/s%s"):format(#pets, worn, short(bestEarning),
		pets[1] and (" (" .. tostring(pets[1].category) .. (pets[1].mutation and (" " .. tostring(pets[1].mutation)) or "") .. ")") or "")
	UI.session.Text = ("session: %d stolen · %d planted · %d hatched · %d pets sold · %d upgrades · %d failed"):format(
		stats.stolen, stats.planted, stats.hatched, stats.sold, stats.upgrades, stats.failed + stats.plantFails + stats.hatchFails)
	local baseTier = p and (tonumber(p.BaseUpgradeLevel) or 0) + 1
	local baseSaid = "max"
	if Bases and Bases.BASES and Bases.BASES[baseTier] then
		baseSaid = "$" .. short(tonumber(Bases.BASES[baseTier].Cost) or 0) .. " for " .. tostring(Bases.BASES[baseTier].MaxAssets) .. " pets"
	end
	local level, cfg = treadmillNext()
	local tmSaid = cfg and ("$" .. short(tonumber(cfg.Price) or 0)) or "max"
	if cfg then tmSaid = tmSaid .. " (" .. tostring(cfg._id) .. ")" end
	UI.next.Text = "next: base " .. baseSaid .. " · treadmill " .. tmSaid
	UI.debug.Text = ("debug: %d field eggs · last %s · %s"):format(#fieldEggs(),
		lastSteal and (lastSteal.result .. " " .. tostring(lastSteal.egg)) or "-",
		lastCarryError and ("carry: " .. tostring(lastCarryError):sub(1, 40)) or "no errors")
	Window:SetStatus(("$%s · +$%s/s · %d eggs · %s"):format(short(moneyNow), short(rate), placed, activity:sub(1, 28)))
end

-- brain: one trip at a time (steal, plant, hatch); chores: remote calls that need no moving.
-- Both wait a moment first so the library applies your saved settings before anything is acted on.
local SETTINGS_SETTLE = 0.5
task.spawn(function()
	task.wait(SETTINGS_SETTLE)
	while alive do
		E()
		local ok, err = pcall(brainStep)
		if not ok then report("brain", err) task.wait(1) end
		task.wait(0.1)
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
	if now - (H._info or 0) >= 0.5 then
		H._info = now
		local ok, err = pcall(infoStep)
		if not ok then report("info", err) end
	end
end))

Window:Track(LocalPlayer.CharacterAdded:Connect(function()
	activity = "respawned"
	carryingUid, rejections = nil, 0
end))

Window:Track(LocalPlayer.CharacterRemoving:Connect(function()
	carryingUid = nil
end))

Window:OnUnload(function()
	alive = false
	setAntiAfk(false)
	local hum, root = humanoid(), rootPart()
	if hum and root then hum:MoveTo(root.Position) end
end)

Window:Notify("egg_hub loaded · " .. Phosphor.KeyName(Window.hideKey) .. " to hide", "ok", 5)
