local t = astral.i18n.t

local BATCH_SIZE = 100
local SCAN_LIMIT = 200
local ENTRIES_PER_TICK = 1000
local MAX_RETRIES = 3
local VIEW_CHANNEL = 0x400
local SERVER_ICON = "navigation.server:"
local MAX_RAIL_DEPTH = 8
local RAIL_BUTTON_BACKGROUND = 0x33FFFFFF
-- What Vencord's ReadAllNotificationsButton acks: text-like channels, voice channels (their
-- text chat) and threads. Types: text, voice, announcement, the three thread types, stage.
local MESSAGE_TYPES = { [0] = true, [2] = true, [5] = true, [10] = true, [11] = true, [12] = true, [13] = true }

-- Newest message id seen per channel since Discord started, so channels that got messages
-- after Discord's API answered are still marked up to their latest message.
local latest = {}
local running = false

-- An error inside an astral callback stops the whole plugin (and removes its button), so
-- every entry point reports errors as a toast instead and leaves the plugin running.
local function safely(callback)
	return function(...)
		local ok, problem = pcall(callback, ...)
		if not ok then
			running = false
			pcall(astral.ui.toast, t("TITLE"), t("ERROR", { message = tostring(problem) }))
		end
	end
end

-- Only APIs and constants older astral builds have are used here (no astral.snowflake,
-- astral.DispatchType or astral.discord.guilds required).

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

-- GETs a Discord API path as the signed-in account, waiting out rate limits, then calls
-- `done(decoded_body_or_nil)`.
local function get(path, done, retries)
	retries = retries or 0
	astral.discord.request({ method = "GET", path = path }, safely(function(response)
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

-- Servers from astral's cache, used only when Discord's API doesn't answer.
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

-- Every server you're in, as Discord lists them (Vencord reads GuildStore for this).
local function load_guild_ids(done)
	get("/users/@me/guilds?limit=200", function(guilds)
		local ids = {}
		for _, guild in ipairs(type(guilds) == "table" and guilds or {}) do
			if type(guild) == "table" and is_id(guild.id) then
				ids[#ids + 1] = guild.id
			end
		end
		done(#ids > 0 and ids or cached_guild_ids())
	end)
end

local function can_view(guild_id, channel_id)
	if type(astral.discord.permissions) ~= "function" then
		return true
	end
	local me = astral.discord.me()
	local bits = me and astral.discord.permissions(guild_id, me, channel_id)
	bits = math.tointeger(tonumber(bits))
	return bits == nil or (bits & VIEW_CHANNEL) ~= 0
end

local function add_target(targets, guild_id, channel)
	if type(channel) ~= "table" or not is_id(channel.id) or not is_id(channel.last_message_id) then
		return
	end
	if channel.type ~= nil and not MESSAGE_TYPES[channel.type] then
		return
	end
	if not can_view(guild_id, channel.id) then
		return
	end
	if newer(channel.last_message_id, targets[channel.id]) then
		targets[channel.id] = channel.last_message_id
	end
end

-- Calls `done(targets, server_count)` with channel id -> newest message id, asking Discord
-- for each server's channels in turn (Vencord reads GuildChannelStore for this). One server
-- per callback keeps every step well inside astral's instruction budget.
local function collect(done)
	local targets = {}
	load_guild_ids(function(guild_ids)
		local index = 0
		local function next_guild()
			index = index + 1
			local guild_id = guild_ids[index]
			if not guild_id then
				for channel_id, message_id in pairs(latest) do
					if newer(message_id, targets[channel_id]) then
						targets[channel_id] = message_id
					end
				end
				done(targets, #guild_ids)
				return
			end
			get("/guilds/" .. guild_id .. "/channels", function(channels)
				for _, channel in ipairs(type(channels) == "table" and channels or {}) do
					add_target(targets, guild_id, channel)
				end
				next_guild()
			end)
		end
		next_guild()
	end)
end

-- Each astral callback may run only so many Lua instructions, so long jobs do a slice of
-- work per tick and continue on a timer, which starts a fresh budget.
local function next_tick(step)
	astral.time.after(1, safely(step))
end

-- Turns the channel map into read states for ack-bulk, a slice per tick.
local function to_list(targets, done)
	local list = {}
	local key = nil
	local function step()
		for _ = 1, ENTRIES_PER_TICK do
			local message_id
			key, message_id = next(targets, key)
			if key == nil then
				done(list)
				return
			end
			list[#list + 1] = { channel_id = key, message_id = message_id, read_state_type = 0 }
		end
		next_tick(step)
	end
	step()
end

-- Sends `list` to ack-bulk (what Discord's own BULK_ACK, which Vencord dispatches, sends)
-- 100 at a time. Rate limits are waited out; a rejected batch is split in half and retried,
-- so one channel Discord refuses doesn't keep the rest unread. Calls `done(failed_channels)`.
local function ack(list, done)
	local failed = 0
	local queue = { { 1, #list } }
	local advance

	local function send(first, last, retries)
		local batch = {}
		for index = first, last do
			batch[#batch + 1] = list[index]
		end
		astral.discord.request({
			method = "POST",
			path = "/read-states/ack-bulk",
			body = { read_states = batch },
		}, safely(function(response)
			local status = type(response) == "table" and response.status or 0
			if status == 429 and retries < MAX_RETRIES then
				astral.time.after(retry_delay(response), safely(function()
					send(first, last, retries + 1)
				end))
				return
			end
			if not (type(response) == "table" and response.ok) then
				if status >= 400 and status < 500 and last > first then
					local middle = (first + last) // 2
					table.insert(queue, 1, { middle + 1, last })
					table.insert(queue, 1, { first, middle })
				else
					failed = failed + (last - first + 1)
				end
			end
			advance()
		end))
	end

	advance = function()
		local range = queue[1]
		if not range then
			done(failed)
			return
		end
		local first = range[1]
		local last = math.min(range[2], first + BATCH_SIZE - 1)
		if last == range[2] then
			table.remove(queue, 1)
		else
			range[1] = last + 1
		end
		send(first, last, 0)
	end

	advance()
end

local mark_all = safely(function()
	if running then
		astral.ui.toast(t("TITLE"), t("ALREADY_RUNNING"))
		return
	end
	running = true
	astral.ui.toast(t("TITLE"), t("FINDING"))
	collect(function(targets, servers)
		to_list(targets, function(list)
			if #list == 0 then
				running = false
				astral.ui.toast(t("TITLE"), t("NOTHING"))
				return
			end
			astral.ui.toast(t("TITLE"), t("MARKING", { channels = #list, servers = servers }))
			ack(list, function(failed)
				running = false
				if failed > 0 then
					astral.ui.toast(t("TITLE"), t("PARTLY_FAILED", { failed = failed }))
				else
					astral.ui.toast(t("TITLE"), t("DONE", { channels = #list, servers = servers }))
				end
			end)
		end)
	end)
end)

local ask_and_mark = safely(function()
	if astral.settings.get("confirm", true) ~= true then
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
section:switch("confirm", t("CONFIRM_SETTING"), true, { subtitle = t("CONFIRM_SETTING_SUBTITLE") })
section:button("markNow", t("MARK_NOW"), ask_and_mark, { subtitle = t("MARK_NOW_SUBTITLE") })
if type(astral.settings.on_change) == "function" then
	astral.settings.on_change("showButton", astral.ui.refresh)
end

-- The "Read all" button at the top of the server list.
--
-- Every server icon in the list has the accessibility id "navigation.server:<id>". The
-- list itself has no id, so the plugin watches the icons and takes their lowest common
-- ancestor as the list. An insert walks up that many levels ("^" per level) from every
-- icon; astral adds
-- nodes once per view it lands on, and build() only answers for the list, so icons inside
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
	rail.node, rail.depth, rail.servers = best_id, best.depth, best.count
	register_depth(best.depth)
	set_status(t("RAIL_FOUND", { servers = best.count, depth = best.depth }))
	astral.ui.refresh()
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
