local settings = {}
local acks = {}
local gets = {}
local dispatched = {}
local toasts = {}
local confirms = {}
local insert, command, gateway, patch
local inserts = {}
local nodes = {}
local notices = {}
local switches = {}
local timers = 0
local tasks = {}
local sequence = 0
local now = 1700000000000

-- A fake Discord: API answers come back asynchronously, like on a phone; the on-device
-- cache answers at once.
local api_guilds = {}
local api_channels = {}
local rate_limited = {}
local silent = {}
local cached_guilds = {}
local stored_guilds = {}
local stored_channels = {}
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

-- A clock for astral.time.after: tasks run in due order, moving `now` forward.
local function schedule(delay, callback)
	sequence = sequence + 1
	local task = { due = now + delay, sequence = sequence, callback = callback }
	tasks[#tasks + 1] = task
	return task
end

-- Runs everything due within `window` ms (5 s by default: replies and short retries, but not
-- a 15 s request deadline unless asked for).
local function flush(window)
	local deadline = now + (window or 5000)
	while true do
		local best, position = nil, nil
		for index, task in ipairs(tasks) do
			if not best or task.due < best.due or (task.due == best.due and task.sequence < best.sequence) then
				best, position = task, index
			end
		end
		if not best or best.due > deadline then
			return
		end
		table.remove(tasks, position)
		if best.due > now then
			now = best.due
		end
		best.callback()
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

local function newer_id(left, right)
	if #left ~= #right then return #left > #right end
	return left > right
end

-- What Discord ends up with: per channel, the newest message acked (a channel is acked again
-- only when a newer message turns up); 	otal counts distinct channels.
local function acked_states()
	local found, total = {}, 0
	for _, request in ipairs(acks) do
		if request.answered == "ok" then
			for _index, state in ipairs(request.options.body.read_states) do
				local known = found[state.channel_id]
				if not known then
					total = total + 1
				end
				if not known or newer_id(state.message_id, known.message_id) then
					found[state.channel_id] = state
				end
			end
		end
	end
	return found, total
end

local function local_acks()
	local found = {}
	for _, event in ipairs(dispatched) do
		assert(event.kind == "MESSAGE_ACK")
		found[event.data.channel_id] = event.data
	end
	return found
end

-- Answers every ack-bulk request with 204 (or `reply(request)`) until the run ends.
local function accept_all(reply)
	local index = 1
	while true do
		flush()
		local request = acks[index]
		if not request then
			return
		end
		local response = reply and reply(request) or { ok = true, status = 204 }
		request.answered = response.ok and "ok" or tostring(response.status)
		request.callback(response)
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
			if data and data.failed then return key .. ":" .. data.failed end
			if data and data.message then return key .. ":" .. data.message end
			if data and data.depth then return key .. ":" .. data.servers .. "@" .. data.depth end
			if data and data.chain then return key .. ":" .. data.chain end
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
			assert(limit == 200)
			if table_name == "guilds" then
				return stored_guilds
			end
			assert(table_name == "channels")
			return stored_channels[prefix] or {}
		end,
		permissions = function(_guild, _user, channel)
			return hidden[channel] and 0 or 0x400
		end,
		request = function(options, callback)
			if (options.method or "GET") == "GET" then
				gets[#gets + 1] = options.path
				if not silent[options.path] then
					schedule(5, wrap(function() callback(answer(options.path)) end))
				end
			else
				assert(options.method == "POST" and options.path == "/read-states/ack-bulk")
				acks[#acks + 1] = { options = options, callback = wrap(callback) }
			end
		end,
	},
	gateway = {
		dispatch = function(kind, data) dispatched[#dispatched + 1] = { kind = kind, data = data } end,
	},
	json = {
		decode = function(body)
			if type(body) == "table" then return body end
			error("bad json")
		end,
	},
	time = {
		now_ms = function() return now end,
		after = function(ms, callback) timers = timers + 1; return schedule(ms, wrap(callback)) end,
		cancel = function(task)
			for index, queued_task in ipairs(tasks) do
				if queued_task == task then table.remove(tasks, index) return end
			end
		end,
	},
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

local function reset_calls()
	acks, gets, tasks, dispatched, toasts, confirms = {}, {}, {}, {}, {}, {}
end

local function fresh_plugin()
	reset_calls()
	wrap(dofile)(arg[1])
end

fresh_plugin()

assert(switches.showButton == true and switches.confirm == false, "no confirmation by default")
assert(type(switches.markNow) == "function" and command.name == "markallread")
assert(#inserts == 0 and notices.railStatus == "RAIL_WAITING", "no button until the server list is found")

-- The server list: column(40) > list(50) > [dm(51), separator(52), wrap(53)>icon 101,
-- wrap(54)>icon 102, folder(60) > folder list(61) > [wrap(62)>icon 103, wrap(63)>icon 104,
-- wrap(64)>icon 105]]. The folder holds more icons than the top level, so a simple vote
-- would pick it. Discord hit-tests inside the list itself, so the button belongs in the
-- column around it (40), never in the list (50).
nodes[30] = { id = 30, type = "view", children = { 40 } }
nodes[40] = { id = 40, type = "view", parent = 30, children = { 50 } }
nodes[50] = { id = 50, type = "list", parent = 40, children = { 51, 52, 53, 54, 60 } }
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
assert(#inserts == 1 and insert.selector.id == "navigation.server:" and insert.selector.path == "^^^")
assert(notices.railStatus == "RAIL_FOUND:5@3")

-- Only the column around the list gets the button: not the list, nor what ^^^ from a
-- foldered icon lands on.
local button = insert.build({ node = 40 })
assert(button.action == "mark_all" and button.position == "start" and button.children[1].text == "RAIL_BUTTON")
assert(insert.build({ node = 50 }) == nil, "never inside the scrolling list")
assert(insert.build({ node = 60 }) == nil and insert.build({ node = 61 }) == nil and insert.build({}) == nil)
settings.showButton = false
assert(insert.build({ node = 40 }) == nil)
settings.showButton = nil

-- Once found, redraws don't search again; when Discord rebuilds the list inside the same
-- column, the button stays in the column.
patch({ node = 101 })
flush()
assert(#inserts == 1)
nodes[50] = nil
nodes[70] = { id = 70, type = "list", parent = 40, children = { 53, 54, 52 } }
nodes[40].children = { 70 }
nodes[53].parent, nodes[54].parent = 70, 70
patch({ node = 101 })
patch({ node = 102 })
flush()
assert(#inserts == 1, "same column: no second insert")
assert(insert.build({ node = 40 }) ~= nil and insert.build({ node = 70 }) == nil)

-- Servers 10 and 20. The on-device cache knows channel 100 (an older last message) and 105
-- (camelCase fields); Discord's API knows the rest. 10 also has a category (4), a channel with
-- no messages, a voice channel (2) and a channel you can't see; 20 is rate limited once.
cached_guilds = { { id = "10" }, { id = "20" } }
stored_channels = {
	["10"] = {
		{ key = "10:100", value = { id = "100", guild_id = "10", type = 0, last_message_id = "4000" } },
		{ key = "10:105", value = { id = "105", guildId = "10", type = 0, lastMessageId = "4500" } },
	},
}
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

-- Newer messages arrive over the gateway; DMs (no guild_id) are ignored.
gateway({ type = "MESSAGE_CREATE", data = { id = "7000", channel_id = "100", guild_id = "10" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "4000", channel_id = "200", guild_id = "20" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "8000", channel_id = "300" } })

-- One tap: no confirmation, no toast, and the cached channels are read on the phone at once,
-- before Discord's API has answered anything.
insert.on_press({}, "mark_all")
assert(#confirms == 0 and #toasts == 0)
local instant = local_acks()
assert(instant["100"] and instant["100"].message_id == "7000", "newest known message, from the gateway")
assert(instant["105"] and instant["105"].message_id == "4500", "camelCase cache fields")
assert(instant["100"].mention_count == 0 and instant["100"].version == now // 1000)
assert(#gets == 1 and gets[1] == "/users/@me/guilds?limit=200", "the API search runs alongside")

-- A double tap does nothing extra.
insert.on_press({}, "mark_all")
assert(#gets == 1 and #confirms == 0)

accept_all()
assert(gets[2] == "/guilds/10/channels" and gets[3] == "/guilds/20/channels")
assert(gets[4] == "/guilds/20/channels", "rate limit waited out")
local acked = acked_states()
local locally = local_acks()
for _, id in ipairs({ "100", "103", "105", "200" }) do
	assert(acked[id] and locally[id], "acked on Discord and on the phone: " .. id)
end
assert(acked["100"].message_id == "7000" and acked["200"].message_id == "6000" and acked["103"].read_state_type == 0)
assert(not acked["101"] and not acked["102"] and not acked["999"] and not locally["999"])
assert(#toasts == 0, "silent when it works")

-- With confirmation turned on, it asks first.
settings.confirm = true
reset_calls()
switches.markNow()
assert(#confirms == 1 and confirms[1].spec.message == "CONFIRM_BODY" and #gets == 0)
confirms[1].callback(false)
flush()
assert(#gets == 0 and #dispatched == 0)
settings.confirm = nil

-- 250 API channels go out as 100, 100, 50 while the search goes on. A rate-limited batch is
-- retried; a rejected batch is split until the one channel Discord refuses is alone.
fresh_plugin()
hidden, stored_channels, cached_guilds = {}, {}, {}
api_guilds = { { id = "30", name = "Big" } }
local big = {}
for index = 1, 250 do
	big[index] = { id = tostring(1000 + index), type = 0, last_message_id = "9" .. (1000 + index) }
end
api_channels = { ["30"] = big }
command.execute({}, {})
flush()
assert(#acks == 1 and #acks[1].options.body.read_states == 100, "one ack request in flight at a time")
local timers_before = timers
acks[1].answered = "429"
acks[1].callback({ ok = false, status = 429, body = { retry_after = 1.5 } })
assert(timers == timers_before + 1, "waits before retrying")
local refused = "1137"
local first_pending = 2
flush()
local index = first_pending
while acks[index] do
	local request = acks[index]
	local has_refused = false
	for _, state in ipairs(request.options.body.read_states) do
		if state.channel_id == refused then has_refused = true end
	end
	if has_refused then
		request.answered = "400"
		request.callback({ ok = false, status = 400 })
	else
		request.answered = "ok"
		request.callback({ ok = true, status = 204 })
	end
	flush()
	index = index + 1
end
local found, total = acked_states()
assert(total == 249 and not found[refused], total)
local alone = false
for _, request in ipairs(acks) do
	local states = request.options.body.read_states
	if #states == 1 and states[1].channel_id == refused then alone = true end
end
assert(alone and toasts[#toasts] == "PARTLY_FAILED:1", toasts[#toasts])

-- A big account: 150 servers x 300 channels, each server's channels in one API answer, plus
-- 200 cached channels in each of the first 50 servers. Every callback stays inside astral's
-- instruction budget, and every channel is acked once, with its newest message.
fresh_plugin()
api_guilds, api_channels, stored_channels, cached_guilds = {}, {}, {}, {}
for server = 1, 150 do
	local guild_id = tostring(100000 + server)
	api_guilds[server] = { id = guild_id }
	local channels = {}
	for channel = 1, 300 do
		local id = guild_id .. string.format("%03d", channel)
		channels[channel] = { id = id, type = 0, last_message_id = id .. "9" }
	end
	api_channels[guild_id] = channels
	if server <= 50 then
		cached_guilds[server] = { id = guild_id }
		local rows = {}
		for channel = 1, 200 do
			local id = guild_id .. string.format("%03d", channel)
			rows[channel] = { key = guild_id .. ":" .. id, value = { id = id, type = 0, last_message_id = id .. "1" } }
		end
		stored_channels[guild_id] = rows
	end
end
command.execute({}, {})
accept_all()
found = acked_states()
local count = 0
for id, state in pairs(found) do
	count = count + 1
	assert(state.message_id == id .. "9", "the newest message wins")
end
assert(count == 150 * 300 and #toasts == 0, count)

-- When Discord's API is unreachable the cached channels are still read.
fresh_plugin()
api_guilds = nil
api_channels = {}
cached_guilds = { { id = "40" } }
stored_channels = { ["40"] = { { key = "40:400", value = { id = "400", type = 0, last_message_id = "123" } } } }
command.execute({}, {})
accept_all()
assert(acked_states()["400"] and local_acks()["400"] and #toasts == 0)

-- Older astral builds without astral.discord.guilds or astral.gateway still work.
fresh_plugin()
astral.discord.guilds = nil
local saved_gateway = astral.gateway
astral.gateway = nil
stored_guilds = { { key = "40", value = { id = "40" } } }
command.execute({}, {})
accept_all()
assert(acked_states()["400"] and #dispatched == 0)
astral.gateway = saved_gateway

-- Snowflake ordering without astral.snowflake: longer ids are newer.
gateway({ type = "MESSAGE_CREATE", data = { id = "99", channel_id = "400", guild_id = "40" } })
gateway({ type = "MESSAGE_CREATE", data = { id = "1000", channel_id = "400", guild_id = "40" } })
reset_calls()
command.execute({}, {})
accept_all()
assert(acked_states()["400"].message_id == "1000")

-- An error is shown as a toast and the plugin keeps working (astral would otherwise stop it
-- and remove the button).
local real_scan = astral.discord.stored_scan
astral.discord.stored_scan = function() error("store unavailable") end
reset_calls()
command.execute({}, {})
flush()
assert(toasts[#toasts]:find("^ERROR:.*store unavailable"), toasts[#toasts])
astral.discord.stored_scan = real_scan
reset_calls()
command.execute({}, {})
accept_all()
assert(acked_states()["400"], "not stuck after an error")

-- A request that never gets an answer (some astral builds don't call back) can't wedge the
-- button: after its deadline the run ends, and the next tap works.
fresh_plugin()
api_guilds = { { id = "40" } }
api_channels = { ["40"] = { { id = "400", type = 0, last_message_id = "777" } } }
silent["/guilds/40/channels"] = true
command.execute({}, {})
assert(local_acks()["400"], "the cached channel is read on the phone at once")
accept_all()
assert(#acks == 0 and #tasks > 0, "a part batch waits while the stuck request runs to its deadline")
flush(20000)
assert(#acks == 1, "after the deadline the run finishes and sends what it found")
accept_all()
assert(acked_states()["400"])
silent["/guilds/40/channels"] = nil
now = now + 5000
reset_calls()
command.execute({}, {})
assert(#dispatched > 0 and #gets == 1, "the next tap runs again")
accept_all()
assert(acked_states()["400"].message_id == "777")

-- A tap while an earlier run is still stuck starts over at once instead of being ignored.
silent["/users/@me/guilds?limit=200"] = true
now = now + 5000
reset_calls()
command.execute({}, {})
assert(#gets == 1)
now = now + 2000
command.execute({}, {})
assert(#gets == 2 and #dispatched >= 2, "a later tap acks again right away")
silent["/users/@me/guilds?limit=200"] = nil
flush(20000)

-- No scrolling list above the icons: the button stays out rather than break taps.
fresh_plugin()
local before_unsafe = #inserts
nodes = {}
nodes[90] = { id = 90, type = "view", children = { 91, 92 } }
nodes[91] = { id = 91, type = "view", parent = 90, children = { 201 } }
nodes[92] = { id = 92, type = "view", parent = 90, children = { 202 } }
nodes[201] = { id = 201, parent = 91, identifier = "navigation.server:201", children = {} }
nodes[202] = { id = 202, parent = 92, identifier = "navigation.server:202", children = {} }
patch({ node = 201 })
patch({ node = 202 })
flush()
assert(#inserts == before_unsafe, "no insert without a list")
assert(notices.railStatus == "RAIL_UNSAFE:view(2)", notices.railStatus)

print("markallasread ok")
