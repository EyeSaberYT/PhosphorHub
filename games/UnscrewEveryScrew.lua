--!nocheck
-- Unscrew Every Screw - farm hub on the phosphor UI.
-- Works through the game's own client code (same checks, cooldowns and animations as clicking yourself)
-- and walks with normal character movement, no teleporting.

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
	assert(best, "[screw hub] couldn't load the Phosphor UI")
	return best
end
local Phosphor = loadPhosphor()

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local VirtualUser = game:GetService("VirtualUser")
local LocalPlayer = Players.LocalPlayer

---------------------------------------------------------------- hook into the game's client

local function findClientFn(name)
	for _, f in ipairs(getgc(false)) do
		if type(f) == "function" and islclosure(f) then
			local ok, n = pcall(debug.info, f, "n")
			if ok and n == name and (debug.info(f, "s") or ""):find("ScrewRoomClient") then
				return f
			end
		end
	end
end

local tryPull = findClientFn("tryPull")
local sellDistance = findClientFn("sellDistance")
assert(tryPull, "[screw hub] couldn't find the game's pull function - join a screw room first")

-- find the modules tryPull uses by their shape, so small game updates don't break this
local up = {}
for i, v in pairs(debug.getupvalues(tryPull)) do
	if type(v) == "table" then
		if type(rawget(v, "state")) == "function" and type(rawget(v, "startAnim")) == "function" then up.Field = i
		elseif type(rawget(v, "list")) == "table" and rawget(v, "stages") then up.Layout = i
		elseif rawget(v, "reachDist") ~= nil and rawget(v, "bagCap") ~= nil then up.stats = i
		elseif type(rawget(v, "cashText")) == "function" then up.Constants = i
		elseif typeof(rawget(v, "pull")) == "Instance" and rawget(v, "sell") then up.Remotes = i
		end
	end
end
assert(up.Field and up.Layout and up.stats and up.Remotes, "[screw hub] the game changed - pull hooks not found")
local Field = debug.getupvalue(tryPull, up.Field)
local Layout = debug.getupvalue(tryPull, up.Layout)
local Constants = up.Constants and debug.getupvalue(tryPull, up.Constants)
local Remotes = debug.getupvalue(tryPull, up.Remotes)

-- in-room flag and current stage are the boolean/number right after the stats table's neighbours (7 and 8 today)
local function stats() return debug.getupvalue(tryPull, up.stats) end
local function inRoom()
	local v = debug.getupvalue(tryPull, 7)
	return type(v) ~= "boolean" or v
end
local function currentStage()
	local v = debug.getupvalue(tryPull, 8)
	return type(v) == "number" and v or 1
end
local function cash(n)
	if Constants and Constants.cashText then
		local ok, s = pcall(Constants.cashText, n)
		if ok then return s end
	end
	return ("$%.2f"):format(n / 100)
end

local function character() return LocalPlayer.Character end
local function head() local c = character() return c and c:FindFirstChild("Head") end
local function rootPart() local c = character() return c and c:FindFirstChild("HumanoidRootPart") end
local function humanoid() local c = character() return c and c:FindFirstChildOfClass("Humanoid") end

---------------------------------------------------------------- screw bookkeeping

local stageIds, cachedStage = {}, nil
local function idsForStage(stage)
	if stage ~= cachedStage then
		cachedStage, stageIds = stage, {}
		for id, e in ipairs(Layout.list) do
			if e.stage == stage then table.insert(stageIds, id) end
		end
	end
	return stageIds
end

local nearby, remaining = {}, 0
local function scan()
	nearby, remaining = {}, 0
	local s, h = stats(), head()
	if not (s and h and inRoom()) then return end
	local hp, reach = h.Position, s.reachDist
	for _, id in ipairs(idsForStage(currentStage())) do
		if Field.state(id) == 0 then
			remaining += 1
			local d = (Layout.list[id].pos - hp).Magnitude
			if d <= reach then table.insert(nearby, {id, d}) end
		end
	end
	table.sort(nearby, function(a, b) return a[2] < b[2] end)
end

---------------------------------------------------------------- state

local autoPull, autoWalk, autoSell = false, false, false
local mode, forceSellWalk, lastSell, sells = "farm", false, 0, 0
local walking, targetId, targetSince = false, nil, 0
local skip = {}
local buyKeys, lastBuy = {}, {}
local allowGems = false
local nameOf, isUpgrade = {}, {} -- filled from the game's upgrade catalog further down
local startCount = (stats() or {}).count or 0

-- current walking route (pathfinding waypoints) and progress toward the current goal
local route = {goal = nil, wps = nil, i = 0, busy = false, failedGoal = nil}
local progress = {key = nil, best = math.huge, at = 0}
local sellTry, sellWarned = 0, false -- which approach spot around the sell machine we're trying
local targetGoal, targetGoalFor = nil, nil -- where to stand for the current target (worked out once per target)

local function stopWalking()
	local hum, root = humanoid(), rootPart()
	if walking and hum and root then hum:MoveTo(root.Position) end
	walking, targetId = false, nil
	route.goal, route.wps = nil, nil
	progress.key = nil
end

-- the server's own flag counts too: its count can run ahead of the stats we read
local function bagFull(s)
	if s.bagInf then return false end
	return s.bag >= s.bagCap or LocalPlayer:GetAttribute("BagFull") == true
end

local function sellPoint()
	local machine = workspace:FindFirstChild("ScrewRoom") and workspace.ScrewRoom:FindFirstChild("SellMachine")
	return machine and machine:GetPivot().Position
end

-- `vertical`: how far above/below your head a screw may be (hand reach by default, more with the magnet)
local function pickTarget(s, h, vertical)
	local hp, now = h.Position, os.clock()
	-- first screws at a comfortable height; if there are none, the nearest one anyway (the path may lead up to it)
	for pass = 1, 2 do
		local best, bestD
		for _, id in ipairs(idsForStage(currentStage())) do
			if Field.state(id) == 0 and not ((skip[id] or 0) > now) then
				local e = Layout.list[id]
				if pass == 2 or math.abs(e.pos.Y - hp.Y) <= (vertical or (s.reachDist - 1)) then
					local d = (e.pos - hp).Magnitude
					if not bestD or d < bestD then best, bestD = id, d end
				end
			end
		end
		if best then return best end
	end
	return nil
end

---------------------------------------------------------------- tools: drive the game's own click functions

local function E() if setthreadidentity then pcall(setthreadidentity, 8) end end -- game code can lower our permissions

local fn = {}
for _, f in ipairs(getgc(false)) do
	if type(f) == "function" and islclosure(f) and (debug.info(f, "s") or ""):find("ScrewRoomClient") then
		local n = debug.info(f, "n")
		if n == "startDriver" or n == "fireRocket" or n == "fireZap" or n == "stopMagnet" or n == "pressAction" or n == "aimRay" then
			fn[n] = f
		elseif (n == nil or n == "") and debug.info(f, "a") == 1 and not fn.equip then
			local ok, consts = pcall(debug.getconstants, f)
			if ok then for _, c in pairs(consts) do if c == "equip" then fn.equip = f break end end end
		end
	end
end
local Effects
for _, v in pairs(debug.getupvalues(tryPull)) do
	if type(v) == "table" and type(rawget(v, "setDrillRunning")) == "function" then Effects = v end
end
local TOOL_NAMES = {hand = true, driver = true, rocket = true, magnet = true, lightning = true, gauntlet = true}
local function upIndex(f, test)
	if not f then return nil end
	for i, v in pairs(debug.getupvalues(f)) do if test(v) then return i end end
end
local toolIdx = upIndex(fn.equip, function(v) return type(v) == "string" and TOOL_NAMES[v] end)
local drivingIdx = upIndex(fn.startDriver, function(v) return type(v) == "boolean" end)
local magnetOnIdx = upIndex(fn.stopMagnet, function(v) return type(v) == "boolean" end)
local reloadIdx = upIndex(fn.fireRocket, function(v) return type(v) == "number" end)
local toolsReady = fn.equip ~= nil and fn.aimRay ~= nil and toolIdx ~= nil

-- every tool aims through aimRay; route it through us (hooked once, shared across reloads)
local AIM = getgenv().__screwAim or {}
getgenv().__screwAim = AIM
if fn.aimRay and not AIM.hooked then
	local original
	original = hookfunction(fn.aimRay, function(...)
		local o = AIM.override
		if o then return o end
		return original(...)
	end)
	AIM.hooked = true
end

local function gameCall(f, ...) if f then task.spawn(f, ...) E() end end
local function currentTool() return toolIdx and debug.getupvalue(fn.equip, toolIdx) end
local function equip(name) if toolsReady and currentTool() ~= name then gameCall(fn.equip, name) end end
local function cameraPos() local cam = workspace.CurrentCamera return cam and cam.CFrame.Position end
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
local function clearShot(pos)
	local o = cameraPos()
	if not o then return false end
	local c = character()
	rayParams.FilterDescendantsInstances = c and {c} or {}
	local d = pos - o
	local hit = workspace:Raycast(o, d.Unit * (d.Magnitude + 2), rayParams)
	return (not hit) or (hit.Position - pos).Magnitude < 3
end
local function aimAt(pos) local o = cameraPos() if o then AIM.override = Ray.new(o, (pos - o).Unit) end end
local function clearAim() AIM.override = nil end
local function driving() return drivingIdx ~= nil and debug.getupvalue(fn.startDriver, drivingIdx) == true end
local function magnetOn() return magnetOnIdx ~= nil and debug.getupvalue(fn.stopMagnet, magnetOnIdx) == true end
local function stopDriver()
	if driving() then
		debug.setupvalue(fn.startDriver, drivingIdx, false)
		Remotes.tool:FireServer("stop")
		if Effects then pcall(Effects.setDrillRunning, false) end
	end
end
local function releaseAll()
	stopDriver()
	if magnetOn() then gameCall(fn.stopMagnet) end
	clearAim()
end
local function rocketReady()
	local t = reloadIdx and debug.getupvalue(fn.fireRocket, reloadIdx)
	return type(t) ~= "number" or workspace:GetServerTimeNow() >= t
end
-- the closest screw the camera can actually see (within `range`)
local function nearestShot(range)
	local o = cameraPos()
	if not o then return nil end
	local cands = {}
	for _, id in ipairs(idsForStage(currentStage())) do
		if Field.state(id) == 0 then
			local p = Layout.list[id].pos
			local d = (p - o).Magnitude
			if d < range then table.insert(cands, {p, d}) end
		end
	end
	table.sort(cands, function(a, b) return a[2] < b[2] end)
	for i = 1, math.min(25, #cands) do
		if clearShot(cands[i][1]) then return cands[i][1] end
	end
end

-- the spot with the most screws inside `radius` that the camera can actually see.
-- aims at the screw nearest the middle of that group, so the blast lands on as many as possible
local function bestCluster(radius, range)
	local o = cameraPos()
	if not o then return nil end
	local cells = {}
	for _, id in ipairs(idsForStage(currentStage())) do
		if Field.state(id) == 0 then
			local p = Layout.list[id].pos
			if (p - o).Magnitude < range then
				local k = math.floor(p.X / radius) .. "," .. math.floor(p.Y / radius) .. "," .. math.floor(p.Z / radius)
				local cell = cells[k]
				if not cell then cell = {n = 0, sum = Vector3.zero, ids = {}} cells[k] = cell end
				cell.n += 1
				cell.sum += p
				table.insert(cell.ids, id)
			end
		end
	end
	local arr = {}
	for _, cell in pairs(cells) do table.insert(arr, cell) end
	table.sort(arr, function(a, b) return a.n > b.n end)
	for i = 1, math.min(10, #arr) do
		local cell = arr[i]
		local centre = cell.sum / cell.n
		local aim, aimD
		for _, id in ipairs(cell.ids) do
			local p = Layout.list[id].pos
			local d = (p - centre).Magnitude
			if not aimD or d < aimD then aim, aimD = p, d end
		end
		if aim and clearShot(aim) then return aim, cell.n end
	end
end

local autoTools = true
local useTool = {driver = true, rocket = true, magnet = true, lightning = true}
local burst, driveTarget, magnetTarget, magnetPicked, lastPress, lastZap = nil, nil, nil, 0, 0, 0
local magnetLastHeat, magnetLastGain, magnetPlanAt, magnetPlanPoint, magnetPlanN = 0, 0, 0, nil, 0

-- the magnet only reaches MAGNET.RANGE studs (20) in a MAGNET.ANGLE cone (20 deg):
-- aim it where that cone covers the most screws, measured from your head
local MAG = (Constants and Constants.MAGNET) or {RANGE = 20, ANGLE = 20}
local magnetCone, magnetPulled, magnetPlanCone = nil, false, nil
-- aim at the screw closest to you; the cone still takes whatever sits around it
local function magnetPlan()
	local h = head()
	if not h then return nil, 0, nil end
	local o = h.Position
	local range = MAG.RANGE or 20
	local cosA = math.cos(math.rad(MAG.ANGLE or 20))
	local now = os.clock()
	local dirs, ids = {}, {}
	local nearestDir, nearestD, nearestPos
	for _, id in ipairs(idsForStage(currentStage())) do
		if Field.state(id) == 0 and not ((skip[id] or 0) > now) then
			local p = Layout.list[id].pos
			local v = p - o
			local d = v.Magnitude
			if d > 0.5 and d <= range then
				local u = v / d
				table.insert(dirs, u)
				table.insert(ids, id)
				if not nearestD or d < nearestD then nearestDir, nearestD, nearestPos = u, d, p end
			end
		end
	end
	if not nearestDir then return nil, 0, nil end
	local cone = {} -- the screws this aim should pull (skipped for a while if it can't)
	for i, u in ipairs(dirs) do
		if nearestDir:Dot(u) >= cosA then table.insert(cone, ids[i]) end
	end
	return nearestPos, #cone, cone
end

-- magnet runtime = screws before it overheats; while it cools (magnetCooling seconds) it can't run.
-- pressAction's 19th upvalue is the game's own "cooling" flag (checked by type so an update can't misread it)
local coolIdx = fn.pressAction and type(debug.getupvalue(fn.pressAction, 19)) == "boolean" and 19 or nil
local function magnetCooling(s)
	if s.overheated then return true end
	return coolIdx ~= nil and debug.getupvalue(fn.pressAction, coolIdx) == true
end
local shots = {rocket = 0, lightning = 0}

local function mainTool(s, magnetUseful)
	-- magnet only while it has screws in its short range and isn't cooling; otherwise the next tool covers
	if useTool.magnet and s.magnet and magnetUseful and not magnetCooling(s) then return "magnet" end
	if useTool.driver and s.driver then return "driver" end
	return "hand"
end

local function toolsTick()
	if not (autoTools and autoPull and toolsReady) then return end
	local s = stats()
	if not (s and inRoom()) or bagFull(s) or mode == "sell" then
		releaseAll()
		burst, driveTarget = nil, nil
		return
	end
	local now = os.clock()

	-- a rocket/zap shot waits one beat after equipping, then fires at its cluster
	if burst then
		if now >= burst.at then
			aimAt(burst.pos)
			gameCall(burst.tool == "rocket" and fn.fireRocket or fn.fireZap)
			clearAim()
			shots[burst.tool] += 1
			if burst.tool == "rocket" then shots.lastRocket = now end
			burst = nil
		end
		return
	end

	if useTool.rocket and s.rocket and fn.fireRocket and rocketReady() and now - (shots.lastRocket or 0) > 3 then
		local pos = bestCluster(math.max(s.rocketRadius or 6, 3), 90) -- where the most screws are
		if pos then
			releaseAll()
			equip("rocket")
			burst = {tool = "rocket", pos = pos, at = now + 0.3}
			return
		end
	end
	if useTool.lightning and s.lightning and fn.fireZap and now - lastZap > 2 then
		local pos = nearestShot(60)
		if pos then
			lastZap = now
			releaseAll()
			equip("lightning")
			burst = {tool = "lightning", pos = pos, at = now + 0.3}
			return
		end
	end

	if useTool.magnet and s.magnet and now - magnetPlanAt > 0.5 then
		magnetPlanAt = now
		magnetPlanPoint, magnetPlanN, magnetPlanCone = magnetPlan()
	end
	-- magnet for any real group, and for stragglers too when nothing is within hand reach
	local main = mainTool(s, magnetOn() or magnetPlanN >= 4 or (magnetPlanN >= 1 and #nearby == 0))
	if currentTool() ~= main then
		releaseAll()
		equip(main)
		return
	end
	if main == "driver" then
		if driveTarget and Field.state(driveTarget) ~= 0 then
			stopDriver()
			driveTarget = nil
		end
		if not driveTarget then
			for _, entry in ipairs(nearby) do
				if Field.state(entry[1]) == 0 and clearShot(Layout.list[entry[1]].pos) then driveTarget = entry[1] break end
			end
		end
		if driveTarget then
			aimAt(Layout.list[driveTarget].pos)
			if not driving() then gameCall(fn.startDriver) end
		else
			stopDriver()
			clearAim()
		end
	elseif main == "magnet" then
		-- heat only rises while the magnet is actually pulling screws (runtime = screws before overheating),
		-- so flat heat means it's pointed at nothing: let go and re-aim. (Screw count can't tell: the robot adds to it.)
		local heat = s.heat or 0
		if magnetOn() then
			if magnetTarget then aimAt(magnetTarget) end
			if heat > magnetLastHeat then magnetLastGain, magnetPulled = now, true end
			magnetLastHeat = heat
			if now - magnetLastGain > 0.8 then
				gameCall(fn.stopMagnet)
				if not magnetPulled then
					-- aimed at screws it couldn't pull at all (blocked?): leave those for a while
					for _, id in ipairs(magnetCone or {}) do skip[id] = now + 15 end
				end
				magnetTarget, magnetCone = nil, nil
				magnetPlanAt = 0 -- plan again straight away
			end
		elseif now - lastPress > 0.3 then
			local point, n, cone = magnetPlan() -- fresh, from where you stand right now
			if point and n > 0 then
				magnetTarget, magnetCone = point, cone
				lastPress = now
				aimAt(point)
				gameCall(fn.pressAction)
				magnetLastHeat, magnetLastGain, magnetPulled = heat, now, false
			else
				clearAim()
			end
		end
	else
		clearAim()
	end
end

---------------------------------------------------------------- fights: minion waves + bosses
-- The game's gun fires from the centre of the camera whenever its input says "firing".
-- So: point the camera at the best target the game itself lists as shootable, and hold the trigger.

local FIGHT = getgenv().__screwFight or {}
getgenv().__screwFight = FIGHT
local combat
pcall(function()
	combat = require(LocalPlayer.PlayerScripts.Combat.CombatRuntime).get()
end)
E()
if combat and combat.input and type(combat.input.firing) == "function" and not FIGHT.wrapped then
	local original = combat.input.firing
	combat.input.firing = function(...)
		if FIGHT.fire then return true end
		return original(...)
	end
	FIGHT.wrapped = true
end
local targetList = combat and combat.addTarget and debug.getupvalue(combat.addTarget, 1)
if type(targetList) ~= "table" then targetList = nil end

local function inCombat()
	if not combat then return false end
	local ok, standing = pcall(combat.standing)
	E() -- calling into the combat scripts leaves this thread with lower permissions
	return ok and standing == true
end

local autoFight = true
local fightTarget, fightPicked, fightCount = nil, 0, 0
local fightParams = RaycastParams.new()
fightParams.FilterType = Enum.RaycastFilterType.Exclude

-- loaded lazily and with full permissions: requiring right after touching the combat
-- scripts used to fail silently, which left auto-fight blind to every minion
local BossConfig, MinionConfig, ShieldRule
local function loadConfigs()
	E()
	local RS = game:GetService("ReplicatedStorage")
	if not BossConfig then pcall(function() BossConfig = require(RS.Boss.BossConfig) end) end
	if not MinionConfig then pcall(function() MinionConfig = require(RS.Minion.MinionConfig) end) end
	if not ShieldRule then pcall(function() ShieldRule = require(RS.Minion.ShieldRule) end) end
	E()
end
loadConfigs()

-- per minion: its weak parts (the game's own isWeak) and a few central body parts; decoration doesn't count
local CORE = {UpperTorso = true, Torso = true, LowerTorso = true, Head = true, HumanoidRootPart = true}
local partCache = setmetatable({}, {__mode = "k"})
local function aimParts(model)
	local cached = partCache[model]
	if cached then return cached end
	cached = {weak = {}, body = {}}
	local shield = MinionConfig and MinionConfig.SHIELD
	for _, d in ipairs(model:GetDescendants()) do
		if d:IsA("BasePart") and d.Transparency < 1 and not d:GetAttribute("Ch4Deco")
			and not (shield and d.Name == shield.plateName) then -- the shield plate eats every shot
			local ok, weak = false, false
			if shield and d.Name == shield.weakName then
				ok, weak = true, true -- a shield's WeakSpot: never blocked, double damage
			elseif BossConfig and BossConfig.isWeak then
				ok, weak = pcall(BossConfig.isWeak, d)
			end
			if ok and weak then
				table.insert(cached.weak, d)
			elseif CORE[d.Name] then
				table.insert(cached.body, d)
			end
		end
	end
	E()
	partCache[model] = cached
	return cached
end

-- closest visible target; weak points count as a bit closer so they win ties
local function pickShot()
	if not (MinionConfig and BossConfig) then loadConfigs() end
	local cam = workspace.CurrentCamera
	if not cam then return nil, 0 end
	local o = cam.CFrame.Position
	local c = character()
	fightParams.FilterDescendantsInstances = c and {c} or {}
	local candidates, alive = {}, 0

	local folder = MinionConfig and workspace:FindFirstChild(MinionConfig.FOLDER)
	if folder then
		for _, m in ipairs(folder:GetChildren()) do
			local hp = m:GetAttribute(MinionConfig.ATTR.hp)
			if m:IsA("Model") and m:GetAttribute(MinionConfig.ATTR.kind) and (hp == nil or hp > 0) then
				alive += 1
				local parts = aimParts(m)
				for _, part in ipairs(parts.weak) do table.insert(candidates, {part = part, owner = m, weak = true}) end
				for _, part in ipairs(parts.body) do table.insert(candidates, {part = part, owner = m, weak = false}) end
			end
		end
	end
	-- bosses and anything else the game exposes to aim assist
	if targetList then
		for _, t in ipairs(targetList) do
			local ok, aims = pcall(t.aim)
			if ok and type(aims) == "table" then
				for _, a in ipairs(aims) do
					if typeof(a.part) == "Instance" then table.insert(candidates, a) end
				end
			end
		end
		E()
	end

	local best, bestScore
	for _, a in ipairs(candidates) do
		local part = a.part
		local usable = part.Parent ~= nil
		if usable and a.weak and part:GetAttribute("WeakBroken") == true then usable = false end
		-- a shield minion takes nothing from the front: don't spend shots the game would block anyway
		-- (only for minions that actually carry a shield; the rule itself doesn't check that)
		local kind = a.owner and MinionConfig and a.owner:GetAttribute(MinionConfig.ATTR.kind)
		local shielded = kind and MinionConfig.KINDS and MinionConfig.KINDS[kind] and MinionConfig.KINDS[kind].shield == true
		if usable and not a.weak and shielded and ShieldRule and ShieldRule.blocked then
			local core = a.owner.PrimaryPart or a.owner:FindFirstChild("HumanoidRootPart")
			if core then
				local ok, blocked = pcall(ShieldRule.blocked, core, part, o)
				if ok and blocked then usable = false end
			end
		end
		if usable then
			local d = (part.Position - o).Magnitude
			if d <= 290 then
				local hit = workspace:Raycast(o, (part.Position - o).Unit * (d + 1), fightParams)
				-- weak spots must be hit themselves (not the plate in front of them)
				local visible = hit and (hit.Instance == part or (not a.weak and a.owner and hit.Instance:IsDescendantOf(a.owner)))
				if visible then
					local score = d * (a.weak and 0.6 or 1)
					if not bestScore or score < bestScore then best, bestScore = part, score end
				end
			end
		end
	end
	E()
	return best, alive
end

-- the starter gun's rivets drop over distance; the game only corrects for that in aim assist
-- (off on PC), so aim above the target by the same amount its aim assist would
local BulletPath
local function aimPoint(part, origin)
	if not BulletPath then
		E()
		pcall(function() BulletPath = require(game:GetService("ReplicatedStorage").Combat.BulletPath) end)
		E()
	end
	local pos = part.Position
	local gunName = LocalPlayer:GetAttribute("CombatGun")
	local gun = BossConfig and BossConfig.GUNS and (BossConfig.GUNS[gunName] or BossConfig.GUNS[BossConfig.DEFAULT_GUN])
	if gun and gun.drop and gun.drop > 0 and BulletPath and BulletPath.dropAt then
		local ok, lift = pcall(BulletPath.dropAt, (pos - origin).Magnitude, gun.drop)
		if ok and type(lift) == "number" then pos += Vector3.yAxis * lift end
	end
	return pos
end

-- Shoot through the gun's own remote at the gun's own pace: rate, magazine and reload come from its config,
-- the shot starts where the game's gun starts it (the camera), and the server checks it the same way.
-- (A per-frame camera hook never runs from this executor, so the camera is left alone.)
local reloadRemote
pcall(function()
	local CC = require(game:GetService("ReplicatedStorage").Combat.CombatConfig)
	reloadRemote = game:GetService("ReplicatedStorage").Combat[CC.REMOTES][CC.REMOTE_RELOAD]
end)
E()
local shot = {gun = nil, ammo = 0, reloadUntil = 0, nextShot = 0, fired = 0}

local function fightTick()
	if not (autoFight and combat and combat.fire and inCombat()) then
		fightTarget = nil
		return
	end
	local now = os.clock()
	if not (fightTarget and fightTarget.Parent) or now - fightPicked > 0.25 then
		fightTarget, fightCount = pickShot()
		fightPicked = now
		E()
	end
	if not (fightTarget and BossConfig and BossConfig.GUNS) then return end

	local gunName = LocalPlayer:GetAttribute("CombatGun") or BossConfig.DEFAULT_GUN
	local gun = BossConfig.GUNS[gunName] or BossConfig.GUNS[BossConfig.DEFAULT_GUN]
	if not gun then return end
	if shot.gun ~= gunName then
		shot.gun, shot.ammo, shot.reloadUntil = gunName, gun.mag or 20, 0
	end
	if now < shot.reloadUntil or now < shot.nextShot then return end

	-- reload early while nothing is close, instead of running dry with a runner in your face
	local closest = math.huge
	local folder = MinionConfig and workspace:FindFirstChild(MinionConfig.FOLDER)
	local root = rootPart()
	if folder and root then
		for _, m in ipairs(folder:GetChildren()) do
			local hp = m:GetAttribute(MinionConfig.ATTR.hp)
			if m:IsA("Model") and m:GetAttribute(MinionConfig.ATTR.kind) and (hp == nil or hp > 0) then
				closest = math.min(closest, (m:GetPivot().Position - root.Position).Magnitude)
			end
		end
	end
	local mag = gun.mag or 20
	if shot.ammo < mag and shot.ammo <= mag * 0.5 and closest > 18 then shot.ammo = 0 end

	if shot.ammo <= 0 then
		if reloadRemote then reloadRemote:FireServer() end
		shot.reloadUntil = now + (gun.reload or 1.6) + 0.1
		shot.ammo = gun.mag or 20
		return
	end

	local cam = workspace.CurrentCamera
	local h = head()
	local origin = cam.CFrame.Position
	if h and (origin - h.Position).Magnitude > 5 then origin = h.Position end -- zoomed-out camera: shoot from the head
	local aim = aimPoint(fightTarget, origin)
	combat.fire:FireServer(origin, (aim - origin).Unit)
	shot.ammo -= 1
	shot.fired += 1
	shot.nextShot = now + 1.05 / (gun.rate or 5)
end

-- keep away from anything that can hit you: step away from minions that get close,
-- picking a direction that isn't blocked by a wall or another minion
local autoDodge, dodging = true, false
local function dodgeTick(hum, root)
	local folder = MinionConfig and workspace:FindFirstChild(MinionConfig.FOLDER)
	if not folder then return end
	local rp = root.Position
	local away, close = Vector3.zero, 0
	for _, m in ipairs(folder:GetChildren()) do
		local hp = m:GetAttribute(MinionConfig.ATTR.hp)
		if m:IsA("Model") and m:GetAttribute(MinionConfig.ATTR.kind) and (hp == nil or hp > 0) then
			local mp = m:GetPivot().Position
			local flat = Vector3.new(rp.X - mp.X, 0, rp.Z - mp.Z)
			local d = flat.Magnitude
			if d > 0.1 and d < 14 then
				away += flat.Unit * (14 - d)
				close += 1
			end
		end
	end
	if close == 0 then
		if dodging then hum:MoveTo(rp) dodging = false end
		return
	end
	local c = character()
	rayParams.FilterDescendantsInstances = c and {c} or {}
	local dir = away.Unit
	for _, angle in ipairs({0, 40, -40, 80, -80, 120, -120, 160, -160}) do
		local try = CFrame.Angles(0, math.rad(angle), 0):VectorToWorldSpace(dir)
		if not workspace:Raycast(rp, try * 10, rayParams) then
			hum:MoveTo(rp + try * 10)
			dodging = true
			return
		end
	end
end
---------------------------------------------------------------- boss attacks
-- Every attack arrives on the BossAttack remote with its exact geometry and server timing:
--   slam (centre, radius, hitAt) / rain (radius, {{centre, hitAt}...}) -> step out of the circles
--   barrage (start, speed, radius, {{origin, dir, fireAt, range}...})  -> sidestep the nuts' paths
--   shockwave (centre, t0, rings, gap, speed, r0, reach) / sweep (centre, angle, t0, turns, period, inner, outer)
--     -> jump as the ring / arm reaches you (same timing as the game's own JUMP cue)
local bossThreats = {}
local function serverNow() return workspace:GetServerTimeNow() end

local function onBossAttack(kind, ...)
	local a = {...}
	FIGHT.seen = FIGHT.seen or {}
	FIGHT.seen[kind] = (FIGHT.seen[kind] or 0) + 1
	if kind == "slam" then
		table.insert(bossThreats, {kind = "circle", pos = a[1], r = a[2], at = a[3]})
	elseif kind == "rain" then
		for _, drop in ipairs(a[2] or {}) do
			table.insert(bossThreats, {kind = "circle", pos = drop[1], r = a[1], at = drop[2]})
		end
	elseif kind == "shockwave" then
		table.insert(bossThreats, {kind = "rings", pos = a[1], t0 = a[2], rings = a[3], gap = a[4], speed = a[5], r0 = a[6], reach = a[7],
			untilT = a[2] + (a[3] - 1) * a[4] + (a[7] - a[6]) / a[5] + 0.3})
	elseif kind == "sweep" then
		table.insert(bossThreats, {kind = "sweep", pos = a[1], angle = a[2], t0 = a[3], turns = a[4], period = a[5], inner = a[6], outer = a[7],
			untilT = a[3] + a[4] * a[5] + 0.3})
	elseif kind == "barrage" then
		for _, b in ipairs(a[4] or {}) do
			table.insert(bossThreats, {kind = "shot", origin = b[1], dir = b[2], at = b[3], speed = a[2], r = a[3], range = b[4],
				untilT = b[3] + b[4] / a[2] + 0.2})
		end
	end
end

-- seconds until a shockwave ring or sweep arm reaches `pos` (nil if none is coming)
local function timeToJump(t, pos)
	local best
	for _, th in ipairs(bossThreats) do
		if th.kind == "rings" then
			local d = Vector3.new(pos.X - th.pos.X, 0, pos.Z - th.pos.Z).Magnitude
			if d <= th.reach + 1 then
				for i = 0, th.rings - 1 do
					local dt = th.t0 + i * th.gap + (d - th.r0) / th.speed - t
					if dt > -0.1 and (not best or dt < best) then best = dt end
				end
			end
		elseif th.kind == "sweep" then
			local v = pos - th.pos
			local d = Vector3.new(v.X, 0, v.Z).Magnitude
			if d >= th.inner - 1.5 and d <= th.outer + 1.5 then
				local omega = 2 * math.pi / th.period
				local ang = (math.atan2(v.Z, v.X) - th.angle) % (2 * math.pi)
				local k = math.max(0, math.ceil((math.max(0, t - th.t0) * omega - ang) / (2 * math.pi) - 0.02))
				local swept = k * 2 * math.pi + ang
				if swept <= th.turns * 2 * math.pi then
					local dt = th.t0 + swept / omega - t
					if not best or dt < best then best = dt end
				end
			end
		end
	end
	return best
end

-- every frame in a fight: jump right before a ring / arm gets to you
local function bossJumpTick()
	if not (autoDodge and #bossThreats > 0) then return end
	local hum, root = humanoid(), rootPart()
	if not (hum and root) then return end
	local dt = timeToJump(serverNow(), root.Position)
	-- 0.03-0.25 s ahead: the 2-stud ring/arm passes while you're still well up in the air
	if dt and dt >= 0.03 and dt <= 0.25 and hum.FloorMaterial ~= Enum.Material.Air then
		hum.Jump = true
		FIGHT.jumps = (FIGHT.jumps or 0) + 1
	end
end

-- step out of circles that are about to land and out of the nuts' paths; true if it moved you
local function bossDodgeTick(hum, root)
	local t = serverNow()
	for i = #bossThreats, 1, -1 do
		local th = bossThreats[i]
		if (th.kind == "circle" and t > th.at + 0.3) or (th.untilT and t > th.untilT) then table.remove(bossThreats, i) end
	end
	local pos = root.Position
	local push = Vector3.zero
	for _, th in ipairs(bossThreats) do
		if th.kind == "circle" and th.at - t < 2 then
			local v = Vector3.new(pos.X - th.pos.X, 0, pos.Z - th.pos.Z)
			local d = v.Magnitude
			if d < th.r + 2 then push += (d > 0.1 and v.Unit or Vector3.xAxis) * (th.r + 4 - d) end
		elseif th.kind == "shot" and t > th.at - 0.8 then
			local travelled = math.max(0, t - th.at) * th.speed
			if travelled < th.range then
				local nut = th.origin + th.dir * travelled
				local along = (pos - nut):Dot(th.dir)
				if along > -1 and along < th.speed * 0.9 then -- heading my way, arriving within ~0.9 s
					local closest = nut + th.dir * along
					local off = Vector3.new(pos.X - closest.X, 0, pos.Z - closest.Z)
					local miss = off.Magnitude
					if miss < th.r + 2.5 then
						local side = miss > 0.1 and off.Unit or Vector3.new(-th.dir.Z, 0, th.dir.X).Unit
						push += side * (th.r + 4 - miss)
					end
				end
			end
		end
	end
	if push.Magnitude < 0.1 then return false end
	hum:MoveTo(pos + push.Unit * math.clamp(push.Magnitude, 4, 10))
	dodging = true
	FIGHT.steps = (FIGHT.steps or 0) + 1
	return true
end

RunService:UnbindFromRenderStep("screwhub_fight") -- leftover from older versions
FIGHT.fire = false

---------------------------------------------------------------- UI

-- settings tab, config slots, auto-save and auto_reload all come from the library
local Window = Phosphor:CreateWindow({
	Name = "screw_hub",
	ConfigName = "screwhub", -- workspace/phosphor/screwhub_<slot>.json
	-- what auto_reload runs after a teleport: the latest version from GitHub (?t= skips GitHub's
	-- 5-minute cache, which would otherwise hand out the previous version right after an update)
	Reload = 'loadstring(game:HttpGet("https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/main/games/UnscrewEveryScrew.lua?t=" .. os.time()))()',
	HideKey = Enum.KeyCode.RightShift,
	Width = 470,
	Height = 500,
})

local Farm = Window:Tab("farm")
Farm:Section("automation")
local pullToggle = Farm:Toggle({Name = "auto_pull", Desc = "pulls screws in reach", Callback = function(on) autoPull = on end})
local walkToggle = Farm:Toggle({Name = "auto_walk", Desc = "walks to the next screws", Callback = function(on)
	autoWalk = on
	if not on then stopWalking() end
end})
local sellToggle = Farm:Toggle({Name = "auto_sell", Desc = "sells when the bag is full", Callback = function(on) autoSell = on end})
-- handles so other scripts (or a keybind) can flip the farm on/off
getgenv().__screwhub = {pull = pullToggle, walk = walkToggle, sell = sellToggle, buy = buyKeys, allowGems = function() return allowGems end, pickTarget = function()
	local s, h = stats(), head()
	return s and h and pickTarget(s, h)
end}
Farm:Button({Name = "sell_now", Hint = "[walk + sell]", Callback = function()
	local s = stats()
	if not s or s.bag <= 0 then Window:Notify("bag is empty", "warn") return end
	mode, forceSellWalk = "sell", true
end})

Farm:Section("weapons")
local toolsToggle = Farm:Toggle({Name = "auto_tools", Desc = "uses your tools while auto_pull runs", Default = true, Callback = function(on)
	autoTools = on
	if not on then
		releaseAll()
		equip("hand")
	end
end})
getgenv().__screwhub.tools = toolsToggle
getgenv().__screwhub.use = useTool
local fightToggle = Farm:Toggle({Name = "auto_fight", Desc = "aims + shoots during waves and bosses", Default = true, Callback = function(on)
	autoFight = on
	if not on then FIGHT.fire = false end
end})
getgenv().__screwhub.fight = fightToggle
local dodgeToggle = Farm:Toggle({Name = "auto_dodge", Desc = "backs away from close minions in fights", Default = true, Callback = function(on)
	autoDodge = on
end})
getgenv().__screwhub.dodge = dodgeToggle

Farm:Section("live")
local bagLabel = Farm:Label("bag: -")
local cashLabel = Farm:Label("cash: -")
local roomLabel = Farm:Label("room: -")
local sessionLabel = Farm:Label("session: -")
Farm:Label("tip: all three on = full afk farm")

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
Farm:Section("afk")
local afkToggle = Farm:Toggle({Name = "anti_afk", Desc = "no idle kick", Default = true, Callback = setAntiAfk})
setAntiAfk(true)

---------------------------------------------------------------- upgrades, built from the game's own catalog

local CATALOG = (Constants and Constants.UPGRADES) or {}
local GEM_PRICED = (Constants and Constants.GEM_UPGRADES) or {}
local groups, groupOrder = {}, {}
for _, u in ipairs(CATALOG) do
	if not groups[u.group] then
		groups[u.group] = {}
		table.insert(groupOrder, u.group)
	end
	table.insert(groups[u.group], u)
	nameOf[u.key] = u.group .. " " .. tostring(u.name):lower()
	isUpgrade[u.key] = true
end
local TOOLS = {
	{key = "driver", name = "electric_driver"},
	{key = "rocket", name = "rocket_launcher"},
	{key = "magnet", name = "magnet_gun"},
	{key = "drone", name = "robot"},
}
for _, t in ipairs(TOOLS) do nameOf[t.key] = t.name end

local buyToggles = {} -- upgrade/tool key -> the toggle that covers it

local function priceText(key)
	local s = stats()
	local cost = s and s.costs and s.costs[key]
	if not cost then return nil end
	return GEM_PRICED[key] and (cost .. " gems") or cash(cost)
end

-- one toggle buys every upgrade in a group (e.g. all driver upgrades)
local function groupToggle(tab, group, list)
	local keys, names = {}, {}
	for _, u in ipairs(list) do
		table.insert(keys, u.key)
		table.insert(names, tostring(u.name):lower())
	end
	local toggle = tab:Toggle({Name = group .. "_upgrades", Desc = table.concat(names, ", "), Callback = function(on)
		for _, k in ipairs(keys) do buyKeys[k] = on or nil end
	end})
	for _, k in ipairs(keys) do buyToggles[k] = toggle end
end

local Upgrades = Window:Tab("upgrades")
Upgrades:Section("spending")
local gemsToggle = Upgrades:Toggle({Name = "allow_gems", Desc = "the robot costs gems", Callback = function(on) allowGems = on end})
Upgrades:Section("you (auto-buy when affordable)")
for _, group in ipairs({"hands", "bag", "shoes"}) do
	if groups[group] then groupToggle(Upgrades, group, groups[group]) end
end
Upgrades:Label("cheapest first, one purchase per second")

local Tools = Window:Tab("tools")
Tools:Section("use while farming (needs auto_tools)")
local useToggles = {}
for _, t in ipairs({
	{"driver", "use_driver", "drills the screws in reach"},
	{"rocket", "use_rocket", "fires at the biggest cluster when reloaded"},
	{"magnet", "use_magnet", "untested: holds it on the densest spot"},
	{"lightning", "use_lightning", "untested: zaps the biggest cluster"},
}) do
	local key = t[1]
	useToggles[key] = Tools:Toggle({Name = t[2], Desc = t[3], Default = true, Callback = function(on)
		useTool[key] = on
		if not on then releaseAll() end
	end})
end
Tools:Section("buy tools")
for _, t in ipairs(TOOLS) do
	buyToggles[t.key] = Tools:Toggle({Name = t.name, Desc = priceText(t.key) or "owned", Callback = function(on)
		buyKeys[t.key] = on or nil
	end})
end
Tools:Section("tool upgrades (start once you own the tool)")
for _, group in ipairs(groupOrder) do
	if group ~= "hands" and group ~= "bag" and group ~= "shoes" then
		groupToggle(Tools, group, groups[group])
	end
end
Tools:Label("never spends robux")

---------------------------------------------------------------- loops

---------------------------------------------------------------- walking: real paths, and "stuck" = no progress (not "slow")

local PathfindingService = game:GetService("PathfindingService")
local navPath = PathfindingService:CreatePath({AgentRadius = 2, AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 4})

-- a spot on the ground near `pos` (so screws on another terrace get a goal on that terrace)
local function groundBelow(pos)
	local c = character()
	rayParams.FilterDescendantsInstances = c and {c} or {}
	local hit = workspace:Raycast(pos + Vector3.new(0, 3, 0), Vector3.new(0, -60, 0), rayParams)
	return hit and (hit.Position + Vector3.new(0, 3, 0)) or nil
end

-- where to stand for a screw: in front of it, and for wall screws in front of whatever stands
-- before the wall (the fences sit 1-3.5 studs out, so "2.5 studs from the wall" was inside them)
local function standPoint(e, rootY)
	local out = 2.5
	if math.abs(e.normal.Y) < 0.5 then
		local c = character()
		rayParams.FilterDescendantsInstances = {c, workspace:FindFirstChild("ScrewRoomScrews")}
		local hit = workspace:Raycast(e.pos + e.normal * 0.3, e.normal * 12, rayParams)
		if hit then out = (hit.Position - e.pos).Magnitude + 2.5 end
	end
	local stand = e.pos + e.normal * out
	return groundBelow(stand) or Vector3.new(stand.X, rootY, stand.Z)
end

-- step toward `goal` along a computed path (straight at it while the path is being worked out).
-- returns false only when we've stopped getting closer for 4 seconds, however long the walk is
local function walkTo(hum, root, goal, key)
	local now = os.clock()
	if progress.key ~= key then progress.key, progress.best, progress.at = key, math.huge, now end
	local d = (root.Position - goal).Magnitude
	if d < progress.best - 1 then progress.best, progress.at = d, now end
	if now - progress.at > 4 then return false end
	if now - progress.at > 2 then hum.Jump = true end -- wedged on a ledge or rock: hop before giving up

	if route.wps and route.goal == goal then
		-- always head for a point at least 6 studs down the route, so the character never reaches
		-- its target between updates and stands there waiting (that was the walk-stop-walk-stop)
		local wp = route.wps[route.i]
		while wp do
			local flat = Vector3.new(wp.Position.X - root.Position.X, 0, wp.Position.Z - root.Position.Z).Magnitude
			if flat >= 6 then break end
			if wp.Action == Enum.PathWaypointAction.Jump and flat < 4 then hum.Jump = true end
			route.i += 1
			wp = route.wps[route.i]
		end
		hum:MoveTo(wp and wp.Position or goal)
	else
		hum:MoveTo(goal)
		if not route.busy and route.failedGoal ~= goal then
			route.busy = true
			local from = root.Position
			task.spawn(function()
				local ok = pcall(function() navPath:ComputeAsync(from, goal) end)
				E()
				route.busy = false
				if ok and navPath.Status == Enum.PathStatus.Success then
					route.goal, route.wps, route.i, route.failedGoal = goal, navPath:GetWaypoints(), 2, nil
				else
					route.failedGoal = goal -- no path: keep walking straight, the progress check decides
				end
			end)
		end
	end
	walking = true
	return true
end

local function walkTick()
	local s, h, hum, root = stats(), head(), humanoid(), rootPart()
	if inCombat() then -- fights first (the room may not count as "active" mid-fight): no screw/sell walking, stay out of reach
		if autoDodge and hum and root then
			if not bossDodgeTick(hum, root) then dodgeTick(hum, root) end -- boss attacks come first
		end
		return
	end
	if not (s and h and hum and root and inRoom()) then return end
	if dodging then stopWalking() dodging = false end

	if autoSell and bagFull(s) then mode = "sell" end
	if autoSell and s.bag > 0 and remaining == 0 then mode = "sell" end -- room cleared: cash in what's left
	if mode == "sell" then
		if s.bag <= 0 then
			mode, forceSellWalk = "farm", false
			stopWalking()
			return
		end
		local okDist, dist = pcall(function() return sellDistance and sellDistance() or math.huge end)
		dist = okDist and dist or math.huge
		if dist <= s.reachDist then
			if walking then stopWalking() end
			if os.clock() - lastSell > 1.5 then
				lastSell = os.clock()
				sells += 1
				Remotes.sell:FireServer()
			end
		elseif autoWalk or forceSellWalk then
			-- straight at the machine first; if that side is blocked, try 8 spots around it
			local p = sellPoint()
			if p and sellTry > 0 then
				local angle = (sellTry - 1) * math.pi / 4
				local ring = p + Vector3.new(math.cos(angle) * 7, 0, math.sin(angle) * 7)
				p = groundBelow(ring) or ring
			end
			if p and not walkTo(hum, root, p, "sell" .. sellTry) then
				sellTry = (sellTry + 1) % 9
				route.goal, route.wps, route.failedGoal = nil, nil, nil
				if sellTry == 0 and not sellWarned then
					sellWarned = true
					Window:Notify("can't reach the sell machine from here", "warn", 6)
				end
			end
		end
		return
	end
	sellTry, sellWarned = 0, false

	if not autoWalk then return end
	-- with the magnet ready, anything inside its 20 studs is work right here: stand still and let it pull
	local magnetReady = autoTools and autoPull and toolsReady and useTool.magnet and s.magnet and not magnetCooling(s)
	if #nearby > 0 or (magnetReady and (magnetOn() or magnetPlanN >= 1)) then
		if walking then stopWalking() end
		return
	end
	if not targetId or Field.state(targetId) ~= 0 then
		-- the magnet reaches high screws your hands can't, so walk to those too when it's ready
		local vertical = magnetReady and ((MAG.RANGE or 20) - 2) or (s.reachDist - 1)
		targetId, targetSince = pickTarget(s, h, vertical), os.clock()
		route.goal, route.wps, route.failedGoal = nil, nil, nil
	end
	if not targetId then
		-- nothing (reachable) left in this room: head for the next room, if the chapter has one
		local nextStage = currentStage() + 1
		local st = type(Layout.stages) == "table" and Layout.stages[nextStage]
		if type(st) == "table" and typeof(st.origin) == "Vector3" then
			local goal = groundBelow(st.origin) or st.origin
			if walkTo(hum, root, goal, "room" .. nextStage) then return end
			progress.key = nil -- not getting there (door still shut?): try again shortly
			route.goal, route.wps, route.failedGoal = nil, nil, nil
		end
		-- last room, or the way on is shut: give the "unreachable" screws another go
		if remaining > 0 and next(skip) then table.clear(skip) end
		return
	end
	if targetGoalFor ~= targetId then
		targetGoalFor, targetGoal = targetId, standPoint(Layout.list[targetId], root.Position.Y)
	end
	local goal = targetGoal
	if not walkTo(hum, root, goal, targetId) then
		skip[targetId] = os.clock() + 20 -- really not getting any closer: try others for a while
		targetId = nil
		route.goal, route.wps, route.failedGoal = nil, nil, nil
	end
end

local function buyTick()
	local s = stats()
	if not (s and s.costs and inRoom()) then return end
	local gems = LocalPlayer:GetAttribute("Gems")
	gems = type(gems) == "number" and gems or 0
	local gemPriced = (Constants and Constants.GEM_UPGRADES) or {}
	-- cheapest affordable item first, one purchase per tick so the balance can update in between
	local bestKey, bestCost
	for key in pairs(buyKeys) do
		local cost = s.costs[key] -- nil once maxed, or before you own the tool it upgrades
		if cost and os.clock() - (lastBuy[key] or 0) > 3 then
			local affordable
			if gemPriced[key] then
				affordable = allowGems and gems >= cost
			else
				affordable = s.coins >= cost
			end
			if affordable and (not bestCost or cost < bestCost) then bestKey, bestCost = key, cost end
		end
	end
	if not bestKey then return end
	lastBuy[bestKey] = os.clock()
	Remotes.buy:FireServer(bestKey)
	local level = isUpgrade[bestKey] and s.levels and s.levels[bestKey]
	Window:Notify(("bought %s%s for %s"):format(
		nameOf[bestKey] or bestKey,
		level and (" lv" .. (level + 1)) or "",
		gemPriced[bestKey] and (bestCost .. " gems") or cash(bestCost)
	), "ok")
end

local function infoTick()
	local s = stats()
	if not s then return end
	local bagText = s.bagInf and (s.bag .. "/inf") or (s.bag .. "/" .. s.bagCap)
	bagLabel.Text = "bag: " .. bagText .. (mode == "sell" and "  (selling)" or "")
	cashLabel.Text = "cash: " .. cash(s.coins)
	if inCombat() then
		roomLabel.Text = ("fight: %d targets · %s · %d shots"):format(fightCount, fightTarget and "shooting" or "no clear shot", shot.fired)
	else
		roomLabel.Text = ("room: stage %d · %d screws left · %d in reach"):format(currentStage(), remaining, #nearby)
	end
	local toolText = tostring(currentTool() or "?")
	if s.magnet then
		toolText ..= magnetCooling(s) and " · magnet cooling" or (" · magnet heat %d/%d"):format(s.heat or 0, s.magnetRuntime or 0)
	end
	sessionLabel.Text = ("session: +%d screws · %d sells · %d rockets · tool: %s"):format(
		(s.count or 0) - startCount, sells, shots.rocket + shots.lightning, toolText)
	Window:SetStatus(("bag %s · %s · %d left"):format(bagText, cash(s.coins), remaining))
end

-- run a step without letting it break the loop, but say (once) what went wrong
local reported = {}
local function safe(name, f)
	E() -- every step starts with full permissions, whatever the previous game call did
	local ok, err = pcall(f)
	if not ok then
		local key = name .. tostring(err)
		if not reported[key] then
			reported[key] = true
			warn("[screw hub] " .. name .. ": " .. tostring(err))
		end
	end
end

local tPull, tScan, tWalk, tBuy, tInfo, tTools = 0, 0, 0, 0, 0, 0
Window:Track(RunService.Heartbeat:Connect(function()
	-- the game's own functions can yield and hand this pooled thread back with lower permissions,
	-- which then can't touch the GUI. Re-elevate every tick, and run game calls in their own threads.
	if setthreadidentity then pcall(setthreadidentity, 8) end
	local now = os.clock()
	safe("fight", fightTick) -- every frame, so the gun keeps its fire rate
	if now - tScan >= 0.2 then tScan = now scan() end
	-- the hand pulls no matter which tool is out (the server takes hand pulls with the driver or
	-- magnet equipped too): 22/s on top of the tool instead of the tool alone. It leaves the screw
	-- the driver is on to the driver.
	local fighting = inCombat()
	if fighting then safe("bossJump", bossJumpTick) end -- every frame: the jump windows are short
	if autoPull and not fighting and now - tPull >= 0.05 then
		tPull = now
		local s = stats()
		if s and inRoom() and not bagFull(s) then
			for _, entry in ipairs(nearby) do
				if entry[1] ~= driveTarget and Field.state(entry[1]) == 0 then
					task.spawn(tryPull, entry[1])
					break
				end
			end
		end
	end
	if now - tWalk >= 0.1 then -- often enough that walking never pauses between route points
		tWalk = now
		safe("walk", walkTick)
		if setthreadidentity then pcall(setthreadidentity, 8) end -- sellDistance is game code too
	end
	if now - tTools >= 0.1 then
		tTools = now
		if fighting then safe("release", releaseAll) else safe("tools", toolsTick) end -- the gun takes over in fights
		E()
	end
	if now - tBuy >= 1 then tBuy = now safe("buy", buyTick) end
	if now - tInfo >= 0.5 then tInfo = now safe("info", infoTick) end
end))

-- boss attack announcements (slams, rain, barrages, shockwaves, sweeps) feed the boss dodge
if combat and combat.attack then
	Window:Track(combat.attack.OnClientEvent:Connect(function(...)
		pcall(onBossAttack, ...)
	end))
end

-- a respawn starts from somewhere else: drop the old route
Window:Track(LocalPlayer.CharacterAdded:Connect(function()
	stopWalking()
	route.failedGoal = nil
end))

-- small read-only peek for debugging the walker from outside
getgenv().__screwhub.walkDebug = function()
	local skipped, now = 0, os.clock()
	for _, untilT in pairs(skip) do if untilT > now then skipped += 1 end end
	return {
		mode = mode, walking = walking, target = targetId, skipped = skipped, sellTry = sellTry,
		stage = currentStage(), remaining = remaining, progressKey = progress.key and tostring(progress.key) or "none",
		pathPoints = route.wps and #route.wps or 0, pathStep = route.i, pathBusy = route.busy,
		noPath = route.failedGoal ~= nil, stuckFor = progress.key and math.floor((now - progress.at) * 10) / 10 or 0,
	}
end

Window:OnUnload(function()
	RunService:UnbindFromRenderStep("screwhub_fight")
	FIGHT.fire = false
	pcall(releaseAll)
	clearAim()
	pcall(equip, "hand")
	stopWalking()
	setAntiAfk(false)
end)

Window:Notify("screw_hub loaded · " .. Phosphor.KeyName(Window.hideKey) .. " to hide", "ok", 5)
