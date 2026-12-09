local settings = {}
local acks = {}
local gets = {}
local dispatched = {}
local toasts = {}
local confirms = {}
local insert, command, patch
local inserts = {}
local nodes = {}
local notices = {}
local switches = {}
local choices = {}
local sheets = {}
local copied = nil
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
		local value = { id = id, guild_id = guild_id, type = 0 }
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
				choice = function(_self, key, _title, options, default)
					choices[key] = { options = options, default = default }
				end,
			}
		end,
		get = function(key, fallback)
			if settings[key] == nil then return fallback end
			return settings[key]
		end,
		on_change = function() end,
		option = function(value, title) return { value = value, title = title } end,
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
		copy = function(text) copied = text end,
		sheet = function(spec, handler)
			local handle = { spec = spec, handler = wrap(handler) }
			sheets[#sheets + 1] = handle
			return handle
		end,
		build = {
			text = function(text) return { type = "text", text = text } end,
			code = function(text) return { type = "code", text = text } end,
			buttons = function(entries) return { type = "buttons", buttons = entries } end,
		},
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
	wrap(dofile)(arg[1])
end

local function snowflake_at(milliseconds)
	return string.format("%d", (milliseconds - 1420070400000) << 22)
end

fresh_plugin()

assert(switches.showButton == true and switches.confirm == false, "no confirmation by default")
assert(type(switches.markNow) == "function" and command.name == "markallread")
assert(#inserts == 0 and notices.railStatus == "RAIL_WAITING", "no button until the server list is found")

-- The server list: list(50) > [messages(51) > icon(55), separator(52), wrap(53)>icon 101,
-- wrap(54)>icon 102, folder(60) > folder list(61) > [wrap(62)>icon 103, wrap(63)>icon 104,
-- wrap(64)>icon 105]]. The folder holds more icons than the top level, so a simple vote
-- would pick it.
nodes[40] = { id = 40, type = "view", children = { 50 } }
nodes[50] = { id = 50, type = "list", parent = 40, children = { 51, 52, 53, 54, 60 } }
nodes[51] = { id = 51, parent = 50, children = { 55 } }
nodes[55] = { id = 55, parent = 51, type = "image", children = {} }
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
-- By default the button floats on the divider (52), the last item above the first server:
-- an empty gap, so it covers neither the Messages icon nor a server. ^^ to the list, then
-- > to its first child and + to the next.
assert(#inserts == 1 and insert.selector.id == "navigation.server:" and insert.selector.path == "^^>+")
assert(notices.railStatus == "RAIL_FOUND:5@2")

-- Only that item gets the button. It floats (absolute: no layout room, so no icon moves),
-- added last so it draws on top.
local button = insert.build({ node = 52 })
assert(button.action == "mark_all" and button.children[1].text == "RAIL_BUTTON")
assert(button.absolute == true and button.position == "end" and button.fill == true, "floating, no layout room")
assert(button.height <= 16, "fits the gap above the servers")
assert(insert.build({ node = 50 }) == nil and insert.build({ node = 51 }) == nil)
assert(insert.build({ node = 61 }) == nil and insert.build({}) == nil)
settings.showButton = false
assert(insert.build({ node = 52 }) == nil)
settings.showButton = nil

-- Once found, redraws don't search again; a list Discord rebuilds is found again, here with
-- no Messages button, only the divider above the servers.
patch({ node = 101 })
flush()
assert(#inserts == 1)
nodes[50], nodes[51] = nil, nil
nodes[70] = { id = 70, type = "list", parent = 40, children = { 52, 53, 54 } }
nodes[53].parent, nodes[54].parent, nodes[52].parent = 70, 70, 70
patch({ node = 101 })
patch({ node = 102 })
flush()
assert(#inserts == 2 and insert.selector.path == "^^>", insert.selector.path)
assert(insert.build({ node = 52 }) ~= nil and insert.build({ node = 53 }) == nil)

-- "Over the Messages button": the first item above the servers.
settings.buttonPlace = "top"
fresh_plugin()
nodes[70] = nil
nodes[50] = { id = 50, type = "list", parent = 40, children = { 51, 52, 53, 54, 60 } }
nodes[51] = { id = 51, parent = 50, children = { 55 } }
nodes[52].parent, nodes[53].parent, nodes[54].parent = 50, 50, 50
patch({ node = 101 })
patch({ node = 102 })
flush()
assert(insert.selector.path == "^^>" and insert.build({ node = 51 }) ~= nil and insert.build({ node = 52 }) == nil)
settings.buttonPlace = nil

assert(choices.buttonPlace.default == "between" and choices.buttonPlace.options[2].value == "top" and choices.buttonPlace.options[3].value == "bottom")

-- The layout of the list is captured for the diagnostics sheet and can be copied.
switches.layout()
local layout = sheets[#sheets]
assert(layout.spec.items[2].text:find("(list)", 1, true) and layout.spec.items[2].text:find("id=navigation.server:", 1, true))
layout.handler("copy")
assert(copied and copied:find("list #50", 1, true) and copied:find("(list's parent)", 1, true), copied)

-- "Bottom": the button floats at the end of the list itself.
settings.buttonPlace = "bottom"
fresh_plugin()
nodes[80] = { id = 80, type = "list", children = { 81, 82 } }
nodes[81] = { id = 81, parent = 80, children = { 201 } }
nodes[82] = { id = 82, parent = 80, children = { 202 } }
nodes[201] = { id = 201, parent = 81, identifier = "navigation.server:201", children = {} }
nodes[202] = { id = 202, parent = 82, identifier = "navigation.server:202", children = {} }
patch({ node = 201 })
patch({ node = 202 })
flush()
assert(insert.selector.path == "^^" and notices.railStatus == "RAIL_FOUND_BOTTOM:2@2")
local bottom = insert.build({ node = 80 })
assert(bottom and bottom.position == "end" and bottom.absolute == true)
settings.buttonPlace = nil

-- A list with only servers at the top: the button floats at the start of the list.
fresh_plugin()
nodes = {}
nodes[80] = { id = 80, type = "list", children = { 81, 82 } }
nodes[81] = { id = 81, parent = 80, children = { 201 } }
nodes[82] = { id = 82, parent = 80, children = { 202 } }
nodes[201] = { id = 201, parent = 81, identifier = "navigation.server:201", children = {} }
nodes[202] = { id = 202, parent = 82, identifier = "navigation.server:202", children = {} }
patch({ node = 201 })
patch({ node = 202 })
flush()
assert(insert.selector.path == "^^")
button = insert.build({ node = 80 })
assert(button and button.position == "start" and button.absolute == true)

-- Servers 10 and 20 are cached; server 20 has no cached channels, so only it is asked of the
-- API (rate limited once). 10 has a category (4), a voice channel (2) and a channel you can't see.
fresh_plugin()
cached_guilds = { { id = "10" }, { id = "20" } }
stored_channels = {
	["10"] = {
		{ key = "10:100", value = { id = "100", guild_id = "10", type = 0 } },
		{ key = "10:101", value = { id = "101", guild_id = "10", type = 4 } },
		{ key = "10:103", value = { id = "103", guild_id = "10", type = 2 } },
		{ key = "10:999", value = { id = "999", guild_id = "10", type = 0 } },
		{ key = "10:106", value = { id = "106" } },
	},
}
api_channels = { ["20"] = { { id = "200", type = 5 }, { id = "201", type = 15 } } }
hidden["999"] = true
rate_limited["/guilds/20/channels"] = true

-- One tap: no confirmation, no toast, every cached channel read on the phone at once with a
-- read marker at this moment, before any request has been answered.
local marker = snowflake_at(now)
insert = { on_press = wrap(function() end) }
command.execute({}, {})
assert(#confirms == 0 and #toasts == 0)
local instant = local_acks()
assert(count(instant) == 3 and instant["100"] and instant["103"] and instant["106"], count(instant))
assert(instant["100"].message_id == marker and instant["100"].mention_count == 0)
assert(instant["100"].version == now // 1000)
assert(not instant["101"] and not instant["999"])
assert(#gets == 1 and gets[1] == "/guilds/20/channels", "only the uncached server is asked of the API")

-- A double tap does nothing extra.
command.execute({}, {})
assert(#gets == 1)

accept_all()
assert(gets[2] == "/guilds/20/channels", "rate limit waited out")
local acked = acked_states()
for _, id in ipairs({ "100", "103", "106", "200" }) do
	assert(acked[id] and acked[id].message_id == marker and acked[id].read_state_type == 0, id)
	assert(local_acks()[id], id)
end
assert(not acked["101"] and not acked["201"] and not acked["999"])
assert(#toasts == 0, "silent when it works")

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
for position, row in ipairs(api_channels["30"]) do api_channels["30"][position] = row.value end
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
api_channels = { ["40"] = { { id = "400", type = 0 } } }
command.execute({}, {})
accept_all()
assert(gets[1] == "/users/@me/guilds?limit=200" and acked_states()["400"] and local_acks()["400"])

-- Older astral builds without astral.discord.guilds or astral.gateway still work.
fresh_plugin()
astral.discord.guilds = nil
local saved_gateway = astral.gateway
astral.gateway = nil
stored_guilds = { { key = "40", value = { id = "40" } } }
stored_channels = { ["40"] = rows_for("40", { "400" }) }
command.execute({}, {})
accept_all()
assert(acked_states()["400"] and #dispatched == 0)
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
