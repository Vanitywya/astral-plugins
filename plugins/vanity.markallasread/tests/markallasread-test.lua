local settings = {}
local acks = {}
local gets = {}
local dispatched = {}
local toasts = {}
local confirms = {}
local insert, command
local inserts = {}
local nodes = {}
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
local read_states = {}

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

-- Per channel, what Discord's servers were told (answered "ok") and `total` distinct channels.
local function acked_states()
	local found, total = {}, 0
	for _, request in ipairs(acks) do
		if request.answered == "ok" then
			for _index, state in ipairs(request.options.body.read_states) do
				if not found[state.channel_id] then
					total = total + 1
				end
				found[state.channel_id] = state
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

local function count(map)
	local total = 0
	for _ in pairs(map) do
		total = total + 1
	end
	return total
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

local function rows_for(guild_id, ids, extra)
	local rows = {}
	for _, id in ipairs(ids) do
		local value = { id = id, guild_id = guild_id, type = 0, last_message_id = id .. "9" }
		for key, field in pairs(extra or {}) do value[key] = field end
		rows[#rows + 1] = { key = guild_id .. ":" .. id, value = value }
	end
	return rows
end

astral = {
	InsertNodeType = { View = "view", Image = "image", Text = "text" },
	InsertPosition = { Start = "start", End = "end" },
	Justify = { Center = "center" },
	Align = { Center = "center" },
	i18n = {
		t = function(key, data)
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
		option = function(value, title) return { value = value, title = title } end,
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
		read_state = function(channel) return read_states[channel] end,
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
		refresh = function() end,
		node = function(id) return nodes[id] end,
	},
	commands = { register = function(spec)
		command = { name = spec.name, description = spec.description, execute = wrap(spec.execute) }
	end },
}

local function reset_calls()
	acks, gets, tasks, dispatched, toasts, confirms = {}, {}, {}, {}, {}, {}
end

local function fresh_plugin()
	reset_calls()
	read_states = {}
	wrap(dofile)(arg[1])
end

fresh_plugin()

assert(switches.showButton == true and switches.confirm == false, "no confirmation by default")
assert(type(switches.markNow) == "function" and command.name == "markallread")
-- The button: inserts into the divider row, reached from the Messages row
-- ("navigation.messages", the same for everyone). Unread DM rows move the divider, so the
-- plugin registers each place it can occupy. Inside the divider, above its line, the list
-- keeps the same rows in the same order (it matches taps to servers by their place among
-- the rows).
assert(#inserts == 6)
for depth = 1, 6 do
	assert(inserts[depth].selector.id == "navigation.messages")
	assert(inserts[depth].selector.path == "^>" .. string.rep("+", depth), depth)
end
-- Layout from a real phone with one unread DM: list #24 > messages #25, DM #27,
-- divider #29 > line #30, server #31. DM rows have no identifier, like the divider.
nodes[24] = { id = 24, type = "list", children = { 25, 27, 29, 31 } }
nodes[25] = { id = 25, type = "stack", identifier = "navigation.messages", parent = 24, children = { 26 } }
nodes[27] = { id = 27, type = "stack", parent = 24, children = { 28 } }
nodes[29] = { id = 29, type = "view", parent = 24, children = { 30 } }
nodes[31] = { id = 31, type = "stack", identifier = "navigation.server:1579213538440912928", parent = 24, children = { 32 } }
local square = inserts[2].build({ node = 29 })
assert(square.position == "start" and not square.absolute, "above the divider's line, taking room inside that row")
-- The square on its own (no full-width wrapper, which the narrow divider squeezed) and no
-- extra margins, so it lines up with the server icons.
assert(not square.fill and square.margin == nil)
assert(inserts[1].build({ node = 27 }) == nil, "never inside a direct-message row")
assert(inserts[2].build({ node = 31 }) == nil, "never inside a server row")
assert(inserts[2].build({ node = 999 }) == nil and inserts[2].build({}) == nil)
assert(square.width == 48 and square.height == 48 and square.radius == 16, "server icon sized")
assert(square.action == "mark_all" and square.label == "BUTTON_LABEL")
assert(square.children[1].icon == "res://ic_mana_double_checkmark")
settings.showButton = false
assert(inserts[2].build({ node = 29 }) == nil)
settings.showButton = nil
-- Servers 10 and 20 are cached; server 20 has no cached channels, so only it is asked of the
-- API (rate limited once). 10 has a category (4), a voice channel (2) and a channel you can't see.
fresh_plugin()
cached_guilds = { { id = "10" }, { id = "20" } }
stored_channels = {
	["10"] = {
		{ key = "10:100", value = { id = "100", guild_id = "10", type = 0, last_message_id = "1009" } },
		{ key = "10:101", value = { id = "101", guild_id = "10", type = 4, last_message_id = "1019" } },
		{ key = "10:103", value = { id = "103", guild_id = "10", type = 2, last_message_id = "1039" } },
		{ key = "10:999", value = { id = "999", guild_id = "10", type = 0, last_message_id = "9999" } },
		{ key = "10:106", value = { id = "106", last_message_id = "1069" } },
	},
}
api_channels = { ["20"] = { { id = "200", type = 5, last_message_id = "2009" }, { id = "201", type = 15, last_message_id = "2019" }, { id = "202", type = 16, last_message_id = "2029" } } }
hidden["999"] = true
rate_limited["/guilds/20/channels"] = true

-- One tap: no confirmation, no toast, every cached channel read on the phone at once with
-- its real latest message, before any request has been answered.
insert = { on_press = wrap(function() end) }
command.execute({}, {})
assert(#confirms == 0 and #toasts == 0)
local instant = local_acks()
assert(count(instant) == 3 and instant["100"] and instant["103"] and instant["106"], count(instant))
assert(instant["100"].message_id == "1009" and instant["100"].mention_count == 0)
assert(instant["100"].version == now // 1000)
assert(not instant["101"] and not instant["999"])
assert(#gets == 1 and gets[1] == "/guilds/20/channels", "only the uncached server is asked of the API")

-- A double tap does nothing extra.
command.execute({}, {})
assert(#gets == 1)

accept_all()
assert(gets[2] == "/guilds/20/channels", "rate limit waited out")
local acked = acked_states()
for _, id in ipairs({ "100", "103", "106", "200", "201", "202" }) do
	assert(acked[id] and acked[id].message_id == id .. "9" and acked[id].read_state_type == 0, id)
	assert(local_acks()[id], id)
end
assert(not acked["101"] and not acked["999"])
assert(#toasts == 0, "silent when it works")

-- Read states are fresher than the channel cache after new messages arrive. They also keep
-- channels already read out of repeat runs, so a later tap doesn't waste its rate limit on
-- the whole account again.
fresh_plugin()
cached_guilds = { { id = "50" } }
stored_channels = {
	["50"] = {
		{ key = "50:500", value = { id = "500", guild_id = "50", type = 0, last_message_id = "1000" } },
		{ key = "50:501", value = { id = "501", guild_id = "50", type = 0, last_message_id = "1000" } },
		{ key = "50:502", value = { id = "502", guild_id = "50", type = 15, last_message_id = "1000" } },
		{ key = "50:503", value = { id = "503", guild_id = "50", type = 11, parent_id = "502", last_message_id = "1002" } },
	},
}
read_states = {
	["500"] = { unread = true, mention_count = 0, last_message_id = "1001" },
	["501"] = { unread = false, mention_count = 0, last_message_id = "1002" },
	["502"] = { unread = false, mention_count = 0, last_message_id = "1000" },
	["503"] = { unread = true, mention_count = 1, last_message_id = "1002" },
}
command.execute({}, {})
accept_all()
assert(acked_states()["500"] and acked_states()["500"].message_id == "1001", "uses the fresh read-state message id")
assert(not acked_states()["501"], "skips a channel Discord already considers read")
assert(acked_states()["502"] and acked_states()["502"].message_id == "1002", "forum parents ack the newest post")
assert(local_acks()["502"] and local_acks()["502"].message_id == "1002")

-- With confirmation turned on, it asks first.
settings.confirm = true
reset_calls()
switches.markNow()
assert(#confirms == 1 and confirms[1].spec.message == "CONFIRM_BODY" and #gets == 0 and #dispatched == 0)
confirms[1].callback(false)
flush()
assert(#gets == 0 and #dispatched == 0)
settings.confirm = nil

-- 250 cached channels go out as 100, 100, 50. A rate-limited batch is retried; a rejected
-- batch is split until the one channel Discord refuses is alone.
fresh_plugin()
hidden = {}
cached_guilds = { { id = "30" } }
local ids = {}
for index = 1, 250 do
	ids[index] = tostring(1000 + index)
end
-- 250 rows is more than one cache scan lists, so keep it under: 199 cached, the rest from the API.
stored_channels = { ["30"] = rows_for("30", { table.unpack(ids, 1, 199) }) }
api_channels = {}
now = now + 10000
command.execute({}, {})
assert(#acks == 1 and #acks[1].options.body.read_states == 100, "the first 100 go out at once")
local timers_before = timers
acks[1].answered = "429"
acks[1].callback({ ok = false, status = 429, body = { retry_after = 1.5 } })
assert(timers > timers_before, "waits before retrying")
local refused = "1137"
flush()
local index = 2
while acks[index] do
	local request = acks[index]
	local has_refused = false
	for _, state in ipairs(request.options.body.read_states) do
		if state.channel_id == refused then has_refused = true end
	end
	request.answered = has_refused and "400" or "ok"
	request.callback(has_refused and { ok = false, status = 400 } or { ok = true, status = 204 })
	flush()
	index = index + 1
end
local found, total = acked_states()
assert(total == 198 and not found[refused], total)
local alone = false
for _, request in ipairs(acks) do
	local states = request.options.body.read_states
	if #states == 1 and states[1].channel_id == refused then alone = true end
end
assert(alone and toasts[#toasts] == "PARTLY_FAILED:1", toasts[#toasts])

-- A full cache page (200 rows) means there may be more: that server is asked of the API too.
fresh_plugin()
stored_channels = { ["30"] = rows_for("30", { table.unpack(ids, 1, 200) }) }
api_channels = { ["30"] = rows_for("30", ids) }
for position, entry in ipairs(api_channels["30"]) do api_channels["30"][position] = entry.value end
command.execute({}, {})
assert(gets[1] == "/guilds/30/channels")
accept_all()
local _, all_250 = acked_states()
assert(all_250 == 250, all_250)

-- A big account: 150 cached servers x 199 cached channels. Every callback stays inside
-- astral's instruction budget, and the whole account is read on the phone within the
-- cache scan, before any request comes back.
fresh_plugin()
cached_guilds, stored_channels, api_channels = {}, {}, {}
for server = 1, 150 do
	local guild_id = tostring(100000 + server)
	cached_guilds[server] = { id = guild_id }
	local server_ids = {}
	for channel = 1, 199 do
		server_ids[channel] = guild_id .. string.format("%03d", channel)
	end
	stored_channels[guild_id] = rows_for(guild_id, server_ids)
end
command.execute({}, {})
flush(100)
assert(count(local_acks()) == 150 * 199, "all read on the phone within a tenth of a second")
accept_all()
local _big, big_total = acked_states()
assert(big_total == 150 * 199 and #toasts == 0, big_total)

-- Nothing cached at all: the server list comes from the API first.
fresh_plugin()
cached_guilds, stored_guilds, stored_channels = {}, {}, {}
api_guilds = { { id = "40" } }
api_channels = { ["40"] = { { id = "400", type = 0, last_message_id = "4009" } } }
command.execute({}, {})
accept_all()
assert(gets[1] == "/users/@me/guilds?limit=200" and acked_states()["400"] and local_acks()["400"])

-- Older astral builds without astral.discord.guilds, read_state or astral.gateway still work.
fresh_plugin()
astral.discord.guilds = nil
local saved_read_state = astral.discord.read_state
astral.discord.read_state = nil
local saved_gateway = astral.gateway
astral.gateway = nil
stored_guilds = { { key = "40", value = { id = "40" } } }
stored_channels = { ["40"] = rows_for("40", { "400" }) }
command.execute({}, {})
accept_all()
assert(acked_states()["400"] and #dispatched == 0)
astral.discord.read_state = saved_read_state
astral.gateway = saved_gateway

-- A request that never gets an answer (some astral builds don't call back) can't wedge the
-- button: after its deadline the run ends, and the next tap works.
fresh_plugin()
stored_channels = { ["40"] = rows_for("40", { "400" }), ["41"] = {} }
stored_guilds = { { key = "40", value = { id = "40" } }, { key = "41", value = { id = "41" } } }
silent["/guilds/41/channels"] = true
command.execute({}, {})
assert(local_acks()["400"], "the cached channel is read on the phone at once")
accept_all()
assert(#acks == 0 and #tasks > 0, "a part batch waits while the stuck request runs to its deadline")
flush(20000)
assert(#acks == 1, "after the deadline the run finishes and sends what it found")
accept_all()
assert(acked_states()["400"])
now = now + 5000
reset_calls()
command.execute({}, {})
assert(#dispatched > 0, "the next tap runs again")

-- A tap while an earlier run is still stuck starts over at once instead of being ignored.
now = now + 2000
local before = #dispatched
command.execute({}, {})
assert(#dispatched > before, "a later tap reads again right away")
silent["/guilds/41/channels"] = nil
flush(20000)

-- An error is shown as a toast and the plugin keeps working (astral would otherwise stop it
-- and remove the button).
local real_scan = astral.discord.stored_scan
astral.discord.stored_scan = function() error("store unavailable") end
now = now + 5000
reset_calls()
command.execute({}, {})
flush()
assert(toasts[#toasts]:find("^ERROR:.*store unavailable"), toasts[#toasts])
astral.discord.stored_scan = real_scan
now = now + 5000
reset_calls()
command.execute({}, {})
accept_all()
assert(acked_states()["400"], "not stuck after an error")

print("markallasread ok")
