-- tiny fzf wrapper: runs the real fzf binary inside a :terminal
-- covers: buffers, files, live grep
local api = vim.api
local fn = vim.fn

local M = {}

-- ───────────────────────── helpers ─────────────────────────

-- build fzf's --color from the active colorscheme so it matches nvim
local function fzf_colors()
	if not vim.o.termguicolors then
		return "--color=16"
	end
	local function hex(names, attr)
		for _, name in ipairs(names) do
			local ok, hl = pcall(api.nvim_get_hl, 0, { name = name, link = false })
			if ok and hl and hl[attr] then
				return string.format("#%06x", hl[attr])
			end
		end
	end
	local spec = {
		{ "fg", { "Normal" }, "fg" },
		{ "hl", { "Special" }, "fg" },
		{ "fg+", { "CursorLine", "Normal" }, "fg" },
		{ "bg+", { "CursorLine", "Visual" }, "bg" },
		{ "hl+", { "Special" }, "fg" },
		{ "info", { "Comment" }, "fg" },
		{ "prompt", { "Function" }, "fg" },
		{ "pointer", { "Special" }, "fg" },
		{ "marker", { "String" }, "fg" },
		{ "spinner", { "Comment" }, "fg" },
		{ "header", { "Comment" }, "fg" },
		{ "border", { "FloatBorder", "Comment" }, "fg" },
	}
	-- bg/gutter = -1 means "terminal default", i.e. nvim's Normal background
	local parts = { "bg:-1", "gutter:-1" }
	for _, s in ipairs(spec) do
		local c = hex(s[2], s[3])
		if c then
			parts[#parts + 1] = s[1] .. ":" .. c
		end
	end
	return "--color=" .. table.concat(parts, ",")
end

local function fzf_cmd(extra)
	return table.concat({
		"fzf",
		"--layout=reverse",
		"--info=inline",
		"--no-separator",
		"--no-scrollbar",
		"--prompt='> '",
		fn.shellescape(fzf_colors()),
		extra or "",
	}, " ")
end

local function strip_ansi(s)
	return (s:gsub("\27%[[%d;]*m", ""))
end

local function start_job(cmd, opts)
	-- run through sh so pipes/redirects work even if 'shell' is fish/nu/etc.
	local argv = { "sh", "-c", cmd }
	if fn.has("nvim-0.11") == 1 then
		opts.term = true
		return fn.jobstart(argv, opts)
	end
	return fn.termopen(argv, opts)
end

-- run `cmd` in a bottom terminal split; fzf's selection goes to a temp file
local function open_term(cmd, on_done, cleanup)
	if fn.executable("fzf") ~= 1 then
		vim.notify("fzf.lua: `fzf` not found in PATH", vim.log.levels.ERROR)
		return
	end

	local out = fn.tempname()
	local origin = api.nvim_get_current_win()

	-- `new` gives a fresh scratch buffer, so we never turn the user's buffer into a terminal
	vim.cmd("botright 15new")
	local win = api.nvim_get_current_win()
	local buf = api.nvim_get_current_buf()

	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].filetype = "fzf"
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].cursorline = false
	vim.wo[win].list = false
	vim.wo[win].statusline = " fzf: " .. vim.fn.fnamemodify(vim.fn.getcwd(), ":~")

	-- let fzf receive keys it uses itself (<c-j>/<c-k> = down/up, <c-g> = abort)
	-- instead of re-triggering our global mappings from inside the terminal
	for _, key in ipairs({ "<c-j>", "<c-k>", "<c-g>" }) do
		vim.keymap.set("t", key, key, { buffer = buf, nowait = true, remap = false })
	end

	start_job(cmd .. " > " .. fn.shellescape(out), {
		env = { COLORTERM = "truecolor" },
		on_exit = function()
			vim.schedule(function()
				local ok, result = pcall(fn.readfile, out)
				fn.delete(out)
				for _, path in ipairs(cleanup or {}) do
					fn.delete(path)
				end
				if api.nvim_win_is_valid(win) then
					api.nvim_win_close(win, true)
				end
				if api.nvim_win_is_valid(origin) then
					api.nvim_set_current_win(origin)
				end
				if ok and result[1] and result[1] ~= "" then
					-- hand over every selected line so pickers can act on multi-selections
					local sels = {}
					for _, line in ipairs(result) do
						if line ~= "" then
							sels[#sels + 1] = line
						end
					end
					on_done(sels[1], sels)
				end
			end)
		end,
	})

	vim.cmd("startinsert")
	return win, buf
end

-- ───────────────────────── pickers ─────────────────────────

-- listed buffers as fzf input lines: "<bufnr>\t<display>"; fzf shows field 2 only
local function buffer_lines(exclude)
	local infos = fn.getbufinfo({ buflisted = 1 })
	table.sort(infos, function(a, b)
		return a.lastused > b.lastused
	end)
	local lines = {}
	for _, info in ipairs(infos) do
		if not exclude[info.bufnr] then
			local name = info.name ~= "" and fn.fnamemodify(info.name, ":~:.") or "[No Name]"
			local flag = info.changed == 1 and " [+]" or ""
			lines[#lines + 1] = info.bufnr .. "\t" .. name .. flag
		end
	end
	return lines
end

-- called over RPC by fzf's <c-x> binding: drop the buffer, then rewrite the picker's
-- source file so the following `reload` shows the updated list
function M._close_buffer(nr)
	local state = M._buffers
	nr = tonumber(nr)
	if not state or not api.nvim_buf_is_valid(state.term) then
		return 0
	end
	if not nr or not api.nvim_buf_is_valid(nr) then
		return 0
	end
	if vim.bo[nr].modified then
		-- any prompt would be swallowed by the terminal, so refuse instead of discarding
		vim.notify("fzf.lua: buffer has unsaved changes", vim.log.levels.WARN)
		return 0
	end
	if not pcall(api.nvim_buf_delete, nr, { force = false }) then
		return 0
	end
	fn.writefile(buffer_lines({ [state.origin] = true, [state.term] = true }), state.infile)
	return 1
end

-- an address we can talk to nvim over; started on demand and cached (serverstart
-- returns an empty string once a server already exists)
local cached_addr
local function server_addr()
	if cached_addr then
		return cached_addr
	end
	if fn.serverlist and #fn.serverlist() > 0 then
		cached_addr = fn.serverlist()[1]
		return cached_addr
	end
	local ok, addr = pcall(fn.serverstart)
	if ok and addr and addr ~= "" then
		cached_addr = addr
		return addr
	end
end

function M.buffers()
	local origin = api.nvim_get_current_buf()
	local lines = buffer_lines({ [origin] = true })
	if #lines == 0 then
		vim.notify("fzf.lua: no other buffers", vim.log.levels.INFO)
		return
	end
	local infile = fn.tempname()
	fn.writefile(lines, infile)

	local addr = server_addr()
	local bind = ""
	local header = ""
	local script = fn.tempname()
	if addr then
		-- A script keeps the bufnr as $1 instead of tangling quotes through fzf's own `sh -c`.
		-- {1} is fzf's first-field placeholder: the bufnr of the entry under the cursor.
		-- the expr is double-quoted so sh expands $1; it holds no double quotes itself
		local expr = "luaeval('require[[fzf]]._close_buffer(_A)', $1)"
		fn.writefile({
			"#!/bin/sh",
			"exec "
				.. fn.shellescape(vim.v.progpath)
				.. " --server "
				.. fn.shellescape(addr)
				.. " --remote-expr "
				.. '"'
				.. expr
				.. '"',
		}, script)
		fn.setfperm(script, "rwx------")
		local value = "ctrl-x:execute-silent("
			.. fn.shellescape(script)
			.. " {1})+reload(cat "
			.. fn.shellescape(infile)
			.. ")"
		bind = " --bind=" .. fn.shellescape(value)
		-- single-quoted so fzf passes the text through untouched; the header is a plain string
		header = " --header='<c-x> to close buffer'"
	else
		vim.notify("fzf.lua: no rpc server, <c-x> close unavailable", vim.log.levels.WARN)
	end

	local _, term = open_term(
		"cat " .. fn.shellescape(infile) .. " | " .. fzf_cmd("--delimiter='\\t' --with-nth=2.." .. header .. bind),
		function(sel)
			local nr = tonumber(sel:match("^(%d+)\t"))
			if nr and api.nvim_buf_is_valid(nr) then
				api.nvim_win_set_buf(0, nr)
			end
		end,
		{ infile, script }
	)
	M._buffers = { infile = infile, origin = origin, term = term }
end

local function files_source()
	if fn.executable("fd") == 1 then
		return "fd --type f --type l --type d --hidden --exclude .git --color=never"
	elseif fn.executable("fdfind") == 1 then
		return "fdfind --type f --type l --type d --hidden --exclude .git --color=never"
	elseif fn.executable("rg") == 1 then
		return "rg --files --hidden --glob '!.git'"
	end
end

function M.files()
	local source = files_source()
	if not source then
		vim.notify("fzf.lua: need `fd` or `rg` for file search", vim.log.levels.ERROR)
		return
	end
	open_term(
		source
			.. " | "
			.. fzf_cmd(
				"--multi --preview-window=right:55% --header='<c-o> to xdg-open' "
					.. [[--preview='sh -c "if [ -d {} ]; then ls -goAh --group-directories-first --color=always {}; else cat {} 2>/dev/null; fi"']]
					.. " --bind=" .. fn.shellescape("ctrl-o:execute-silent(xdg-open {} 2>/dev/null)")
			),
		function(sel, sels)
			if #sels > 1 then
				local items = {}
				for _, path in ipairs(sels) do
					items[#items + 1] = { filename = path }
				end
				fn.setqflist(items, "r")
				vim.cmd("copen")
				return
			end
			vim.cmd.edit(fn.fnameescape(sel))
		end
	)
end

function M.grep()
	if fn.executable("rg") ~= 1 then
		vim.notify("fzf.lua: `rg` not found in PATH", vim.log.levels.ERROR)
		return
	end
	-- `-e` so queries starting with "-" aren't parsed as flags; `|| true` keeps fzf
	-- from showing stale results when rg exits non-zero (no match / bad regex)
	local rg = "rg --line-number --column --no-heading --color=always --smart-case --hidden"
		.. " --glob '!.git' -e {q} || true"
	local cmd = fzf_cmd(
		"--ansi --disabled --multi --delimiter=: --nth=4.. "
			.. "--bind="
			.. fn.shellescape("change:reload:" .. rg)
	)
	open_term(cmd, function(sel, sels)
		local items = {}
		for _, line in ipairs(sels) do
			line = strip_ansi(line) -- fzf --ansi keeps the escape codes in its output
			-- "path:lnum:col:the line"; the text is everything after the third colon
			local file, lnum, col, text = line:match("^(.-):(%d+):(%d+):(.*)$")
			if file then
				items[#items + 1] = {
					filename = file,
					lnum = tonumber(lnum),
					col = tonumber(col),
					text = (text or ""):gsub("^%s+", ""),
				}
			end
		end
		if #items == 0 then
			return
		end
		if #items == 1 then
			local it = items[1]
			vim.cmd.edit(fn.fnameescape(it.filename))
			api.nvim_win_set_cursor(0, { it.lnum, it.col - 1 })
			vim.cmd("normal! zvzz")
			return
		end
		fn.setqflist(items, "r")
		vim.cmd("copen")
	end)
end

function M.setup()
	vim.keymap.set({ "n", "v", "i", "t" }, "<c-j>", M.buffers, { desc = "fzf buffers" })
	vim.keymap.set({ "n", "v", "i", "t" }, "<c-k>", M.files, { desc = "fzf files" })
	vim.keymap.set({ "n", "v", "i", "t" }, "<c-g>", M.grep, { desc = "fzf live grep" })
end

return M
