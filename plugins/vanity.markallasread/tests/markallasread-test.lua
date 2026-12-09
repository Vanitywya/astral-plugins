local settings = {}
local requests = {}
local toasts = {}
local confirms = {}
local insert, command, gateway, patch
local inserts = {}
local nodes = {}
local notices = {}
local switches = {}
local timers = 0
local queued = {}

local stores = {}
local guild_list = {}
local stored_guilds = {}

-- astral stops a plugin whose callback runs more than 200,000 Lua instructions. With the
-- debug library (a test-only interpreter build) every callback below runs under that cap.
local BUDGET = 200000
local function budgeted(callback, ...)
	if type(debug) ~= "table" or type(debug.sethook) ~= "function" then
		return callback(...)
	end
	local used = 0
	debug.sethook(function()
		used = used + 1000
		if used > BUDGET then
			debug.sethook()
			error("astral: plugin exceeded its instruction budget", 2)
		end
	end, "", 1000)
	local results = table.pack(pcall(callback, ...))
	debug.sethook()
	if not results[1] then
		error(results[2], 0)
	end
	return table.unpack(results, 2, results.n)
end

local function wrap(callback)
	return function(...)
		return budgeted(callback, ...)
	end
end

local function flush()
	while #queued > 0 do
		table.remove(queued, 1)()
	end
end

local function states_by_channel(list)
	local found = {}
	for _, state in ipairs(list) do
		assert(found[state.channel_id] == nil, "each channel once")
		found[state.channel_id] = state
	end
	return found
end

astral = {
	InsertNodeType = { View = "view", Image = "image", Text = "text" },
	InsertPosition = { Start = "start" },
	Justify = { Center = "center" },
	Align = { Center = "center" },
	Event = { Gateway = "gateway" },
	i18n = {
		t = function(key, data)
			if data and data.channels then return key .. ":" .. data.channels .. "/" .. data.servers end
			if data and data.failed then return key .. ":" .. data.failed end
			if data and data.message then return key .. ":" .. data.message end
			if data and data.depth then return key .. ":" .. data.servers .. "@" .. data.depth end
			if data and data.servers then return key .. ":" .. data.servers end
			return key
		end,
	},
	settings = {
		section = function()
			return {
				switch = function(_self, key, _title, default) switches[key] = default end,
				button = function(_self, key, _title, callback) switches[key] = wrap(callback) end,
			}
		end,
		get = function(key, fallback)
			if settings[key] == nil then return fallback end
			return settings[key]
		end,
		on_change = function() end,
		notice = function(key, _title, options) notices[key] = options.subtitle end,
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
			requests[#requests + 1] = { options = options, callback = wrap(callback) }
		end,
	},
	json = {
		decode = function(body)
			if type(body) == "table" then return body end
			error("bad json")
		end,
	},
	time = { after = function(_ms, callback) timers = timers + 1; queued[#queued + 1] = wrap(callback) end },
	ui = {
		toast = function(_title, content) toasts[#toasts + 1] = content end,
		confirm = function(spec, callback) confirms[#confirms + 1] = { spec = spec, callback = wrap(callback) } end,
		insert = function(selector, build, on_press)
			insert = { selector = selector, build = wrap(build), on_press = wrap(on_press) }
			inserts[#inserts + 1] = insert
		end,
		patch = function(selector, callback) assert(selector == "navigation.server:"); patch = wrap(callback) end,
		node = function(id) return nodes[id] end,
		refresh = function() end,
	},
	commands = { register = function(spec)
		command = { name = spec.name, description = spec.description, execute = wrap(spec.execute) }
	end },
	events = { on = function(event, callback, types)
		assert(event == "gateway" and types[1] == "MESSAGE_CREATE")
		gateway = wrap(callback)
	end },
}

wrap(dofile)(arg[1])

assert(switches.showButton == true and switches.confirm == true and type(switches.markNow) == "function")
assert(command.name == "markallread")
assert(#inserts == 0 and notices.railStatus == "RAIL_WAITING", "no button until the server list is found")

-- The server list: rail(50) > [dm(51), separator(52), wrap(53)>icon 101, wrap(54)>icon 102,
-- folder(60) > folder list(61) > [wrap(62)>icon 103, wrap(63)>icon 104, wrap(64)>icon 105]].
-- The folder holds more icons than the top level, so a simple vote would pick it.
nodes[40] = { id = 40, children = { 50 } }
nodes[50] = { id = 50, parent = 40, children = { 51, 52, 53, 54, 60 } }
nodes[51] = { id = 51, parent = 50, children = {} }
nodes[52] = { id = 52, parent = 50, children = {} }
nodes[53] = { id = 53, parent = 50, children = { 101 } }
nodes[54] = { id = 54, parent = 50, children = { 102 } }
nodes[60] = { id = 60, parent = 50, children = { 61 } }
nodes[61] = { id = 61, parent = 60, children = { 62, 63, 64 } }
nodes[62] = { id = 62, parent = 61, children = { 103 } }
nodes[63] = { id = 63, parent = 61, children = { 104 } }
nodes[64] = { id = 64, parent = 61, children = { 105 } }
for icon, wrapper in pairs({ [101] = 53, [102] = 54, [103] = 62, [104] = 63, [105] = 64 }) do
	nodes[icon] = { id = icon, parent = wrapper, identifier = "navigation.server:" .. icon, children = {} }
end
for _, icon in ipairs({ 103, 104, 105, 101, 102 }) do
	assert(patch({ node = icon, key = tostring(icon) }) == nil, "icons are left alone")
end
assert(#inserts == 0, "the search waits for the list to finish drawing")
flush()
assert(#inserts == 1 and insert.selector.id == "navigation.server:" and insert.selector.path == "^^")
assert(notices.railStatus == "RAIL_FOUND:5@2")

-- Only the list gets the button: not the folder list ^^ from a foldered icon lands on.
local button = insert.build({ node = 50 })
assert(button.action == "mark_all" and button.position == "start" and button.children[1].text == "RAIL_BUTTON")
assert(insert.build({ node = 61 }) == nil and insert.build({ node = 60 }) == nil and insert.build({}) == nil)
settings.showButton = false
assert(insert.build({ node = 50 }) == nil)
settings.showButton = nil

-- Once found, redraws don't search again; a new list (after Discord rebuilds it) does.
patch({ node = 101 })
flush()
assert(#inserts == 1)
nodes[50] = nil
nodes[70] = { id = 70, parent = 40, children = { 53, 54, 52 } }
nodes[53].parent, nodes[54].parent = 70, 70
patch({ node = 101 })
patch({ node = 102 })
flush()
assert(#inserts == 1, "same depth: no second insert")
assert(insert.build({ node = 70 }) ~= nil and insert.build({ node = 50 }) == nil)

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
flush()
assert(#requests == 0)

insert.on_press({}, "mark_all")
confirms[2].callback(true)
flush()
assert(toasts[1] == "WORKING")
assert(#requests == 1 and requests[1].options.path == "/read-states/ack-bulk")
local states = states_by_channel(requests[1].options.body.read_states)
assert(#requests[1].options.body.read_states == 2)
assert(states["100"].message_id == "7000" and states["100"].read_state_type == 0)
assert(states["200"].message_id == "6000", "older gateway ids don't win")

-- A second press while running is refused.
switches.markNow()
confirms[#confirms].callback(true)
assert(toasts[#toasts] == "ALREADY_RUNNING")

requests[1].callback({ ok = true, status = 204 })
assert(toasts[#toasts] == "DONE:2/2")

-- Without confirmation, a crowded server (200 stored rows) is fetched from the API, and
-- 252 channels go out in three batches, retrying once after a rate limit.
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
flush()
assert(#requests == 1 and requests[1].options.path == "/guilds/30/channels")
local api_channels = { { id = "999", type = 0, last_message_id = "1" } } -- not viewable
for index = 1, 50 do
	local id = tostring(5000 + index)
	api_channels[#api_channels + 1] = { id = id, type = 0, last_message_id = "7" .. id }
end
api_channels[#api_channels + 1] = { id = "6000", type = 4, last_message_id = "1" } -- category
requests[1].callback({ ok = true, body = api_channels })
flush()
-- 200 stored + 50 fetched + 2 earlier gateway channels (100, 200) = 252 -> batches of 100, 100, 52.
assert(#requests == 2 and #requests[2].options.body.read_states == 100)
local timers_before = timers
requests[2].callback({ ok = false, status = 429, body = { retry_after = 1.5 } })
assert(timers == timers_before + 1 and #requests == 2, "waits before retrying")
flush()
assert(#requests == 3 and requests[3].options.body.read_states[1].channel_id == requests[2].options.body.read_states[1].channel_id)
requests[3].callback({ ok = true, status = 204 })
assert(#requests == 4 and #requests[4].options.body.read_states == 100)
requests[4].callback({ ok = false, status = 500 })
assert(#requests == 5 and #requests[5].options.body.read_states == 52)
local sent = {}
for batch = 3, 5 do
	for _, state in ipairs(requests[batch].options.body.read_states) do
		sent[#sent + 1] = state
	end
end
local all = states_by_channel(sent)
assert(all["999"] == nil and all["6000"] == nil and all["5001"] and all["1001"] and all["100"])
requests[5].callback({ ok = true, status = 204 })
assert(toasts[#toasts] == "PARTLY_FAILED:1")

-- Nothing to mark.
guild_list = {}
stores = {}
requests = {}
-- Channels seen over the gateway would still count, so start a fresh plugin state.
wrap(dofile)(arg[1])
settings.confirm = false
command.execute({}, {})
flush()
assert(#requests == 0 and toasts[#toasts] == "NOTHING")

-- A big account: 150 servers x 190 channels. Every callback stays inside astral's
-- instruction budget (the 0.0.3 version ran out here and astral stopped it).
guild_list = {}
stores = {}
for server = 1, 150 do
	local guild_id = tostring(100000 + server)
	guild_list[server] = { id = guild_id, name = "S" .. server }
	local rows = {}
	for channel = 1, 190 do
		local id = guild_id .. string.format("%03d", channel)
		rows[channel] = { key = guild_id .. ":" .. id, value = { id = id, guild_id = guild_id, type = 0, last_message_id = id .. "9" } }
	end
	stores[guild_id] = rows
end
requests = {}
wrap(dofile)(arg[1])
settings.confirm = false
command.execute({}, {})
flush()
local acked = 0
local index = 1
while requests[index] do
	assert(requests[index].options.path == "/read-states/ack-bulk")
	acked = acked + #requests[index].options.body.read_states
	requests[index].callback({ ok = true, status = 204 })
	flush()
	index = index + 1
end
assert(acked == 150 * 190 and toasts[#toasts] == "DONE:28500/150", toasts[#toasts])

-- Older astral builds without astral.discord.guilds: servers come from the stored guilds table.
astral.discord.guilds = nil
stored_guilds = { { key = "40", value = { id = "40", name = "Stored" } }, { key = "x", value = {} } }
stores = { ["40"] = { { key = "40:400", value = { id = "400", guild_id = "40", type = 0, last_message_id = "123" } } } }
requests = {}
wrap(dofile)(arg[1])
settings.confirm = false
command.execute({}, {})
flush()
assert(#requests == 1 and #requests[1].options.body.read_states == 1)
assert(requests[1].options.body.read_states[1].channel_id == "400")
requests[1].callback({ ok = true, status = 204 })
assert(toasts[#toasts] == "DONE:1/1")

-- Snowflake ordering without astral.snowflake: longer ids are newer.
gateway({ type = "MESSAGE_CREATE", data = { id = "99", channel_id = "400", guild_id = "40" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "1000", channel_id = "400", guild_id = "40" } })
requests = {}
command.execute({}, {})
flush()
assert(requests[1].options.body.read_states[1].message_id == "1000")
requests[1].callback({ ok = true, status = 204 })

-- An error is shown as a toast and the plugin keeps working (astral would otherwise stop it
-- and remove the button).
local real_scan = astral.discord.stored_scan
astral.discord.stored_scan = function() error("store unavailable") end
command.execute({}, {})
flush()
assert(toasts[#toasts]:find("^ERROR:.*store unavailable"), toasts[#toasts])
astral.discord.stored_scan = real_scan
requests = {}
command.execute({}, {})
flush()
assert(#requests == 1, "not stuck as already running")

print("markallasread ok")
