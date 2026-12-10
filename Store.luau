--!strict
-- Robux purchases: developer products and game passes. The only ProcessReceipt in the place.
--
-- ProcessReceipt is idempotent. A receipt is granted into the live profile together with its purchase
-- id, then the profile is saved. PurchaseGranted goes back only when that save answers "ok"; anything
-- else answers NotProcessedYet and Roblox sends the receipt again. A repeat whose id is already in the
-- profile only saves again, so it can never pay twice.
--
-- Nothing is refused at receipt time: the player paid, so they get it. Refusals (already owned, still
-- loading) happen before the prompt opens.
--
-- Remote "Store": client ("buy", item key); server ("say", text) or ("got", item key).
local MarketplaceService = game:GetService("MarketplaceService")
local Players = game:GetService("Players")

local Catalog = require(game.ReplicatedStorage.Shared.Catalog)
local PlayerData = require(script.Parent.PlayerData)

local Store = {}

-- Set by game code: runs after a grant is saved (update the HUD, apply a pass, use a boost).
Store.onGranted = function(_player: Player, _item: Catalog.Item) end

local RECEIPTS_KEPT = 200 -- purchase ids remembered per player
local REQUEST_GAP = 0.4 -- seconds between accepted client requests
local OWN_RETRIES = 5

local remote: RemoteEvent? = nil
local lastRequest: { [Player]: number } = {}

local function say(player: Player, verb: string, text: string)
	if remote then
		remote:FireClient(player, verb, text)
	end
end

-- Writes what `item` gives into the profile. Pure profile work: no messages, no world changes.
local function grantInto(d: PlayerData.Profile, item: Catalog.Item)
	local st = d.store
	if item.kind == "pass" then
		st.passes[item.key] = true
	elseif item.kind == "pack" then
		st.once[item.key] = true
		PlayerData.earn(d, item.coins or 0)
	else
		st.charges[item.key] = (st.charges[item.key] or 0) + 1
	end
end

-- One purchase. True once it is saved.
local function settle(player: Player, item: Catalog.Item, purchaseId: string): boolean
	local d = PlayerData.get(player)
	if not d then
		return false
	end
	local receipts = d.store.receipts
	local fresh = not table.find(receipts, purchaseId)
	if fresh then
		grantInto(d, item)
		table.insert(receipts, purchaseId)
		while #receipts > RECEIPTS_KEPT do
			table.remove(receipts, 1)
		end
	end
	local status = PlayerData.save(player)
	if status ~= "ok" then
		warn(("[Store] %s for %s saved %s; Roblox will retry"):format(item.key, player.Name, status))
		return false
	end
	if fresh then
		say(player, "got", item.key)
		task.spawn(Store.onGranted, player, item)
	end
	return true
end

local function processReceipt(info: { [string]: any }): Enum.ProductPurchaseDecision
	local player = Players:GetPlayerByUserId(info.PlayerId)
	if not (player and PlayerData.get(player)) then
		return Enum.ProductPurchaseDecision.NotProcessedYet
	end
	local item = Catalog.fromProduct(info.ProductId)
	if not item then
		warn("[Store] receipt for an unknown product " .. tostring(info.ProductId))
		return Enum.ProductPurchaseDecision.NotProcessedYet
	end
	local ok, done = pcall(settle, player, item, tostring(info.PurchaseId))
	if not ok then
		warn("[Store] receipt error: " .. tostring(done))
		return Enum.ProductPurchaseDecision.NotProcessedYet
	end
	return if done then Enum.ProductPurchaseDecision.PurchaseGranted else Enum.ProductPurchaseDecision.NotProcessedYet
end

-- A pass Roblox says this player owns (read on join, or after the purchase prompt).
local function holdPass(player: Player, item: Catalog.Item)
	local d = PlayerData.get(player)
	if not d or d.store.passes[item.key] then
		return
	end
	d.store.passes[item.key] = true
	say(player, "got", item.key)
	task.spawn(Store.onGranted, player, item)
	task.spawn(PlayerData.save, player)
end

-- Why `player` may not buy `item` now, or nil. Checked before the prompt, never at the receipt.
local function refusal(player: Player, item: Catalog.Item): string?
	local d = PlayerData.get(player)
	if not d then
		return "Still loading. Try again in a moment"
	end
	if item.id == 0 then
		return "Coming soon"
	end
	if item.kind == "pass" and d.store.passes[item.key] then
		return "You already have it!"
	end
	if item.kind == "pack" and d.store.once[item.key] then
		return "You already have it!"
	end
	return nil
end

function Store.prompt(player: Player, item: Catalog.Item)
	local why = refusal(player, item)
	if why then
		say(player, "say", why)
		return
	end
	local ok, err = pcall(function()
		if item.kind == "pass" then
			MarketplaceService:PromptGamePassPurchase(player, item.id)
		else
			MarketplaceService:PromptProductPurchase(player, item.id)
		end
	end)
	if not ok then
		warn("[Store] prompt failed: " .. tostring(err))
	end
end

-- Client requests: rate-limited first, then every argument type-checked. Bad input is dropped quietly.
local function onRequest(player: Player, verb: unknown, key: unknown)
	local now = os.clock()
	if now - (lastRequest[player] or -math.huge) < REQUEST_GAP then
		return
	end
	lastRequest[player] = now
	if type(verb) ~= "string" or type(key) ~= "string" or verb ~= "buy" then
		return
	end
	local item = Catalog.get(key)
	if item then
		Store.prompt(player, item)
	end
end

-- The passes this player owns on Roblox, with retries: an unknown answer stays unknown, never "no".
local function loadPasses(player: Player)
	for _, item in Catalog.LIST do
		if item.kind ~= "pass" or item.id == 0 then
			continue
		end
		for attempt = 1, OWN_RETRIES do
			local ok, has = pcall(MarketplaceService.UserOwnsGamePassAsync, MarketplaceService, player.UserId, item.id)
			if ok then
				if has then
					holdPass(player, item)
				end
				break
			end
			if attempt == OWN_RETRIES then
				warn("[Store] couldn't read pass " .. item.key .. ": " .. tostring(has))
				break
			end
			task.wait(2 ^ attempt)
			if not player.Parent then
				return
			end
		end
	end
end

-- Call after PlayerData.load has returned a profile for this player.
function Store.join(player: Player)
	task.spawn(loadPasses, player)
end

function Store.start(storeRemote: RemoteEvent)
	remote = storeRemote
	storeRemote.OnServerEvent:Connect(onRequest)
	MarketplaceService.ProcessReceipt = processReceipt
	MarketplaceService.PromptGamePassPurchaseFinished:Connect(function(player: Player, id: number, bought: boolean)
		local item = Catalog.fromPass(id)
		if not (item and bought) then
			return
		end
		-- The client-side signal is not proof: ask Roblox again before granting.
		local ok, has = pcall(MarketplaceService.UserOwnsGamePassAsync, MarketplaceService, player.UserId, id)
		if ok and has then
			holdPass(player, item)
		end
	end)
	Players.PlayerRemoving:Connect(function(player)
		lastRequest[player] = nil
	end)
end

return Store
