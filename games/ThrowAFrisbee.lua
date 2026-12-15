--!nocheck
-- Throw A Frisbee - full progression hub on the phosphor UI.
-- Training/boost/rebirth + gear, arms, discs, trails, eggs, pets, cases, quests, index, event pass.
-- Uses the game's own Bridge channels and readable Registry/replica data.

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
	consider(function() return game:HttpGet(PHOSPHOR_URL .. "?t=" .. os.time()) end)
	if type(isfile) == "function" and isfile("phosphor/ui.lua") then
		consider(function() return readfile("phosphor/ui.lua") end)
	end
	assert(best, "[frisbee hub] couldn't load the Phosphor UI")
	return best
end
local Phosphor = loadPhosphor()

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local VirtualUser = game:GetService("VirtualUser")
local VirtualInputManager = game:GetService("VirtualInputManager")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TeleportService = game:GetService("TeleportService")
local LocalPlayer = Players.LocalPlayer

local function E() if setthreadidentity then pcall(setthreadidentity, 8) end end
E()

local prevHub = getgenv().__frisbeehub
if type(prevHub) == "table" and type(prevHub.stop) == "function" then pcall(prevHub.stop) end

---------------------------------------------------------------- game modules

local Shared = ReplicatedStorage:WaitForChild("Shared", 15)
local Network = ReplicatedStorage:WaitForChild("Network", 15)
assert(Shared and Network, "[frisbee hub] game modules missing (wrong game?)")

local function req(parent, name)
	local mod = parent and parent:FindFirstChild(name)
	if not mod then return nil end
	local ok, res = pcall(require, mod)
	return ok and res or nil
end

local Bridge = req(Network, "Bridge")
local WorldJourney = req(Shared, "WorldJourney")
local FieldMath = req(Shared, "FieldMath")
local Configuration = req(Shared, "Configuration")
local Registry = req(Shared, "Registry")
local EventPass = req(Shared, "EventPass")
assert(Bridge, "[frisbee hub] Bridge missing - did the game change?")

local Controllers = ReplicatedStorage:FindFirstChild("Controllers")
local HatchController = req(Controllers, "HatchController")
local CaseRollController = req(Controllers, "CaseRollController")

local PlayerScripts = LocalPlayer:FindFirstChildOfClass("PlayerScripts")
local ClientLoader = PlayerScripts and PlayerScripts:FindFirstChild("ClientLoader")
local Modules = ClientLoader and ClientLoader:FindFirstChild("Modules")
local DataAggregation = req(Modules, "DataAggregation")

local function fireBridge(name, a, b, c)
	local br = Bridge and Bridge[name]
	if not br or type(br.Fire) ~= "function" then return false, "no bridge" end
	local ok, err = pcall(function() br:Fire(a, b, c) end)
	return ok, err
end
local function getBridge(name, a, b, c)
	local br = Bridge and Bridge[name]
	if not br or type(br.Get) ~= "function" then return nil, "no bridge" end
	local ok, res = pcall(function() return br:Get(a, b, c) end)
	if ok then return res end
	return nil, res
end

---------------------------------------------------------------- helpers

local function character() return LocalPlayer.Character end
local function humanoid() local c = character() return c and c:FindFirstChildOfClass("Humanoid") end
local function rootPart() local c = character() return c and c:FindFirstChild("HumanoidRootPart") end

local function attr(name)
	local ok, v = pcall(function() return LocalPlayer:GetAttribute(name) end)
	if ok then return v end
	return nil
end

local function short(n)
	n = tonumber(n) or 0
	local a = math.abs(n)
	local units = {{1e12, "T"}, {1e9, "B"}, {1e6, "M"}, {1e3, "K"}}
	for _, u in ipairs(units) do
		if a >= u[1] then
			local s = string.format("%.2f%s", n / u[1], u[2])
			return (s:gsub("%.0+([KMBT])", "%1"):gsub("(%.[1-9])0([KMBT])", "%1%2"))
		end
	end
	if a >= 1000 then return string.format("%.0f", n) end
	if a >= 10 then return string.format("%.1f", n) end
	return string.format("%.2f", n)
end

local Window
local function notify(msg, kind, sec)
	pcall(function() if Window then Window:Notify(msg, kind or "info", sec or 3) end end)
end

---------------------------------------------------------------- state

local alive = true
local autoTrainClick = true
local autoTrainBoost = true
local autoEquipTrain = false
local autoRebirth = false
local autoSetAutoThrow = false
local autoSetAutoTrain = false
local autoProgress = true
local autoGear = true
local autoArms = true
local autoFrisbee = true
local autoTrail = true
local autoEggs = true
local autoPets = true
local autoCases = true
local autoRewards = true
local autoWorldTravel = false
local antiAfk = true
local walkSpeedEnabled = false
local walkSpeedValue = 40
local throwBatchTarget = 100
local throwBatchDone = 0
local throwBatchRunning = false
local throwBatchStop = false

local stats = {
	clicks = 0, boosts = 0, rebirths = 0,
	gear = 0, arms = 0, frisbees = 0, trails = 0,
	eggs = 0, pets = 0, cases = 0, quests = 0, index = 0, event = 0, travel = 0,
}
local lastClick, lastBoost, lastRebirthTry = 0, 0, 0
local lastRebirthOk = 0
local lastBoostUntil = 0
local nextGear, nextArms, nextFrisbee, nextTrail = 0, 0, 0, 0
local nextEgg, nextPets, nextCase, nextQuest, nextIndex, nextEvent, nextTravel = 0, 0, 0, 0, 0, 0, 0

local function isTraining()
	return attr("Training") == true
end

local function currentWorld()
	local w = attr("CurrentWorld")
	if type(w) == "string" and w ~= "" then return w end
	return "SunnyPark"
end

local function currentStrength()
	return tonumber(attr("Strength")) or 0
end

---------------------------------------------------------------- progression data

local function snapshot()
	if not DataAggregation or type(DataAggregation.GetReplica) ~= "function" then return nil end
	local ok, rep = pcall(function() return DataAggregation:GetReplica() end)
	if ok and type(rep) == "table" and type(rep.Data) == "table" then return rep.Data end
end

local function cashOf(d) return tonumber(d and d.Cash) or 0 end
local function rebirthsOf(d) return tonumber(attr("Rebirths") or (d and d.Rebirths)) or 0 end
local function levelOf(d) return tonumber(attr("HighestLevel") or (d and d.HighestLevel)) or 0 end

local function worldUnlocked(w)
	if not w or w == "" then return true end
	if w == "SunnyPark" then return true end
	return attr("Unlocked" .. w) == true
end

local function eggStandCFrame(id)
	local model = workspace:FindFirstChild("EggStand_" .. tostring(id), true)
	if not model then return nil end
	local ok, cf = pcall(function() return model:GetModelCFrame() end)
	return ok and cf or nil
end

local function bestEquipment(d)
	local cash, tier = cashOf(d), tonumber(attr("EquippedTier") or (d and d.EquippedTier)) or 0
	local best
	for _, e in pairs(Registry and Registry.Equipment or {}) do
		if type(e) == "table" and tonumber(e.Tier) and e.Tier > tier then
			if (tonumber(e.Cost) or math.huge) <= cash then
				if not best or e.Tier > best.Tier then best = e end
			end
		end
	end
	return best
end

local function bestArms(d)
	local owned = d and d.Arms
	if type(owned) ~= "table" then return nil end
	local best
	for id, e in pairs(Registry and Registry.Arms or {}) do
		if type(e) == "table" and owned[id] then
			local mult = tonumber(e.StrengthMultiplier) or 0
			if not best or mult > (tonumber(best.StrengthMultiplier) or 0) then best = e end
		end
	end
	return best
end

local function bestFrisbee(d)
	local unlocked = d and type(d.UnlockedFrisbees) == "table" and d.UnlockedFrisbees or {}
	local cash, rb = cashOf(d), rebirthsOf(d)
	local buy, equip
	for id, e in pairs(Registry and Registry.Frisbees or {}) do
		if type(e) == "table" and not e.Premium and not e.Exclusive then
			local cm = tonumber(e.CoinMultiplier) or 0
			if unlocked[id] == true then
				if not equip or cm > (tonumber(equip.CoinMultiplier) or 0) then equip = e end
			elseif (tonumber(e.Cost) or math.huge) <= cash and (tonumber(e.Rebirths) or 0) <= rb then
				if not buy or cm > (tonumber(buy.CoinMultiplier) or 0) then buy = e end
			end
		end
	end
	return buy, equip
end

local function bestTrail(d)
	local unlocked = d and type(d.UnlockedTrails) == "table" and d.UnlockedTrails or {}
	local cash = cashOf(d)
	local buy, equip
	for id, e in pairs(Registry and Registry.Trails or {}) do
		if type(e) == "table" and not e.Premium and not e.Exclusive then
			local bonus = tonumber(e.CoinBonus) or 0
			if unlocked[id] == true then
				if not equip or bonus > (tonumber(equip.CoinBonus) or 0) then equip = e end
			elseif (tonumber(e.Cost) or math.huge) <= cash then
				if not buy or bonus > (tonumber(buy.CoinBonus) or 0) then buy = e end
			end
		end
	end
	return buy, equip
end

local function bestEgg(d)
	local eggs = Registry and Registry.Pets and Registry.Pets.Eggs
	if type(eggs) ~= "table" then return nil end
	local cash, lvl = cashOf(d), levelOf(d)
	local best
	for _, e in pairs(eggs) do
		if type(e) == "table" then
			local price, order = tonumber(e.Price) or 0, tonumber(e.Order) or 0
			if price > 0 and price <= cash and (tonumber(e.UnlockLevel) or 0) <= lvl and worldUnlocked(e.World) then
				if not best or order > (tonumber(best.Order) or 0) then best = e end
			end
		end
	end
	return best
end

local function caseId(d)
	local best, bestOrder
	for id, e in pairs(Registry and Registry.Cases or {}) do
		if type(e) == "table" and (tonumber(e.UnlockLevel) or 0) <= levelOf(d) then
			local order = tonumber(e.Order) or 0
			if not best or order > bestOrder then best, bestOrder = id, order end
		end
	end
	return best
end

local function claimableQuest(d)
	local q = d and d.Quests
	if type(q) ~= "table" then return nil end
	for i = 1, (tonumber(Configuration and Configuration.Quests and Configuration.Quests.Slots) or 3) do
		local v = q[i]
		if type(v) == "table" and tonumber(v.Progress) and tonumber(v.Target) and v.Progress >= v.Target then
			return i, v
		end
	end
end

local function eventSeasonId()
	if type(EventPass) ~= "table" or type(EventPass.Season) ~= "function" then return nil end
	local ok, s = pcall(function() return EventPass.Season() end)
	if ok and type(s) == "table" then return s.Id or s.SeasonId end
end

local function planText()
	local d = snapshot()
	local bits = {}
	local g = bestEquipment(d)
	local ab = bestArms(d)
	local fbuy, feq = bestFrisbee(d)
	local tbuy, teq = bestTrail(d)
	local egg = bestEgg(d)
	local cid = caseId(d)
	local qi = claimableQuest(d)
	if g then table.insert(bits, "gear:" .. tostring(g.Id)) end
	if ab and ab.Id ~= attr("EquippedArms") then table.insert(bits, "arms:" .. tostring(ab.Id)) end
	if fbuy then table.insert(bits, "disc: buy " .. tostring(fbuy.Id)) elseif feq and feq.Id ~= attr("SelectedFrisbee") then table.insert(bits, "disc: " .. tostring(feq.Id)) end
	if tbuy then table.insert(bits, "trail: buy " .. tostring(tbuy.Id)) elseif teq and teq.Id ~= attr("SelectedTrail") then table.insert(bits, "trail: " .. tostring(teq.Id)) end
	if egg then table.insert(bits, "egg:" .. tostring(egg.Id)) end
	if cid then table.insert(bits, "case:" .. tostring(cid)) end
	if qi then table.insert(bits, "quest:" .. tostring(qi)) end
	if eventSeasonId() then table.insert(bits, "event pass") end
	return #bits > 0 and table.concat(bits, " | ") or "all caught up"
end

---------------------------------------------------------------- actions

local function equipTrainTool()
	local c = character()
	if not c then return false end
	local hum = humanoid()
	if not hum then return false end
	local tool = c:FindFirstChild("Train") or LocalPlayer.Backpack:FindFirstChild("Train")
	if not tool or not tool:IsA("Tool") then return false end
	if tool.Parent == c then return true end
	pcall(function() hum:EquipTool(tool) end)
	return tool.Parent == c
end

local function unequipTrainTool()
	local hum = humanoid()
	if hum then pcall(function() hum:UnequipTools() end) end
end

local function doTrainClick()
	if not autoTrainClick or not isTraining() then return end
	local now = os.clock()
	if now - lastClick < 0.13 then return end -- ~7-8/sec, respects MaxPerSecond
	lastClick = now
	local ok = fireBridge("TrainClick")
	if ok then stats.clicks += 1 end
end

-- Uses the game's own Throw button so ThrowController performs its normal
-- charge/release flow. Direct Bridge.ThrowHold/ThrowRelease calls are rejected
-- because the controller must own the client-side throw state.
local function throwButton()
	local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
	local main = pg and pg:FindFirstChild("MainUI")
	local pad = main and main:FindFirstChild("ThrowPad")
	local button = pad and pad:FindFirstChild("Throw")
	if button and button:IsA("GuiButton") and button.Visible and button.Active then
		return button
	end
end

local function startThrowBatch()
	if throwBatchRunning then return end
	local button = throwButton()
	if not button then
		notify("Walk to a throw zone first.", "warn", 4)
		return
	end
	throwBatchDone = 0
	throwBatchStop = false
	throwBatchRunning = true
	notify("Starting " .. tostring(throwBatchTarget) .. " throws.", "info", 3)
	task.spawn(function()
		while alive and not throwBatchStop and throwBatchDone < throwBatchTarget do
			local b = throwButton()
			if not b then
				notify("Batch stopped: throw button unavailable.", "warn", 4)
				break
			end
			local p, s = b.AbsolutePosition, b.AbsoluteSize
			local x, y = p.X + s.X / 2, p.Y + s.Y / 2
			local ok = pcall(function()
				VirtualInputManager:SendMouseButtonEvent(x, y, 0, true, game, 0)
				task.wait(1.0)
				VirtualInputManager:SendMouseButtonEvent(x, y, 0, false, game, 0)
			end)
			if not ok then break end
			throwBatchDone += 1
			stats.throws = (stats.throws or 0) + 1
			task.wait(1.35)
		end
		throwBatchRunning = false
		if throwBatchStop then
			notify("Throw batch stopped at " .. tostring(throwBatchDone) .. ".", "warn", 3)
		elseif throwBatchDone >= throwBatchTarget then
			notify("Throw batch complete: " .. tostring(throwBatchDone) .. ".", "ok", 4)
		end
	end)
end

local function stopThrowBatch()
	throwBatchStop = true
end

local function boostUntil()
	return tonumber(attr("TrainBoostUntil")) or 0
end

lastBoostUntil = boostUntil()

local function boostRemaining()
	return math.max(0, boostUntil() - workspace:GetServerTimeNow())
end

-- the game's x2 popup is PlayerGui.MainUI.TrainBoost (a NavyKit button with an x2 label)
local function boostPopupVisible()
	local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
	local main = pg and pg:FindFirstChild("MainUI")
	if not main then return false end
	for _, v in ipairs(main:GetDescendants()) do
		if v:IsA("GuiButton") and v.Name == "TrainBoost" and v.Visible then return true end
	end
	return false
end

local function doTrainBoost()
	if not autoTrainBoost or not isTraining() then return end
	if boostRemaining() > 0.25 then return end -- already doubled; don't waste the window

	local now = os.clock()
	local every = 8
	if Configuration and Configuration.TrainBoost and tonumber(Configuration.TrainBoost.Every) then
		every = tonumber(Configuration.TrainBoost.Every)
	end

	local popup = boostPopupVisible()
	if not popup and now - lastBoost < (every + 0.5) then return end -- fallback if the UI was missed
	lastBoost = now

	fireBridge("TrainBoost")
end

local function doRebirth()
	if not autoRebirth then return end
	local now = os.clock()
	if now - lastRebirthTry < 5 then return end
	lastRebirthTry = now
	local res = getBridge("Rebirth")
	if type(res) == "table" and res.Success then
		stats.rebirths += 1
		lastRebirthOk = os.clock()
		notify("Rebirthed! (total: " .. tostring(attr("Rebirths") or "?") .. ")", "ok", 4)
	end
end

local function applyAutoToggles()
	if autoSetAutoTrain then
		if attr("AutoTrain") ~= true then fireBridge("SetAutoTrain", true) end
	end
	if autoSetAutoThrow then
		if attr("AutoThrow") ~= true then fireBridge("SetAutoThrow", true) end
	end
end

local function travelTo(worldId)
	if type(worldId) ~= "string" or worldId == "" then return end
	local ok = fireBridge("TravelToWorld", worldId)
	if ok then
		notify("Traveling to " .. worldId .. " ...", "info", 3)
	else
		notify("Travel failed (not unlocked?)", "warn", 3)
	end
end

local function controllerBusy(ctrl, name)
	if type(ctrl) ~= "table" or type(ctrl[name]) ~= "function" then return false end
	local ok, busy = pcall(function() return ctrl[name]() end)
	return ok and busy == true
end

local function doGear(d)
	if not autoProgress or not autoGear or os.clock() < nextGear then return end
	local e = bestEquipment(d)
	if not e then return end
	nextGear = os.clock() + 2
	local res = getBridge("BuyEquipment", e.Id)
	if type(res) == "table" and (res.Success or res.Reason == "OWNED") then
		fireBridge("EquipEquipment", e.Id)
		if res.Success then
			stats.gear += 1
			notify("Bought " .. tostring(e.DisplayName or e.Id), "ok", 3)
		end
	end
end

local function doArms(d)
	if not autoProgress or not autoArms or os.clock() < nextArms then return end
	local e = bestArms(d)
	if not e then return end
	nextArms = os.clock() + 3
	if e.Id == attr("EquippedArms") then return end
	local res = getBridge("EquipArms", e.Id)
	if type(res) == "table" and res.Success then
		stats.arms += 1
		notify("Equipped " .. tostring(e.DisplayName or e.Id), "ok", 3)
	end
end

local function doFrisbee(d)
	if not autoProgress or not autoFrisbee or os.clock() < nextFrisbee then return end
	local buy, equip = bestFrisbee(d)
	if buy then
		nextFrisbee = os.clock() + 2
		local res = getBridge("BuyFrisbee", buy.Id)
		if type(res) == "table" and res.Success then
			stats.frisbees += 1
			fireBridge("SelectFrisbee", buy.Id)
			notify("Bought disc " .. tostring(buy.Id), "ok", 3)
		end
		return
	end
	if equip and equip.Id ~= attr("SelectedFrisbee") then
		nextFrisbee = os.clock() + 2
		if fireBridge("SelectFrisbee", equip.Id) then stats.frisbees += 1 end
	end
end

local function doTrail(d)
	if not autoProgress or not autoTrail or os.clock() < nextTrail then return end
	local buy, equip = bestTrail(d)
	if buy then
		nextTrail = os.clock() + 2
		local res = getBridge("BuyTrail", buy.Id)
		if type(res) == "table" and res.Success then
			stats.trails += 1
			fireBridge("SelectTrail", buy.Id)
			notify("Bought trail " .. tostring(buy.Id), "ok", 3)
		end
		return
	end
	if equip and equip.Id ~= attr("SelectedTrail") then
		nextTrail = os.clock() + 2
		if fireBridge("SelectTrail", equip.Id) then stats.trails += 1 end
	end
end

local function doEgg(d)
	if not autoProgress or not autoEggs or os.clock() < nextEgg then return end
	if controllerBusy(HatchController, "Playing") then return end
	local egg = bestEgg(d)
	if not egg then return end
	nextEgg = os.clock() + 5
	local stand = eggStandCFrame(egg.Id)
	local root = rootPart()
	local restore = root and root.CFrame
	if stand and root then
		pcall(function() root.CFrame = CFrame.new(stand.Position + Vector3.new(0, 3, 5)) end)
		task.wait(0.2)
	end
	pcall(function() if type(HatchController) == "table" and type(HatchController.Hold) == "function" then HatchController.Hold(true) end end)
	local res = getBridge("HatchEgg", egg.Id, 1)
	pcall(function() if type(HatchController) == "table" and type(HatchController.Hold) == "function" then HatchController.Hold(false) end end)
	if restore and root then
		task.delay(0.3, function()
			if alive and root.Parent then pcall(function() root.CFrame = restore end) end
		end)
	end
	if type(res) == "table" and res.Success then
		stats.eggs += 1
		nextPets = os.clock() + 1
		notify("Hatched " .. tostring(egg.Name or egg.Id), "ok", 3)
	end
end

local function doPets()
	if not autoProgress or not autoPets or os.clock() < nextPets then return end
	nextPets = os.clock() + 15
	if fireBridge("EquipBestPets") then stats.pets += 1 end
end

local function doCase(d)
	if not autoProgress or not autoCases or os.clock() < nextCase then return end
	if controllerBusy(CaseRollController, "IsRolling") then return end
	local id = caseId(d)
	if not id then return end
	nextCase = os.clock() + 5
	local res = getBridge("OpenCase", id)
	if type(res) == "table" and res.Success then
		stats.cases += 1
		local offer = res.Offer
		if type(offer) == "table" and not offer.Granted and not offer.Owned and (tonumber(offer.Price) or 0) <= cashOf(d) then
			local bought = getBridge("BuyOffer")
			if type(bought) == "table" and bought.Success then
				notify("Case reward claimed", "ok", 3)
			end
		end
	end
end

local function doRewards()
	if not autoProgress or not autoRewards then return end
	local d = snapshot()
	if os.clock() >= nextQuest then
		local i = claimableQuest(d)
		if i then
			nextQuest = os.clock() + 2
			local res = getBridge("QuestClaim", 5, i)
			if type(res) == "table" and res.Success then stats.quests += 1 end
		end
	end
	if os.clock() >= nextIndex then
		nextIndex = os.clock() + 15
		local res = getBridge("ClaimIndex", "")
		if type(res) == "table" and res.Success then stats.index += 1 end
	end
	if os.clock() >= nextEvent then
		nextEvent = os.clock() + 15
		local season = eventSeasonId()
		if season then
			local res = getBridge("EventPassClaimAll", 10, season)
			if type(res) == "table" and res.Success then stats.event += 1 end
		end
	end
end

local function doWorldTravel()
	if not autoProgress or not autoWorldTravel or isTraining() or os.clock() < nextTravel then return end
	if type(WorldJourney) ~= "table" or type(WorldJourney.Order) ~= "table" then return end
	local here = currentWorld()
	local best
	for _, w in ipairs(WorldJourney.Order) do
		if w ~= here and attr("Unlocked" .. w) == true then best = w end
	end
	if best then
		nextTravel = os.clock() + 30
		if fireBridge("TravelToWorld", best) then stats.travel += 1 end
	end
end

local function doProgression()
	if not autoProgress then return end
	local d = snapshot()
	local steps = {
		{doGear, d}, {doArms, d}, {doFrisbee, d}, {doTrail, d},
		{doEgg, d}, {doPets}, {doCase, d}, {doRewards}, {doWorldTravel},
	}
	for _, step in ipairs(steps) do
		local ok, err = pcall(step[1], step[2])
		if not ok then warn("[frisbee hub] progress: " .. tostring(err)) end
	end
end

---------------------------------------------------------------- anti afk / movement

local afkConn
local function setAntiAfk(on)
	if afkConn then afkConn:Disconnect() afkConn = nil end
	if on then
		afkConn = LocalPlayer.Idled:Connect(function()
			pcall(function()
				VirtualUser:CaptureController()
				VirtualUser:ClickButton2(Vector2.new())
			end)
		end)
	end
end

local function stopHub()
	alive = false
	setAntiAfk(false)
end

getgenv().__frisbeehub = {
	stats = stats,
	stop = stopHub,
	boostRemaining = boostRemaining,
	boostPopupVisible = boostPopupVisible,
	snapshot = snapshot,
	plan = planText,
}

RunService.Heartbeat:Connect(function()
	if not alive then return end
	if walkSpeedEnabled then
		local hum = humanoid()
		if hum then hum.WalkSpeed = walkSpeedValue end
	end
end)

---------------------------------------------------------------- UI

local placeName = "Throw A Frisbee"
pcall(function()
	local info = game:GetService("MarketplaceService"):GetProductInfo(game.PlaceId, Enum.InfoType.Asset)
	if info and info.Name then placeName = info.Name end
end)

Window = Phosphor:CreateWindow({
	Name = "frisbee hub",
	ConfigName = "frisbeehub",
	Width = 470,
	Height = 520,
	HideKey = Enum.KeyCode.RightShift,
	Reload = 'loadstring(game:HttpGet("https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/refs/heads/main/games/ThrowAFrisbee.lua?t=" .. os.time()))()'
})

Window:SetStatus(placeName)

local TabFarm = Window:Tab("farm")
local TabWorld = Window:Tab("world")
local TabPlayer = Window:Tab("player")

TabFarm:Section("training")
TabFarm:Toggle({Name = "auto_train_click", Desc = "spams TrainClick while training (~7/sec)", Default = true, Callback = function(v) autoTrainClick = v end})
TabFarm:Toggle({Name = "auto_train_boost", Desc = "grabs the x2 boost popup the moment it appears (with cooldown fallback)", Default = true, Callback = function(v) autoTrainBoost = v end})
TabFarm:Toggle({Name = "auto_equip_train", Desc = "equips the Train tool when idle", Default = false, Callback = function(v)
	autoEquipTrain = v
	if not v then unequipTrainTool() end
end})

TabFarm:Section("auto toggles (server)")
TabFarm:Toggle({Name = "auto_train_server", Desc = "keeps AutoTrain enabled via Bridge (needs gamepass)", Default = false, Callback = function(v) autoSetAutoTrain = v end})
TabFarm:Toggle({Name = "auto_throw_server", Desc = "keeps AutoThrow enabled via Bridge (needs gamepass)", Default = false, Callback = function(v) autoSetAutoThrow = v end})

TabFarm:Section("rebirth")
TabFarm:Toggle({Name = "auto_rebirth", Desc = "rebirths when available (checks every 5s)", Default = false, Callback = function(v) autoRebirth = v end})
TabFarm:Button({Name = "rebirth_now", Desc = "try rebirth once", Callback = function()
	local res = getBridge("Rebirth")
	if type(res) == "table" then
		if res.Success then
			stats.rebirths += 1
			notify("Rebirthed!", "ok", 3)
		else
			notify("Not ready / " .. tostring(res.Reason or res.Error or "failed"), "warn", 4)
		end
	else
		notify("Rebirth: no response", "warn", 3)
	end
end})

TabFarm:Section("stats")
local lblStrength = TabFarm:Label("strength: ...")
local lblWorld = TabFarm:Label("world: ...")
local lblTraining = TabFarm:Label("training: ...")
local lblBoost = TabFarm:Label("x2 boost: off | popup: false")
local lblStats = TabFarm:Label("clicks: 0 | boosts: 0 | rebirths: 0")
TabFarm:Section("throw batches")
TabFarm:Slider({Name = "throw_count", Desc = "throws in the next batch", Min = 1, Max = 500, Default = 100, Step = 1, Callback = function(v)
	throwBatchTarget = math.floor(v)
end})
TabFarm:Button({Name = "start_throw_batch", Hint = "100 throws", Callback = startThrowBatch})
TabFarm:Button({Name = "stop_throw_batch", Hint = "stop safely", Callback = stopThrowBatch})
local lblThrows = TabFarm:Label("batch: idle | 0/100")

local TabAuto = Window:Tab("auto")

TabAuto:Section("progression loop")
TabAuto:Toggle({Name = "auto_progress", Desc = "master switch for all progression features", Default = true, Callback = function(v) autoProgress = v end})
TabAuto:Toggle({Name = "auto_buy_gear", Desc = "buys and equips the highest affordable bar", Default = true, Callback = function(v) autoGear = v end})
TabAuto:Toggle({Name = "auto_equip_arms", Desc = "equips the strongest owned arms", Default = true, Callback = function(v) autoArms = v end})
TabAuto:Toggle({Name = "auto_buy_discs", Desc = "buys/equips the best non-Robux disc", Default = true, Callback = function(v) autoFrisbee = v end})
TabAuto:Toggle({Name = "auto_buy_trails", Desc = "buys/equips the best non-event trail", Default = true, Callback = function(v) autoTrail = v end})

TabAuto:Section("pets and cases")
TabAuto:Toggle({Name = "auto_hatch_eggs", Desc = "teleports to the stand, hatches the best affordable egg, returns", Default = true, Callback = function(v) autoEggs = v end})
TabAuto:Toggle({Name = "auto_equip_best_pets", Desc = "uses the game's EquipBestPets bridge", Default = true, Callback = function(v) autoPets = v end})
TabAuto:Toggle({Name = "auto_cases", Desc = "opens the case and claims its offer when affordable", Default = true, Callback = function(v) autoCases = v end})

TabAuto:Section("rewards")
TabAuto:Toggle({Name = "auto_claim_rewards", Desc = "claims quests, pet index, and event pass rewards", Default = true, Callback = function(v) autoRewards = v end})
TabAuto:Toggle({Name = "auto_world_travel", Desc = "moves to the furthest unlocked world (off by default)", Default = false, Callback = function(v) autoWorldTravel = v end})
local lblPlan = TabAuto:Label("next: ...")
local lblCounts = TabAuto:Label("gear 0 | arms 0 | discs 0 | trails 0")
local lblProgress = TabAuto:Label("eggs 0 | pets 0 | cases 0 | quests 0 | index 0 | event 0")
TabAuto:Label("Robux-only spins, gifts, and passes are never purchased.")

TabWorld:Section("travel")
local worldLabel = TabWorld:Label("current: " .. tostring(currentWorld()))
local worldIds = {"SunnyPark","MoonlitMeadow","MountOlympus","NeonCity","Atlantis","Andromeda"}
if WorldJourney and type(WorldJourney.Order) == "table" and #WorldJourney.Order > 0 then
	worldIds = WorldJourney.Order
end
for _, wid in ipairs(worldIds) do
	local wname = wid
	if FieldMath and FieldMath.Worlds and FieldMath.Worlds[wid] and FieldMath.Worlds[wid].Name then
		wname = FieldMath.Worlds[wid].Name
	end
	TabWorld:Button({Name = "go_" .. string.lower(wid), Desc = "travel to " .. tostring(wname), Callback = function()
		travelTo(wid)
	end})
end

TabWorld:Section("info")
TabWorld:Label("Travel uses the game's Bridge (must be unlocked).")

TabPlayer:Section("movement")
TabPlayer:Toggle({Name = "walkspeed_enabled", Desc = "override WalkSpeed", Default = false, Callback = function(v) walkSpeedEnabled = v end})
TabPlayer:Slider({Name = "walkspeed", Desc = "WalkSpeed value", Min = 16, Max = 200, Default = 40, Step = 1, Callback = function(v) walkSpeedValue = v end})

TabPlayer:Section("misc")
TabPlayer:Toggle({Name = "anti_afk", Desc = "prevents idle kick", Default = true, Callback = function(v) antiAfk = v setAntiAfk(v) end})
TabPlayer:Button({Name = "rejoin", Desc = "rejoin this server", Callback = function()
	pcall(function() TeleportService:TeleportToPlaceInstance(game.PlaceId, game.JobId, LocalPlayer) end)
end})
TabPlayer:Button({Name = "unload", Desc = "stop the hub", Callback = function()
	stopHub()
	pcall(function() Window:Destroy() end)
end})

setAntiAfk(antiAfk)

---------------------------------------------------------------- loops

task.spawn(function()
	while alive do
		local ok, err = pcall(function()
			applyAutoToggles()
			if autoEquipTrain and not isTraining() then
				-- don't fight the game's own training state; only equip if user wants
			elseif autoEquipTrain and isTraining() then
				-- keep equipped
				local c = character()
				if c and not c:FindFirstChild("Train") then equipTrainTool() end
			end
			doTrainClick()
		end)
		if not ok then warn("[frisbee hub] click loop: " .. tostring(err)) end
		task.wait(0.07)
	end
end)

task.spawn(function()
	while alive do
		local ok, err = pcall(function()
			if autoEquipTrain then
				local c = character()
				if c and not c:FindFirstChild("Train") then equipTrainTool() end
			end
			doTrainBoost()
			doRebirth()
		end)
		if not ok then warn("[frisbee hub] main loop: " .. tostring(err)) end
		task.wait(0.5)
	end
end)

task.spawn(function()
	while alive do
		pcall(function() doProgression() end)
		task.wait(1)
	end
end)

task.spawn(function()
	while alive do
		pcall(function()
			lblStrength.Text = "strength: " .. short(currentStrength()) .. " | rebirths: " .. tostring(attr("Rebirths") or 0)
			lblWorld.Text = "world: " .. tostring(currentWorld()) .. " | best throw: " .. tostring(attr("WorldBest") or 0) .. "m"
			lblTraining.Text = "training: " .. tostring(isTraining()) .. " | autoThrow: " .. tostring(attr("AutoThrow")) .. " | autoTrain: " .. tostring(attr("AutoTrain"))
			local bUntil = boostUntil()
			if bUntil > lastBoostUntil then stats.boosts += 1 end
			lastBoostUntil = bUntil
			local rem = boostRemaining()
			lblBoost.Text = "x2 boost: " .. (rem > 0 and string.format("%.1fs", rem) or "off") .. " | popup: " .. tostring(boostPopupVisible())
			lblStats.Text = "clicks: " .. tostring(stats.clicks) .. " | boosts: " .. tostring(stats.boosts) .. " | rebirths: " .. tostring(stats.rebirths)
			lblThrows.Text = "batch: " .. (throwBatchRunning and "running" or "idle") .. " | " .. tostring(throwBatchDone) .. "/" .. tostring(throwBatchTarget)
			lblPlan.Text = "next: " .. planText()
			lblCounts.Text = "gear " .. tostring(stats.gear) .. " | arms " .. tostring(stats.arms) .. " | discs " .. tostring(stats.frisbees) .. " | trails " .. tostring(stats.trails)
			lblProgress.Text = "eggs " .. tostring(stats.eggs) .. " | pets " .. tostring(stats.pets) .. " | cases " .. tostring(stats.cases) .. " | quests " .. tostring(stats.quests) .. " | index " .. tostring(stats.index) .. " | event " .. tostring(stats.event)
			worldLabel.Text = "current: " .. tostring(currentWorld())
			Window:SetStatus("str " .. short(currentStrength()) .. " | " .. tostring(currentWorld()))
		end)
		task.wait(0.5)
	end
end)

notify("frisbee hub loaded", "ok", 3)
print("[frisbee hub] loaded")
