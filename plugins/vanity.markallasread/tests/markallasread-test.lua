local settings = {}
local acks = {}
local gets = {}
local toasts = {}
local confirms = {}
local insert, command, gateway, patch
local inserts = {}
local nodes = {}
local notices = {}
local switches = {}
local timers = 0
local queued = {}

-- A fake Discord API: GET answers come back asynchronously, like on a phone.
local api_guilds = {}
local api_channels = {}
local rate_limited = {}
local cached_guilds = {}
local stored_guilds = {}
local hidden = {}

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

local function answer(path)
	if rate_limited[path] then
		rate_limited[path] = nil
		return { ok = false, status = 429, body = { retry_after = 0.5 } }
	end
	if path == "/users/@me/guilds?limit=200" then
		if api_guilds == nil then
			return { ok = false, status = 500, body = "" }
		end
		return { ok = true, status = 200, body = api_guilds }
	end
	local guild_id = path:match("^/guilds/(%d+)/channels$")
	if guild_id and api_channels[guild_id] then
		return { ok = true, status = 200, body = api_channels[guild_id] }
	end
	return { ok = false, status = 403, body = "" }
end

local function states_by_channel(list)
	local found = {}
	for _, state in ipairs(list) do
		assert(found[state.channel_id] == nil, "each channel once")
		found[state.channel_id] = state
	end
	return found
end

local function all_acked()
	local sent = {}
	for _, request in ipairs(acks) do
		for _index, state in ipairs(request.options.body.read_states) do
			sent[#sent + 1] = state
		end
	end
	return states_by_channel(sent), #sent
end

-- Answers every ack with 204 until the run ends.
local function accept_all()
	local index = 1
	while true do
		flush()
		local request = acks[index]
		if not request then
			return
		end
		request.callback({ ok = true, status = 204 })
		index = index + 1
	end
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
		guilds = function() return cached_guilds end,
		stored_scan = function(table_name, prefix, limit)
			assert(table_name == "guilds" and prefix == "" and limit == 200, "only the server list is read from the store")
			return stored_guilds
		end,
		permissions = function(_guild, _user, channel)
			return hidden[channel] and 0 or 0x400
		end,
		request = function(options, callback)
			if (options.method or "GET") == "GET" then
				gets[#gets + 1] = options.path
				queued[#queued + 1] = wrap(function() callback(answer(options.path)) end)
			else
				assert(options.method == "POST" and options.path == "/read-states/ack-bulk")
				acks[#acks + 1] = { options = options, callback = wrap(callback) }
			end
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

local function fresh_plugin()
	acks, gets, queued = {}, {}, {}
	wrap(dofile)(arg[1])
end

fresh_plugin()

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

-- Two servers from Discord's API. Server 10 has a category (4), a channel with no messages,
-- a voice channel (2, has a text chat) and a channel you can't see; server 20 an announcement
-- channel (5) and is rate limited once.
api_guilds = { { id = "10", name = "A" }, { id = "20", name = "B" } }
api_channels["10"] = {
	{ id = "100", type = 0, last_message_id = "5000" },
	{ id = "101", type = 4, last_message_id = "5001" },
	{ id = "102", type = 0 },
	{ id = "103", type = 2, last_message_id = "5003" },
	{ id = "999", type = 0, last_message_id = "5999" },
}
api_channels["20"] = { { id = "200", type = 5, last_message_id = "6000" } }
hidden["999"] = true
rate_limited["/guilds/20/channels"] = true

-- A newer message arrives over the gateway; DMs (no guild_id) are ignored.
gateway({ type = "MESSAGE_CREATE", data = { id = "7000", channel_id = "100", guild_id = "10" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "4000", channel_id = "200", guild_id = "20" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "8000", channel_id = "300" } })

-- The button asks first.
insert.on_press({}, "mark_all")
assert(#confirms == 1 and confirms[1].spec.message == "CONFIRM_BODY" and #gets == 0)
confirms[1].callback(false)
flush()
assert(#gets == 0)

insert.on_press({}, "mark_all")
confirms[2].callback(true)
assert(toasts[#toasts] == "FINDING")
flush()
assert(gets[1] == "/users/@me/guilds?limit=200" and gets[2] == "/guilds/10/channels")
assert(gets[3] == "/guilds/20/channels" and gets[4] == "/guilds/20/channels", "rate limit waited out")
assert(toasts[#toasts] == "MARKING:3/2")
assert(#acks == 1)
local states = states_by_channel(acks[1].options.body.read_states)
assert(#acks[1].options.body.read_states == 3)
assert(states["100"].message_id == "7000" and states["100"].read_state_type == 0, "newer gateway id wins")
assert(states["103"].message_id == "5003", "voice channels too")
assert(states["200"].message_id == "6000", "older gateway ids don't win")
assert(not states["101"] and not states["102"] and not states["999"])

-- A second press while running is refused.
switches.markNow()
confirms[#confirms].callback(true)
assert(toasts[#toasts] == "ALREADY_RUNNING")

acks[1].callback({ ok = true, status = 204 })
assert(toasts[#toasts] == "DONE:3/2")

-- Without confirmation: 250 channels go out as 100, 100, 50. A rate-limited batch is retried;
-- a rejected batch is split until the channel Discord refuses is found, and only it fails.
settings.confirm = false
fresh_plugin()
hidden = {}
api_guilds = { { id = "30", name = "Big" } }
local big = {}
for index = 1, 250 do
	big[index] = { id = tostring(1000 + index), type = 0, last_message_id = "9" .. (1000 + index) }
end
api_channels = { ["30"] = big }
command.execute({}, {})
flush()
assert(#acks == 1 and #acks[1].options.body.read_states == 100)
local timers_before = timers
acks[1].callback({ ok = false, status = 429, body = { retry_after = 1.5 } })
assert(timers == timers_before + 1 and #acks == 1, "waits before retrying")
flush()
assert(#acks == 2 and #acks[2].options.body.read_states == 100, "the same batch again")
-- The retried batch holds one channel Discord refuses: it is split down to that channel.
local refused = acks[2].options.body.read_states[37].channel_id
local function contains(request, channel)
	for _, state in ipairs(request.options.body.read_states) do
		if state.channel_id == channel then return true end
	end
	return false
end
local accepted = {}
local index = 2
while acks[index] do
	local request = acks[index]
	if contains(request, refused) then
		request.callback({ ok = false, status = 400 })
	else
		for _, state in ipairs(request.options.body.read_states) do
			assert(not accepted[state.channel_id], "no channel is acked twice")
			accepted[state.channel_id] = true
		end
		request.callback({ ok = true, status = 204 })
	end
	flush()
	index = index + 1
end
local accepted_count = 0
for _ in pairs(accepted) do
	accepted_count = accepted_count + 1
end
assert(accepted_count == 249 and not accepted[refused], accepted_count)
local alone = false
for _, request in ipairs(acks) do
	if #request.options.body.read_states == 1 and request.options.body.read_states[1].channel_id == refused then
		alone = true
	end
end
assert(alone, "the refused channel ends up in a batch of its own")
assert(#acks <= 3 + 2 * 7 + 1, "splitting stays small: " .. #acks .. " requests")
assert(toasts[#toasts] == "PARTLY_FAILED:1", toasts[#toasts])

-- Nothing to mark.
fresh_plugin()
api_guilds = {}
api_channels = {}
cached_guilds = {}
stored_guilds = {}
command.execute({}, {})
flush()
assert(#acks == 0 and toasts[#toasts] == "NOTHING")

-- A big account: 150 servers x 300 channels, each server's channels in one API answer.
-- Every callback stays inside astral's instruction budget.
fresh_plugin()
api_guilds, api_channels = {}, {}
for server = 1, 150 do
	local guild_id = tostring(100000 + server)
	api_guilds[server] = { id = guild_id, name = "S" .. server }
	local channels = {}
	for channel = 1, 300 do
		local id = guild_id .. string.format("%03d", channel)
		channels[channel] = { id = id, type = 0, last_message_id = id .. "9" }
	end
	api_channels[guild_id] = channels
end
command.execute({}, {})
accept_all()
local _, total = all_acked()
assert(total == 150 * 300 and toasts[#toasts] == "DONE:45000/150", toasts[#toasts])

-- When the server list request fails, servers come from astral's cache, then the stored table.
fresh_plugin()
api_guilds = nil
api_channels = { ["40"] = { { id = "400", type = 0, last_message_id = "123" } } }
cached_guilds = { { id = "40", name = "Cached" } }
command.execute({}, {})
accept_all()
local acked = all_acked()
assert(acked["400"] and toasts[#toasts] == "DONE:1/1", toasts[#toasts])

fresh_plugin()
astral.discord.guilds = nil
stored_guilds = { { key = "40", value = { id = "40", name = "Stored" } }, { key = "x", value = {} } }
command.execute({}, {})
accept_all()
acked = all_acked()
assert(acked["400"] and toasts[#toasts] == "DONE:1/1", toasts[#toasts])

-- Snowflake ordering without astral.snowflake: longer ids are newer.
gateway({ type = "MESSAGE_CREATE", data = { id = "99", channel_id = "400", guild_id = "40" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "1000", channel_id = "400", guild_id = "40" } })
acks = {}
command.execute({}, {})
accept_all()
acked = all_acked()
assert(acked["400"].message_id == "1000")

-- An error is shown as a toast and the plugin keeps working (astral would otherwise stop it
-- and remove the button).
local real_request = astral.discord.request
astral.discord.request = function() error("network unavailable") end
command.execute({}, {})
flush()
assert(toasts[#toasts]:find("^ERROR:.*network unavailable"), toasts[#toasts])
astral.discord.request = real_request
acks = {}
command.execute({}, {})
accept_all()
assert(toasts[#toasts] == "DONE:1/1", "not stuck as already running")

print("markallasread ok")
