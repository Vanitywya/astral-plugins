local settings = {}
local requests = {}
local toasts = {}
local confirms = {}
local insert, command, gateway
local switches = {}
local timers = 0

local stores = {}
local guild_list = {}
local stored_guilds = {}

astral = {
	InsertNodeType = { View = "view", Image = "image" },
	InsertPosition = { Start = "start" },
	Justify = { Center = "center" },
	Align = { Center = "center" },
	Event = { Gateway = "gateway" },
	i18n = {
		t = function(key, data)
			if data and data.channels then return key .. ":" .. data.channels .. "/" .. data.servers end
			if data and data.failed then return key .. ":" .. data.failed end
			if data and data.servers then return key .. ":" .. data.servers end
			return key
		end,
	},
	settings = {
		section = function()
			return {
				switch = function(_self, key, _title, default) switches[key] = default end,
				button = function(_self, key, _title, callback) switches[key] = callback end,
			}
		end,
		get = function(key, fallback)
			if settings[key] == nil then return fallback end
			return settings[key]
		end,
		on_change = function() end,
	},
	discord = {
		me = function() return "1" end,
		guilds = function() return guild_list end,
		stored_scan = function(table_name, prefix, limit)
			assert(limit == 200)
			if table_name == "guilds" then
				assert(prefix == "")
				return stored_guilds
			end
			assert(table_name == "channels")
			return stores[prefix] or {}
		end,
		permissions = function(_guild, _user, channel)
			if channel == "999" then return 0 end
			return 0x400
		end,
		request = function(options, callback)
			requests[#requests + 1] = { options = options, callback = callback }
		end,
	},
	json = {
		decode = function(body)
			if type(body) == "table" then return body end
			error("bad json")
		end,
	},
	time = { after = function(_ms, callback) timers = timers + 1; callback() end },
	ui = {
		toast = function(_title, content) toasts[#toasts + 1] = content end,
		confirm = function(spec, callback) confirms[#confirms + 1] = { spec = spec, callback = callback } end,
		insert = function(selector, build, on_press) insert = { selector = selector, build = build, on_press = on_press } end,
		refresh = function() end,
	},
	commands = { register = function(spec) command = spec end },
	events = { on = function(event, callback, types)
		assert(event == "gateway" and types[1] == "MESSAGE_CREATE")
		gateway = callback
	end },
}

dofile(arg[1])

assert(switches.showButton == true and switches.confirm == true and type(switches.markNow) == "function")
assert(insert.selector.id == "you_bar_notifications_button" and insert.selector.path == "^")
assert(command.name == "markallread")

-- The button.
local button = insert.build({})
assert(button.action == "mark_all" and button.children[1].icon == "res://ic_mana_double_checkmark")
settings.showButton = false
assert(insert.build({}) == nil)
settings.showButton = nil

-- Two servers in the store; one has a category (type 4) and a channel without messages.
guild_list = { { id = "10", name = "A" }, { id = "20", name = "B" } }
stores["10"] = {
	{ key = "10:100", value = { id = "100", guild_id = "10", type = 0, last_message_id = "5000" } },
	{ key = "10:101", value = { id = "101", guild_id = "10", type = 4, last_message_id = "5001" } },
	{ key = "10:102", value = { id = "102", guild_id = "10", type = 0 } },
}
stores["20"] = {
	{ key = "20:200", value = { id = "200", guild_id = "20", type = 5, last_message_id = "6000" } },
}

-- A newer message arrives over the gateway; DMs (no guild_id) are ignored.
gateway({ type = "MESSAGE_CREATE", data = { id = "7000", channel_id = "100", guild_id = "10" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "4000", channel_id = "200", guild_id = "20" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "8000", channel_id = "300" } })

-- The button asks first.
insert.on_press({}, "mark_all")
assert(#confirms == 1 and confirms[1].spec.message == "CONFIRM_BODY:2" and #requests == 0)
confirms[1].callback(false)
assert(#requests == 0)

insert.on_press({}, "mark_all")
confirms[2].callback(true)
assert(toasts[#toasts] == "WORKING")
assert(#requests == 1 and requests[1].options.path == "/read-states/ack-bulk")
local states = requests[1].options.body.read_states
assert(#states == 2)
assert(states[1].channel_id == "100" and states[1].message_id == "7000" and states[1].read_state_type == 0)
assert(states[2].channel_id == "200" and states[2].message_id == "6000", "older gateway ids don't win")

-- A second press while running is refused.
switches.markNow()
confirms[#confirms].callback(true)
assert(toasts[#toasts] == "ALREADY_RUNNING")

requests[1].callback({ ok = true, status = 204 })
assert(toasts[#toasts] == "DONE:2/2")

-- Without confirmation, a crowded server (200 stored rows) is fetched from the API, and
-- 250 channels go out in three batches, retrying once after a rate limit.
settings.confirm = false
requests = {}
local crowded = {}
for index = 1, 200 do
	local id = tostring(1000 + index)
	crowded[index] = { key = "30:" .. id, value = { id = id, guild_id = "30", type = 0, last_message_id = "9" .. id } }
end
stores["30"] = crowded
guild_list = { { id = "30", name = "Big" } }
command.execute({}, {})
assert(#requests == 1 and requests[1].options.path == "/guilds/30/channels")
local api_channels = { { id = "999", type = 0, last_message_id = "1" } } -- not viewable
for index = 1, 50 do
	local id = tostring(5000 + index)
	api_channels[#api_channels + 1] = { id = id, type = 0, last_message_id = "7" .. id }
end
api_channels[#api_channels + 1] = { id = "6000", type = 4, last_message_id = "1" } -- category
requests[1].callback({ ok = true, body = api_channels })
-- 200 stored + 50 fetched + 2 earlier gateway channels (100, 200) = 252 -> batches of 100, 100, 52.
assert(#requests == 2 and #requests[2].options.body.read_states == 100)
requests[2].callback({ ok = false, status = 429, body = { retry_after = 1.5 } })
assert(timers == 1 and #requests == 3 and requests[3].options.body.read_states[1].channel_id == requests[2].options.body.read_states[1].channel_id)
requests[3].callback({ ok = true, status = 204 })
assert(#requests == 4 and #requests[4].options.body.read_states == 100)
requests[4].callback({ ok = false, status = 500 })
assert(#requests == 5 and #requests[5].options.body.read_states == 52)
for _, state in ipairs(requests[5].options.body.read_states) do
	assert(state.channel_id ~= "999" and state.channel_id ~= "6000")
end
requests[5].callback({ ok = true, status = 204 })
assert(toasts[#toasts] == "PARTLY_FAILED:1")

-- Nothing to mark.
guild_list = {}
stores = {}
requests = {}
-- Channels seen over the gateway would still count, so start a fresh plugin state.
dofile(arg[1])
settings.confirm = false
command.execute({}, {})
assert(#requests == 0 and toasts[#toasts] == "NOTHING")

-- Older astral builds without astral.discord.guilds: servers come from the stored guilds table.
astral.discord.guilds = nil
stored_guilds = { { key = "40", value = { id = "40", name = "Stored" } }, { key = "x", value = {} } }
stores = { ["40"] = { { key = "40:400", value = { id = "400", guild_id = "40", type = 0, last_message_id = "123" } } } }
requests = {}
dofile(arg[1])
settings.confirm = false
command.execute({}, {})
assert(#requests == 1 and #requests[1].options.body.read_states == 1)
assert(requests[1].options.body.read_states[1].channel_id == "400")
requests[1].callback({ ok = true, status = 204 })
assert(toasts[#toasts] == "DONE:1/1")

-- Snowflake ordering without astral.snowflake: longer ids are newer.
gateway({ type = "MESSAGE_CREATE", data = { id = "99", channel_id = "400", guild_id = "40" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "1000", channel_id = "400", guild_id = "40" } })
requests = {}
command.execute({}, {})
assert(requests[1].options.body.read_states[1].message_id == "1000")

print("markallasread ok")