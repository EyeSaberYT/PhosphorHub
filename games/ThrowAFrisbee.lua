--!nocheck
-- Throw A Frisbee - auto farm hub on the phosphor UI.
-- Auto train clicks, train boost, auto rebirth, auto throw/train toggles, world travel, movement.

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
assert(Bridge, "[frisbee hub] Bridge missing - did the game change?")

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
local antiAfk = true
local walkSpeedEnabled = false
local walkSpeedValue = 40

local stats = {clicks = 0, boosts = 0, rebirths = 0}
local lastClick, lastBoost, lastRebirthTry = 0, 0, 0
local lastRebirthOk = 0
local lastBoostUntil = 0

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
			worldLabel.Text = "current: " .. tostring(currentWorld())
			Window:SetStatus("str " .. short(currentStrength()) .. " | " .. tostring(currentWorld()))
		end)
		task.wait(0.5)
	end
end)

notify("frisbee hub loaded", "ok", 3)
print("[frisbee hub] loaded")
