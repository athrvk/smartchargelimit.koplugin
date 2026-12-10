--[[
Smart charge limit: the controller. One per KOReader process (module level;
require() caches it, so the file browser and the reader share it).

No KOReader requires: main.lua hands in the hardware layer, the settings,
the clock and a "changed" callback (see Ctl.setup), so the tests can drive it
with a fake hardware layer.

Ported from deskclock.koplugin 1.3.0 (main.lua Ctl:setChargePaused /
Ctl:chargeStep / onHostSuspend), with the same safety rules:
  * Qi: only the receiver goes off, never only the battery switch.
  * If the receiver doesn't react, the limit turns itself off (this run).
  * Exit, KOReader's own suspend, a crash and a reboot switch charging back
    on, never over Amazon's thermal cut-offs.
  * Something else switched charging back on while paused: pause again.
]]

local logic = require("smartcharge_logic")

local Ctl = {
    hw = nil,
    get_settings = nil,   -- () -> { enabled, stop, resume, full_once }
    clear_full_once = nil,
    now = os.time,
    changed = nil,        -- (status) after a pause or a resume
    log = nil,            -- (level, ...) level "info" / "warn"
    -- state
    booted = false,
    paused = false,
    relatch = false,      -- a pause undone only by KOReader's suspend continues
    suspended = false,    -- between KOReader's Suspend and Resume: never pause
    down = false,         -- KOReader is exiting: never pause again
    plan = nil,           -- what our pause switched off (chg / wpc / tlnz)
    qi_since = nil,       -- wall time of a Qi pause still to be verified
    broken = nil,         -- why the limit turned itself off (this run)
    holds = {},
    last = nil,           -- last readings, for status()
    last_reason = nil,
}

local function log(level, ...)
    if Ctl.log then pcall(Ctl.log, level, ...) end
end

function Ctl.setup(opts)
    for k, v in pairs(opts) do Ctl[k] = v end
end

local function settings()
    local s = Ctl.get_settings and Ctl.get_settings() or {}
    local stop, resume = logic.limits(s.stop, s.resume)
    return { enabled = s.enabled and true or false, stop = stop, resume = resume,
             full_once = s.full_once and true or false }
end

function Ctl.supported()
    local hw = Ctl.hw
    if not hw then return { usb = false, qi = false } end
    return { usb = hw.charge_switch_supported() and true or false,
             qi = hw.wireless_switch_supported() and true or false }
end

function Ctl.held()
    return next(Ctl.holds) ~= nil
end

-- Once per process: undo what an earlier run left switched off (crash,
-- reboot, kernel panic). The watchdog of that run (if any) is stopped first,
-- so only one of us writes.
function Ctl.boot()
    if Ctl.booted then return end
    Ctl.booted = true
    local hw = Ctl.hw
    if not hw then return end
    pcall(hw.stop_watchdog)
    local ok, t = pcall(hw.load_state)
    if ok and t then
        if logic.plan_active(t) then
            log("warn", "smartcharge: switching charging back on (left paused by an earlier run)")
            pcall(hw.resume_charging, t)
        end
        pcall(hw.clear_state)
    end
end

function Ctl.status()
    local s = settings()
    local l = Ctl.last or {}
    local names = {}
    for name in pairs(Ctl.holds) do names[#names + 1] = name end
    table.sort(names)
    return {
        api = 1,
        enabled = s.enabled,
        active = s.enabled and not Ctl.broken and Ctl.supported().usb or false,
        broken = Ctl.broken,
        pct = l.pct,
        charging = l.charging,
        paused = Ctl.paused,
        source = logic.source(l.usb, l.qi, Ctl.plan),
        stop = s.stop,
        resume = s.resume,
        full_once = s.full_once,
        holds = names,
        reason = Ctl.last_reason,
    }
end

local function notify()
    if Ctl.changed then pcall(Ctl.changed, Ctl.status()) end
end

-- Pause or switch back on. A pause writes the state file and starts the
-- watchdog before any switch moves; a resume clears the state file, then
-- stops the watchdog.
function Ctl.set_paused(paused, why)
    local hw = Ctl.hw
    if paused then
        local was_qi = hw.on_qi()
        local plan = hw.pause_charging(Ctl.plan, function(plan)
            -- No crash safety net, no pause.
            if not hw.save_state(plan) then return false end
            if not hw.start_watchdog() then pcall(hw.clear_state); return false end
        end)
        if not plan then
            log("warn", "smartcharge: could not write the state file or start the watchdog; limit off")
            Ctl.broken = "state"
            if Ctl.paused then Ctl.set_paused(false, "no crash safety net") end
            notify()
            return
        end
        Ctl.plan = plan
        -- Later: the charger must really have gone off (the switch file only
        -- reflects a software flag, not the pin).
        Ctl.qi_since = was_qi and Ctl.now() or nil
    else
        hw.resume_charging(Ctl.plan or hw.load_state() or {})
        Ctl.plan, Ctl.qi_since = nil, nil
        pcall(hw.clear_state)
        pcall(hw.stop_watchdog)   -- last: it exits by itself without the state file
    end
    Ctl.paused = paused
    Ctl.last_reason = why
    log("info", "smartcharge: charging", paused and "paused" or "switched on", why or "")
    notify()
end

-- One decision step. Cheap: a handful of sysfs reads, writes only on change.
function Ctl.check(reason)
    local hw = Ctl.hw
    if not hw then return false end
    Ctl.boot()
    local s = settings()
    local pct = hw.battery_percent()
    local status = hw.battery_status()
    Ctl.last = { pct = pct, usb = hw.on_usb(), qi = hw.on_qi(), charging = hw.charging(), at = Ctl.now() }
    if not s.enabled or Ctl.broken or not hw.charge_switch_supported() then
        if Ctl.paused then Ctl.set_paused(false, "limit off") end
        Ctl.relatch = false
        return false
    end
    -- KOReader is going to sleep or exiting: charging stays on (a late timer,
    -- a Charging event or an API call must not pause it again).
    if Ctl.suspended or Ctl.down then
        if Ctl.paused then Ctl.set_paused(false, Ctl.down and "exit" or "KOReader suspend") end
        return false
    end
    if not pct then
        if Ctl.paused then Ctl.set_paused(false, "battery level unreadable") end
        return false
    end
    if s.full_once and logic.full_reached(pct, status) then
        if Ctl.clear_full_once then pcall(Ctl.clear_full_once) end
        s.full_once = false
        log("info", "smartcharge: charged to full once; limit back on")
    end
    if Ctl.qi_since and Ctl.paused and Ctl.now() - Ctl.qi_since >= logic.QI_VERIFY_S then
        Ctl.qi_since = nil
        if hw.on_qi() and hw.wireless_enabled() == true then
            -- Something switched the receiver back on (e.g. a thermal-limit
            -- write): pause again, with a fresh check window.
            Ctl.set_paused(true, "re-pause: Qi receiver was on again")
            return Ctl.paused
        elseif hw.on_qi() then
            log("warn", "smartcharge: Qi charger still on after switching the receiver off; limit off")
            Ctl.set_paused(false, "Qi switch had no effect")
            Ctl.broken = "qi"
            notify()
            return false
        end
    end
    local want = logic.want_paused{
        paused = Ctl.paused, relatch = Ctl.relatch, pct = pct,
        stop = s.stop, resume = s.resume,
        online = hw.charger_online(), qi = hw.on_qi(), wpc_ok = hw.wireless_switch_supported(),
        held = Ctl.held(), full_once = s.full_once,
    }
    Ctl.relatch = false
    if want ~= Ctl.paused then
        Ctl.set_paused(want, ("at %d%% (%s)"):format(pct, tostring(reason or "check")))
    elseif want and hw.charging_allowed() == true then
        -- Something else switched it back on (battstressd, or a charger
        -- change while paused, e.g. lifted off the stand onto USB).
        Ctl.set_paused(true, "re-pause: charging was on again")
    end
    return Ctl.paused
end

-- KOReader is entering its own (powerd) suspend: no timer runs while it
-- sleeps, so switch charging back on; the next check after resume carries
-- the pause on (relatch) unless the battery fell to the resume level.
function Ctl.suspend()
    Ctl.suspended = true
    if Ctl.paused then
        Ctl.set_paused(false, "KOReader suspend")
        Ctl.relatch = true
    end
end

-- KOReader woke up: checks may pause again.
function Ctl.resume()
    Ctl.suspended = false
end

-- KOReader exits / restarts / reboots / powers off: switch charging back on.
-- Also undoes a state file this run may have left, in case.
function Ctl.shutdown(why)
    local hw = Ctl.hw
    if not hw then return end
    Ctl.down = true
    if Ctl.paused then
        Ctl.set_paused(false, why or "exit")
    else
        local ok, t = pcall(hw.load_state)
        if ok and logic.plan_active(t) then pcall(hw.resume_charging, t) end
        pcall(hw.clear_state)
        pcall(hw.stop_watchdog)
    end
    Ctl.relatch = false
end

-- API hold/release: charging stays on while any holder exists.
function Ctl.hold(name)
    if type(name) ~= "string" or name == "" then return false end
    Ctl.holds[name] = true
    if Ctl.paused and Ctl.hw then Ctl.set_paused(false, "held by " .. name) end
    Ctl.relatch = false
    return true
end

function Ctl.release(name)
    if type(name) ~= "string" then return false end
    Ctl.holds[name] = nil
    return true
end

-- PC tests only: back to a fresh process.
function Ctl._reset()
    Ctl.booted, Ctl.paused, Ctl.relatch, Ctl.plan = false, false, false, nil
    Ctl.suspended, Ctl.down = false, false
    Ctl.qi_since, Ctl.broken, Ctl.holds, Ctl.last, Ctl.last_reason = nil, nil, {}, nil, nil
end

return Ctl
