--!nocheck
-- Steal an Anime Girl Card - auto farm hub on the phosphor UI.
-- Grabs packs (teleport or walk), carries them into spawn, places them on your plot, opens them when
-- they're ready, keeps the best cards in the binder, sells the rest, claims rewards, buys upgrades and
-- trains speed on the treadmill in between. Everything goes through the game's own remotes and prompts.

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
	assert(best, "[card hub] couldn't load the Phosphor UI")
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

---------------------------------------------------------------- the game's modules + remotes

local Shared = ReplicatedStorage:WaitForChild("Shared", 10)
assert(Shared, "[card hub] this isn't Steal an Anime Girl Card (no Shared modules)")
local function req(name)
	local m = Shared:FindFirstChild(name)
	if not m then return nil end
	local ok, res = pcall(require, m)
	E()
	return ok and res or nil
end
local StateClient = req("StateClient")
local Config = req("Config")
local Cards = req("Cards")
local PackPlacement = req("PackPlacement")
assert(StateClient and Config and Cards and PackPlacement, "[card hub] game modules not found - the game changed?")
local Remotes = ReplicatedStorage:WaitForChild("Remotes", 10)
-- the extras (each one optional: a missing module just switches that feature off). They live in one
-- table because the executor caps a script at 200 local variables and this one is close to it.
local Md = {
	SellPrices = req("SellPrices"),
	WorldLayout = req("WorldLayout"),
	BossConfig = req("BossConfig"),
	QuestInfo = req("QuestInfo"),
	GradeInfo = req("GradeInfo"),
	CraftRecipes = req("CraftRecipes"),
	BossPassInfo = req("BossPassInfo"),
	TrailsInfo = req("Trails"),
	GirlCaseInfo = req("GirlCaseInfo"),
}

-- call a game helper the way game scripts do: some of them require modules lazily, which fails at
-- the executor's identity ("Cannot require a non-RobloxScript module from a RobloxScript")
local function G(f, ...)
	if type(f) ~= "function" then return false end
	if setthreadidentity then pcall(setthreadidentity, 2) end
	local res = table.pack(pcall(f, ...))
	E()
	return table.unpack(res, 1, res.n)
end

-- a server call that can't hang the loops: gives up after 10 s (the call keeps going on its own)
local function invoke(name, ...)
	local r = Remotes and Remotes:FindFirstChild(name)
	if not r then return false, "noremote" end
	local args = table.pack(...)
	local done, res = false, nil
	task.spawn(function()
		res = table.pack(pcall(r.InvokeServer, r, table.unpack(args, 1, args.n)))
		done = true
	end)
	local started = os.clock()
	while not done and os.clock() - started < 10 do task.wait(0.03) end
	E()
	if not done then return false, "timeout" end
	if not res[1] then return false, tostring(res[2]) end
	return table.unpack(res, 2, res.n)
end
local function fire(name, ...)
	local r = Remotes and Remotes:FindFirstChild(name)
	if r then pcall(r.FireServer, r, ...) end
	E()
end

local function attr(name) return LocalPlayer:GetAttribute(name) end
local function state()
	local ok, d = pcall(StateClient.Get)
	E()
	return ok and type(d) == "table" and d or {}
end

local function character() return LocalPlayer.Character end
local function rootPart() local c = character() return c and c:FindFirstChild("HumanoidRootPart") end
local function humanoid() local c = character() return c and c:FindFirstChildOfClass("Humanoid") end
local function flat(v) return Vector3.new(v.X, 0, v.Z) end

local function rarityOrder(r)
	local info = r and Cards.Rarities and Cards.Rarities[r]
	return info and info.Order or 0
end
local RARITY_NAMES = {}
for name, info in pairs(Cards.Rarities or {}) do
	if type(info) == "table" and info.Order then RARITY_NAMES[info.Order] = (info.Name or name):lower() end
end
local function rarityName(order) return RARITY_NAMES[order] or tostring(order) end

local function short(n)
	n = tonumber(n) or 0
	local units = {{1e15, "Qa"}, {1e12, "T"}, {1e9, "B"}, {1e6, "M"}, {1e3, "K"}}
	for _, u in ipairs(units) do
		if math.abs(n) >= u[1] then return (("%.2f%s"):format(n / u[1], u[2]):gsub("%.?0+([A-Za-z]+)$", "%1")) end
	end
	return tostring(math.floor(n))
end

---------------------------------------------------------------- your plot

local function plotIndex() return attr("PlotIndex") end
local function myPlot()
	local i = plotIndex()
	local plots = workspace:FindFirstChild("Map") and workspace.Map:FindFirstChild("Plots")
	return i and plots and plots:FindFirstChild("Plot" .. i)
end
local function myPlotRuntime()
	local i = plotIndex()
	local rt = workspace:FindFirstChild("PlotRuntime")
	return i and rt and rt:FindFirstChild("Plot" .. i)
end
local function plotPacksFolder()
	local rt = myPlotRuntime()
	return rt and rt:FindFirstChild("Packs")
end
-- placing and opening only work while you're at your plot (the server answers 'far' otherwise)
local function nearPlot()
	local plot, root = myPlot(), rootPart()
	local origin = plot and plot:FindFirstChild("Origin")
	return origin and root and flat(origin.Position - root.Position).Magnitude <= 110
end
local function standPoint()
	local plot = myPlot()
	local tm = plot and plot:FindFirstChild("Treadmill")
	local sp = tm and tm:FindFirstChild("StandPoint")
	return sp and sp.Position
end
local function sellPoint()
	local ok, p = pcall(function() return workspace.Map.Spawn.Stands.SellShop.PromptPoint.Position end)
	return ok and p or nil
end

---------------------------------------------------------------- settings (the UI below keeps these in sync)

local alive = true
local autoGrab, teleportMode, grabPersonal, grabShared = true, true, true, true
local minRarity = 1
local autoPlace, autoOpen, autoBinder = true, true, true
local sellCards, keepCardsFrom = true, 8
local sellPacks, keepPacks, sellPacksBelow = true, 30, 1
local upgradeBinder, upgradeTreadmill = true, true
local autoRewards, autoTreadmill = true, true
local bossMargin = 3 -- walk mode: my walk speed must beat the boss by this many percent
-- extras
local autoQuests, autoBossPass, autoWelcome = true, true, true
local equipBestTrail, buyTrails = true, true
local autoGrade, gradeWithMoney, gradeTarget = true, true, 6 -- 6 = A: 2.25x income in ~30 rolls (S takes ~286)
local maxSpend = 2 -- % of your cash one grading roll / girl chest may cost
local gradeShare = 50 -- % of your income cash grading may use (the rest keeps piling up)
local autoCraft = true
local freeGirlCases, buyGirlChests = true, false
local autoCoins = true
local autoSteal, stealMinRarity, stealSkipFriends = false, 5, true -- 5 = legendary

local stats = {grabbed = 0, failed = 0, placed = 0, opened = 0, soldCards = 0, soldPacks = 0, soldFor = 0, upgrades = 0, claims = 0,
	quests = 0, grades = 0, crafts = 0, girls = 0, coins = 0, trails = 0, steals = 0, hits = 0, stealTries = 0}
local activity = "starting"
local skip = setmetatable({}, {__mode = "k"}) -- pack model -> os.clock() until we leave it alone
local reported = {}
local function report(name, err)
	local key = name .. tostring(err)
	if not reported[key] then
		reported[key] = true
		warn("[card hub] " .. name .. ": " .. tostring(err))
	end
end

---------------------------------------------------------------- moving

-- ask the game to load the area around pos, but never wait on it for long:
-- RequestStreamAroundAsync can hang forever (it ignores its own time-out), so it runs on its own thread
local streamPending = false
local function streamAround(pos, maxWait)
	if streamPending then return false end -- one stuck request is enough: don't queue more behind it
	streamPending = true
	local done = false
	task.spawn(function()
		pcall(function() LocalPlayer:RequestStreamAroundAsync(pos, 2) end)
		done = true
		streamPending = false
	end)
	local started = os.clock()
	while not done and os.clock() - started < (maxWait or 1) do task.wait(0.03) end
	E()
	return done
end

-- instant move (the server accepts it); far trips load the destination first unless told not to
local function teleport(pos, lookAt, noStream)
	local root = rootPart()
	if not root then return end
	if not noStream and (pos - root.Position).Magnitude > 300 then streamAround(pos, 1.2) end
	root = rootPart()
	if not root then return end
	root.AssemblyLinearVelocity = Vector3.zero
	root.AssemblyAngularVelocity = Vector3.zero
	root.CFrame = lookAt and CFrame.new(pos, Vector3.new(lookAt.X, pos.Y, lookAt.Z)) or CFrame.new(pos)
	local hum = humanoid()
	if hum then hum:MoveTo(pos) end -- don't keep walking toward an older target
end

-- normal walking along a computed path; returns true on arrival (or when stopWhen() says so)
local function walkTo(goal, arrive, timeout, stopWhen)
	arrive = arrive or 3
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
		if stopWhen and stopWhen() then return true end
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
			while wi <= #wps and flat(wps[wi].Position - pos).Magnitude < 6 do wi += 1 end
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

local function moveTo(pos, arrive, lookAt)
	if teleportMode then
		teleport(pos, lookAt)
		task.wait(0.15)
		E()
		return true
	end
	return walkTo(pos, arrive or 3, 40)
end

-- a station at the spawn (sell stall, grade machine, ...): where its prompt is
local function stationPoint(name)
	local ok, p = pcall(function()
		local s = workspace.Map.Spawn.Stands:FindFirstChild(name)
		return s and s:FindFirstChild("PromptPoint", true).Position
	end)
	return ok and p or nil
end

local gradingActive = false -- a card is being graded: "home" is the grade machine until it's done

-- home: your treadmill, or the grade machine while grading (both inside spawn, so either one
-- delivers a carried pack, and both are close enough to your plot to place and open packs).
-- Teleporting home never waits for anything: not even when it's 8000 studs away.
local function goHome()
	local sp = standPoint()
	if gradingActive then
		local gp = stationPoint("GradeMachine")
		if gp then sp = gp + Vector3.new(0, 0.5, 0) end
	end
	if not sp then
		if teleportMode then teleport(Vector3.new(0, 3, -30), nil, true) else walkTo(Vector3.new(0, 3, -30), 3, 60) end
		return
	end
	local root = rootPart()
	if root and flat(sp - root.Position).Magnitude <= 2 then return end
	if teleportMode then
		teleport(sp, nil, true)
	else
		walkTo(sp, 1.5, 90)
	end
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

---------------------------------------------------------------- which pack next

-- walking only: the farthest location whose boss you can outrun (the game's own rule: its sign speed)
local freeWalkSpeed = 16
local function safeLocation()
	local best = 0
	for i = 1, 40 do
		local loc = Md.BossConfig and Md.BossConfig.Locations and Md.BossConfig.Locations[i]
		if not loc then break end
		local open = not (Cards.HiddenLocations and Cards.HiddenLocations[i])
		if open and freeWalkSpeed >= (loc.base or math.huge) * (1 + bossMargin / 100) then best = i end
	end
	return best
end

local function packPosition(m)
	if m:GetAttribute("State") == "Ground" then
		local okP, piv = pcall(m.GetPivot, m)
		if okP and #m:GetChildren() > 0 then return piv.Position end
	end
	local cf = m:GetAttribute("RestCFrame") or m:GetAttribute("BaseCFrame")
	if typeof(cf) == "CFrame" then return cf.Position end
	local okP, piv = pcall(m.GetPivot, m)
	return okP and piv.Position or nil
end

local function packAvailable(m)
	if not m.Parent then return false end
	local st = m:GetAttribute("State")
	return (st == "Pedestal" or st == "Ground") and (tonumber(m:GetAttribute("CarrierUserId")) or 0) == 0
end

local function inventoryRoom()
	return (attr("PacksCount") or 0) < (attr("InvPacksMax") or 125) - 1
end

-- packs only in daylight: at night the game drops its night walls and at dawn every pedestal resets, so
-- nothing is grabbed from dusk until the morning's packs are out - and no grab starts in the last moments
-- of the day either (one takes up to a second and would still be under way when night falls)
local function isNightTime()
	if workspace:GetAttribute("IsNight") == true then return true end
	local endsAt = tonumber(workspace:GetAttribute("PhaseEndsAt"))
	return endsAt ~= nil and endsAt - workspace:GetServerTimeNow() < 1.5
end

local function pickTarget()
	if not inventoryRoom() then return nil end
	if isNightTime() then return nil end
	local runtime = workspace:FindFirstChild("PackRuntime")
	if not runtime then return nil end
	local root = rootPart()
	local here = root and root.Position or Vector3.zero
	local maxLoc = teleportMode and math.huge or safeLocation()
	local now = os.clock()
	local best, bestScore
	for _, folder in ipairs(runtime:GetChildren()) do
		for _, m in ipairs(folder:GetChildren()) do
			local owner = m.Name:match("_(%d+)$")
			local wanted = (owner == nil and grabShared) or (owner == tostring(LocalPlayer.UserId) and grabPersonal)
			if wanted and m:GetAttribute("Rarity") and packAvailable(m) and (skip[m] or 0) < now then
				local loc = tonumber(m:GetAttribute("Loc")) or tonumber(m:GetAttribute("Location"))
				local order = rarityOrder(m:GetAttribute("Rarity"))
				if loc and loc <= maxLoc and order >= minRarity then
					local pos = packPosition(m)
					if pos then
						local dist = (pos - here).Magnitude
						local score
						if teleportMode then
							score = order * 1e6 - dist -- every grab takes ~1 s anywhere: best rarity first
						else
							score = (3 ^ order) / (dist / math.max(freeWalkSpeed, 16) * 2 + 3) -- value per second of running
						end
						if not bestScore or score > bestScore then
							best, bestScore = {model = m, rarity = m:GetAttribute("Rarity"), order = order, loc = loc, pos = pos}, score
						end
					end
				end
			end
		end
	end
	return best
end

local function findPrompt(m) return m.Parent and m:FindFirstChild("TakePrompt", true) end

-- standing height over the floor at x, z (packs on the ground sit lower than on a pedestal)
local groundParams = RaycastParams.new()
groundParams.FilterType = Enum.RaycastFilterType.Exclude
local function standHeight(x, z, aroundY)
	local c = character()
	groundParams.FilterDescendantsInstances = c and {c} or {}
	local hit = workspace:Raycast(Vector3.new(x, aroundY + 12, z), Vector3.new(0, -40, 0), groundParams)
	return hit and hit.Position.Y + 3 or aroundY - 1.6
end

local lastGrab = {} -- timings of the last grab, for the debug view

local function grabByTeleport(t)
	local m = t.model
	local packs0 = attr("PacksCount") or 0
	local base = packPosition(m) or t.pos
	local t0 = os.clock()
	-- no RequestStreamAroundAsync: it jams, and the pack streams in on its own within ~0.1 s of landing
	local sx, sz = base.X, base.Z - 4
	local spot = Vector3.new(sx, standHeight(sx, sz, base.Y), sz)
	local face = Vector3.new(base.X, spot.Y, base.Z)
	teleport(spot, base, true)
	local tLand = os.clock()
	local function holdSpot()
		local root = rootPart()
		if root and root.Position.Y < spot.Y - 3 then -- the floor isn't loaded yet: hold the spot instead of falling
			root.AssemblyLinearVelocity = Vector3.zero
			root.CFrame = CFrame.new(spot, face)
		end
	end
	local prompt
	waitUntil(function()
		holdSpot()
		prompt = findPrompt(m)
		return prompt ~= nil
	end, 2.5)
	E()
	local carried, tCarry = false, nil
	if prompt and prompt.Enabled and packAvailable(m) then
		-- the server checks the distance with the position it has for us, which trails the teleport:
		-- fire ~0.3 s after landing (earlier gets refused), then retry quickly until it says we carry it
		waitUntil(function() holdSpot() return os.clock() - tLand >= 0.3 end, 1)
		for attempt = 1, 3 do
			pcall(fireproximityprompt, prompt)
			E()
			if waitUntil(function() holdSpot() return attr("Carrying") == true end, 0.45) then
				carried, tCarry = true, os.clock()
				break
			end
			if not packAvailable(m) then break end
			prompt = findPrompt(m) or prompt
		end
	end
	goHome() -- the same frame the server says we have it
	local tHome = os.clock()
	if not carried then
		lastGrab = {result = prompt and "notaken" or "noprompt", total = tHome - t0}
		return false, lastGrab.result
	end
	local sp = standPoint()
	local delivered = waitUntil(function()
		local root = rootPart()
		if sp and root and root.Position.Y < sp.Y - 4 then -- plot area not loaded yet: stay put instead of falling
			root.AssemblyLinearVelocity = Vector3.zero
			root.CFrame = CFrame.new(sp)
		end
		return not attr("Carrying")
	end, 3)
	E()
	local ok = delivered and (attr("PacksCount") or 0) >= packs0
	lastGrab = {
		result = ok and "delivered" or "lost",
		load = tLand - t0, -- stream + teleport out
		take = tCarry - tLand, -- landing until the server says we carry it
		home = tHome - tCarry, -- carrying until we're back on the plot
		deliver = os.clock() - tHome, -- back on the plot until the pack is ours
		total = os.clock() - t0,
	}
	return ok, lastGrab.result
end

local function grabByWalking(t)
	local m = t.model
	local packs0 = attr("PacksCount") or 0
	local pos = packPosition(m) or t.pos
	walkTo(pos, 6, 120, function() return not packAvailable(m) end)
	if not packAvailable(m) then return false, "gone" end
	local prompt
	local s = os.clock()
	repeat
		prompt = findPrompt(m)
		if not prompt then walkTo(pos, 2, 2) end
	until prompt or os.clock() - s > 5 or not alive
	if not prompt then return false, "noprompt" end
	pcall(fireproximityprompt, prompt)
	E()
	s = os.clock()
	repeat task.wait(0.05) until attr("Carrying") or os.clock() - s > 1.5
	if not attr("Carrying") then return false, "notaken" end
	-- run straight back into spawn; the boss can't keep up at this location
	local root = rootPart()
	local entry = Vector3.new(math.clamp(root and root.Position.X or 0, -55, 55), 3, -15)
	walkTo(entry, 2, 150, function() return not attr("Carrying") end)
	s = os.clock()
	repeat task.wait(0.1) until not attr("Carrying") or os.clock() - s > 3
	E()
	local ok = (attr("PacksCount") or 0) > packs0
	return ok, ok and "delivered" or "lost"
end

---------------------------------------------------------------- plot: place, open, binder

local recentSpots = {} -- spots we just placed on (the server adds the pack a moment later)
local plotCapacity
local Pk = {}
function Pk.packSpots(existing)
	local A, F = PackPlacement.Area, PackPlacement.Footprint
	-- The server checks new packs against the ones already on the plot and stores positions as float32.
	-- A grid exactly on the footprint+gap boundary therefore reads as "taken" for about half of its
	-- neighbours (5.0 - 4.9999995 < 5.0), which used to stall the plot at roughly 56 of 89 packs.
	-- A little extra gap is still far below the 4.6 x 6.1 footprint, so the full 9 x 10 grid still fits.
	local gap = (PackPlacement.Gap or 0.4) + 0.15
	local stepX, stepZ = F.X + gap, F.Y + gap
	local startX, startZ = A.MinX + F.X / 2, A.MinDepth + F.Y / 2
	local maxX, maxZ = A.MaxX - F.X / 2 + 1e-4, A.MaxDepth - F.Y / 2 + 1e-4
	local spots = {}
	for row = 0, math.floor((maxZ - startZ) / stepZ + 1e-6) do -- front rows first
		local z = -(startZ + row * stepZ)
		for col = 0, math.floor((maxX - startX) / stepX + 1e-6) do
			local x = startX + col * stepX
			local ok, valid = pcall(PackPlacement.Check, x, z, existing)
			if ok and valid then table.insert(spots, {x, z}) end
		end
	end
	return spots
end

function Pk.occupiedSpots()
	local folder = plotPacksFolder()
	if not folder then return nil end
	local existing = {}
	for _, c in ipairs(folder:GetChildren()) do
		local x, z = c:GetAttribute("X"), c:GetAttribute("Z")
		if x and z then table.insert(existing, {X = x, Z = z}) end
	end
	local now = os.clock()
	for i = #recentSpots, 1, -1 do
		if now - recentSpots[i].at > 3 then table.remove(recentSpots, i) else table.insert(existing, {X = recentSpots[i].X, Z = recentSpots[i].Z}) end
	end
	return existing
end

function Pk.capacity()
	if not plotCapacity then plotCapacity = #Pk.packSpots({}) end
	return plotCapacity
end

function Pk.freeSpots()
	local existing = Pk.occupiedSpots()
	if not existing then return 0 end
	return #Pk.packSpots(existing)
end

function Pk.placePacks()
	local d = state()
	local list = {}
	for uid, p in pairs(d.Packs or {}) do
		if type(p) == "table" then
			local order = rarityOrder(p.Rarity)
			if order >= sellPacksBelow or not sellPacks then table.insert(list, {uid = tostring(uid), order = order}) end
		end
	end
	if #list == 0 then return end
	table.sort(list, function(a, b) return a.order > b.order end) -- best packs get the plot space
	local existing = Pk.occupiedSpots()
	if not existing then return end
	local spots = Pk.packSpots(existing)
	local scanned = false -- the fine scan is only paid for once the grid runs out
	for _, e in ipairs(list) do
		if not (alive and autoPlace) then return end
		if not nearPlot() then return end -- out grabbing: place when we're back
		local spot = table.remove(spots, 1)
		if not spot and not scanned then
			scanned = true
			-- Packs placed under an older layout can leave strips that no grid point fits into.
			-- Look for any legal position, but not again until the plot changes or twenty seconds pass
			-- (a full scan is a few thousand checks, not something to repeat every tick).
			if recentSpots.scanCount ~= #existing or os.clock() - (recentSpots.scanAt or 0) >= 20 then
				recentSpots.scanAt, recentSpots.scanCount = os.clock(), #existing
				local A, F = PackPlacement.Area, PackPlacement.Footprint
				local startX, startZ = A.MinX + F.X / 2, A.MinDepth + F.Y / 2
				local maxX, maxZ = A.MaxX - F.X / 2, A.MaxDepth - F.Y / 2
				for z = -startZ, -maxZ, -1 do
					for x = startX, maxX, 1 do
						local ok, valid = pcall(PackPlacement.Check, x, z, existing)
						if ok and valid then spot = {x, z} break end
					end
					if spot then break end
				end
			end
		end
		if not spot then return end
		local ok, reason = invoke("PlacePack", e.uid, spot[1], spot[2])
		if ok then
			stats.placed += 1
			table.insert(recentSpots, {X = spot[1], Z = spot[2], at = os.clock()})
			table.insert(existing, {X = spot[1], Z = spot[2]})
		elseif reason == "taken" then
			table.insert(recentSpots, {X = spot[1], Z = spot[2], at = os.clock()})
			table.insert(existing, {X = spot[1], Z = spot[2]})
		else
			if reason ~= "far" then report("place", reason) end
			return
		end
	end
end

local binderDirty, lastFill = true, 0
local sellNow = false -- set when the card inventory is full
local function openReady()
	local folder = plotPacksFolder()
	if not folder then return end
	for _, pk in ipairs(folder:GetChildren()) do
		if not (alive and autoOpen and nearPlot()) then return end
		if pk:GetAttribute("Ready") == true and pk:GetAttribute("OwnerUserId") == LocalPlayer.UserId and not pk:GetAttribute("Opening") then
			local ok, reason = invoke("OpenPack", pk:GetAttribute("Uid") or pk.Name)
			if ok then
				stats.opened += 1
				binderDirty = true
			elseif reason == "full" then
				sellNow = true
				return
			end
		end
	end
end

local function fillBinder()
	if not (binderDirty or os.clock() - lastFill > 60) then return end
	binderDirty, lastFill = false, os.clock()
	invoke("BinderAction", "FillBest")
end

---------------------------------------------------------------- rewards + index

local lastClaim = {}
local Rw = {}
function Rw.claimOnce(key, every, fn)
	if os.clock() - (lastClaim[key] or 0) < every then return end
	lastClaim[key] = os.clock()
	local ok = fn()
	if ok then stats.claims += 1 end
end

function Rw.claimRewards()
	if (attr("UnclaimedIndex") or 0) > 0 then
		Rw.claimOnce("index", 3, function()
			local d = state()
			local any = false
			for id in pairs(d.Index or {}) do
				if not (d.IndexClaimed and d.IndexClaimed[id]) then
					if invoke("ClaimIndex", id) then any = true end
				end
			end
			return any
		end)
	end
	if (attr("PlaytimeClaimable") or 0) > 0 then Rw.claimOnce("playtime", 5, function() return invoke("PlaytimeReward", "ClaimAll") end) end
	if (attr("DailyClaimable") or 0) > 0 then Rw.claimOnce("daily", 5, function() return invoke("DailyReward", "ClaimAll") end) end
	if (attr("SoloPassClaimable") or 0) > 0 then Rw.claimOnce("solo", 5, function() return invoke("SoloPass", "ClaimAll") end) end
	if (tonumber(attr("WheelSpins")) or 0) >= 1 then Rw.claimOnce("wheel", 6, function() return invoke("Wheel", "Spin") end) end
end

-- quests: finished daily / weekly quests, then pass tiers and the bonus level
function Rw.claimQuests()
	if not Md.QuestInfo then return end
	Rw.claimOnce("quests", 10, function()
		local q = state().Quests
		if type(q) ~= "table" then return false end
		local any = false
		for _, kind in ipairs({"Daily", "Weekly"}) do
			for i, entry in ipairs(q[kind] or {}) do
				local ok, _, done, claimed = G(Md.QuestInfo.EntryState, entry)
				if ok and done and not claimed and invoke("Quests", "Claim", kind, i) then
					any = true
					stats.quests += 1
				end
			end
		end
		q = state().Quests or q
		local okC, n = G(Md.QuestInfo.ClaimableCount, q)
		if okC and (tonumber(n) or 0) > 0 and invoke("Quests", "ClaimAll") then any = true end
		local okB, b = G(Md.QuestInfo.BonusReady, q)
		if okB and (tonumber(b) or 0) > 0 and invoke("Quests", "ClaimBonus") then any = true end
		return any
	end)
end

-- boss pass tiers you've reached, and the welcome-back gift
function Rw.claimPasses()
	if autoBossPass and Md.BossPassInfo and (attr("BossPassClaimable") or 0) > 0 then
		Rw.claimOnce("bosspass", 10, function()
			local d = state()
			local kills = tonumber(attr("BossKills")) or 0
			local claimed = (d.BossPass and d.BossPass.Claimed) or {}
			local any = false
			for _, tier in ipairs(Md.BossPassInfo.Tiers or {}) do
				local need = type(tier) == "table" and tonumber(tier.Kills)
				if need and need <= kills and not claimed[tostring(need)] and not claimed[need] then
					if invoke("BossPass", "Claim", need) then any = true end
				end
			end
			return any
		end)
	end
	if autoWelcome and attr("WelcomeBackGift") == true then
		Rw.claimOnce("welcome", 600, function() return invoke("ClaimWelcomeBack") end)
	end
end

-- how many copies of each card the craft recipes want (so selling leaves them alone). Counted over every
-- visible recipe once, which is every copy a full round of crafting would eat - so selling never takes one.
-- The Main ids matter as well: a recipe uses your best copy of its main, so those copies are kept too.
local Cf = {needCache = {}, mainCache = {}, needAt = 0, lastCheck = 0} -- one table instead of six locals (see the module comment)
function Cf.needs()
	if os.clock() - Cf.needAt < 60 then return Cf.needCache, Cf.mainCache end
	Cf.needAt = os.clock()
	local need, mains = {}, {}
	for _, col in ipairs((Md.CraftRecipes and Md.CraftRecipes.Collections) or {}) do
		local okH, hidden = G(Md.CraftRecipes.CollectionHidden, col.Id) -- it takes the collection's Id, not the table
		if not (okH and hidden) then
			for _, r in ipairs(col.List or {}) do
				local okR, rHidden = G(Md.CraftRecipes.RecipeHidden, r)
				if not (okR and rHidden) and type(r.Need) == "table" and r.Index then -- the same ones the craft loops over
					if r.Main then mains[r.Main] = true end
					for id, n in pairs(r.Need) do need[id] = (need[id] or 0) + (tonumber(n) or 0) end
				end
			end
		end
	end
	Cf.needCache, Cf.mainCache = need, mains
	return need, mains
end

---------------------------------------------------------------- selling

local lastSell = 0
local topCards -- your best cards by their own value (filled in further down, with the grading code)
local function favoriteUids(d)
	local set = {}
	if type(d.FavoriteCard) == "string" and d.FavoriteCard ~= "" then set[d.FavoriteCard] = true end
	if type(d.BinderFavs) == "table" then
		for _, v in pairs(d.BinderFavs) do if type(v) == "string" and v ~= "" then set[v] = true end end
	end
	return set
end

local function cardRarityOrder(card)
	local def = Cards.ById and Cards.ById[card.Id]
	return def and rarityOrder(def.Rarity) or 0
end

-- (kept up here too: selling picks which copy of a recipe's main to keep by its variation)
local function variationMult(v)
	local info = v and Cards.Variations and Cards.Variations[v]
	return info and tonumber(info.Income) or 1
end

local function sellLists()
	local d = state()
	local cards, packs = {}, {}
	if sellCards then
		local favs = favoriteUids(d)
		local keep, mains = Cf.needs() -- copies the recipes want: kept whether auto_craft is on or off
		local best = topCards and topCards().set or {} -- cards good enough for the binder once graded stay too
		local groups = {}
		for uid, c in pairs(d.Cards or {}) do
			if type(c) == "table" and (tonumber(c.Slot) or 0) == 0 and not c.Locked and not favs[uid] and not best[tostring(uid)] then
				local okP, price = pcall(Md.SellPrices.Card, c)
				groups[c.Id] = groups[c.Id] or {}
				table.insert(groups[c.Id], {
					uid = tostring(uid),
					mult = variationMult(c.Variation),
					price = (okP and tonumber(price)) or 0,
					order = cardRarityOrder(c),
					unclaimed = (d.Index and d.Index[c.Id] and not (d.IndexClaimed and d.IndexClaimed[c.Id])) or false,
				})
			end
		end
		local sell = {}
		for id, list in pairs(groups) do
			local quota = keep[id] or 0
			if quota > 0 then
				-- keep the copy a craft would use: the best variation for a recipe's main (it decides the
				-- result), then the cheapest copies for the rest of the quota - the costly copies stay sellable
				if mains[id] then
					local top = list[1]
					for _, e in ipairs(list) do
						if e.mult > top.mult or (e.mult == top.mult and e.price > top.price) then top = e end
					end
					top.stay = true
					quota -= 1
				end
				table.sort(list, function(a, b) return a.price < b.price end)
				local kept = 0
				for _, e in ipairs(list) do
					if kept >= quota then break end
					if not e.stay then e.stay = true kept += 1 end
				end
			end
			for _, e in ipairs(list) do
				if not e.stay and not e.unclaimed and e.order < keepCardsFrom then table.insert(sell, e) end
			end
		end
		table.sort(sell, function(a, b) return a.price > b.price end) -- the valuable surplus goes first
		for _, e in ipairs(sell) do table.insert(cards, e.uid) end
	end
	if sellPacks then
		local list = {}
		for uid, p in pairs(d.Packs or {}) do
			if type(p) == "table" then
				local ok, price = pcall(Md.SellPrices.Pack, p)
				table.insert(list, {uid = tostring(uid), price = ok and tonumber(price) or 0, order = rarityOrder(p.Rarity)})
			end
		end
		E()
		table.sort(list, function(a, b) return a.price < b.price end) -- cheapest go first
		local left = #list
		for _, e in ipairs(list) do
			if e.order < sellPacksBelow or left > keepPacks then
				table.insert(packs, e.uid)
				left -= 1
			end
		end
	end
	return cards, packs
end

local lastSellCheck = 0
local function sellDue()
	if not (sellCards or sellPacks) then return false end
	if os.clock() - lastSell < (sellNow and 3 or 25) then return false end
	if os.clock() - lastSellCheck < 2 then return false end -- pricing every pack is work: not every tick
	lastSellCheck = os.clock()
	local cards, packs = sellLists()
	local cardsMax = attr("InvCardsMax") or 250
	return #packs > 0 or #cards >= 15 or (#cards > 0 and (sellNow or (attr("CardsCount") or 0) >= cardsMax - 20)), cards, packs
end

local function doSell(cards, packs)
	lastSell = os.clock()
	sellNow = false
	local p = sellPoint()
	if not p then return end
	local root = rootPart()
	if root and (p - root.Position).Magnitude > 6 then
		if teleportMode then teleport(p) task.wait(0.3) else walkTo(p, 4, 40) end
		E()
	end
	local ok, reason, total = invoke("SellItems", cards, packs)
	if ok then
		stats.soldCards += #cards
		stats.soldPacks += #packs
		stats.soldFor += tonumber(total) or 0
	else
		report("sell", reason)
	end
end

---------------------------------------------------------------- upgrades

local lastUpgrade = 0
local function upgradePrice(kind)
	if kind == "Binder" then
		local lv = attr("BinderLevel") or 1
		local nextLv = Config.Binder and Config.Binder.Levels and Config.Binder.Levels[lv + 1]
		return nextLv and nextLv.Price
	elseif kind == "Treadmill" then
		local lv = attr("TreadmillLevel") or 0
		local nextLv = Config.Treadmill and Config.Treadmill.Levels and Config.Treadmill.Levels[lv + 1]
		return nextLv and nextLv.Price
	end
end

local function nextUpgrade()
	if os.clock() - lastUpgrade < 2 then return nil end
	local money = tonumber(attr("Money")) or 0
	local best, bestPrice
	for kind, on in pairs({Binder = upgradeBinder, Treadmill = upgradeTreadmill}) do
		local price = on and upgradePrice(kind)
		if price and price <= money and (not bestPrice or price < bestPrice) then best, bestPrice = kind, price end
	end
	return best, bestPrice
end

local upgradeFails = {}
local function doUpgrade(kind)
	lastUpgrade = os.clock()
	local plot = myPlot()
	local sign = plot and plot:FindFirstChild(kind .. "UpgradeSign")
	local root = rootPart()
	if sign and root then
		local cf = sign:GetPivot()
		if flat(cf.Position - root.Position).Magnitude > 18 then
			moveTo(cf.Position + cf.LookVector * 6 + Vector3.new(0, 3, 0), 4)
		end
	end
	local level0 = attr(kind .. "Level")
	fire("BuyUpgrade", kind)
	local s = os.clock()
	repeat task.wait(0.1) until attr(kind .. "Level") ~= level0 or os.clock() - s > 1.5
	E()
	if attr(kind .. "Level") ~= level0 then
		stats.upgrades += 1
		upgradeFails[kind] = 0
		return true
	end
	upgradeFails[kind] = (upgradeFails[kind] or 0) + 1
	if upgradeFails[kind] >= 3 then lastUpgrade = os.clock() + 30 end -- something's off: back off a while
	return false
end

---------------------------------------------------------------- extras at the spawn stations

local function goNear(point)
	local root = rootPart()
	if not point or (root and (point - root.Position).Magnitude <= 8) then return end
	if teleportMode then
		teleport(point + Vector3.new(0, 0.5, 0), nil, true)
		task.wait(0.25)
		E()
	else
		walkTo(point, 5, 40)
	end
end

local GRADE_RANK = {F = 1, E = 2, D = 3, C = 4, B = 5, A = 6, S = 7, SS = 8}
local GRADE_NAMES = {"F", "E", "D", "C", "B", "A", "S", "SS"}
local function gradeMult(g)
	local m = g and Cards.Grades and Cards.Grades[g]
	if type(m) == "table" then m = m.Income or m.Mult end
	return tonumber(m) or 1
end
-- what a card earns on its own, leaving its grade out (the game's own CardIncome with no grade): the
-- grading order uses this, so the best card goes first whatever grade it has rolled so far, and the order
-- doesn't change between rolls (which would leave a card half-graded on a bad roll while the bot moved on)
local function cardValue(c)
	local ok, v = G(Cards.CardIncome, c.Id, c.Variation, "")
	if ok and tonumber(v) then return tonumber(v) end
	local def = Cards.ById and Cards.ById[c.Id]
	return (def and tonumber(def.Income) or 0) * variationMult(c.Variation)
end

-- the cards that belong in the binder once graded: your best ones by their own value, as many as the
-- binder has slots - wherever they are now (a strong ungraded card in the inventory loses to a weaker
-- graded one in the binder until it gets its grade too). Grading works through these; selling skips them.
local topCache, topCacheAt = nil, 0
topCards = function() -- declared up by the selling code, which needs it too
	if topCache and os.clock() - topCacheAt < 10 then return topCache end
	local list = {}
	for uid, c in pairs(state().Cards or {}) do
		if type(c) == "table" then table.insert(list, {uid = tostring(uid), card = c, value = cardValue(c)}) end
	end
	-- best first; equal values keep a fixed order so grading sticks with one card
	table.sort(list, function(a, b)
		if a.value ~= b.value then return a.value > b.value end
		return a.uid < b.uid
	end)
	local slots = 6 + (tonumber(attr("BinderLevel")) or 1)
	local top, set = {}, {}
	for i = 1, math.min(slots, #list) do
		table.insert(top, list[i])
		set[list[i].uid] = true
	end
	topCache, topCacheAt = {list = top, set = set}, os.clock()
	return topCache
end

-- grading: a roll REPLACES the grade (it can go down), S is 0.3% a roll and guaranteed after 250.
-- So: best binder card first, roll until it reaches the target. Tokens alone are never spent on a card
-- that already has B or better (a handful of rolls would most likely drop it); cash rolls keep going.
local lastGradeCheck = 0
-- cash rolls come out of a budget: grade_share % of the cash you have, plus that share of your income
-- from then on, so the rest of your money is never touched and keeps growing. It's kept in a file, so a
-- server hop neither resets it to nothing nor hands out the share of your cash a second time.
local GRADE_BUDGET_FILE = "phosphor/cardhub_grade_budget.json"
local gradeBudget, gradeBudgetAt = nil, os.clock()
local function saveGradeBudget()
	pcall(function()
		writefile(GRADE_BUDGET_FILE, game:GetService("HttpService"):JSONEncode({budget = gradeBudget, at = os.time()}))
	end)
end
local function gradeBudgetNow()
	local income = tonumber(attr("IncomePerSecond")) or 0
	local money = tonumber(attr("Money")) or 0
	if not gradeBudget then
		local ok, saved = pcall(function()
			return game:GetService("HttpService"):JSONDecode(readfile(GRADE_BUDGET_FILE))
		end)
		if ok and type(saved) == "table" and tonumber(saved.budget) then
			-- income kept coming in while we were away (a hop takes seconds; at most an hour counts)
			local away = math.clamp(os.time() - (tonumber(saved.at) or os.time()), 0, 3600)
			gradeBudget = tonumber(saved.budget) + income * away * gradeShare / 100
		else
			gradeBudget = money * gradeShare / 100 -- the first time: this share of the cash you have
		end
		gradeBudgetAt = os.clock()
	end
	local now = os.clock()
	-- never more than the share of what you have now (spending elsewhere shrinks it too)
	gradeBudget = math.min(gradeBudget + income * (now - gradeBudgetAt) * gradeShare / 100, money * gradeShare / 100)
	gradeBudgetAt = now
	return gradeBudget
end
-- can this card be graded with cash at all? (within the per-roll cap, and a price the budget can reach)
local function cashAffordable(price)
	return price and price > 0 and price <= (tonumber(attr("Money")) or 0) * math.min(maxSpend, gradeShare) / 100
end

local function gradePlan()
	if not (autoGrade and Md.GradeInfo) then gradingActive = false return nil end
	if os.clock() - lastGradeCheck < 3 then return nil end
	lastGradeCheck = os.clock()
	local okU, unlocked = G(Md.GradeInfo.IsUnlocked, LocalPlayer)
	if okU and unlocked == false then gradingActive = false return nil end
	local tokens = tonumber(attr("GradeTokens")) or 0
	-- the cards that belong in the binder (best own value first, binder or inventory) still below the target;
	-- their grades come fresh from your data (the ranking is cached, grades change with every roll)
	local cards = state().Cards or {}
	local list = {}
	for _, e in ipairs(topCards().list) do
		local c = cards[e.uid]
		if type(c) == "table" and (GRADE_RANK[c.Grade or ""] or 0) < gradeTarget then
			table.insert(list, {uid = e.uid, card = c, value = e.value})
		end
	end
	for _, e in ipairs(list) do
		if gradeWithMoney then
			local ok, price = G(Md.GradeInfo.Price, e.card)
			if cashAffordable(ok and tonumber(price)) then gradingActive = true return e, tokens > 0 end
		end
		if tokens > 0 and (GRADE_RANK[e.card.Grade or ""] or 0) < GRADE_RANK.B then gradingActive = true return e, true end
	end
	gradingActive = false
	return nil
end

-- something better to do right now (a pack to grab, a carrier to rob)? Set further down, where both exist.
local urgentWork

-- grades at the machine and stays there: between cash rolls it waits right here for the budget.
-- Every few seconds it hands the loop back (new packs, coins, a sale) and returns true = come back here;
-- false = this card is done or can't go on (then home is the treadmill again).
local function doGrading(target, useToken)
	local point = stationPoint("GradeMachine")
	goNear(point)
	local started = os.clock()
	while alive and autoGrade and os.clock() - started < 6 do
		if urgentWork and urgentWork() then -- a new pack / a carrier: go, and come back here after
			lastGradeCheck = 0
			return true
		end
		local price
		if not useToken then -- a cash roll: within the per-roll cap, and paid from the income budget
			local okP, p = G(Md.GradeInfo.Price, target.card)
			price = okP and tonumber(p)
			if not cashAffordable(price) then gradingActive = false return false end
			if price > gradeBudgetNow() then
				activity = ("grading %s: saving up $%s of $%s"):format(tostring(target.card.Id), short(gradeBudget), short(price))
				task.wait(0.5)
				E()
				continue
			end
		end
		activity = ("grading %s (%s)"):format(tostring(target.card.Id), useToken and "tokens" or "cash")
		local ok, reason, grade = invoke("GradeCard", target.uid, useToken)
		if ok then
			stats.grades += 1
			if price then
				gradeBudget -= price
				saveGradeBudget()
			end
			if (GRADE_RANK[grade or ""] or 0) >= gradeTarget then
				Window:Notify(("graded %s to %s"):format(tostring(target.card.Id), tostring(grade)), "ok", 4)
				lastGradeCheck = 0 -- the next card right away, still here
				binderDirty = true -- it may beat a binder card now: refill the binder
				topCacheAt = 0
				return true
			end
		elseif reason == "far" then
			if point then teleport(point + Vector3.new(0, 0.5, 0), nil, true) end
		elseif reason == "cooldown" or reason == "busy" then
			task.wait(0.6)
		else
			if reason ~= "money" then report("grade", reason) end
			lastGradeCheck = os.clock() + 20
			gradingActive = false
			return false
		end
		task.wait(0.75)
		E()
		local c = (state().Cards or {})[target.uid]
		if not c then lastGradeCheck = 0 topCacheAt = 0 return true end -- it's gone (sold or crafted): pick another
		target.card = c
		if useToken and (tonumber(attr("GradeTokens")) or 0) <= 0 then
			if not gradeWithMoney then gradingActive = false return false end
			useToken = false
		end
	end
	lastGradeCheck = 0 -- still at it: plan again right away and come straight back here
	return true
end

-- trails multiply treadmill speed: wear the best one you own, buy a better one when it's cheap for you
local Tr = {lastCheck = 0}
function Tr.entries()
	local src = Md.TrailsInfo and (Md.TrailsInfo.List or Md.TrailsInfo.Trails or Md.TrailsInfo) or {}
	local out = {}
	for _, t in pairs(src) do
		if type(t) == "table" and t.Id and tonumber(t.Mult) then table.insert(out, t) end
	end
	return out
end
function Tr.plan()
	if not (equipBestTrail or buyTrails) or os.clock() - Tr.lastCheck < 10 then return nil end
	Tr.lastCheck = os.clock()
	local owned = state().Trails or {}
	local money = tonumber(attr("Money")) or 0
	local bestOwned, bestMult = nil, 0
	for _, t in ipairs(Tr.entries()) do
		if owned[t.Id] and t.Mult > bestMult then bestOwned, bestMult = t.Id, t.Mult end
	end
	if buyTrails then
		local buy, buyMult
		for _, t in ipairs(Tr.entries()) do
			local price = tonumber(t.Price or t.Cost)
			if not owned[t.Id] and price and price <= money * 0.25 and t.Mult > bestMult and (not buyMult or t.Mult > buyMult) then
				buy, buyMult = t.Id, t.Mult
			end
		end
		if buy then return "Buy", buy end
	end
	if equipBestTrail and bestOwned and attr("Trail") ~= bestOwned then return "Equip", bestOwned end
	return nil
end
function Tr.doTrail(action, id)
	goNear(stationPoint("TrailShop"))
	local ok, reason = invoke("TrailAction", action, id)
	if ok and action == "Buy" then
		stats.trails += 1
		Window:Notify("bought the " .. id .. " trail", "ok", 4)
		ok, reason = invoke("TrailAction", "Equip", id)
	end
	if not ok and reason ~= "owned" then
		report("trail", reason)
		Tr.lastCheck = os.clock() + 50
	end
end

-- crafting: when you hold every copy a recipe needs (binder, locked and favourite cards are never used)
function Cf.plan()
	if not (autoCraft and Md.CraftRecipes and Md.CraftRecipes.Collections) or os.clock() - Cf.lastCheck < 20 then return nil end
	Cf.lastCheck = os.clock()
	local d = state()
	local favs = favoriteUids(d)
	local best = topCards().set -- cards that belong in the binder are never crafted away
	local free = {}
	for uid, c in pairs(d.Cards or {}) do
		if type(c) == "table" and (tonumber(c.Slot) or 0) == 0 and not c.Locked and not favs[uid] and not best[tostring(uid)] then
			free[c.Id] = free[c.Id] or {}
			table.insert(free[c.Id], {uid = tostring(uid), v = variationMult(c.Variation)})
		end
	end
	for _, col in ipairs(Md.CraftRecipes.Collections) do
		local okH, hidden = G(Md.CraftRecipes.CollectionHidden, col.Id) -- it takes the collection's Id, not the table
		if not (okH and hidden) then
			for _, r in ipairs(col.List or {}) do
				local okR, rHidden = G(Md.CraftRecipes.RecipeHidden, r)
				if not (okR and rHidden) and type(r.Need) == "table" and r.Index then
					local ready = true
					for id, n in pairs(r.Need) do
						if not free[id] or #free[id] < (tonumber(n) or 0) then ready = false break end
					end
					if ready then
						-- the main card's copy decides the result: use your best one; plain copies for the rest
						local uids, used = {}, {}
						local main = r.Main
						if main and free[main] then
							table.sort(free[main], function(a, b) return a.v > b.v end)
							table.insert(uids, free[main][1].uid)
							used[free[main][1].uid] = true
						end
						for id, n in pairs(r.Need) do
							local list = free[id]
							table.sort(list, function(a, b) return a.v < b.v end)
							local want = (tonumber(n) or 0) - (id == main and 1 or 0)
							for _, e in ipairs(list) do
								if want <= 0 then break end
								if not used[e.uid] then
									table.insert(uids, e.uid)
									used[e.uid] = true
									want -= 1
								end
							end
						end
						return r, uids
					end
				end
			end
		end
	end
	return nil
end
function Cf.doCraft(r, uids)
	goNear(stationPoint("CraftTable"))
	local ok, reason, result = invoke("Craft", r.Index, uids)
	if ok then
		stats.crafts += 1
		binderDirty = true
		Cf.needAt = 0
		Window:Notify(("crafted %s"):format(tostring(type(result) == "table" and result.Id or r.Id)), "ok", 4)
	else
		report("craft " .. tostring(r.Id), reason)
		Cf.lastCheck = os.clock() + 120
	end
end

-- girl cases: free ones whenever the station has some for you; paid chests only if you allow it
local Gr = {keyList = nil, last = 0} -- (again: one table instead of five locals, see above)
function Gr.keys()
	if Gr.keyList then return Gr.keyList end
	Gr.keyList = {}
	for k, v in pairs((Md.GirlCaseInfo and Md.GirlCaseInfo.CaseByKey) or {}) do
		table.insert(Gr.keyList, {key = tostring(k), price = type(v) == "table" and tonumber(v.Price) or nil})
	end
	table.sort(Gr.keyList, function(a, b) return (a.price or 0) < (b.price or 0) end)
	return Gr.keyList
end
function Gr.due()
	return (freeGirlCases or buyGirlChests) and Md.GirlCaseInfo ~= nil and os.clock() - Gr.last > 90
end
function Gr.doGirls()
	Gr.last = os.clock()
	goNear(stationPoint("GirlCaseStation"))
	for _, c in ipairs(Gr.keys()) do
		if freeGirlCases then
			for _ = 1, 10 do -- keep opening while the server hands out free ones
				if not invoke("Girls", "OpenFree", c.key) then break end
				stats.girls += 1
			end
		end
		if buyGirlChests and c.price and c.price <= (tonumber(attr("Money")) or 0) * maxSpend / 100 then
			if invoke("Girls", "Open", c.key, 1) then stats.girls += 1 end
		end
	end
end

-- token rain: stand next to each coin and the game picks it up itself (within 7 studs) - but only once
-- it has landed: the game's own script keeps every coin's state (wait -> fall -> ground -> pending) and
-- only picks up "ground" coins, so going for a falling one is a wasted trip
-- (one table, not seven locals: the executor's 200-local cap - see the module comment above)
local Cn = {
	skip = setmetatable({}, {__mode = "k"}),
	list = nil, -- TokenRainClient's own list: id -> {state, part, pos, ...}
	listTried = -math.huge,
	ray = RaycastParams.new(),
}
Cn.ray.FilterType = Enum.RaycastFilterType.Exclude

function Cn.gameTable()
	if Cn.list then return Cn.list end
	if os.clock() - Cn.listTried < 30 then return nil end -- scanning memory is work: not every tick
	Cn.listTried = os.clock()
	for _, f in ipairs(getgc(false)) do
		if type(f) == "function" and islclosure(f) and debug.info(f, "n") == "add"
			and (debug.info(f, "s") or ""):find("TokenRainClient") then
			local ok, t = pcall(debug.getupvalue, f, 1)
			if ok and type(t) == "table" then Cn.list = t break end
		end
	end
	E()
	return Cn.list
end

function Cn.parts()
	local list, now = {}, os.clock()
	local t = Cn.gameTable()
	if t then
		for _, rec in pairs(t) do
			local part = type(rec) == "table" and rec.part
			if rec.state == "ground" and part and part.Parent and (Cn.skip[part] or 0) < now then table.insert(list, part) end
		end
		return list
	end
	-- the game changed and its list is gone: a visible coin within 4 studs of the floor counts as landed
	local folder = workspace:FindFirstChild("TokenRainCoins")
	if not folder then return list end
	local c = character()
	Cn.ray.FilterDescendantsInstances = {folder, c}
	for _, m in ipairs(folder:GetChildren()) do
		local part = m:IsA("BasePart") and m or m:FindFirstChildWhichIsA("BasePart", true)
		if part and part.Transparency < 1 and (Cn.skip[part] or 0) < now then
			local hit = workspace:Raycast(part.Position, Vector3.new(0, -6, 0), Cn.ray)
			if hit and part.Position.Y - hit.Position.Y <= 4 then table.insert(list, part) end
		end
	end
	return list
end

function Cn.pick(parts)
	local root = rootPart()
	if not root then return end
	table.sort(parts, function(a, b) return (a.Position - root.Position).Magnitude < (b.Position - root.Position).Magnitude end)
	for i = 1, math.min(#parts, 4) do -- a few at a time, so new packs / carriers get looked at in between
		local part = parts[i]
		if not (alive and autoCoins) then break end
		if part.Parent and part.Transparency < 1 then
			teleport(part.Position + Vector3.new(0, 1, 0), nil, true)
			if waitUntil(function() return not part.Parent or part.Transparency >= 1 end, 0.6) then
				stats.coins += 1
			else
				Cn.skip[part] = os.clock() + 15 -- not ours to pick (yet): leave it a while
			end
		end
	end
	goHome()
end

---------------------------------------------------------------- auto steal
-- Players carrying a pack can be hit: they drop it on the ground and anyone can take it. The game's
-- rules (WeaponService): 0.8 s between swings, the weapon in hand, not while you carry a pack yourself,
-- nobody inside spawn (safe zone), reach = 6 studs + the weapon's range + 2.5, in a 150 degree cone in
-- front of you (any direction within 3.5 studs), at most 7 studs apart in height.

local function inSpawn(pos)
	if Md.WorldLayout and Md.WorldLayout.IsInSpawn then
		local ok, res = pcall(Md.WorldLayout.IsInSpawn, pos)
		if ok then return res == true end
	end
	return pos.Z < 0 and pos.Z > -180 and math.abs(pos.X) < 250
end

local friendCache = {}
local function isFriend(p)
	local known = friendCache[p.UserId]
	if known == nil then
		friendCache[p.UserId] = "checking"
		task.spawn(function()
			local ok, res = pcall(LocalPlayer.IsFriendsWith, LocalPlayer, p.UserId)
			friendCache[p.UserId] = ok and res == true
		end)
		return true -- not sure yet: leave them alone this round
	end
	return known ~= false
end

local stealSkip = setmetatable({}, {__mode = "k"}) -- player -> os.clock() until we leave them alone
local function stealTargets()
	local list = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p ~= LocalPlayer and p:GetAttribute("Carrying") == true and p:GetAttribute("Down") ~= true and (stealSkip[p] or 0) < os.clock() then
			local order = rarityOrder(p:GetAttribute("CarryRarity"))
			local proot = p.Character and p.Character:FindFirstChild("HumanoidRootPart")
			if proot and order >= stealMinRarity and not inSpawn(proot.Position) and not (stealSkipFriends and isFriend(p)) then
				table.insert(list, {player = p, order = order, rarity = p:GetAttribute("CarryRarity")})
			end
		end
	end
	table.sort(list, function(a, b) return a.order > b.order end)
	return list
end

local function weaponTool()
	for _, holder in ipairs({character(), LocalPlayer:FindFirstChildOfClass("Backpack")}) do
		if holder then
			for _, t in ipairs(holder:GetChildren()) do
				if t:IsA("Tool") and t:GetAttribute("Kind") == "Weapon" then return t end
			end
		end
	end
end

-- the pack a hit knocked loose: lying on the ground near where the carrier was
local function droppedPackNear(pos)
	local runtime = workspace:FindFirstChild("PackRuntime")
	if not runtime then return nil end
	local best, bestD
	for _, folder in ipairs(runtime:GetChildren()) do
		for _, m in ipairs(folder:GetChildren()) do
			if m:GetAttribute("State") == "Ground" and (tonumber(m:GetAttribute("CarrierUserId")) or 0) == 0 then
				local p = packPosition(m)
				local d = p and (p - pos).Magnitude
				if d and d < 40 and (not bestD or d < bestD) then best, bestD = m, d end
			end
		end
	end
	return best
end

-- how far ahead of where we see a runner the server has them, in seconds of their speed: our ping plus
-- Roblox's smoothing of other players' movement. Starts at 0.12 s and moves toward every lead that hits.
local stealLead = 0.12
local LEAD_TRIES = {0, -0.06, 0.06, -0.12, 0.12}
local stealLog = {} -- the last few attempts, for H.stealLog()

local function doSteal(t)
	local victim = t.player
	local weapon = weaponTool()
	local hum = humanoid()
	if not (weapon and hum) then return false, "no weapon" end
	stats.stealTries += 1
	if weapon.Parent ~= character() then
		hum:EquipTool(weapon)
		task.wait(0.15)
		E()
	end
	local hit = false
	local conn = Remotes.WeaponHit.OnClientEvent:Connect(function(attackerId, targetId)
		if attackerId == LocalPlayer.UserId and targetId == victim.UserId then hit = true end
	end)
	local started, lastSwing, lastPos = os.clock(), 0, nil
	local firstSwingAt = os.clock() + 0.15 -- the server has to see us next to them before the first swing lands
	local swings, swingLead, speedAtSwing = 0, nil, 0
	while alive and autoSteal and os.clock() - started < 4 do
		if not victim.Parent or victim:GetAttribute("Carrying") ~= true then break end -- dropped it (or delivered)
		local vroot = victim.Character and victim.Character:FindFirstChild("HumanoidRootPart")
		local root = rootPart()
		if not (vroot and root) or inSpawn(vroot.Position) then break end -- safe in spawn now
		lastPos = vroot.Position
		local v = vroot.AssemblyLinearVelocity
		local flatV = Vector3.new(v.X, 0, v.Z)
		local speed = flatV.Magnitude
		local dir = speed > 2 and flatV.Unit or Vector3.new(vroot.CFrame.LookVector.X, 0, vroot.CFrame.LookVector.Z).Unit
		-- the server checks the hit against ITS copy of them, which is further along their run than what we
		-- see (other players' movement reaches us about 0.1 s late). Stand where the server has them, a
		-- stud past it, facing back at them; each swing tries a slightly different lead around the learned one
		local lead = math.clamp(stealLead + LEAD_TRIES[swings % #LEAD_TRIES + 1], 0, 0.4)
		local spot = vroot.Position + flatV * lead + dir * 1
		root.AssemblyLinearVelocity = Vector3.zero
		root.CFrame = CFrame.lookAt(spot, spot - dir)
		if os.clock() >= firstSwingAt and os.clock() - lastSwing >= 0.85
			and attr("Carrying") ~= true and attr("Down") ~= true and attr("Stunned") ~= true then
			lastSwing = os.clock()
			swings += 1
			swingLead, speedAtSwing = lead, speed
			if weapon.Parent ~= character() then hum:EquipTool(weapon) end
			fire("Swing")
		end
		RunService.Heartbeat:Wait()
	end
	-- the hit message can come in just after the pack drops: give it a moment, or a hit goes unlearned
	if swings > 0 and victim:GetAttribute("Carrying") ~= true then waitUntil(function() return hit end, 0.4) end
	conn:Disconnect()
	E()
	pcall(function() hum:UnequipTools() end)
	if hit then
		stats.hits += 1
		-- learn: the lead that just worked is close to the real lag
		if swingLead then stealLead = stealLead * 0.5 + swingLead * 0.5 end
	end
	table.insert(stealLog, ("%s %s at %d studs/s: %d swings, %s (lead now %.2fs)"):format(
		rarityName(t.order), hit and "HIT" or "miss", math.floor(speedAtSwing), swings,
		swingLead and ("last lead %.2fs"):format(swingLead) or "no swing", stealLead))
	if #stealLog > 10 then table.remove(stealLog, 1) end
	if victim:GetAttribute("Carrying") == true or not lastPos then
		stealSkip[victim] = os.clock() + 8 -- out of reach this time: someone else next
		goHome()
		return false, "missed"
	end
	-- it's on the ground now (if the hit was ours, or it was delivered: then there's nothing to find)
	local pack
	waitUntil(function() pack = droppedPackNear(lastPos) return pack ~= nil end, 1.2)
	if not pack then goHome() return false, hit and "pack not found" or "delivered" end
	local ok, why = grabByTeleport({model = pack, pos = packPosition(pack), order = rarityOrder(pack:GetAttribute("Rarity")), loc = tonumber(pack:GetAttribute("Loc")) or 0})
	if ok then
		stats.steals += 1
		Window:Notify(("stole a %s pack from %s"):format(rarityName(rarityOrder(pack:GetAttribute("Rarity"))), victim.DisplayName), "ok", 4)
	end
	return ok, why
end

-- checked between grading rolls: a pack to grab or a carrier to rob comes first
urgentWork = function()
	if autoSteal and teleportMode and #stealTargets() > 0 then return true end
	return autoGrab and pickTarget() ~= nil
end

---------------------------------------------------------------- the main loops

local function brainStep()
	local hum, root = humanoid(), rootPart()
	if not (hum and root) or hum.Health <= 0 then activity = "waiting for character" return end
	if attr("Down") or attr("Stunned") or attr("Ragdoll") or attr("MonsterStun") then activity = "stunned" return end
	if not attr("Carrying") and not attr("OnTreadmill") then freeWalkSpeed = math.max(16, hum.WalkSpeed) end

	-- a pack in hand (also one you picked up yourself): bring it home first
	if attr("Carrying") then
		activity = "delivering"
		goHome()
		return
	end

	-- someone running home with a pack: it's only out there for a few seconds
	if autoSteal and teleportMode then
		local targets = stealTargets()
		if #targets > 0 then
			local t = targets[1]
			activity = ("stealing a %s pack from %s"):format(rarityName(t.order), t.player.DisplayName)
			doSteal(t)
			return
		end
	end

	-- token rain coins don't last: next
	if autoCoins and teleportMode then
		local parts = Cn.parts()
		if #parts > 0 then
			activity = ("collecting %d rain coins"):format(#parts)
			Cn.pick(parts)
			return
		end
	end

	if autoGrab then
		local t = pickTarget()
		if t then
			activity = ("grabbing %s pack at L%d"):format(rarityName(t.order), t.loc)
			if t.order >= 8 then
				Window:Notify(("%s pack at L%d - grabbing it"):format(rarityName(t.order), t.loc), "ok", 5)
			end
			local ok, why
			if teleportMode then ok, why = grabByTeleport(t) else ok, why = grabByWalking(t) end
			if ok then
				stats.grabbed += 1
			else
				stats.failed += 1
				skip[t.model] = os.clock() + (why == "gone" and 5 or 30)
			end
			return
		end
	end

	local due, cards, packs = sellDue()
	if due then
		activity = ("selling %d cards, %d packs"):format(#cards, #packs)
		doSell(cards, packs)
		goHome()
		return
	end

	if upgradeBinder or upgradeTreadmill then
		local kind, price = nextUpgrade()
		if kind then
			activity = ("buying %s upgrade ($%s)"):format(kind:lower(), short(price))
			doUpgrade(kind)
			return
		end
	end

	-- extras at the spawn stations (each a short visit, so new packs never wait long);
	-- the quick ones first, grading last (it can go on for a long time)
	local trailAction, trailId = Tr.plan()
	if trailAction then
		activity = ("trail: %s %s"):format(trailAction:lower(), trailId)
		Tr.doTrail(trailAction, trailId)
		goHome()
		return
	end
	local recipe, uids = Cf.plan()
	if recipe then
		activity = ("crafting %s"):format(tostring(recipe.Id))
		Cf.doCraft(recipe, uids)
		goHome()
		return
	end
	if Gr.due() then
		activity = "girl cases"
		Gr.doGirls()
		goHome()
		return
	end
	local target, useToken = gradePlan()
	if target then
		activity = ("grading %s (%s)"):format(tostring(target.card.Id), useToken and "tokens" or "cash")
		if not doGrading(target, useToken) then goHome() end
		return
	end

	if autoTreadmill then
		activity = "training on the treadmill"
		goHome()
		return
	end
	activity = "idle"
end

local function choresStep()
	if autoOpen then openReady() end
	if autoPlace then Pk.placePacks() end
	if autoBinder then fillBinder() end
	if autoRewards then Rw.claimRewards() end
	if autoQuests then Rw.claimQuests() end
	Rw.claimPasses()
end

---------------------------------------------------------------- UI

Window = Phosphor:CreateWindow({
	Name = "card_hub",
	ConfigName = "cardhub", -- workspace/phosphor/cardhub_<slot>.json
	-- what auto_reload runs after a teleport: the latest version from GitHub (?t= skips GitHub's
	-- 5-minute cache, which would otherwise hand out the previous version right after an update)
	Reload = 'loadstring(game:HttpGet("https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/main/games/StealAnAnimeGirlCard.lua?t=" .. os.time()))()',
	HideKey = Enum.KeyCode.RightShift,
	Width = 470,
	Height = 520,
})
-- the controls live in H (also the debug handle) and the live labels in UI: Luau allows only
-- 200 locals per function, and this file's top level is close to that already
getgenv().__cardhub = {}
local H = getgenv().__cardhub
local UI = {}

-- a rarity slider with a line under it that names the chosen rarity (the numbers alone mean nothing)
local function raritySlider(tab, o, describe)
	local label
	local apply = o.Callback
	o.Callback = function(v)
		apply(v)
		if label then label.Text = describe(v) end
	end
	tab:Slider(o)
	label = tab:Label("")
	return function(v) label.Text = describe(v) end
end

do
	local Farm = Window:Tab("farm")
	Farm:Section("packs")
	H.grab = Farm:Toggle({Name = "auto_grab", Desc = "grabs packs and brings them home", Default = true, Callback = function(on) autoGrab = on end})
	H.teleport = Farm:Toggle({Name = "teleport", Desc = "instant grabs anywhere (off = walk, safe spots only)", Default = true, Callback = function(on) teleportMode = on end})
	H.personal = Farm:Toggle({Name = "my_packs", Desc = "your own packs in L1 + L2", Default = true, Callback = function(on) grabPersonal = on end})
	H.shared = Farm:Toggle({Name = "shared_packs", Desc = "the shared pedestals from L3 on", Default = true, Callback = function(on) grabShared = on end})
	raritySlider(Farm, {Name = "min_rarity", Desc = "rarest packs only? (name below)", Min = 1, Max = 11, Step = 1, Default = 1,
		Callback = function(v) minRarity = v end}, function(v)
		return v <= 1 and "  -> grabs every pack" or ("  -> grabs %s packs and rarer"):format(rarityName(v))
	end)(minRarity) -- name the value set right now (saved settings may arrive before the label exists)
	Farm:Label("  1 common · 2 uncommon · 3 rare · 4 epic · 5 legendary · 6 mythic")
	Farm:Label("  7 arcane · 8 secret · 9 eternal · 10 divine · 11 op")

	Farm:Section("steal (teleport mode)")
	H.steal = Farm:Toggle({Name = "auto_steal", Desc = "hits players carrying a pack, takes it home", Default = false, Callback = function(on) autoSteal = on end})
	raritySlider(Farm, {Name = "steal_min_rarity", Desc = "only packs this rare (name below)", Min = 1, Max = 11, Step = 1, Default = 5,
		Callback = function(v) stealMinRarity = v end}, function(v)
		return v <= 1 and "  -> steals any pack" or ("  -> steals %s packs and rarer"):format(rarityName(v))
	end)(stealMinRarity)
	H.stealFriends = Farm:Toggle({Name = "skip_friends", Desc = "leaves your friends alone", Default = true, Callback = function(on) stealSkipFriends = on end})

	Farm:Section("plot")
	H.place = Farm:Toggle({Name = "auto_place", Desc = "puts packs on free spots, best first", Default = true, Callback = function(on) autoPlace = on end})
	H.open = Farm:Toggle({Name = "auto_open", Desc = "opens packs when they're ready", Default = true, Callback = function(on) autoOpen = on end})
	H.binder = Farm:Toggle({Name = "auto_binder", Desc = "best cards into the binder", Default = true, Callback = function(on) autoBinder = on end})

	Farm:Section("selling")
	H.sellCards = Farm:Toggle({Name = "sell_cards", Desc = "spares the binder and the craft recipes don't want", Default = true, Callback = function(on) sellCards = on end})
	raritySlider(Farm, {Name = "keep_cards_from", Desc = "never sell cards this rare (name below)", Min = 2, Max = 13, Step = 1, Default = 8,
		Callback = function(v) keepCardsFrom = v end}, function(v)
		return ("  -> keeps %s cards and rarer, sells the rest"):format(rarityName(v))
	end)(keepCardsFrom)
	H.sellPacks = Farm:Toggle({Name = "sell_packs", Desc = "surplus packs, cheapest first", Default = true, Callback = function(on) sellPacks = on end})
	Farm:Slider({Name = "keep_packs", Desc = "spare packs for free plot spots", Min = 0, Max = 120, Step = 5, Default = 30, Callback = function(v) keepPacks = v end})
	raritySlider(Farm, {Name = "sell_packs_below", Desc = "sell instead of opening (name below)", Min = 1, Max = 8, Step = 1, Default = 1,
		Callback = function(v) sellPacksBelow = v end}, function(v)
		return v <= 1 and "  -> opens every pack" or ("  -> sells packs below %s right away"):format(rarityName(v))
	end)(sellPacksBelow)

	Farm:Section("live")
	UI.status = Farm:Label("status: -")
	UI.money = Farm:Label("money: -")
	UI.speed = Farm:Label("speed: -")
	UI.packs = Farm:Label("packs: -")
	UI.session = Farm:Label("session: -")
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
	local Progress = Window:Tab("progress")
	Progress:Section("upgrades (cheapest first, cash only)")
	H.upBinder = Progress:Toggle({Name = "upgrade_binder", Desc = "more binder slots = more income", Default = true, Callback = function(on) upgradeBinder = on end})
	H.upTreadmill = Progress:Toggle({Name = "upgrade_treadmill", Desc = "more speed per step", Default = true, Callback = function(on) upgradeTreadmill = on end})
	UI.next = Progress:Label("next: -")
	Progress:Section("rewards")
	H.rewards = Progress:Toggle({Name = "claim_rewards", Desc = "index, playtime, daily, pass, wheel", Default = true, Callback = function(on) autoRewards = on end})
	Progress:Section("training")
	H.treadmill = Progress:Toggle({Name = "treadmill", Desc = "stands on your treadmill when idle", Default = true, Callback = function(on) autoTreadmill = on end})
	Progress:Slider({Name = "boss_margin", Desc = "walk mode: % faster than the boss", Min = 0, Max = 30, Step = 1, Default = 3, Callback = function(v) bossMargin = v end})
	Progress:Section("afk")
	H.afk = Progress:Toggle({Name = "anti_afk", Desc = "no idle kick / afk rejoin", Default = true, Callback = setAntiAfk})
end
setAntiAfk(true)

do
	local Extras = Window:Tab("extras")
	Extras:Section("quests + passes")
	H.quests = Extras:Toggle({Name = "quests", Desc = "claims finished quests, pass tiers, bonus", Default = true, Callback = function(on) autoQuests = on end})
	H.bossPass = Extras:Toggle({Name = "boss_pass", Desc = "claims boss pass tiers you reached", Default = true, Callback = function(on) autoBossPass = on end})
	H.welcome = Extras:Toggle({Name = "welcome_back", Desc = "claims the welcome-back gift", Default = true, Callback = function(on) autoWelcome = on end})

	Extras:Section("grading (grade machine)")
	H.grade = Extras:Toggle({Name = "auto_grade", Desc = "best binder cards first, tokens first", Default = true, Callback = function(on) autoGrade = on end})
	H.gradeCash = Extras:Toggle({Name = "grade_with_cash", Desc = "keeps rolling with cash after tokens", Default = true, Callback = function(on) gradeWithMoney = on end})
	raritySlider(Extras, {Name = "grade_target", Desc = "roll until this grade (name below)", Min = 5, Max = 8, Step = 1, Default = 6,
		Callback = function(v) gradeTarget = v end}, function(v)
		local odds = ({[5] = "1.75x, ~9 rolls", [6] = "2.25x, ~30 rolls", [7] = "3x, ~286 rolls (sure at 250)", [8] = "5x, ~2000 rolls"})[v] or "?"
		return ("  -> rolls until %s or better (%s a card)"):format(GRADE_NAMES[v] or "?", odds)
	end)(gradeTarget)
	Extras:Slider({Name = "grade_share", Desc = "% of your cash + income grading may use", Min = 5, Max = 100, Step = 5, Default = 50, Callback = function(v) gradeShare = v end})
	Extras:Slider({Name = "max_spend", Desc = "% of cash one roll / chest may cost", Min = 1, Max = 25, Step = 1, Default = 2, Callback = function(v) maxSpend = v end})

	Extras:Section("shops + collections")
	H.trailEquip = Extras:Toggle({Name = "best_trail", Desc = "wears your best trail (treadmill speed)", Default = true, Callback = function(on) equipBestTrail = on end})
	H.trailBuy = Extras:Toggle({Name = "buy_trails", Desc = "buys a better trail at <= 25% of your cash", Default = true, Callback = function(on) buyTrails = on end})
	H.craft = Extras:Toggle({Name = "auto_craft", Desc = "crafts recipes once you hold every copy (selling leaves those copies alone either way)", Default = true, Callback = function(on) autoCraft = on end})
	H.girlsFree = Extras:Toggle({Name = "free_girl_cases", Desc = "opens the free girl cases", Default = true, Callback = function(on) freeGirlCases = on end})
	H.girlsBuy = Extras:Toggle({Name = "buy_girl_chests", Desc = "buys chests within max_spend", Default = false, Callback = function(on) buyGirlChests = on end})

	Extras:Section("events")
	H.coins = Extras:Toggle({Name = "token_rain", Desc = "collects the rain coins (teleport mode)", Default = true, Callback = function(on) autoCoins = on end})
	UI.extras = Extras:Label("extras: -")
end

H.stats = stats
H.lastGrab = function() return lastGrab end
H.stealLog = function() return stealLog end
H.sellPlan = sellLists -- what the next sale would take (cards, packs); needs = copies the recipes keep
H.craftNeeds = Cf.needs
-- one teleport grab of the best pack at or above `order` (pause auto_grab + treadmill first, or the loop moves you)
H.grabOnce = function(order)
	local saved = minRarity
	minRarity = order or 1
	local t = pickTarget()
	minRarity = saved
	if not t then return "no pack to grab" end
	local ok, why = grabByTeleport(t)
	return ("%s L%d: %s (%s)"):format(t.rarity, t.loc, tostring(ok), tostring(why))
end
H.debug = function()
	local t = pickTarget()
	return {
		activity = activity, safeLoc = safeLocation(), walkSpeed = freeWalkSpeed,
		target = t and (("%s L%d %s"):format(t.rarity, t.loc, t.model.Name)) or "none",
		plotPacks = #(plotPacksFolder() and plotPacksFolder():GetChildren() or {}),
		plotCapacity = Pk.capacity(), plotFree = Pk.freeSpots(),
		settings = ("grab=%s tp=%s minR=%d keepCards=%d keepPacks=%d sellBelow=%d"):format(tostring(autoGrab), tostring(teleportMode), minRarity, keepCardsFrom, keepPacks, sellPacksBelow),
	}
end

local function locationAt(speed)
	local best = 0
	for i = 1, 40 do
		local v = Config.Boss and Config.Boss.MinSpeed and Config.Boss.MinSpeed[i]
		if not v then break end
		if speed >= v then best = i end
	end
	return best
end

local function infoStep()
	local money = tonumber(attr("Money")) or 0
	local speed = tonumber(attr("Speed")) or 0
	local folder = plotPacksFolder()
	local onPlot, ready = 0, 0
	if folder then
		for _, pk in ipairs(folder:GetChildren()) do
			onPlot += 1
			if pk:GetAttribute("Ready") then ready += 1 end
		end
	end
	UI.status.Text = "status: " .. activity .. (isNightTime() and " · night: packs wait for the morning" or "")
	UI.money.Text = ("money: $%s · +$%s/s · binder %s/%s"):format(short(money), short(attr("IncomePerSecond")), tostring(attr("BinderCount") or "?"), tostring(6 + (attr("BinderLevel") or 1)))
	local loc = locationAt(speed)
	local nextMin = Config.Boss and Config.Boss.MinSpeed and Config.Boss.MinSpeed[loc + 1]
	UI.speed.Text = ("speed: %s · walk %.0f · L%d%s"):format(short(speed), freeWalkSpeed, loc, nextMin and (" (L%d at %s)"):format(loc + 1, short(nextMin)) or "")
	UI.packs.Text = ("packs: plot %d/%d (%d free, %d ready) · inventory %d/%d · cards %d/%d"):format(onPlot, Pk.capacity(), Pk.freeSpots(), ready, attr("PacksCount") or 0, attr("InvPacksMax") or 125, attr("CardsCount") or 0, attr("InvCardsMax") or 250)
	UI.session.Text = ("session: %d grabbed · %d stolen (%d hits / %d tries) · %d opened · sold %d cards + %d packs for $%s · %d upgrades"):format(
		stats.grabbed, stats.steals, stats.hits, stats.stealTries, stats.opened, stats.soldCards, stats.soldPacks, short(stats.soldFor), stats.upgrades)
	local parts = {}
	for _, kind in ipairs({"Binder", "Treadmill"}) do
		local p = upgradePrice(kind)
		table.insert(parts, ("%s %s"):format(kind:lower(), p and ("$" .. short(p)) or "max"))
	end
	UI.next.Text = "next: " .. table.concat(parts, " · ")
	UI.extras.Text = ("extras: %d quests · %d grade rolls (%s tokens, $%s budget) · %d crafts · %d girl cases · %d coins · %d trails"):format(
		stats.quests, stats.grades, tostring(attr("GradeTokens") or 0), short(gradeBudget), stats.crafts, stats.girls, stats.coins, stats.trails)
	Window:SetStatus(("$%s · +$%s/s · %s spd · %d on plot"):format(short(money), short(attr("IncomePerSecond")), short(speed), onPlot))
end

-- brain: one thing at a time (grab, sell, upgrade, treadmill); chores: remote calls that need no moving.
-- Both wait a moment first: the library applies your saved settings right after the window is built, and
-- acting before that means acting on the defaults (min_rarity 1 = grab anything, default keep/sell rules)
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
end))

Window:OnUnload(function()
	alive = false
	setAntiAfk(false)
	local hum, root = humanoid(), rootPart()
	if hum and root then hum:MoveTo(root.Position) end
end)

Window:Notify("card_hub loaded · " .. Phosphor.KeyName(Window.hideKey) .. " to hide", "ok", 5)
