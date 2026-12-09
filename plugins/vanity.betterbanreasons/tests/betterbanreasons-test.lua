local storage = {}
local settings = {}
local hooks = {}
local released = {}
local sheets = {}
local declared = {}

local function json_encode(value)
	local keys = {}
	for key in pairs(value) do
		keys[#keys + 1] = key
	end
	table.sort(keys)
	local parts = {}
	for _, key in ipairs(keys) do
		parts[#parts + 1] = key .. "=" .. tostring(value[key])
	end
	return table.concat(parts, ",")
end

local function item(kind)
	return function(text_or_fields, fields)
		local node = type(fields) == "table" and fields or {}
		node.type = kind
		node.text = type(text_or_fields) == "string" and text_or_fields or nil
		return node
	end
end

astral = {
	ButtonStyle = { Primary = "primary", Secondary = "secondary", Danger = "danger" },
	Direction = { Column = "column" },
	SheetColor = { Muted = "muted" },
	i18n = {
		t = function(key, data)
			if data and data.name then return key .. ":" .. data.name end
			if data and data.count then return key .. ":" .. data.count end
			if data and data.duration then return key .. ":" .. data.duration end
			return key
		end,
	},
	settings = {
		section = function(_section_title)
			return {
				button = function(_self, key, _title, callback) declared[key] = callback end,
				switch = function(_self, key, _title, default) declared[key] = default end,
			}
		end,
		notice = function() end,
		get = function(key, fallback)
			if settings[key] == nil then return fallback end
			return settings[key]
		end,
	},
	storage = {
		get = function(key, fallback) return storage[key] or fallback end,
		set = function(key, value) storage[key] = value end,
	},
	ui = {
		build = {
			heading = item("heading"),
			text = item("text"),
			input = function(action, fields) fields.type = "input"; fields.action = action; return fields end,
			button = function(label, action, fields)
				local node = fields or {}
				node.type, node.label, node.action = "button", label, action
				return node
			end,
			buttons = function(entries, fields)
				local node = fields or {}
				node.type, node.buttons = "buttons", entries
				return node
			end,
			row = function(fields, children) fields.type = "row"; fields.items = children; return fields end,
			column = function(fields, children) fields.type = "column"; fields.items = children; return fields end,
			divider = function() return { type = "divider" } end,
		},
		sheet = function(spec, handler)
			local handle = { spec = spec, handler = handler, closed = false }
			handle.update = function(self, next_spec) self.spec = next_spec end
			handle.close = function(self)
				self.closed = true
				self.handler("closed", "")
			end
			sheets[#sheets + 1] = handle
			return handle
		end,
	},
	net = {
		HOLD = "hold",
		intercept = function(spec) hooks[spec.method] = spec end,
		release = function(id, changes) released[#released + 1] = { id = id, changes = changes } end,
	},
	json = {
		decode = function(body)
			if body == "delete" then return { delete_message_seconds = 3600 } end
			if body == "bulk" then return { user_ids = { "1", "2", "3" } } end
			error("bad json")
		end,
		encode = json_encode,
	},
	text = { truncate = function(text, limit) return text:sub(1, limit) end },
	discord = {
		user = function(id)
			if id == "42" then return { id = "42", username = "spammer", global_name = "Spam Bot" } end
			return nil
		end,
	},
}

dofile(arg[1])

local ban = hooks.PUT
local bulk = hooks.POST
assert(ban and ban.path == "^/api/v%d+/guilds/%d+/bans/(%d+)$")
assert(bulk and bulk.path == "^/api/v%d+/guilds/%d+/bulk%-ban$")
assert(declared.isTextInputDefault == false and type(declared.reasons) == "function")

local function request(id, body, reason)
	return {
		id = id,
		method = "PUT",
		path = "/api/v9/guilds/1/bans/42",
		headers = { ["x-audit-log-reason"] = reason, ["content-type"] = "application/json", ["content-length"] = "9" },
		body = body,
	}
end

local function find_action(items, wanted)
	for _, node in ipairs(items) do
		if node.action == wanted then return node end
		if node.items then
			local found = find_action(node.items, wanted)
			if found then return found end
		end
		for _index, button in ipairs(node.buttons or {}) do
			if button.action == wanted then return button end
		end
	end
	return nil
end

-- 1. Nothing to choose from: the ban goes straight through.
assert(ban.request(request("1", "", nil)) == nil and #sheets == 0)

local function has_text(items, wanted)
	for _, node in ipairs(items) do
		if node.text == wanted or (node.items and has_text(node.items, wanted)) then return true end
	end
	return false
end

-- 2. Settings editor: type + Add, keyboard submit, blanks ignored, rename, duration, remove.
declared.reasons()
local editor = sheets[1]
assert(editor.spec.footer[1].key == "new:0" and editor.spec.footer[1].value == nil)
editor.handler("add_button", "") -- nothing typed: ignored
assert(storage.reasons == nil)
editor.handler("draft", "Spam acc")
editor.handler("add_button", "")
assert(#storage.reasons == 1 and storage.reasons[1].text == "Spam acc")
assert(editor.spec.footer[1].key == "new:1", "the new-reason box is emptied after adding")
editor.handler("add_button", "") -- draft was cleared
editor.handler("add", "   ")
editor.handler("add", "Temporary")
assert(#storage.reasons == 2)
editor.handler("reason:2", "")
local options = sheets[#sheets]
assert(find_action(options.spec.items, "remove").style == "danger")
options.handler("remove", "")
assert(options.closed and #storage.reasons == 1)
editor.handler("reason:1", "")
sheets[#sheets].handler("edit", "")
local rename = sheets[#sheets]
assert(rename.spec.items[1].text == "Spam acc")
rename.handler("save", "") -- nothing typed: stays open
assert(not rename.closed)
rename.handler("rename_text", "Spam account")
rename.handler("save", "")
assert(rename.closed and storage.reasons[1].text == "Spam account")
editor.handler("reason:1", "")
sheets[#sheets].handler("duration", "")
local picker = sheets[#sheets]
picker.handler("duration:7", "") -- Previous 3 days
assert(picker.closed)
editor.handler("pick:9", "") -- unknown actions are ignored
assert(#storage.reasons == 1)
assert(storage.reasons[1].text == "Spam account" and storage.reasons[1].delete_seconds == 259200)
assert(has_text(editor.spec.items, "DELETES:DURATION_3_DAYS"))
assert(editor.spec.items[1].type == "row" and editor.spec.items[1].action == "reason:1", "each reason is one top-level row")

-- Reopening shows saved reasons as text (Discord's renderer never pre-fills inputs).
editor.handler("closed", "")
declared.reasons()
assert(has_text(sheets[#sheets].spec.items, "Spam account"))

-- Legacy blank entries are hidden; plain-string reasons still load.
storage.reasons[2] = { text = "  " }
storage.reasons[3] = "Raiding"

-- 3. Picking a saved reason rewrites the header (percent-encoded) and the delete duration.
assert(ban.request(request("2", "delete", "Old%20reason")) == "hold")
local ban_sheet = sheets[#sheets]
assert(ban_sheet.spec.items[1].text == "BANNING_USER:Spam Bot")
assert(find_action(ban_sheet.spec.items, "pick:1") and find_action(ban_sheet.spec.items, "pick:2"))
assert(not find_action(ban_sheet.spec.items, "pick:3"), "blank reasons are hidden")
ban_sheet.handler("pick:1", "")
assert(#released == 1 and released[1].id == "2")
local changes = released[1].changes
assert(changes.headers["x-audit-log-reason"] == "Spam%20account")
assert(changes.headers["content-length"] == nil and changes.headers["content-type"] == "application/json")
assert(changes.body == "delete_message_seconds=259200")
assert(ban_sheet.closed and #released == 1, "closing after a pick does not release twice")

-- 4. A reason with Discord's default duration leaves the body alone.
assert(ban.request(request("3", "delete", nil)) == "hold")
sheets[#sheets].handler("pick:2", "")
assert(released[2].changes.headers["x-audit-log-reason"] == "Raiding" and released[2].changes.body == nil)

-- 5. Closing the sheet keeps Discord's own reason untouched.
assert(ban.request(request("4", "", "Original")) == "hold")
sheets[#sheets].handler("closed", "")
assert(released[3].id == "4" and released[3].changes == nil)

-- 6. Typed reason: empty submits are ignored, unicode and punctuation are encoded.
assert(ban.request(request("5", "", nil)) == "hold")
local typed = sheets[#sheets]
typed.handler("custom", "   ")
assert(#released == 3)
typed.handler("draft", "Was rude & spammed")
typed.handler("custom_button", "")
assert(released[4].changes.headers["x-audit-log-reason"] == "Was%20rude%20%26%20spammed")

-- 7. Text input by default with no saved reasons still asks, input first.
storage.reasons = {}
settings.isTextInputDefault = true
assert(ban.request(request("6", "", nil)) == "hold")
local text_first = sheets[#sheets]
assert(text_first.spec.items[2].type == "input" and text_first.spec.items[2].action == "custom")
text_first.handler("keep", "")
assert(released[5].id == "6" and released[5].changes == nil)

-- 8. Bulk bans name the member count; unparseable bodies are left alone.
assert(bulk.request({ id = "7", method = "POST", path = "/api/v9/guilds/1/bulk-ban", headers = {}, body = "bulk" }) == "hold")
assert(sheets[#sheets].spec.items[1].text == "BANNING_MEMBERS:3")
storage.reasons = { { text = "Raid", delete_seconds = 0 } }
assert(bulk.request({ id = "8", method = "POST", path = "/api/v9/guilds/1/bulk-ban", headers = {}, body = "%%" }) == "hold")
sheets[#sheets].handler("pick:1", "")
assert(released[6].changes.body == nil and released[6].changes.headers["x-audit-log-reason"] == "Raid")

print("betterbanreasons ok")
