local t = astral.i18n.t
local build = astral.ui.build

local STORAGE_KEY = "reasons"
local MAX_REASONS = 64
local MAX_REASON_LENGTH = 512
local REASON_HEADER = "x-audit-log-reason"
local BAN_PATH = "^/api/v%d+/guilds/%d+/bans/(%d+)$"
local BULK_BAN_PATH = "^/api/v%d+/guilds/%d+/bulk%-ban$"

-- `seconds = nil` keeps whatever Discord's own ban sheet sent.
local DURATIONS = {
	{ key = "DURATION_DEFAULT", seconds = nil },
	{ key = "DURATION_NONE", seconds = 0 },
	{ key = "DURATION_HOUR", seconds = 3600 },
	{ key = "DURATION_6_HOURS", seconds = 21600 },
	{ key = "DURATION_12_HOURS", seconds = 43200 },
	{ key = "DURATION_24_HOURS", seconds = 86400 },
	{ key = "DURATION_3_DAYS", seconds = 259200 },
	{ key = "DURATION_7_DAYS", seconds = 604800 },
}

local function duration_label(seconds)
	for _, duration in ipairs(DURATIONS) do
		if duration.seconds == seconds then
			return t(duration.key)
		end
	end
	return t("DURATION_DEFAULT")
end

local function valid_seconds(value)
	local seconds = math.tointeger(tonumber(value))
	if seconds == nil then
		return nil
	end
	for _, duration in ipairs(DURATIONS) do
		if duration.seconds == seconds then
			return seconds
		end
	end
	return nil
end

local function trim(text)
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- "remove:3" -> "remove", 3
local function split_action(action)
	local kind, position = tostring(action):match("^([%w_]+):(%d+)$")
	return kind, position and math.tointeger(tonumber(position))
end

local function normalize_reason(entry)
	if type(entry) == "string" then
		return { text = entry }
	end
	if type(entry) ~= "table" then
		return nil
	end
	return {
		text = type(entry.text) == "string" and entry.text:sub(1, MAX_REASON_LENGTH) or "",
		delete_seconds = valid_seconds(entry.delete_seconds),
	}
end

local function stored_reasons()
	local stored = astral.storage.get(STORAGE_KEY, {})
	local reasons = {}
	for _, entry in ipairs(type(stored) == "table" and stored or {}) do
		local reason = normalize_reason(entry)
		if reason and #reasons < MAX_REASONS then
			reasons[#reasons + 1] = reason
		end
	end
	return reasons
end

local function save_reasons(reasons)
	astral.storage.set(STORAGE_KEY, reasons)
end

local function filled_reasons()
	local filled = {}
	for _, reason in ipairs(stored_reasons()) do
		if trim(reason.text) ~= "" then
			filled[#filled + 1] = reason
		end
	end
	return filled
end

-- Settings: the reasons editor (the original's ReasonsComponent)

local function open_duration_picker(current, on_pick)
	local entries = {}
	for index, duration in ipairs(DURATIONS) do
		entries[#entries + 1] = {
			label = t(duration.key),
			action = "duration:" .. index,
			style = duration.seconds == current and astral.ButtonStyle.Primary or astral.ButtonStyle.Secondary,
		}
	end
	local picker
	picker = astral.ui.sheet({
		title = t("DURATION_TITLE"),
		compact = true,
		items = { build.buttons(entries, { direction = astral.Direction.Column }) },
	}, function(action)
		local kind, index = split_action(action)
		if kind == "duration" and DURATIONS[index] then
			on_pick(DURATIONS[index].seconds)
			picker:close()
		end
	end)
end

-- Discord's sheet renderer never pre-fills an input with `value`, so saved text is shown
-- as text and only ever typed into empty inputs.
local function open_rename(reason, on_save)
	local draft = ""
	local sheet
	local function save(text)
		text = trim(text or "")
		if text ~= "" then
			on_save(text:sub(1, MAX_REASON_LENGTH))
			sheet:close()
		end
	end
	sheet = astral.ui.sheet({
		title = t("EDIT_TITLE"),
		compact = true,
		items = {
			build.text(reason.text, { color = astral.SheetColor.Muted, lines = 3 }),
			build.input("rename_submit", {
				key = "rename",
				placeholder = t("RENAME_PLACEHOLDER"),
				change_action = "rename_text",
			}),
			build.button(t("SAVE"), "save", { style = astral.ButtonStyle.Primary }),
		},
	}, function(action, value)
		if action == "rename_text" then
			draft = tostring(value or "")
		elseif action == "rename_submit" then
			save(value)
		elseif action == "save" then
			save(draft)
		end
	end)
end

-- Only top-level sheet items stretch to the sheet's width, so each reason is one
-- full-width row, and its actions live in a sheet of their own.
local function reason_card(index, reason)
	return build.row({ action = "reason:" .. index, background = 0x1FFFFFFF, radius = 12, padding = 12 }, {
		build.column({ spacing = 2, grow = true }, {
			build.text(reason.text, { bold = true, lines = 3 }),
			build.text(t("DELETES", { duration = duration_label(reason.delete_seconds) }), {
				size = 13,
				color = astral.SheetColor.Muted,
			}),
		}),
	})
end

local function open_reason_options(reason, on_choice)
	local options
	options = astral.ui.sheet({
		title = t("EDIT_TITLE"),
		compact = true,
		items = {
			build.text(reason.text, { bold = true, lines = 3 }),
			build.text(t("DELETES", { duration = duration_label(reason.delete_seconds) }), {
				size = 13,
				color = astral.SheetColor.Muted,
			}),
			build.buttons({
				{ label = t("EDIT_TEXT"), action = "edit", style = astral.ButtonStyle.Secondary },
				{ label = t("CHANGE_DURATION"), action = "duration", style = astral.ButtonStyle.Secondary },
				{ label = t("REMOVE"), action = "remove", style = astral.ButtonStyle.Danger },
			}, { direction = astral.Direction.Column }),
		},
	}, function(action)
		if action == "edit" or action == "duration" or action == "remove" then
			options:close()
			on_choice(action)
		end
	end)
end

local function open_reasons_editor()
	local reasons = filled_reasons()
	local draft = ""
	-- A new key gives the "new reason" input a fresh, empty box after each add.
	local added = 0
	local editor

	local function render()
		local items = {}
		if #reasons == 0 then
			items[1] = build.text(t("NO_REASONS"), { color = astral.SheetColor.Muted })
		end
		for index, reason in ipairs(reasons) do
			items[#items + 1] = reason_card(index, reason)
		end
		return {
			title = t("REASONS_TITLE"),
			expanded = true,
			items = items,
			footer = {
				build.input("add", {
					key = "new:" .. added,
					placeholder = t("NEW_REASON_PLACEHOLDER"),
					change_action = "draft",
				}),
				build.button(t("ADD_REASON"), "add_button", {
					style = astral.ButtonStyle.Primary,
					disabled = #reasons >= MAX_REASONS,
				}),
			},
		}
	end

	local function commit()
		save_reasons(reasons)
		editor:update(render())
	end

	editor = astral.ui.sheet(render(), function(action, value)
		local kind, index = split_action(action)
		if action == "draft" then
			draft = tostring(value or "")
		elseif action == "add" or action == "add_button" then
			local text = trim(action == "add" and tostring(value or "") or draft)
			if text ~= "" and #reasons < MAX_REASONS then
				reasons[#reasons + 1] = { text = text:sub(1, MAX_REASON_LENGTH) }
				draft = ""
				added = added + 1
				commit()
			end
		elseif kind == "reason" and reasons[index] then
			local reason = reasons[index]
			open_reason_options(reason, function(choice)
				if choice == "edit" then
					open_rename(reason, function(text)
						reason.text = text
						commit()
					end)
				elseif choice == "duration" then
					open_duration_picker(reason.delete_seconds, function(seconds)
						reason.delete_seconds = seconds
						commit()
					end)
				else
					for position, entry in ipairs(reasons) do
						if entry == reason then
							table.remove(reasons, position)
							break
						end
					end
					commit()
				end
			end)
		end
	end)
end

local section = astral.settings.section(t("SECTION"))
section:button("reasons", t("REASONS_TITLE"), open_reasons_editor, { subtitle = t("REASONS_SUBTITLE") })
section:switch("isTextInputDefault", t("TEXT_INPUT_DEFAULT"), false, { subtitle = t("TEXT_INPUT_DEFAULT_SUBTITLE") })
astral.settings.notice("about", t("ABOUT_TITLE"), { subtitle = t("ABOUT") })

-- Ban requests: hold, ask, release

local function url_encode(text)
	return (text:gsub("[^%w%-%._~]", function(char)
		return string.format("%%%02X", char:byte())
	end))
end

local function url_decode(text)
	return (text:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end))
end

local function decode_body(body)
	if type(body) ~= "string" or body == "" then
		return {}
	end
	local ok, decoded = pcall(astral.json.decode, body)
	if ok and type(decoded) == "table" then
		return decoded
	end
	return nil
end

-- What to release the held request with. `reason` replaces the audit log reason;
-- `delete_seconds` replaces how much message history Discord deletes.
local function ban_changes(request, reason, delete_seconds)
	local headers = {}
	for name, header in pairs(type(request.headers) == "table" and request.headers or {}) do
		local lower = tostring(name):lower()
		if lower ~= REASON_HEADER and lower ~= "content-length" then
			headers[lower] = header
		end
	end
	reason = trim(reason or "")
	if reason ~= "" then
		local text_api = astral.text
		local cut = type(text_api) == "table" and type(text_api.truncate) == "function"
			and text_api.truncate(reason, MAX_REASON_LENGTH, "")
			or reason:sub(1, MAX_REASON_LENGTH)
		headers[REASON_HEADER] = url_encode(cut)
	end
	local changes = { headers = headers }
	if delete_seconds ~= nil then
		local body = decode_body(request.body)
		if body then
			body.delete_message_days = nil
			body.delete_message_seconds = delete_seconds
			changes.body = astral.json.encode(body)
			headers["content-type"] = headers["content-type"] or "application/json"
		end
	end
	return changes
end

local function discord_reason(request)
	local headers = type(request.headers) == "table" and request.headers or {}
	local encoded = headers[REASON_HEADER]
	if type(encoded) ~= "string" or encoded == "" then
		return nil
	end
	return url_decode(encoded)
end

local function target_label(request)
	local user_id = request.path:match(BAN_PATH)
	if user_id then
		local user = astral.discord.user(user_id)
		local name = type(user) == "table" and (user.global_name or user.username) or nil
		return t("BANNING_USER", { name = name or user_id })
	end
	local body = decode_body(request.body)
	local ids = body and body.user_ids
	if type(ids) == "table" and #ids > 0 then
		return t("BANNING_MEMBERS", { count = #ids })
	end
	return nil
end

local function reason_row(index, reason)
	local lines = { build.text(reason.text, { bold = true }) }
	if reason.delete_seconds ~= nil then
		lines[2] = build.text(t("DELETES", { duration = duration_label(reason.delete_seconds) }), {
			size = 13,
			color = astral.SheetColor.Muted,
		})
	end
	return build.row({
		action = "pick:" .. index,
		background = 0x1FFFFFFF,
		radius = 12,
		padding = 12,
	}, { build.column({ spacing = 2, grow = true }, lines) })
end

local function custom_input_items(draft)
	return {
		build.input("custom", {
			key = "custom",
			value = draft,
			placeholder = t("CUSTOM_PLACEHOLDER"),
			change_action = "draft",
		}),
		build.button(t("USE_CUSTOM"), "custom_button", { style = astral.ButtonStyle.Danger, disabled = trim(draft) == "" }),
	}
end

-- Discord's own ban screen: reasons as tappable chips above "Reason for Ban"
--
-- Inserts only match accessibility ids, and Discord's ban screen has none we know. So a text
-- patch finds the "Reason for Ban" label, the view tree is walked up to the nearest ancestor
-- with an id, and an insert is registered there with the child path back down to the label's
-- container. The selector is saved so later ban screens get the chips straight away.

local LABEL_TEXTS = { "Reason for Ban", "Reason for ban" }
local ANCHOR_KEY = "ban_screen_anchor"
local MAX_ANCHOR_DEPTH = 12
local MAX_CHIPS = 8
local PICK_TTL_MS = 10 * 60 * 1000
local CHIP_BACKGROUND = 0x1FFFFFFF
local CHIP_SELECTED = 0xFF5865F2
local CHIP_SUBTITLE = 0xB3FFFFFF

local label_node = nil
local picked = nil
local registered = {}
local discovery_log = t("DIAG_NOT_SEEN")

local function label_alive()
	return label_node ~= nil and astral.ui.node(label_node) ~= nil
end

local function picked_reason()
	if picked and astral.time.now_ms() - picked.at < PICK_TTL_MS then
		return picked.reason
	end
	picked = nil
	return nil
end

local function chip(index, reason, selected)
	local children = {
		{
			type = astral.InsertNodeType.Text,
			text = reason.text,
			bold = true,
			size = 15,
			color = selected and 0xFFFFFFFF or "text",
		},
	}
	if reason.delete_seconds ~= nil then
		children[2] = {
			type = astral.InsertNodeType.Text,
			text = t("DELETES", { duration = duration_label(reason.delete_seconds) }),
			size = 12,
			color = selected and CHIP_SUBTITLE or "text",
		}
	end
	return {
		type = astral.InsertNodeType.View,
		fill = true,
		background = selected and CHIP_SELECTED or CHIP_BACKGROUND,
		radius = 10,
		padding = 10,
		margin = 3,
		-- No ":" here: astral builds a tap id as "astral.tap.<n>:<action>:<key>" and splits on it.
		action = "chip_" .. index,
		label = reason.text,
		children = children,
	}
end

local function build_chips()
	if not label_alive() then
		return nil
	end
	local reasons = filled_reasons()
	if #reasons == 0 then
		return nil
	end
	local current = picked_reason()
	local children = {
		{ type = astral.InsertNodeType.Text, text = t("NATIVE_HEADER"), size = 13, color = "text" },
	}
	for index = 1, math.min(#reasons, MAX_CHIPS) do
		local reason = reasons[index]
		children[#children + 1] = chip(index, reason, current ~= nil and current.text == reason.text)
	end
	children[#children + 1] = {
		type = astral.InsertNodeType.Text,
		text = current and t("NATIVE_PICKED_HINT") or t("NATIVE_HINT"),
		size = 12,
		color = "text",
	}
	return {
		type = astral.InsertNodeType.View,
		position = astral.InsertPosition.Start,
		fill = true,
		padding = 4,
		children = children,
	}
end

local function on_chip(_node, action)
	local index = math.tointeger(tonumber(tostring(action):match("^chip_(%d+)$") or ""))
	local reason = index and filled_reasons()[index] or nil
	if not reason then
		return
	end
	local current = picked_reason()
	if current and current.text == reason.text then
		picked = nil
	else
		picked = { reason = reason, at = astral.time.now_ms() }
	end
	astral.ui.refresh()
end

local function register_anchor(anchor)
	if type(anchor) ~= "table" or type(anchor.id) ~= "string" or anchor.id == "" then
		return
	end
	local path = type(anchor.path) == "string" and anchor.path or ""
	local key = anchor.id .. "|" .. path
	if registered[key] then
		return
	end
	registered[key] = true
	astral.ui.insert({ id = anchor.id, path = path ~= "" and path or nil }, build_chips, on_chip)
end

local function child_position(parent, child_id)
	for position, id in ipairs(parent.children or {}) do
		if id == child_id then
			return position
		end
	end
	return nil
end

local function describe(node, depth)
	return string.rep("  ", depth) .. (node.type or "?")
		.. " id=" .. tostring(node.identifier or "")
		.. " label=" .. tostring(node.label or "")
		.. " text=" .. tostring(node.text or "")
		.. " children=" .. #(node.children or {})
end

local MAX_DUMP_LINES = 300
local MAX_DUMP_DEPTH = 12
local DUMP_LEVELS_UP = 6
local screen_dump = ""

local function dump(id, depth, lines)
	if #lines >= MAX_DUMP_LINES or depth > MAX_DUMP_DEPTH then
		return
	end
	local node = astral.ui.node(id)
	if not node then
		return
	end
	lines[#lines + 1] = describe(node, depth)
	for _, child in ipairs(node.children or {}) do
		dump(child, depth + 1, lines)
	end
end

-- The ban screen's layout from a few levels above "Reason for Ban", so the radio rows and
-- the Ban button are in it too; shown in the diagnostics sheet for copying.
local function capture_screen(label_id)
	local top = label_id
	for _ = 1, DUMP_LEVELS_UP do
		local node = astral.ui.node(top)
		if not node or not node.parent or not astral.ui.node(node.parent) then
			break
		end
		top = node.parent
	end
	local lines = {}
	dump(top, 0, lines)
	screen_dump = table.concat(lines, "\n")
end

-- From the label's container, walk up to the first ancestor with an accessibility id and
-- spell the way back down as an insert path: ">" to a first child, "+" per later sibling.
local function discover(label_id)
	capture_screen(label_id)
	local label = astral.ui.node(label_id)
	local container = label and label.parent and astral.ui.node(label.parent)
	if not container then
		discovery_log = t("DIAG_NO_PARENT")
		return
	end
	local lines = { describe(label, 0) }
	local steps = {}
	local current = container
	for depth = 1, MAX_ANCHOR_DEPTH do
		lines[#lines + 1] = describe(current, depth)
		if type(current.identifier) == "string" and current.identifier ~= "" then
			local path = {}
			for _, position in ipairs(steps) do
				path[#path + 1] = ">" .. string.rep("+", position - 1)
			end
			local anchor = { id = current.identifier, path = table.concat(path) }
			lines[#lines + 1] = "anchor: " .. anchor.id .. " path: " .. (anchor.path ~= "" and anchor.path or "(none)")
			discovery_log = table.concat(lines, "\n")
			astral.storage.set(ANCHOR_KEY, anchor)
			register_anchor(anchor)
			astral.ui.refresh()
			return
		end
		local parent = current.parent and astral.ui.node(current.parent)
		local position = parent and child_position(parent, current.id)
		if not position then
			break
		end
		table.insert(steps, 1, position)
		current = parent
	end
	lines[#lines + 1] = t("DIAG_NO_ANCHOR")
	discovery_log = table.concat(lines, "\n")
end

for _, text in ipairs(LABEL_TEXTS) do
	astral.ui.patch({ text_suffix = text }, function(target)
		local id = type(target) == "table" and target.node or nil
		if id and id ~= label_node then
			label_node = id
			-- Registering inserts or refreshing from inside a patch callback is unsafe; defer.
			astral.time.after(50, function()
				if label_node == id then
					discover(id)
					astral.ui.refresh()
				end
			end)
		end
		return nil
	end)
end

register_anchor(astral.storage.get(ANCHOR_KEY, nil))

local function open_diagnostics()
	local anchor = astral.storage.get(ANCHOR_KEY, nil)
	local summary = type(anchor) == "table" and t("DIAG_SAVED", { id = tostring(anchor.id), path = tostring(anchor.path ~= "" and anchor.path or "-") })
		or t("DIAG_NONE")
	local sheet
	sheet = astral.ui.sheet({
		title = t("DIAG_TITLE"),
		expanded = true,
		items = {
			build.text(t("DIAG_ABOUT"), { color = astral.SheetColor.Muted }),
			build.text(summary, { bold = true }),
			build.code(discovery_log),
			build.heading(t("DIAG_SCREEN")),
			build.code(screen_dump ~= "" and screen_dump or t("DIAG_NOT_SEEN"), { fill = true }),
			build.buttons({
				{ label = t("DIAG_COPY"), action = "copy", style = astral.ButtonStyle.Secondary },
				{ label = t("DIAG_RESET"), action = "reset", style = astral.ButtonStyle.Danger },
			}),
		},
	}, function(action)
		if action == "copy" then
			-- astral.ui.copy takes up to 16 KiB.
			astral.ui.copy((summary .. "\n" .. discovery_log .. "\n\n" .. screen_dump):sub(1, 16000))
		elseif action == "reset" then
			astral.storage.remove(ANCHOR_KEY)
			label_node = nil
			sheet:close()
		end
	end)
end

section:switch("askWhenEmpty", t("ASK_WHEN_EMPTY"), true, { subtitle = t("ASK_WHEN_EMPTY_SUBTITLE") })
section:button("diagnostics", t("DIAG_TITLE"), open_diagnostics, { subtitle = t("DIAG_SUBTITLE") })

local function hold_ban(request)
	local chosen = picked_reason()
	if chosen then
		picked = nil
		astral.time.after(50, astral.ui.refresh)
		return ban_changes(request, chosen.text, chosen.delete_seconds)
	end
	if discord_reason(request) or astral.settings.get("askWhenEmpty", true) ~= true then
		return nil
	end
	local reasons = filled_reasons()
	local text_first = astral.settings.get("isTextInputDefault", false) == true
	if #reasons == 0 and not text_first then
		return nil
	end

	local done = false
	local draft = ""
	local original = discord_reason(request)
	local label = target_label(request)
	local sheet

	local function finish(changes)
		if done then
			return
		end
		done = true
		astral.net.release(request.id, changes)
		if sheet then
			sheet:close()
		end
	end

	local function render()
		local items = {}
		if label then
			items[#items + 1] = build.text(label, { color = astral.SheetColor.Muted })
		end
		if text_first then
			for _, item in ipairs(custom_input_items(draft)) do
				items[#items + 1] = item
			end
		end
		if #reasons > 0 then
			items[#items + 1] = build.heading(t("YOUR_REASONS"))
			for index, reason in ipairs(reasons) do
				items[#items + 1] = reason_row(index, reason)
			end
		end
		if not text_first then
			items[#items + 1] = build.heading(t("OTHER"))
			for _, item in ipairs(custom_input_items(draft)) do
				items[#items + 1] = item
			end
		end
		items[#items + 1] = build.divider()
		items[#items + 1] = build.row({ action = "keep", padding = 12 }, {
			build.column({ spacing = 2, grow = true }, {
				build.text(t("KEEP"), { bold = true }),
				build.text(original or t("NO_REASON"), { size = 13, color = astral.SheetColor.Muted, lines = 2 }),
			}),
		})
		return { title = t("BAN_TITLE"), expanded = true, items = items }
	end

	sheet = astral.ui.sheet(render(), function(action, value)
		local kind, index = split_action(action)
		if action == "closed" or action == "keep" then
			finish(nil)
		elseif kind == "pick" and reasons[index] then
			finish(ban_changes(request, reasons[index].text, reasons[index].delete_seconds))
		elseif action == "draft" then
			local was_empty = trim(draft) == ""
			draft = tostring(value or ""):sub(1, MAX_REASON_LENGTH)
			if was_empty ~= (trim(draft) == "") then
				sheet:update(render())
			end
		elseif action == "custom" or action == "custom_button" then
			if action == "custom" then
				draft = tostring(value or ""):sub(1, MAX_REASON_LENGTH)
			end
			if trim(draft) ~= "" then
				finish(ban_changes(request, draft, nil))
			end
		end
	end)
	return astral.net.HOLD
end

astral.net.intercept({ method = "PUT", path = BAN_PATH, request = hold_ban })
astral.net.intercept({ method = "POST", path = BULK_BAN_PATH, request = hold_ban })
