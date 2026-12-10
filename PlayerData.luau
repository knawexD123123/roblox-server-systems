--!strict
-- Session-locked player data.
--
-- One DataStore key per player. A server owns a key through a lease stored in the same record as the
-- data and written in the same UpdateAsync, so ownership and data can never disagree.
--
-- A load ends "ready", "locked", "failed" or "left". Only a ready profile can be saved. A locked or
-- failed player is kicked, so default data is never written over a real save. Every save is fenced by
-- the session token: a server that lost its lease stops writing.
--
-- Time and sleep are injected, so the session logic runs in tests against an in-memory store and a
-- fake clock (PlayerData.test.luau).
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local DataStoreService = game:GetService("DataStoreService")

local PlayerData = {}

PlayerData.SCHEMA = 1
PlayerData.LEASE = 90 -- seconds; every save renews it
PlayerData.AUTOSAVE = 30 -- a third of the lease, so two missed autosaves still keep it
-- A locked key is retried until the lease it saw runs out (a crashed server's lease is waited out),
-- at most LEASE + 5 seconds. A lease that keeps being renewed belongs to a live server: "locked".
local LOCK_WAIT = 1.25
local LOCK_TRIES = math.ceil((PlayerData.LEASE + 5) / LOCK_WAIT) + 1
local ERROR_TRIES = 4

export type Profile = {
	coins: number,
	earned: number, -- lifetime coins, for leaderboards; never falls
	upgrades: { [string]: number },
	inventory: { [string]: number },
	daily: { day: number, streak: number },
	store: {
		receipts: { string }, -- granted purchase ids, so a receipt is never paid twice
		passes: { [string]: boolean },
		charges: { [string]: number }, -- consumables bought and not used yet
		once: { [string]: boolean }, -- one-time packs
	},
	seen: number, -- os.time of the last save; offline earnings count from it (0 = never saved)
}

local function defaults(): Profile
	return {
		coins = 0,
		earned = 0,
		upgrades = { speed = 0, capacity = 0 },
		inventory = {},
		daily = { day = 0, streak = 0 },
		store = { receipts = {}, passes = {}, charges = {}, once = {} },
		seen = 0,
	}
end

-- Fills fields a saved profile is missing (added after it was written) from fresh defaults.
local function reconcile(into: { [string]: any }, from: { [string]: any })
	for k, v in from do
		if into[k] == nil then
			into[k] = v
		elseif type(v) == "table" and type(into[k]) == "table" then
			reconcile(into[k], v)
		end
	end
end

-- One-time fixes for saves written before a field existed. Runs before reconcile, so it can tell a
-- missing field from a default one.
function PlayerData.migrate(data: { [string]: any })
	-- `earned` was added after launch: older profiles start it at the coins they hold.
	if data.earned == nil then
		data.earned = tonumber(data.coins) or 0
	end
end

-- A store that lives in this server's memory, with UpdateAsync semantics. Values round-trip through
-- JSON like a real DataStore, so callers never share tables with what is stored. Used by the tests and
-- in Studio when API access is off.
function PlayerData.memoryStore()
	local data: { [string]: string } = {}
	local store = {}
	function store.UpdateAsync(_self, key: string, transform: (any, any) -> any): any
		local cur = data[key] and HttpService:JSONDecode(data[key]) or nil
		local new = transform(cur, nil)
		if new == nil then
			return nil
		end
		data[key] = HttpService:JSONEncode(new)
		return HttpService:JSONDecode(data[key])
	end
	return store
end

local Session = {}
Session.__index = Session

-- One per server. `store` needs UpdateAsync(key, transform); `now` gives os.time-style seconds.
function PlayerData.newSession(store: any, job: string, now: () -> number, sleep: (number) -> ())
	return setmetatable({ store = store, job = job, now = now, sleep = sleep, tokens = {}, uids = {} }, Session)
end

-- Returns "ready", "locked", "failed" or "left" (`alive` returned false while waiting on a lock).
function Session.load(self: any, key: string, userId: number?, alive: (() -> boolean)?): (string, Profile?)
	local token = HttpService:GenerateGUID(false)
	local errors, locks = 0, 0
	local deadline: number? = nil -- when the first lease seen runs out, plus slack
	while true do
		local status, out, exp = "ready", nil, 0
		local ok, err = pcall(function()
			self.store:UpdateAsync(key, function(rec: any)
				local t = self.now()
				if rec ~= nil and (type(rec) ~= "table" or type(rec.v) ~= "number" or rec.v > PlayerData.SCHEMA) then
					status = "newer" -- an unknown or newer shape: never overwrite it
					return nil
				end
				if rec and rec.lease and rec.lease.exp > t and rec.lease.token ~= token then
					status, exp = "locked", rec.lease.exp
					return nil
				end
				rec = rec or { v = PlayerData.SCHEMA, data = defaults() }
				rec.lease = { job = self.job, token = token, exp = t + PlayerData.LEASE }
				status, out = "ready", rec.data
				return rec, userId and { userId } or nil
			end)
		end)
		if ok and status == "ready" then
			local data = out :: any
			PlayerData.migrate(data)
			reconcile(data, defaults() :: any)
			self.tokens[key] = token
			self.uids[key] = userId
			return "ready", data
		elseif ok and status == "newer" then
			warn(("[PlayerData] %s has an unknown or newer schema; not loading"):format(key))
			return "failed", nil
		elseif ok then
			locks += 1
			deadline = deadline or math.min(exp, self.now() + PlayerData.LEASE) + 2
			if locks >= LOCK_TRIES or self.now() > (deadline :: number) then
				return "locked", nil
			end
			if alive and not alive() then
				return "left", nil
			end
			self.sleep(LOCK_WAIT)
		else
			errors += 1
			warn(("[PlayerData] load %s failed (%d): %s"):format(key, errors, tostring(err)))
			if errors >= ERROR_TRIES then
				return "failed", nil
			end
			self.sleep(0.5 * 2 ^ errors + math.random() * 0.5)
		end
	end
end

-- Reads without taking the lease (tests and support tools).
function Session.peek(self: any, key: string): (boolean, any)
	local seen
	local ok = pcall(function()
		self.store:UpdateAsync(key, function(rec: any)
			seen = rec and rec.data
			return nil
		end)
	end)
	return ok, seen
end

-- Writes data if this session still holds the lease; `release` ends the lease. Returns "ok", "fenced"
-- (another server owns the key, or this key never loaded) or "error" (the store kept failing; the lease
-- is still ours, so the next save retries).
function Session.save(self: any, key: string, data: Profile, release: boolean): string
	local token = self.tokens[key]
	if not token then
		return "fenced"
	end
	local userId = self.uids[key]
	for attempt = 1, 3 do
		local fenced = false
		local ok, err = pcall(function()
			self.store:UpdateAsync(key, function(rec: any)
				if not rec or not rec.lease or rec.lease.token ~= token then
					fenced = true
					return nil
				end
				rec.data = data
				-- Release drops the lease outright, so an autosave still in flight is fenced, not renewed.
				if release then
					rec.lease = nil
				else
					rec.lease.exp = self.now() + PlayerData.LEASE
				end
				return rec, userId and { userId } or nil
			end)
		end)
		if ok then
			if fenced or release then
				self.tokens[key] = nil
			end
			return if fenced then "fenced" else "ok"
		end
		warn(("[PlayerData] save %s failed (%d): %s"):format(key, attempt, tostring(err)))
		if attempt < 3 then
			self.sleep(0.5 * 2 ^ attempt + math.random() * 0.5)
		end
	end
	return "error"
end

-- Player layer -----------------------------------------------------------------------------------

local session: any = nil
local profiles: { [Player]: Profile } = {}
local nextSave: { [Player]: number } = {}
local inFlight = 0 -- release saves still running; BindToClose waits for them

-- Sets the server's session (start() does this; tests pass one over a memory store).
function PlayerData.useSession(s: any)
	session = s
end

local function key(player: Player): string
	return "u" .. player.UserId
end

local function releaseSave(k: string, data: Profile)
	inFlight += 1
	pcall(session.save, session, k, data, true)
	inFlight -= 1
end

-- Waits until every release save in flight has finished, up to `limit` seconds. True when none are left.
function PlayerData.waitForSaves(limit: number): boolean
	local deadline = os.clock() + limit
	while inFlight > 0 and os.clock() < deadline do
		task.wait(0.05)
	end
	return inFlight == 0
end

-- Studio and servers with the DebugIsolatedData attribute use a QA store, so tests never touch live
-- saves. Studio without API access falls back to memory.
local function pickStore(): any
	local isolated = RunService:IsStudio() or workspace:GetAttribute("DebugIsolatedData") == true
	local name = isolated and "PlayerData_QA_v1" or "PlayerData_v1"
	local ok, store = pcall(function()
		return DataStoreService:GetDataStore(name)
	end)
	if ok and RunService:IsStudio() then
		ok = pcall(function()
			store:GetAsync("probe")
		end)
	end
	if not ok then
		warn("[PlayerData] DataStores unavailable (Studio API access off?): saving to memory only")
		return PlayerData.memoryStore()
	end
	return store
end

-- Every coin gain goes through here, so the lifetime total never misses one. Rejects NaN and infinity.
function PlayerData.earn(d: Profile, n: number)
	if n > 0 and n == n and n < math.huge then
		d.coins += n
		d.earned += n
	end
end

function PlayerData.get(player: Player): Profile?
	return profiles[player]
end

-- Yields. Nil when the profile is locked by another server or failed to load; the player is kicked.
function PlayerData.load(player: Player): Profile?
	local status, data = session:load(key(player), player.UserId, function()
		return player.Parent ~= nil
	end)
	if status ~= "ready" then
		if player.Parent then
			player:Kick(if status == "locked" then "Your data is still saving. Rejoin in a minute." else "Data busy, rejoin")
		end
		return nil
	end
	if not player.Parent then -- left while loading
		releaseSave(key(player), data :: Profile)
		return nil
	end
	local d = data :: Profile
	profiles[player] = d
	nextSave[player] = os.clock() + PlayerData.AUTOSAVE * (0.5 + math.random() * 0.5) -- staggered
	return d
end

-- Returns the session's "ok", "fenced" or "error" ("none" with no profile). Purchase receipts are
-- acknowledged only on "ok".
function PlayerData.save(player: Player): string
	local data = profiles[player]
	if not data then
		return "none"
	end
	nextSave[player] = os.clock() + PlayerData.AUTOSAVE
	data.seen = os.time()
	-- "error" keeps the profile: the lease outlives two missed autosaves, so the next one retries.
	local status = session:save(key(player), data, false)
	if status == "fenced" and profiles[player] == data then
		-- Another server owns this player now. Stop playing on a profile that cannot save.
		profiles[player] = nil
		player:Kick("Data in use elsewhere, rejoin")
	end
	return status
end

function PlayerData.release(player: Player)
	local data = profiles[player]
	profiles[player] = nil
	nextSave[player] = nil
	if data then
		data.seen = os.time()
		releaseSave(key(player), data)
	end
end

-- Call once at server start. Game code calls PlayerData.load on PlayerAdded; release is wired here.
function PlayerData.start()
	local job = if game.JobId ~= "" then game.JobId else "studio-" .. HttpService:GenerateGUID(false)
	PlayerData.useSession(PlayerData.newSession(pickStore(), job, os.time, task.wait))
	game:GetService("Players").PlayerRemoving:Connect(PlayerData.release)
	task.spawn(function()
		while true do
			task.wait(1)
			local t = os.clock()
			for player, at in nextSave do
				if t >= at then
					task.spawn(PlayerData.save, player)
				end
			end
		end
	end)
	game:BindToClose(function()
		-- Release whoever is left, then wait for every release in flight, including the ones that
		-- PlayerRemoving started before shutdown (they are no longer in `profiles`).
		for player in profiles do
			task.spawn(PlayerData.release, player)
		end
		PlayerData.waitForSaves(if RunService:IsStudio() then 5 else 25)
	end)
end

return PlayerData
