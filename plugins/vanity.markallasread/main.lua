local t = astral.i18n.t

local BATCH_SIZE = 100
local SCAN_LIMIT = 200
local STORE_GUILDS_PER_TICK = 2
local API_WORKERS = 4
local MAX_RETRIES = 3
local REQUEST_TIMEOUT_MS = 15000
local DOUBLE_TAP_MS = 1500
local DISCORD_EPOCH_MS = 1420070400000
local VIEW_CHANNEL = 0x400
local SERVER_ICON = "navigation.server:"
local MAX_RAIL_DEPTH = 8
local MAX_TOP_ITEMS = 4
local RAIL_BUTTON_BACKGROUND = 0xF02B2D31
-- Under the Messages icon: points from the top of the Messages item (Discord's 48 point
-- icon plus the space above it), adjustable in settings.
local DEFAULT_OFFSET = 60
local MAX_OFFSET = 64
-- Channels a read state applies to, as in Vencord's ReadAllNotificationsButton: text,
-- voice (its text chat), announcement, the three thread types and stage. Categories,
-- forums and the like are left out.
local MESSAGE_TYPES = { [0] = true, [2] = true, [5] = true, [10] = true, [11] = true, [12] = true, [13] = true }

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

-- A message id for this moment. Message ids are timestamps, so a read state at this id is
-- past every message already sent: no need to look up each channel's last message, which
-- is what made marking slow.
local function snowflake_now()
	local milliseconds = math.floor(astral.time.now_ms())
	return string.format("%d", (milliseconds - DISCORD_EPOCH_MS) << 22)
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
local function ack_locally(channel_id)
	local gateway = astral.gateway
	if type(gateway) ~= "table" or type(gateway.dispatch) ~= "function" then
		return
	end
	pcall(gateway.dispatch, "MESSAGE_ACK", {
		channel_id = channel_id,
		message_id = run.message_id,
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

local function offer(guild_id, channel)
	if not run or type(channel) ~= "table" or not is_id(channel.id) or run.seen[channel.id] then
		return
	end
	local kind = channel.type
	if kind ~= nil and not MESSAGE_TYPES[kind] then
		return
	end
	if not can_view(guild_id, channel.id) then
		return
	end
	run.seen[channel.id] = true
	ack_locally(channel.id)
	run.pending[#run.pending + 1] = { channel_id = channel.id, message_id = run.message_id, read_state_type = 0 }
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
		message_id = snowflake_now(),
		version = math.floor(now / 1000),
		seen = {},
		pending = {},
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
section:choice("buttonPlace", t("PLACE"), {
	astral.settings.option("under", t("PLACE_UNDER")),
	astral.settings.option("bottom", t("PLACE_BOTTOM")),
}, "under", t("PLACE_SUBTITLE"))
if type(astral.settings.number) == "function" then
	astral.settings.number("buttonOffset", t("OFFSET"), {
		min = 0,
		max = MAX_OFFSET,
		step = 1,
		default = DEFAULT_OFFSET,
		subtitle = t("OFFSET_SUBTITLE"),
	})
end
if type(astral.settings.on_change) == "function" then
	astral.settings.on_change("showButton", astral.ui.refresh)
	astral.settings.on_change("buttonOffset", function()
		astral.ui.refresh()
	end)
end

-- The "Read all" button at the top of the server list.
--
-- Every server icon has the accessibility id "navigation.server:<id>"; the list has none.
-- The plugin watches the icons, takes their lowest common ancestor as the list, and finds
-- the first item at its top that isn't a server (the Messages button). The button floats
-- at the end of that item: `absolute` takes no room, so no icon moves and taps land where
-- Discord expects, and being added last it draws on top, just under the Messages icon.
-- The insert reaches that item from every icon with "^" per level up, then ">" and "+" to
-- the item; build() only answers for that exact item, so icons in folders add nothing.

local rail = { node = nil, path = nil, position = nil, list = nil, index = nil }
local seen_icons = {}
local discovering = false
local registered_paths = {}

-- The button's spot is still good while its view is on screen and, for an item of the list,
-- still sits at the same place in the same list (a rebuilt list can move a kept view).
local function rail_alive()
	if rail.node == nil or astral.ui.node(rail.node) == nil then
		return false
	end
	if rail.list == nil then
		return true
	end
	local list = astral.ui.node(rail.list)
	return list ~= nil and (list.children or {})[rail.index] == rail.node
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
	-- Margins are left, top, right, bottom. Under Messages the button is pushed down past the
	-- icon onto the divider and inset to sit centred under it.
	local margin = 2
	if rail.under_messages then
		local offset = math.floor(tonumber(astral.settings.get("buttonOffset", DEFAULT_OFFSET)) or DEFAULT_OFFSET)
		margin = { 12, math.max(0, math.min(MAX_OFFSET, offset)), 12, 0 }
	end
	return {
		type = astral.InsertNodeType.View,
		position = rail.position,
		absolute = true,
		fill = true,
		height = 16,
		fixed = true,
		margin = margin,
		radius = 8,
		background = RAIL_BUTTON_BACKGROUND,
		justify = astral.Justify.Center,
		align = astral.Align.Center,
		action = "mark_all",
		label = t("BUTTON_LABEL"),
		children = {
			{ type = astral.InsertNodeType.Text, text = t("RAIL_BUTTON"), size = 9, bold = true, color = "text" },
		},
	}
end

local function on_rail_press(_node, action)
	if action == "mark_all" then
		ask_and_mark()
	end
end

local function register_path(path)
	if registered_paths[path] then
		return
	end
	registered_paths[path] = true
	astral.ui.insert({ id = SERVER_ICON, path = path }, build_rail_button, on_rail_press)
end

local function holds_server(id, depth)
	local node = astral.ui.node(id)
	if not node then
		return false
	end
	if type(node.identifier) == "string" and node.identifier:sub(1, #SERVER_ICON) == SERVER_ICON then
		return true
	end
	if depth <= 0 then
		return false
	end
	for _, child in ipairs(node.children or {}) do
		if holds_server(child, depth - 1) then
			return true
		end
	end
	return false
end

-- Layout capture for the diagnostics sheet: how the top of the server list is built.
local MAX_LAYOUT_LINES = 160
local layout_dump = ""

local function describe(node, depth)
	return string.rep("  ", depth) .. tostring(node.type or "?")
		.. " #" .. tostring(node.id)
		.. " id=" .. tostring(node.identifier or "")
		.. " label=" .. tostring(node.label or "")
		.. " text=" .. tostring(node.text or "")
		.. " children=" .. #(node.children or {})
end

local function dump_tree(id, depth, max_depth, lines)
	local node = astral.ui.node(id)
	if not node or #lines >= MAX_LAYOUT_LINES then
		return
	end
	lines[#lines + 1] = describe(node, depth)
	if depth >= max_depth then
		return
	end
	for _, child in ipairs(node.children or {}) do
		dump_tree(child, depth + 1, max_depth, lines)
	end
end

local function capture_layout(list_id, icon_id)
	local lines = { "-- from a server icon up:" }
	local current = icon_id and astral.ui.node(icon_id)
	for depth = 0, 12 do
		if not current then
			break
		end
		lines[#lines + 1] = describe(current, depth)
		current = current.parent and astral.ui.node(current.parent)
	end
	lines[#lines + 1] = "-- the list and its first items:"
	local list = astral.ui.node(list_id)
	local parent = list and list.parent and astral.ui.node(list.parent)
	if parent then
		lines[#lines + 1] = describe(parent, 0) .. "  (list's parent)"
	end
	if list then
		lines[#lines + 1] = describe(list, 1) .. "  (list)"
		for index, child in ipairs(list.children or {}) do
			if index > MAX_TOP_ITEMS then
				break
			end
			dump_tree(child, 2, 6, lines)
		end
	end
	layout_dump = table.concat(lines, "\n")
end

local function discover_rail()
	discovering = false
	if rail_alive() then
		seen_icons = {}
		return
	end
	local some_icon = next(seen_icons)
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
	capture_layout(best_id, some_icon)
	local up = string.rep("^", best.depth)
	rail.under_messages = false
	if astral.settings.get("buttonPlace", "under") == "bottom" then
		-- Floats at the end of the list itself, below the last server.
		rail.node, rail.path, rail.position = best_id, up, astral.InsertPosition.End
		rail.list, rail.index = nil, nil
		register_path(rail.path)
		set_status(t("RAIL_FOUND_BOTTOM", { servers = best.count, depth = best.depth }))
		astral.ui.refresh()
		return
	end
	local list = astral.ui.node(best_id)
	-- The items above the first server: the Messages button, then usually the divider line.
	local tops = {}
	for index, child in ipairs(list and list.children or {}) do
		if index > MAX_TOP_ITEMS or holds_server(child, 4) then
			break
		end
		tops[#tops + 1] = { node = child, index = index }
	end
	if #tops > 0 then
		-- The first of them is the Messages button; the button floats inside it, under the icon.
		local chosen = tops[1]
		rail.under_messages = true
		rail.node, rail.list, rail.index = chosen.node, best_id, chosen.index
		rail.path = up .. ">" .. string.rep("+", chosen.index - 1)
		rail.position = astral.InsertPosition.End
		register_path(rail.path)
		set_status(t("RAIL_FOUND", { servers = best.count, depth = best.depth }))
		astral.ui.refresh()
		return
	end
	-- No Messages button at the top: float at the start of the list itself.
	rail.node, rail.path, rail.position = best_id, up, astral.InsertPosition.Start
	rail.list, rail.index = nil, nil
	register_path(rail.path)
	set_status(t("RAIL_FOUND", { servers = best.count, depth = best.depth }))
	astral.ui.refresh()
end

set_status(t("RAIL_WAITING"))

-- A new position applies the next time the server list is drawn.
if type(astral.settings.on_change) == "function" then
	astral.settings.on_change("buttonPlace", function()
		rail.node = nil
		astral.ui.refresh()
	end)
end
local function open_layout()
	local text = layout_dump ~= "" and layout_dump or t("LAYOUT_NOT_SEEN")
	local build = astral.ui.build
	astral.ui.sheet({
		title = t("LAYOUT_TITLE"),
		expanded = true,
		items = {
			build.text(t("LAYOUT_ABOUT")),
			build.code(text, { fill = true }),
			build.buttons({ { label = t("LAYOUT_COPY"), action = "copy" } }),
		},
	}, safely(function(action)
		if action == "copy" and type(astral.ui.copy) == "function" then
			astral.ui.copy(text:sub(1, 16000))
			astral.ui.toast(t("TITLE"), t("LAYOUT_COPIED"))
		end
	end))
end

section:button("layout", t("LAYOUT_TITLE"), safely(open_layout), { subtitle = t("LAYOUT_SUBTITLE") })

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
