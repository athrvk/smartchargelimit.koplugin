--[[
Smart charge limit: every sysfs read/write and shell call lives here, so it
can be reviewed in one place. The rules (what to write, and when) are in
smartcharge_logic; this file only reads values and carries out its writes.

Ported from deskclock.koplugin 1.3.0 (deskclock_sleeper.lua), tested on a
Kindle Paperwhite 5 Signature Edition (fw 5.19.2) on USB and on Qi.

M.SYS is a path prefix for PC tests only ("" on the device).
]]

local ok_logger, logger = pcall(require, "logger")
if not ok_logger then logger = { info = print, warn = print, dbg = function() end } end

local logic = require("smartcharge_logic")

local M = {}

M.SYS = ""

local function p(rel) return M.SYS .. rel end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function read_num(path)
    return tonumber((read_file(path) or ""):match("%-?%d+"))
end

local function write_file(path, s)
    local f = io.open(path, "w")
    if not f then return false end
    -- sysfs rejects a value at flush/close, so check both.
    local ok_w = f:write(s)
    local ok_c = f:close()
    return (ok_w and ok_c) and true or false
end

local function writable(path)
    local f = io.open(path, "r+")
    if f then f:close(); return true end
    return false
end

-- ---------------------------------------------------------------- paths
local BATT = "/sys/class/power_supply/bd71827_bat"
-- The charger driver's own on/off switch (the same file Amazon's battstressd
-- uses; it sets it back to 1 at every boot). Only ever "0"/"1" here, and
-- always "1" again on exit, on KOReader's suspend and after a crash.
-- Reading it gives (charger input present AND switch on), so 0 with no charger.
local CHARGE_SWITCH = BATT .. "/charging"
-- The Qi receiver's own off switch (its /EN pin, via Amazon's idtp922x driver;
-- the same switch Amazon's thermal protection uses). Off: the receiver stops
-- answering the charger, so the charger idles with its light off. On: the
-- charger starts again by itself at its next check, no lifting.
-- Pausing with only the battery switch on Qi is NOT safe: the charger keeps
-- powering an idle receiver, which drops the link and runs the chip hot.
local WPC_SWITCH = "/sys/class/power_supply/Wireless/input_current_limit"
local WPC_ONLINE = "/sys/class/power_supply/Wireless/online"
local WPC_LIMIT = BATT .. "/thermal_input_power_limit"
local USB_ONLINE = "/sys/class/power_supply/bd71827_ac/online"
local SUPPLY_DIR = "/sys/class/power_supply/"
local SUPPLIES = { "bd71827_ac", "Wireless", "bd71827_usb", "idt_wireless_power", "usb", "ac", "wireless" }

-- ---------------------------------------------------------------- readings

function M.charge_switch_supported() return writable(p(CHARGE_SWITCH)) end
function M.wireless_switch_supported() return writable(p(WPC_SWITCH)) end

-- true = receiver on, false = off, nil = no such switch
function M.wireless_enabled()
    local v = read_num(p(WPC_SWITCH))
    if v == nil then return nil end
    return v ~= 0
end

-- Qi charger connected and powering the receiver right now.
function M.on_qi()
    local v = read_num(p(WPC_ONLINE))
    return v ~= nil and v > 0
end

-- USB (or any wired) charger input present.
function M.on_usb()
    local v = read_num(p(USB_ONLINE))
    return v ~= nil and v > 0
end

-- true = charging allowed (battery switch on with a charger, or the Qi
-- receiver on), false = paused, nil = unknown
function M.charging_allowed()
    local v = read_num(p(CHARGE_SWITCH))
    if v == nil then return nil end
    return v ~= 0 or M.wireless_enabled() == true
end

-- A charger (USB or Qi) is connected: some non-battery supply reports online=1.
function M.charger_online()
    for _, name in ipairs(SUPPLIES) do
        local v = read_num(p(SUPPLY_DIR .. name .. "/online"))
        if v and v > 0 then return true end
    end
    return false
end

function M.battery_percent() return read_num(p(BATT .. "/capacity")) end

function M.battery_status()
    return ((read_file(p(BATT .. "/status")) or ""):gsub("%s+$", ""))
end

function M.charging()
    local s = M.battery_status()
    return s:match("Charging") ~= nil or s:match("Full") ~= nil
end

-- Amazon's own thermal cut-offs, which a resume must never override:
--  * battery charging: cooling device "bd71827_cooling_dev", cur_state 0 = cut
--  * Qi receiver: thermal_input_power_limit 0 = cut (see logic.resume_writes)
local cdev_state_path
function M.thermal_charge_cut()
    if cdev_state_path == nil then
        cdev_state_path = false
        for i = 0, 127 do   -- it's cooling_device49 on a PW5 SE
            local d = p("/sys/class/thermal/cooling_device" .. i)
            local ty = read_file(d .. "/type")
            if ty and ty:match("^%s*(.-)%s*$") == "bd71827_cooling_dev" then
                cdev_state_path = d .. "/cur_state"
                break
            end
        end
    end
    if not cdev_state_path then return false end
    return read_num(cdev_state_path) == 0
end

function M.wpc_thermal_limit() return read_num(p(WPC_LIMIT)) end

-- ---------------------------------------------------------------- switches

-- Pause charging (see logic.pause_plan). `before(plan)` runs before any
-- switch moves, so the state file and the watchdog are in place first; if it
-- returns false nothing is switched and this returns nil.
-- qi_hint: this is a Qi pause carried over a sleep. Just after wake the
-- charger may not be powering the receiver yet (it takes a few seconds), so
-- count it as Qi unless USB is in: then only the receiver goes off.
-- Returns the plan.
function M.pause_charging(prev, before, qi_hint)
    local qi = M.on_qi() or (qi_hint and not M.on_usb()) or false
    local wpc_on = M.wireless_switch_supported() and M.wireless_enabled() == true
    local plan, w_wpc, w_chg = logic.pause_plan(prev, qi, wpc_on, wpc_on and M.wpc_thermal_limit() or nil)
    if before and before(plan) == false then return nil end
    if w_wpc then write_file(p(WPC_SWITCH), "0") end
    if w_chg then write_file(p(CHARGE_SWITCH), "0") end
    return plan
end

local function switch_on(path)
    return write_file(path, "1") or read_num(path) == 1
end

-- Undo a pause: battery switch first, then the receiver, each only if we
-- switched it off and Amazon's thermal code hasn't cut it since.
-- Returns false if a switch rejected it and is still off.
function M.resume_charging(plan)
    plan = plan or {}
    local w_chg, w_wpc, held_off = logic.resume_writes(plan,
        plan.chg == 1 and M.thermal_charge_cut() or false,
        plan.wpc == 1 and M.wpc_thermal_limit() or nil,
        plan.wpc == 1 and M.wireless_switch_supported() or false)
    local chg_ok = not w_chg or switch_on(p(CHARGE_SWITCH))
    local wpc_ok = not w_wpc or switch_on(p(WPC_SWITCH))
    for _, what in ipairs(held_off) do
        logger.warn("smartcharge: left off, Amazon's thermal control has cut it:", what)
    end
    return chg_ok and wpc_ok
end

-- ---------------------------------------------------------------- crash-safe state
-- Kept in KOReader's settings folder (not /tmp), so it survives a reboot or a
-- kernel panic while paused: the next KOReader start undoes it.
local ok_ds, DataStorage = pcall(require, "datastorage")
M.STATE_FILE = (ok_ds and DataStorage and DataStorage:getSettingsDir() or "/tmp") .. "/smartcharge.state"

function M.save_state(t)
    local lines = {}
    for _, k in ipairs({ "chg", "wpc", "tlnz" }) do
        if tonumber(t[k]) then lines[#lines + 1] = k .. "=" .. math.floor(t[k]) end
    end
    return write_file(M.STATE_FILE, table.concat(lines, "\n") .. "\n")
end

function M.load_state()
    local s = read_file(M.STATE_FILE)
    if not s then return nil end
    local t = {}
    for k, v in s:gmatch("(%a+)=(%d+)") do t[k] = tonumber(v) end
    return t
end

function M.clear_state() os.remove(M.STATE_FILE) end

-- ---------------------------------------------------------------- watchdog
-- A small shell in /tmp that waits for KOReader's process to end. If KOReader
-- dies while charging is paused (crash, kill, out of memory) it switches
-- charging back on as the state file says, never over a thermal cut-off.
-- It runs only while paused; resume clears the state file, then stops it.
-- It first closes every fd it inherited from KOReader (the touch device,
-- another plugin's FIFO...), so it never keeps one open after KOReader
-- closes it. $4 (sysfs prefix) is for the PC test only.
M.WATCHDOG = "/tmp/smartcharge-watchdog.sh"
M.WATCHDOG_PID = "/tmp/smartcharge-watchdog.pid"
M.WATCHDOG_SH = [[
#!/bin/sh
# smartchargelimit.koplugin crash watchdog (started and stopped by the plugin).
# (not 0-2, and not the fd the shell reads this script from; /tmp is a link)
SELF=$(readlink -f "$0")
for f in "/proc/$$/fd/"*; do
  n=${f##*/}
  case $n in 0|1|2) continue ;; esac
  [ "$(readlink -f "$f")" = "$SELF" ] || eval "exec $n<&-" 2>/dev/null
done
KO=$1; STATE=$2; PIDF=$3; SYS=$4
echo $$ > "$PIDF"
while kill -0 "$KO" 2>/dev/null; do sleep 10; done
[ "$(cat "$PIDF" 2>/dev/null)" = $$ ] && rm -f "$PIDF"
[ -f "$STATE" ] || exit 0
v() { sed -n "s/^$1=//p" "$STATE" | head -n 1; }
# Charging back on, but never over one of Amazon's thermal cut-offs.
CS=1
for d in "$SYS"/sys/class/thermal/cooling_device*; do
  [ "$(cat "$d/type" 2>/dev/null)" = bd71827_cooling_dev ] && CS=$(cat "$d/cur_state" 2>/dev/null)
done
[ "$(v chg)" = 1 ] && [ "$CS" != 0 ] && { echo 1 > "$SYS"/sys/class/power_supply/bd71827_bat/charging; } 2>/dev/null
TL=$(cat "$SYS"/sys/class/power_supply/bd71827_bat/thermal_input_power_limit 2>/dev/null)
if [ "$(v wpc)" = 1 ] && ! { [ "$TL" = 0 ] && [ "$(v tlnz)" = 1 ]; }; then
  { echo 1 > "$SYS"/sys/class/power_supply/Wireless/input_current_limit; } 2>/dev/null
fi
rm -f "$STATE"
]]

local function ko_pid()
    local okp, pid = pcall(function()
        local ffi = require("ffi")
        pcall(ffi.cdef, "int getpid(void);")
        return ffi.C.getpid()
    end)
    return okp and tonumber(pid) or nil
end

function M.start_watchdog()
    local pid = ko_pid()
    if not pid then return false end
    M.stop_watchdog()
    if not write_file(M.WATCHDOG, M.WATCHDOG_SH) then return false end
    -- setsid (if present) so a process-group kill of KOReader spares it.
    os.execute(("S=$(command -v setsid); $S sh %s %d '%s' '%s' '%s' </dev/null >/dev/null 2>&1 &"):format(
        M.WATCHDOG, pid, M.STATE_FILE, M.WATCHDOG_PID, M.SYS))
    return true
end

function M.stop_watchdog()
    local pid = tonumber((read_file(M.WATCHDOG_PID) or ""):match("%d+"))
    if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end
    os.remove(M.WATCHDOG_PID)
end

return M
