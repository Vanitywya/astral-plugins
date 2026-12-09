local t = astral.i18n.t

local BATCH_SIZE = 100
local SCAN_LIMIT = 200
local STORE_GUILDS_PER_TICK = 4
local API_WORKERS = 4
local MAX_RETRIES = 3
local REQUEST_TIMEOUT_MS = 15000
local DOUBLE_TAP_MS = 1500
local VIEW_CHANNEL = 0x400
local SERVER_ICON = "navigation.server:"
local MAX_RAIL_DEPTH = 8
local MAX_LIST_CLIMB = 8
local SCROLLING_TYPES = { list = true, scroll = true }
local RAIL_BUTTON_BACKGROUND = 0x33FFFFFF
-- What Vencord's ReadAllNotificationsButton acks: text-like channels, voice channels (their
-- text chat) and threads. Types: text, voice, announcement, the three thread types, stage.
local MESSAGE_TYPES = { [0] = true, [2] = true, [5] = true, [10] = true, [11] = true, [12] = true, [13] = true }

-- Newest message per channel seen over the gateway since Discord started.
local latest = {}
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

-- Snowflakes are decimal strings: a longer one is newer, equal lengths compare as text.
local function newer(candidate, current)
	if current == nil then
		return true
	end
	if #candidate ~= #current then
		return #candidate > #current
	end
	return candidate > current
end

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

-- One press of the button: channels are found in Discord's on-device cache and through its
-- API at the same time; each one is acked locally as soon as it's found and queued for
-- ack-bulk, which goes out 100 channels at a time while the search goes on.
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

local function offer(guild_id, channel)
	if not run or type(channel) ~= "table" or not is_id(channel.id) then
		return
	end
	local message_id = channel.last_message_id or channel.lastMessageId
	if not is_id(message_id) then
		return
	end
	local kind = channel.type
	if kind ~= nil and not MESSAGE_TYPES[kind] then
		return
	end
	guild_id = guild_id or channel.guild_id or channel.guildId
	if not can_view(guild_id, channel.id) then
		return
	end
	local seen = latest[channel.id]
	if seen and newer(seen, message_id) then
		message_id = seen
	end
	if not newer(message_id, run.best[channel.id]) then
		return
	end
	run.best[channel.id] = message_id
	ack_locally(channel.id, message_id)
	run.pending[#run.pending + 1] = { channel_id = channel.id, message_id = message_id, read_state_type = 0 }
end

local function source_done()
	run.sources = run.sources - 1
	if run.sources == 0 then
		for channel_id, message_id in pairs(latest) do
			offer(nil, { id = channel_id, last_message_id = message_id })
		end
	end
	pump()
end

-- Discord's on-device cache: instant, but it can lag behind or miss channels.
local function scan_store(current)
	local guild_ids = cached_guild_ids()
	local position = 1
	local function step()
		if run ~= current then
			return
		end
		local stop = math.min(position + STORE_GUILDS_PER_TICK - 1, #guild_ids)
		for index = position, stop do
			local guild_id = guild_ids[index]
			for _, row in ipairs(astral.discord.stored_scan("channels", guild_id, SCAN_LIMIT) or {}) do
				offer(guild_id, type(row) == "table" and row.value or nil)
			end
		end
		position = stop + 1
		pump()
		if position <= #guild_ids then
			astral.time.after(1, safely(step))
		else
			source_done()
		end
	end
	step()
end

-- Discord's API: every server and channel, a few servers at a time.
local function fetch_api(current)
	get("/users/@me/guilds?limit=200", function(guilds)
		if run ~= current then
			return
		end
		local guild_ids = {}
		for _, guild in ipairs(type(guilds) == "table" and guilds or {}) do
			if type(guild) == "table" and is_id(guild.id) then
				guild_ids[#guild_ids + 1] = guild.id
			end
		end
		local next_index = 0
		local working = 0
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
		working = math.min(API_WORKERS, #guild_ids)
		if working == 0 then
			source_done()
			return
		end
		for _ = 1, working do
			worker()
		end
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
		best = {},
		pending = {},
		head = 1,
		outbox = {},
		sending = false,
		failed = 0,
		sources = 2,
		version = astral.time.now_ms() // 1000,
	}
	local current = run
	scan_store(current)
	if run == current then
		fetch_api(current)
	end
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

-- The "Read all" button at the top of the server list.
--
-- Every server icon in the list has the accessibility id "navigation.server:<id>". The
-- list itself has no id, so the plugin watches the icons, takes their lowest common
-- ancestor, climbs to the scrolling list holding it and uses the view around that list.
-- An insert walks up that many levels ("^" per level) from every icon; astral adds nodes
-- once per view it lands on, and build() only answers for that view, so icons inside
-- folders (which land somewhere else) add nothing.

local rail = { node = nil, depth = nil, servers = 0 }
local seen_icons = {}
local discovering = false
local registered_depths = {}

local function rail_alive()
	return rail.node ~= nil and astral.ui.node(rail.node) ~= nil
end

local function set_status(text)
	if type(astral.settings.notice) == "function" then
		astral.settings.notice("railStatus", t("RAIL_STATUS"), { subtitle = text })
	end
end

local function build_rail_button(target)
	if astral.settings.get("showButton", true) ~= true then
		return nil
	end
	if type(target) ~= "table" or target.node == nil or target.node ~= rail.node then
		return nil
	end
	return {
		type = astral.InsertNodeType.View,
		position = astral.InsertPosition.Start,
		width = 48,
		height = 24,
		fixed = true,
		margin = 6,
		radius = 12,
		background = RAIL_BUTTON_BACKGROUND,
		justify = astral.Justify.Center,
		align = astral.Align.Center,
		action = "mark_all",
		label = t("BUTTON_LABEL"),
		children = {
			{ type = astral.InsertNodeType.Text, text = t("RAIL_BUTTON"), size = 10, bold = true, color = "text" },
		},
	}
end

local function on_rail_press(_node, action)
	if action == "mark_all" then
		ask_and_mark()
	end
end

local function register_depth(depth)
	if registered_depths[depth] then
		return
	end
	registered_depths[depth] = true
	astral.ui.insert({ id = SERVER_ICON, path = string.rep("^", depth) }, build_rail_button, on_rail_press)
end

local function discover_rail()
	discovering = false
	if rail_alive() then
		seen_icons = {}
		return
	end
	-- For every view above the icons: how many icons sit under it, and how close the
	-- nearest one is. The list is the closest view holding the most icons (their lowest
	-- common ancestor), so a folder, which holds only some of them, never wins.
	local above = {}
	for icon_id in pairs(seen_icons) do
		local current = astral.ui.node(icon_id)
		for depth = 1, MAX_RAIL_DEPTH do
			local parent = current and current.parent and astral.ui.node(current.parent)
			if not parent then
				break
			end
			local entry = above[parent.id] or { count = 0, depth = depth }
			entry.count = entry.count + 1
			entry.depth = math.min(entry.depth, depth)
			above[parent.id] = entry
			current = parent
		end
	end
	seen_icons = {}
	local best_id, best = nil, nil
	for id, entry in pairs(above) do
		if entry.count >= 2 and (not best or entry.count > best.count
			or (entry.count == best.count and entry.depth < best.depth)) then
			best_id, best = id, entry
		end
	end
	if not best then
		set_status(t("RAIL_NOT_FOUND"))
		return
	end
	-- Discord lays out and hit-tests the icons inside its scrolling list itself, so adding a
	-- view inside the list shifts the icons on screen but not where taps land. The button
	-- goes into the view holding the list instead, above it, so the list moves as a whole.
	local current = astral.ui.node(best_id)
	local depth = best.depth
	local chain = {}
	for _ = 1, MAX_LIST_CLIMB do
		if not current then
			break
		end
		chain[#chain + 1] = tostring(current.type or "?") .. "(" .. #(current.children or {}) .. ")"
		local parent = current.parent and astral.ui.node(current.parent)
		if SCROLLING_TYPES[current.type] and parent then
			rail.node, rail.depth, rail.servers = parent.id, depth + 1, best.count
			register_depth(depth + 1)
			set_status(t("RAIL_FOUND", { servers = best.count, depth = depth + 1 }))
			astral.ui.refresh()
			return
		end
		current = parent
		depth = depth + 1
	end
	-- No scrolling view found: adding the button anywhere inside the list would break taps,
	-- so it stays out, and the status shows what was found for a fix.
	set_status(t("RAIL_UNSAFE", { chain = table.concat(chain, " > ") }))
end

set_status(t("RAIL_WAITING"))

astral.ui.patch(SERVER_ICON, safely(function(target)
	local id = type(target) == "table" and target.node or nil
	if id and not rail_alive() then
		seen_icons[id] = true
		if not discovering then
			discovering = true
			-- Let the whole list draw first, and keep registering out of the patch callback.
			astral.time.after(300, safely(discover_rail))
		end
	end
end))

astral.commands.register({
	name = "markallread",
	description = t("COMMAND"),
	execute = function()
		ask_and_mark()
		return nil
	end,
})

astral.events.on(astral.Event.Gateway, function(event)
	local data = type(event) == "table" and event.data or nil
	if type(data) == "table" and is_id(data.guild_id) and is_id(data.channel_id) and is_id(data.id) then
		if newer(data.id, latest[data.channel_id]) then
			latest[data.channel_id] = data.id
		end
	end
	return nil
end, { "MESSAGE_CREATE" })
