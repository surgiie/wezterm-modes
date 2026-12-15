local wezterm = require("wezterm")

local DEFAULT_KEYS = "fjdkslaghrueiwotnbc"
local COPY_MODE_DELAY_SECONDS = 0.05
local CURSOR_MOVES = {
	h = { action = "MoveLeft", row = 0, col = -1 },
	j = { action = "MoveDown", row = 1, col = 0 },
	k = { action = "MoveUp", row = -1, col = 0 },
	l = { action = "MoveRight", row = 0, col = 1 },
	LeftArrow = { action = "MoveLeft", row = 0, col = -1 },
	DownArrow = { action = "MoveDown", row = 1, col = 0 },
	UpArrow = { action = "MoveUp", row = -1, col = 0 },
	RightArrow = { action = "MoveRight", row = 0, col = 1 },
}
local CATCH_ALL_CHARACTERS =
	"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789`~!@#$%^&*()_+=[]{}\\|;':\",.<>/? -"

--- Hint labels over the viewport's text; the chosen label opens copy mode with
--- the cursor on that token, so `v` can start the selection straight away.
--- Labels are painted on the real screen with pane:inject_output before copy
--- mode opens, and every exit path restores the rows from their escape codes.
--- @param ctx table  Plugin context (HINT, enter_normal, load, hint_keys?, hint_pattern?)
--- @return table     { key_table, open }
return function(ctx)
	local hints = ctx.load("hints.lua")
	local generate_labels = ctx.load("labels.lua").generate_labels
	local keys = ctx.hint_keys or DEFAULT_KEYS
	local pattern = ctx.hint_pattern
	local enter_normal = ctx.enter_normal
	local should_run = ctx.should_run or function() return true end

	local state = {
		tokens = nil,
		label_by_token = nil,
		prefix = "",
		cursor_row = 0,
		columns = 0,
		painted = nil,
		escaped_rows = nil,
		select_mode = false,
		last_target = nil,
	}
	ctx.hint_state = state

	local plain_copy_mode = wezterm.action.Multiple({ wezterm.action.PopKeyTable, wezterm.action.ActivateCopyMode })

	local function paint(pane)
		state.painted = hints.label_cells(state.tokens, state.label_by_token, state.prefix, state.columns)
		pcall(function()
			pane:inject_output(hints.paint_sequence(state.painted, state.plain_rows))
		end)
	end

	local function clear(pane)
		local cells = state.painted
		state.painted = nil
		if not cells then
			return
		end
		local target_pane = state.pane or pane
		local restored, failure = pcall(function()
			target_pane:inject_output(hints.restore_sequence(cells, state.escaped_rows, true))
		end)
		if not restored then
			wezterm.log_warn("wezterm-modes: restoring hint rows failed: " .. tostring(failure))
		end
	end

	local select_key_tables = nil

	local function restore_overrides()
		if not state.overrides_applied then
			return
		end
		state.overrides_applied = false
		local window = state.window
		local previous = state.saved_overrides
		pcall(function()
			window:set_config_overrides(previous)
		end)
	end

	local function reset()
		restore_overrides()
		state.tokens = nil
		state.label_by_token = nil
		state.escaped_rows = nil
		state.plain_rows = nil
		state.prefix = ""
		state.select_mode = false
		state.missed_ticks = 0
	end

	--- Pop the hint table only when it is really on top, so a hint table that
	--- never landed cannot cost the user their copy_mode table.
	local function pop_hint_table(window, pane)
		if window:active_key_table() == ctx.HINT then
			window:perform_action(wezterm.action.PopKeyTable, pane)
		end
	end

	local function cancel(window, pane)
		local was_select_mode = state.select_mode
		clear(pane)
		reset()
		if was_select_mode then
			pop_hint_table(window, pane)
		elseif should_run(pane) then
			window:perform_action(enter_normal, pane)
		else
			window:perform_action(wezterm.action.ClearKeyTableStack, pane)
		end
	end

	local function open_plain_copy_mode(window, pane)
		local was_select_mode = state.select_mode
		clear(pane)
		reset()
		if was_select_mode then
			pop_hint_table(window, pane)
		else
			window:perform_action(plain_copy_mode, pane)
		end
	end

	local function commit(window, pane, token)
		local cursor_row = state.cursor_row
		local was_select_mode = state.select_mode
		clear(pane)
		reset()
		local previous_target = state.last_target
		local landing = { row = token.row, col = token.col }
		if was_select_mode then
			local anchor = previous_target or { row = cursor_row, col = 0 }
			local is_forward = token.row > anchor.row or (token.row == anchor.row and token.col >= anchor.col)
			if is_forward then
				landing.col = token.col + token.length - 1
			end
		end
		state.last_target = landing
		if was_select_mode then
			pop_hint_table(window, pane)
		else
			window:perform_action(plain_copy_mode, pane)
		end

		local steps
		if not was_select_mode then
			steps = hints.copy_mode_steps(cursor_row, token)
		elseif previous_target then
			steps = hints.copy_mode_steps(previous_target.row, landing)
		else
			steps = hints.copy_mode_absolute_steps(landing)
		end
		local actions = { wezterm.action.EmitEvent("wezterm-modes-hint-noop") }
		for _, step in ipairs(steps) do
			actions[#actions + 1] = wezterm.action.CopyMode(step)
		end
		wezterm.time.call_after(COPY_MODE_DELAY_SECONDS, function()
			window:perform_action(wezterm.action.Multiple(actions), pane)
		end)
	end

	local function handle_key(window, pane, key)
		if not state.tokens then
			return
		end
		local candidate = state.prefix .. key
		local viable = false
		for token_index, label in pairs(state.label_by_token) do
			if label == candidate then
				commit(window, pane, state.tokens[token_index])
				return
			end
			if label:sub(1, #candidate) == candidate then
				viable = true
			end
		end
		if not viable then
			cancel(window, pane)
			return
		end
		clear(pane)
		state.prefix = candidate
		paint(pane)
	end

	local function backspace(_, pane)
		if not state.tokens then
			return
		end
		clear(pane)
		state.prefix = state.prefix:sub(1, -2)
		paint(pane)
	end

	--- Manual cursor movement while hints are up in copy mode: drop the hints,
	--- then apply the move so the first keypress is not wasted.
	local function move_cursor(window, pane, key)
		if not state.select_mode then
			cancel(window, pane)
			return
		end
		local move = CURSOR_MOVES[key]
		local target = state.last_target
		cancel(window, pane)
		state.last_target = target and { row = target.row + move.row, col = math.max(0, target.col + move.col) }
		wezterm.time.call_after(COPY_MODE_DELAY_SECONDS, function()
			window:perform_action(wezterm.action.CopyMode(move.action), pane)
		end)
	end

	local function plain_copy_mode_callback(window, pane)
		if state.tokens then
			open_plain_copy_mode(window, pane)
		end
	end

	local key_table = {
		{ key = "Escape", mods = "NONE", action = wezterm.action_callback(cancel) },
		{ key = "Backspace", mods = "NONE", action = wezterm.action_callback(backspace) },
		{ key = "v", mods = "NONE", action = wezterm.action_callback(plain_copy_mode_callback) },
	}

	local bound = { Escape = true, Backspace = true, v = true }
	for key in keys:gmatch(".") do
		if not bound[key] then
			bound[key] = true
			key_table[#key_table + 1] = {
				key = key,
				mods = "NONE",
				action = wezterm.action_callback(function(window, pane)
					if state.select_mode and CURSOR_MOVES[key] then
						move_cursor(window, pane, key)
					else
						handle_key(window, pane, key)
					end
				end),
			}
		end
	end

	local cancel_action = wezterm.action_callback(cancel)
	local catch_all_keys = {}
	for character in CATCH_ALL_CHARACTERS:gmatch(".") do
		catch_all_keys[#catch_all_keys + 1] = character
	end
	for _, name in ipairs({
		"Tab",
		"Enter",
		"Delete",
		"Home",
		"End",
		"PageUp",
		"PageDown",
		"LeftArrow",
		"RightArrow",
		"UpArrow",
		"DownArrow",
	}) do
		catch_all_keys[#catch_all_keys + 1] = name
	end
	for _, key in ipairs(catch_all_keys) do
		if not bound[key] then
			local action = cancel_action
			if CURSOR_MOVES[key] then
				action = wezterm.action_callback(function(window, pane)
					move_cursor(window, pane, key)
				end)
			end
			key_table[#key_table + 1] = { key = key, mods = "NONE", action = action }
		end
		key_table[#key_table + 1] = { key = key, mods = "SHIFT", action = cancel_action }
	end

	--- Paint hints over the viewport, or fall back to plain copy mode when
	--- there is nothing sensible to label.
	--- @param window table        WezTerm Window object
	--- @param pane   table        WezTerm Pane object
	--- @param select_mode boolean? Already in copy mode with a selection started:
	---                            a picked hint extends the selection to that token
	local function open(window, pane, select_mode)
		if state.tokens then
			clear(state.pane or pane)
			reset()
		end
		if not select_mode then
			state.last_target = nil
		end
		local escaped_rows = hints.split_viewport_rows(pane:get_lines_as_escapes())
		local plain_rows = hints.strip_escapes(escaped_rows)
		local tokens = hints.collect_viewport_tokens(plain_rows, pattern or hints.WORD_PATTERN)
		local dimensions = pane:get_dimensions()
		local cursor = pane:get_cursor_position()
		local cursor_row = cursor.y - (dimensions.physical_top or 0)
		local label_keys = keys:gsub("v", "")
		if select_mode then
			label_keys = label_keys:gsub("[hjkl]", "")
		end
		local labels = generate_labels(#tokens, label_keys)
		if #tokens == 0 or #labels < #tokens then
			if not select_mode then
				window:perform_action(wezterm.action.ActivateCopyMode, pane)
			end
			return
		end

		local anchor_row, anchor_col = cursor_row, cursor.x
		if select_mode and state.last_target then
			anchor_row, anchor_col = state.last_target.row, state.last_target.col
		end

		state.tokens = tokens
		state.label_by_token = hints.assign_labels(tokens, labels, anchor_row, anchor_col)
		state.prefix = ""
		state.cursor_row = cursor_row
		state.columns = dimensions.cols
		state.escaped_rows = escaped_rows
		state.plain_rows = plain_rows
		state.select_mode = select_mode == true
		state.pane = pane
		state.window = window
		if select_mode and select_key_tables then
			local previous = window:get_config_overrides() or {}
			local merged = {}
			for name, value in pairs(previous) do
				merged[name] = value
			end
			merged.key_tables = select_key_tables
			state.saved_overrides = previous
			local applied = pcall(function()
				window:set_config_overrides(merged)
			end)
			state.overrides_applied = applied
		end
		state.opened_at = os.time()

		if not select_mode then
			window:perform_action(wezterm.action.ActivateKeyTable({ name = ctx.HINT, one_shot = false }), pane)
		end
		paint(pane)
	end

	--- Build the copy_mode variant used while select-mode hints are up: the
	--- label keys emit events instead of their native copy-mode motions, since a
	--- hint table cannot be stacked on top of copy_mode.
	--- @param key_tables table  The config's full key_tables (copy_mode already patched)
	local function install_select_key_tables(key_tables)
		local label_set = {}
		for character in keys:gmatch(".") do
			if not character:match("[vhjkl]") then
				label_set[character] = true
			end
		end
		local variant = {}
		for _, existing in ipairs(key_tables.copy_mode or {}) do
			local key_name = tostring(existing.key):gsub("^mapped:", "")
			local is_plain = existing.mods == nil or existing.mods == "NONE"
			if not (is_plain and label_set[key_name]) then
				variant[#variant + 1] = existing
			end
		end
		for character in pairs(label_set) do
			local event_name = "wezterm-modes-hint-label-" .. character
			wezterm.on(event_name, function(window, pane)
				if state.tokens and state.select_mode then
					handle_key(window, pane, character)
				end
			end)
			variant[#variant + 1] = { key = character, mods = "NONE", action = wezterm.action.EmitEvent(event_name) }
		end
		local tables = {}
		for name, table_value in pairs(key_tables) do
			tables[name] = table_value
		end
		tables.copy_mode = variant
		select_key_tables = tables
	end

	local start_selection = wezterm.action.CopyMode({ SetSelectionMode = "Cell" })

	--- Copy-mode `v`: start a cell selection, then label the viewport so a
	--- typed hint extends it to that token.
	local copy_mode_select_binding = {
		key = "v",
		mods = "NONE",
		action = wezterm.action_callback(function(window, pane)
			window:perform_action(start_selection, pane)
			open(window, pane, true)
		end),
	}

	--- Focus left the pane (overlay, pane switch) with hints up: the key table
	--- stack is cleared elsewhere, so drop the paint and state here.
	local function abandon()
		if state.tokens then
			clear(state.pane)
			reset()
		end
	end

	--- Wrap a copy-mode h/j/k/l/arrow binding. Select-mode hints cannot use a
	--- stacked hint table (it never lands on top of copy_mode), so copy_mode
	--- itself notices the move: hints are dropped, then the move is applied the
	--- same delayed way move_cursor does it.
	--- @param binding table  copy_mode key binding
	--- @return table
	local function wrap_copy_mode_movement(binding, key_name)
		local move = CURSOR_MOVES[key_name or binding.key]
		local wrapped = {}
		for field, value in pairs(binding) do
			wrapped[field] = value
		end
		local event_name = "wezterm-modes-copy-mode-move-" .. tostring(key_name or binding.key)
		wezterm.on(event_name, function(window, pane)
			if state.tokens and state.select_mode then
				local target = state.last_target
				clear(pane)
				reset()
				if target then
					state.last_target = { row = target.row + move.row, col = math.max(0, target.col + move.col) }
				end
				wezterm.time.call_after(COPY_MODE_DELAY_SECONDS, function()
					window:perform_action(wezterm.action.CopyMode("MoveToSelectionOtherEnd"), pane)
					window:perform_action(wezterm.action.CopyMode("MoveToSelectionOtherEnd"), pane)
				end)
			end
		end)
		wrapped.action = wezterm.action.Multiple({
			wezterm.action.EmitEvent(event_name),
			binding.action,
		})
		return wrapped
	end

	wezterm.on("wezterm-modes-copy-mode-dismiss", function(window, pane)
		if state.tokens and state.select_mode then
			clear(pane)
			reset()
			state.last_target = nil
			wezterm.time.call_after(COPY_MODE_DELAY_SECONDS, function()
				window:perform_action(wezterm.action.CopyMode("MoveToSelectionOtherEnd"), pane)
				window:perform_action(wezterm.action.CopyMode("MoveToSelectionOtherEnd"), pane)
			end)
		end
	end)

	--- Wrap any other copy-mode binding (`$`, `0`, `G`, `w`, ctrl motions...):
	--- hints are dropped, then the native action runs.
	--- @param binding table  copy_mode key binding
	--- @return table
	local function wrap_copy_mode_dismiss(binding)
		local wrapped = {}
		for field, value in pairs(binding) do
			wrapped[field] = value
		end
		wrapped.action = wezterm.action.Multiple({
			wezterm.action.EmitEvent("wezterm-modes-copy-mode-dismiss"),
			binding.action,
		})
		return wrapped
	end

	return {
		key_table = key_table,
		wrap_copy_mode_dismiss = wrap_copy_mode_dismiss,
		open = open,
		copy_mode_select_binding = copy_mode_select_binding,
		abandon = abandon,
		wrap_copy_mode_movement = wrap_copy_mode_movement,
		install_select_key_tables = install_select_key_tables,
	}
end
