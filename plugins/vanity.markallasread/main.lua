local t = astral.i18n.t

local BATCH_SIZE = 100
local SCAN_LIMIT = 200
local STORE_GUILDS_PER_TICK = 2
local API_WORKERS = 4
local MAX_RETRIES = 3
local REQUEST_TIMEOUT_MS = 15000
local DOUBLE_TAP_MS = 1500
local VIEW_CHANNEL = 0x400
-- Channels a read state applies to, as in Vencord's ReadAllNotificationsButton: selectable
-- text-like channels (text, announcement, forum and media), voice/stage text chat and threads.
-- Categories and the like are left out.
local MESSAGE_TYPES = { [0] = true, [2] = true, [5] = true, [10] = true, [11] = true, [12] = true, [13] = true, [15] = true, [16] = true }

local run = nil

-- An error inside an astral callback stops the whole plugin (and removes its button), so
-- every entry point reports errors as a toast instead and leaves the plugin running.
local function safely(callback)
	return function(...)
		local ok, problem = pcall(callback, ...)
		if not ok then
			run = nil
			pcall(astral.ui.toast, t("TITLE"), t("ERROR", { message = tostring(problem) }))
		end
	end
end

-- Only APIs and constants older astral builds have are required here (no astral.snowflake,
-- astral.DispatchType or astral.discord.guilds).

local function is_id(value)
	return type(value) == "string" and value:match("^%d+$") ~= nil
end

local function decoded(response)
	if type(response) ~= "table" then
		return nil
	end
	if type(response.body) == "table" then
		return response.body
	end
	local ok, value = pcall(astral.json.decode, response.body or "")
	return ok and value or nil
end

local function retry_delay(response)
	local body = decoded(response)
	local seconds = type(body) == "table" and tonumber(body.retry_after) or 2
	return math.floor(math.max(seconds, 0.5) * 1000)
end

-- Wraps a request callback so it runs exactly once: with the response, or with nil when no
-- response arrives in time (some astral builds never call back for a request that fails).
local function with_deadline(callback)
	local settled = false
	local timer = astral.time.after(REQUEST_TIMEOUT_MS, safely(function()
		if not settled then
			settled = true
			callback(nil)
		end
	end))
	return safely(function(response)
		if settled then
			return
		end
		settled = true
		if timer ~= nil and type(astral.time.cancel) == "function" then
			pcall(astral.time.cancel, timer)
		end
		callback(response)
	end)
end

-- GETs a Discord API path as the signed-in account, waiting out rate limits, then calls
-- `done(decoded_body_or_nil)`.
local function get(path, done, retries)
	retries = retries or 0
	astral.discord.request({ method = "GET", path = path }, with_deadline(function(response)
		local status = type(response) == "table" and response.status or 0
		if status == 429 and retries < MAX_RETRIES then
			astral.time.after(retry_delay(response), safely(function()
				get(path, done, retries + 1)
			end))
			return
		end
		done(type(response) == "table" and response.ok and decoded(response) or nil)
	end))
end

local function cached_guild_ids()
	local ids = {}
	if type(astral.discord.guilds) == "function" then
		for _, guild in ipairs(astral.discord.guilds() or {}) do
			if type(guild) == "table" and is_id(guild.id) then
				ids[#ids + 1] = guild.id
			end
		end
		if #ids > 0 then
			return ids
		end
	end
	for _, row in ipairs(astral.discord.stored_scan("guilds", "", SCAN_LIMIT) or {}) do
		local guild = type(row) == "table" and row.value or nil
		local id = type(guild) == "table" and guild.id or (type(row) == "table" and row.key)
		if is_id(id) then
			ids[#ids + 1] = id
		end
	end
	return ids
end

local function can_view(guild_id, channel_id)
	if not guild_id or type(astral.discord.permissions) ~= "function" then
		return true
	end
	local me = astral.discord.me()
	local bits = me and astral.discord.permissions(guild_id, me, channel_id)
	bits = math.tointeger(tonumber(bits))
	return bits == nil or (bits & VIEW_CHANNEL) ~= 0
end

-- astral 0.2.0 adds read_state, which follows gateway message creates; the channel cache
-- can keep an older last_message_id, so prefer it whenever the runtime has it.
local function read_state(channel_id)
	if type(astral.discord.read_state) ~= "function" then
		return nil
	end
	local ok, state = pcall(astral.discord.read_state, channel_id)
	return ok and type(state) == "table" and state or nil
end

-- Tells Discord on this phone that the channel is read, the way it hears about reads from
-- your other devices, so unread dots and badges clear at once (Vencord's BULK_ACK does the
-- same inside the desktop app). The ack-bulk request below makes it stick on Discord's side.
local function ack_locally(channel_id, message_id)
	local gateway = astral.gateway
	if type(gateway) ~= "table" or type(gateway.dispatch) ~= "function" then
		return
	end
	pcall(gateway.dispatch, "MESSAGE_ACK", {
		channel_id = channel_id,
		message_id = message_id,
		version = run.version,
		mention_count = 0,
		flags = 0,
	})
end

-- One press: channels come from Discord's on-device cache at once (and from its API for
-- servers the cache knows nothing about). Each is read on the phone as soon as it's found
-- and queued for ack-bulk, which goes out 100 channels at a time in the background.
local send_next

local function finish_if_done()
	if run and run.sources == 0 and run.head > #run.pending and #run.outbox == 0 and not run.sending then
		local failed = run.failed
		run = nil
		if failed > 0 then
			astral.ui.toast(t("TITLE"), t("PARTLY_FAILED", { failed = failed }))
		end
	end
end

local function pump()
	if not run then
		return
	end
	while #run.pending - run.head + 1 >= BATCH_SIZE or (run.sources == 0 and run.head <= #run.pending) do
		local last = math.min(run.head + BATCH_SIZE - 1, #run.pending)
		run.outbox[#run.outbox + 1] = { first = run.head, last = last }
		run.head = last + 1
	end
	if not run.sending then
		send_next()
	end
	finish_if_done()
end

local function send(batch, retries)
	local current = run
	local states = {}
	for index = batch.first, batch.last do
		states[#states + 1] = current.pending[index]
	end
	current.sending = true
	astral.discord.request({
		method = "POST",
		path = "/read-states/ack-bulk",
		body = { read_states = states },
	}, with_deadline(function(response)
		if run ~= current then
			return
		end
		local status = type(response) == "table" and response.status or 0
		if status == 429 and retries < MAX_RETRIES then
			astral.time.after(retry_delay(response), safely(function()
				if run == current then
					send(batch, retries + 1)
				end
			end))
			return
		end
		if not (type(response) == "table" and response.ok) then
			if status >= 400 and status < 500 and batch.last > batch.first then
				-- Split a rejected batch so one channel Discord refuses doesn't keep the rest unread.
				local middle = (batch.first + batch.last) // 2
				table.insert(current.outbox, 1, { first = middle + 1, last = batch.last })
				table.insert(current.outbox, 1, { first = batch.first, last = middle })
			else
				current.failed = current.failed + (batch.last - batch.first + 1)
			end
		end
		current.sending = false
		send_next()
		finish_if_done()
	end))
end

send_next = function()
	if not run or run.sending or #run.outbox == 0 then
		return
	end
	send(table.remove(run.outbox, 1), 0)
end

local function newer_id(left, right)
	return #left > #right or (#left == #right and left > right)
end

local function queue(channel_id, message_id)
	if not run or not is_id(channel_id) or not is_id(message_id) then
		return
	end
	local index = run.pending_index[channel_id]
	if index then
		local pending = run.pending[index]
		if pending.message_id ~= message_id and newer_id(message_id, pending.message_id) then
			pending.message_id = message_id
			ack_locally(channel_id, message_id)
		end
		return
	end
	run.pending_index[channel_id] = #run.pending + 1
	ack_locally(channel_id, message_id)
	run.pending[#run.pending + 1] = { channel_id = channel_id, message_id = message_id, read_state_type = 0 }
end

local function offer(guild_id, channel)
	if not run or type(channel) ~= "table" or not is_id(channel.id) or run.seen[channel.id] then
		return
	end
	local kind = channel.type
	if kind ~= nil and not MESSAGE_TYPES[kind] then
		return
	end
	if kind == 15 or kind == 16 then
		run.parent_types[channel.id] = kind
	end
	if not can_view(guild_id, channel.id) then
		return
	end
	local state = read_state(channel.id)
	if type(state) == "table" and state.unread ~= true and (tonumber(state.mention_count) or 0) == 0 then
		return
	end
	local message_id = type(state) == "table" and state.last_message_id or nil
	if not is_id(message_id) then
		message_id = channel.last_message_id
	end
	if not is_id(message_id) then
		return
	end
	-- Forum/media parents can keep an older last_message_id than their newest post. Ack the
	-- parent to the post thread's id too, or Discord leaves the server badge unread.
	local thread = kind == 10 or kind == 11 or kind == 12
	if thread and is_id(channel.parent_id) then
		local latest = run.thread_latest[channel.parent_id]
		if not latest or newer_id(message_id, latest) then
			run.thread_latest[channel.parent_id] = message_id
		end
	end
	local child_latest = (kind == 15 or kind == 16) and run.thread_latest[channel.id] or nil
	if child_latest and newer_id(child_latest, message_id) then
		message_id = child_latest
	end
	run.seen[channel.id] = true
	queue(channel.id, message_id)
	if thread then
		local parent_id = channel.parent_id
		if run.parent_types[parent_id] == 15 or run.parent_types[parent_id] == 16 then
			queue(parent_id, message_id)
		end
	end
end

local function source_done()
	run.sources = run.sources - 1
	pump()
end

-- Servers the cache has no channels for (or more than it can list) are asked of the API,
-- a few at a time.
local function fetch_api(current, guild_ids)
	local next_index = 0
	local working = math.min(API_WORKERS, #guild_ids)
	local function worker()
		if run ~= current then
			return
		end
		next_index = next_index + 1
		local guild_id = guild_ids[next_index]
		if not guild_id then
			working = working - 1
			if working == 0 then
				source_done()
			end
			return
		end
		get("/guilds/" .. guild_id .. "/channels", function(channels)
			if run ~= current then
				return
			end
			for _, channel in ipairs(type(channels) == "table" and channels or {}) do
				offer(guild_id, channel)
			end
			pump()
			worker()
		end)
	end
	if working == 0 then
		source_done()
		return
	end
	for _ = 1, working do
		worker()
	end
end

-- Discord's on-device cache: every cached channel of every server, a few servers per tick
-- (astral limits how much one callback may do). Servers it can't fully answer go to the API.
local function scan_store(current, guild_ids)
	local position = 1
	local missing = {}
	local function step()
		if run ~= current then
			return
		end
		local stop = math.min(position + STORE_GUILDS_PER_TICK - 1, #guild_ids)
		for index = position, stop do
			local guild_id = guild_ids[index]
			local rows = astral.discord.stored_scan("channels", guild_id, SCAN_LIMIT) or {}
			for _, row in ipairs(rows) do
				offer(guild_id, type(row) == "table" and row.value or nil)
			end
			if #rows == 0 or #rows >= SCAN_LIMIT then
				missing[#missing + 1] = guild_id
			end
		end
		position = stop + 1
		pump()
		if position <= #guild_ids then
			astral.time.after(1, safely(step))
		else
			fetch_api(current, missing)
		end
	end
	step()
end

local function start(current)
	local guild_ids = cached_guild_ids()
	if #guild_ids > 0 then
		scan_store(current, guild_ids)
		return
	end
	-- Nothing cached at all: ask Discord for the server list first.
	get("/users/@me/guilds?limit=200", function(guilds)
		if run ~= current then
			return
		end
		local ids = {}
		for _, guild in ipairs(type(guilds) == "table" and guilds or {}) do
			if type(guild) == "table" and is_id(guild.id) then
				ids[#ids + 1] = guild.id
			end
		end
		scan_store(current, ids)
	end)
end

-- Every tap starts over (an unfinished earlier run is left behind), so the button always
-- responds; only a double tap is ignored.
local mark_all = safely(function()
	local now = astral.time.now_ms()
	if run and now - run.started < DOUBLE_TAP_MS then
		return
	end
	run = {
		started = now,
		version = math.floor(now / 1000),
		seen = {},
		pending = {},
		pending_index = {},
		parent_types = {},
		thread_latest = {},
		head = 1,
		outbox = {},
		sending = false,
		failed = 0,
		sources = 1,
	}
	start(run)
end)

local ask_and_mark = safely(function()
	if astral.settings.get("confirm", false) ~= true then
		mark_all()
		return
	end
	astral.ui.confirm({
		title = t("CONFIRM_TITLE"),
		message = t("CONFIRM_BODY"),
		confirm = t("CONFIRM_BUTTON"),
		cancel = t("CANCEL"),
	}, safely(function(accepted)
		if accepted then
			mark_all()
		end
	end))
end)

local section = astral.settings.section(t("SECTION"))
section:switch("showButton", t("SHOW_BUTTON"), true, { subtitle = t("SHOW_BUTTON_SUBTITLE") })
section:switch("confirm", t("CONFIRM_SETTING"), false, { subtitle = t("CONFIRM_SETTING_SUBTITLE") })
section:button("markNow", t("MARK_NOW"), ask_and_mark, { subtitle = t("MARK_NOW_SUBTITLE") })
if type(astral.settings.on_change) == "function" then
	astral.settings.on_change("showButton", astral.ui.refresh)
end

-- The "Read all" button: a server-sized square right under the Messages button, above the
-- divider line, as in Vencord.
--
-- Discord's server list is a `list` whose rows are its children: the Messages row
-- ("navigation.messages", the same for everyone), rows for unread direct messages, the
-- divider row, then one row per server. It matches a tap to a server by the server's place
-- among those rows, so a row added before the servers makes every tap open the server above,
-- and the Messages row has a fixed size, so nothing fits inside it. The button goes inside
-- the divider row instead, above its line: the list keeps exactly the same rows in the same
-- order. Direct messages move the divider, so register the handful of paths it can take.
local MESSAGES_ROW = "navigation.messages"
local MAX_DM_ROWS = 5
local BUTTON_SIZE = 48
local BUTTON_RADIUS = 16
local BUTTON_BACKGROUND = 0xFF2B2D31
local BUTTON_ICON = "res://ic_mana_double_checkmark"
local BUTTON_ICON_SIZE = 24

-- Only into the divider: the no-id row immediately before the first server row. Unread DM
-- rows have no id too, so their shape alone is not enough.
local function is_divider(target)
	if type(target) ~= "table" or target.node == nil or type(astral.ui.node) ~= "function" then
		return false
	end
	local node = astral.ui.node(target.node)
	if type(node) ~= "table" or (node.identifier ~= nil and node.identifier ~= "") then
		return false
	end
	local parent = type(node.parent) == "number" and astral.ui.node(node.parent) or nil
	if type(parent) ~= "table" or type(parent.children) ~= "table" then
		return false
	end
	for index, child in ipairs(parent.children) do
		if child == node.id then
			local next_node = astral.ui.node(parent.children[index + 1])
			local identifier = type(next_node) == "table" and next_node.identifier or nil
			return identifier == "navigation.add_server"
				or (type(identifier) == "string" and identifier:match("^navigation%.server:") ~= nil)
		end
	end
	return false
end

local function build_button(target)
	if astral.settings.get("showButton", true) ~= true or not is_divider(target) then
		return nil
	end
	-- The square itself, with no wrapper: the divider row is only as wide as its short line, so
	-- a full-width wrapper squeezed the square and pulled it left. On its own, the square makes
	-- the row 48 points wide, and Discord centres that row like every server icon. No extra
	-- margins: the divider's own spacing matches the gaps between servers.
	return {
		type = astral.InsertNodeType.View,
		position = astral.InsertPosition.Start,
		width = BUTTON_SIZE,
		height = BUTTON_SIZE,
		fixed = true,
		radius = BUTTON_RADIUS,
		background = BUTTON_BACKGROUND,
		justify = astral.Justify.Center,
		align = astral.Align.Center,
		action = "mark_all",
		label = t("BUTTON_LABEL"),
		children = {
			{
				type = astral.InsertNodeType.Image,
				icon = BUTTON_ICON,
				width = BUTTON_ICON_SIZE,
				height = BUTTON_ICON_SIZE,
				color = "text",
			},
		},
	}
end

local function button_pressed(_node, action)
	if action == "mark_all" then
		ask_and_mark()
	end
end

for depth = 1, MAX_DM_ROWS + 1 do
	astral.ui.insert({ id = MESSAGES_ROW, path = "^>" .. string.rep("+", depth) }, build_button, button_pressed)
end

astral.commands.register({
	name = "markallread",
	description = t("COMMAND"),
	execute = function()
		ask_and_mark()
		return nil
	end,
})
