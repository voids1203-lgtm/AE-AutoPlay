--!nocheck
-- Anime Expedition - Auto Play (orchestration over the game's NATIVE auto play)
-- Menu: WindUI. Engine: the game's own AutoPlay (places farm->DPS, upgrades).
-- This script only: launches the chosen mode, turns native auto play on, and
-- loops on the end screen (Next / Replay / Lobby) per your settings.

local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
-- autoexec can run before LocalPlayer exists (seen after a rejoin): wait for it
local LP = Players.LocalPlayer or Players:GetPropertyChangedSignal("LocalPlayer"):Wait() or Players.LocalPlayer

-- STATE is provided by Real's live-reload; make a stub so the file also runs via execute.
local LIVE_RELOAD = STATE ~= nil
local STATE = STATE or {
	onCleanup = function() end,
	alive = function() return true end,
	connect = function(signal, fn) return signal:Connect(fn) end,
}
STATE.version = "1.6" -- bump with every pushed update + a line in CHANGELOG.md (posted to Discord)
STATE.refreshLists = {} -- dropdowns filled from the player's own teams/presets (PlayerData can arrive late)

----------------------------------------------------------------------
-- Game module handles
----------------------------------------------------------------------
-- single instance: a second autoexec copy bails out instead of stacking a 2nd menu
if not LIVE_RELOAD and getgenv then
	if getgenv().__AE_AutoPlay_Loaded then return end
	getgenv().__AE_AutoPlay_Loaded = true
end

-- autoexec guard: bail out quietly if this isn't Anime Expedition
local FP = RS:WaitForChild("FusionPackage", 30)
if not FP then return end
local Actions = require(FP.Actions)
local Shared = require(FP.Shared)
local Dependencies = require(FP.Dependencies)
local peek = require(FP.Fusion).peek
local Maps = require(RS.Shared.Information.Maps)
local Nodes = require(RS:WaitForChild("Nodes"))
local AutoPlayUtils = require(RS.Shared.Information.AutoPlayUtils)

-- Let the game start waves and skip them by itself (no manual "Start Game" click)
pcall(function() Actions.ChangeSetting("AutoVoteStart", true) end)
pcall(function() Actions.ChangeSetting("AutoSkipWaves", true) end)

-- Return to lobby WITHOUT the confirmation dialog.
-- Actions.GameReturnLobby always opens a modal prompt, which would stall the loop.
-- This is what the game itself fires once you confirm.
local function returnToLobby()
	pcall(function() Nodes.SEND_GAME_REQUEST:FireSelf(nil, "Lobby") end)
end

-- robust peek (Shared.* are Fusion states; some keys may be nil)
local function pk(state)
	if state == nil then return nil end
	local ok, v = pcall(peek, state)
	if ok then return v end
	return nil
end

local function inGame() return pk(Shared.IsInGame) == true end
local function queued() return pk(Shared.LocalQueueData) ~= nil end
local function autoplayOn() return pk(Shared.AutoPlayEnabled) == true end

-- end-of-match result: SessionData.GameResults becomes a table when a match ends
local function getResult()
	local sd = pk(Dependencies.SessionData)
	if type(sd) == "table" then return sd.GameResults end
	return nil
end

local function curGamemode()
	local gms = Shared.GameMapStates
	if type(gms) == "table" then return pk(gms.Gamemode) end
	return nil
end
local function curWave()
	local gms = Shared.GameMapStates
	if type(gms) == "table" then return pk(gms.Wave) or pk(gms.CurrentWave) end
	return nil
end

----------------------------------------------------------------------
-- Mode / map data (read live so it survives game updates)
----------------------------------------------------------------------
local GM = Maps.GamemodeTypes or {}
local MapData = Maps.MapData or {}

-- gamemodes we offer: matchmaking-able, client can queue, not autoplay-blacklisted
local AUTOPLAY_BLACKLIST = { Expedition = true, Trial = true, Lobby = true, Tournament = true }
-- preferred display order; only those actually available are shown
local PREFERRED = {
	"Story","Raid","BossRush","Challenge","VillainInvasion",
	"InfernalCult","Infinite","Mastery","Event","SoulFurnace",
}

local function gamemodeAvailable(gm)
	local cfg = GM[gm]
	if type(cfg) ~= "table" then return false end
	if AUTOPLAY_BLACKLIST[gm] then return false end
	if cfg.MatchmakingEnabled ~= true then return false end
	if cfg.ClientCanCreateQueue == false then return false end
	return true
end

local function launchableGamemodes()
	local list, seen = {}, {}
	for _, gm in ipairs(PREFERRED) do
		if gamemodeAvailable(gm) then list[#list+1] = gm; seen[gm] = true end
	end
	-- append any other available ones not in the preferred list
	for gm in pairs(GM) do
		if not seen[gm] and gamemodeAvailable(gm) then list[#list+1] = gm end
	end
	if #list == 0 then list = {"Story"} end
	return list
end

local function mapsFor(gm)
	local maps = {}
	local md = MapData[gm]
	if type(md) == "table" then
		for name in pairs(md) do maps[#maps+1] = name end
		table.sort(maps)
	end
	if #maps == 0 then
		local cfg = GM[gm]
		local def = cfg and cfg.Config and cfg.Config.MapName
		maps = { def or "FlowerForest" }
	end
	return maps
end

local function defaultsFor(gm)
	local cfg = GM[gm]
	local c = (cfg and cfg.Config) or {}
	return c.MapName, (c.ActName or ""), (c.Difficulty or "Normal")
end

----------------------------------------------------------------------
-- Story chapters: the ordered Story maps, and every act inside them
----------------------------------------------------------------------
local STORY_CHAPTERS = {}
do
	local ok, list = pcall(function() return Maps:GetOrderedMaps("Story") end)
	if ok and type(list) == "table" then
		for _, m in ipairs(list) do
			if type(m) == "string" then STORY_CHAPTERS[#STORY_CHAPTERS + 1] = m end
		end
	end
	if #STORY_CHAPTERS == 0 then STORY_CHAPTERS = mapsFor("Story") end
end

local function actsForChapter(mapName)
	local ok, acts = pcall(function() return Maps:GetAllActNumbers("Story", mapName) end)
	if ok and type(acts) == "table" and #acts > 0 then return acts end
	return { 1 }
end

-- flat ordered list of every {chapter, act} of the story
local STORY_SEQ = {}
for ci, map in ipairs(STORY_CHAPTERS) do
	for _, a in ipairs(actsForChapter(map)) do
		STORY_SEQ[#STORY_SEQ + 1] = { ch = ci, map = map, act = a }
	end
end

local function seqIndexOf(ch, act)
	for i, e in ipairs(STORY_SEQ) do
		if e.ch == ch and e.act == act then return i end
	end
	return nil
end

-- Story fallback: after N defeats in a row, grind the same act one chapter earlier
local STORY_MAX_FAILS = 3   -- defeats in a row before falling back
local STORY_GRIND_WINS = 3  -- wins on the easier act before retrying
local STORY_MAX_CYCLES = 3  -- fallback cycles on the same wall before giving up (lobby)

local function chapterLabel(i)
	return i .. " - " .. (STORY_CHAPTERS[i] or "?")
end

local story = {
	enabled = false,
	startCh = 1,
	startAct = 1,
	endCh = math.max(#STORY_CHAPTERS, 1),
	endAct = 1,
	idx = nil,
	endIdx = nil,
}
if #STORY_CHAPTERS > 0 then
	story.startAct = (actsForChapter(STORY_CHAPTERS[1]))[1]
	local la = actsForChapter(STORY_CHAPTERS[#STORY_CHAPTERS])
	story.endAct = la[#la]
end

----------------------------------------------------------------------
-- Selection state (what the menu has chosen)
----------------------------------------------------------------------
local sel = {
	Gamemode = "Story",
	MapName = nil,
	ActName = "Act 1",
	Difficulty = "Normal",
	OnVictory = "Next Stage",     -- Next Stage | Replay | Return to Lobby
	OnDefeat = "Replay",          -- Replay | Return to Lobby
	AutoAutoPlay = true,          -- turn native auto play on automatically in-match
	Launch = "Solo",              -- Solo (start now) | Matchmaking (wait for players)
}
do
	local m, a, d = defaultsFor(sel.Gamemode)
	sel.MapName, sel.ActName, sel.Difficulty = m, a, d
end

local function buildQueueData()
	local qd = {
		Gamemode = sel.Gamemode,
		MapName = sel.MapName,
		Difficulty = sel.Difficulty,
	}
	if sel.ActName and sel.ActName ~= "" then qd.ActName = sel.ActName end
	return qd
end

----------------------------------------------------------------------
-- WindUI
----------------------------------------------------------------------
-- GitHub sometimes answers 504 (HTML page): retry, then fall back to the last good copy on disk
local WINDUI_CACHE = "AE_WindUI_cache.lua"
local WindUI
for i = 1, 3 do
	-- ?t= busts the executor's HTTP cache, which otherwise replays the failed 504 page
	local ok, src = pcall(game.HttpGet, game, "https://github.com/Footagesus/WindUI/releases/latest/download/main.lua?t=" .. os.time() .. i)
	local f = ok and loadstring(src)
	if f then
		WindUI = f()
		pcall(writefile, WINDUI_CACHE, src)
		break
	end
	task.wait(3 * i)
end
if not WindUI and isfile and isfile(WINDUI_CACHE) then WindUI = loadstring(readfile(WINDUI_CACHE))() end
if not WindUI then
	if getgenv then getgenv().__AE_AutoPlay_Loaded = nil end -- let a later run try again
	error("WindUI not found (GitHub offline and no local copy)")
end

WindUI:SetNotificationLower(true) -- push notifications lower on screen

local LOGO = "rbxassetid://130704897830009" -- mountain logo
local DEFAULT_TOGGLE_KEY = Enum.KeyCode.PageDown
local DEFAULT_SIZE = UDim2.fromOffset(560, 420)

-- Remember the size the user resized the window to
local SIZE_FILE = "AE_AutoPlay_size.txt"
local function loadSavedSize()
	local ok, data = pcall(function()
		if isfile and isfile(SIZE_FILE) then return readfile(SIZE_FILE) end
		return nil
	end)
	if ok and type(data) == "string" then
		local w, h = string.match(data, "^(%d+),(%d+)$")
		w, h = tonumber(w), tonumber(h)
		if w and h and w >= 300 and h >= 200 then return UDim2.fromOffset(w, h) end
	end
	return nil
end

-- Look of the Potassium executor (Gruvbox Dark, yellow accent)
local function hex(h) return Color3.fromHex(h) end
WindUI:AddTheme({
	Name = "Potassium",
	Accent = hex("#232526"), Dialog = hex("#232526"), Background = hex("#1d2021"),
	Outline = hex("#3c3836"), Text = hex("#ebdbb2"), Placeholder = hex("#928374"),
	Button = hex("#3c3836"), Icon = hex("#a89984"),
	Primary = hex("#fabd2f"), Toggle = hex("#fabd2f"), Slider = hex("#fabd2f"), Checkbox = hex("#fabd2f"),
	SliderIcon = hex("#a89984"),
	PanelBackground = hex("#282828"), PanelBackgroundTransparency = 0,
	LabelBackground = hex("#000000"), LabelBackgroundTransparency = 0.83,
	ElementBackground = hex("#2b2a29"), ElementBackgroundTransparency = 0,
	SectionBoxBorder = hex("#3c3836"), SectionBoxBorderTransparency = 0,
	SectionBoxBackground = hex("#232526"), SectionBoxBackgroundTransparency = 0,
})
-- Segoe UI (Potassium's font) when its files are in workspace/AE_font; otherwise WindUI's Inter
pcall(function()
	local dir = "AE_font"
	if not (getcustomasset and isfile and isfile(dir .. "/segoeui.ttf")) then return end
	local faces = {}
	for _, f in ipairs({ { "segoeui.ttf", 400, "Regular" }, { "segoeui.ttf", 500, "Medium" }, { "seguisb.ttf", 600, "SemiBold" }, { "segoeuib.ttf", 700, "Bold" } }) do
		if isfile(dir .. "/" .. f[1]) then
			faces[#faces + 1] = { name = f[3], weight = f[2], style = "normal", assetId = getcustomasset(dir .. "/" .. f[1]) }
		end
	end
	writefile(dir .. "/segoeui.json", game:GetService("HttpService"):JSONEncode({ name = "SegoeUI", faces = faces }))
	WindUI:SetFont(getcustomasset(dir .. "/segoeui.json"))
end)

local Window = WindUI:CreateWindow({
	Title = "Anime Expedition",
	Author = "Auto Play v" .. STATE.version,
	Icon = LOGO,
	Size = loadSavedSize() or DEFAULT_SIZE,
	Theme = "Potassium",
	SideBarWidth = 160,
	ToggleKey = DEFAULT_TOGGLE_KEY, -- Page Down toggles the menu
	OpenButton = { -- floating logo shown when the menu is hidden; click reopens
		Title = "Anime Expedition",
		Icon = LOGO,
		CornerRadius = UDim.new(0, 12),
		StrokeThickness = 2,
		OnlyMobile = false,
		Enabled = true,
		Draggable = true,
	},
})
STATE.onCleanup(function() pcall(function() Window:Destroy() end) end)

-- Pin the floating open-button (logo) to the bottom-left corner
task.spawn(function()
	local gui
	for _ = 1, 40 do
		gui = ((gethui and gethui()) or game:GetService("CoreGui")):FindFirstChild("WindUI", true)
		if gui and gui:FindFirstChild("Window") then break end
		task.wait(0.1)
	end
	local root = gui and gui:FindFirstChild("Window") and gui.Window:FindFirstChild("Frame")
	if not root then return end
	for _, ch in ipairs(root:GetChildren()) do
		if ch:IsA("GuiObject") and ch.Name == "Frame" and ch:FindFirstChildWhichIsA("TextButton") then
			local function pin()
				ch.AnchorPoint = Vector2.new(0, 1)
				ch.Position = UDim2.new(0, 20, 1, -20)
			end
			pcall(pin)
			STATE.connect(ch:GetPropertyChangedSignal("Visible"), function()
				if ch.Visible then pcall(pin) end
			end)
			break
		end
	end
end)

-- Notifications: smaller, and pinned to the bottom-right
local NOTIF_SCALE = 0.62
task.spawn(function()
	local parent = (gethui and gethui()) or game:GetService("CoreGui")
	while STATE.alive() do
		local ngui = parent:FindFirstChild("WindUI/Notifications")
		local cont = ngui and ngui:FindFirstChildWhichIsA("Frame")
		if cont then
			if not cont:FindFirstChild("AE_NScale") then
				local s = Instance.new("UIScale")
				s.Name = "AE_NScale"
				s.Scale = NOTIF_SCALE
				s.Parent = cont
			end
			pcall(function()
				cont.AnchorPoint = Vector2.new(1, 1)
				cont.Position = UDim2.new(1, -16, 1, -16)
				local list = cont:FindFirstChildWhichIsA("UIListLayout")
				if list then
					list.VerticalAlignment = Enum.VerticalAlignment.Bottom
					list.HorizontalAlignment = Enum.HorizontalAlignment.Right
				end
			end)
		end
		task.wait(0.5)
	end
end)

-- Remember the window size whenever the user resizes it
task.spawn(function()
	local last
	while STATE.alive() do
		local ok, sz = pcall(function() return Window:GetWindowSize() end)
		if ok and typeof(sz) == "UDim2" then
			local w, h = math.floor(sz.X.Offset), math.floor(sz.Y.Offset)
			if w >= 300 and h >= 200 then
				local key = w .. "," .. h
				if key ~= last then
					last = key
					pcall(function() if writefile then writefile(SIZE_FILE, key) end end)
				end
			end
		end
		task.wait(1)
	end
end)

local function notify(title, content, dur, icon)
	pcall(function()
		WindUI:Notify({ Title = title, Content = content, Duration = dur or 4, Icon = icon or "info" })
	end)
end

-- Every Tab:Section() becomes a collapsible box (the tab's first one open, the others closed),
-- and the elements created after it go inside it: tabs show only titles until opened.
local function boxedTab(tab)
	local cur, n = nil, 0
	return setmetatable({}, { __index = function(_, k)
		if k == "Section" then
			return function(_, o)
				n += 1
				o.Box, o.BoxBorder = true, true
				if o.Opened == nil then o.Opened = n == 1 end
				cur = tab:Section(o)
				return cur
			end
		end
		local target = (cur and cur[k]) and cur or tab
		local v = target[k]
		if type(v) ~= "function" then return v end
		return function(_, ...) return v(target, ...) end
	end })
end
local function newTab(sec, o) return boxedTab(sec:Tab(o)) end
local TabHome = newTab(Window, { Title = "Home", Icon = "house" }) -- alone at the top, outside the groups
-- Sidebar groups: play / task farm / tools
local SecPlay = Window:Section({ Title = "Play", Icon = "gamepad-2", Opened = true })
local SecTask = Window:Section({ Title = "Task Farm", Icon = "list-checks", Opened = true })
local SecTools = Window:Section({ Title = "Tools", Icon = "wrench", Opened = true })
-- Hidden for now (player's choice 2026-12-17; Challenges back 2026-12-18): Raid, Other mode, Units, Summon. Their code stays;
-- their tab is a sink that swallows every UI call (to bring one back: newTab(SecPlay, {...}) again).
STATE.hiddenTab = setmetatable({}, { __index = function() return function() return STATE.hiddenTab end end })
local TabStory = newTab(SecPlay, { Title = "Story", Icon = "book-open" })
local TabChallenge = newTab(SecPlay, { Title = "Challenges", Icon = "swords" })
local TabSprite = newTab(SecPlay, { Title = "Sprite farm", Icon = "sparkles" })
local TabEclipse = newTab(SecPlay, { Title = "Eclipse", Icon = "sun" })
local TabRaid = STATE.hiddenTab
local TabPlay = STATE.hiddenTab
local TabUnits = STATE.hiddenTab
local TabSummon = STATE.hiddenTab
local TabWebhook = newTab(SecTools, { Title = "Discord", Icon = "send" })
local TabSettings = newTab(SecTools, { Title = "Settings", Icon = "settings" })
local TabManual = TabPlay -- manual buttons live under the free-mode settings

----------------------------------------------------------------------
-- Accueil tab (status first; the summary and stop button are added at the end of the file)
----------------------------------------------------------------------
local statusPara = TabHome:Paragraph({
	Title = "Right now",
	Desc = "Idle.",
	Icon = "activity",
})

----------------------------------------------------------------------
-- Autre mode tab (any game mode, played in a loop)
----------------------------------------------------------------------
TabPlay:Section({ Title = "Mode to play" })

local gmDropdown, mapDropdown, actInput, diffDropdown

gmDropdown = TabPlay:Dropdown({
	Title = "Game mode",
	Values = launchableGamemodes(),
	Value = sel.Gamemode,
	SearchBarEnabled = true,
	Callback = function(v)
		sel.Gamemode = v
		local m, a, d = defaultsFor(v)
		sel.MapName, sel.ActName, sel.Difficulty = m, a, d
		-- refresh dependent controls
		pcall(function() mapDropdown:Refresh(mapsFor(v)) end)
		pcall(function() mapDropdown:Select(sel.MapName) end)
		pcall(function() actInput:Set(sel.ActName) end)
		pcall(function() diffDropdown:Select(sel.Difficulty) end)
		pcall(function() gmDropdown:Close() end)
	end,
})

mapDropdown = TabPlay:Dropdown({
	Title = "Map",
	Values = mapsFor(sel.Gamemode),
	Value = sel.MapName,
	SearchBarEnabled = true,
	Callback = function(v)
		sel.MapName = v
		pcall(function() mapDropdown:Close() end)
	end,
})

actInput = TabPlay:Input({
	Title = "Act",
	Desc = "E.g. Act 1. Leave as is unless you want a specific act.",
	Value = sel.ActName,
	Placeholder = "Act 1",
	Callback = function(v) sel.ActName = v end,
})

diffDropdown = TabPlay:Dropdown({
	Title = "Difficulty",
	Values = { "Normal", "Hard" },
	Value = sel.Difficulty,
	Callback = function(v)
		sel.Difficulty = v
		pcall(function() diffDropdown:Close() end)
	end,
})

local launchDropdown
launchDropdown = TabPlay:Dropdown({
	Title = "Launch",
	Desc = "Solo starts now, Matchmaking waits for players.",
	Values = { "Solo", "Matchmaking" },
	Value = sel.Launch,
	Callback = function(v)
		sel.Launch = v
		pcall(function() launchDropdown:Close() end)
	end,
})

local winDropdown, lossDropdown

TabPlay:Section({ Title = "After the match" })
winDropdown = TabPlay:Dropdown({
	Title = "On victory",
	Values = { "Next Stage", "Replay", "Return to Lobby" },
	Value = sel.OnVictory,
	Callback = function(v)
		sel.OnVictory = v
		pcall(function() winDropdown:Close() end)
	end,
})

lossDropdown = TabPlay:Dropdown({
	Title = "On defeat",
	Values = { "Replay", "Return to Lobby" },
	Value = sel.OnDefeat,
	Callback = function(v)
		sel.OnDefeat = v
		pcall(function() lossDropdown:Close() end)
	end,
})

----------------------------------------------------------------------
-- The loop
----------------------------------------------------------------------
local running = false
local savedAutoNext -- player's AutoNext setting, restored when the loop stops
local trySummon -- set by the Summon tab; returns true while it is busy in the lobby

-- Auto Challenge (Regular every 30 min x3, Daily, Weekly) -- played from the lobby before the Story resumes
local ChallengeInfo = require(RS.Shared.Information.ChallengeInfo)
local HttpService = game:GetService("HttpService")
local CHALLENGE_FILE = "AE_AutoPlay_challenge.json"
local CHALLENGE_TYPES = { "Daily", "Weekly", "Regular" } -- priority order (player's rule)
local CHALLENGE_MAX_FAILS = 2 -- per challenge and reset window, then skip it
local chToggle -- the Challenges tab toggle (the Accueil stop button turns it off)
-- regular = which Regular challenges (#1-#3, new ones every 30 min) to play; string keys (JSON)
local chCfg = { enabled = false, types = { Regular = true, Daily = true, Weekly = true }, regular = { ["1"] = true, ["2"] = true, ["3"] = true }, fails = {} }
pcall(function()
	if isfile(CHALLENGE_FILE) then
		for k, v in pairs(HttpService:JSONDecode(readfile(CHALLENGE_FILE))) do chCfg[k] = v end
	end
end)
if type(chCfg.fails) ~= "table" then chCfg.fails = {} end
if type(chCfg.regular) ~= "table" then chCfg.regular = {} end
local function saveChallenge()
	pcall(function() writefile(CHALLENGE_FILE, HttpService:JSONEncode(chCfg)) end)
end
local function serverNow()
	local ok, t = pcall(function() return workspace:GetServerTimeNow() end)
	return ok and t or os.time()
end
local function failKey(cType, idx)
	return cType .. ":" .. idx .. ":" .. ChallengeInfo:GetResetKey(serverNow(), cType)
end
-- next challenge the player can still clear, using the game's own availability rules
-- force: asked by the Task Farm (its own "challenges" option) even when the standalone toggle is off
local function nextChallenge(force)
	if not (chCfg.enabled or force) then return nil end
	local cd = pk(Dependencies.ChallengeData)
	local pd = pk(Dependencies.PlayerData)
	local hist = pd and pd.ChallengeData or {}
	if type(cd) ~= "table" then return nil end
	for _, cType in ipairs(CHALLENGE_TYPES) do
		if chCfg.types[cType] and type(cd[cType]) == "table" then
			local idxs = {}
			for idx in pairs(cd[cType]) do
				if cType ~= "Regular" or chCfg.regular[tostring(idx)] ~= false then idxs[#idxs + 1] = idx end
			end
			table.sort(idxs, function(a, b) return tonumber(a) < tonumber(b) end)
			for _, idx in ipairs(idxs) do
				local c = cd[cType][idx]
				local ok, avail = pcall(function()
					return ChallengeInfo:IsChallengeAvailable(
						(hist.ClearHistory or {})[cType] or {},
						(hist.DailyClearHistory or {})[cType] or {},
						cType, tonumber(idx), serverNow())
				end)
				if ok and avail and (chCfg.fails[failKey(cType, idx)] or 0) < CHALLENGE_MAX_FAILS then
					return {
						Gamemode = "Challenge", MapName = c.MapName, ActName = c.ActName,
						Difficulty = c.Difficulty or "Hard", ChallengeType = cType, ChallengeIndex = tonumber(idx),
					}
				end
			end
		end
	end
end
local chOnly = false -- loop started by the Challenge/Eclipse tab alone: idle in the lobby instead of launching sel
local currentChallenge -- the challenge we launched (to count its failures)

-- Eclipse Infinite (Griffith quest): farm Redeemed/Sacrificed souls on the eclipsed Story map.
-- Cards every 5 waves: one per meter + one neutral. The chosen meter must reach 100% to spawn the final boss.
local EclipseEvent = require(RS.Shared.Information.Events.EclipseEvent)
local ReplicaClient = require(RS.Shared.ReplicaClient)
local ECLIPSE_FILE = "AE_AutoPlay_eclipse.json"
local ECLIPSE_MAX_FAILS = 3 -- defeats in a row, then stop farming (team too weak)
local eclToggle
local eclCfg = { enabled = false, autoCards = true, side = "Redemption", target = 150, fails = 0,
	falconItem = "Redemption", falconTrades = 0 }
pcall(function()
	if isfile(ECLIPSE_FILE) then
		for k, v in pairs(HttpService:JSONDecode(readfile(ECLIPSE_FILE))) do eclCfg[k] = v end
	end
end)
eclCfg.falconOn = false -- set by the Task Farm while the Shiny Falcon hunt runs
local function saveEclipse()
	pcall(function() writefile(ECLIPSE_FILE, HttpService:JSONEncode(eclCfg)) end)
end
-- souls are items (Redeemed / Sacrificed Soul); quest OwnSouls is only a 0/1 objective (seen 2026-12-14)
local function soulCount(item)
	local pd = pk(Dependencies.PlayerData)
	local it = type(pd) == "table" and pd.ItemData and pd.ItemData[item]
	return it and tonumber(it.Amount) or 0
end
-- kind: "Redemption" | "Sacrifice"; nil = the larger of the two
local function eclipseSouls(kind)
	local r, s = soulCount("RedemptionGriffithShard"), soulCount("SacrificeGriffithShard")
	if kind == "Redemption" then return r elseif kind == "Sacrifice" then return s end
	return math.max(r, s)
end
local function eclipseMap()
	-- GetTaggedMap's own require fails from the executor ("non-RobloxScript module", 2026-12-14): same formula here
	local ok, m = pcall(function()
		return Maps:GetRandomMap("Infinite", EclipseEvent:GetSeed(serverNow()), { "SpiritCity", "RedLake", "HillOfSwords" })
	end)
	return ok and m or nil
end
local eclSkipMap -- eclipsed map that would not launch (locked chapter): skipped until the eclipse moves
local function nextEclipse()
	if not eclCfg.enabled or eclipseSouls() >= eclCfg.target then return nil end
	local m = eclipseMap()
	if not m or m == eclSkipMap then return nil end
	return { Gamemode = "EclipseEvent", MapName = m, ActName = "Act 1", Difficulty = "Hard" }
end

-- Shiny Broken Falcon hunt (Task Farm "ShinyFalcon"): quest -> 150 souls -> trade at the NPC -> new quest gives
-- a new Broken Falcon (only one quest Falcon at a time) -> until one is Shiny. Seen 2026-12-14:
-- NPC dialogue = Actions.RequestEventReplica(scope, "EclipseEvent", "StartQuest" | "ExchangeSouls", item).
local FALCON_NPC = Vector3.new(3022.6, 1620.5, 2741.8) -- Broken Falcon, Story RedLake (Crimson Shore)
local FALCON_ITEM = { Redemption = "RedemptionGriffithShard", Sacrifice = "SacrificeGriffithShard" }
local function falconQuestActive()
	local pd = pk(Dependencies.PlayerData)
	local q = pd and pd.QuestData and pd.QuestData.EclipseEvent
	q = q and q.Quests and q.Quests.Quest
	return q ~= nil and not q.Claimed
end
local function newestFalcon()
	local pd, best = pk(Dependencies.PlayerData), nil
	for _, u in pairs(type(pd) == "table" and pd.UnitData or {}) do
		if type(u) == "table" and u.Asset == "Griffith" and (not best or (u.ObtainedAt or 0) > (best.ObtainedAt or 0)) then best = u end
	end
	return best
end
-- Actions.RequestEventReplica silently does nothing from the executor: call the event's node like it does
-- (Nodes["EVENT_NODE_<EventData replica id>"]:Request(...), 2026-12-14)
local function eclipseRequest(...)
	local args = { ... }
	task.spawn(function() -- may yield on the server answer: never block the loop on it
		pcall(function()
			for id = 1, 2000 do
				local ok, r = pcall(ReplicaClient.FromId, id)
				if ok and r and r.Token == "EventData" and r.Data.EventName == "EclipseEvent" then
					local req = Nodes["EVENT_NODE_" .. id]:Request(table.unpack(args))
					req:Timeout(10)
					req:Wait()
					return
				end
			end
		end)
	end)
end

-- Card scores. Own meter: MeterGain minus how much harder the card makes the run (lost at wave 28
-- taking every Redemption card: two "+100% enemy HP"). Neutral buffs beat a dangerous meter card.
local CARD_DANGER = {
	Redemption1 = 6, Redemption2 = 5, Redemption3 = 3, Redemption4 = 3, Redemption5 = 3,
	Redemption6 = 3, Redemption7 = 3, Redemption8 = 30, Redemption9 = 2, Redemption10 = 0,
	Sacrifice1 = 6, Sacrifice2 = 4, Sacrifice3 = 6, Sacrifice4 = 2, Sacrifice5 = 2,
	Sacrifice6 = 1, Sacrifice7 = 99, Sacrifice8 = 99, Sacrifice9 = 2, Sacrifice10 = 6,
}
-- Runs 2-4 (FlowerForest): buffs carried us to wave 45-51 but the meter stalled (92%, 70%, 32% at w26):
-- bosses give ~10/10 waves, so nearly every pick must be a meter card. Skip Drop wastes a pick.
local NEUTRAL_VALUE = {
	Neutral6 = 5, Neutral8 = 5, Neutral7 = 3, Neutral10 = 2, Neutral9 = 1, Neutral1 = -2,
	Neutral4 = -3, Neutral5 = -3, Neutral2 = -5, Neutral3 = -20,
}
local METER_WEIGHT = 2.5
local function cardScore(c, side)
	local name = tostring(c.Upgrade or c.Name)
	if c.MeterType == side then return (tonumber(c.MeterGain) or 0) * METER_WEIGHT - (CARD_DANGER[name] or 5) end
	if c.MeterType then return -50 end -- the other meter: wrong souls
	return NEUTRAL_VALUE[name] or 0
end
local function pickCard(cards, side)
	local best, bestScore = 1, -math.huge
	for i, c in ipairs(cards) do
		local s = type(c) == "table" and cardScore(c, side) or -100
		if s > bestScore then best, bestScore = i, s end
	end
	return best
end
do -- self-check against the cards seen on 2026-11-05
	local R8 = { Upgrade = "Redemption8", MeterType = "Redemption", MeterGain = 10 }
	local R10 = { Upgrade = "Redemption10", MeterType = "Redemption", MeterGain = 15 }
	local S7 = { Upgrade = "Sacrifice7", MeterType = "Sacrifice", MeterGain = 15 }
	local N6 = { Upgrade = "Neutral6" }
	local N3 = { Upgrade = "Neutral3", SoulGain = 5 }
	assert(pickCard({ R8, S7, N6 }, "Redemption") == 3, "pickCard: buff beats +100% HP")
	assert(pickCard({ R10, S7, N3 }, "Redemption") == 1, "pickCard: safe meter card")
end
ReplicaClient.OnNew("CardSelectionPrompt", function(replica)
	task.spawn(function()
		local ms = pk(Dependencies.MapState)
		local p = type(ms) == "table" and ms.Parameters
		if not (eclCfg.autoCards or eclCfg.falconOn) or not p or p.Gamemode ~= "EclipseEvent" then return end
		task.wait(1)
		local cards = replica.Data and replica.Data.Parameters and replica.Data.Parameters.Cards or {}
		if #cards == 0 then return end
		-- the Shiny Falcon hunt always takes the right card (player's rule)
		local i = (eclCfg.falconOn or eclCfg.side == "Right card") and #cards or pickCard(cards, eclCfg.side)
		pcall(function() replica:FireServer("Response", { i }) end)
		local c = cards[i]
		pcall(function() notify("Eclipse", "Map: " .. tostring(c.Name or c.Upgrade), 3, "layers") end)
	end)
end)

-- Raid Spirit City Act 4 (hidden act): each run costs 1 Crumbling Fragment (QueueData from Assets.Items.CrumblingFragment).
-- Fragments: Story HuecoMundo (Hollow Desert) Act 3 = 1 guaranteed per clear (StageDrops) + elite/boss drops.
local RAID_FILE = "AE_AutoPlay_raid.json"
local RAID_MAX_FAILS = 3 -- Act 4 defeats in a row, then stop spending fragments
local FRAG_IDX = seqIndexOf(9, 3) -- HuecoMundo Act 3
local raidToggle, fragToggle, farmToggle
-- farm: replay Spirit City Act 1-3 (farmAct 1..3, or 0 = rotate 1 -> 2 -> 3 after each win)
local raidCfg = { act4 = false, fragFarm = false, fails = 0, farm = false, farmAct = 1, farmCur = 1, farmFails = 0 }
pcall(function()
	if isfile(RAID_FILE) then
		for k, v in pairs(HttpService:JSONDecode(readfile(RAID_FILE))) do raidCfg[k] = v end
	end
end)
local function saveRaid()
	pcall(function() writefile(RAID_FILE, HttpService:JSONEncode(raidCfg)) end)
end
local function fragments()
	local pd = pk(Dependencies.PlayerData)
	local it = pd and pd.ItemData and pd.ItemData.CrumblingFragment
	return it and tonumber(it.Amount) or 0
end
local function farmActNow()
	return raidCfg.farmAct == 0 and (raidCfg.farmCur or 1) or raidCfg.farmAct
end
-- Act 4 first (spends a fragment), then the Act 1-3 farm
local function nextRaid()
	if raidCfg.act4 and fragments() > 0 then
		return { Gamemode = "Raid", MapName = "SpiritCity", ActName = "Act 4", Difficulty = "Hard" }
	end
	if raidCfg.farm then
		return { Gamemode = "Raid", MapName = "SpiritCity", ActName = "Act " .. farmActNow(), Difficulty = "Hard" }
	end
end
local function raidClears(act)
	local pd = pk(Dependencies.PlayerData)
	local c = pd and pd.CompletedMaps and pd.CompletedMaps.Raid and pd.CompletedMaps.Raid.SpiritCity
	c = c and c["Act " .. act] and c["Act " .. act].Hard
	return c and c.ClearCount or 0
end
-- first Story act never cleared (the Story run resumes from there)
local function firstUnclearedIdx()
	local pd = pk(Dependencies.PlayerData)
	local done = pd and pd.CompletedMaps and pd.CompletedMaps.Story or {}
	for i, e in ipairs(STORY_SEQ) do
		if not (done[e.map] and done[e.map]["Act " .. e.act]) then return i end
	end
	return #STORY_SEQ
end

-- The client rejoins on every lobby<->match transition (new DataModel), so the loop state
-- must survive in a file, re-read by the autoexec copy of this script.
local LOOP_FILE = "AE_AutoPlay_loop.json"
local LOOP_MAX_AGE = 15 * 60 -- shortcut: older state is ignored (a transition takes < 1 min); raise if you queue long matchmaking
local HttpService = game:GetService("HttpService")
local lastLoopJson, lastLoopSave = nil, 0
local function saveLoop()
	local snap = {
		running = running, savedAutoNext = savedAutoNext, sel = sel, chOnly = chOnly, currentChallenge = currentChallenge,
		story = {
			enabled = story.enabled, idx = story.idx, endIdx = story.endIdx,
			fails = story.fails, cycles = story.cycles, grindLeft = story.grindLeft, resumeIdx = story.resumeIdx,
			stuck = story.stuck, farm = story.farm,
		},
	}
	local ok, json = pcall(HttpService.JSONEncode, HttpService, snap)
	-- rewrite at least every minute so a long match doesn't make the state look stale
	if not ok or (json == lastLoopJson and os.time() - lastLoopSave < 60) then return end
	lastLoopJson, lastLoopSave = json, os.time()
	snap.t = os.time()
	pcall(function() if writefile then writefile(LOOP_FILE, HttpService:JSONEncode(snap)) end end)
end
do
	local ok, s = pcall(function()
		if isfile and isfile(LOOP_FILE) then return HttpService:JSONDecode(readfile(LOOP_FILE)) end
	end)
	if ok and type(s) == "table" and type(s.t) == "number" and os.time() - s.t < LOOP_MAX_AGE then
		running = s.running == true
		savedAutoNext = s.savedAutoNext
		chOnly = s.chOnly == true
		currentChallenge = type(s.currentChallenge) == "table" and s.currentChallenge or nil
		if type(s.sel) == "table" then for k, v in pairs(s.sel) do sel[k] = v end end
		if type(s.story) == "table" then
			story.enabled, story.idx, story.endIdx = s.story.enabled == true, s.story.idx, s.story.endIdx
			story.fails, story.cycles = s.story.fails, s.story.cycles
			story.grindLeft, story.resumeIdx = s.story.grindLeft, s.story.resumeIdx
			story.stuck = s.story.stuck == true
			story.farm = s.story.farm == true
		end
	end
end

local function setStatus(s)
	STATE.lastStatus = s -- sent to the Discord remote
	pcall(function() statusPara:SetDesc(s) end)
end

local function waitFor(pred, timeout, step)
	local t = 0
	timeout = timeout or 30
	step = step or 0.3
	while running and STATE.alive() do
		saveLoop() -- handleResult changes story.idx then teleports: persist before the rejoin kills us
		if pred() then return true end
		task.wait(step)
		t += step
		if t >= timeout then return false end
	end
	return false
end

-- Native auto play clusters units around the map anchor, which defaults to the SPAWN:
-- everything ends up at 0-12% of the path and big late waves walk past. Pick the bend
-- that keeps the most path in range, in the 30-75% window (winning human runs: DPS at 39-60%).
local ANCHOR_RANGE = 16 -- ~ Traitor range
local ANCHOR_WINDOWS = { Story = { 0.15, 0.45 } } -- Story is easy: engage early (player's call)
local ANCHOR_DEFAULT = { 0.30, 0.75 }
local ANCHOR_FILE = "AE_AutoPlay_anchors.json" -- anchors WE set: key -> window, so we never touch the player's own
local anchorDone = {}
local function bestAnchor(paths, lo, hi)
	local ANCHOR_LO, ANCHOR_HI = lo or ANCHOR_DEFAULT[1], hi or ANCHOR_DEFAULT[2]
	local best
	for _, p in ipairs(paths) do
		local s, total = {}, 0
		for i = 1, #p - 1 do
			local a, b = p[i], p[i + 1]
			local L = (b - a).Magnitude
			for d = 0, L - 0.001, 1 do s[#s + 1] = { pos = a + (b - a) * (d / L), dist = total + d } end
			total += L
		end
		for _, c in ipairs(s) do
			local prog = c.dist / total
			if prog >= ANCHOR_LO and prog <= ANCHOR_HI then
				local cov = 0
				for _, q in ipairs(s) do
					local dx, dz = q.pos.X - c.pos.X, q.pos.Z - c.pos.Z
					if dx * dx + dz * dz <= ANCHOR_RANGE * ANCHOR_RANGE then cov += 1 end
				end
				c.cov, c.prog = cov, prog
				-- near-ties (within 5%) go to the earlier spot: engage sooner, keep path behind
				if not best or cov > best.cov * 1.05 or (cov >= best.cov * 0.95 and prog < best.prog) then best = c end
			end
		end
	end
	return best
end
do -- self-check: straight line -> earliest spot of the window
	local b = bestAnchor({ { Vector3.new(0, 0, 0), Vector3.new(100, 0, 0) } }, 0.15, 0.45)
	assert(b and b.prog >= 0.15 and b.prog < 0.2, "bestAnchor self-check")
end

-- Maps with several paths (Spirit City raid: 4) may send every enemy down one of them:
-- keep only the paths enemies are on, nil while none is out yet (try again next tick)
local function usedPaths(paths)
	if #paths <= 1 then return paths end
	local hits = {}
	for _, e in ipairs(workspace:FindFirstChild("Enemies") and workspace.Enemies:GetChildren() or {}) do
		local ok, pos = pcall(function() return e:GetPivot().Position end)
		if ok then
			local bi, bd = nil, math.huge
			for i, p in ipairs(paths) do
				for k = 1, #p - 1 do
					local a, ab = p[k], p[k + 1] - p[k]
					local q = a + ab * math.clamp((pos - a):Dot(ab) / ab:Dot(ab), 0, 1)
					local d = Vector3.new(q.X - pos.X, 0, q.Z - pos.Z).Magnitude
					if d < bd then bi, bd = i, d end
				end
			end
			if bi then hits[bi] = true end
		end
	end
	local out = {}
	for i, p in ipairs(paths) do if hits[i] then out[#out + 1] = p end end
	return #out > 0 and out or nil
end

local function ensureAnchor()
	pcall(function()
		local ms = pk(Dependencies.MapState)
		if type(ms) ~= "table" or type(ms.Paths) ~= "table" then return end
		local key = AutoPlayUtils:GetMapKey(ms.Parameters, ms.SpawnPartName)
		local idx = pk(Shared.SelectedAutoPlayPreset) or 1
		if not key or anchorDone[idx .. key] then return end
		local paths = usedPaths(ms.Paths)
		if not paths then return end
		local win = ANCHOR_WINDOWS[ms.Parameters.Gamemode] or ANCHOR_DEFAULT
		local tag = win[1] .. "-" .. win[2]
		local ours = {}
		pcall(function() if isfile(ANCHOR_FILE) then ours = HttpService:JSONDecode(readfile(ANCHOR_FILE)) end end)
		local pd = pk(Dependencies.PlayerData)
		local preset = pd and pd.AutoPlayData and pd.AutoPlayData.Presets[idx]
		if not preset then return end -- PlayerData not loaded yet: try again next tick
		anchorDone[idx .. key] = true
		local fileKey = idx .. ":" .. key
		if preset.MapAnchors and preset.MapAnchors[key] and (not ours[fileKey] or ours[fileKey] == tag) then
			return -- the player's own anchor, or ours already up to date
		end
		for _, slot in pairs(preset.Slots or {}) do
			if slot.PlacementZones and slot.PlacementZones[key] then return end -- hand-made zones for this map
		end
		local b = bestAnchor(paths, win[1], win[2])
		if not b then return end
		local r = Nodes.AUTO_PLAY_SET_ANCHOR:Request(idx, key, { Position = { X = b.pos.X, Y = b.pos.Y, Z = b.pos.Z } })
		r:Timeout(5)
		r:Wait()
		ours[fileKey] = tag
		pcall(function() writefile(ANCHOR_FILE, HttpService:JSONEncode(ours)) end)
		notify("Auto Play", ("Anchor %s set at %d%% of the path"):format(key, math.floor(b.prog * 100)), 4, "map-pin")
	end)
end

-- The calls at load fail silently when PlayerData isn't there yet (fresh Roblox launch):
-- without AutoVoteStart the match waits forever on "Start Game?" at wave 0
local function ensureGameSettings()
	local pd = pk(Dependencies.PlayerData)
	local st = type(pd) == "table" and pd.Settings
	if type(st) ~= "table" then return end
	if st.AutoVoteStart ~= true then pcall(function() Actions.ChangeSetting("AutoVoteStart", true) end) end
	if st.AutoSkipWaves ~= true then pcall(function() Actions.ChangeSetting("AutoSkipWaves", true) end) end
end

local function ensureAutoPlay()
	ensureGameSettings()
	ensureAnchor()
	if sel.AutoAutoPlay and not autoplayOn() then
		pcall(function() Actions.SetAutoPlayEnabled(true) end)
	end
end

-- Start a match.
-- Solo: create/reuse your own party and start it immediately (no waiting for players).
-- Matchmaking: join the public queue instead.
local function launchQueue(qd)
	pcall(function() Actions.SetQueueData(qd) end)
	task.wait(0.2)
	if sel.Launch == "Matchmaking" then
		pcall(function() Actions.StartMatchmaking(qd) end)
	else
		pcall(function() Actions.CancelMatchmaking() end)
		pcall(function() Actions.PartySetQueueData(qd) end)
		task.wait(0.15)
		pcall(function() Actions.PartyStartGame(qd) end)
	end
end

----------------------------------------------------------------------
-- Task Farm: a main farm (Halloween) interrupted by the hourly Rift (xx:00-xx:15, 2 clears/hour).
-- Each task has its own unit team + auto play preset (looked up by name).
-- Everything lives in AE_AutoPlay_tasks.json: the client rejoins at every lobby<->match transition.
----------------------------------------------------------------------
local taskFarm = {
	enabled = false,
	main = "Halloween",
	rift = true,
	forge = true,
	tasks = {
		-- team/preset names are picked by the player in the Tasks tab (nil = keep the current one)
		Halloween = {},
		Rift = {},
		-- no preset: the script places the units itself
		Expedition = { map = "SchoolGroundsExpedition", diff = 3 },
		-- Boss Rush: team here; gates, cards, abilities and the macro come from Task Farm > Macro
		BossRush = {},
		-- challenges ticked in Tasks > Challenges, as soon as one is available (taskFarm.challenges)
		Challenge = {},
		-- Gem farm: Kings Tomb Mastery Act 1 Hard with the game's auto play (team + preset picked in the menu)
		GemFarm = {},
		-- Sprite farm (Sprite farm tab): Gem farm map with its own team/preset
		Sprite = {},
		-- Shiny Falcon hunt: Eclipse runs (right card) until 150 souls, trade + new quest at Broken Falcon (Story RedLake)
		ShinyFalcon = {},
	},
	riftHour = 0, riftWins = 0, riftLosses = 0, -- this hour; the game allows 2 WINS/hour, a defeat costs nothing
}
do
	local FILE = "AE_AutoPlay_tasks.json"
	local RIFT_WINS = 2 -- RiftRules.MaxClears
	-- defeats cost nothing: retry until 2 wins, as long as a run can still start (the rift closes at xx:15)
	local RIFT_LAST_ENTRY = 14 * 60
	local FORGE = { { "FinalBoss", 1 }, { "SpeedBoost", 2 } } -- auto-forge recipe ids + priority (player's setup)
	local RiftRules = require(RS.Shared.RiftRules)
	local HalloweenEvent = require(RS.Shared.Information.Events.HalloweenEvent)
	local portals = {}
	ReplicaClient.OnNew("RiftPortal", function(r) portals[r] = true end)
	pcall(function()
		if isfile(FILE) then
			local s = HttpService:JSONDecode(readfile(FILE))
			for k, v in pairs(s) do
				if k == "tasks" then for n, t in pairs(v) do taskFarm.tasks[n] = t end else taskFarm[k] = v end
			end
		end
	end)
	function taskFarm.save()
		local snap = {}
		for _, k in ipairs({ "enabled", "main", "rift", "forge", "tasks", "riftHour", "riftWins", "riftLosses", "current", "loadedTeam", "expUpg", "riftSkipHour", "rotate", "rotation", "scrap", "challenges", "sprite" }) do snap[k] = taskFarm[k] end
		pcall(function() writefile(FILE, HttpService:JSONEncode(snap)) end)
	end
	local function now() return workspace:GetServerTimeNow() end
	local function hourStart() local t = now() return t - t % 3600 end
	function taskFarm.riftLeft()
		local pd = pk(Dependencies.PlayerData)
		local rc = type(pd) == "table" and pd.RiftClears or {}
		local st = RiftRules.GetStatus(now(), rc.HourStart, rc.Count, rc.InProgress)
		if taskFarm.riftHour ~= hourStart() then return st.Remaining end
		return math.min(st.Remaining, RIFT_WINS - taskFarm.riftWins) -- own count too: Count may update late
	end
	-- rift worth going to (clock based: portals only exist in the lobby)
	function taskFarm.riftDue()
		return taskFarm.rift and not taskFarm.scrapDue() and not taskFarm.spriteDue() and now() % 3600 < RIFT_LAST_ENTRY and taskFarm.riftLeft() > 0
			and taskFarm.riftSkipHour ~= hourStart() -- no portal found in the lobby this hour: don't bounce back
	end
	-- "Alternate": one main farm per hour, in list order (Halloween -> rift -> Boss Rush -> rift -> ...)
	-- Scholar's Trial (West City board): "Collect 350 Mechanical Scrap" = Expedition East Town (WestCityExpedition) diff 3.
	-- Its own task (player's rule): replaces the main farm AND the rift until 350, then turns itself off for good.
	local SCRAP_GOAL = 350
	function taskFarm.scrapCount()
		local pd = pk(Dependencies.PlayerData) or {}
		local q = ((pd.QuestData or {}).Map_WestCity or {}).Quests
		q = type(q) == "table" and q.Gohan
		if type(q) ~= "table" then return nil end
		if q.Completed then return SCRAP_GOAL end
		return tonumber((q.ObjectiveProgress or {}).ExpeditionMaterial4) or 0
	end
	function taskFarm.scrapDue()
		if not taskFarm.scrap then return false end
		local n = taskFarm.scrapCount()
		if n and n < SCRAP_GOAL then return true end
		if n then -- done: off for good, back to the main farm
			taskFarm.scrap = false
			taskFarm.save()
			pcall(function() taskFarm.scrapToggle:Set(false) end)
			notify("Scrap quest", ("%d / %d Mechanical Scrap: done, back to the main farm."):format(n, SCRAP_GOAL), 15, "check")
		end
		return false
	end
	-- Sprite farm (player's rule): like the Scrap quest, first and alone (no rift) until everything is full.
	-- Gem farm until 125 Grey (the cap), then lobby: crafts the Grey into random colours
	-- (5 Grey -> 1 colour, cap 50 each; 30 Grey -> 1 Rainbow, cap 25) until all are full, then turns itself off for good
	local GREY_CAP = 125
	local SPRITE_CAP = { Red = 50, Blue = 50, Green = 50, Purple = 50, Yellow = 50, Pink = 50, Rainbow = 25 }
	local SPRITE_COST = { Rainbow = 30 } -- others: 5
	function taskFarm.spriteRoom()
		local room = {}
		for c, cap in pairs(SPRITE_CAP) do
			local left = cap - soulCount("Sprite" .. c)
			if left > 0 then room[c] = left end
		end
		return room
	end
	function taskFarm.spriteDue()
		if not taskFarm.sprite then return false end
		if next(taskFarm.spriteRoom()) then return true end
		taskFarm.sprite = false
		taskFarm.save()
		pcall(function() taskFarm.spriteToggle:Set(false) end)
		notify("Sprite farm", "All colours at 50 and Rainbow at 25: done, back to the main farm.", 15, "check")
		return false
	end
	function taskFarm.spriteFull()
		return taskFarm.spriteDue() and soulCount("SpriteGrey") >= GREY_CAP
	end
	-- lobby: spends the Grey one craft at a time on a sprite picked at random among those not full (and affordable)
	function taskFarm.spriteCraft()
		if not taskFarm.spriteDue() then return end
		local room, grey = taskFarm.spriteRoom(), soulCount("SpriteGrey")
		local plan, made = {}, 0
		while true do
			local open = {}
			for c, left in pairs(room) do
				if left > 0 and grey >= (SPRITE_COST[c] or 5) then open[#open + 1] = c end
			end
			if #open == 0 then break end
			local c = open[math.random(#open)]
			room[c] -= 1
			grey -= SPRITE_COST[c] or 5
			plan[c] = (plan[c] or 0) + 1
			made += 1
		end
		if made == 0 then return end
		setStatus(("Sprite farm: going to Crafting for %d sprites…"):format(made))
		-- like a player (player's rule): Areas teleport, walk to the anvil, open its menu, craft, close
		local function pause(x, y) task.wait(x + math.random() * (y - x)) end
		local hrp = LP.Character and LP.Character:FindFirstChild("HumanoidRootPart")
		local hum = LP.Character and LP.Character:FindFirstChildOfClass("Humanoid")
		local zone = workspace:FindFirstChild("InteractZones") and workspace.InteractZones:FindFirstChild("Crafting")
		local prompt = zone and zone:FindFirstChildOfClass("ProximityPrompt")
		if not (hrp and hum and prompt) then return end
		pcall(function() Actions.TeleportToArea("Crafting") end)
		if not waitFor(function() return (hrp.Position - zone.Position).Magnitude < 40 end, 10) then return end
		pause(0.8, 1.6)
		local away = hrp.Position - zone.Position
		local goal = zone.Position + (away.Magnitude > 0.1 and away.Unit or Vector3.xAxis) * (3 + math.random() * 2)
		hum:MoveTo(Vector3.new(goal.X, hrp.Position.Y, goal.Z))
		waitFor(function() return (hrp.Position - zone.Position).Magnitude < prompt.MaxActivationDistance - 4 end, 8)
		pause(0.5, 1.2)
		pcall(function() fireproximityprompt(prompt) end)
		pause(1, 1.8)
		setStatus(("Sprite farm: crafting %d sprites…"):format(made))
		for c, k in pairs(plan) do
			pcall(function() Actions.CraftRecipe("Sprite" .. c, 1, k) end) -- the menu's own craft button
			pause(0.7, 1.5)
		end
		pause(0.6, 1.2)
		pcall(function() Actions.ToggleMenu("Crafting") end)
		task.wait(1)
		taskFarm.spriteDue() -- all at 50 now: off
	end
	function taskFarm.challengeNext()
		return taskFarm.challenges and nextChallenge(true) or nil
	end
	function taskFarm.mainNow()
		if taskFarm.scrapDue() then return "Expedition" end
		if taskFarm.spriteDue() then return "GemFarm" end
		local list = taskFarm.rotate and type(taskFarm.rotation) == "table" and taskFarm.rotation or {}
		if #list == 0 then return taskFarm.main end
		return list[math.floor(now() / 3600) % #list + 1]
	end
	local FARM_OF = { SoulFurnace = "Halloween", Expedition = "Expedition", BossRush = "BossRush", Mastery = "GemFarm",
		EclipseEvent = "ShinyFalcon" }
	local function falconStop(msg)
		taskFarm.enabled, running = false, false
		taskFarm.save()
		saveLoop()
		pcall(function() taskFarm.toggle:Set(false) end)
		setStatus("Shiny Falcon: " .. msg)
		notify("Shiny Falcon", msg, 30, "sparkles")
	end
	-- in Story RedLake: walk to Broken Falcon, trade the souls, take the next quest (= next Falcon), check Shiny
	local function falconTrade()
		local hrp = LP.Character and LP.Character:FindFirstChild("HumanoidRootPart")
		local hum = LP.Character and LP.Character:FindFirstChildOfClass("Humanoid")
		if not hrp then return end
		-- human pace (player's rule): like spam-clicking through the dialogue, ~5-6 s for the whole visit
		local function pause(a, b) task.wait(a + math.random() * (b - a)) end
		local stop = FALCON_NPC + Vector3.new(4, 0, 0)
		hrp.CFrame = CFrame.new(FALCON_NPC + Vector3.new(12, 3, math.random(-4, 4)))
		pause(0.3, 0.6)
		if hum then
			hum:MoveTo(stop)
			waitFor(function() return (hrp.Position - stop).Magnitude < 6 end, 3)
		end
		hrp.CFrame = CFrame.lookAt(hrp.Position, Vector3.new(FALCON_NPC.X, hrp.Position.Y, FALCON_NPC.Z))
		pause(0.8, 1.4)
		if falconQuestActive() and eclipseSouls() >= eclCfg.target then
			-- the chosen kind if it has enough, else the other one (right card can give either)
			local kind = eclCfg.falconItem == "Sacrifice" and "Sacrifice" or "Redemption"
			if eclipseSouls(kind) < eclCfg.target then kind = kind == "Sacrifice" and "Redemption" or "Sacrifice" end
			setStatus(("Shiny Falcon: trading %d %s souls…"):format(eclipseSouls(kind), kind))
			eclipseRequest("ExchangeSouls", FALCON_ITEM[kind])
			if not waitFor(function() return not falconQuestActive() or eclipseSouls(kind) < eclCfg.target end, 20) then
				return falconStop("the trade was refused: talk to Broken Falcon once by hand, then restart.")
			end
			eclCfg.falconTrades = (eclCfg.falconTrades or 0) + 1
			saveEclipse()
			pause(1, 1.8)
		end
		if not falconQuestActive() then
			local b = newestFalcon()
			local before = b and b.ObtainedAt or 0
			setStatus("Shiny Falcon: taking the next quest (new Broken Falcon)…")
			eclipseRequest("StartQuest")
			waitFor(function()
				local f = newestFalcon()
				return falconQuestActive() and f ~= nil and (f.ObtainedAt or 0) > before
			end, 20)
			if not falconQuestActive() then
				return falconStop("could not restart the quest: talk to Broken Falcon by hand.")
			end
		end
		local f = newestFalcon()
		if f and f.Shiny then return falconStop("SHINY Broken Falcon obtained! Hunt stopped.") end
		setStatus("Shiny Falcon: new Falcon not shiny → Eclipse")
		pause(0.8, 1.5)
		saveLoop()
		returnToLobby()
		waitFor(function() return not inGame() end, 30)
		return true
	end
	-- in a main farm that is not this hour's one (rotation): go back to the lobby, which starts the right one
	function taskFarm.wrongFarm(gm)
		return FARM_OF[gm] ~= nil and FARM_OF[gm] ~= taskFarm.mainNow()
	end
	do -- self-check: a 2-farm rotation alternates every hour
		local saved = { taskFarm.rotate, taskFarm.rotation, taskFarm.scrap, taskFarm.sprite }
		-- scrap off during the check: an unfinished Scrap quest makes mainNow() "Expedition" (broke a friend's menu 2026-12-14)
		-- same for the Sprite farm (mainNow() "GemFarm"; broke the menu 2026-12-19)
		taskFarm.rotate, taskFarm.rotation, taskFarm.scrap, taskFarm.sprite = true, { "Halloween", "BossRush" }, false, false
		local a = taskFarm.mainNow()
		taskFarm.rotate, taskFarm.rotation, taskFarm.scrap, taskFarm.sprite = saved[1], saved[2], saved[3], saved[4]
		if a ~= "Halloween" and a ~= "BossRush" then warn("[AE] rotation self-check failed: " .. tostring(a)) end -- never stop the menu for it
	end
	-- teams/presets of the player: TeamData has STRING keys ("1"), presets number keys; a never-renamed
	-- entry has no Name (only DefaultName) -> label it so every player's list is complete
	-- an unnamed team is shown with its units ("Team 2: Senku, Aizen") so the player can tell them apart
	local function unitNames(team)
		local pd, out = pk(Dependencies.PlayerData) or {}, {}
		for _, id in pairs(type(team.Units) == "table" and team.Units or {}) do
			local u = (pd.UnitData or {})[id]
			local info = u and require(RS.Shared.Information.Units)[u.Asset]
			if u then out[#out + 1] = info and info.DisplayName or u.Asset end
		end
		return table.concat(out, ", ")
	end
	function taskFarm.entries(list, kind)
		local out = {}
		for i = 1, 30 do
			local v = list and (list[i] or list[tostring(i)])
			if type(v) == "table" then
				local named = type(v.Name) == "string" and v.Name ~= ""
				local label = named and v.Name or (kind .. " " .. i)
				if not named and kind == "Team" then
					local u = unitNames(v)
					label = u ~= "" and (label .. ": " .. u) or (label .. " (empty)")
				end
				out[#out + 1] = { i = i, label = label, unnamed = not named }
			end
		end
		return out
	end
	local function indexByName(list, name, kind)
		for _, e in ipairs(taskFarm.entries(list, kind)) do
			-- unnamed: match on "Team 2" alone, its units can change
			if e.label == name or (e.unnamed and tostring(name):match("^" .. kind .. " (%d+)") == tostring(e.i)) then return e.i end
		end
	end
	-- team + preset of a task; the team is (re)loaded only in the lobby
	local function useTask(name)
		local t = taskFarm.tasks[name]
		local pd = pk(Dependencies.PlayerData)
		if not (t and type(pd) == "table") then return end
		local preset = indexByName(pd.AutoPlayData and pd.AutoPlayData.Presets, t.preset, "Preset")
		-- PlayerData, not Shared.SelectedAutoPlayPreset: that one stayed stale after a switch (seen 2026-12-10)
		if t.preset and preset and pd.AutoPlayData.SelectedPresetIndex ~= preset then
			pcall(function() Actions.AutoPlay_SelectPreset(preset) end)
		end
		-- trait slot per task (player's rule: Ulquiorra Unbound for the rift, Primordial for Halloween):
		-- t.trait = "<unitId>|<Trait>"; the game's free "Swap Trait Slots" (lobby only) when it's the sub-trait
		local tid, want = tostring(t.trait or ""):match("^(.+)|(.+)$")
		local tu = tid and not inGame() and (pd.UnitData or {})[tid]
		if type(tu) == "table" and tu.Trait ~= want and tu.SubTrait == want then
			pcall(function()
				local r = Nodes.UNIT_SWAP_TRAIT:Request(tid)
				r:Timeout(10)
				r:Wait()
			end)
			task.wait(1)
		end
		if t.team and not inGame() and taskFarm.loadedTeam ~= t.team then
			local team = indexByName(pd.TeamData, t.team, "Team")
			if team then
				pcall(function() Actions.LoadUnitTeam(team, true) end)
				task.wait(1.5)
			else
				notify("Task Farm", ("Team '%s' not found"):format(t.team), 6, "alert-triangle")
			end
			taskFarm.loadedTeam = t.team
		end
		taskFarm.current = name
		taskFarm.save()
	end
	-- Halloween forge: Final Boss 1st, SPA Boost 2nd (else the run never ends)
	-- true once the game reports both priorities set
	local function ensureForge()
		if not taskFarm.forge then return true end
		-- GameState / GamePlayerState fields are Fusion states themselves: peek each level
		local gs, ps = pk(Dependencies.GameState), pk(Dependencies.GamePlayerState)
		local cat = type(gs) == "table" and pk(gs.SoulFurnaceCatalog)
		local sf = type(ps) == "table" and pk(ps.SoulFurnace)
		if type(cat) ~= "table" or type(cat.Recipes) ~= "table" or type(sf) ~= "table" then return false end
		local cur = sf.AutoForgePriorities or {} -- {RecipeId = priority}
		local done = true
		for _, f in ipairs(FORGE) do
			if cat.Recipes[f[1]] and cur[f[1]] ~= f[2] then
				done = false
				pcall(function() Actions.SendGameRequest("SetSoulFurnaceAutoForgePriority", f[1], f[2]) end)
			end
		end
		return done
	end
	-- Player's rule: on arrival in a match, once auto play (+ forge) is set, restart it once,
	-- so the run is played with everything on from wave 1. Halloween runs on the lobby server (no rejoin,
	-- same JobId): the flag is reset by every lobby visit instead.
	-- Expedition (Payload Defense), from the player's own run 2026-12-10: units stand on the payload
	-- (Map.PayloadModel.UnitArea), farm (slot 6) first then 1-5. Each defense node removes some of them:
	-- anything missing is placed again (free). Always Continue, never Extract; cards at random.
	local EXP_SPOTS = { { 6, 1, 13 }, { 1, 0, -13 }, { 2, 1, -9 }, { 3, 0, 10 }, { 4, -2, -5 }, { 5, 4, -5 } } -- slot, x, z on the area
	local EXP_WAIT = { Checkpoint = true, Encounter = true } -- statuses where the game waits for Continue
	local expTry, expContinueAt = {}, 0
	ReplicaClient.OnNew("CardSelectionPrompt", function(r)
		task.spawn(function()
			if not taskFarm.enabled or curGamemode() ~= "Expedition" then return end
			task.wait(1)
			local cards = r.Data and r.Data.Parameters and r.Data.Parameters.Cards or {}
			if #cards > 0 then pcall(function() r:FireServer("Response", { math.random(1, #cards) }) end) end
		end)
	end)
	-- the player wants "Auto-Upgrade Placed Units" only while in Expedition
	local function setExpUpgrade(on)
		local pd = pk(Dependencies.PlayerData)
		local cur = type(pd) == "table" and type(pd.Settings) == "table" and pd.Settings.AutoUpgradeOnPlacement
		if on and cur ~= true then pcall(function() Actions.ChangeSetting("AutoUpgradeOnPlacement", true) end) end
		if not on and taskFarm.expUpg and cur ~= false then pcall(function() Actions.ChangeSetting("AutoUpgradeOnPlacement", false) end) end
		if (taskFarm.expUpg or false) ~= on then taskFarm.expUpg = on; taskFarm.save() end
	end
	taskFarm.setExpUpgrade = setExpUpgrade
	local function expeditionTick()
		setExpUpgrade(true)
		if autoplayOn() then pcall(function() Actions.SetAutoPlayEnabled(false) end) end
		local map = workspace:FindFirstChild("Map")
		local area = map and map:FindFirstChild("PayloadModel") and map.PayloadModel:FindFirstChild("UnitArea")
		local pd, gs = pk(Dependencies.PlayerData), pk(Dependencies.GameState)
		if not (area and type(pd) == "table" and type(pd.HotbarData) == "table" and type(gs) == "table") then return end
		local placed = {}
		for _, u in ipairs(workspace:FindFirstChild("Units") and workspace.Units:GetChildren() or {}) do placed[u.Name] = true end
		local missing = false
		for _, o in ipairs(EXP_SPOTS) do
			local id = pd.HotbarData[tostring(o[1])] or pd.HotbarData[o[1]]
			local asset = id and pd.UnitData and pd.UnitData[id] and pd.UnitData[id].Asset
			if asset and not placed[asset] then
				missing = true
				if os.clock() - (expTry[o[1]] or 0) > 2 then -- not enough yen yet: retried every 2 s
					expTry[o[1]] = os.clock()
					-- the server wants the unit's height above the area (+2), as the player's own clicks sent
					local pos = (area.CFrame * CFrame.new(o[2], area.Size.Y / 2 + 2, o[3])).Position
					pcall(function()
						local rep = Nodes.GET_GAME_PLAYER_REPLICA:InvokeSelf()
						rep:FireServer("SelectSlot", o[1])
						rep:FireServer("PlaceGameUnit", o[1], CFrame.new(pos))
					end)
				end
				break -- farm first, then 1 -> 5
			end
		end
		if EXP_WAIT[pk(gs.Status)] and not missing and os.clock() - expContinueAt > 5 and getResult() == nil then
			expContinueAt = os.clock()
			setStatus("Task Farm: Expedition → Continue")
			pcall(function() Actions.Expedition_Continue() end)
		end
	end
	local restarted = false
	-- in a match, every second: auto play, forge, restart once, leave Halloween when the rift opens
	function taskFarm.tick()
		local ms = pk(Dependencies.MapState)
		local gm = curGamemode() or (type(ms) == "table" and ms.Parameters and ms.Parameters.Gamemode)
		if not gm then return end -- still loading
		local falcon = taskFarm.mainNow() == "ShinyFalcon"
		eclCfg.falconOn = falcon
		if falcon and gm == "Story" and ms and ms.Parameters and ms.Parameters.MapName == "RedLake" then
			return falconTrade()
		end
		if falcon and gm == "EclipseEvent" and eclipseSouls() >= eclCfg.target and getResult() == nil then
			setStatus(("Shiny Falcon: %d souls → Broken Falcon"):format(eclipseSouls()))
			saveLoop()
			returnToLobby()
			waitFor(function() return not inGame() end, 15)
			return true
		end
		if taskFarm.wrongFarm(gm) and getResult() == nil then
			setStatus(("Task Farm: %s's hour is over → %s"):format(FARM_OF[gm], taskFarm.mainNow()))
			saveLoop()
			returnToLobby()
			waitFor(function() return not inGame() end, 15)
			return true
		end
		-- player's rule: a ticked challenge as soon as it's available (not out of a rift: its entries are counted)
		if gm ~= "Challenge" and gm ~= "Rift" and taskFarm.challengeNext() and getResult() == nil then
			setStatus("Task Farm: a challenge is available → back to lobby")
			saveLoop()
			returnToLobby()
			waitFor(function() return not inGame() end, 15)
			return true
		end
		if gm == "Expedition" then
			-- the rift comes first (2 wins/hour), as for Halloween
			if taskFarm.riftDue() and getResult() == nil then
				setStatus("Task Farm: the rift is open → back to lobby")
				saveLoop()
				returnToLobby()
				waitFor(function() return not inGame() end, 15)
				return true
			end
			useTask("Expedition")
			expeditionTick()
			return
		end
		if gm == "BossRush" then
			if taskFarm.riftDue() and getResult() == nil then
				setStatus("Task Farm: the rift is open → back to lobby")
				saveLoop()
				returnToLobby()
				waitFor(function() return not inGame() end, 15)
				return true
			end
			useTask("BossRush")
			setExpUpgrade(true) -- player's rule, as in Expedition
			if autoplayOn() then pcall(function() Actions.SetAutoPlayEnabled(false) end) end -- the macro places
			if taskFarm.bossRushOn then taskFarm.bossRushOn() end
			return
		end
		setExpUpgrade(false)
		useTask((gm == "Rift" or gm == "Challenge") and gm or (gm == "Mastery" and taskFarm.spriteDue()) and "Sprite"
			or FARM_OF[gm] or taskFarm.mainNow())
		if not autoplayOn() then pcall(function() Actions.SetAutoPlayEnabled(true) end) end
		local ready = autoplayOn() and (gm ~= "SoulFurnace" or ensureForge())
		-- not in a rift: a restart there used up one of the 2 hourly entries (12:00: Count 2 after 1 win)
		if ready and not restarted and gm ~= "Rift" and gm ~= "Challenge" and getResult() == nil then
			restarted = true
			setStatus("Task Farm: auto play ready → restarting the match")
			pcall(function() Actions.GameRestart(true) end)
			return
		end
		if gm == "Mastery" and taskFarm.spriteFull() and getResult() == nil then
			setStatus("Sprite farm: 125 Grey → lobby to craft")
			saveLoop()
			returnToLobby()
			waitFor(function() return not inGame() end, 15)
			return true
		end
		if gm == "SoulFurnace" or gm == "Mastery" then
			if taskFarm.riftDue() and getResult() == nil then
				setStatus("Task Farm: the rift is open → back to lobby")
				saveLoop()
				returnToLobby()
				-- Halloween runs on the lobby server: leaving takes a moment, never re-send in a tight loop
				waitFor(function() return not inGame() end, 15)
				return true
			end
		end
	end
	local lastRes
	function taskFarm.onResult(res)
		if res == lastRes then -- same result seen again: don't count / restart twice
			waitFor(function() return getResult() ~= res end, 20)
			return
		end
		lastRes = res
		-- the game's own AutoRetry setting replays by itself (a lost rift doesn't use a clear): only step in to leave
		local pd = pk(Dependencies.PlayerData)
		local autoRetry = type(pd) == "table" and type(pd.Settings) == "table" and pd.Settings.AutoRetry == true
		local leave
		if res.Gamemode == "Rift" then
			if taskFarm.riftHour ~= hourStart() then taskFarm.riftHour, taskFarm.riftWins, taskFarm.riftLosses = hourStart(), 0, 0 end
			if res.Victory then taskFarm.riftWins += 1 else taskFarm.riftLosses += 1 end
			taskFarm.save()
			leave = taskFarm.riftLeft() <= 0 or now() % 3600 >= 15 * 60 -- closed at xx:15: no replay possible
			setStatus(("Task Farm: rift %s (wins %d/%d, losses %d) → %s"):format(res.Victory and "won" or "lost",
				taskFarm.riftWins, RIFT_WINS, taskFarm.riftLosses, leave and "lobby" or "replaying"))
		elseif res.Gamemode == "Challenge" then
			local c = currentChallenge
			if not res.Victory and c then -- lost twice: skipped until its reset
				local k = failKey(c.ChallengeType, c.ChallengeIndex)
				chCfg.fails[k] = (chCfg.fails[k] or 0) + 1
				saveChallenge()
			end
			currentChallenge = nil
			leave = true -- the lobby picks the next challenge, or the farm
			setStatus(("Task Farm: challenge %s → lobby"):format(res.Victory and "cleared" or "lost"))
		else
			leave = taskFarm.riftDue() or taskFarm.wrongFarm(res.Gamemode) or taskFarm.challengeNext() ~= nil
				or (res.Gamemode == "Mastery" and taskFarm.spriteFull())
				-- Eclipse: enough souls, or the eclipse moved to another map (every 30 min); Story = the NPC visit
				or (res.Gamemode == "EclipseEvent" and (eclipseSouls() >= eclCfg.target or eclipseMap() ~= res.MapName))
				or (res.Gamemode == "Story" and taskFarm.mainNow() == "ShinyFalcon")
			setStatus(("Task Farm: %s done → %s"):format(FARM_OF[res.Gamemode] or res.Gamemode, leave and "lobby" or "replaying"))
		end
		if leave or res.RestartDisabled then
			returnToLobby()
		elseif not autoRetry then
			pcall(function() Actions.GameRestart(true) end)
		elseif res.Gamemode == "Rift" and res.Victory then
			-- Replay unless the game's AutoRetry already did (a second restart could use up an entry)
			task.wait(3)
			if getResult() == res then pcall(function() Actions.GameRestart(true) end) end
		end
		saveLoop()
		waitFor(function() return getResult() ~= res end, 30)
	end
	local claimedAt = 0
	function taskFarm.lobby()
		restarted = false
		setExpUpgrade(false)
		taskFarm.spriteCraft()
		if taskFarm.riftDue() then
			local mine, free, open
			for r in pairs(portals) do
				local d = r.Data
				if d and d.IsActive then
					open = true
					if table.find(d.Players or {}, LP) then mine = r
					elseif #(d.Players or {}) == 0 then free = r end
				end
			end
			if mine then
				setStatus("Task Farm: in the rift, starting…")
				pcall(function()
					local party = Nodes.PARTY_GET_CURRENT_REPLICA:InvokeSelf()
					if party then party:FireServer("StartGame") end
				end)
				waitFor(function() return inGame() end, 20)
				return
			end
			if free then
				useTask("Rift")
				setStatus("Task Farm: entering the rift (solo)…")
				free:FireServer("EnterRift")
				waitFor(function() return table.find(free.Data.Players or {}, LP) ~= nil end, 10)
				-- the portal makes a PUBLIC party with a 60 s countdown: start now so nobody joins (solo only)
				pcall(function()
					local party = Nodes.PARTY_GET_CURRENT_REPLICA:InvokeSelf()
					if party then party:FireServer("StartGame") end
				end)
				waitFor(function() return inGame() end, 30)
				return
			end
			-- solo only: every open portal has other players -> wait for them to leave; not open yet -> wait a bit
			-- the portals replicate a few seconds after joining the lobby: don't conclude "none" before 20 s (2026-12-15)
			taskFarm.lobbySince = taskFarm.lobbySince or os.clock()
			if open or now() % 3600 < 60 or os.clock() - taskFarm.lobbySince < 20 then
				setStatus(open and "Task Farm: rift portals taken, waiting for an empty one…"
					or "Task Farm: the rift is opening…")
				task.wait(2)
				return
			end
			-- no portal open after the first minute (closed / not this server): back to the main farm,
			-- and remember it for this hour, else the main farm leaves for the rift again (endless loop 2026-12-11)
			taskFarm.riftSkipHour = hourStart()
			taskFarm.save()
			setStatus("Task Farm: no rift portal this hour → main farm")
		end
		local ch = taskFarm.challengeNext()
		if ch then
			useTask("Challenge")
			currentChallenge = ch
			saveLoop()
			setStatus(("Task Farm: challenge %s #%d (%s %s)…"):format(ch.ChallengeType, ch.ChallengeIndex, ch.MapName, ch.ActName))
			launchQueue(ch)
			waitFor(function() return inGame() or queued() end, 20)
			return
		end
		local main = taskFarm.mainNow()
		useTask(main == "GemFarm" and taskFarm.spriteDue() and "Sprite" or main)
		if main == "Halloween" then
			if os.clock() - claimedAt > 300 then
				claimedAt = os.clock()
				pcall(function() Actions.ClaimQuestCategories(HalloweenEvent.QuestCategories) end)
			end
			setStatus("Task Farm: launching Halloween…")
			local qd = HalloweenEvent.QueueData
			pcall(function() Actions.CancelMatchmaking() end) -- always solo (own party), never the public queue
			pcall(function() Actions.SetQueueData(qd) end)
			pcall(function() Actions.PartySetQueueData(qd) end)
			task.wait(0.15)
			pcall(function() Actions.PartyStartGame(qd) end)
			waitFor(function() return inGame() or queued() end, 20)
		elseif main == "BossRush" then
			setStatus("Task Farm: launching Boss Rush…")
			local qd = { Gamemode = "BossRush", MapName = "BeniBossRush", GateIndex = 1 }
			pcall(function() Actions.CancelMatchmaking() end)
			pcall(function() Actions.SetQueueData(qd) end)
			pcall(function() Actions.PartySetQueueData(qd) end)
			task.wait(0.15)
			pcall(function() Actions.PartyStartGame(qd) end)
			waitFor(function() return inGame() or queued() end, 20)
		elseif main == "GemFarm" then
			setStatus("Task Farm: launching Gem farm (Kings Tomb Mastery)…")
			local qd = { Gamemode = "Mastery", MapName = "KingsTomb", ActName = "Act 1", Difficulty = "Hard" }
			pcall(function() Actions.CancelMatchmaking() end)
			pcall(function() Actions.SetQueueData(qd) end)
			pcall(function() Actions.PartySetQueueData(qd) end)
			task.wait(0.15)
			pcall(function() Actions.PartyStartGame(qd) end)
			waitFor(function() return inGame() or queued() end, 20)
		elseif main == "ShinyFalcon" then
			eclCfg.falconOn = true
			local f = newestFalcon()
			if f and f.Shiny then return falconStop("you already have a SHINY quest Broken Falcon. Hunt stopped.") end
			local qd
			if falconQuestActive() and eclipseSouls() < eclCfg.target then
				local m = eclipseMap()
				if not m then setStatus("Shiny Falcon: waiting for the eclipsed map…") task.wait(5) return end
				setStatus(("Shiny Falcon: Eclipse on %s (%d / %d souls)…"):format(m, eclipseSouls(), eclCfg.target))
				qd = { Gamemode = "EclipseEvent", MapName = m, ActName = "Act 1", Difficulty = "Hard" }
			else
				setStatus("Shiny Falcon: going to Broken Falcon (Story Crimson Shore)…")
				qd = { Gamemode = "Story", MapName = "RedLake", ActName = "Act 1", Difficulty = "Normal" }
			end
			pcall(function() Actions.CancelMatchmaking() end)
			pcall(function() Actions.SetQueueData(qd) end)
			pcall(function() Actions.PartySetQueueData(qd) end)
			task.wait(0.15)
			pcall(function() Actions.PartyStartGame(qd) end)
			waitFor(function() return inGame() or queued() end, 20)
		elseif main == "Expedition" then
			local t = taskFarm.tasks.Expedition
			local scrap = taskFarm.scrapDue()
			setStatus(scrap and ("Task Farm: Scrap quest %d / %d → Expedition East Town diff 3…"):format(taskFarm.scrapCount() or 0, SCRAP_GOAL)
				or "Task Farm: launching Expedition…")
			local qd = { Gamemode = "Expedition", MapName = scrap and "WestCityExpedition" or t.map, DifficultyLevel = scrap and 3 or t.diff }
			pcall(function() Actions.CancelMatchmaking() end)
			pcall(function() Actions.SetQueueData(qd) end)
			pcall(function() Actions.PartySetQueueData(qd) end)
			task.wait(0.15)
			pcall(function() Actions.PartyStartGame(qd) end)
			waitFor(function() return inGame() or queued() end, 20)
		end
	end
	if taskFarm.enabled then running = true end -- survives rejoins/crashes even when the loop file is stale
end

local lastHandledResult
local function handleResult(res)
	if taskFarm.enabled then taskFarm.onResult(res) return end
	local win = res.Victory == true
	local yen = res.TotalYen or res.Yen
	local parts = { win and "Victory" or "Defeat" }
	if yen then parts[#parts+1] = "Yen: " .. tostring(yen) end
	if res.TotalKills then parts[#parts+1] = "Kills: " .. tostring(res.TotalKills) end
	notify("Match over", table.concat(parts, "  |  "), 5, win and "trophy" or "skull")
	setStatus("Match over: " .. (win and "VICTORY" or "DEFEAT"))

	-- A challenge never touches the Story counters: back to the lobby, which picks the next challenge or resumes the Story
	if res.Gamemode == "Challenge" then
		if res == lastHandledResult then
			waitFor(function() return getResult() ~= res end, 20)
			return
		end
		lastHandledResult = res
		local c = currentChallenge
		if not win and c then
			local k = failKey(c.ChallengeType, c.ChallengeIndex)
			chCfg.fails[k] = (chCfg.fails[k] or 0) + 1
			saveChallenge()
		end
		currentChallenge = nil
		setStatus(("Challenge %s → back to lobby"):format(win and "cleared" or "failed"))
		saveLoop()
		returnToLobby()
		waitFor(function() return not inGame() end, 30)
		return
	end

	-- Raid Act 4: back to the lobby, which spends the next fragment or goes back to farming them
	if res.Gamemode == "Raid" and res.ActName == "Act 4" and raidCfg.act4 then
		if res == lastHandledResult then
			waitFor(function() return getResult() ~= res end, 20)
			return
		end
		lastHandledResult = res
		raidCfg.fails = win and 0 or (raidCfg.fails or 0) + 1
		if raidCfg.fails >= RAID_MAX_FAILS then
			raidCfg.act4 = false
			pcall(function() raidToggle:Set(false) end)
			notify("Raid", ("%d losses in a row on Act 4: no more fragments spent."):format(raidCfg.fails), 8, "alert-triangle")
		end
		saveRaid()
		setStatus(("Raid Act 4 %s (%d fragments) → back to lobby"):format(win and "won" or "lost", fragments()))
		saveLoop()
		returnToLobby()
		waitFor(function() return not inGame() end, 30)
		return
	end

	-- Raid farm Act 1-3: replay in place; lobby when the act changes, a challenge is up or Act 4 can be paid
	if res.Gamemode == "Raid" and res.ActName ~= "Act 4" and raidCfg.farm then
		if res == lastHandledResult then
			waitFor(function() return getResult() ~= res end, 20)
			return
		end
		lastHandledResult = res
		local played = tonumber(tostring(res.ActName or ""):match("%d+")) or farmActNow()
		raidCfg.farmFails = win and 0 or (raidCfg.farmFails or 0) + 1
		if win and raidCfg.farmAct == 0 then raidCfg.farmCur = played % 3 + 1 end
		if raidCfg.farmFails >= RAID_MAX_FAILS then
			raidCfg.farm = false
			pcall(function() farmToggle:Set(false) end)
			notify("Raid", ("%d losses in a row on Act %d: farm stopped."):format(raidCfg.farmFails, played), 8, "alert-triangle")
			if chOnly and not (chCfg.enabled or eclCfg.enabled or raidCfg.act4) then running = false end
		end
		saveRaid()
		local nxt = raidCfg.farm and nextRaid()
		local stay = nxt and nxt.ActName == res.ActName and not nextChallenge() and not res.RestartDisabled
		setStatus(("Raid Act %d %s (%d wins) → %s"):format(played, win and "won" or "lost", raidClears(played), stay and "replaying" or "back to lobby"))
		saveLoop()
		if stay then
			pcall(function() Actions.GameRestart(true) end)
			waitFor(function() return getResult() == nil end, 20)
		else
			returnToLobby()
			waitFor(function() return not inGame() end, 30)
		end
		return
	end

	-- Eclipse: back to the lobby every time (the eclipsed map moves every 30 min), the lobby relaunches it
	if res.Gamemode == "EclipseEvent" then
		if res == lastHandledResult then
			waitFor(function() return getResult() ~= res end, 20)
			return
		end
		lastHandledResult = res
		eclCfg.fails = win and 0 or (eclCfg.fails or 0) + 1
		if eclCfg.fails >= ECLIPSE_MAX_FAILS then
			eclCfg.enabled = false
			pcall(function() eclToggle:Set(false) end)
			notify("Eclipse", ("%d losses in a row: farm stopped (team too weak)."):format(eclCfg.fails), 8, "alert-triangle")
			if chOnly and not chCfg.enabled then running = false end
		end
		saveEclipse()
		setStatus(("Eclipse %s (%d / %d souls) → back to lobby"):format(win and "won" or "lost", eclipseSouls(), eclCfg.target))
		saveLoop()
		returnToLobby()
		waitFor(function() return not inGame() end, 30)
		return
	end

	-- Story run takes over the progression
	if story.enabled and story.idx and story.endIdx then
		-- same result table seen again (waitFor timed out): don't count it twice
		if res == lastHandledResult then
			waitFor(function() return getResult() ~= res end, 20)
			return
		end
		lastHandledResult = res
		local function replay()
			if res.RestartDisabled then
				returnToLobby() -- the lobby branch relaunches sel (= this act)
			else
				pcall(function() Actions.GameRestart(true) end)
			end
		end
		local function goTo(idx, why)
			local prev = STORY_SEQ[story.idx]
			story.idx = idx
			local t = STORY_SEQ[idx]
			setStatus(("Story %s → chapter %d (%s) act %d"):format(why, t.ch, t.map, t.act))
			sel.Gamemode, sel.MapName, sel.ActName = "Story", t.map, "Act " .. t.act
			if prev and prev.map == t.map and prev.act + 1 == t.act and res.HasNextStage then
				pcall(function() Actions.GameNext() end)
			else
				returnToLobby() -- other map/act: relaunch from the lobby with sel
			end
		end
		local function stopStuck(msg)
			notify("Story", msg, 8, "alert-triangle")
			setStatus("Story: " .. msg)
			running = false
			story.enabled = false
			story.grindLeft = nil
			story.stuck = true -- lets Auto Summon kick in (units too weak)
			saveLoop() -- before the lobby teleport kills this copy
			returnToLobby()
		end
		if not win and sel.OnDefeat ~= "Replay" then
			stopStuck("defeat → stop (setting: return to lobby)")
		elseif story.grindLeft and story.grindLeft > 0 then
			-- grinding an easier act so units level up, then back to the wall
			if win then
				story.grindLeft -= 1
				story.fails = 0
			else
				story.fails = (story.fails or 0) + 1
			end
			if (story.fails or 0) >= STORY_MAX_FAILS then
				stopStuck("Stuck: even the training act is lost. Stopping in the lobby.")
			elseif story.grindLeft <= 0 then
				story.grindLeft = nil
				goTo(story.resumeIdx, "training done, new attempt")
			else
				setStatus(("Story: training (%d wins left)"):format(story.grindLeft))
				replay()
			end
		elseif not win then
			story.fails = (story.fails or 0) + 1
			if story.fails >= STORY_MAX_FAILS then
				story.fails = 0
				story.cycles = (story.cycles or 0) + 1
				if story.cycles > STORY_MAX_CYCLES then
					stopStuck("Stuck: team too weak even after training. Stopping in the lobby.")
				else
					-- same act one chapter earlier: already beaten, gives unit XP
					local cur = STORY_SEQ[story.idx]
					story.resumeIdx = story.idx
					story.grindLeft = STORY_GRIND_WINS
					goTo(seqIndexOf(cur.ch - 1, cur.act) or math.max(1, story.idx - 1), "too many losses, training")
				end
			else
				setStatus(("Story: defeat %d/%d → replaying"):format(story.fails, STORY_MAX_FAILS))
				replay()
			end
		else
			story.fails, story.cycles = 0, 0
			if story.idx >= story.endIdx and (story.farm or (raidCfg.fragFarm and story.idx == FRAG_IDX)) then
				-- farm the last act (Spear / Crumbling fragments...); lobby for a raid or a challenge that's up
				if nextRaid() or nextChallenge() then
					setStatus("Story farm: victory → lobby (raid / challenge)")
					saveLoop()
					returnToLobby()
				elseif story.farm then
					local t = STORY_SEQ[story.idx]
					setStatus(("Story farm: %s act %d won → replaying"):format(t.map, t.act))
					replay()
				else
					setStatus(("Fragment farm: %d → replaying"):format(fragments()))
					replay()
				end
			elseif story.idx >= story.endIdx then
				setStatus("Story finished.")
				notify("Story", "Story finished!", 5, "trophy")
				running = false
				story.enabled = false
				saveLoop()
				returnToLobby()
			else
				goTo(story.idx + 1, "")
			end
		end
		waitFor(function() return getResult() == nil end, 20)
		return
	end

	local choice = win and sel.OnVictory or sel.OnDefeat

	if choice == "Next Stage" then
		if win and res.HasNextStage then
			setStatus("Victory → next act")
			pcall(function() Actions.GameNext() end)
		else
			setStatus("No next act → back to lobby")
			returnToLobby()
			running = false
		end
	elseif choice == "Replay" then
		setStatus((win and "Victory" or "Defeat") .. " → replaying")
		pcall(function() Actions.GameRestart(true) end)
	else -- Return to Lobby
		setStatus("Back to lobby (loop stopped)")
		returnToLobby()
		running = false
	end

	-- wait for the result to clear before next iteration (avoids double-processing)
	waitFor(function() return getResult() == nil end, 20)
end

-- index in STORY_SEQ of the Story act actually being played (nil outside Story)
local function playingSeqIdx()
	local ms = pk(Dependencies.MapState)
	local p = type(ms) == "table" and ms.Parameters
	if not p or p.Gamemode ~= "Story" then return nil end
	for i, e in ipairs(STORY_SEQ) do
		if e.map == p.MapName and "Act " .. e.act == p.ActName then return i end
	end
end

local function loopStep()
	if inGame() then
		-- the game's "Next" sometimes replays the same act (seen on WestCity Act 1 -> 1):
		-- never let the run count an act it isn't playing, relaunch the right one from the lobby
		local cur = story.enabled and playingSeqIdx()
		if cur and story.idx and cur ~= story.idx and getResult() == nil then
			local t = STORY_SEQ[story.idx]
			setStatus(("Wrong act started, relaunching chapter %d act %d from the lobby"):format(t.ch, t.act))
			sel.Gamemode, sel.MapName, sel.ActName = "Story", t.map, "Act " .. t.act
			saveLoop()
			returnToLobby()
			waitFor(function() return not inGame() end, 30)
			return
		end
		if not taskFarm.enabled then ensureAutoPlay() end
		local res = getResult()
		if res then
			handleResult(res)
		else
			local w = curWave()
			setStatus(("In match: %s  |  wave %s  |  auto play %s"):format(
				tostring(curGamemode() or sel.Gamemode),
				tostring(w or "?"),
				autoplayOn() and "ON" or "off"))
			-- wait until the match ends
			-- keep retrying: auto play / anchor can fail while the match is still loading
			local last = 0
			waitFor(function()
				if taskFarm.enabled then
					-- own presets: no auto anchor; checked every second (rift opening)
					if os.clock() - last > 1 then last = os.clock(); ensureGameSettings(); if taskFarm.tick() then return true end end
				elseif os.clock() - last > 5 then last = os.clock(); ensureAutoPlay() end
				return getResult() ~= nil or not inGame()
			end, 1800, 0.5)
		end
	else
		-- in lobby
		ensureGameSettings()
		if getResult() ~= nil then
			-- stale result lingering, clear by waiting
			waitFor(function() return getResult() == nil end, 10)
			return
		end
		local okS, busy = pcall(function() return trySummon and trySummon() end)
		if okS and busy then task.wait(1) return end -- yield: loopStep is called back-to-back
		if getgenv and getgenv().__AE_LobbyBusy then -- another autoexec script (trait rolls) needs the lobby
			setStatus("Lobby: a task (trait reroll) is running…")
			task.wait(1)
			return
		end
		if queued() then
			setStatus("Queued: the match is about to start…")
			waitFor(function() return inGame() end, 60)
		else
			if taskFarm.enabled then taskFarm.lobby() return end -- Task Farm owns the lobby
			-- challenges first (they expire), then whatever the loop was doing
			local ch = nextChallenge()
			if ch then
				currentChallenge = ch
				saveLoop()
				setStatus(("Challenge %s #%d: %s %s (%s)"):format(ch.ChallengeType, ch.ChallengeIndex, ch.MapName, ch.ActName, ch.Difficulty))
				launchQueue(ch)
				waitFor(function() return inGame() or queued() end, 20)
				return
			end
			local rq = nextRaid()
			if rq then
				setStatus(rq.ActName == "Act 4" and ("Raid Spirit City Act 4 (%d fragments)…"):format(fragments())
					or ("Raid Spirit City %s (farm)…"):format(rq.ActName))
				launchQueue(rq)
				waitFor(function() return inGame() or queued() end, 20)
				return
			end
			if eclCfg.enabled and eclipseSouls() >= eclCfg.target then
				eclCfg.enabled = false
				saveEclipse()
				pcall(function() eclToggle:Set(false) end)
				notify("Eclipse", ("%d souls: go see Broken Falcon on Crimson Shore for the trade!"):format(eclipseSouls()), 15, "trophy")
			end
			local ecl = nextEclipse()
			if ecl then
				setStatus(("Eclipse: %s (%d / %d souls)…"):format(ecl.MapName, eclipseSouls(), eclCfg.target))
				launchQueue(ecl)
				if not waitFor(function() return inGame() or queued() end, 20) and running then
					eclSkipMap = ecl.MapName -- probably a chapter not unlocked yet
					notify("Eclipse", ecl.MapName .. " won't start (chapter locked?): waiting for the next eclipse.", 6, "alert-triangle")
				end
				return
			end
			if chOnly and not story.enabled then
				setStatus("Challenges / Eclipse: nothing to do, waiting…")
				waitFor(function() return nextChallenge() ~= nil or nextEclipse() ~= nil or nextRaid() ~= nil end, 60, 5)
				return
			end
			if story.enabled and story.idx then
				local t = STORY_SEQ[story.idx]
				if t then
					sel.Gamemode, sel.MapName, sel.ActName = "Story", t.map, "Act " .. t.act
				end
			end
			local qd = buildQueueData()
			setStatus(("Launching %s / %s %s (%s)…"):format(qd.Gamemode, qd.MapName, qd.ActName or "", sel.Launch))
			launchQueue(qd)
			waitFor(function() return inGame() or queued() end, 20)
		end
	end
end

task.spawn(function()
	while STATE.alive() do
		saveLoop()
		-- the game's AutoNext jumps to the next act before we see the result: the loop owns progression while on
		if running and savedAutoNext == nil then
			local pd = pk(Dependencies.PlayerData)
			savedAutoNext = type(pd) == "table" and type(pd.Settings) == "table" and pd.Settings.AutoNext == true
			pcall(function() Actions.ChangeSetting("AutoNext", false) end)
		elseif not running and savedAutoNext ~= nil then
			if savedAutoNext then pcall(function() Actions.ChangeSetting("AutoNext", true) end) end
			savedAutoNext = nil
		end
		if running then
			local ok, err = pcall(loopStep)
			if not ok then
				setStatus("Error: " .. tostring(err))
				task.wait(1)
			end
			task.wait(0.1) -- a step that returns at once (no yield inside) must not spin: it froze the client
		else
			task.wait(0.4)
		end
	end
end)

TabPlay:Section({ Title = "Loop" })
TabPlay:Toggle({
	Title = "Play this mode in a loop",
	Desc = "Launch, play with Auto Play, repeat.",
	Icon = "power",
	Value = running and not story.enabled, -- restored loop after a rejoin shows as on
	Callback = function(on)
		if on == running then return end -- creation callback / no change: no notification spam
		running = on
		if on then
			notify("Auto Play", "Loop started.", 3, "play")
			setStatus("Loop started.")
		else
			notify("Auto Play", "Loop stopped.", 3, "pause")
			setStatus("Loop stopped.")
		end
	end,
})

----------------------------------------------------------------------
-- Story tab : run the story from a start chapter/act to an end one
----------------------------------------------------------------------
-- a Story run restored after a rejoin: show where it really is, not the defaults
if story.enabled and STORY_SEQ[story.idx or 0] and STORY_SEQ[story.endIdx or 0] then
	local s, e = STORY_SEQ[story.idx], STORY_SEQ[story.endIdx]
	story.startCh, story.startAct, story.endCh, story.endAct = s.ch, s.act, e.ch, e.act
end

local storyStatus = TabStory:Paragraph({
	Title = "Story run",
	Desc = "Plays every act in order, from start to end.",
	Icon = "map",
})
TabStory:Section({ Title = "Start" })

local chapterValues = {}
for i = 1, #STORY_CHAPTERS do chapterValues[i] = chapterLabel(i) end

local function actValues(ch)
	local t = {}
	for _, a in ipairs(actsForChapter(STORY_CHAPTERS[ch] or "")) do t[#t + 1] = "Act " .. a end
	return t
end

local startChDd, startActDd, endChDd, endActDd

local function refreshStoryStatus()
	pcall(function()
		storyStatus:SetDesc(("From %s, act %d   →   to %s, act %d"):format(
			chapterLabel(story.startCh), story.startAct, chapterLabel(story.endCh), story.endAct))
	end)
end

startChDd = TabStory:Dropdown({
	Title = "Chapter",
	Values = chapterValues,
	Value = chapterLabel(story.startCh),
	Callback = function(v)
		story.startCh = tonumber(string.match(v, "^(%d+)")) or 1
		story.startAct = (actsForChapter(STORY_CHAPTERS[story.startCh]))[1]
		pcall(function() startActDd:Refresh(actValues(story.startCh)) end)
		pcall(function() startActDd:Select("Act " .. story.startAct) end)
		pcall(function() startChDd:Close() end)
		refreshStoryStatus()
	end,
})

startActDd = TabStory:Dropdown({
	Title = "Act",
	Values = actValues(story.startCh),
	Value = "Act " .. story.startAct,
	Callback = function(v)
		story.startAct = tonumber(string.match(v, "(%d+)")) or 1
		pcall(function() startActDd:Close() end)
		refreshStoryStatus()
	end,
})

TabStory:Section({ Title = "End" })
endChDd = TabStory:Dropdown({
	Title = "Chapter",
	Values = chapterValues,
	Value = chapterLabel(story.endCh),
	Callback = function(v)
		story.endCh = tonumber(string.match(v, "^(%d+)")) or #STORY_CHAPTERS
		local acts = actsForChapter(STORY_CHAPTERS[story.endCh])
		story.endAct = acts[#acts]
		pcall(function() endActDd:Refresh(actValues(story.endCh)) end)
		pcall(function() endActDd:Select("Act " .. story.endAct) end)
		pcall(function() endChDd:Close() end)
		refreshStoryStatus()
	end,
})

endActDd = TabStory:Dropdown({
	Title = "Act",
	Values = actValues(story.endCh),
	Value = "Act " .. story.endAct,
	Callback = function(v)
		story.endAct = tonumber(string.match(v, "(%d+)")) or 1
		pcall(function() endActDd:Close() end)
		refreshStoryStatus()
	end,
})

TabStory:Button({
	Title = "Whole Story (chapter 1 to " .. #STORY_CHAPTERS .. ")",
	Desc = "Sets the start to ch.1 act 1 and the end to the last act.",
	Icon = "list-checks",
	Callback = function()
		story.startCh = 1
		story.startAct = (actsForChapter(STORY_CHAPTERS[1]))[1]
		story.endCh = #STORY_CHAPTERS
		local la = actsForChapter(STORY_CHAPTERS[story.endCh])
		story.endAct = la[#la]
		pcall(function() startChDd:Select(chapterLabel(story.startCh)) end)
		pcall(function() startActDd:Refresh(actValues(story.startCh)) end)
		pcall(function() startActDd:Select("Act " .. story.startAct) end)
		pcall(function() endChDd:Select(chapterLabel(story.endCh)) end)
		pcall(function() endActDd:Refresh(actValues(story.endCh)) end)
		pcall(function() endActDd:Select("Act " .. story.endAct) end)
		refreshStoryStatus()
	end,
})

TabStory:Section({ Title = "Run" })
TabStory:Toggle({
	Title = "Run the Story",
	Desc = "Plays every act in order up to the end, then stops.",
	Icon = "power",
	Value = story.enabled == true, -- restored run shows as on
	Callback = function(on)
		if on and story.enabled then return end -- already running (restored): keep its position
		if on then
			story.idx = seqIndexOf(story.startCh, story.startAct)
			story.endIdx = seqIndexOf(story.endCh, story.endAct)
			if not story.idx or not story.endIdx or story.endIdx < story.idx then
				story.enabled = false
				running = false
				notify("Story", "Invalid start / end.", 4, "alert-triangle")
				return
			end
			story.enabled = true
			story.fails, story.cycles, story.grindLeft, story.resumeIdx, story.stuck = 0, 0, nil, nil, false
			sel.Gamemode = "Story"
			running = true
			notify("Story", ("Story started (%d acts).") :format(story.endIdx - story.idx + 1), 3, LOGO)
			setStatus("Story started.")
		else
			story.enabled = false
			running = false
			setStatus("Story stopped.")
		end
	end,
})

TabStory:Toggle({
	Title = "Farm the end act forever",
	Desc = "Once the end act is won, replays it forever.",
	Icon = "repeat",
	Value = story.farm == true,
	Callback = function(on)
		story.farm = on
		saveLoop()
	end,
})

refreshStoryStatus()

----------------------------------------------------------------------
-- Summon tab : auto summon up to 3 wanted units when they are on a banner
----------------------------------------------------------------------
local UnitsInfo = require(RS.Shared.Information.Units)
local BannerInfo = require(RS.Shared.Information.BannerInfo)
local SUMMON_FILE = "AE_AutoPlay_summon.json"
local SUMMON_BANNERS = { "Standard", "Mini" } -- the gem banners
local SUMMON_BATCH = 10
local summonCfg = { enabled = false, onlyWhenStuck = true, budget = 0, spent = 0, wanted = { "", "", "" } } -- no holes: JSON + ipairs
pcall(function()
	if isfile(SUMMON_FILE) then
		for k, v in pairs(HttpService:JSONDecode(readfile(SUMMON_FILE))) do summonCfg[k] = v end
	end
end)
if type(summonCfg.wanted) ~= "table" then summonCfg.wanted = {} end
for i = 1, 3 do summonCfg.wanted[i] = summonCfg.wanted[i] or "" end
local function saveSummon()
	pcall(function() writefile(SUMMON_FILE, HttpService:JSONEncode(summonCfg)) end)
end

-- dropdown values: summonable Legendary+ units, "Display (Asset)"
local WANT_RARITY = { Legendary = true, Mythic = true, Secret = true }
local unitChoices, labelToAsset = { "(none)" }, {}
for asset, u in pairs(UnitsInfo) do
	if type(u) == "table" and u.Type == "Unit" and WANT_RARITY[u.Rarity] and type(u.Summonable) == "table" and next(u.Summonable) then
		local label = ("%s (%s)"):format(u.DisplayName or asset, asset)
		unitChoices[#unitChoices + 1] = label
		labelToAsset[label] = asset
	end
end
table.sort(unitChoices, function(a, b) return a == "(none)" or (b ~= "(none)" and a < b) end)
local function assetLabel(asset)
	for label, a in pairs(labelToAsset) do if a == asset then return label end end
	return "(none)"
end

local function gems()
	local pd = pk(Dependencies.PlayerData)
	return pd and pd.ItemData and pd.ItemData.Gem and pd.ItemData.Gem.Amount or 0
end
local function ownedCount(asset)
	local pd, n = pk(Dependencies.PlayerData), 0
	for _, u in pairs(pd and pd.UnitData or {}) do if u.Asset == asset then n += 1 end end
	return n
end
-- first wanted unit (in priority order) that we don't own and that sits on a gem banner now
local function findTarget()
	local bd = pk(Dependencies.BannerData)
	for i = 1, 3 do
		local asset = summonCfg.wanted[i]
		if type(asset) == "string" and asset ~= "" and ownedCount(asset) == 0 then
			for _, banner in ipairs(SUMMON_BANNERS) do
				local pool = bd and bd[banner] and bd[banner].CurrentPool
				for _, list in pairs(pool or {}) do
					for _, e in ipairs(list) do
						if e.Asset == asset then return asset, banner end
					end
				end
			end
		end
	end
end

-- walk (not teleport) to the summon area, like a player would
local function walkToSummon()
	local char = LP.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if not hum or not root then return false end
	local best, bestD
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("BasePart") and string.find(string.lower(d.Name), "summon") then
			local dist = (d.Position - root.Position).Magnitude
			if not bestD or dist < bestD then best, bestD = d, dist end
		end
	end
	if not best then return false end
	if bestD < 12 then return true end
	local goal = best.Position
	local ok, path = pcall(function()
		local p = game:GetService("PathfindingService"):CreatePath({ AgentRadius = 2, AgentCanJump = true })
		p:ComputeAsync(root.Position, goal)
		return p
	end)
	local points = (ok and path.Status == Enum.PathStatus.Success) and path:GetWaypoints() or { { Position = goal } }
	for _, wp in ipairs(points) do
		if not STATE.alive() or inGame() then return false end
		if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
		hum:MoveTo(wp.Position)
		local t0 = os.clock()
		while (root.Position - wp.Position).Magnitude > 4 and os.clock() - t0 < 6 do task.wait(0.1) end
	end
	return (root.Position - goal).Magnitude < 15
end

local summonBusy, summonRetryAt = false, 0
trySummon = function()
	if summonBusy then return true end
	if not summonCfg.enabled or inGame() or os.clock() < summonRetryAt then return false end
	if summonCfg.onlyWhenStuck and not story.stuck then return false end
	local asset, banner = findTarget()
	if not asset then return false end
	local bi = BannerInfo.Banners[banner]
	local cost = bi and bi.Cost or 50
	local left = math.min(summonCfg.budget - summonCfg.spent, gems())
	if left < cost then return false end
	summonBusy = true
	task.spawn(function()
		pcall(function()
			notify("Summon", ("%s is on the %s banner: summoning"):format(asset, banner), 5, "sparkles")
			walkToSummon()
			task.wait(1 + math.random())
			while STATE.alive() and summonCfg.enabled and not inGame() and ownedCount(asset) == 0 do
				left = math.min(summonCfg.budget - summonCfg.spent, gems())
				local n = math.min(SUMMON_BATCH, math.floor(left / cost))
				if n < 1 then break end
				-- reserve BEFORE rolling: a late debit or a rejoin can never push us past the budget
				local reserved = n * cost
				summonCfg.spent += reserved
				saveSummon()
				local before = gems()
				task.spawn(function() pcall(Actions.Summon, banner, n) end) -- never let it block the loop
				local t0 = os.clock()
				while STATE.alive() and gems() == before and os.clock() - t0 < 15 do task.wait(0.25) end
				local paid = math.max(0, before - gems())
				if paid == 0 then break end -- refused or very late: keep the reservation (count high, never low)
				if paid > reserved then -- real price was higher than BannerInfo says
					summonCfg.spent += paid - reserved
					cost = math.max(cost, math.ceil(paid / n))
					saveSummon()
				end
				task.wait(3 + math.random() * 2) -- results animation
			end
			local got = ownedCount(asset) > 0
			notify("Summon", got and ("%s obtained!"):format(asset) or ("No %s (spent %d / %d gems)"):format(asset, summonCfg.spent, summonCfg.budget), 8, got and "trophy" or "x")
		end)
		summonRetryAt = os.clock() + 60 -- one session per minute at most, success or not (no walk/notify spam)
		summonBusy = false
	end)
	return true
end

local summonStatus = TabSummon:Paragraph({
	Title = "Auto Summon",
	Desc = "Rolls when a wanted unit is on the banner (within your budget).",
	Icon = "sparkles",
})
for i = 1, 3 do
	local dd
	dd = TabSummon:Dropdown({
		Title = ("Priority %d"):format(i),
		Values = unitChoices,
		Value = assetLabel(summonCfg.wanted[i]),
		Callback = function(v)
			summonCfg.wanted[i] = labelToAsset[v] or ""
			saveSummon()
			pcall(function() dd:Close() end)
		end,
	})
end
TabSummon:Slider({
	Title = "Max gems to spend",
	Value = { Min = 0, Max = 20000, Default = summonCfg.budget },
	Step = 50,
	Callback = function(v) summonCfg.budget = v; saveSummon() end,
})
TabSummon:Toggle({
	Title = "Only when the Story is stuck",
	Desc = "Only summons when the Story gives up because the team is too weak.",
	Value = summonCfg.onlyWhenStuck,
	Callback = function(on) summonCfg.onlyWhenStuck = on; saveSummon() end,
})
TabSummon:Button({
	Title = "Reset the counter",
	Desc = "The budget starts again from 0 gems spent.",
	Icon = "rotate-ccw",
	Callback = function() summonCfg.spent = 0; saveSummon() end,
})
TabSummon:Toggle({
	Title = "Enable auto Summon",
	Icon = "power",
	Value = summonCfg.enabled,
	Callback = function(on) summonCfg.enabled = on; saveSummon() end,
})
task.spawn(function()
	while STATE.alive() do
		if not running then pcall(trySummon) end -- the loop calls it itself in the lobby
		pcall(function()
			local a, b = findTarget()
			summonStatus:SetDesc(("Gems %d  |  spent %d / %d  |  %s"):format(gems(), summonCfg.spent, summonCfg.budget,
				a and (a .. " on " .. b) or "no wanted unit on the banners"))
		end)
		task.wait(5)
	end
end)

----------------------------------------------------------------------
-- Challenges tab
----------------------------------------------------------------------
local chStatus = TabChallenge:Paragraph({
	Title = "Challenges",
	Desc = "…",
	Icon = "swords",
})
-- Daily / Weekly / Regular (+ #1-#3) check boxes, shown here and in Tasks > Challenges, kept in sync
STATE.chToggles, STATE.regularSubs = {}, {}
function STATE.showRegular()
	for _, e in ipairs(STATE.regularSubs) do pcall(function() e.ElementFrame.Visible = chCfg.types.Regular ~= false end) end
end
function STATE.challengeChecks(S)
	local function add(key, title, get, set, desc)
		local list = STATE.chToggles[key] or {}
		STATE.chToggles[key] = list
		local el
		el = S:Toggle({ Title = title, Desc = desc, Value = get(), Callback = function(on)
			if on == get() then return end
			set(on)
			saveChallenge()
			for _, o in ipairs(list) do if o ~= el then pcall(function() o:Set(on) end) end end
			if key == "Regular" then STATE.showRegular() end
		end })
		list[#list + 1] = el
		return el
	end
	for _, cType in ipairs(CHALLENGE_TYPES) do
		add(cType, cType, function() return chCfg.types[cType] ~= false end, function(on) chCfg.types[cType] = on end,
			cType == "Regular" and "New ones every 30 min: choose which below." or nil)
	end
	for i = 1, 3 do
		STATE.regularSubs[#STATE.regularSubs + 1] = add("R" .. i, ("   Regular #%d"):format(i),
			function() return chCfg.regular[tostring(i)] ~= false end, function(on) chCfg.regular[tostring(i)] = on end)
	end
	STATE.showRegular()
end
chToggle = TabChallenge:Toggle({
	Title = "Play challenges (without the Task Farm)",
	Desc = "Plays the ones ticked below, then goes back to the Story. With the Task Farm: Tasks > Challenges.",
	Icon = "power",
	Value = chCfg.enabled,
	Callback = function(on)
		chCfg.enabled = on
		saveChallenge()
		if on and not running then
			chOnly, running = true, true
		elseif not on and chOnly and not eclCfg.enabled then
			chOnly, running = false, false
		end
	end,
})
do -- Sprite farm tab (runs inside the Task Farm; its team/preset box is added with the Tasks tab)
	local para = TabSprite:Paragraph({ Title = "Sprite farm", Desc = "…", Icon = "sparkles" })
	taskFarm.spriteToggle = TabSprite:Toggle({
		Title = "Farm sprites (colours to 50, Rainbow to 25)",
		Desc = "Done first (before the main farm and the rift) when the Task Farm runs: Gem farm until 125 Grey, then crafts random sprites in the lobby (5 Grey a colour, 30 a Rainbow). Turns itself off when all are full.",
		Value = taskFarm.sprite == true,
		Callback = function(on) taskFarm.sprite = on taskFarm.save() end,
	})
	task.spawn(function()
		while true do
			pcall(function()
				local t = { ("Grey: %d / 125"):format(soulCount("SpriteGrey")) }
				for _, c in ipairs({ "Red", "Blue", "Green", "Purple", "Yellow", "Pink", "Rainbow" }) do
					t[#t + 1] = ("%s: %d / %d"):format(c, soulCount("Sprite" .. c), c == "Rainbow" and 25 or 50)
				end
				para:SetDesc(table.concat(t, "\n"))
			end)
			task.wait(5)
		end
	end)
end
TabChallenge:Section({ Title = "Which challenges", Icon = "list-checks" })
STATE.challengeChecks(TabChallenge)
TabChallenge:Button({
	Title = "Retry skipped challenges",
	Desc = ("A challenge lost %d times is skipped until its reset."):format(CHALLENGE_MAX_FAILS),
	Icon = "rotate-ccw",
	Callback = function() chCfg.fails = {}; saveChallenge() end,
})
task.spawn(function()
	while STATE.alive() do
		pcall(function()
			local cd = pk(Dependencies.ChallengeData) or {}
			local pd = pk(Dependencies.PlayerData) or {}
			local hist = pd.ChallengeData or {}
			local lines = {}
			for _, cType in ipairs(CHALLENGE_TYPES) do
				for idx, c in pairs(cd[cType] or {}) do
					local ok, avail, why = pcall(function()
						return ChallengeInfo:IsChallengeAvailable((hist.ClearHistory or {})[cType] or {},
							(hist.DailyClearHistory or {})[cType] or {}, cType, tonumber(idx), serverNow())
					end)
					local skipped = (chCfg.fails[failKey(cType, idx)] or 0) >= CHALLENGE_MAX_FAILS
					local off = chCfg.types[cType] == false or (cType == "Regular" and chCfg.regular[tostring(idx)] == false)
					local state = off and "not ticked" or skipped and "skipped (lost twice)" or (ok and avail and "to do")
						or (why == "DailyLimit" and "daily limit") or "done"
					local okN, mapName = pcall(function() return Maps:GetMapDisplayName(c.MapName) end)
					lines[#lines + 1] = ("%s #%s  •  %s %s  →  %s"):format(cType, tostring(idx), okN and mapName or tostring(c.MapName), tostring(c.ActName), state)
				end
			end
			chStatus:SetDesc(#lines > 0 and table.concat(lines, "\n") or "No challenge data (go through the lobby once).")
		end)
		task.wait(10)
	end
end)

----------------------------------------------------------------------
-- Eclipse tab (Griffith quest)
----------------------------------------------------------------------
local eclStatus = TabEclipse:Paragraph({
	Title = "Eclipse Infinite (Griffith quest)",
	Desc = "150 souls → Broken Falcon NPC (Crimson Shore).",
	Icon = "sun",
})
eclToggle = TabEclipse:Toggle({
	Title = "Farm souls",
	Desc = "Loops the eclipsed map until the goal.",
	Icon = "power",
	Value = eclCfg.enabled,
	Callback = function(on)
		if on == eclCfg.enabled then return end -- creation callback
		eclCfg.enabled = on
		eclCfg.fails = 0
		eclSkipMap = nil
		saveEclipse()
		if on and not running then
			chOnly, running = true, true
		elseif not on and chOnly and not chCfg.enabled then
			chOnly, running = false, false
		end
	end,
})
TabEclipse:Section({ Title = "Settings" })
TabEclipse:Dropdown({
	Title = "Souls to farm",
	Desc = "Redemption → Silver Falcon (buff)  •  Sacrifice → 5th God Hand (DPS)  •  Right card: always the rightmost card",
	Values = { "Redemption", "Sacrifice", "Right card" },
	Value = eclCfg.side,
	Callback = function(v) eclCfg.side = v; saveEclipse() end,
})
TabEclipse:Toggle({
	Title = "Pick cards automatically",
	Desc = "Your meter's card unless too dangerous, else a neutral buff.",
	Value = eclCfg.autoCards ~= false,
	Callback = function(on) eclCfg.autoCards = on; saveEclipse() end,
})
TabEclipse:Section({ Title = "Shiny Falcon hunt", Icon = "sparkles" })
local falconPara = TabEclipse:Paragraph({ Title = "Shiny Falcon hunt", Desc = "…", Icon = "sparkles" })
TabEclipse:Dropdown({
	Title = "Trade the 150 souls for",
	Desc = "Redemption → Silver Falcon item  •  Sacrifice → Femto item",
	Values = { "Redemption", "Sacrifice" },
	Value = eclCfg.falconItem,
	Callback = function(v) eclCfg.falconItem = v; saveEclipse() end,
})
do -- team of the hunt = the ShinyFalcon task's team (same setting as in the Tasks tab)
	local function teams()
		local pd, out = pk(Dependencies.PlayerData), {}
		for _, e in ipairs(taskFarm.entries(type(pd) == "table" and pd.TeamData or {}, "Team")) do out[#out + 1] = e.label end
		return out
	end
	local dd
	dd = TabEclipse:Dropdown({
		Title = "Team",
		Values = teams(),
		Value = taskFarm.tasks.ShinyFalcon.team,
		Callback = function(v)
			taskFarm.tasks.ShinyFalcon.team = v
			taskFarm.loadedTeam = nil
			taskFarm.save()
			pcall(function() dd:Close() end)
		end,
	})
	table.insert(STATE.refreshLists, function()
		dd:Refresh(teams())
		if taskFarm.tasks.ShinyFalcon.team then dd:Select(taskFarm.tasks.ShinyFalcon.team) end
	end)
	local function presets()
		local pd, out = pk(Dependencies.PlayerData), {}
		local list = type(pd) == "table" and pd.AutoPlayData and pd.AutoPlayData.Presets or {}
		for _, e in ipairs(taskFarm.entries(list, "Preset")) do out[#out + 1] = e.label end
		return out
	end
	local pdd
	pdd = TabEclipse:Dropdown({
		Title = "Auto Play preset",
		Values = presets(),
		Value = taskFarm.tasks.ShinyFalcon.preset,
		Callback = function(v)
			taskFarm.tasks.ShinyFalcon.preset = v
			taskFarm.save()
			pcall(function() pdd:Close() end)
		end,
	})
	table.insert(STATE.refreshLists, function()
		pdd:Refresh(presets())
		if taskFarm.tasks.ShinyFalcon.preset then pdd:Select(taskFarm.tasks.ShinyFalcon.preset) end
	end)
end
TabEclipse:Button({
	Title = "Start the hunt",
	Desc = "Task Farm with Shiny Falcon as main farm (team/preset: Tasks tab). Stops on a Shiny.",
	Icon = "play",
	Callback = function()
		taskFarm.main, taskFarm.rotate = "ShinyFalcon", false
		story.enabled = false
		taskFarm.enabled, running = true, true
		taskFarm.loadedTeam = nil
		taskFarm.save()
		saveLoop()
		pcall(function() taskFarm.toggle:Set(true) end)
		notify("Shiny Falcon", "Hunt started.", 4, "play")
	end,
})
task.spawn(function()
	while STATE.alive() do
		pcall(function()
			local f = newestFalcon()
			falconPara:SetDesc(("Quest: %s  •  souls %d / %d\nCurrent quest Falcon: %s  •  trades done: %d\nHunt: %s"):format(
				falconQuestActive() and "active" or "done (next one at the NPC)", eclipseSouls(), eclCfg.target,
				f and (f.Shiny and "SHINY" or "not shiny") or "none", eclCfg.falconTrades or 0,
				(taskFarm.enabled and taskFarm.mainNow() == "ShinyFalcon") and "ON" or "OFF"))
		end)
		task.wait(3)
	end
end)
task.spawn(function()
	while STATE.alive() do
		pcall(function()
			local lines = { ("Souls: %d / %d (%s)"):format(eclipseSouls(), eclCfg.target, eclCfg.side) }
			local m = eclipseMap()
			lines[#lines + 1] = "Eclipsed map: " .. (m and (Maps:GetMapDisplayName(m) or m) or "?")
				.. (m and m == eclSkipMap and " (won't start)" or "")
			if inGame() and curGamemode() == "EclipseEvent" then
				local okR, rep = pcall(function() return Nodes.GET_GAME_REPLICA:InvokeSelf() end)
				local d = okR and rep and rep.Data
				if d then
					lines[#lines + 1] = ("In match: wave %s  •  Redemption %s %%  •  Sacrifice %s %%"):format(
						tostring(d.Wave), tostring(d.Redemption or 0), tostring(d.Sacrifice or 0))
				end
			end
			lines[#lines + 1] = ("Losses in a row: %d / %d"):format(eclCfg.fails or 0, ECLIPSE_MAX_FAILS)
			eclStatus:SetDesc(table.concat(lines, "\n"))
		end)
		task.wait(3)
	end
end)

----------------------------------------------------------------------
-- Raid tab (Spirit City: Act 1-3 farm, hidden Act 4 + Crumbling Fragment farm)
----------------------------------------------------------------------
local raidStatus = TabRaid:Paragraph({
	Title = "Raid Spirit City",
	Desc = "…",
	Icon = "skull",
})
local function loopStillNeeded() return chCfg.enabled or eclCfg.enabled or raidCfg.act4 or raidCfg.farm end
local FARM_CHOICES = { "Act 1", "Act 2", "Act 3", "Act 1 → 3 (rotation)" }
TabRaid:Section({ Title = "Farm Act 1 to 3" })
farmToggle = TabRaid:Toggle({
	Title = "Farm the raid",
	Desc = ("Replays the chosen act on Hard, after challenges. %d losses in a row → stop."):format(RAID_MAX_FAILS),
	Icon = "repeat",
	Value = raidCfg.farm == true,
	Callback = function(on)
		if on == (raidCfg.farm == true) then return end -- creation callback
		raidCfg.farm = on
		raidCfg.farmFails = 0
		saveRaid()
		if on and not running then
			chOnly, running = true, true
		elseif not on and chOnly and not loopStillNeeded() then
			chOnly, running = false, false
		end
		saveLoop()
	end,
})
-- farm left on (file) but loop state lost/expired after a rejoin or crash: pick the farm back up
if raidCfg.farm and not running then chOnly, running = true, true end
TabRaid:Dropdown({
	Title = "Act",
	Values = FARM_CHOICES,
	Value = FARM_CHOICES[raidCfg.farmAct == 0 and 4 or raidCfg.farmAct],
	Callback = function(v)
		raidCfg.farmAct = v == FARM_CHOICES[4] and 0 or tonumber(v:match("%d"))
		raidCfg.farmCur = 1
		saveRaid()
	end,
})
TabRaid:Paragraph({
	Title = "Drops",
	Desc = "Act 1: Ichigo / Kenpachi equipment 5% each (pity 20)\nAct 2: Ichigo 5% (pity 20)\nAct 3: Kenpachi 1% (pity 35)\nAll: 125 gems, Raid + Spirit City tokens (10 / 15 / 20)",
	Icon = "gift",
})
TabRaid:Section({ Title = "Act 4 (hidden): fragments" })
fragToggle = TabRaid:Toggle({
	Title = "Farm fragments",
	Desc = "Story up to Hollow Desert Act 3, then replays it (1 fragment per win).",
	Icon = "gem",
	Value = raidCfg.fragFarm == true,
	Callback = function(on)
		if on == (raidCfg.fragFarm == true) then return end -- creation callback
		raidCfg.fragFarm = on
		saveRaid()
		if on then
			story.idx = math.min(firstUnclearedIdx(), FRAG_IDX)
			story.endIdx = FRAG_IDX
			story.enabled = true
			story.fails, story.cycles, story.grindLeft, story.resumeIdx, story.stuck = 0, 0, nil, nil, false
			sel.Gamemode = "Story"
			chOnly, running = false, true
			local t = STORY_SEQ[story.idx]
			notify("Raid", ("Fragment farm: Story from ch.%d act %d."):format(t.ch, t.act), 4, "gem")
		else
			if story.endIdx == FRAG_IDX then story.enabled = false end
			if loopStillNeeded() then chOnly = true else running = false end
		end
		saveLoop()
	end,
})
raidToggle = TabRaid:Toggle({
	Title = "Play Act 4 as soon as I have a fragment",
	Desc = ("Priority after challenges. %d losses in a row → stop."):format(RAID_MAX_FAILS),
	Icon = "swords",
	Value = raidCfg.act4 == true,
	Callback = function(on)
		if on == (raidCfg.act4 == true) then return end
		raidCfg.act4 = on
		raidCfg.fails = 0
		saveRaid()
		if on and not running then
			chOnly, running = true, true
		elseif not on and chOnly and not loopStillNeeded() then
			chOnly, running = false, false
		end
	end,
})
task.spawn(function()
	while STATE.alive() do
		pcall(function()
			local lines = {
				("Farm: %s  •  %s  •  losses in a row %d / %d"):format(raidCfg.farm and "ON" or "OFF",
					raidCfg.farmAct == 0 and ("rotation (next: Act %d)"):format(farmActNow()) or ("Act %d"):format(raidCfg.farmAct),
					raidCfg.farmFails or 0, RAID_MAX_FAILS),
				("Wins: Act 1 = %d  •  Act 2 = %d  •  Act 3 = %d"):format(raidClears(1), raidClears(2), raidClears(3)),
				("Fragments : %d"):format(fragments()),
			}
			local cur = story.enabled and STORY_SEQ[story.idx or 0]
			if raidCfg.fragFarm then
				lines[#lines + 1] = cur and ("Farm: Story ch.%d %s act %d (target ch.9 act 3)"):format(cur.ch, cur.map, cur.act)
					or "Farm: paused (Story stopped)"
			end
			lines[#lines + 1] = ("Act 4: %s  •  losses in a row %d / %d"):format(raidCfg.act4 and "ON" or "OFF", raidCfg.fails or 0, RAID_MAX_FAILS)
			raidStatus:SetDesc(table.concat(lines, "\n"))
		end)
		task.wait(3)
	end
end)

----------------------------------------------------------------------
-- Discord webhook: one embed per finished match (victory/defeat, time, damage, rewards)
----------------------------------------------------------------------
local hookCfg -- read by the Accueil summary
do -- scoped: the main chunk is near Luau's 200-locals limit
local Maps = Maps or require(RS.Shared.Information.Maps)
local WEBHOOK_FILE = "AE_AutoPlay_webhook.json"
local HOOK_SECTIONS = { -- key, label: what the player can show/hide in the embed
	{ "player", "Player (name + level)" },
	{ "stats", "Stats (wave, time, damage, kills)" },
	{ "currency", "Currencies (gems, XP, gold)" },
	{ "rewards", "Rewards (items, rerolls…)" },
	{ "units", "Hotbar units (level + XP gained)" },
	{ "playerlvl", "Player level + XP gained" },
}
hookCfg = { url = "", enabled = false, defeats = true, show = {} }
pcall(function()
	if isfile(WEBHOOK_FILE) then
		for k, v in pairs(HttpService:JSONDecode(readfile(WEBHOOK_FILE))) do hookCfg[k] = v end
	end
end)
if type(hookCfg.show) ~= "table" then hookCfg.show = {} end
for _, s in ipairs(HOOK_SECTIONS) do
	if hookCfg.show[s[1]] == nil then hookCfg.show[s[1]] = true end
end
local function saveHook()
	pcall(function() writefile(WEBHOOK_FILE, HttpService:JSONEncode(hookCfg)) end)
end
-- only real Discord webhooks: never post game data to an arbitrary URL
local function validHookUrl(u)
	return type(u) == "string"
		and (u:match("^https://discord%.com/api/webhooks/%d+/[%w_%-]+$")
			or u:match("^https://%a*%.?discord%.com/api/webhooks/%d+/[%w_%-]+$")
			or u:match("^https://discordapp%.com/api/webhooks/%d+/[%w_%-]+$")) ~= nil
end
assert(validHookUrl("https://discord.com/api/webhooks/123/abc_DEF-9") and not validHookUrl("https://evil.com/api/webhooks/1/a"), "webhook url self-check")

local UNIT_MAX_LEVEL = require(RS.Shared.Information.UnitLevelInfo).MaxLevel or 50
local PLAYER_MAX_LEVEL = require(RS.Shared.Information.PlayerLevelInfo).MaxLevel or 1000
local function fmtNum(n)
	n = tonumber(n) or 0
	for _, s in ipairs({ { 1e9, "B" }, { 1e6, "M" }, { 1e3, "K" } }) do
		if n >= s[1] then return ("%.2f%s"):format(n / s[1], s[2]) end
	end
	return tostring(math.floor(n))
end
local function fmtTime(s)
	s = math.floor(tonumber(s) or 0)
	return ("%02d:%02d"):format(s // 60, s % 60)
end

-- wave isn't in GameResults: sample it during the match (GET_GAME_REPLICA hangs in the lobby -> inGame() guard)
local hookWave, hookMaxWave, hookHp
task.spawn(function()
	while STATE.alive() do
		if inGame() then
			pcall(function()
				local d = Nodes.GET_GAME_REPLICA:InvokeSelf().Data
				hookWave, hookMaxWave, hookHp, STATE.hookGT = d.Wave, d.MaxWave, d.BaseHealth, tonumber(d.GameTime)
			end)
		end
		task.wait(2)
	end
end)

local function buildEmbed(res)
	local pd = pk(Dependencies.PlayerData) or {}
	local items = pd.ItemData or {}
	local win = res.Victory == true
	local gained, first = {}, {}
	for _, r in pairs(res.Rewards or {}) do
		local a, n = r.Asset or (r.Data and r.Data.Asset), tonumber(r.Amount) or 0
		if a then
			gained[a] = (gained[a] or 0) + n
			if r.FirstTimeReward then first[a] = (first[a] or 0) + n end
		end
	end
	local rewardLines = {}
	for a, n in pairs(gained) do
		if a ~= "Gem" and a ~= "Gold" and a ~= "PlayerEXP" and a ~= "UnitEXP" then
			rewardLines[#rewardLines + 1] = ("%s +%s%s"):format(a, fmtNum(n), first[a] and " ★" or "")
		end
	end
	table.sort(rewardLines)
	local okName, mapName = pcall(function() return Maps:GetMapDisplayName(res.MapName) end)
	-- hotbar units in slot order: "Traitor — Lvl 47 (+500 XP)" / "LvL max"
	local unitGain = {}
	for _, u in pairs(res.GainedUnitExp or {}) do
		if u.UnitID then unitGain[u.UnitID] = (unitGain[u.UnitID] or 0) + (tonumber(u.EXP) or 0) end
	end
	local unitLines = {}
	for slot = 1, 6 do
		local id = (pd.HotbarData or {})[tostring(slot)] or (pd.HotbarData or {})[slot]
		local u = id and (pd.UnitData or {})[id]
		if u then
			local info = UnitsInfo[u.Asset]
			local name = info and info.DisplayName or u.Asset
			local lvl = tonumber(u.Level) or 0
			local lvlTxt = lvl >= UNIT_MAX_LEVEL and "LvL max" or ("Lvl " .. lvl)
			unitLines[#unitLines + 1] = ("%s — %s (+%s XP)"):format(name, lvlTxt, fmtNum(unitGain[id] or 0))
		end
	end
	local plvl = tonumber(pd.Level) or 0
	local function inl(name, value) return { name = name, value = tostring(value), inline = true } end
	local show, fields = hookCfg.show, {}
	local function add(f) fields[#fields + 1] = f end
	if show.player then add({ name = "Player", value = ("%s (level %s)"):format(LP.DisplayName, tostring(pd.Level or "?")) }) end
	if show.stats then
		local w = res.Wave or hookWave
		add(inl("Wave", w and (hookMaxWave and (w .. "/" .. hookMaxWave) or w) or "?"))
		add(inl("Time", fmtTime(res.TotalTime)))
		add(inl("Damage", fmtNum(res.TotalDamage)))
		add(inl("Kills", fmtNum(res.TotalKills)))
	end
	if show.currency then
		add(inl("Gems", ("%s  (+%s)"):format(fmtNum(items.Gem and items.Gem.Amount), fmtNum(gained.Gem))))
		add(inl("XP", ("%s  (+%s)"):format(fmtNum(pd.Exp), fmtNum(gained.PlayerEXP))))
		add(inl("Gold", ("+%s"):format(fmtNum(gained.Gold))))
	end
	if show.playerlvl then
		add({ name = "Player level", value = ("%s (+%s XP)"):format(plvl >= PLAYER_MAX_LEVEL and "LvL max" or ("Lvl " .. plvl), fmtNum(gained.PlayerEXP)) })
	end
	if show.units and #unitLines > 0 then add({ name = "Units", value = table.concat(unitLines, "\n") }) end
	if show.rewards then add({ name = "Rewards", value = #rewardLines > 0 and table.concat(rewardLines, "\n") or "none" }) end
	return {
		title = win and "Victory" or "Defeat",
		color = win and 0x57F287 or 0xED4245,
		description = ("**%s**  |  %s  |  %s  |  %s"):format(okName and mapName or tostring(res.MapName), tostring(res.ActName), tostring(res.Difficulty), tostring(res.Gamemode)),
		fields = fields,
		-- legend only when a listed reward actually carries a star (gem/gold first-clear bonuses aren't listed)
		footer = { text = "Anime Expedition AutoPlay" .. (show.rewards and table.concat(rewardLines):find("★") and "  •  ★ = first clear" or "") },
		timestamp = DateTime.now():ToIsoDate(),
	}
end

local function postHook(embed, content)
	if not validHookUrl(hookCfg.url) then return false, "invalid webhook URL" end
	local ok, resp = pcall(request, {
		Url = hookCfg.url,
		Method = "POST",
		Headers = { ["Content-Type"] = "application/json" },
		Body = HttpService:JSONEncode({ username = "AE AutoPlay", content = content, embeds = { embed },
			allowed_mentions = content and { parse = { "everyone" } } or nil }),
	})
	if not ok then return false, tostring(resp) end
	local code = type(resp) == "table" and resp.StatusCode
	return code == 200 or code == 204, code and ("HTTP " .. code) or tostring(resp)
end

-- any new Shiny unit -> @everyone (player's rule). shinyAt = newest ObtainedAt already announced,
-- saved in the webhook file so a drop just before a rejoin is still announced once.
task.spawn(function()
	while STATE.alive() do
		pcall(function()
			local pd = pk(Dependencies.PlayerData)
			if type(pd) ~= "table" or type(pd.UnitData) ~= "table" then return end
			if not hookCfg.shinyAt then hookCfg.shinyAt = serverNow() saveHook() return end -- first run: old shinies don't count
			local newest = hookCfg.shinyAt
			for _, u in pairs(pd.UnitData) do
				local at = type(u) == "table" and u.Shiny and tonumber(u.ObtainedAt) or 0
				if at > hookCfg.shinyAt then
					newest = math.max(newest, at)
					if hookCfg.enabled then
						task.spawn(function()
							local sent, why = postHook({ title = "✨ SHINY " .. tostring(u.Asset) .. " ✨", color = 0xFFD700,
								footer = { text = "Anime Expedition AutoPlay" }, timestamp = DateTime.now():ToIsoDate() },
								"@everyone Shiny " .. tostring(u.Asset) .. " dropped!")
							if not sent then warn("[AE-HOOK] shiny post failed: " .. tostring(why)) end
						end)
					end
				end
			end
			if newest > hookCfg.shinyAt then hookCfg.shinyAt = newest saveHook() end
		end)
		task.wait(2)
	end
end)

-- Task Farm session (Discord /resume): every finished run since the Task Farm was started, in a file (survives rejoins)
task.spawn(function()
	local FILE = "AE_AutoPlay_session.json"
	local okI, ItemsInfo = pcall(require, RS.Shared.Information.Items)
	local function load()
		local ok, t = pcall(function() return HttpService:JSONDecode(readfile(FILE)) end)
		return ok and type(t) == "table" and t or nil
	end
	local function save()
		STATE.sessionVer = (STATE.sessionVer or 0) + 1
		pcall(writefile, FILE, HttpService:JSONEncode(STATE.session))
	end
	function STATE.sessionReset()
		local pd = pk(Dependencies.PlayerData) or {}
		STATE.session = { start = os.time(), runs = 0, wins = 0, losses = 0, modes = {}, items = {}, level0 = tonumber(pd.Level) }
		save()
	end
	function STATE.sessionAdd(res)
		local se = STATE.session
		if not se or not taskFarm.enabled then return end
		se.runs += 1
		if res.Victory == true then se.wins += 1 else se.losses += 1 end
		local gm = tostring(res.Gamemode or "?"):gsub(" %(.*%)$", "")
		se.modes[gm] = (se.modes[gm] or 0) + 1
		for _, r in pairs(res.Rewards or {}) do
			local a, n = r.Asset or (r.Data and r.Data.Asset), tonumber(r.Amount) or 0
			if a and n > 0 then se.items[a] = (se.items[a] or 0) + n end
		end
		save()
	end
	-- what /resume shows: drops with their in-game names and rarity
	function STATE.sessionPayload()
		local se = STATE.session
		if not se then return nil end
		local pd = pk(Dependencies.PlayerData) or {}
		local drops = {}
		for a, n in pairs(se.items) do
			if a ~= "Gem" and a ~= "Gold" and a ~= "PlayerEXP" and a ~= "UnitEXP" then
				local info = okI and ItemsInfo[a]
				drops[#drops + 1] = { n = info and info.DisplayName or a, a = n, r = info and info.Rarity or nil }
			end
		end
		return { start = se.start, runs = se.runs, wins = se.wins, losses = se.losses, modes = se.modes, drops = drops,
			gems = se.items.Gem or 0, gold = se.items.Gold or 0, xp = se.items.PlayerEXP or 0, unitxp = se.items.UnitEXP or 0,
			level0 = se.level0, level = tonumber(pd.Level) }
	end
	STATE.session = load()
	if not STATE.session and taskFarm.enabled then STATE.sessionReset() end
end)

-- one post per result table (same Heartbeat watch as the recorder: with AutoNext a result lives ~0.09 s)
task.spawn(function()
	local posted, lastResAt, prevWave, params, prevHp, bag = nil, 0, nil, nil, nil, nil
	local prevGT -- Boss Rush: a run ends with no result screen, GameTime falling back is the only trace (gates keep it)
	-- item amounts at run start: rewards of a run with no result screen = the difference
	local function snap()
		local pd, t = pk(Dependencies.PlayerData) or {}, {}
		for a, it in pairs(pd.ItemData or {}) do t[a] = tonumber(type(it) == "table" and it.Amount) or 0 end
		t.PlayerEXP = tonumber(pd.Exp) or 0
		return t
	end
	while STATE.alive() do
		local res = getResult()
		if type(res) == "table" and res ~= posted then lastResAt = os.clock() end
		-- the game's AutoRetry replays a finished match with no result screen (rift 16:05, Halloween since 16:17):
		-- the wave falling back from >= 10 is then the only trace -> post it, rewards = item difference
		if inGame() and hookWave ~= prevWave then
			if prevWave and prevWave >= math.min(hookMaxWave or 10, 10) and (hookWave or 0) < prevWave
				and os.clock() - lastResAt > 10 and type(res) ~= "table"
				and not (params and (params.Gamemode == "Expedition" or params.Gamemode == "BossRush")) then -- every node / gate restarts its waves
				local now, rewards = snap(), {}
				for a, n in pairs(now) do
					if bag and n > (bag[a] or 0) then rewards[#rewards + 1] = { Asset = a, Amount = n - (bag[a] or 0) } end
				end
				res = { Victory = (hookMaxWave and prevWave >= hookMaxWave) or (prevHp or 0) > 0, Rewards = rewards,
					MapName = params and params.MapName, ActName = params and params.ActName, Difficulty = params and params.Difficulty,
					Gamemode = (params and params.Gamemode or "?") .. " (no result screen)" }
				res.Wave, lastResAt = prevWave, os.clock()
			end
			if (hookWave or 0) <= 1 and not (params and params.Gamemode == "BossRush") then bag = snap() end
			prevWave = hookWave -- never write hookWave here: setting it back to the max re-fired every sample (17:07 spam)
		end
		local hookGT = STATE.hookGT
		if inGame() and hookGT ~= prevGT and params and params.Gamemode == "BossRush" then
			if prevGT and prevGT > 20 and (hookGT or 0) < prevGT - 15 and os.clock() - lastResAt > 10 and type(res) ~= "table" then
				local now, rewards = snap(), {}
				for a, n in pairs(now) do
					if bag and n > (bag[a] or 0) then rewards[#rewards + 1] = { Asset = a, Amount = n - (bag[a] or 0) } end
				end
				local stuck = STATE.brStuckAt and os.clock() - STATE.brStuckAt < 30
				res = { Victory = not stuck and (prevHp or 0) > 0, Rewards = rewards, MapName = params.MapName,
					Gamemode = "BossRush" .. (stuck and " (stuck, restarted)" or ""), Wave = prevWave }
				lastResAt = os.clock()
			end
			if (hookGT or 99) < 15 and (not bag or (prevGT or 0) >= 15) then bag = snap() end -- items at run start
			prevGT = hookGT
		end
		if hookHp then prevHp = hookHp end
		if inGame() and not params then
			local ms = pk(Dependencies.MapState)
			params = type(ms) == "table" and ms.Parameters or nil
		elseif not inGame() then
			params, prevWave, bag, prevGT = nil, nil, nil, nil
		end
		if type(res) == "table" and res ~= posted then
			posted = res
			pcall(STATE.sessionAdd, res)
			if hookCfg.enabled and (res.Victory == true or hookCfg.defeats) then
				-- a bad field must never kill the watcher for every later match
				local ok, embed = pcall(buildEmbed, res)
				if ok then
					task.spawn(function()
						local sent, why = postHook(embed)
						if not sent then warn("[AE-HOOK] post failed: " .. tostring(why)) end
					end)
				else
					warn("[AE-HOOK] embed failed: " .. tostring(embed))
				end
			end
		end
		game:GetService("RunService").Heartbeat:Wait()
	end
end)

TabWebhook:Paragraph({
	Title = "Match summaries on Discord",
	Desc = "Sends each match's summary to Discord.",
	Icon = "send",
})
TabWebhook:Input({
	Title = "Webhook URL",
	Desc = "Discord: Server Settings > Integrations > Webhooks > Copy URL.",
	Value = hookCfg.url,
	Placeholder = "https://discord.com/api/webhooks/...",
	Callback = function(v)
		v = (v or ""):gsub("^%s+", ""):gsub("%s+$", "")
		if v ~= "" and not validHookUrl(v) then
			notify("Webhook", "That's not a Discord webhook URL.", 4, "alert-triangle")
			return
		end
		hookCfg.url = v
		saveHook()
	end,
})
TabWebhook:Toggle({
	Title = "Send summaries",
	Value = hookCfg.enabled,
	Callback = function(on) hookCfg.enabled = on; saveHook() end,
})
TabWebhook:Toggle({
	Title = "Also send defeats",
	Value = hookCfg.defeats,
	Callback = function(on) hookCfg.defeats = on; saveHook() end,
})
TabWebhook:Section({ Title = "Message content" })
for _, s in ipairs(HOOK_SECTIONS) do
	TabWebhook:Toggle({
		Title = s[2],
		Value = hookCfg.show[s[1]],
		Callback = function(on) hookCfg.show[s[1]] = on; saveHook() end,
	})
end
TabWebhook:Button({
	Title = "Send a test message",
	Icon = "send",
	Callback = function()
		task.spawn(function()
			local ok, why = postHook({
				title = "Test", color = 0x5865F2,
				description = "AE AutoPlay webhook is working.",
				timestamp = DateTime.now():ToIsoDate(),
			})
			notify("Webhook", ok and "Test sent." or ("Failed: " .. tostring(why)), 4, ok and "send" or "x")
		end)
	end,
})
end

----------------------------------------------------------------------
-- Units tab (native auto play config)
----------------------------------------------------------------------
TabUnits:Paragraph({
	Title = "How units are placed",
	Icon = "info",
	Desc = "The game's Auto Play places and upgrades your units (farm first, then DPS). "
		.. "Set up your team, zones and auto-upgrade once in the game's settings; the script uses them.",
})

TabUnits:Button({
	Title = "Open the game's Auto Play settings",
	Desc = "Team, placement zones, auto-upgrade, ranges.",
	Icon = "settings",
	Callback = function() pcall(function() Actions.ToggleMenu("AutoPlaySettings") end) end,
})

do -- scoped: the main chunk is near Luau's 200-locals limit
-- the player's own presets, "3. Name" (index first: names can repeat)
local function presetValues()
	local pd = pk(Dependencies.PlayerData)
	local list = type(pd) == "table" and pd.AutoPlayData and pd.AutoPlayData.Presets or {}
	local out, cur = {}, nil
	for _, e in ipairs(taskFarm.entries(list, "Preset")) do
		out[#out + 1] = ("%d. %s"):format(e.i, e.label)
		if pd.AutoPlayData.SelectedPresetIndex == e.i then cur = out[#out] end
	end
	return out, cur
end
local presetDropdown
local pv, pcur = presetValues()
presetDropdown = TabUnits:Dropdown({
	Title = "Active preset",
	Values = pv,
	Value = pcur,
	Callback = function(v)
		local idx = tonumber(v:match("^(%d+)%.")) or 1
		pcall(function() Actions.SelectAutoPlayPreset(idx) end)
		pcall(function() presetDropdown:Close() end)
	end,
})
table.insert(STATE.refreshLists, function()
	local v, cur = presetValues()
	presetDropdown:Refresh(v)
	if cur then presetDropdown:Select(cur) end
end)

-- Units tab settings (Aizen rule). No upgrade-priority rewriting: the player's presets are left as they are.
local UNITS_FILE = "AE_AutoPlay_units.json"
local unitsCfg = {}
pcall(function()
	if isfile(UNITS_FILE) then
		for k, v in pairs(HttpService:JSONDecode(readfile(UNITS_FILE))) do unitsCfg[k] = v end
	end
end)
-- Aizen passive (Everpresent Deception): while Aizen isn't on the map, the next non-farm unit placed is
-- REPLACED by Aizen, unless it's a Soul (Bleach) unit: then Aizen is placed next to it for free.
-- So until Aizen is down, only let the native auto play place farms and Soul units (not Aizen himself).
local AIZEN_GATE_FILE = "AE_aizen_gate.json" -- slots we turned off: {preset, slots = {slot = original data}}
if unitsCfg.aizenRule == nil then unitsCfg.aizenRule = true end
local function isSoul(info)
	local first = info and info.UpgradeInfo and info.UpgradeInfo[1]
	for _, t in ipairs(first and first.Tags or {}) do
		if t == "BleachCategory" then return true end
	end
	return false
end
local function aizenOnMap()
	for _, u in ipairs(workspace:FindFirstChild("Units") and workspace.Units:GetChildren() or {}) do
		if u.Name:match("^Aizen") then return true end
	end
	return false
end
local function restoreAizenGate()
	if not isfile(AIZEN_GATE_FILE) then return end
	local ok, g = pcall(function() return HttpService:JSONDecode(readfile(AIZEN_GATE_FILE)) end)
	if ok and type(g) == "table" and type(g.slots) == "table" then
		for slot, data in pairs(g.slots) do
			local r = Nodes.AUTO_PLAY_SET_SLOT:Request(g.preset, tonumber(slot), data)
			r:Timeout(5)
			r:Wait()
		end
	end
	pcall(delfile, AIZEN_GATE_FILE)
end
local function applyAizenGate()
	local pd = pk(Dependencies.PlayerData)
	local idx = pk(Shared.SelectedAutoPlayPreset) or 1
	local preset = pd and pd.AutoPlayData and pd.AutoPlayData.Presets[idx]
	if not (preset and preset.Slots and type(pd.HotbarData) == "table") then return end
	local aizenSlot, soulCount, toGate = nil, 0, {}
	for slot = 1, 6 do
		local hb = pd.HotbarData
		local id = hb["slot" .. slot] or hb[slot] or hb[tostring(slot)]
		local u = id and pd.UnitData and pd.UnitData[id]
		local info = u and UnitsInfo[u.Asset]
		if info then
			local ups = info.UpgradeInfo
			local farm = ups and ups[#ups] and (ups[#ups].Farm or 0) > 0
			if u.Asset:match("^Aizen") then
				aizenSlot = slot
				toGate[#toGate + 1] = slot
			elseif isSoul(info) then
				soulCount += 1
			elseif not farm then
				toGate[#toGate + 1] = slot
			end
		end
	end
	if not aizenSlot or soulCount == 0 then return end -- no Aizen, or no Soul unit to pair him with
	local saved = { preset = idx, slots = {} }
	for _, slot in ipairs(toGate) do
		local s = preset.Slots[tostring(slot)] or preset.Slots[slot]
		if s and s.Enabled ~= false then
			saved.slots[tostring(slot)] = s
			local data = table.clone(s)
			data.Enabled = false
			local r = Nodes.AUTO_PLAY_SET_SLOT:Request(idx, slot, data)
			r:Timeout(5)
			r:Wait()
		end
	end
	if next(saved.slots) then
		writefile(AIZEN_GATE_FILE, HttpService:JSONEncode(saved))
		notify("Aizen", "Aizen not placed yet: placing a Soul unit first (Aizen comes free next to it).", 5, "sparkles")
	end
end
task.spawn(function()
	local gatedThisMatch, gatedAt = false, 0
	while STATE.alive() do
		pcall(function()
			if not inGame() then
				gatedThisMatch = false
				restoreAizenGate() -- left over from a crash / previous match
			elseif aizenOnMap() then
				if isfile(AIZEN_GATE_FILE) then
					restoreAizenGate()
					notify("Aizen", "Aizen is placed: all units are active again.", 4, "check")
				end
				gatedThisMatch = true
			elseif isfile(AIZEN_GATE_FILE) and os.clock() - gatedAt > 90 then
				-- no Soul unit placed in time (too expensive?): don't starve the match
				restoreAizenGate()
				notify("Aizen", "No Soul unit placed in 90 s: back to normal placement.", 5, "alert-triangle")
			elseif unitsCfg.aizenRule and not taskFarm.enabled and not gatedThisMatch and not isfile(AIZEN_GATE_FILE) then
				gatedThisMatch, gatedAt = true, os.clock()
				applyAizenGate()
			end
		end)
		task.wait(1)
	end
end)

TabUnits:Toggle({
	Title = "Aizen rule: place a Soul unit first",
	Desc = "Aizen's passive: until he's placed, the next unit is replaced by him, except a Soul (Bleach) unit: he's then placed free next to it. The script only lets farms + Soul units be placed until Aizen is on the map.",
	Icon = "sparkles",
	Value = unitsCfg.aizenRule == true,
	Callback = function(on)
		unitsCfg.aizenRule = on
		pcall(function() writefile(UNITS_FILE, HttpService:JSONEncode(unitsCfg)) end)
		if not on then task.spawn(pcall, restoreAizenGate) end
	end,
})

TabUnits:Toggle({
	Title = "Game's Auto Play (current match)",
	Desc = "Turns the game's Auto Play on/off for this match.",
	Value = autoplayOn(),
	Callback = function(on) pcall(function() Actions.SetAutoPlayEnabled(on) end) end,
})
end


----------------------------------------------------------------------
-- Manual tab (handy, no loop needed)
----------------------------------------------------------------------
TabManual:Section({ Title = "Manual actions" })
TabManual:Button({
	Title = "Launch the chosen mode (once)",
	Icon = "rocket",
	Callback = function()
		local qd = buildQueueData()
		launchQueue(qd)
		notify("Launch", ("%s / %s (%s)"):format(qd.Gamemode, qd.MapName, sel.Launch), 3, "rocket")
	end,
})
TabManual:Button({
	Title = "Replay the act",
	Icon = "rotate-ccw",
	Callback = function() pcall(function() Actions.GameRestart(true) end) end,
})
TabManual:Button({
	Title = "Next act",
	Icon = "chevron-right",
	Callback = function() pcall(function() Actions.GameNext() end) end,
})
TabManual:Button({
	Title = "Back to lobby (stops everything)",
	Icon = "home",
	Callback = function()
		running = false
		story.enabled = false -- a manual stop must not resume the Story on the next rejoin
		saveLoop()
		returnToLobby()
	end,
})

----------------------------------------------------------------------
-- Settings tab
----------------------------------------------------------------------
TabSettings:Keybind({
	Title = "Menu key",
	Desc = "Shows / hides the menu. Default: Page Down.",
	Value = DEFAULT_TOGGLE_KEY,
	Callback = function(key)
		local kc = key
		if type(key) == "string" then kc = Enum.KeyCode[key] end
		if typeof(kc) == "EnumItem" then
			pcall(function() Window:SetToggleKey(kc) end)
			notify("Settings", "Menu key: " .. kc.Name, 3, LOGO)
		end
	end,
})

TabSettings:Toggle({
	Title = "Turn on the game's Auto Play in matches",
	Desc = "Turns on the game's Auto Play as soon as a match starts.",
	Value = sel.AutoAutoPlay,
	Callback = function(on) sel.AutoAutoPlay = on end,
})

-- Anti-AFK: the game sends idle players to the AFK chamber, Roblox kicks after 20 min idle.
-- shortcut: on by default and not saved (turning it off lasts until the next rejoin)
local antiAfk = true
pcall(function()
	local VU = game:GetService("VirtualUser")
	LP.Idled:Connect(function()
		if antiAfk then pcall(function() VU:CaptureController() VU:ClickButton2(Vector2.new()) end) end
	end)
end)
task.spawn(function()
	while task.wait(300) do
		if antiAfk then
			pcall(function()
				local hum = LP.Character and LP.Character:FindFirstChildOfClass("Humanoid")
				if hum then hum.Jump = true end
				local VIM = game:GetService("VirtualInputManager")
				VIM:SendKeyEvent(true, Enum.KeyCode.Space, false, game)
				task.wait(0.1)
				VIM:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
			end)
			pcall(function() local VU = game:GetService("VirtualUser") VU:CaptureController() VU:ClickButton2(Vector2.new()) end)
		end
	end
end)
TabSettings:Toggle({
	Title = "Anti-AFK",
	Desc = "Jumps every 5 min so the game doesn't send you to the AFK chamber.",
	Value = true,
	Callback = function(on) antiAfk = on end,
})

TabSettings:Slider({
	Title = "Notification size",
	Value = { Min = 40, Max = 100, Default = math.floor(NOTIF_SCALE * 100) },
	Step = 5,
	Callback = function(v)
		NOTIF_SCALE = v / 100
		pcall(function()
			local parent = (gethui and gethui()) or game:GetService("CoreGui")
			local ngui = parent:FindFirstChild("WindUI/Notifications")
			local cont = ngui and ngui:FindFirstChildWhichIsA("Frame")
			local s = cont and cont:FindFirstChild("AE_NScale")
			if s then s.Scale = NOTIF_SCALE end
		end)
	end,
})

TabSettings:Slider({
	Title = "Menu size",
	Value = { Min = 60, Max = 140, Default = 100 },
	Step = 5,
	Callback = function(v)
		-- the slider sits inside the window it scales: scaling while dragging moves it under the mouse and the
		-- menu flickered small/big (2026-12-17) -> apply once, when the mouse button is released
		STATE.uiScaleWant = v / 100
		if STATE.uiScaleWaiting then return end
		STATE.uiScaleWaiting = true
		task.spawn(function()
			local UIS = game:GetService("UserInputService")
			repeat task.wait(0.1) until not UIS:IsMouseButtonPressed(Enum.UserInputType.MouseButton1)
			STATE.uiScaleWaiting = false
			pcall(function() Window:SetUIScale(STATE.uiScaleWant) end)
		end)
	end,
})

TabSettings:Button({
	Title = "Default window size",
	Desc = "Back to the original size.",
	Icon = "maximize",
	Callback = function()
		pcall(function() Window:SetSize(DEFAULT_SIZE) end)
		pcall(function()
			if delfile and isfile and isfile(SIZE_FILE) then delfile(SIZE_FILE) end
		end)
		notify("Settings", "Window size reset.", 3, LOGO)
	end,
})

----------------------------------------------------------------------
-- Task Farm tab
----------------------------------------------------------------------
do
	local Tab = SecTask:Tab({ Title = "Tasks", Icon = "list-checks" })
	local st = Tab:Paragraph({ Title = "Status", Desc = "…", Icon = "activity" })
	local function refreshAll() for _, f in ipairs(STATE.refreshLists) do pcall(f) end end
	task.spawn(function() -- once PlayerData has loaded
		for _ = 1, 60 do
			local pd = pk(Dependencies.PlayerData)
			if type(pd) == "table" and pd.TeamData then break end
			task.wait(1)
		end
		refreshAll()
	end)
	local function names(key)
		local pd = pk(Dependencies.PlayerData)
		local list = type(pd) == "table" and (key == "team" and pd.TeamData or pd.AutoPlayData and pd.AutoPlayData.Presets) or {}
		local out = {}
		for _, e in ipairs(taskFarm.entries(list, key == "team" and "Team" or "Preset")) do
			if not table.find(out, e.label) then out[#out + 1] = e.label end
		end
		for _, t in pairs(taskFarm.tasks) do if t[key] and not table.find(out, t[key]) then table.insert(out, t[key]) end end
		return out
	end
	taskFarm.toggle = Tab:Toggle({
		Title = "Start the Task Farm",
		Desc = "Main farm in a loop, rift at xx:00.",
		Icon = "power",
		Value = taskFarm.enabled,
		Callback = function(on)
			if on == taskFarm.enabled then return end
			taskFarm.enabled = on
			if on then pcall(STATE.sessionReset) end -- /resume counts from here
			taskFarm.loadedTeam = nil -- reload the team on the first lobby visit
			if on then story.enabled = false end
			running = on
			if not on then taskFarm.setExpUpgrade(false) end
			taskFarm.save()
			saveLoop()
			notify("Task Farm", on and "Started." or "Stopped.", 3, on and "play" or "pause")
		end,
	})
	local FARMS = { "Halloween", "BossRush", "GemFarm", "Expedition", "ShinyFalcon" }
	local Main = Tab:Section({ Title = "Main farm", Icon = "target", Box = true, BoxBorder = true, Opened = true })
	local mainDd
	mainDd = Main:Dropdown({
		Title = "Main farm",
		Values = FARMS,
		Value = taskFarm.main,
		Callback = function(v) taskFarm.main = v taskFarm.save() pcall(function() mainDd:Close() end) end,
	})
	Main:Toggle({
		Title = "Alternate every hour",
		Desc = "One farm per hour, in the order below (rift in between).",
		Value = taskFarm.rotate == true,
		Callback = function(on) taskFarm.rotate = on taskFarm.save() end,
	})
	Main:Dropdown({
		Title = "Farms to alternate",
		Values = FARMS,
		Value = type(taskFarm.rotation) == "table" and taskFarm.rotation or {},
		Multi = true,
		AllowNone = true,
		Callback = function(v)
			local list = {}
			for _, x in ipairs(type(v) == "table" and v or {}) do list[#list + 1] = x end
			taskFarm.rotation = list
			taskFarm.save()
		end,
	})
	-- one collapsed box per task: title only until opened
	local INFO = {
		Halloween = { "Halloween", "ghost" },
		BossRush = { "Boss Rush", "swords", "Plays the macro from Task Farm > Macro: gates, cards, boss abilities, restarts a stuck run." },
		GemFarm = { "Gem farm", "gem", "Kings Tomb Mastery, Act 1 Hard, with the game's Auto Play." },
		Expedition = { "Expedition", "map", "Units on the payload, re-placed after each move, always Continue." },
		Rift = { "Rift", "zap", "xx:00 → xx:15, solo, 2 wins max." },
		Challenge = { "Challenges", "swords", "The ticked ones, as soon as they're available (leaves the farm for them), then back to the farm. Status: Challenges tab." },
		ShinyFalcon = { "Shiny Falcon", "sparkles", "Eclipse (right card) to 150 souls, trade at Broken Falcon, new quest, until a Shiny Falcon. Trade item: Eclipse tab." },
	}
	INFO.Sprite = { "Team & Auto Play", "users" }
	for _, name in ipairs({ "Halloween", "BossRush", "GemFarm", "Expedition", "ShinyFalcon", "Rift", "Challenge", "Sprite" }) do
		local info = INFO[name]
		-- Sprite: its box lives in the Sprite farm tab
		local S = (name == "Sprite" and TabSprite or Tab):Section({ Title = info[1], Icon = info[2], Box = true, BoxBorder = true, Opened = name == "Sprite" })
		if info[3] then S:Paragraph({ Title = info[3] }) end
		if name == "Challenge" then
			S:Toggle({
				Title = "Do challenges as soon as possible",
				Value = taskFarm.challenges == true,
				Callback = function(on) taskFarm.challenges = on taskFarm.save() end,
			})
			STATE.challengeChecks(S)
		end
		if name == "Rift" then
			S:Toggle({
				Title = "Do the rift",
				Value = taskFarm.rift,
				Callback = function(on) taskFarm.rift = on taskFarm.save() end,
			})
		end
		if name == "Expedition" then
			taskFarm.scrapToggle = S:Toggle({
				Title = "Scrap quest (350 Mechanical Scrap)",
				Desc = "Only East Town diff 3 (no rift) until 350, then turns itself off.",
				Value = taskFarm.scrap == true,
				Callback = function(on) taskFarm.scrap = on taskFarm.save() end,
			})
			local MAPS = { "SchoolGroundsExpedition", "FlowerForestExpedition", "DressrosaExpedition", "WestCityExpedition" }
			local mapDd, diffDd
			mapDd = S:Dropdown({
				Title = "Map",
				Values = MAPS,
				Value = taskFarm.tasks.Expedition.map,
				Callback = function(v) taskFarm.tasks.Expedition.map = v taskFarm.save() pcall(function() mapDd:Close() end) end,
			})
			diffDd = S:Dropdown({
				Title = "Difficulty",
				Values = { "1", "2", "3" },
				Value = tostring(taskFarm.tasks.Expedition.diff),
				Callback = function(v) taskFarm.tasks.Expedition.diff = tonumber(v) taskFarm.save() pcall(function() diffDd:Close() end) end,
			})
		end
		for _, key in ipairs((name == "Expedition" or name == "BossRush") and { "team" } or { "team", "preset" }) do
			local dd
			table.insert(STATE.refreshLists, function()
				dd:Refresh(names(key))
				if taskFarm.tasks[name][key] then dd:Select(taskFarm.tasks[name][key]) end
			end)
			dd = S:Dropdown({
				Title = key == "team" and "Team" or "Auto Play preset",
				Values = names(key),
				Value = taskFarm.tasks[name][key],
				Callback = function(v)
					taskFarm.tasks[name][key] = v
					taskFarm.loadedTeam = nil
					taskFarm.save()
					pcall(function() dd:Close() end)
				end,
			})
		end
		if name == "Halloween" or name == "Rift" then
			-- units with 2 traits: which one is active for this task (swapped in the lobby, free)
			local function traitChoices()
				local pd, vals, map = pk(Dependencies.PlayerData) or {}, { "No change" }, {}
				for id, u in pairs(pd.UnitData or {}) do
					if type(u) == "table" and u.Trait and u.SubTrait then
						local info = UnitsInfo[u.Asset]
						local nm = info and info.DisplayName or tostring(u.Asset)
						for _, tr in ipairs({ u.Trait, u.SubTrait }) do
							local label = ("%s: %s"):format(nm, tr)
							vals[#vals + 1], map[label] = label, id .. "|" .. tr
						end
					end
				end
				table.sort(vals, function(a, b) return a == "No change" or (b ~= "No change" and a < b) end)
				return vals, map
			end
			local function labelOf(v, map)
				for l, x in pairs(map) do if x == v then return l end end
				return "No change"
			end
			local vals, map = traitChoices()
			local tdd
			tdd = S:Dropdown({
				Title = "Active trait",
				Desc = "For a unit with 2 traits: the one to use here (swapped in the lobby, free).",
				Values = vals,
				Value = labelOf(taskFarm.tasks[name].trait, map),
				Callback = function(v)
					taskFarm.tasks[name].trait = map[v] -- nil = no change
					taskFarm.save()
					pcall(function() tdd:Close() end)
				end,
			})
			table.insert(STATE.refreshLists, function()
				vals, map = traitChoices()
				tdd:Refresh(vals)
				tdd:Select(labelOf(taskFarm.tasks[name].trait, map))
			end)
		end
		if name == "Halloween" then
			S:Toggle({
				Title = "Auto-forge: Final Boss, then SPA Boost",
				Value = taskFarm.forge,
				Callback = function(on) taskFarm.forge = on taskFarm.save() end,
			})
		end
	end
	-- rarely needed (lists fill themselves once your data has loaded): at the bottom, out of the way
	Tab:Button({ Title = "Refresh teams & presets", Desc = "Only if a team you just made is missing.", Icon = "refresh-cw", Callback = refreshAll })
	task.spawn(function()
		while STATE.alive() do
			pcall(function()
				local t = workspace:GetServerTimeNow() % 3600
				st:SetDesc(("Task Farm: %s  •  task: %s\nRift: %s  •  wins left this hour: %d  •  %s"):format(
					taskFarm.enabled and "ON" or "OFF", taskFarm.current or "-",
					taskFarm.rift and "ON" or "OFF", taskFarm.riftLeft(),
					t < 900 and ("open for %d more min"):format(math.ceil((900 - t) / 60)) or ("opens in %d min"):format(math.ceil((3600 - t) / 60))))
			end)
			task.wait(2)
		end
	end)
end

----------------------------------------------------------------------
-- Accueil tab: everything at a glance + one big stop button
----------------------------------------------------------------------
local function onOff(b) return b and "ON" or "OFF" end
local summaryPara = TabHome:Paragraph({ Title = "Summary", Desc = "…", Icon = "list" })
-- shared by the Home button and the Discord remote (/farm stop)
STATE.stopEverything = function(src)
	pcall(function() appendfile("AE_AutoPlay_stops.txt", os.date("%Y-%m-%d %H:%M:%S") .. " Stop everything (" .. tostring(src) .. ")\n") end)
	running, chOnly = false, false
	story.enabled = false
	chCfg.enabled = false -- else the Challenges toggle restarts the loop on the next rejoin
	saveChallenge()
	pcall(function() chToggle:Set(false) end)
	eclCfg.enabled = false
	saveEclipse()
	pcall(function() eclToggle:Set(false) end)
	raidCfg.act4, raidCfg.fragFarm, raidCfg.farm = false, false, false
	saveRaid()
	pcall(function() raidToggle:Set(false) end)
	pcall(function() farmToggle:Set(false) end)
	pcall(function() fragToggle:Set(false) end)
	taskFarm.enabled = false
	taskFarm.save()
	pcall(function() taskFarm.toggle:Set(false) end)
	saveLoop()
	setStatus("Everything stopped.")
	notify("Auto Play", "Everything stopped.", 3, "pause")
end
TabHome:Button({
	Title = "Stop everything",
	Desc = "Click twice within 3 s. Stops everything; nothing resumes on rejoin.",
	Icon = "octagon-x",
	Callback = function()
		-- the Task Farm got stopped twice with no one at the PC (2026-12-14/15): confirm, and log every stop
		if os.clock() - (STATE.stopArmedAt or -99) > 3 then
			STATE.stopArmedAt = os.clock()
			notify("Auto Play", "Click Stop everything again within 3 s to stop.", 3, "octagon-x")
			return
		end
		STATE.stopArmedAt = nil
		STATE.stopEverything("button")
	end,
})
TabHome:Paragraph({ Title = "Version v" .. STATE.version, Desc = "Update logs: CHANGELOG.md on the GitHub repo (and posted on Discord).", Icon = "tag" })
task.spawn(function()
	while STATE.alive() do
		pcall(function()
			local lines = { "Loop: " .. onOff(running), ("Task Farm: %s (%s)"):format(onOff(taskFarm.enabled), taskFarm.current or "-") }
			local cur = story.enabled and STORY_SEQ[story.idx or 0]
			if cur then
				lines[#lines + 1] = ("Story: ch.%d %s, act %d  (%d / %d)  •  losses %d/%d"):format(
					cur.ch, cur.map, cur.act, story.idx, story.endIdx or 0, story.fails or 0, STORY_MAX_FAILS)
			else
				lines[#lines + 1] = "Story: " .. (story.stuck and "stuck (team too weak)" or "OFF")
			end
			-- Raid / Summon are hidden for now: not listed
			lines[#lines + 1] = ("Challenges: %s"):format(taskFarm.challenges and "ON (Task Farm)" or onOff(chCfg.enabled))
			lines[#lines + 1] = ("Eclipse: %s  •  souls %d / %d"):format(onOff(eclCfg.enabled), eclipseSouls(), eclCfg.target)
			lines[#lines + 1] = ("Discord webhook: %s"):format(onOff(hookCfg.enabled and hookCfg.url ~= ""))
			summaryPara:SetDesc(table.concat(lines, "\n"))
		end)
		task.wait(2)
	end
end)

----------------------------------------------------------------------
-- Macro: record a match played by hand (unit actions + prompts such as Boss Rush gates), replay it.
-- Timing = seconds since the match start, or since the last prompt (gate entered): a gate's waves
-- start when you enter it. Placements are retried until the unit appears (yen), other unit actions
-- until yen drops. Unit ids differ between runs: an id argument is stored as "n-th unit placed".
----------------------------------------------------------------------
;(function() -- own function: the main chunk is at Luau's 200-registers limit
	local TabMacro = newTab(SecTask, { Title = "Macro", Icon = "disc" })
	local DIR = "AE_Macros"
	pcall(function() if not isfolder(DIR) then makefolder(DIR) end end)
	local SKIP = { CollectPickup = true, Response = true, Reroll = true }
	local mac = { rec = false, play = false, name = "boss rush", sel = nil, events = nil, gates = false }
	-- toggles are turned on in the lobby, then the client rejoins into the match: keep them in a file
	local CFG = "AE_AutoPlay_macro.json"
	pcall(function()
		if isfile(CFG) then
			for k, v in pairs(HttpService:JSONDecode(readfile(CFG))) do mac[k] = v end
		end
	end)
	local function saveCfg()
		pcall(function() writefile(CFG, HttpService:JSONEncode({ rec = mac.rec, play = mac.play, name = mac.name, sel = mac.sel, gates = mac.gates, team = mac.team, continueVote = mac.continueVote })) end)
	end
	local st -- status paragraph
	local function setSt(t) pcall(function() st:SetDesc(t) end) end
	local function gpRep()
		local ok, r = pcall(function() return Nodes.GET_GAME_PLAYER_REPLICA:InvokeSelf() end)
		return ok and r or nil
	end
	local function yen() local r = inGame() and gpRep() return r and r.Data and tonumber(r.Data.Yen) or 0 end
	-- player's choice: walk to a gate instead of teleporting (path from PathfindingService, straight line if none)
	local walkTo
	function walkTo(target, within, timeout, stuck0, keep) -- keep(): false = stop walking (target no longer wanted)
		local char = LP.Character
		local hum, hrp = char and char:FindFirstChildOfClass("Humanoid"), char and char:FindFirstChild("HumanoidRootPart")
		if not (hum and hrp) then return false end
		local points = { target }
		pcall(function()
			-- radius 2 hugged the walls and the 3-stud corner cut walked into a house (23:58): wider margin,
			-- dense waypoints, followed closely; narrow passages fall back to the old radius
			local PFS = game:GetService("PathfindingService")
			for _, radius in ipairs({ 3.5, 2 }) do
				local path = PFS:CreatePath({ AgentRadius = radius, AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 3 })
				path:ComputeAsync(hrp.Position, target)
				if path.Status == Enum.PathStatus.Success then
					points = {}
					for _, w in ipairs(path:GetWaypoints()) do points[#points + 1] = w.Position end
					break
				end
			end
		end)
		local t0, stuck = os.clock(), stuck0 or 0
		local function flat(v) return Vector3.new(v.X, 0, v.Z) end
		local best, bestAt = (flat(hrp.Position) - flat(target)).Magnitude, os.clock()
		for _, pt in ipairs(points) do
			while (Vector3.new(pt.X, hrp.Position.Y, pt.Z) - hrp.Position).Magnitude > 1.5 do
				if (hrp.Position - target).Magnitude <= within then return true end
				if os.clock() - t0 > (timeout or 45) or not hum.Parent then return false end
				if keep and not keep() then hum:MoveTo(hrp.Position) return false end
				hum:MoveTo(pt) -- re-issued: MoveTo gives up by itself after 8 s
				task.wait(0.25)
				-- props can trap the character (bottom-left gate). Against a wall it still slides, so judge by
				-- getting closer to the target: no 2 studs gained in 2 s = stuck -> jump + fresh path;
				-- 2nd time, step right next to the target so the run isn't lost
				local d = (flat(hrp.Position) - flat(target)).Magnitude
				if d < best - 2 then
					best, bestAt = d, os.clock()
				elseif os.clock() - bestAt > 2 then
					stuck += 1
					if stuck >= 2 then
						hrp.CFrame = CFrame.new(target + Vector3.new(0, 3, 3))
						task.wait(0.4)
						return (hrp.Position - target).Magnitude <= within + 4
					end
					hum.Jump = true
					task.wait(0.4)
					return walkTo(target, within, math.max((timeout or 45) - (os.clock() - t0), 5), stuck, keep)
				end
			end
		end
		return (hrp.Position - target).Magnitude <= within
	end
	-- Unit actions (upgrade, ability...) name a game unit ID ("347") that changes every run.
	-- Dependencies.GameUnits holds each placed unit's ID + UnitID (the inventory unit, stable):
	-- store "the n-th of my placed units with this UnitID" (n: farms can be placed several times)
	-- GameUnits: { [model] = Fusion state of the unit's data } -> peek each entry
	local function gameUnits()
		local out = {}
		for _, s in pairs(pk(Dependencies.GameUnits) or {}) do
			local ok, g = pcall(pk, s)
			if ok and type(g) == "table" and g.ID then out[#out + 1] = g end
		end
		return out
	end
	mac.gameUnits = gameUnits
	local function myUnits(unitID)
		local out = {}
		for _, g in ipairs(gameUnits()) do
			if g.Owner == LP and g.UnitID == unitID then out[#out + 1] = tostring(g.ID) end
		end
		table.sort(out, function(a, b) return (tonumber(a) or 0) < (tonumber(b) or 0) end)
		return out
	end
	local function unitRef(v)
		for _, g in ipairs(gameUnits()) do
			if tostring(g.ID) == v and g.UnitID then
				return { uref = g.UnitID, nth = table.find(myUnits(g.UnitID), v) or 1 }
			end
		end
	end
	local function unitId(r)
		local ids = myUnits(r.uref)
		return ids[r.nth] or ids[#ids]
	end
	local function enc(v)
		local t = typeof(v)
		if t == "CFrame" then return { cf = { v:GetComponents() } } end
		if t == "Vector3" then return { v3 = { v.X, v.Y, v.Z } } end
		if t == "string" then return unitRef(v) or v end
		if t == "number" or t == "boolean" then return v end
		if t == "table" then local o = {} for k, x in pairs(v) do o[k] = enc(x) end return o end
		return nil
	end
	local function dec(v)
		if type(v) ~= "table" then return v end
		if v.cf then return CFrame.new(table.unpack(v.cf)) end
		if v.v3 then return Vector3.new(table.unpack(v.v3)) end
		if v.uref then return unitId(v) end
		local o = {} for k, x in pairs(v) do o[k] = dec(x) end return o
	end
	do -- self-check
		local c = dec(enc(CFrame.new(1, 2, 3)))
		assert(typeof(c) == "CFrame" and c.Position == Vector3.new(1, 2, 3), "macro cframe self-check")
	end
	local segStart = 0 -- clock at match start / last prompt
	local recRep
	local function addEvent(e)
		e.t = math.floor((os.clock() - segStart) * 10) / 10
		mac.events[#mac.events + 1] = e
		setSt(("Recording: %d actions  •  last: %s"):format(#mac.events, e.a or e.kind))
	end
	-- every replica FireServer: the game's call goes through FIRST, we only note it
	local orig = rawget(ReplicaClient, "FireServer")
	if type(orig) == "function" then
		rawset(ReplicaClient, "FireServer", function(self, action, ...)
			if mac.rec and mac.events and type(self) == "table" and not SKIP[action] then
				local packed = table.pack(...)
				task.spawn(function() pcall(function()
					-- the GamePlayer replica of NOW: a match restart creates a new one (a cached one missed
					-- every action after the restart, 23:30). Looked up here, after the game's call went out.
					local cur = gpRep()
					if not (cur and (self == cur or (self.Id ~= nil and self.Id == cur.Id))) then return end
					local args = {}
					for i = 1, packed.n do args[i] = enc(packed[i]) end
					addEvent({ kind = "fire", a = tostring(action), args = args, n = packed.n })
				end) end)
			end
			return orig(self, action, ...)
		end)
		STATE.onCleanup(function() rawset(ReplicaClient, "FireServer", orig) end)
	end
	STATE.connect(game:GetService("ProximityPromptService").PromptTriggered, function(pp, plr)
		if not (mac.rec and mac.events and plr == LP) then return end
		local ok, pos = pcall(function() return pp.Parent:GetPivot().Position end)
		if not ok then ok, pos = pcall(function() return pp.Parent.Position end) end
		addEvent({ kind = "prompt", pos = ok and { pos.X, pos.Y, pos.Z } or nil, text = pp.ObjectText })
		segStart = os.clock() -- the gate's own waves start now
	end)
	local function path(name) return DIR .. "/" .. name:gsub("[^%w%s_%-]", "") .. ".json" end
	local function list()
		local out = {}
		pcall(function()
			for _, f in ipairs(listfiles(DIR)) do
				local n = f:match("([^/\\]+)%.json$")
				if n then out[#out + 1] = n end
			end
		end)
		table.sort(out)
		return out
	end
	local function save()
		pcall(function() writefile(path(mac.name), HttpService:JSONEncode({ events = mac.events, mode = mac.mode })) end)
	end
	-- a run starts at wave <= 1 in a match; it ends on a result (win or loss)
	local function runStarted()
		if not inGame() then return false end
		local ok, d = pcall(function() return Nodes.GET_GAME_REPLICA:InvokeSelf().Data end)
		-- GameTime too: a gate's waves also restart at 1
		return ok and type(d) == "table" and (tonumber(d.Wave) or 99) <= 1 and (tonumber(d.GameTime) or 0) < 15 and getResult() == nil
	end
	local recToggle, playToggle, macroDd
	-- recorder: waits for a run start, records until the result. The result can last < 0.1 s
	-- (checked every frame), and AutoRetry can restart the run with none: GameTime falling back also ends it
	local lastGT, gtAt = 0, 0
	local function runEnded()
		if getResult() ~= nil then return true end
		if os.clock() - gtAt < 1 then return false end
		gtAt = os.clock()
		local ok, d = pcall(function() return Nodes.GET_GAME_REPLICA:InvokeSelf().Data end)
		local gt = ok and type(d) == "table" and tonumber(d.GameTime) or lastGT
		local ended = lastGT > 30 and gt < 5
		lastGT = gt
		return ended or not inGame()
	end
	task.spawn(function()
		while STATE.alive() do
			if mac.rec and not mac.events and runStarted() then
				lastGT = 0
				mac.events, recRep, segStart = {}, gpRep(), os.clock()
				mac.mode = curGamemode() -- the macro is only replayed in this mode
				setSt("Recording: play the match by hand…")
				notify("Macro", "Recording started.", 4, "disc")
			elseif mac.rec and mac.events and runEnded() then
				save()
				notify("Macro", ("Saved '%s' (%d actions)."):format(mac.name, #mac.events), 5, "save")
				setSt(("Saved '%s': %d actions."):format(mac.name, #mac.events))
				mac.rec, mac.events = false, nil
				saveCfg()
				pcall(function() recToggle:Set(false) end)
				pcall(function() macroDd:Refresh(list()) end)
			end
			if mac.rec and mac.events then game:GetService("RunService").Heartbeat:Wait() else task.wait(0.3) end
		end
	end)
	-- player: one pass of the macro per run, then waits for the next run
	local function playEvent(e, rep)
		if e.kind == "prompt" then
			segStart = os.clock()
			if mac.gates then return end -- "Auto-enter gates" walks into them itself
			-- a gate is entered from the main map: wait until the previous gate sends us back
			local t0 = os.clock()
			while mac.play and getResult() == nil and os.clock() - t0 < 180 do
				local map, hrp = workspace:FindFirstChild("Map"), LP.Character and LP.Character:FindFirstChild("HumanoidRootPart")
				local sp = map and map:FindFirstChild("SpawnPart")
				if not sp or (hrp and (hrp.Position - sp.Position).Magnitude <= 600) then break end
				task.wait(0.5)
			end
			local want = e.pos and Vector3.new(table.unpack(e.pos))
			local best, bd
			for _, pp in ipairs(workspace:GetDescendants()) do
				if pp:IsA("ProximityPrompt") and pp.Enabled and (not e.text or pp.ObjectText == e.text) then
					local ok, pos = pcall(function() return pp.Parent:GetPivot().Position end)
					if not ok then ok, pos = pcall(function() return pp.Parent.Position end) end
					local d = ok and want and (pos - want).Magnitude or math.huge
					if ok and (not bd or d < bd) then best, bd = { pp = pp, pos = pos }, d end
				end
			end
			if not best then return end
			walkTo(best.pos, math.max((best.pp.MaxActivationDistance or 10) - 2, 4))
			pcall(fireproximityprompt, best.pp)
			segStart = os.clock()
			return
		end
		local args = {}
		for i = 1, e.n or #e.args do args[i] = dec(e.args[i]) end
		if e.a == "PlaceGameUnit" then
			local n0, t0 = #workspace.Units:GetChildren(), os.clock()
			repeat -- not enough yen yet: retry
				pcall(function() rep:FireServer("SelectSlot", args[1]) rep:FireServer(e.a, table.unpack(args, 1, e.n)) end)
				task.wait(1)
			until #workspace.Units:GetChildren() > n0 or os.clock() - t0 > 25 or not mac.play or getResult() ~= nil
		elseif e.a:find("Upgrade") then
			local t0 = os.clock()
			repeat
				local y0 = yen()
				pcall(function() rep:FireServer(e.a, table.unpack(args, 1, e.n)) end)
				task.wait(0.8)
			until yen() < y0 or os.clock() - t0 > 25 or not mac.play or getResult() ~= nil
		else
			pcall(function() rep:FireServer(e.a, table.unpack(args, 1, e.n)) end)
		end
	end
	function mac.load(name)
		local ok, d = pcall(function() return HttpService:JSONDecode(readfile(path(name))) end)
		if not (ok and type(d) == "table") then return nil end
		-- macros saved before the mode was stored were all Boss Rush
		return d.events, d.mode or "BossRush"
	end
	-- AutoRetry can restart the run with no result screen: GameTime falling back = new run
	local passGT = 0
	local function restarted()
		local ok, d = pcall(function() return Nodes.GET_GAME_REPLICA:InvokeSelf().Data end)
		local gt = ok and type(d) == "table" and tonumber(d.GameTime) or passGT
		local r = passGT > 20 and gt < passGT - 15
		passGT = gt
		return r
	end
	task.spawn(function()
		while STATE.alive() do
			if mac.play and mac.sel and runStarted() then
				passGT = 0
				local fresh = false -- the run restarted during this pass
				local events, mode = mac.load(mac.sel)
				local rep = gpRep()
				-- only in the macro's own mode: a Boss Rush macro replayed in every mode (2026-12-12)
				if events and rep and mode == curGamemode() then
					segStart = os.clock()
					-- with "Auto-enter gates" the recorded gate times don't match this run (Continue makes gates
					-- faster: boss placements came ~110 s late, 2026-12-14). Sync on the real moves instead:
					-- prompt k waits for the k-th gate entry, the part after the last gate for the return to the
					-- main map (= boss fight), then keeps its own spacing.
					local lastPrompt, nPrompts = 0, 0
					for i, e in ipairs(events) do if e.kind == "prompt" then lastPrompt, nPrompts = i, nPrompts + 1 end end
					local entries, exits, entryAt = 0, 0, os.clock()
					local passAlive = true
					task.spawn(function()
						local wasMain = true
						while passAlive and STATE.alive() do
							local map, hrp = workspace:FindFirstChild("Map"), LP.Character and LP.Character:FindFirstChild("HumanoidRootPart")
							local sp = map and map:FindFirstChild("SpawnPart")
							if sp and hrp then
								local main = (hrp.Position - sp.Position).Magnitude <= 600
								if wasMain and not main then entries, entryAt = entries + 1, os.clock()
								elseif main and not wasMain then exits = exits + 1 end
								wasMain = main
							end
							task.wait(0.25)
						end
					end)
					local promptNo = 0
					for i, e in ipairs(events) do
						local new = false
						if mac.gates and e.kind == "prompt" then
							promptNo += 1
							local t0 = os.clock()
							while mac.play and getResult() == nil and inGame() and entries < promptNo and os.clock() - t0 < 300 do
								task.wait(0.25)
								if restarted() then fresh = true break end
							end
							if fresh or not (mac.play and getResult() == nil and inGame()) then break end
							-- events after a prompt are timed from it: from the real entry here
							segStart = entries >= promptNo and entryAt or os.clock()
							setSt(("Playing '%s': gate %d"):format(mac.sel, promptNo))
							continue -- nothing to fire: the gate walker entered it
						elseif mac.gates and nPrompts > 0 and i == lastPrompt + 1 then
							local t0 = os.clock()
							while mac.play and getResult() == nil and inGame() and exits < nPrompts and os.clock() - t0 < 300 do
								task.wait(0.25)
								if restarted() then fresh = true break end
							end
							if fresh then break end
							segStart = os.clock() - e.t
						end
						while mac.play and getResult() == nil and inGame() and os.clock() - segStart < e.t do
							task.wait(0.25)
							if restarted() then new = true break end
						end
						if new or restarted() then fresh = true end
						if fresh or not (mac.play and getResult() == nil and inGame()) then break end
						setSt(("Playing '%s': %d/%d  •  %s"):format(mac.sel, i, #events, e.a or e.kind))
						playEvent(e, gpRep() or rep) -- current replica: a match restart replaces it
					end
					passAlive = false
					setSt(("'%s': pass finished, waiting for the next run."):format(mac.sel))
				end
				-- wait for this run to end (result, or a silent AutoRetry restart) before a new pass.
				-- Already restarted during the pass: the new run is on, replay now (it waited the whole run, 2026-12-14)
				if not fresh then
					while mac.play and inGame() and getResult() == nil and not restarted() do task.wait(0.5) end
				end
				if getResult() ~= nil then task.wait(3) end
			end
			task.wait(0.5)
		end
	end)
	TabMacro:Paragraph({ Title = "How it works", Icon = "info",
		Desc = "Record: turn on, play a match by hand, saved at the end. Play: replays the chosen macro every run." })
	st = TabMacro:Paragraph({ Title = "Status", Desc = "Idle.", Icon = "activity" })
	TabMacro:Section({ Title = "Play" })
	macroDd = TabMacro:Dropdown({ Title = "Macro", Values = list(), Value = mac.sel,
		Callback = function(v) mac.sel = v saveCfg() pcall(function() macroDd:Close() end) end })
	TabMacro:Button({ Title = "Refresh the list", Icon = "refresh-cw", Callback = function() macroDd:Refresh(list()) end })
	playToggle = TabMacro:Toggle({ Title = "Play the macro", Desc = "Turn off the game's Auto Play for a pure replay.", Value = mac.play,
		Callback = function(on)
			mac.play = on
			saveCfg()
			if on then mac.rec = false pcall(function() recToggle:Set(false) end) end
			setSt(on and ("Waiting for a run start to play '%s'…"):format(tostring(mac.sel)) or "Idle.")
		end })
	TabMacro:Section({ Title = "Record & share" })
	TabMacro:Input({ Title = "Macro name", Value = mac.name, Placeholder = "boss rush",
		Callback = function(v) if v and v ~= "" then mac.name = v saveCfg() end end })
	recToggle = TabMacro:Toggle({ Title = "Record the next match", Value = mac.rec,
		Callback = function(on)
			mac.rec = on
			saveCfg()
			if on then mac.play = false pcall(function() playToggle:Set(false) end) setSt("Waiting for a match start to record…")
			elseif mac.events then mac.events = nil setSt("Recording cancelled.") end
		end })
	-- delete: two clicks within 5 s, the file can't be recovered
	local delAsk = 0
	TabMacro:Button({ Title = "Delete the macro", Desc = "Deletes the chosen macro (click twice to confirm).", Icon = "trash-2",
		Callback = function()
			if not (mac.sel and isfile(path(mac.sel))) then return notify("Macro", "Choose a macro first.", 4, "alert-triangle") end
			if os.clock() - delAsk > 5 then
				delAsk = os.clock()
				return notify("Macro", ("Click again to delete '%s'."):format(mac.sel), 5, "trash-2")
			end
			delAsk = 0
			pcall(delfile, path(mac.sel))
			notify("Macro", ("'%s' deleted."):format(mac.sel), 4, "trash-2")
			mac.sel, mac.play = nil, false
			saveCfg()
			pcall(function() macroDd:Refresh(list()) end)
		end })
	-- share a macro as text (Discord...): export copies the chosen one, import saves pasted text under "Macro name"
	TabMacro:Button({ Title = "Export the macro (copy)", Desc = "Copies the chosen macro as text, to paste to a friend.", Icon = "share",
		Callback = function()
			local ok, txt = pcall(readfile, path(mac.sel or ""))
			if not (mac.sel and ok and txt) then return notify("Macro", "Choose a macro first.", 4, "alert-triangle") end
			if not pcall(setclipboard, txt) then return notify("Macro", "Your executor can't copy to the clipboard.", 5, "alert-triangle") end
			notify("Macro", ("'%s' copied (%d characters)."):format(mac.sel, #txt), 4, "share")
		end })
	TabMacro:Input({ Title = "Import a macro", Desc = "Paste a macro's text: saved under the 'Macro name' above.", Placeholder = '{"events":[...]}',
		Callback = function(v)
			v = (v or ""):gsub("^%s+", ""):gsub("%s+$", "")
			if v == "" then return end
			local ok, d = pcall(function() return HttpService:JSONDecode(v) end)
			if not (ok and type(d) == "table" and type(d.events) == "table") then
				return notify("Macro", "That text isn't a macro.", 5, "alert-triangle")
			end
			pcall(function() writefile(path(mac.name), HttpService:JSONEncode({ events = d.events, mode = d.mode })) end)
			pcall(function() macroDd:Refresh(list()) end)
			notify("Macro", ("Imported '%s' (%d actions)."):format(mac.name, #d.events), 5, "download")
		end })
	taskFarm.macro = mac -- Task Farm (Boss Rush) drives it

	-- Boss Rush: walk into the next gate whenever the player is back on the main map.
	-- The main map is around Map.SpawnPart; a gate's arena is far away (other path, GateSpawnPart).
	TabMacro:Section({ Title = "Boss Rush" })
	local gateOn, gateTry, gateFailed = mac.gates == true, 0, setmetatable({}, { __mode = "k" })
	TabMacro:Toggle({ Title = "Auto-enter gates", Desc = "Walks into the nearest open gate.",
		Value = gateOn, Callback = function(on) gateOn = on mac.gates = on saveCfg() end })
	taskFarm.bossRushGates = function(on) gateOn = on end
	-- Task Farm in a Boss Rush: gates + the chosen macro on (the toggles show it after the next rejoin)
	taskFarm.bossRushOn = function()
		gateOn, mac.gates = true, true
		if mac.sel and not mac.play then mac.play = true saveCfg() end
		if not mac.sel then setSt("Task Farm: choose a macro to play in Task Farm > Macro") end
	end
	-- boss fight: use every unlocked ability of my units (the recorded ones used a run-only unit id).
	-- Fired every 3 s: the server ignores it while on cooldown.
	TabMacro:Toggle({ Title = "Abilities in the boss fight", Desc = "After the last gate, uses abilities when ready.",
		Value = mac.bossAbilities ~= false, Callback = function(on) mac.bossAbilities = on saveCfg() end })
	task.spawn(function()
		while STATE.alive() do
			pcall(function()
				if mac.bossAbilities == false or not inGame() or curGamemode() ~= "BossRush" or getResult() ~= nil then return end
				local d = Nodes.GET_GAME_REPLICA:InvokeSelf().Data
				if (tonumber(d.GateIndex) or 0) < (tonumber(d.TotalGateCount) or 6) then return end -- gates left
				local rep = gpRep()
				if not rep then return end
				for _, g in ipairs(mac.gameUnits()) do
					if g.Owner == LP then
						local off = type(g.DisabledAbilities) == "table" and g.DisabledAbilities or {}
						for k, v in pairs(type(g.Abilities) == "table" and g.Abilities or {}) do
							local name = type(v) == "string" and v or type(k) == "string" and k
								or type(v) == "table" and (v.Name or v.Ability)
							if name and not off[name] and not table.find(off, name) then
								pcall(function() rep:FireServer("ActivateUnitAbility", tostring(g.ID), name) end)
							end
						end
					end
				end
			end)
			task.wait(3)
		end
	end)
	-- stuck run -> restart. Seen twice (2026-12-11/12): after gate 1 the game goes to GateIndex 7/6,
	-- ActiveGateCount -6, no gate, no enemy, forever. Also: nothing moves (same wave/gate, no enemy) for 90 s
	TabMacro:Toggle({ Title = "Restart when stuck", Desc = "Restarts a broken run, or one frozen for 90 s.",
		Value = mac.stuckRestart ~= false, Callback = function(on) mac.stuckRestart = on saveCfg() end })
	task.spawn(function()
		local key, since, brokenSince, lastRestart = nil, os.clock(), nil, 0
		while STATE.alive() do
			pcall(function()
				if mac.stuckRestart == false or not inGame() or curGamemode() ~= "BossRush" or getResult() ~= nil then
					key, since, brokenSince = nil, os.clock(), nil
					return
				end
				local d = Nodes.GET_GAME_REPLICA:InvokeSelf().Data
				local gi, tot, act = tonumber(d.GateIndex) or 0, tonumber(d.TotalGateCount) or 6, tonumber(d.ActiveGateCount) or 0
				local enemies = tonumber(d.EnemyCount) or 0
				local broken = gi > tot and act < 0 and enemies == 0
				brokenSince = broken and (brokenSince or os.clock()) or nil
				local k = ("%s/%s/%s/%s"):format(tostring(d.Wave), gi, act, enemies > 0 and "e" or "-")
				if k ~= key or enemies > 0 then key, since = k, os.clock() end
				local why = (brokenSince and os.clock() - brokenSince > 15 and "broken (no gate left)")
					or (os.clock() - since > 90 and "nothing happened for 90 s")
				if why and os.clock() - lastRestart > 30 then
					lastRestart, key, since, brokenSince = os.clock(), nil, os.clock(), nil
					STATE.brStuckAt = os.clock()
					setSt("Boss Rush: stuck, " .. why .. " → restarting")
					notify("Boss Rush", "Run stuck (" .. why .. "): restarting.", 5, "rotate-ccw")
					pcall(function() Actions.GameRestart(true) end)
				end
			end)
			task.wait(2)
		end
	end)
	-- Boss Rush cards (player's rule): a Dark unit buff first, else any Dark card
	-- (e.g. boss Dark resistance down), else any card
	local BR_CARDS = require(RS.Shared.Information.GameUpgradesInfo.Cards.BossRush)
	local function pickCard(cards)
		local best, bestScore = math.random(1, #cards), 0
		for i, c in ipairs(cards) do
			local info = type(c) == "table" and (BR_CARDS[c.Upgrade] or c) or BR_CARDS[c]
			local score = type(info) == "table" and info.Element == "Dark" and (info.Module == "BossRushElementBuff" and 2 or 1) or 0
			if score > bestScore then best, bestScore = i, score end
		end
		return best
	end
	do -- self-check
		assert(pickCard({ { Upgrade = "BossRushFlameDamage" }, { Upgrade = "BossRushDarkResistance" }, { Upgrade = "BossRushDarkRange" } }) == 3, "boss rush card self-check")
	end
	ReplicaClient.OnNew("CardSelectionPrompt", function(r)
		task.spawn(function()
			if not (gateOn and curGamemode() == "BossRush") then return end
			task.wait(1.5) -- player's request: picking at once bugged the run (3 s, then 1.5 s 2026-12-15)
			-- the player may have picked by hand meanwhile: a 2nd answer to one prompt broke the run (23:20)
			local answered = r.Data and type(r.Data.Responses) == "table" and next(r.Data.Responses) ~= nil
			local active = true
			pcall(function() active = ReplicaClient.IsActive(r) ~= false end)
			if answered or not active then return end
			local cards = r.Data and r.Data.Parameters and r.Data.Parameters.Cards or {}
			if #cards > 0 then pcall(function() r:FireServer("Response", { pickCard(cards) }) end) end
		end)
	end)
	-- "Skip & Fight Boss?" vote (VotePrompt): Continue = Response true. An instant answer broke the run
	-- (2026-12-11), so like the cards: wait 3 s, and skip it if already answered / closed.
	TabMacro:Toggle({ Title = "Continue instead of Boss Fight", Desc = "Answers the Skip & Fight Boss vote with Continue (after 1.5 s).",
		Value = mac.continueVote == true, Callback = function(on) mac.continueVote = on saveCfg() end })
	ReplicaClient.OnNew("VotePrompt", function(r)
		task.spawn(function()
			if not (mac.continueVote and gateOn and curGamemode() == "BossRush") then return end
			local p = r.Data and r.Data.Parameters
			if type(p) == "table" and p.AcceptText and p.AcceptText ~= "Continue" then return end -- another vote
			task.wait(1.5)
			local answered = r.Data and type(r.Data.Responses) == "table" and next(r.Data.Responses) ~= nil
			local active = true
			pcall(function() active = ReplicaClient.IsActive(r) ~= false end)
			if answered or not active then return end
			pcall(function() r:FireServer("Response", true) end)
		end)
	end)
	-- team for Boss Rush: loaded when picked, in the lobby (the game can't change teams in a match)
	local function teamList()
		local pd = pk(Dependencies.PlayerData)
		local out = {}
		for _, e in ipairs(taskFarm.entries(type(pd) == "table" and pd.TeamData or {}, "Team")) do out[#out + 1] = e.label end
		return out
	end
	local function loadTeam()
		local pd = pk(Dependencies.PlayerData)
		if not (mac.team and type(pd) == "table" and pd.TeamData) or inGame() then return end
		for _, e in ipairs(taskFarm.entries(pd.TeamData, "Team")) do
			if e.label == mac.team or (e.unnamed and mac.team:match("^Team (%d+)") == tostring(e.i)) then
				pcall(function() Actions.LoadUnitTeam(e.i, true) end)
				notify("Boss Rush", ("Team '%s' loaded."):format(mac.team), 4, "users")
				return
			end
		end
	end
	local teamDd
	teamDd = TabMacro:Dropdown({ Title = "Team", Values = teamList(), Value = mac.team,
		Callback = function(v)
			pcall(function() teamDd:Close() end)
			if v == mac.team then return end -- re-selected by a list refresh
			mac.team = v
			saveCfg()
			if inGame() then notify("Boss Rush", "The team will be loaded back in the lobby.", 4, "users") else loadTeam() end
		end })
	table.insert(STATE.refreshLists, function() teamDd:Refresh(teamList()) if mac.team then teamDd:Select(mac.team) end end)
	task.spawn(function()
		while STATE.alive() do
			pcall(function()
				-- player's rule: "Auto-Upgrade Placed Units" on during Boss Rush, off back in the lobby (as Expedition)
				if not inGame() then
					taskFarm.setExpUpgrade(false)
					-- no team auto-load here: it swapped the player's team to Boss Rush at every lobby visit
					-- (2026-12-12). The team loads when picked below; the Task Farm loads its own.
					return
				end
				if gateOn and curGamemode() == "BossRush" then taskFarm.setExpUpgrade(true) end
				if not (gateOn and curGamemode() == "BossRush" and getResult() == nil) then return end
				local map, hrp = workspace:FindFirstChild("Map"), LP.Character and LP.Character:FindFirstChild("HumanoidRootPart")
				local spawn = map and map:FindFirstChild("SpawnPart")
				if not (spawn and hrp) or (hrp.Position - spawn.Position).Magnitude > 600 then return end -- in a gate
				if os.clock() - gateTry < 6 then return end
				local best, bd
				for _, g in ipairs(map:GetChildren()) do
					local pp = g.Name == "CreatedGate" and g:FindFirstChildWhichIsA("ProximityPrompt", true)
					if pp and pp.Enabled and os.clock() - (gateFailed[g] or -99) > 30 then
						local d = (g:GetPivot().Position - hrp.Position).Magnitude
						if not bd or d < bd then best, bd = { g = g, pp = pp }, d end
					end
				end
				if not best then return end
				gateTry = os.clock()
				setSt("Boss Rush: walking to a gate")
				-- stop as soon as this gate is no longer the thing to do (taken, closed, already in an arena,
				-- run over, toggle off): it kept walking at the wrong moment (23:50)
				local function keep()
					return gateOn and best.g.Parent ~= nil and best.pp.Enabled and getResult() == nil
						and (hrp.Position - spawn.Position).Magnitude <= 600
				end
				if walkTo(best.g:GetPivot().Position, math.max((best.pp.MaxActivationDistance or 12) - 3, 4), 30, nil, keep) then
					if keep() then pcall(fireproximityprompt, best.pp) end
					setSt("Boss Rush: entering a gate")
				elseif keep() then
					gateFailed[best.g] = os.clock() -- couldn't reach it: try another gate for 30 s
				end
			end)
			task.wait(1)
		end
	end)
end)()

----------------------------------------------------------------------
-- Discord remote: /link in Discord gives a key (server URL + code); the menu trades it for a secret token,
-- then polls the server every 5 s (outgoing requests only): sends its status when it changed, runs the
-- commands queued by /farm /task /rift /scrap /lobby. No key = never contacts any server.
----------------------------------------------------------------------
task.spawn(function() -- own function: the main chunk is at Luau's 200-local limit
	local FILE = "AE_AutoPlay_remote.json"
	local req = request or http_request or (syn and syn.request)
	local cfg = {}
	pcall(function() if isfile(FILE) then cfg = HttpService:JSONDecode(readfile(FILE)) end end)
	local function save() pcall(function() writefile(FILE, HttpService:JSONEncode(cfg)) end) end
	local function post(path, body)
		if not req or not cfg.url then return nil end
		local ok, r = pcall(req, { Url = cfg.url .. path, Method = "POST",
			Headers = { ["Content-Type"] = "application/json" }, Body = HttpService:JSONEncode(body) })
		if not ok or type(r) ~= "table" then return nil end
		local okj, data = pcall(function() return HttpService:JSONDecode(r.Body or "") end)
		return r.StatusCode, okj and data or nil
	end

	TabWebhook:Section({ Title = "Discord remote (bot)" })
	local para = TabWebhook:Paragraph({ Title = "Remote", Desc = "…", Icon = "radio" })
	local function show(s) pcall(function() para:SetDesc(s) end) end
	local function idle()
		show(cfg.token and ("Linked to %s. /status, /farm, /task, /rift, /scrap, /lobby work from Discord."):format(cfg.url)
			or "Not linked. In Discord: /link, then paste the key below.")
	end
	idle()
	local key = ""
	TabWebhook:Input({
		Title = "Link key",
		Desc = "From the bot's /link (valid 10 min).",
		Placeholder = "https://…/link/ABCD2345",
		Callback = function(v) key = v end,
	})
	TabWebhook:Button({
		Title = "Link",
		Icon = "link",
		Callback = function()
			local url, code = tostring(key):match("^%s*(https://[%w%.%-]+)/link/(%w+)%s*$")
			if not url then return show("That's not a link key: run /link in Discord and paste the whole line.") end
			task.spawn(function()
				local old = cfg.url
				cfg.url = url
				show("Linking…")
				local st, data = post("/api/link", { code = code, roblox_id = tostring(LP.UserId), roblox_name = LP.Name })
				if st == 200 and data and data.token then
					cfg.token = data.token
					save()
					notify("Discord remote", "Linked! Try /status in Discord.", 5, "link")
					idle()
				else
					cfg.url = old
					show("Link failed: " .. tostring(data and data.error or st or "no answer"))
				end
			end)
		end,
	})
	TabWebhook:Button({
		Title = "Unlink this PC",
		Icon = "unlink",
		Callback = function() cfg = {} save() idle() end,
	})

	local function status()
		local ms = pk(Dependencies.MapState)
		local p = type(ms) == "table" and ms.Parameters or {}
		local pd = pk(Dependencies.PlayerData) or {}
		local hour = workspace:GetServerTimeNow() // 3600 * 3600
		return {
			inGame = inGame(), mode = inGame() and (curGamemode() or p.Gamemode) or nil, map = inGame() and p.MapName or nil,
			wave = inGame() and hookWave or nil, gt = inGame() and STATE.hookGT or nil,
			farm = taskFarm.enabled == true, main = taskFarm.main, current = taskFarm.current,
			rift = taskFarm.rift == true, riftWins = taskFarm.riftHour == hour and taskFarm.riftWins or 0,
			scrap = taskFarm.scrap == true, scrapN = taskFarm.scrap and taskFarm.scrapCount() or nil,
			gems = pd.ItemData and pd.ItemData.Gem and pd.ItemData.Gem.Amount or nil,
			text = STATE.lastStatus, lastCmd = STATE.remoteLastCmd,
		}
	end
	local function run(c)
		local cmd, arg = c.cmd, c.arg
		STATE.remoteLastCmd = ("%s%s (%s)"):format(cmd, arg and arg ~= "" and (" " .. arg) or "", os.date("%H:%M"))
		notify("Discord", "Command: " .. STATE.remoteLastCmd, 4, "radio")
		if cmd == "stop" then
			STATE.stopEverything("Discord")
		elseif cmd == "start" then
			if not taskFarm.enabled then pcall(function() taskFarm.toggle:Set(true) end) end
			if not taskFarm.enabled then -- the toggle didn't fire its callback
				taskFarm.enabled, taskFarm.loadedTeam, story.enabled, running = true, nil, false, true pcall(STATE.sessionReset)
			end
			running = true
			taskFarm.save()
			saveLoop()
			setStatus("Task Farm started from Discord.")
		elseif cmd == "lobby" then
			if inGame() then returnToLobby() end
		elseif cmd == "task" and table.find({ "Halloween", "BossRush", "GemFarm", "Expedition", "ShinyFalcon" }, arg) then
			taskFarm.main, taskFarm.rotate = arg, false
			taskFarm.save()
		elseif cmd == "rift" then
			taskFarm.rift = arg == "on"
			taskFarm.save()
		elseif cmd == "scrap" then
			taskFarm.scrap = arg == "on"
			taskFarm.save()
			pcall(function() taskFarm.scrapToggle:Set(taskFarm.scrap) end)
		end
	end
	local lastSent, sentAt = nil, 0
	while STATE.alive() do
		if cfg.token and cfg.url then
			local ok, enc = pcall(function() return HttpService:JSONEncode(status()) end)
			local body = { token = cfg.token }
			-- status only when it changed (D1 free tier: 100k writes/day), at least every 5 min
			if ok and (enc ~= lastSent or os.clock() - sentAt > 300) then body.status = HttpService:JSONDecode(enc) end
			local sv = STATE.sessionVer
			if sv and sv ~= STATE.sessionSent then body.session = STATE.sessionPayload() end
			local st, data = post("/api/poll", body)
			if st == 200 and data then
				if body.status then lastSent, sentAt = enc, os.clock() end
				if body.session then STATE.sessionSent = sv end
				for _, c in ipairs(data.cmds or {}) do pcall(run, c) end
			elseif st == 401 then
				cfg.token = nil
				save()
				show("Unlinked from Discord (/unlink or linked again elsewhere). Run /link to link again.")
			end
		end
		task.wait(5)
	end
end)

-- hidden tabs can't be turned off by the player: their automations stay off (a saved "on" must not run unseen)
summonCfg.enabled, raidCfg.farm, raidCfg.fragFarm, raidCfg.act4 = false, false, false, false
pcall(function() TabHome:Select() end)
notify("Anime Expedition Auto Play", "Menu loaded (Page Down to hide it).", 4, "rbxassetid://108022212299291")
setStatus(running and "Loop resumed after the rejoin." or "Idle.")
