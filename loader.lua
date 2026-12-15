--!nocheck
-- PhosphorHub loader: runs the right script for the game you're in.
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/main/loader.lua"))()
--
-- Add a game: put its universe id (game.GameId: the same for every place of a game) in GAMES, or a
-- single place (game.PlaceId) in PLACES. Run the loader in a game it doesn't know and it prints both
-- ids. An entry takes a url, a workspace file, or both (the file wins when it exists: handy for
-- trying out changes before you push them).

local REPO = "https://raw.githubusercontent.com/EyeSaberYT/PhosphorHub/main/"
local LOADER_URL = REPO .. "loader.lua"

local GAMES = {
	[10769757641] = {name = "Steal an Anime Girl Card", url = REPO .. "games/StealAnAnimeGirlCard.lua"},
	[10773092464] = {name = "Unscrew Every Screw", url = REPO .. "games/UnscrewEveryScrew.lua"},
	[3317771874] = {name = "Pet Simulator 99", url = REPO .. "games/PetSimulator99.lua"},
	[10563114921] = {name = "Steal An Egg", url = REPO .. "games/StealAnEgg.lua"},
	[10768056941] = {name = "Throw A Frisbee", url = REPO .. "games/ThrowAFrisbee.lua"},
	-- [1234567890] = {name = "Some Game", url = REPO .. "games/SomeGame.lua"},
}

local PLACES = {
	-- a place entry wins over its game's entry; false = run nothing there
	[109592006922775] = false, -- Unscrew Every Screw lobby: no screw room to farm
	[85920622393590] = false, -- Pet Simulator 99 "Classic!" event: its own engine, no hub for it yet
	[107778070777162] = {name = "Steal An Egg", url = REPO .. "games/StealAnEgg.lua"},
}

local FALLBACK = nil -- every other game, e.g. {name = "my universal script", url = "https://..."}

local SETTINGS = {
	followTeleports = true, -- run again in the next server / game you teleport to
	waitForOwnReload = 8, -- after a teleport: seconds to give a hub that reloads itself (phosphor auto_reload)
	notify = true, -- small Roblox notifications about what it did
}

----------------------------------------------------------------------------------------------------

local genv = getgenv()
genv.__universalLoader = genv.__universalLoader or {}
local memo = genv.__universalLoader
local auto = genv.__universalAuto == true -- true when this run came from a teleport, not from you
genv.__universalAuto = nil

local function notify(text)
	print("[loader] " .. text)
	if not SETTINGS.notify then return end
	task.spawn(function()
		for _ = 1, 10 do -- the notification API isn't ready for the first moments of a join
			local ok = pcall(function()
				game:GetService("StarterGui"):SetCore("SendNotification", {Title = "PhosphorHub", Text = text, Duration = 5})
			end)
			if ok then return end
			task.wait(1)
		end
	end)
end

if not game:IsLoaded() then game.Loaded:Wait() end

-- follow teleports: once per server
local queue = queue_on_teleport or queueonteleport or (syn and syn.queue_on_teleport)
if SETTINGS.followTeleports and queue and not memo.queued then
	memo.queued = true
	pcall(queue, ("getgenv().__universalAuto = true loadstring(game:HttpGet(%q .. \"?t=\" .. os.time()))()"):format(LOADER_URL))
end

local placeEntry = PLACES[game.PlaceId]
local entry = placeEntry
if entry == nil then entry = GAMES[game.GameId] end
if entry == nil then entry = FALLBACK end
if not entry then
	if placeEntry == false then
		notify("nothing to run in this place")
	else
		notify(("no script for this game - GameId %d, PlaceId %d"):format(game.GameId, game.PlaceId))
	end
	return
end
local label = entry.name or entry.file or entry.url or "script"

if auto then
	-- a teleport brought us here: don't load twice in one server, and let hubs that reload
	-- themselves (phosphor auto_reload) go first
	if memo.ran then return end
	local waited = 0
	while waited < SETTINGS.waitForOwnReload do
		local w = genv.__phosphor
		if w and w.alive then
			memo.ran = true
			print("[loader] " .. label .. " reloaded itself, nothing to do")
			return
		end
		task.wait(0.5)
		waited += 0.5
	end
end

local function getSource(e)
	if e.file and isfile and isfile(e.file) then return readfile(e.file), e.file end
	if e.url then
		-- ?t= skips GitHub's 5-minute cache (else you'd get the previous version right after an update)
		local fresh = e.url .. (e.url:find("?", 1, true) and "&" or "?") .. "t=" .. os.time()
		local ok, body = pcall(game.HttpGet, game, fresh)
		if ok and type(body) == "string" and #body > 0 and not body:find("^404") then return body, e.url end
		return nil, "couldn't download " .. e.url
	end
	return nil, e.file and ("missing file " .. e.file) or "the entry has no file or url"
end

local source, from = getSource(entry)
if not source then
	notify(label .. ": " .. from)
	return
end
local fn, compileErr = loadstring(source, "=" .. label)
if not fn then
	notify(label .. " doesn't compile: " .. tostring(compileErr))
	return
end
memo.ran = true
notify("loading " .. label)
task.spawn(function()
	local ok, err = pcall(fn)
	if not ok then notify(label .. " failed: " .. tostring(err):sub(1, 150)) end
end)
