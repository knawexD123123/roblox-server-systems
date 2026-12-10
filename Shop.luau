--!strict
-- Coin upgrades. The client sends only an upgrade id; the server checks the rate, the id, the level
-- cap and the coins, then applies the purchase. The client never sends a price or a level.
--
-- Remote "Buy": client (upgrade id, optional "max").
local Economy = require(game.ReplicatedStorage.Shared.Economy) -- Economy.cost(id, level): next price, nil at the cap
local PlayerData = require(script.Parent.PlayerData)

local Shop = {}

-- Set by game code: runs after a buy, to put the new level into effect (walk speed, tool size, HUD).
Shop.onBought = function(_player: Player, _id: string, _level: number) end

local RATE = 0.25 -- seconds between accepted buys per player
local MAX_LEVELS = 500 -- bounds one "max" request

local last: { [Player]: number } = {}

-- Pure purchase on a profile, so it can be tested without a player. True when the upgrade was bought.
function Shop.buy(profile: PlayerData.Profile, id: unknown): boolean
	if type(id) ~= "string" then
		return false
	end
	local level = profile.upgrades[id]
	if type(level) ~= "number" then
		return false -- not an upgrade this profile has
	end
	local price = Economy.cost(id, level)
	if not price or profile.coins < price then
		return false
	end
	profile.coins -= price
	profile.upgrades[id] = level + 1
	return true
end

-- Buys every level the coins cover. Each level costs more than the last, so this stops on its own;
-- MAX_LEVELS is a hard bound for one request.
function Shop.buyMax(profile: PlayerData.Profile, id: unknown): number
	local n = 0
	while n < MAX_LEVELS and Shop.buy(profile, id) do
		n += 1
	end
	return n
end

function Shop.onBuy(player: Player, id: unknown, mode: unknown)
	local now = os.clock()
	if now - (last[player] or -math.huge) < RATE then
		return
	end
	last[player] = now
	if type(id) ~= "string" or (mode ~= nil and type(mode) ~= "string") then
		return
	end
	local d = PlayerData.get(player)
	if not d then
		return
	end
	local bought = if mode == "max" then Shop.buyMax(d, id) > 0 else Shop.buy(d, id)
	if bought then
		Shop.onBought(player, id, d.upgrades[id])
	end
end

function Shop.start(buyRemote: RemoteEvent)
	buyRemote.OnServerEvent:Connect(Shop.onBuy)
	game:GetService("Players").PlayerRemoving:Connect(function(player)
		last[player] = nil
	end)
end

return Shop
