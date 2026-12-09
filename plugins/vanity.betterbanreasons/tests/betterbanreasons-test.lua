local storage = {}
local settings = {}
local hooks = {}
local released = {}
local sheets = {}
local declared = {}
local patches = {}
local inserts = {}
local nodes = {}
local copied = nil
local refreshes = 0
local now = 1000000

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

local function new_astral()
	return {
		ButtonStyle = { Primary = "primary", Secondary = "secondary", Danger = "danger" },
		Direction = { Column = "column" },
		SheetColor = { Muted = "muted" },
		InsertNodeType = { View = "view", Text = "text" },
		InsertPosition = { Start = "start" },
		i18n = {
			t = function(key, data)
				if data and data.name then return key .. ":" .. data.name end
				if data and data.count then return key .. ":" .. data.count end
				if data and data.duration then return key .. ":" .. data.duration end
				if data and data.id then return key .. ":" .. data.id .. " " .. data.path end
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
			remove = function(key) storage[key] = nil end,
		},
		time = {
			now_ms = function() return now end,
			after = function(_ms, callback) callback() end,
		},
		ui = {
			build = {
				heading = item("heading"),
				text = item("text"),
				code = item("code"),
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
			patch = function(selector, callback) patches[#patches + 1] = { selector = selector, callback = callback } end,
			insert = function(selector, build, on_press)
				-- Taps arrive the way astral routes them: the action rides in a tap id
				-- "astral.tap.<n>:<action>:<key>" that is split on the first two ":".
				local function press(node, action)
					local tap = "astral.tap.7:" .. action .. ":key"
					local rest = tap:sub(#"astral.tap." + 1)
					local after_registration = rest:match("^[^:]*:(.*)$")
					local routed = after_registration and after_registration:match("^([^:]*):")
					if routed then
						on_press(node, routed)
					end
				end
				inserts[#inserts + 1] = { selector = selector, build = build, on_press = press }
			end,
			node = function(id) return nodes[id] end,
			refresh = function() refreshes = refreshes + 1 end,
			copy = function(text) copied = text end,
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
end

astral = new_astral()
dofile(arg[1])

local ban = hooks.PUT
local bulk = hooks.POST
assert(ban and ban.path == "^/api/v%d+/guilds/%d+/bans/(%d+)$")
assert(bulk and bulk.path == "^/api/v%d+/guilds/%d+/bulk%-ban$")
assert(declared.isTextInputDefault == false and declared.askWhenEmpty == true)
assert(type(declared.reasons) == "function" and type(declared.diagnostics) == "function")
assert(#patches == 2 and patches[1].selector.text_suffix == "Reason for Ban")
assert(#inserts == 0, "no insert until the ban screen has been found")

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

local function has_text(items, wanted)
	for _, node in ipairs(items) do
		if node.text == wanted or (node.items and has_text(node.items, wanted)) then return true end
	end
	return false
end

-- 1. Nothing to choose from: the ban goes straight through.
assert(ban.request(request("1", "", nil)) == nil and #sheets == 0)

-- 2. Settings editor: type + Add, keyboard submit, blanks ignored, options sheet, rename, duration, remove.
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

-- 3. No chip picked, nothing typed: the fallback sheet; picking a reason rewrites header and duration.
assert(ban.request(request("2", "delete", nil)) == "hold")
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

-- 5. A reason typed in Discord's own box is sent as it is; closing the sheet changes nothing.
local before = #sheets
assert(ban.request(request("4", "", "Typed%20in%20Discord")) == nil and #sheets == before)
assert(ban.request(request("4b", "", nil)) == "hold")
sheets[#sheets].handler("closed", "")
assert(released[3].id == "4b" and released[3].changes == nil)

-- 6. Typed reason in the sheet: empty submits are ignored, punctuation is encoded.
assert(ban.request(request("5", "", nil)) == "hold")
local typed = sheets[#sheets]
typed.handler("custom", "   ")
assert(#released == 3)
typed.handler("draft", "Was rude & spammed")
typed.handler("custom_button", "")
assert(released[4].changes.headers["x-audit-log-reason"] == "Was%20rude%20%26%20spammed")

-- 7. Discord's ban screen: find "Reason for Ban", walk up to an id, register the chips there.
--    ban.screen(1) > wrapper(2) > [header(9), section(3)] ; section(3) > [label(4), input(5)]
nodes[1] = { id = 1, type = "view", identifier = "ban.screen", children = { 2 } }
nodes[2] = { id = 2, type = "view", parent = 1, children = { 9, 3 } }
nodes[9] = { id = 9, type = "view", parent = 2, children = {} }
nodes[3] = { id = 3, type = "view", parent = 2, children = { 4, 5 } }
nodes[4] = { id = 4, type = "text", parent = 3, text = "Reason for Ban", children = {} }
nodes[5] = { id = 5, type = "input", parent = 3, children = {} }
assert(patches[1].callback({ node = 4, text = "Reason for Ban" }) == nil, "the label itself is left alone")
assert(#inserts == 1 and inserts[1].selector.id == "ban.screen" and inserts[1].selector.path == ">>+")
assert(storage.ban_screen_anchor.id == "ban.screen" and storage.ban_screen_anchor.path == ">>+")
patches[1].callback({ node = 4 })
assert(#inserts == 1, "the same node is not walked twice")

local chips = inserts[1].build({})
assert(chips.position == "start" and chips.children[1].text == "NATIVE_HEADER")
assert(chips.children[2].action == "chip_1" and chips.children[2].children[1].text == "Spam account")
assert(chips.children[2].children[2].text == "DELETES:DURATION_3_DAYS")
assert(chips.children[3].action == "chip_2" and chips.children[3].children[2] == nil)

-- Tapping a chip selects it; Ban then sends it without any sheet.
inserts[1].on_press({}, "chip_1")
chips = inserts[1].build({})
assert(chips.children[2].background == 0xFF5865F2 and chips.children[3].background ~= 0xFF5865F2)
assert(chips.children[#chips.children].text == "NATIVE_PICKED_HINT")
inserts[1].on_press({}, "chip_1") -- tap again clears
assert(inserts[1].build({}).children[2].background ~= 0xFF5865F2)
inserts[1].on_press({}, "chip_2")
before = #sheets
local direct = ban.request(request("6", "delete", "Typed"))
assert(type(direct) == "table" and #sheets == before, "a picked chip wins and skips the sheet")
assert(direct.headers["x-audit-log-reason"] == "Raiding" and direct.body == nil)
assert(ban.request(request("7", "", "Typed")) == nil, "the pick is used once")

-- A stale pick is dropped.
inserts[1].on_press({}, "chip_1")
now = now + 11 * 60 * 1000
assert(ban.request(request("8", "", "Typed")) == nil)

-- Chips disappear with the ban screen.
nodes[4] = nil
assert(inserts[1].build({}) == nil)

-- Diagnostics: shows the saved position, copies it, and can reset it.
declared.diagnostics()
local diagnostics = sheets[#sheets]
assert(diagnostics.spec.items[2].text == "DIAG_SAVED:ban.screen >>+")
diagnostics.handler("copy", "")
assert(copied:find("anchor: ban.screen path: >>+", 1, true))
assert(copied:find("view id=ban.screen", 1, true), "the layout starts from the top of the screen")
assert(copied:find("      text id= label= text=Reason for Ban", 1, true), "and reaches the label, indented by depth")
assert(copied:find("input id=", 1, true))
diagnostics.handler("reset", "")
assert(storage.ban_screen_anchor == nil and diagnostics.closed)

-- 8. The saved position is registered again when the plugin starts.
storage.ban_screen_anchor = { id = "ban.screen", path = ">>+" }
patches, inserts, hooks = {}, {}, {}
astral = new_astral()
dofile(arg[1])
assert(#inserts == 1 and inserts[1].selector.path == ">>+")

-- 9. With "ask" off and nothing picked, the ban goes straight through.
settings.askWhenEmpty = false
assert(hooks.PUT.request(request("9", "", nil)) == nil)
settings.askWhenEmpty = nil

-- 10. Text input by default with no saved reasons still asks, input first.
storage.reasons = {}
settings.isTextInputDefault = true
assert(hooks.PUT.request(request("10", "", nil)) == "hold")
local text_first = sheets[#sheets]
assert(text_first.spec.items[2].type == "input" and text_first.spec.items[2].action == "custom")
text_first.handler("keep", "")
assert(released[#released].id == "10" and released[#released].changes == nil)

-- 11. Bulk bans name the member count; unparseable bodies are left alone.
assert(hooks.POST.request({ id = "11", method = "POST", path = "/api/v9/guilds/1/bulk-ban", headers = {}, body = "bulk" }) == "hold")
assert(sheets[#sheets].spec.items[1].text == "BANNING_MEMBERS:3")
storage.reasons = { { text = "Raid", delete_seconds = 0 } }
settings.isTextInputDefault = false
assert(hooks.POST.request({ id = "12", method = "POST", path = "/api/v9/guilds/1/bulk-ban", headers = {}, body = "%%" }) == "hold")
sheets[#sheets].handler("pick:1", "")
local last = released[#released]
assert(last.id == "12" and last.changes.body == nil and last.changes.headers["x-audit-log-reason"] == "Raid")

print("betterbanreasons ok")
