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
	if vim.fn.has("nvim-0.11") == 1 then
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
	vim.wo[win].statusline = " fzf"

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
					on_done(result[1])
				end
			end)
		end,
	})

	vim.cmd("startinsert")
end

-- ───────────────────────── pickers ─────────────────────────

function M.buffers()
	local cur = api.nvim_get_current_buf()
	local infos = fn.getbufinfo({ buflisted = 1 })
	table.sort(infos, function(a, b)
		return a.lastused > b.lastused
	end)

	local lines = {}
	for _, info in ipairs(infos) do
		if info.bufnr ~= cur then
			local name = info.name ~= "" and fn.fnamemodify(info.name, ":~:.") or "[No Name]"
			local flag = info.changed == 1 and " [+]" or ""
			-- "<bufnr>\t<display>"; fzf only shows field 2, we parse field 1 back out
			lines[#lines + 1] = info.bufnr .. "\t" .. name .. flag
		end
	end
	if #lines == 0 then
		vim.notify("fzf.lua: no other buffers", vim.log.levels.INFO)
		return
	end

	local infile = fn.tempname()
	fn.writefile(lines, infile)

	open_term(
		"cat " .. fn.shellescape(infile) .. " | " .. fzf_cmd("--delimiter='\\t' --with-nth=2.."),
		function(sel)
			local nr = tonumber(sel:match("^(%d+)\t"))
			if nr and api.nvim_buf_is_valid(nr) then
				api.nvim_win_set_buf(0, nr)
			end
		end,
		{ infile }
	)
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
	open_term(source .. " | " .. fzf_cmd(), function(sel)
		vim.cmd.edit(fn.fnameescape(sel))
	end)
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
		"--ansi --disabled --delimiter=: --nth=4.. "
			.. "--bind="
			.. fn.shellescape("change:reload:" .. rg)
	)
	open_term(cmd, function(sel)
		sel = strip_ansi(sel) -- fzf --ansi keeps the escape codes in its output
		local file, lnum, col = sel:match("^(.-):(%d+):(%d+):")
		if file then
			vim.cmd.edit(fn.fnameescape(file))
			api.nvim_win_set_cursor(0, { tonumber(lnum), tonumber(col) - 1 })
			vim.cmd("normal! zvzz")
		end
	end)
end

function M.setup()
	vim.keymap.set({ "n", "v", "i", "t" }, "<c-j>", M.buffers, { desc = "fzf buffers" })
	vim.keymap.set({ "n", "v", "i", "t" }, "<c-k>", M.files, { desc = "fzf files" })
	vim.keymap.set({ "n", "v", "i", "t" }, "<c-g>", M.grep, { desc = "fzf live grep" })
end

return M
