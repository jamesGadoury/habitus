-- Markdown preview in a split, for when no browser can reach the preview: a
-- remote host over ssh, inside tmux.
--
-- The page the browser preview serves is rendered by headless Chrome in
-- scripts/md_pane.py, which hands back a PNG whenever the page repaints (an
-- edit, a scroll-sync jump, a resize). This module shows each frame in a
-- scratch window with the kitty graphics protocol, using Unicode placeholders:
-- the buffer holds placeholder characters whose foreground colour names the
-- image, and the terminal draws the image over them. Neovim treats them as
-- ordinary text, so the image moves, clips and redraws with the window, and
-- inside tmux it stays in its pane.
--
-- Every frame is sent under one image id per Neovim, replacing the last, so
-- the placeholder text only changes when the window's size does. Images live
-- in the terminal window that received them, so a terminal that attaches
-- later (another ssh connection, a reopened terminal) shows blank placeholders
-- until the newest frame is sent again. That happens on FocusGained and, in
-- tmux, when a client appears that was not attached before: tmux reports
-- focus to a pane only when the pane goes from unfocused to focused, and a
-- client attaching beside a focused one changes nothing.
--
-- Inside tmux the image commands need allow-passthrough on Neovim's pane, and
-- "all" rather than "on": "on" drops them silently whenever the pane is not
-- on screen (another tmux window), and the page keeps repainting regardless.
-- "all" needs tmux 3.4; an older tmux gets "on" and a warning.
-- Passthrough lets anything printed in the pane talk to the terminal, so the
-- pane's own setting is put back when the preview closes or Neovim exits
-- normally. A Neovim that is killed leaves "all" behind.

local M = {}

local bit = require "bit"

local SCRIPT = vim.fn.stdpath "config" .. "/scripts/md_pane.py"
local CHROME = vim.env.MD_PANE_CHROME or "/opt/chrome-headless-shell/chrome-headless-shell"
local INSTALLER = "setup/install-chrome-headless.sh"
local STALE_DAYS = 45 -- warn when Chrome has not been updated for this long
local CLIENT_POLL_MS = 2000 -- how often to ask tmux for its client list
local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
local HL = "MdPaneImage"

-- Row/column diacritics from kitty's rowcolumn-diacritics.txt: the Nth mark
-- on a placeholder cell means row or column N-1 of the image.
-- stylua: ignore
local DIACRITICS = {
  0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F, 0x0346, 0x034A,
  0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357, 0x035B, 0x0363, 0x0364, 0x0365,
  0x0366, 0x0367, 0x0368, 0x0369, 0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F,
  0x0483, 0x0484, 0x0485, 0x0486, 0x0487, 0x0592, 0x0593, 0x0594, 0x0595, 0x0597,
  0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1, 0x05A8, 0x05A9,
  0x05AB, 0x05AC, 0x05AF, 0x05C4, 0x0610, 0x0611, 0x0612, 0x0613, 0x0614, 0x0615,
  0x0616, 0x0617, 0x0657, 0x0658, 0x0659, 0x065A, 0x065B, 0x065D, 0x065E, 0x06D6,
  0x06D7, 0x06D8, 0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0, 0x06E1, 0x06E2,
  0x06E4, 0x06E7, 0x06E8, 0x06EB, 0x06EC, 0x0730, 0x0732, 0x0733, 0x0735, 0x0736,
  0x073A, 0x073D, 0x073F, 0x0740, 0x0741, 0x0743, 0x0745, 0x0747, 0x0749, 0x074A,
  0x07EB, 0x07EC, 0x07ED, 0x07EE, 0x07EF, 0x07F0, 0x07F1, 0x07F3, 0x0816, 0x0817,
  0x0818, 0x0819, 0x081B, 0x081C, 0x081D, 0x081E, 0x081F, 0x0820, 0x0821, 0x0822,
  0x0823, 0x0825, 0x0826, 0x0827, 0x0829, 0x082A, 0x082B, 0x082C, 0x082D, 0x0951,
  0x0953, 0x0954, 0x0F82, 0x0F83, 0x0F86, 0x0F87, 0x135D, 0x135E, 0x135F, 0x17DD,
  0x193A, 0x1A17, 0x1A75, 0x1A76, 0x1A77, 0x1A78, 0x1A79, 0x1A7A, 0x1A7B, 0x1A7C,
  0x1B6B, 0x1B6D, 0x1B6E, 0x1B6F, 0x1B70, 0x1B71, 0x1B72, 0x1B73, 0x1CD0, 0x1CD1,
  0x1CD2, 0x1CDA, 0x1CDB, 0x1CE0, 0x1DC0, 0x1DC1, 0x1DC3, 0x1DC4, 0x1DC5, 0x1DC6,
  0x1DC7, 0x1DC8, 0x1DC9, 0x1DCB, 0x1DCC, 0x1DD1, 0x1DD2, 0x1DD3, 0x1DD4, 0x1DD5,
  0x1DD6, 0x1DD7, 0x1DD8, 0x1DD9, 0x1DDA, 0x1DDB, 0x1DDC, 0x1DDD, 0x1DDE, 0x1DDF,
  0x1DE0, 0x1DE1, 0x1DE2, 0x1DE3, 0x1DE4, 0x1DE5, 0x1DE6, 0x1DFE, 0x20D0, 0x20D1,
  0x20D4, 0x20D5, 0x20D6, 0x20D7, 0x20DB, 0x20DC, 0x20E1, 0x20E7, 0x20E9, 0x20F0,
  0x2CEF, 0x2CF0, 0x2CF1, 0x2DE0, 0x2DE1, 0x2DE2, 0x2DE3, 0x2DE4, 0x2DE5, 0x2DE6,
  0x2DE7, 0x2DE8, 0x2DE9, 0x2DEA, 0x2DEB, 0x2DEC, 0x2DED, 0x2DEE, 0x2DEF, 0x2DF0,
  0x2DF1, 0x2DF2, 0x2DF3, 0x2DF4, 0x2DF5, 0x2DF6, 0x2DF7, 0x2DF8, 0x2DF9, 0x2DFA,
  0x2DFB, 0x2DFC, 0x2DFD, 0x2DFE, 0x2DFF, 0xA66F, 0xA67C, 0xA67D, 0xA6F0, 0xA6F1,
  0xA8E0, 0xA8E1, 0xA8E2, 0xA8E3, 0xA8E4, 0xA8E5, 0xA8E6, 0xA8E7, 0xA8E8, 0xA8E9,
  0xA8EA, 0xA8EB, 0xA8EC, 0xA8ED, 0xA8EE, 0xA8EF, 0xA8F0, 0xA8F1, 0xAAB0, 0xAAB2,
  0xAAB3, 0xAAB7, 0xAAB8, 0xAABE, 0xAABF, 0xAAC1, 0xFE20, 0xFE21, 0xFE22, 0xFE23,
  0xFE24, 0xFE25, 0xFE26, 0x10A0F, 0x10A38, 0x1D185, 0x1D186, 0x1D187, 0x1D188, 0x1D189,
  0x1D1AA, 0x1D1AB, 0x1D1AC, 0x1D1AD, 0x1D242, 0x1D243, 0x1D244,
}

---@class MdPaneState
---@field buf integer
---@field win integer
---@field job integer
---@field id integer image id, also the placeholder foreground colour
---@field cols integer
---@field rows integer
---@field frame? string newest PNG, kept to resend
---@field restore_passthrough? fun() puts tmux allow-passthrough back
---@field clients? uv.uv_timer_t polls tmux for newly attached clients
---@field augroup integer
---@type MdPaneState?
local state

local url ---@type string? newest preview URL, from the plugin's on_start hook

-- Terminal output -------------------------------------------------------------

local tty_fd ---@type integer|false|nil

--- A blocking handle on our terminal, opened afresh by path.
---
--- Not io.stdout: the TUI process shares that open file and libuv puts it in
--- non-blocking mode, so once the pty buffer fills, a write stores part of an
--- image chunk and stdio drops the rest. A new open has its own (blocking)
--- flags, and one blocking write(2) to a tty is not interleaved with other
--- writers, so each chunk arrives whole even while the TUI redraws. O_NOCTTY
--- keeps the server from adopting the terminal as its controlling tty.
---@return integer|false
local function tty()
  if tty_fd == nil then
    local path = vim.uv.fs_readlink "/proc/self/fd/1"
    local c = vim.uv.constants
    tty_fd = path and path:match "^/dev/" and vim.uv.fs_open(path, bit.bor(c.O_WRONLY, c.O_NOCTTY), 0) or false
  end
  return tty_fd
end

local function write(data)
  if vim.env.TMUX then data = "\27Ptmux;" .. data:gsub("\27", "\27\27") .. "\27\\" end
  -- Where Neovim has it (0.12), its UI channel carries the bytes and the tty
  -- handle below is not used.
  if vim.api.nvim_ui_send then return vim.api.nvim_ui_send(data) end
  local fd = tty()
  if not fd then
    io.stdout:write(data)
    io.stdout:flush()
    return
  end
  local from = 1
  while from <= #data do
    local n = vim.uv.fs_write(fd, from == 1 and data or data:sub(from))
    if not n or n <= 0 then return end
    from = from + n
  end
end

---@param control string
---@param payload? string
local function graphics(control, payload) write("\27_G" .. control .. (payload and (";" .. payload) or "") .. "\27\\") end

--- Cell size in pixels: the kernel's window size for our terminal, else what
--- tmux reports for the client, else a common default.
---@return integer, integer
local function cell_size()
  local ok, w, h = pcall(function()
    local ffi = require "ffi"
    pcall(
      ffi.cdef,
      [[
      typedef struct { unsigned short row, col, xpixel, ypixel; } md_pane_winsize;
      int ioctl(int, unsigned long, ...);
    ]]
    )
    local sz = ffi.new "md_pane_winsize"
    if ffi.C.ioctl(1, 0x5413, sz) ~= 0 or sz.xpixel == 0 or sz.col == 0 then return end
    return math.floor(sz.xpixel / sz.col), math.floor(sz.ypixel / sz.row)
  end)
  if ok and w then return w, h end
  if vim.env.TMUX then
    local out = vim.fn.system { "tmux", "display", "-p", "#{client_cell_width} #{client_cell_height}" }
    local cw, ch = out:match "(%d+) (%d+)"
    if cw and tonumber(cw) > 0 then return tonumber(cw), tonumber(ch) end
  end
  return 10, 20
end

--- Set allow-passthrough to "all" on our tmux pane.
---@return fun()? restore puts the pane's own setting back; nil outside tmux
local function tmux_passthrough_all()
  local pane = vim.env.TMUX_PANE
  if not (vim.env.TMUX and pane) then return nil end
  ---@return string output, boolean ok
  local function tmux(...)
    local out = vim.fn.system { "tmux", ... }
    return vim.trim(out), vim.v.shell_error == 0
  end
  -- Empty when the pane has no setting of its own and inherits the window's.
  local own, shown = tmux("show", "-pv", "-t", pane, "allow-passthrough")
  if not shown then own = "" end
  local _, set = tmux("set", "-p", "-t", pane, "allow-passthrough", "all")
  if not set then
    tmux("set", "-p", "-t", pane, "allow-passthrough", "on")
    vim.notify(
      "md-pane: this tmux has no allow-passthrough all (needs 3.4); the preview "
        .. "will miss updates made while its tmux window is in the background",
      vim.log.levels.WARN
    )
  end
  return function()
    if own == "" then
      -- Unset, not "off": an override here would mask a setting inherited later.
      tmux("set", "-pu", "-t", pane, "allow-passthrough")
    else
      tmux("set", "-p", "-t", pane, "allow-passthrough", own)
    end
  end
end

--- Resend the frame when tmux lists a client it did not list before; see the
--- header for why FocusGained does not cover this.
---@return uv.uv_timer_t
local function watch_clients(resend)
  local seen ---@type table<string, true>?
  -- The clients of the session tmux resolves our pane to. Where several
  -- sessions share the window that is only one of them, so a client of
  -- another can be missed, or resent to when tmux's choice changes.
  local list = { "tmux", "list-clients", "-t", vim.env.TMUX_PANE, "-F", "#{client_name} #{client_created}" }
  local timer = assert(vim.uv.new_timer())
  timer:start(
    0,
    CLIENT_POLL_MS,
    vim.schedule_wrap(function()
      vim.system(list, { text = true, timeout = CLIENT_POLL_MS }, function(res)
        if res.code ~= 0 then return end
        local now, fresh = {}, false
        for line in res.stdout:gmatch "[^\n]+" do
          now[line] = true
          if seen and not seen[line] then fresh = true end
        end
        seen = now
        if fresh then vim.schedule(resend) end
      end)
    end)
  )
  return timer
end

-- Drawing ---------------------------------------------------------------------

local function send_frame()
  if not (state and state.frame) then return end
  local data = vim.base64.encode(state.frame)
  local chunk = 4096
  for i = 1, #data, chunk do
    local more = i + chunk <= #data and 1 or 0
    local control = i == 1 and ("a=t,f=100,t=d,q=2,i=%d,m=%d"):format(state.id, more) or ("m=%d"):format(more)
    graphics(control, data:sub(i, i + chunk - 1))
  end
  -- Re-placed every time: replacing an image's data drops its placements.
  graphics(("a=p,U=1,q=2,i=%d,c=%d,r=%d"):format(state.id, state.cols, state.rows))
end

local function fill_placeholders()
  local lines = {}
  local rest = PLACEHOLDER:rep(state.cols - 1)
  for row = 1, state.rows do
    -- The first cell names row and column; the rest of the row follows on.
    lines[row] = PLACEHOLDER .. vim.fn.nr2char(DIACRITICS[row]) .. vim.fn.nr2char(DIACRITICS[1]) .. rest
  end
  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false
  vim.api.nvim_buf_set_extmark(state.buf, vim.api.nvim_create_namespace "md_pane", 0, 0, {
    id = 1,
    end_row = state.rows - 1,
    line_hl_group = HL,
  })
end

local function helper_send(msg)
  if state and state.job then pcall(vim.fn.chansend, state.job, vim.json.encode(msg) .. "\n") end
end

--- The image's size in pixels and the width of one cell, which is what the
--- helper scales the page's text to.
---@return { width: integer, height: integer, cell: integer }
local function pixel_size()
  local cw, ch = cell_size()
  return { width = state.cols * cw, height = state.rows * ch, cell = cw }
end

--- Size the image to the window; tell the helper when that changed.
local function fit()
  if not (state and vim.api.nvim_win_is_valid(state.win)) then return end
  local cols = vim.api.nvim_win_get_width(state.win)
  local rows = math.min(vim.api.nvim_win_get_height(state.win), #DIACRITICS)
  if cols == state.cols and rows == state.rows then return end
  state.cols, state.rows = cols, rows
  fill_placeholders()
  helper_send(vim.tbl_extend("error", { cmd = "resize" }, pixel_size()))
end

-- Lifecycle -------------------------------------------------------------------

function M.close()
  if not state then return end
  local s = state
  state = nil
  pcall(vim.api.nvim_del_augroup_by_id, s.augroup)
  if s.job then pcall(vim.fn.jobstop, s.job) end
  graphics(("a=d,d=I,q=2,i=%d"):format(s.id))
  if s.clients then
    s.clients:stop()
    s.clients:close()
  end
  if s.restore_passthrough then s.restore_passthrough() end
  if vim.api.nvim_win_is_valid(s.win) and #vim.api.nvim_list_wins() > 1 then vim.api.nvim_win_close(s.win, true) end
  if vim.api.nvim_buf_is_valid(s.buf) then pcall(vim.api.nvim_buf_delete, s.buf, { force = true }) end
end

--- Windows that leave nothing to work in when they are all that is left
--- beside the preview: the file tree and the outline.
local SIDEBARS = { ["neo-tree"] = true, aerial = true }

--- Is `win` an ordinary window, as opposed to a float or a sidebar?
---@param win integer
---@return boolean
local function is_working_window(win)
  if vim.api.nvim_win_get_config(win).relative ~= "" then return false end
  return not SIDEBARS[vim.bo[vim.api.nvim_win_get_buf(win)].filetype]
end

--- Leave when the preview has outlived every window it sat beside, so that
--- quitting the last of them does not strand it as a window to quit again.
--- Closes the preview's tab page, or Neovim if that is the only one; `confirm`
--- asks about unsaved buffers that are no longer in any window.
local function leave_if_alone()
  if not (state and vim.api.nvim_win_is_valid(state.win)) then return end
  local tab = vim.api.nvim_win_get_tabpage(state.win)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if win ~= state.win and is_working_window(win) then return end
  end
  if #vim.api.nvim_list_tabpages() > 1 then
    vim.cmd.tabclose(vim.api.nvim_tabpage_get_number(tab))
  else
    vim.cmd "confirm qall"
  end
end

local function on_helper_line(line)
  local ok, ev = pcall(vim.json.decode, line)
  if not (ok and type(ev) == "table" and state) then return end
  if ev.event == "frame" then
    local fd = io.open(ev.path, "rb")
    if not fd then return end
    state.frame = fd:read "*a"
    fd:close()
    send_frame()
  elseif ev.event == "error" then
    vim.notify("md-pane: " .. tostring(ev.message), vim.log.levels.ERROR)
  end
end

local function warn_if_stale()
  local stat = vim.uv.fs_stat(CHROME)
  if not stat then return end
  local days = math.floor((os.time() - stat.mtime.sec) / 86400)
  if days > STALE_DAYS then
    vim.notify(
      ("md-pane: headless Chrome is %d days old and gets no automatic security updates; rerun %s"):format(
        days,
        INSTALLER
      ),
      vim.log.levels.WARN
    )
  end
end

--- Record the preview's URL. Called from the preview plugin's on_start hook,
--- which fires on every :MarkdownPreview, before this module needs it.
---@param u string
function M.set_url(u) url = u end

---@return boolean
function M.is_open() return state ~= nil end

function M.open()
  if state then return end
  if vim.fn.executable(CHROME) == 0 then
    vim.notify(("md-pane: no headless Chrome at %s; run %s"):format(CHROME, INSTALLER), vim.log.levels.ERROR)
    return
  end
  if not vim.o.termguicolors then
    vim.notify("md-pane: needs 'termguicolors', which carries the image id", vim.log.levels.ERROR)
    return
  end
  warn_if_stale()

  -- Start or retarget the preview without opening a browser tab: the pane is
  -- the viewer. on_start (see plugins/markdown-preview.lua) records the URL.
  local preview = require "markdown_preview"
  local open_browser = preview.config.open_browser
  preview.config.open_browser = false
  local ok, err = pcall(vim.cmd.MarkdownPreview)
  preview.config.open_browser = open_browser
  if not (ok and url) then
    vim.notify("md-pane: preview did not start: " .. tostring(err or "no URL"), vim.log.levels.ERROR)
    return
  end

  local source_win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "md_pane"
  vim.bo[buf].modifiable = false
  vim.cmd "botright vsplit"
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.api.nvim_win_set_width(win, math.floor(vim.o.columns / 2))
  for opt, value in pairs {
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    statuscolumn = "",
    colorcolumn = "",
    wrap = false,
    list = false,
    spell = false,
    cursorline = false,
    cursorcolumn = false,
    winfixbuf = true,
  } do
    vim.wo[win][opt] = value
  end
  vim.api.nvim_set_current_win(source_win)

  -- One id per Neovim, so two editors sharing a terminal do not overwrite
  -- each other's frames. The pid fits: the id doubles as a 24-bit colour, and
  -- Linux pids stay below 2^22.
  local id = vim.fn.getpid()
  vim.api.nvim_set_hl(0, HL, { fg = ("#%06x"):format(id) })

  state = {
    buf = buf,
    win = win,
    id = id,
    cols = 0,
    rows = 0,
    restore_passthrough = tmux_passthrough_all(),
    augroup = vim.api.nvim_create_augroup("md_pane", { clear = true }),
  }

  local partial = ""
  state.job = vim.fn.jobstart({ "python3", "-I", SCRIPT }, {
    on_stdout = function(_, data)
      -- data is split on newlines; the last element is an unfinished line.
      data[1] = partial .. data[1]
      partial = table.remove(data)
      for _, line in ipairs(data) do
        if line ~= "" then on_helper_line(line) end
      end
    end,
    on_exit = function(_, code)
      if state and code ~= 0 then vim.notify(("md-pane: renderer exited (%d)"):format(code), vim.log.levels.WARN) end
    end,
  })
  if state.job <= 0 then
    vim.notify("md-pane: could not start " .. SCRIPT, vim.log.levels.ERROR)
    M.close()
    return
  end

  fit()
  helper_send(vim.tbl_extend("error", { cmd = "open", url = url }, pixel_size()))

  local group = state.augroup
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, { group = group, callback = fit })
  -- A newly attached terminal has never received the image; see the header.
  vim.api.nvim_create_autocmd("FocusGained", { group = group, callback = send_frame })
  if vim.env.TMUX and vim.env.TMUX_PANE then state.clients = watch_clients(send_frame) end
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function() vim.api.nvim_set_hl(0, HL, { fg = ("#%06x"):format(id) }) end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(args)
      local closing = tonumber(args.match)
      if closing == win then
        vim.schedule(M.close)
      elseif closing and vim.api.nvim_win_is_valid(closing) and is_working_window(closing) then
        -- Only a working window going can leave the preview alone, and only
        -- its going is acted on: were every closing float to count, declining
        -- the `confirm` would bring the question back with the next popup.
        vim.schedule(leave_if_alone)
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = M.close })
end

function M.toggle()
  if state then
    M.close()
  else
    M.open()
  end
end

return M
