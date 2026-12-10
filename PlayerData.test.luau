-- PlayerData session tests against an in-memory store and a fake clock: defaults, lease, fencing,
-- release, failed loads, newer schemas, migrations and shutdown. Never touches a real DataStore.
-- Run in Edit (command bar or a test runner). Returns "ok" or "FAIL" with the reasons.
local PD = require(game.ServerScriptService.PlayerData)

local fails = {}
local function check(ok: any, msg: string)
	if not ok then
		table.insert(fails, msg)
	end
end

local t = 1000
local function now()
	return t
end
local function nosleep() end
local store = PD.memoryStore()
local function session(job: string)
	return PD.newSession(store, job, now, nosleep)
end

-- A new player gets fresh defaults, and no two players share a table.
local A = session("A")
local st, d = A:load("u1")
check(st == "ready", "new key should load ready, got " .. tostring(st))
check(d and d.coins == 0 and d.earned == 0 and d.upgrades.speed == 0, "defaults wrong")
local _, d2 = session("Z"):load("u9")
check(d and d2 and d ~= d2 and d.upgrades ~= d2.upgrades, "defaults must be a fresh table per player")

-- A live lease locks out a second server.
local B = session("B")
check((B:load("u1")) == "locked", "B should be locked out while A's lease is live")

-- Once the lease runs out B takes over, and A's later saves are fenced.
d.coins = 5
check(A:save("u1", d, false) == "ok", "A's save should succeed while it holds the lease")
t += PD.LEASE + 1
local stB, dB = B:load("u1")
check(stB == "ready", "B should load once A's lease ran out, got " .. tostring(stB))
check(dB and dB.coins == 5, "B should see A's last saved coins")
d.coins = 999
check(A:save("u1", d, false) == "fenced", "A's save must be refused after B took the lease")
local _, peek = session("P"):peek("u1")
check(peek and peek.coins == 5, "a refused save must not change stored data")

-- A release save writes the last state and frees the key.
dB.coins = 37
check(B:save("u1", dB, true) == "ok", "release save should succeed")
local stC, dC = session("C"):load("u1")
check(stC == "ready" and dC and dC.coins == 37, "after release a new session should load coins 37")

-- A failed load never becomes a new player, and has no save path.
local broken = { UpdateAsync = function() error("503 DataStore unavailable") end }
local F = PD.newSession(broken, "F", now, nosleep)
check((F:load("u2")) == "failed", "an erroring store should give failed, not a new player")
check(F:save("u2", { coins = 1 }, false) ~= "ok", "a failed load must have no save path")

-- A save from a newer schema is never loaded (or overwritten).
-- lihfolk-ignore: datastore-no-pcall (seeds the in-memory test store, not a DataStore)
store:UpdateAsync("u3", function() return { v = PD.SCHEMA + 1, data = { coins = 50 } } end)
check((session("N"):load("u3")) == "failed", "a newer schema must not load")

-- Old saves gain new fields from defaults, and migrations run once.
-- lihfolk-ignore: datastore-no-pcall (seeds the in-memory test store, not a DataStore)
store:UpdateAsync("u4", function() return { v = PD.SCHEMA, data = { coins = 3 } } end)
local _, dR = session("R"):load("u4")
check(dR and dR.coins == 3 and dR.upgrades and dR.upgrades.capacity == 0, "reconcile failed")
check(dR and type(dR.store.receipts) == "table", "an old profile should gain store.receipts")
check(dR and dR.earned == 3, "migrate should start `earned` at the coins held")

-- A save that errors is not a fence: the token stays and the next save goes through.
do
	local inner = PD.memoryStore()
	local down = false
	local flaky = {
		UpdateAsync = function(_, k, f)
			if down then
				error("502 DataStore down")
			end
			-- lihfolk-ignore: datastore-no-pcall (fake store wrapping the in-memory store; callers pcall it)
			return inner:UpdateAsync(k, f)
		end,
	}
	local S = PD.newSession(flaky, "S", now, nosleep)
	local _, dS = S:load("u6")
	down = true
	check(S:save("u6", dS, false) == "error", "an erroring save should give error, not fenced")
	down = false
	dS.coins = 8
	check(S:save("u6", dS, false) == "ok", "the next save after an outage should still hold the lease")
end

-- A crashed server's lease is waited out; a live one ends "locked"; a player who leaves stops the wait.
do
	local X = session("X")
	X:load("u7") -- X crashes: it never saves or releases
	local start = t
	local Y = PD.newSession(store, "Y", now, function(n) t += n end)
	local stY = Y:load("u7", nil, function() return true end)
	check(stY == "ready", "a load should wait out a dead lease, got " .. tostring(stY))
	check(t - start <= PD.LEASE + 5, "the wait should end soon after the lease runs out")
	local W = session("W")
	local _, dW = W:load("u8")
	local V = PD.newSession(store, "V", now, function(n)
		t += n
		W:save("u8", dW, false)
	end)
	check((V:load("u8", nil, function() return true end)) == "locked", "a live lease should end the wait as locked")
	local Q = PD.newSession(store, "Q", now, function(n) t += n end)
	check((Q:load("u8", nil, function() return false end)) == "left", "a player who left should stop the wait")
end

-- Player layer: an outage keeps the profile; shutdown waits for a release in flight.
do
	local inner = PD.memoryStore()
	local down, slow = false, false
	local st2 = {
		UpdateAsync = function(_, k, f)
			if down then
				error("502 DataStore down")
			end
			if slow then
				task.wait(0.3)
			end
			-- lihfolk-ignore: datastore-no-pcall (fake store wrapping the in-memory store; callers pcall it)
			return inner:UpdateAsync(k, f)
		end,
	}
	PD.useSession(PD.newSession(st2, "L", now, nosleep))
	local kicked = false
	local fake = { UserId = 42, Parent = workspace, Kick = function() kicked = true end }
	local dL = PD.load(fake :: any)
	check(dL ~= nil, "fake player should load")
	down = true
	PD.save(fake :: any)
	check(not kicked and PD.get(fake :: any) ~= nil, "a save that errors must not kick or drop the profile")
	down = false
	if dL then
		dL.coins = 21
	end
	slow = true
	task.spawn(PD.release, fake :: any)
	check(PD.waitForSaves(5), "waitForSaves should report the release finished")
	local _, seen = PD.newSession(inner, "P2", now, nosleep):peek("u42")
	check(seen and seen.coins == 21, "shutdown must wait for a release already in flight")
end

check(PD.AUTOSAVE <= PD.LEASE / 3 and PD.LEASE >= 30, "autosave must be at most a third of the lease")

return if #fails == 0 then "ok" else "FAIL\n" .. table.concat(fails, "\n")
