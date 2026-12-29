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
  * Exit, a crash and a reboot switch charging back on, never over
    Amazon's thermal cut-offs. So does KOReader's own suspend, unless the
    battery is well above the resume level (then the pause holds in sleep).
  * Something else switched charging back on while paused: pause again,
    but only a few times; if it keeps happening the limit turns itself off.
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
    relatch_qi = false,   -- ... and it was a Qi pause (receiver only)
    kept_asleep = false,  -- paused through this KOReader suspend
    after_wake = false,   -- first check after a kept sleep
    repauses = {},        -- times of recent re-pauses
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
            -- Rejected: the state file stays, for the exit or the next start.
            local done, on = pcall(hw.resume_charging, t)
            if not done or on == false then return end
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
        active = s.enabled and not Ctl.broken and not Ctl.down and Ctl.supported().usb or false,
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
function Ctl.set_paused(paused, why, qi_hint)
    local hw = Ctl.hw
    if paused then
        local was_qi = hw.on_qi() or (qi_hint and not hw.on_usb()) or false
        local plan = hw.pause_charging(Ctl.plan, function(plan)
            -- No crash safety net, no pause.
            if not hw.save_state(plan) then return false end
            if not hw.start_watchdog() then pcall(hw.clear_state); return false end
        end, qi_hint)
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
        -- Rejected: still paused, with the state file and the watchdog, so the
        -- next check, the exit or the watchdog tries again.
        if hw.resume_charging(Ctl.plan or hw.load_state() or {}) == false then
            error("the Kindle didn't switch charging back on")
        end
        Ctl.plan, Ctl.qi_since = nil, nil
        pcall(hw.clear_state)
        pcall(hw.stop_watchdog)   -- last: it exits by itself without the state file
    end
    Ctl.paused = paused
    Ctl.last_reason = why
    log("info", "smartcharge: charging", paused and "paused" or "switched on", why or "")
    notify()
end

-- A re-pause is due. Too many lately: something keeps switching charging
-- back on (Amazon's thermal code, battstressd), and fighting it means a 1 A
-- charger restart every minute. Switch charging on and turn the limit off
-- for this run instead. Returns true if it gave up. `skip`: don't count this one.
local function give_up_repausing(skip)
    if skip then return false end
    local now, recent = Ctl.now(), {}
    for _, t in ipairs(Ctl.repauses) do
        if now - t < logic.REPAUSE_WINDOW_S then recent[#recent + 1] = t end
    end
    recent[#recent + 1] = now
    Ctl.repauses = recent
    if #recent <= logic.REPAUSE_MAX then return false end
    log("warn", "smartcharge: charging keeps coming back on by itself; limit off")
    Ctl.set_paused(false, "kept coming back on")
    Ctl.broken = "repause"
    notify()
    return true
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
        Ctl.relatch, Ctl.relatch_qi = false, false
        return false
    end
    -- KOReader is going to sleep or exiting: charging stays on (a late timer,
    -- a Charging event or an API call must not pause it again).
    if Ctl.down or (Ctl.suspended and not Ctl.kept_asleep) then
        if Ctl.paused then Ctl.set_paused(false, Ctl.down and "exit" or "KOReader suspend") end
        return false
    end
    -- Paused through this sleep: nothing changes until KOReader wakes, unless
    -- a check that does run in between finds the battery at the resume level.
    if Ctl.suspended then
        if Ctl.paused and (not pct or pct <= s.resume) then
            Ctl.kept_asleep = false
            Ctl.set_paused(false, "KOReader suspend")
        end
        return Ctl.paused
    end
    -- The first re-pause after a kept sleep is Amazon's wake-up reset, not a fight.
    local after_wake = Ctl.after_wake
    Ctl.after_wake = false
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
            if give_up_repausing(after_wake) then return false end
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
    local qi_hint = Ctl.relatch and Ctl.relatch_qi
    Ctl.relatch, Ctl.relatch_qi = false, false
    if want ~= Ctl.paused then
        Ctl.set_paused(want, ("at %d%% (%s)"):format(pct, tostring(reason or "check")), want and qi_hint)
    elseif want and hw.charging_allowed() == true then
        -- Something else switched it back on (battstressd, or a charger
        -- change while paused, e.g. lifted off the stand onto USB).
        if give_up_repausing(after_wake) then return false end
        Ctl.set_paused(true, "re-pause: charging was on again")
    end
    return Ctl.paused
end

-- KOReader is entering its own (powerd) suspend: no timer runs while it
-- sleeps. Well above the resume level the pause simply holds (the sleeping
-- Kindle can't drain that far; the watchdog sleeps too, so a crash can't
-- strand it). Otherwise charging goes back on, and the next check after
-- resume carries the pause on (relatch) unless the battery fell to resume.
function Ctl.suspend()
    Ctl.suspended = true
    if not Ctl.paused then return end
    local s = settings()
    local ok, pct = pcall(Ctl.hw.battery_percent)
    if ok and s.enabled and not Ctl.broken and logic.keep_asleep(pct, s.resume, Ctl.held()) then
        Ctl.kept_asleep = true
        log("info", ("smartcharge: staying paused through sleep at %d%%"):format(pct))
        return
    end
    Ctl.kept_asleep = false
    Ctl.relatch_qi = logic.qi_only_plan(Ctl.plan)
    Ctl.set_paused(false, "KOReader suspend")
    Ctl.relatch = true
end

-- KOReader woke up: checks may pause again.
function Ctl.resume()
    Ctl.after_wake = Ctl.kept_asleep and Ctl.paused
    Ctl.suspended, Ctl.kept_asleep = false, false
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
        if ok and logic.plan_active(t) then
            local done, on = pcall(hw.resume_charging, t)
            if not done or on == false then return end   -- as in Ctl.boot
        end
        pcall(hw.clear_state)
        pcall(hw.stop_watchdog)
    end
    Ctl.relatch, Ctl.relatch_qi, Ctl.kept_asleep = false, false, false
end

-- API hold/release: charging stays on while any holder exists.
function Ctl.hold(name)
    if type(name) ~= "string" or name == "" then return false end
    Ctl.holds[name] = true
    if Ctl.paused and Ctl.hw then Ctl.set_paused(false, "held by " .. name) end
    Ctl.relatch, Ctl.relatch_qi = false, false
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
    Ctl.relatch_qi, Ctl.kept_asleep, Ctl.repauses, Ctl.after_wake = false, false, {}, false
    Ctl.suspended, Ctl.down = false, false
    Ctl.qi_since, Ctl.broken, Ctl.holds, Ctl.last, Ctl.last_reason = nil, nil, {}, nil, nil
end

return Ctl
