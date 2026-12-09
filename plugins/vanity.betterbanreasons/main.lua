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
		headers[REASON_HEADER] = url_encode(astral.text.truncate(reason, MAX_REASON_LENGTH, ""))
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

local function hold_ban(request)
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
