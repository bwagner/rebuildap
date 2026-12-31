--- rebuildap.lua - drive `rebuildap` from Hammerspoon hotkeys.
---
--- `quantize` and `transpose` act on the selected label track of the *frontmost*
--- Audacity project, so they suit a global shortcut: the scripting pipe targets
--- the window already in front of you. See docs/hotkeys.md for the reasoning,
--- including why `export` is deliberately not offered here (it writes into the
--- current directory, which a hotkey does not meaningfully have).
---
--- Usage in ~/.hammerspoon/init.lua:
---
---     package.path = package.path .. ";/path/to/rebuildap/contrib/hammerspoon/?.lua"
---     require("rebuildap"):bindHotkeys({
---       quantize  = {{"cmd", "control", "shift"}, "Q"},
---       transpose = {{"cmd", "control", "shift"}, "T"},
---     })
---
--- Optional configuration, before bindHotkeys:
---
---     require("rebuildap").setup({
---       binary      = "/opt/homebrew/bin/rebuildap",  -- default: auto-detected
---       pathEntries = {os.getenv("HOME") .. "/tools"}, -- prepended to PATH
---       logFile     = false,                           -- disable the run log
---       notify      = false,                           -- result as an alert, not a notification
---     })

local M = {}

local HOME = os.getenv("HOME")

-- A GUI-launched process inherits almost no environment, so PATH is built here
-- rather than taken from the shell. It must contain the directory holding
-- `quantize_labels`, which `rebuildap quantize` locates on PATH; ~/bin is the
-- usual home for it. A login shell would supply all this, but it also sources
-- the user's profile, and anything the profile prints would land in the captured
-- output and then in the notification.
local DEFAULT_PATH_ENTRIES = {
  HOME .. "/bin",
  HOME .. "/.local/bin",
  "/usr/local/bin",
  "/opt/homebrew/bin",
}
local SYSTEM_PATH_ENTRIES = {"/usr/bin", "/bin", "/usr/sbin", "/sbin"}

-- hs.task does not search PATH for the executable itself, so this must be absolute.
local BINARY_CANDIDATES = {
  HOME .. "/.local/bin/rebuildap",
  "/opt/homebrew/bin/rebuildap",
  "/usr/local/bin/rebuildap",
}

-- Audacity refocus delay after the chooser closes, before rebuildap runs. The
-- chooser takes keyboard focus, and the pipe acts on the frontmost project window.
local REFOCUS_DELAY = 0.3

-- 0 = never: the notification stays until it is clicked or closed. A timed withdrawal
-- that fires while macOS shows the notification expanded leaves a dead banner on screen
-- that its "x" cannot close (2026-12-30; see ~/.claudemeta/libraries/hammerspoon.md).
local NOTIFY_WITHDRAW_AFTER = 0

local CHOOSER_ROWS = 8

-- The result is reported by notification only; the one on-screen alert is for a
-- failed run. hs.alert is drawn by Hammerspoon itself, so it survives macOS
-- suppressing notifications - which happens for every app whenever the system
-- considers the display shared and "Allow notifications when mirroring or sharing
-- the display" is off (unnoticed for hours on 2026-07-29; see
-- ~/.claudemeta/libraries/macos-notifications.md). A success is not detected as
-- suppressed: hs.notify:presented() reads false whether or not the banner was shown.
--
-- The notification's subtitle carries the line that matters, because macOS cuts the
-- body off after a few lines: on failure the first output line, on success the first
-- stderr line. rebuildap uses stderr for "I decided something you should know" (e.g.
-- which of several beats tracks quantize chose) and for "nothing done, here is why".
local FAILURE_ALERT_SECONDS = 3
local FAILURE_ALERT_MAX_CHARS = 120

-- Clicking the notification shows the run's full output in Quick Look, since the
-- banner cuts it off. The file is overwritten by each click. qlmanage opens its
-- window behind the frontmost app, so it is raised once it exists; 0.7s worked on
-- macOS 26 (2026-12-02), not measured as a minimum.
local QUICKLOOK_BINARY = "/usr/bin/qlmanage"
local RESULT_FILE = (os.getenv("TMPDIR") or "/tmp/") .. "rebuildap-result.txt"
local QUICKLOOK_RAISE_DELAY = 0.7
local QUICKLOOK_FOOTER = "\n\n\n(Close this window with Esc or Space.)\n"

-- Closing a notification with its "x" fires no callback, but it does drop out of
-- hs.notify.deliveredNotifications() (measured 2026-12-02). While the failure alert
-- is up, that list is polled so dismissing the notification dismisses the alert too.
local DISMISS_POLL_SECONDS = 0.2

M.binary = nil
M.pathEntries = nil
M.logFile = HOME .. "/.hammerspoon/rebuildap.log"
M.notify = true

--- What bindHotkeys bound, by command: {mods = ..., key = ..., idx = "⌘⌃⇧Q"}.
--- Read by `rebuildap hotkeys` over `hs -c`, so it reports what is bound in the
--- running Hammerspoon rather than what a config file once said.
M.bindings = {}

--- Override any of `binary`, `pathEntries`, `logFile`, `notify`.
function M.setup(opts)
  for k, v in pairs(opts or {}) do M[k] = v end
  return M
end

--- The rebuildap that will actually be run: `binary` if set, else the first
--- candidate that exists. Public so `hs -c 'print(require("rebuildap").resolveBinary())'`
--- can answer "which copy is this using?" - which matters, because a
--- `uv tool install`ed rebuildap is a separate copy from the working tree and
--- can be silently stale.
function M.resolveBinary()
  if M.binary then return M.binary end
  for _, candidate in ipairs(BINARY_CANDIDATES) do
    if hs.fs.attributes(candidate, "mode") == "file" then return candidate end
  end
  return nil
end

local function environment()
  local entries = {}
  for _, dir in ipairs(M.pathEntries or DEFAULT_PATH_ENTRIES) do
    entries[#entries + 1] = dir
  end
  for _, dir in ipairs(SYSTEM_PATH_ENTRIES) do entries[#entries + 1] = dir end
  return {PATH = table.concat(entries, ":"), HOME = HOME}
end

--- First non-empty line of `text`, trimmed and truncated.
--- rebuildap's *runtime* failures lead with the actionable sentence ("Select exactly
--- one label track; none is selected."), which is what a hotkey run can actually hit.
--- An argparse failure leads with a usage dump instead, but a binding passes fixed
--- arguments, so that case does not arise from a keypress. The full output goes to the
--- log and the notification either way; an alert is the wrong place for it.
local function firstLine(text)
  for line in (text or ""):gmatch("[^\r\n]+") do
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed ~= "" then
      if #trimmed > FAILURE_ALERT_MAX_CHARS then
        trimmed = trimmed:sub(1, FAILURE_ALERT_MAX_CHARS) .. "..."
      end
      return trimmed
    end
  end
  return "(no output)"
end

-- Referenced here so neither is collected before the raise fires.
local quickLookTask, quickLookTimer = nil, nil
local dismissWatch = nil

--- Close alert `alertId` once notification `note` is dismissed, for as long as the
--- alert lasts. Only after `note` has been seen listed: right after :send() it may
--- not be yet, and that absence must not read as a dismissal.
local function closeAlertWithNotification(alertId, note)
  if dismissWatch then dismissWatch:stop() end
  local seen = false
  local deadline = hs.timer.secondsSinceEpoch() + FAILURE_ALERT_SECONDS
  dismissWatch = hs.timer.doEvery(DISMISS_POLL_SECONDS, function()
    local listed = hs.fnutils.contains(hs.notify.deliveredNotifications(), note)
    if listed then seen = true end
    if (seen and not listed) or hs.timer.secondsSinceEpoch() > deadline then
      if seen and not listed then hs.alert.closeSpecific(alertId) end
      dismissWatch:stop()
      dismissWatch = nil
    end
  end)
end

--- Show `title` and `text` in a Quick Look window in front of everything.
local function showFullText(title, text)
  local fh = io.open(RESULT_FILE, "w")
  if not fh then
    hs.alert.show("rebuildap: cannot write " .. RESULT_FILE)
    return
  end
  fh:write(title .. "\n\n" .. text .. "\n" .. QUICKLOOK_FOOTER)
  fh:close()
  quickLookTask = hs.task.new(QUICKLOOK_BINARY, nil, {"-p", RESULT_FILE})
  quickLookTask:start()
  local pid = quickLookTask:pid()
  quickLookTimer = hs.timer.doAfter(QUICKLOOK_RAISE_DELAY, function()
    local app = hs.application.applicationForPID(pid)
    if app then app:activate(true) end
  end)
end

--- Notify (or, with notify = false, alert) and log. `subtitle` is the key line,
--- nil when there is none beyond the body. `alertId` is an alert already showing
--- for this run; clicking or dismissing the notification closes it.
local function report(title, text, subtitle, alertId)
  text = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then text = "(no output)" end
  if M.notify then
    local note = hs.notify.new(function()
                    if alertId then hs.alert.closeSpecific(alertId) end
                    showFullText(title, text)
                  end,
                  {title = title, subTitle = subtitle, informativeText = text,
                   withdrawAfter = NOTIFY_WITHDRAW_AFTER}):send()
    if alertId then closeAlertWithNotification(alertId, note) end
  else
    hs.alert.show(title .. "\n" .. (subtitle or firstLine(text)), FAILURE_ALERT_SECONDS)
  end
  print("[rebuildap] " .. title .. "\n" .. text)
  if M.logFile then
    local fh = io.open(M.logFile, "a")
    if fh then
      fh:write(os.date("%Y-%m-%d %H:%M:%S") .. "  " .. title .. "\n" .. text .. "\n\n")
      fh:close()
    end
  end
end

--- Which app is in front? Deliberately NOT hs.application.frontmostApplication():
--- measured 2026-07-28 on macOS 26.3.1, it returned "loginwindow" on an unlocked,
--- on-console session with Accessibility granted, while :isFrontmost(),
--- hs.window.focusedWindow() and System Events all named the real frontmost app.
local function audacityFrontmost()
  local app = hs.application.get("Audacity")
  if not app then return false, "Audacity is not running" end
  if app:isFrontmost() then return true end
  local w = hs.window.focusedWindow()
  local other = (w and w:application() and w:application():name()) or "(unknown)"
  return false, "frontmost is " .. other
end

--- Run rebuildap with NO frontmost check. For callers that already checked, or
--- that lost focus to a chooser in between.
function M.exec(args)
  local binary = M.resolveBinary()
  if not binary then
    hs.alert.show("rebuildap: executable not found - set binary via setup()")
    return false
  end
  local label = table.concat(args, " ")
  local task = hs.task.new(binary, function(rc, stdout, stderr)
    local body = (stdout or "") .. (stderr or "")
    if rc == 0 then
      local title = "rebuildap " .. label .. " - ok"
      local keyLine = nil
      if (stderr or ""):match("%S") then keyLine = firstLine(stderr) end
      report(title, body, keyLine)
    else
      local title = "rebuildap " .. label .. " - failed (exit " .. tostring(rc) .. ")"
      local alertId = nil
      if M.notify then  -- with notify = false, report() alerts instead
        alertId = hs.alert.show(title .. "\n" .. firstLine(body), FAILURE_ALERT_SECONDS)
      end
      report(title, body, firstLine(body), alertId)
    end
  end, args)
  task:setEnvironment(environment())
  task:start()
  return true
end

--- Run rebuildap only when Audacity is frontmost.
function M.run(args)
  local ok, why = audacityFrontmost()
  if not ok then
    hs.alert.show("rebuildap: " .. why)
    return false
  end
  return M.exec(args)
end

-- --- transpose: pick the interval -------------------------------------------
-- transpose carries two knobs (SEMITONES and -s/--sharps against a flats
-- default), so a key-per-interval scheme would need twice the bindings. It is
-- also cumulative: firing it twice transposes twice, with no error and an
-- identical-looking notification. The chooser's selection step is the
-- confirmation that non-idempotence deserves.

local INTERVALS = {
  "minor 2nd", "major 2nd", "minor 3rd", "major 3rd", "perfect 4th", "tritone",
  "perfect 5th", "minor 6th", "major 6th", "minor 7th", "major 7th", "octave",
}

--- The argv a chooser row becomes. Separate so it can be unit-checked.
function M.transposeArgs(choice)
  local args = {"transpose", tostring(choice.semitones)}
  if choice.sharps then table.insert(args, "-s") end
  return args
end

function M.transposeChoices()
  local rows = {}
  for n = 1, #INTERVALS do
    for _, dir in ipairs({1, -1}) do
      for _, spelling in ipairs({{"flats", "Bb", false}, {"sharps", "A#", true}}) do
        local name = INTERVALS[n]
        rows[#rows + 1] = {
          text = string.format("%+d  %s %s %s", n * dir,
                               dir > 0 and "up" or "down",
                               name:match("^[aeiou]") and "an" or "a", name),
          subText = "spell with " .. spelling[1] .. " (" .. spelling[2] .. ")",
          semitones = n * dir,
          sharps = spelling[3],
        }
      end
    end
  end
  return rows
end

local transposeChooser = nil

local function showTransposeChooser()
  if not transposeChooser then
    transposeChooser = hs.chooser.new(function(choice)
      if not choice then return end  -- dismissed with Esc: nothing runs
      local app = hs.application.get("Audacity")
      if not app then
        hs.alert.show("rebuildap: Audacity is not running")
        return
      end
      app:activate()
      hs.timer.doAfter(REFOCUS_DELAY, function()
        M.exec(M.transposeArgs(choice))
      end)
    end)
    transposeChooser:choices(M.transposeChoices())
    transposeChooser:searchSubText(true)
    transposeChooser:rows(CHOOSER_ROWS)
  end
  transposeChooser:query(nil)
  transposeChooser:show()
end

--- mapping: {quantize = {mods, key}, transpose = {mods, key}}; both optional.
function M:bindHotkeys(mapping)
  local function record(command, binding, hotkey)
    M.bindings[command] = {mods = binding[1], key = binding[2], idx = hotkey.idx}
  end
  if mapping.quantize then
    record("quantize", mapping.quantize,
      hs.hotkey.bind(mapping.quantize[1], mapping.quantize[2], function()
        M.run({"quantize"})
      end))
  end
  if mapping.transpose then
    record("transpose", mapping.transpose,
      hs.hotkey.bind(mapping.transpose[1], mapping.transpose[2], function()
        -- Check BEFORE showing the chooser: once it is up, Hammerspoon is
        -- frontmost and the check would always fail.
        local ok, why = audacityFrontmost()
        if not ok then
          hs.alert.show("rebuildap: " .. why)
          return
        end
        showTransposeChooser()
      end))
  end
  return self
end

return M
