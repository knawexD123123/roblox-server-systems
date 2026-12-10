--!strict
-- Every Robux item, by key. `id` is the game pass id (kind "pass") or the developer product id (the
-- other kinds). An id of 0 means the item is not created on Roblox yet, and its prompt is skipped.
export type Kind = "pass" | "charge" | "pack"

export type Item = {
	key: string,
	name: string,
	kind: Kind, -- pass: owned forever; charge: a consumable, saved until used; pack: one-time product
	id: number,
	price: number, -- Robux, for display and analytics only; Roblox charges the real price
	coins: number?, -- coins a pack gives
}

local Catalog = {}

Catalog.LIST = {
	{ key = "vip", name = "VIP", kind = "pass", id = 0, price = 199 },
	{ key = "double_coins", name = "2x Coins", kind = "pass", id = 0, price = 299 },
	{ key = "boost_15m", name = "15-Minute Boost", kind = "charge", id = 0, price = 49 },
	{ key = "starter_pack", name = "Starter Pack", kind = "pack", id = 0, price = 99, coins = 5000 },
} :: { Item }

local byKey: { [string]: Item } = {}
local byProduct: { [number]: Item } = {}
local byPass: { [number]: Item } = {}
for _, item in Catalog.LIST do
	byKey[item.key] = item
	if item.id ~= 0 then
		if item.kind == "pass" then
			byPass[item.id] = item
		else
			byProduct[item.id] = item
		end
	end
end

-- Takes anything (a key straight from a remote) and answers nil for what is not an item key.
function Catalog.get(key: unknown): Item?
	if type(key) ~= "string" then
		return nil
	end
	return byKey[key]
end

function Catalog.fromProduct(id: number): Item?
	return byProduct[id]
end

function Catalog.fromPass(id: number): Item?
	return byPass[id]
end

return Catalog
