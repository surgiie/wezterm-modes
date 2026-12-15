local wezterm = require("wezterm")
local M = {}

-- ── Mode name constants ───────────────────────────────────────────────────────

local NORMAL  = "normal_mode"
local DELETE  = "delete_mode"
local YANK    = "yank_mode"
local MOTION  = "motion_mode"
local REPLACE = "replace_mode"
local KEYMAP  = "keymap_mode"
local COUNT   = "count_mode"
local JUMP    = "jump_mode"
local HINT    = "hint_mode"

-- ── Shared actions ────────────────────────────────────────────────────────────

local enter_normal = wezterm.action.ActivateKeyTable({ name = NORMAL, one_shot = false, replace_current = true })
local enter_insert = wezterm.action.ClearKeyTableStack
local noop         = wezterm.action.DisableDefaultAssignment

-- ── Shared constants ──────────────────────────────────────────────────────────

-- All printable keys are swallowed in normal mode so they don't reach the shell.
-- Specific keys override these with intentional actions.
local SWALLOWED_KEYS = {
	"a","b","c","d","e","f","g","h","i","j","k","l","m",
	"n","o","p","q","r","s","t","u","v","w","x","y","z",
	"A","B","C","D","E","F","G","H","I","J","K","L","M",
	"N","O","P","Q","R","S","T","U","V","W","X","Y","Z",
	"1","2","3","4","5","6","7","8","9","0",
	"`","~","!","@","#","$","%","^","&","*","(",")","_",
	"+","=","[","]","{","}","\\","|",";","'",":",'"',
	",",".","<",">","/","?","-"," ",
}

-- WezTerm sends some shifted combos as key=digit mods=SHIFT rather than the
-- resulting symbol, so these need an explicit SHIFT entry to be swallowed too.
local SWALLOWED_SHIFT = {
	"1","2","3","4","5","6","7","8","9","0","-","=","[","]","\\",";","'",",",".","/"," ",
}

-- ── Shared mutable state ──────────────────────────────────────────────────────
-- Plain Lua tables (not WezTerm objects), closed over by action_callbacks across
-- mode files, so state can persist between keystrokes within a single config load.

-- Pending numeric prefix (e.g. the "3" in "3dw"). `n` is nil when no count is pending.
local count_state = { n = nil }

-- Last repeatable normal-mode change, replayed by `.`.
-- `run` is a function(window, pane) or nil when nothing has run yet.
local last_change = { run = nil }

--- Record a repeatable action and immediately run it once.
--- Call this instead of window:perform_action for anything `.` should be able to repeat.
--- @param window table     WezTerm Window object
--- @param pane   table     WezTerm Pane object
--- @param fn     function  function(window, pane) — performs the change
local function do_change(window, pane, fn)
	last_change.run = fn
	fn(window, pane)
end

--- Build an action that deletes to end/start of line and returns to normal mode.
--- Uses readline CTRL+K (delete to EOL) and/or CTRL+U (delete to SOL).
--- @param keys table  Array of action.SendKey tables (e.g. CTRL+K, CTRL+U)
--- @return table      action_callback for use in key table
local function delete_to_line_bound(keys)
	return wezterm.action_callback(function(window, pane)
		do_change(window, pane, function(w, p)
			local actions = {}
			for _, key_action in ipairs(keys) do
				table.insert(actions, key_action)
			end
			table.insert(actions, enter_normal)
			w:perform_action(wezterm.action.Multiple(actions), p)
		end)
	end)
end

--- Type or run a configured keymap's command in the pane.
--- Files on disk are sourced directly; otherwise the resolved command string
--- is typed, honoring `execute` (run vs. just type) and an optional
--- `<cursor>` placeholder that leaves the cursor mid-command.
---
--- Delivered via the action queue (SendString/SendKey), not pane:send_text,
--- and prefixed with a throwaway SPACE: typing ":x" fast enough can drop the
--- first byte of the injected input (races the triggering keystroke), and a
--- leading space is inert to the shell either way (` cmd` runs like `cmd`).
--- The type-only (`execute = false`) path uses a leading CTRL+B instead of a
--- space (a no-op at column 0), since that text stays on the line to be
--- edited and a stray leading space would stay visible.
--- @param window  table  WezTerm Window object
--- @param pane    table  WezTerm Pane object
--- @param binding table  Keymap entry: { action, execute? }
--- @return boolean  true when a command was submitted to the shell
local function execute_command(window, pane, binding)
	local raw      = type(binding.action) == "function" and binding.action(pane) or (binding.action or "")
	local cmd      = raw:match("^%s*(.-)%s*$")
	local execute  = binding.execute ~= false
	local expanded = cmd:gsub("^~", os.getenv("HOME") or "~")

	-- Lead with the key-table pop so it and the typing land as one ordered unit.
	local actions   = { enter_insert }
	local submitted = false
	local ctrl_b    = wezterm.action.SendKey({ key = "b", mods = "CTRL" })

	local f = io.open(expanded, "r")
	if f then
		f:close()
		table.insert(actions, wezterm.action.SendString(" " .. expanded .. "\n"))
		submitted = true
	elseif not execute then
		local before = cmd:match("^(.-)%<cursor%>") or cmd
		local after  = cmd:match("%<cursor%>(.*)$") or ""
		-- Leading CTRL+B soaks up the dropped byte without adding a visible char.
		table.insert(actions, ctrl_b)
		table.insert(actions, wezterm.action.SendString(before .. after))
		-- One CTRL+B per trailing char, walking the cursor back to <cursor>.
		for _ = 1, #after do table.insert(actions, ctrl_b) end
	else
		table.insert(actions, wezterm.action.SendString(" " .. cmd .. "\n"))
		submitted = true
	end

	window:perform_action(wezterm.action.Multiple(actions), pane)
	return submitted
end

-- ── Plugin directory (for loading sibling files) ──────────────────────────────

local plugin_dir = (function()
	local dir_override = rawget(_G, "WEZTERM_MODES_DIR")
	if dir_override then
		return dir_override
	end
	local ok, list = pcall(function() return wezterm.plugin.list() end)
	if ok and list then
		for _, entry in ipairs(list) do
			if (entry.url or ""):find("wezterm-modes", 1, true) and (entry.plugin_dir or "") ~= "" then
				return entry.plugin_dir
			end
		end
	end
	return wezterm.home_dir .. "/projects/wezterm-modes"
end)()

--- Load and return a plugin-relative file via dofile.
--- @param path string  Relative path under plugin/
--- @return any         Whatever the file returns
local function load(path)
	return dofile(plugin_dir .. "/plugin/" .. path)
end

-- ── Default shell detection ───────────────────────────────────────────────────

--- Return true when the pane's foreground process is a known shell.
--- Used as the default should_run predicate.
--- @param pane table  WezTerm Pane object
--- @return boolean
local function pane_is_shell(pane)
	if pane:is_alt_screen_active() then return false end
	local proc = (pane:get_foreground_process_name() or ""):lower()
	for _, shell in ipairs({ "bash", "zsh", "sh", "fish" }) do
		if proc:find(shell, 1, true) then return true end
	end
	return false
end

--- Replace copy mode's `v` so starting a selection also paints hints.
--- Builds on the config's own copy_mode table, else WezTerm's defaults.
local MOVEMENT_KEYS = {
	h = true, j = true, k = true, l = true,
	LeftArrow = true, DownArrow = true, UpArrow = true, RightArrow = true,
}

local function install_copy_mode_select(config, binding, wrap_movement, wrap_dismiss)
	local copy_mode_table = config.key_tables.copy_mode
	if not copy_mode_table then
		local loaded, default_tables = pcall(function() return wezterm.gui.default_key_tables() end)
		if not loaded or not default_tables then
			wezterm.log_warn("wezterm-modes: copy-mode `v` hints disabled, default_key_tables unavailable: " .. tostring(default_tables))
			return
		end
		copy_mode_table = default_tables.copy_mode
	end
	local patched = {}
	for _, existing in ipairs(copy_mode_table) do
		local key_name = tostring(existing.key):gsub("^mapped:", "")
		local is_plain = existing.mods == nil or existing.mods == "NONE"
		local is_plain_v = key_name == "v" and is_plain
		if not is_plain_v then
			if is_plain and MOVEMENT_KEYS[key_name] then
				existing = wrap_movement(existing, key_name)
			else
				existing = wrap_dismiss(existing)
			end
			patched[#patched + 1] = existing
		end
	end
	patched[#patched + 1] = binding
	config.key_tables.copy_mode = patched
end

-- ── Public API ────────────────────────────────────────────────────────────────

--- Wire all vim-mode key tables and events into a WezTerm config.
---
--- @param config table  WezTerm config_builder object
--- @param opts   table  Optional settings:
---   - should_run        function(pane, pane_is_shell, mode) → boolean
---                       Called on every focus/status tick; plugin is a no-op when false.
---                       Receives the built-in pane_is_shell so callers can delegate.
---                       Governs modal editing only (default check: pane is a shell);
---                       visual mode is governed by visual_exclude.
---   - visual_exclude    string[]  Lua patterns; visual mode (hints, copy mode) is
---                       disabled in panes whose foreground process name or title
---                       matches any of them, case-insensitively, and runs everywhere
---                       else (default: vim/nvim)
---   - visual_key        table|false  Global binding for visual mode, active in any pane
---                       not matched by visual_exclude; elsewhere the key is
---                       passed through (default: { key = "x", mods = "CTRL|SHIFT" };
---                       false disables)
---   - key_table_timeout number   Timeout ms for multi-key sequences like gg/dd (default: 2000)
---   - icon               string  Icon shown in left status when plugin is inactive (e.g. "🔥")
---   - left_status_prefix function(pane) → string?
---                       Called on every status tick; its return value (already
---                       wezterm.format-encoded, or plain text) is prepended to
---                       whatever this plugin puts in the left status - lets
---                       callers add their own app-specific decoration (e.g. a
---                       border block reflecting some other app's state) without
---                       this plugin needing to know anything about it.
---   - starship          table   Publish the mode to a per-pane state file for a
---                              starship custom module (omit to disable):
---                              { state_dir? = "$XDG_RUNTIME_DIR/wezterm-modes",
---                                badge? = true  -- false hides the left-status mode badge at shell prompts
---                                redraw? = true  -- SIGUSR1 a zsh at its prompt when the
---                                  mode changes so a TRAPUSR1 can reset the prompt;
---                                  false disables }
---   - keymaps          table[]  Keymap-mode bindings (omit to disable keymap mode)
---                                Each entry: { key, description, command, execute?, confirm? }
---   - jump_keys        string  Label alphabet for `/` (word-jump), most-reachable
---                              keys first (default: "fjdkslaghrueiwotnvbc")
---   - jump_pattern     string  Lua pattern selecting `/`'s targets (default:
---                              "%S+" — every whitespace-separated token, so
---                              "pod-edge-0" or "-it" are each one target)
---   - hint_keys        string  Label alphabet for `v` (viewport hints); "v" is
---                              reserved for plain copy mode
---                              (default: "fjdkslaghrueiwotnbc")
---   - hint_pattern     string  Lua pattern selecting `v`'s targets (default: words, paths and URLs of 3+ characters; a custom pattern matches any length)
function M.apply_to_config(config, opts)
	opts = opts or {}

	local visual_exclusion = load("visual_exclude.lua")
	local visual_exclude = opts.visual_exclude or visual_exclusion.DEFAULT_PATTERNS
	local normal_should_run = opts.should_run
		and function(pane) return opts.should_run(pane, pane_is_shell, "normal") end
		or pane_is_shell
	local function should_run(pane, mode)
		if mode == "visual" then return not visual_exclusion.pane_matches(pane, visual_exclude) end
		return normal_should_run(pane)
	end
	local visual_key = opts.visual_key
	if visual_key == nil then visual_key = { key = "x", mods = "CTRL|SHIFT" } end
	local keymaps   = opts.keymaps or {}
	local kt_timeout = opts.key_table_timeout or 2000
	local icon       = opts.icon or ""
	local left_status_prefix = opts.left_status_prefix

	config.key_tables = config.key_tables or {}
	config.keys       = config.keys or {}

	-- shared context passed to each mode builder
	-- Contract for mode implementers: each mode builder receives a ctx table with:
	--   Mode names: NORMAL, DELETE, YANK, MOTION, REPLACE, KEYMAP, COUNT, JUMP
	--   Shared actions: enter_normal, enter_insert, noop
	--   Shared constants: SWALLOWED_KEYS, SWALLOWED_SHIFT (key arrays)
	--   Shared helpers: delete_to_line_bound, do_change, execute_command
	--   Config: should_run(pane, mode?), kt_timeout, keymaps, jump_keys, jump_pattern, icon, left_status_prefix, starship
	--   Mutable state: count_state, last_change (preserved across keystrokes within a config load)
	--   Utilities: load (to load sibling files), pane_is_shell, nested_kts (key_tables array)
	-- Modes export a function(ctx) that returns a key binding table for WezTerm.
	local ctx
	ctx = {
		NORMAL          = NORMAL,
		DELETE          = DELETE,
		YANK            = YANK,
		MOTION          = MOTION,
		REPLACE         = REPLACE,
		KEYMAP          = KEYMAP,
		COUNT           = COUNT,
		JUMP            = JUMP,
		enter_normal    = enter_normal,
		enter_insert    = enter_insert,
		noop            = noop,
		should_run      = should_run,
		kt_timeout      = kt_timeout,
		keymaps         = keymaps,
		execute_command = function(window, pane, binding)
			if execute_command(window, pane, binding) then
				ctx.mark_command_sent(pane)
			end
		end,
		nested_kts      = config.key_tables,
		count_state     = count_state,
		last_change     = last_change,
		do_change       = do_change,
		jump_keys       = opts.jump_keys,
		jump_pattern    = opts.jump_pattern,
		HINT            = HINT,
		hint_keys       = opts.hint_keys,
		hint_pattern    = opts.hint_pattern,
		icon           = icon,
		left_status_prefix = left_status_prefix,
		load            = load,
		pane_is_shell   = pane_is_shell,
		starship        = opts.starship,
		SWALLOWED_KEYS  = SWALLOWED_KEYS,
		SWALLOWED_SHIFT = SWALLOWED_SHIFT,
		delete_to_line_bound = delete_to_line_bound,
	}

	-- status.lua first: it stashes ctx.render_jump_status, which jump.lua
	-- uses to paint the JUMP badge into the left status.
	load("status.lua")(ctx)
	ctx.jump = load("jump.lua")(ctx)
	ctx.hint = load("hint_mode.lua")(ctx)

	--- QuickSelect is an overlay this plugin cannot detect, and the global
	--- Escape binding below would swallow the Escape that cancels it. A caller
	--- that launches one flags it here so Escape is forwarded to the overlay.
	local picker_state = { active = false }
	M.mark_picker_open = function()
		picker_state.active = true
	end
	M.mark_picker_closed = function()
		picker_state.active = false
	end

	config.key_tables[MOTION]  = load("modes/motion.lua")(ctx)
	config.key_tables[REPLACE] = load("modes/replace.lua")(ctx)
	config.key_tables[DELETE]  = load("modes/delete.lua")(ctx)
	config.key_tables[COUNT]   = load("modes/count.lua")(ctx)
	config.key_tables[JUMP]    = ctx.jump.key_table
	config.key_tables[HINT]    = ctx.hint.key_table
	install_copy_mode_select(config, ctx.hint.copy_mode_select_binding, ctx.hint.wrap_copy_mode_movement, ctx.hint.wrap_copy_mode_dismiss)
	if #keymaps > 0 then
		config.key_tables[KEYMAP] = load("modes/keymap.lua")(ctx)
	end
	config.key_tables[YANK]    = load("modes/yank.lua")(ctx)
	config.key_tables[NORMAL]  = load("modes/normal.lua")(ctx)
	ctx.hint.install_select_key_tables(config.key_tables)

	-- Escape: enter normal if shell, pass through otherwise
	table.insert(config.keys, {
		key = "Escape", mods = "NONE",
		action = wezterm.action_callback(function(window, pane)
			if picker_state.active then
				picker_state.active = false
				window:perform_action(wezterm.action.SendKey({ key = "Escape" }), pane)
			end
			if should_run(pane) then
				window:perform_action(enter_normal, pane)
			else
				window:perform_action(wezterm.action.SendKey({ key = "Escape" }), pane)
			end
		end),
	})

	if visual_key then
		table.insert(config.keys, {
			key = visual_key.key, mods = visual_key.mods or "NONE",
			action = wezterm.action_callback(function(window, pane)
				if should_run(pane, "visual") then
					ctx.hint.open(window, pane)
				else
					window:perform_action(wezterm.action.SendKey({ key = visual_key.key, mods = visual_key.mods }), pane)
				end
			end),
		})
	end

	wezterm.on("window-config-reloaded", function(window, pane)
		if should_run(pane) then
			window:perform_action(enter_insert, pane)
		end
	end)

	wezterm.on("pane-focus-changed", function(window, pane)
		count_state.n = nil
		last_change.run = nil
		ctx.hint.abandon()
		if should_run(pane) then
			window:perform_action(enter_insert, pane)
		else
			window:perform_action(wezterm.action.ClearKeyTableStack, pane)
		end
	end)

end

M.enter_normal = enter_normal
--- Set by setup; call when a QuickSelect picker is launched / finished.
M.mark_picker_open = nil
M.mark_picker_closed = nil
M.enter_insert = enter_insert
M.SWALLOWED_KEYS = SWALLOWED_KEYS
M.SWALLOWED_SHIFT = SWALLOWED_SHIFT
M.delete_to_line_bound = delete_to_line_bound

return M
