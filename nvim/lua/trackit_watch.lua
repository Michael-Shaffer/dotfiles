-- trackit_watch.lua — record normal-mode commands for TrackIt's terminal watcher.
--
-- Loaded from init.lua. Each finished command becomes one JSON line in
--   ~/.local/state/trackit-watch/nvim-YYYY-MM-DD.jsonl
-- with the keys typed, the mode, and the cursor before/after. Insert-mode text
-- is never stored, only how many characters were typed. When a run looks slow
-- (j×5, a long burst of motions for a short move, dw dw dw) it also stores a
-- snapshot: the lines around the start and end, so TrackIt can replay a
-- shorter key sequence in a headless Neovim and check it lands in the same spot.
--
-- Privacy: no snapshots of .env*, keys, ~/.ssh, gpg or password-store files;
-- token-looking strings are masked (letters/digits -> x, same length, so
-- motions over them still replay the same).
--
-- Pause: `twatch off` creates ~/.local/state/trackit-watch/paused; checked
-- every few seconds. Override the folder with $TRACKIT_WATCH_DIR.

local M = {}

local uv = vim.uv or vim.loop
local api = vim.api

local DIR = os.getenv("TRACKIT_WATCH_DIR")
  or ((os.getenv("XDG_STATE_HOME") or (os.getenv("HOME") .. "/.local/state")) .. "/trackit-watch")
local PAUSED = DIR .. "/paused"

local FLUSH_MS = 4000
local CONTEXT = 10      -- lines kept above/below each cursor in a snapshot
local MAX_SPAN = 120    -- skip snapshots wider than this many lines
local RUN_GAP = 10      -- seconds between commands that still count as one run
local BURST_GAP = 3

local queue = {}        -- encoded JSON lines waiting for the next flush
local paused = false
local pending = nil     -- command being typed
local insert = nil      -- current insert-mode stretch: { chars, special, ts }
local run = nil         -- identical consecutive commands
local burst = nil       -- consecutive motion-only commands
local seq = 0
local pid = tostring(uv.os_getpid())

-- Single keys (optionally with a count) that only move the cursor.
local MOTION = {}
for k in ("h j k l w b e W B E ge gE 0 ^ $ _ { } ( ) % H M L gg G n N ; , "
  .. "<Left> <Right> <Up> <Down> <C-d> <C-u> <C-f> <C-b> <C-e> <C-y> <BS> <Space> + - <CR>"):gmatch("%S+") do
  MOTION[k] = true
end

local function now()
  local s, us = uv.gettimeofday()
  return s + us / 1e6
end

local function next_id()
  seq = seq + 1
  return pid .. "-" .. seq
end

local function emit(ev)
  queue[#queue + 1] = vim.json.encode(ev)
end

-- ---------------------------------------------------------------------------
-- Privacy
-- ---------------------------------------------------------------------------
local SENSITIVE = {
  "/%.env[^/]*$", "%.pem$", "%.key$", "%.p12$", "%.pfx$", "%.kdbx$",
  "/id_[%w_]+$", "/%.ssh/", "/%.gnupg/", "/%.password%-store/", "/pass/",
  "/%.netrc$", "/auth%.json$", "/credentials[^/]*$", "/%.agentrc%.local$",
  "/%.config/dotfiles/", "/secrets?/", "%.gpg$", "%.asc$",
}

function M.sensitive(path)
  if path == nil then return true end
  for _, pat in ipairs(SENSITIVE) do
    if path:find(pat) then return true end
  end
  return false
end

local function mask(s)
  return (s:gsub("[%w]", "x"))
end

local SECRET_NAME = { "key", "token", "secret", "passw", "pwd", "auth", "cred" }

-- Blank token-like strings, keeping the length and punctuation.
function M.redact(line)
  line = line:gsub("([%w_%.%-]+)(%s*[=:]%s*)([\"']?)([^%s\"',;]+)", function(name, sep, q, val)
    local lname = name:lower()
    for _, w in ipairs(SECRET_NAME) do
      if lname:find(w, 1, true) and #val >= 4 then
        return name .. sep .. q .. mask(val)
      end
    end
    return nil
  end)
  line = line:gsub("[Bb]earer%s+[%w%-%._~+/]+=*", mask)
  line = line:gsub("sk%-[%w_%-]+", function(t) if #t >= 20 then return mask(t) end end)
  line = line:gsub("gh[pousr]_[%w_]+", function(t) if #t >= 20 then return mask(t) end end)
  line = line:gsub("xox[abprs]%-[%w%-]+", mask)
  line = line:gsub("AKIA[%u%d]+", function(t) if #t >= 20 then return mask(t) end end)
  -- Long hex or base64-ish runs with both letters and digits.
  line = line:gsub("[%w+/=_%-]+", function(t)
    if #t >= 32 and t:find("%d") and t:find("%a") then return mask(t) end
  end)
  return line
end

-- ---------------------------------------------------------------------------
-- Snapshots
-- ---------------------------------------------------------------------------
local function file_info(buf)
  local name = api.nvim_buf_get_name(buf)
  return name, vim.bo[buf].filetype, vim.bo[buf].buftype
end

local function get_lines(buf, first, last) -- 1-based inclusive, clamped
  local n = api.nvim_buf_line_count(buf)
  first = math.max(1, first)
  last = math.min(n, last)
  if last < first then return first, {} end
  local lines = api.nvim_buf_get_lines(buf, first - 1, last, false)
  for i, l in ipairs(lines) do lines[i] = M.redact(l) end
  return first, lines
end

-- Lines covering both cursors, captured now (for runs that did not edit).
local function motion_window(buf, before, after)
  local lo = math.min(before[1], after[1]) - CONTEXT
  local hi = math.max(before[1], after[1]) + CONTEXT
  if hi - lo > MAX_SPAN then return nil end
  local start, lines = get_lines(buf, lo, hi)
  return { start = start, lines = lines }
end

local function snapshot_ok(group)
  local f = group.first
  return f.snap_ok and not M.sensitive(f.file)
end

local function emit_snapshot(group, reason)
  local snap = group.snap
  if not snap then return end
  local cmds, ids = {}, {}
  for _, ev in ipairs(group.events) do
    cmds[#cmds + 1] = ev.keys
    ids[#ids + 1] = ev.id
  end
  emit({
    ts = now(), src = "nvim", kind = "snapshot", id = next_id(), reason = reason,
    events = ids, cmds = cmds, keys = table.concat(cmds),
    file = group.first.file, ft = group.first.ft, isk = group.isk,
    before = group.first.before, after = group.last.after,
    start = snap.start, lines = snap.lines,
    after_start = snap.after_start, after_lines = snap.after_lines,
  })
end

-- ---------------------------------------------------------------------------
-- Runs (same command repeated) and bursts (many motions, little distance)
-- ---------------------------------------------------------------------------
local function keycount(keys)
  local n = 0
  for _ in keys:gsub("<[^<>]+>", "#"):gmatch(".") do n = n + 1 end
  return n
end

local function is_motion(keys)
  local bare = keys:gsub("^%d+", "")
  return MOTION[bare] == true
end

local function cheap_cost(before, after)
  local cost = 0
  local dl = math.abs(after[1] - before[1])
  if dl > 0 then cost = cost + #tostring(dl) + 1 end
  if after[2] ~= before[2] then cost = cost + 2 end
  return cost
end

local function close_run()
  if not run then return end
  local r = run
  run = nil
  local need = r.edit and 3 or 5
  if r.n >= need and snapshot_ok(r) then emit_snapshot(r, "repeat") end
end

local function close_burst()
  if not burst then return end
  local b = burst
  burst = nil
  if b.keys >= 8 and b.keys >= 2 * cheap_cost(b.first.before, b.last.after) + 3
    and not b.covered and snapshot_ok(b) then
    emit_snapshot(b, "burst")
  end
end

local function track(ev, p)
  local buf = api.nvim_get_current_buf()
  local same_buf = not ev.buf_changed
  local plain = same_buf and ev.mode == "n" and (p.buftype == "")

  -- Runs: identical commands back to back in one buffer.
  if run and plain and ev.keys == run.first.keys and ev.file == run.first.file
    and ev.edit == run.edit and ev.ts - run.last.ts <= RUN_GAP then
    run.n = run.n + 1
    run.last = ev
    run.events[#run.events + 1] = ev
  else
    close_run()
    if plain and (ev.edit or is_motion(ev.keys)) then
      run = { first = ev, last = ev, n = 1, edit = ev.edit, events = { ev },
              pre = p.pre, lines_before = p.lines_before, isk = vim.bo.iskeyword }
    end
  end
  if run and run.last == ev and run.n >= (run.edit and 2 or 4) then
    if run.edit then
      local pre = run.pre
      local delta = api.nvim_buf_line_count(buf) - run.lines_before
      local a_start, a_lines = get_lines(buf, pre.start, pre.start + #pre.lines - 1 + delta)
      run.snap = { start = pre.start, lines = pre.lines, after_start = a_start, after_lines = a_lines }
    else
      run.snap = motion_window(buf, run.first.before, ev.after)
    end
  end

  -- Bursts: motion-only commands in quick succession.
  if plain and not ev.edit and is_motion(ev.keys) and burst and ev.file == burst.first.file
    and ev.ts - burst.last.ts <= BURST_GAP then
    burst.last = ev
    burst.keys = burst.keys + keycount(ev.keys)
    burst.events[#burst.events + 1] = ev
    burst.covered = burst.covered and run ~= nil and run.first == burst.first
  else
    close_burst()
    if plain and not ev.edit and is_motion(ev.keys) then
      burst = { first = ev, last = ev, keys = keycount(ev.keys), events = { ev },
                covered = true, isk = vim.bo.iskeyword }
    end
  end
  if burst and burst.last == ev and burst.keys >= 6 then
    burst.snap = motion_window(buf, burst.first.before, ev.after)
  end
end

-- ---------------------------------------------------------------------------
-- Key capture
-- ---------------------------------------------------------------------------
local function cursor()
  local c = api.nvim_win_get_cursor(0)
  return { c[1], c[2] }
end

local function start_pending(mode)
  local buf = api.nvim_get_current_buf()
  local name, ft, bt = file_info(buf)
  local before = cursor()
  local pre_start, pre_lines = get_lines(buf, before[1] - CONTEXT, before[1] + CONTEXT)
  pending = {
    keys = {}, mode = mode, before = before, ts = now(), buf = buf,
    win = api.nvim_get_current_win(), tick = api.nvim_buf_get_changedtick(buf),
    file = name, ft = ft, buftype = bt,
    pre = { start = pre_start, lines = pre_lines },
    lines_before = api.nvim_buf_line_count(buf),
  }
end

local function finish_insert()
  if insert and (insert.chars > 0 or insert.special > 0) then
    emit({ ts = insert.ts, src = "nvim", kind = "insert", id = next_id(),
           chars = insert.chars, special = insert.special })
  end
  insert = nil
end

local function on_key(_, typed)
  if paused or typed == nil or typed == "" then return end
  local mode = api.nvim_get_mode().mode
  local c = mode:sub(1, 1)
  if c == "i" or c == "R" then
    insert = insert or { chars = 0, special = 0, ts = now() }
    local b = typed:byte(1)
    if b == 27 then return end
    if b < 32 or b == 0x80 then
      insert.special = insert.special + 1
    else
      for i = 1, #typed do
        local x = typed:byte(i)
        if x < 0x80 or x >= 0xC0 then insert.chars = insert.chars + 1 end
      end
    end
    return
  end
  if c == "c" then return end -- the line itself is added on CmdlineLeave
  if c == "t" then return end
  if not pending then start_pending(mode) end
  pending.keys[#pending.keys + 1] = vim.fn.keytrans(typed)
end

local function on_cmdline_leave()
  if paused or not pending then return end
  local kind = vim.fn.getcmdtype()
  local text = vim.fn.getcmdline()
  local ended = (vim.v.event and vim.v.event.abort) and "<Esc>" or "<CR>"
  if kind == ":" then
    pending.keys[#pending.keys + 1] = M.redact(text) .. ended
  elseif kind == "/" or kind == "?" then
    -- Search text is not stored, only its length.
    pending.keys[#pending.keys + 1] = "<text:" .. vim.fn.strchars(text) .. ">" .. ended
  else
    pending.keys[#pending.keys + 1] = ended
  end
end

local function on_safe_state()
  if paused then pending = nil return end
  local mode = api.nvim_get_mode().mode
  local inserting = mode:sub(1, 1) == "i" or mode:sub(1, 1) == "R"
  if not pending then
    if not inserting then finish_insert() end
    return
  end
  local p = pending
  pending = nil
  local buf = api.nvim_get_current_buf()
  local ev = {
    ts = p.ts, src = "nvim", kind = "cmd", id = next_id(),
    keys = table.concat(p.keys), mode = p.mode,
    before = p.before, after = cursor(),
    file = p.file, ft = p.ft,
    edit = api.nvim_buf_is_valid(p.buf) and api.nvim_buf_get_changedtick(p.buf) ~= p.tick,
  }
  if buf ~= p.buf or api.nvim_get_current_win() ~= p.win then ev.buf_changed = true end
  emit(ev)
  ev.snap_ok = p.buftype == "" and not ev.buf_changed -- kept for runs, not logged
  local ok, err = pcall(track, ev, p)
  if not ok then run, burst = nil, nil; M.last_error = err end
  if not inserting then finish_insert() end
end

-- ---------------------------------------------------------------------------
-- Writing
-- ---------------------------------------------------------------------------
function M.flush()
  paused = uv.fs_stat(PAUSED) ~= nil
  if paused then
    queue, pending, run, burst, insert = {}, nil, nil, nil, nil
    return
  end
  if #queue == 0 then return end
  local data = table.concat(queue, "\n") .. "\n"
  queue = {}
  vim.fn.mkdir(DIR, "p")
  local path = DIR .. "/nvim-" .. os.date("%Y-%m-%d") .. ".jsonl"
  local fd = uv.fs_open(path, "a", 384) -- 0600
  if fd then
    uv.fs_write(fd, data, -1)
    uv.fs_close(fd)
  end
end

-- Close any open run so a last j×6 before quitting still gets its snapshot.
function M.close()
  pcall(close_run)
  pcall(close_burst)
  finish_insert()
  M.flush()
end

function M.setup()
  if M._started then return end
  M._started = true
  paused = uv.fs_stat(PAUSED) ~= nil
  M.ns = vim.on_key(on_key, api.nvim_create_namespace("trackit_watch"))
  local group = api.nvim_create_augroup("trackit_watch", { clear = true })
  api.nvim_create_autocmd("SafeState", { group = group, callback = on_safe_state })
  api.nvim_create_autocmd("CmdlineLeave", { group = group, callback = on_cmdline_leave })
  api.nvim_create_autocmd("VimLeavePre", { group = group, callback = M.close })
  M.timer = uv.new_timer()
  M.timer:start(FLUSH_MS, FLUSH_MS, vim.schedule_wrap(M.flush))
end

return M
