-- PC unit tests for smartchargelimit.koplugin (rules + controller, fake hardware)
-- Run:  cd tests && luajit test_logic.lua
package.path = "./?.lua;../?.lua;" .. package.path
local L = require("smartcharge_logic")
local Ctl = require("smartcharge_ctl")

local pass, fail = 0, 0
local function eq(a, b, msg)
    if a == b then pass = pass + 1 else
        fail = fail + 1
        print(("FAIL %s: got %s, want %s"):format(msg, tostring(a), tostring(b)))
    end
end

-- ===================================================================== rules

-- limits
local s, r = L.limits(80, 40); eq(s, 80, "limits stop"); eq(r, 40, "limits resume")
s, r = L.limits(nil, nil); eq(s, 80, "default stop"); eq(r, 40, "default resume")
s, r = L.limits(60, 58); eq(r, 55, "resume at most stop-5")
s, r = L.limits(150, 2); eq(s, 100, "stop max 100"); eq(r, 5, "resume min 5")
s, r = L.limits(10, 40); eq(s, 50, "stop min 50"); eq(r, 40, "resume kept")

local function want(t)
    local i = { paused = false, relatch = false, pct = 60, stop = 80, resume = 40,
                online = true, qi = false, wpc_ok = true, held = false, full_once = false }
    for k, v in pairs(t) do i[k] = v end
    return L.want_paused(i)
end

-- 80/40 hysteresis on USB
eq(want{ pct = 79 }, false, "79 on USB: charge")
eq(want{ pct = 80 }, true, "80 on USB: pause")
eq(want{ pct = 95 }, true, "95 on USB: pause")
eq(want{ pct = 80, online = false }, false, "80 no charger: nothing to pause")
eq(want{ pct = 79, paused = true }, true, "paused at 79: stay paused")
eq(want{ pct = 41, paused = true }, true, "paused at 41: stay paused")
eq(want{ pct = 40, paused = true }, false, "40: switch back on")
eq(want{ pct = 20, paused = true }, false, "20: switch back on")
eq(want{ pct = 60, paused = false }, false, "60 not paused: keep charging")
-- paused and "unplugged": on Qi the receiver is off, so offline must not resume
eq(want{ pct = 70, paused = true, online = false, qi = false }, true, "paused + offline: stay paused")
-- relatch after KOReader's suspend
eq(want{ pct = 70, relatch = true }, true, "relatch between levels: pause again")
eq(want{ pct = 39, relatch = true }, false, "relatch below resume: charge")
-- custom levels
eq(want{ pct = 60, stop = 60, resume = 50 }, true, "custom 60: pause")
eq(want{ pct = 50, stop = 60, resume = 50, paused = true }, false, "custom 50: resume")
eq(want{ pct = 57, stop = 60, resume = 58, paused = true }, true, "resume clamped to 55: 57 stays paused")
-- Qi
eq(want{ pct = 85, qi = true, wpc_ok = true }, true, "Qi with receiver switch: pause")
eq(want{ pct = 85, qi = true, wpc_ok = false }, false, "Qi without receiver switch: NEVER pause")
eq(want{ pct = 85, qi = true, wpc_ok = false, paused = true }, false, "Qi w/o switch while paused: switch on")
-- holds and full-once
eq(want{ pct = 90, held = true }, false, "held: charge")
eq(want{ pct = 90, held = true, paused = true }, false, "held while paused: switch on")
eq(want{ pct = 90, full_once = true }, false, "full once: charge")
eq(L.full_reached(100, "Charging"), true, "100 % is full")
eq(L.full_reached(99, "Full"), true, "status Full is full")
eq(L.full_reached(99, "Charging"), false, "99 charging is not full")
eq(L.full_reached(nil, nil), false, "unknown is not full")

-- pause plan
local plan, ww, wc = L.pause_plan(nil, false, false, nil)
eq(plan.chg, 1, "USB pause: battery switch"); eq(plan.wpc, nil, "USB pause: no receiver"); eq(ww, false, "USB: no wpc write"); eq(wc, true, "USB: chg write")
plan, ww, wc = L.pause_plan(nil, true, true, 2000)
eq(plan.wpc, 1, "Qi pause: receiver"); eq(plan.chg, nil, "Qi pause: battery switch stays ON"); eq(plan.tlnz, 1, "tlnz when limit non-zero")
eq(ww, true, "Qi: wpc write"); eq(wc, false, "Qi: NO chg write")
plan = L.pause_plan(nil, true, true, 0); eq(plan.tlnz, nil, "no tlnz when limit 0")
plan, ww, wc = L.pause_plan(nil, false, true, 5)
eq(plan.wpc, 1, "USB with receiver on: receiver off too"); eq(plan.chg, 1, "USB with receiver on: battery off"); eq(ww and wc, true, "both writes")
plan = L.pause_plan({ wpc = 1, tlnz = 1 }, false, false, nil)
eq(plan.wpc, 1, "merge keeps earlier wpc"); eq(plan.tlnz, 1, "merge keeps tlnz"); eq(plan.chg, 1, "merge adds chg")

-- resume writes and thermal cut-offs
local c, w, off = L.resume_writes({ chg = 1 }, false, nil, false)
eq(c, true, "resume battery"); eq(w, false, "no receiver"); eq(#off, 0, "nothing left off")
c, w, off = L.resume_writes({ chg = 1 }, true, nil, false)
eq(c, false, "battery thermal cut: left off"); eq(#off, 1, "reported")
c, w = L.resume_writes({ wpc = 1, tlnz = 1 }, false, 0, true)
eq(w, false, "receiver thermal cut (tlnz, limit 0): left off")
c, w = L.resume_writes({ wpc = 1 }, false, 0, true)
eq(w, true, "limit 0 without tlnz is not a cut: on")
c, w = L.resume_writes({ wpc = 1, tlnz = 1 }, false, 1500, true)
eq(w, true, "limit non-zero: on")
c, w = L.resume_writes({ wpc = 1 }, false, 5, false)
eq(w, false, "no receiver switch: no write")
c, w = L.resume_writes({}, false, 0, true)
eq(c or w, false, "empty plan: no writes")
c, w = L.resume_writes(nil, false, 0, true)
eq(c or w, false, "nil plan: no writes")

-- source / plan_active
eq(L.source(true, false, nil), "usb", "source usb")
eq(L.source(false, true, nil), "qi", "source qi")
eq(L.source(false, false, { wpc = 1 }), "qi", "paused on Qi reads as qi")
eq(L.source(false, false, { chg = 1, wpc = 1 }), "none", "USB pause lifted: none")
eq(L.source(false, false, nil), "none", "source none")
eq(L.plan_active({ chg = 1 }), true, "plan active"); eq(L.plan_active({}), false, "plan empty"); eq(L.plan_active(nil), false, "plan nil")

-- ===================================================================== controller

--[[ Fake Kindle. dev.usb / dev.puck: chargers present. The battery switch
reads (charger input AND switch on), like bd71827. The Qi charger powers the
receiver only while its switch is on (unless dev.qi_stuck: the receiver
ignores its switch). ]]
local dev, ops, clock
local function fake_hw()
    local hw = {}
    local function qi_powered() return dev.puck and (dev.wpc_sw == 1 or dev.qi_stuck) end
    function hw.charge_switch_supported() return dev.has_chg end
    function hw.wireless_switch_supported() return dev.has_wpc end
    function hw.wireless_enabled() if not dev.has_wpc then return nil end return dev.wpc_sw ~= 0 end
    function hw.on_qi() return qi_powered() and true or false end
    function hw.on_usb() return dev.usb end
    function hw.charger_online() return dev.usb or hw.on_qi() end
    function hw.charging_allowed()
        local dcin = dev.usb or hw.on_qi()
        local v = (dcin and dev.chg_sw == 1) and 1 or 0
        return v ~= 0 or hw.wireless_enabled() == true
    end
    function hw.battery_percent() return dev.pct end
    function hw.battery_status() return dev.status or "Charging" end
    function hw.charging() return hw.charging_allowed() and (dev.usb or hw.on_qi()) end
    function hw.thermal_charge_cut() return dev.cut end
    function hw.wpc_thermal_limit() return dev.wpc_lim end
    function hw.pause_charging(prev, before, qi_hint)
        local qi = hw.on_qi() or (qi_hint and not dev.usb) or false
        local wpc_on = hw.wireless_switch_supported() and hw.wireless_enabled() == true
        local p, w_wpc, w_chg = L.pause_plan(prev, qi, wpc_on, wpc_on and hw.wpc_thermal_limit() or nil)
        if before and before(p) == false then return nil end
        if w_wpc then dev.wpc_sw = 0; ops[#ops + 1] = "wpc=0" end
        if w_chg then dev.chg_sw = 0; ops[#ops + 1] = "chg=0" end
        return p
    end
    function hw.resume_charging(p)
        p = p or {}
        local wc, ww = L.resume_writes(p, p.chg == 1 and hw.thermal_charge_cut() or false,
            p.wpc == 1 and hw.wpc_thermal_limit() or nil, p.wpc == 1 and hw.wireless_switch_supported() or false)
        if wc then dev.chg_sw = 1; ops[#ops + 1] = "chg=1" end
        if ww then dev.wpc_sw = 1; ops[#ops + 1] = "wpc=1" end
    end
    function hw.save_state(t)
        if dev.state_fail then return false end
        dev.state = { chg = t.chg, wpc = t.wpc, tlnz = t.tlnz }; ops[#ops + 1] = "state"; return true
    end
    function hw.load_state() return dev.state end
    function hw.clear_state() dev.state = nil; ops[#ops + 1] = "clear" end
    function hw.start_watchdog()
        if dev.wd_fail then return false end
        dev.wd = true; ops[#ops + 1] = "wd+"; return true
    end
    function hw.stop_watchdog() dev.wd = false; ops[#ops + 1] = "wd-" end
    return hw
end

local cfg, changes
local function fresh(t)
    dev = { has_chg = true, has_wpc = true, chg_sw = 1, wpc_sw = 1, usb = false, puck = false,
            pct = 60, cut = false, wpc_lim = 0 }
    for k, v in pairs(t or {}) do dev[k] = v end
    ops, clock, changes = {}, 1000, 0
    cfg = { enabled = true, stop = 80, resume = 40, full_once = false }
    Ctl._reset()
    Ctl.setup{ hw = fake_hw(), get_settings = function() return cfg end,
               clear_full_once = function() cfg.full_once = false end,
               now = function() return clock end, changed = function() changes = changes + 1 end,
               log = function() end }
    Ctl.boot(); ops = {}   -- a process that already started
end
local function opstr() return table.concat(ops, ",") end

-- USB: pause at 80, resume at 40
fresh{ usb = true, pct = 79 }
eq(Ctl.check("t"), false, "ctl USB 79: charging")
dev.pct = 80
eq(Ctl.check("t"), true, "ctl USB 80: paused")
eq(dev.chg_sw, 0, "ctl USB: battery switch off")
eq(dev.wpc_sw, 0, "ctl USB: receiver off too (it was on)")
eq(opstr(), "state,wd+,wpc=0,chg=0", "ctl: state + watchdog BEFORE any switch")
eq(dev.state.chg, 1, "ctl: state has chg")
eq(changes, 1, "ctl: change reported")
dev.pct = 60; ops = {}
eq(Ctl.check("t"), true, "ctl USB 60: still paused")
eq(opstr(), "", "ctl: no writes while nothing changes")
dev.pct = 40; ops = {}
eq(Ctl.check("t"), false, "ctl USB 40: on again")
eq(dev.chg_sw, 1, "ctl: battery switch on"); eq(dev.wpc_sw, 1, "ctl: receiver on")
eq(opstr(), "chg=1,wpc=1,clear,wd-", "ctl: battery first, receiver, state cleared, then watchdog stopped")
eq(Ctl.status().source, "usb", "status source usb")

-- re-pause when something else switched it back on (battstressd)
fresh{ usb = true, pct = 85, has_wpc = false, wpc_sw = 0 }
Ctl.check("t"); eq(dev.chg_sw, 0, "battstressd: paused")
dev.chg_sw = 1; ops = {}
eq(Ctl.check("t"), true, "battstressd: re-paused")
eq(dev.chg_sw, 0, "battstressd: switch off again")
-- USB paused, unplugged: stays paused (offline is not "resume")
dev.usb = false; ops = {}
eq(Ctl.check("t"), true, "USB unplugged while paused: stays paused")
eq(opstr(), "", "USB unplugged: no writes")

-- Qi: receiver off only, battery switch stays on
fresh{ puck = true, pct = 81 }
eq(Ctl.check("t"), true, "Qi 81: paused")
eq(dev.wpc_sw, 0, "Qi: receiver off"); eq(dev.chg_sw, 1, "Qi: battery switch NOT touched")
eq(Ctl.status().source, "qi", "Qi paused: status says qi")
eq(Ctl.status().paused, true, "status paused")
-- receiver off = offline: no flapping on the next checks
ops = {}; clock = clock + 60
eq(Ctl.check("t"), true, "Qi next minute: still paused"); eq(opstr(), "", "Qi: no flapping")
eq(Ctl.broken, nil, "Qi receiver reacted: limit stays on")
dev.pct = 40; ops = {}
eq(Ctl.check("t"), false, "Qi 40: on again"); eq(dev.wpc_sw, 1, "Qi: receiver on")
eq(opstr(), "wpc=1,clear,wd-", "Qi resume: only the receiver")
-- Qi without a receiver switch: never pause with the battery switch alone
fresh{ puck = true, pct = 90, has_wpc = false }
eq(Ctl.check("t"), false, "Qi w/o receiver switch: never paused"); eq(dev.chg_sw, 1, "Qi w/o switch: battery switch on")

-- Qi receiver that doesn't react: the limit turns itself off
fresh{ puck = true, pct = 85, qi_stuck = true }
eq(Ctl.check("t"), true, "stuck Qi: paused first")
clock = clock + 5
eq(Ctl.check("t"), true, "stuck Qi: not judged before QI_VERIFY_S")
eq(Ctl.broken, nil, "stuck Qi: not broken yet")
clock = clock + L.QI_VERIFY_S
eq(Ctl.check("t"), false, "stuck Qi: switched back on")
eq(Ctl.broken, "qi", "stuck Qi: limit off")
eq(dev.wpc_sw, 1, "stuck Qi: receiver switch back on"); eq(dev.chg_sw, 1, "stuck Qi: battery on")
dev.pct = 95
eq(Ctl.check("t"), false, "stuck Qi: stays off this run")
eq(Ctl.status().active, false, "stuck Qi: status inactive")

-- lifted off the stand onto USB while paused: battery switch goes off too
fresh{ puck = true, pct = 85 }
Ctl.check("t")
dev.puck = false; dev.usb = true; ops = {}
eq(Ctl.check("t"), true, "Qi->USB: still paused")
eq(dev.chg_sw, 0, "Qi->USB: battery switch now off")
eq(Ctl.plan.wpc, 1, "Qi->USB: plan keeps the receiver")
dev.pct = 30; ops = {}
Ctl.check("t")
eq(dev.chg_sw, 1, "Qi->USB resume: battery on"); eq(dev.wpc_sw, 1, "Qi->USB resume: receiver on")

-- thermal cut-off: resume never overrides it
fresh{ usb = true, pct = 85, has_wpc = false }
Ctl.check("t")
dev.cut = true; dev.pct = 30
Ctl.check("t")
eq(dev.chg_sw, 0, "thermal cut: battery switch left off")
eq(Ctl.paused, false, "thermal cut: we no longer hold a pause")
eq(dev.state, nil, "thermal cut: state cleared")
fresh{ puck = true, pct = 85, wpc_lim = 1500 }
Ctl.check("t"); eq(Ctl.plan.tlnz, 1, "Qi tlnz recorded")
dev.wpc_lim = 0
Ctl.shutdown("exit")
eq(dev.wpc_sw, 0, "Qi thermal cut: receiver left off on exit")

-- holds
fresh{ usb = true, pct = 85 }
Ctl.check("t"); eq(Ctl.paused, true, "hold: paused first")
Ctl.hold("usbtablet")
eq(Ctl.paused, false, "hold: switched on at once"); eq(dev.chg_sw, 1, "hold: battery on")
eq(Ctl.check("t"), false, "hold: stays on")
eq(Ctl.status().holds[1], "usbtablet", "hold listed")
Ctl.hold("other"); Ctl.release("usbtablet")
eq(Ctl.check("t"), false, "one holder left: on")
Ctl.release("other")
eq(Ctl.check("t"), true, "no holders, 85 %: paused again")
eq(Ctl.hold(""), false, "empty hold name refused"); eq(Ctl.hold(nil), false, "nil hold name refused")

-- charge to full once
fresh{ usb = true, pct = 85 }
Ctl.check("t"); eq(Ctl.paused, true, "full once: paused first")
cfg.full_once = true
eq(Ctl.check("t"), false, "full once: charging on")
dev.pct = 99; eq(Ctl.check("t"), false, "full once 99: charging")
dev.pct = 100
eq(Ctl.check("t"), true, "full once 100: done, limit back, paused")
eq(cfg.full_once, false, "full once cleared")
dev.pct = 90
eq(Ctl.check("t"), true, "after full once: limit holds")

-- KOReader suspend / resume (relatch): near the resume level (45 < 40 + 10)
fresh{ usb = true, pct = 85 }
Ctl.check("t"); dev.pct = 45
Ctl.suspend()
eq(Ctl.paused, false, "suspend: charging on"); eq(dev.chg_sw, 1, "suspend: switch on"); eq(dev.state, nil, "suspend: state cleared")
eq(dev.wd, false, "suspend: watchdog stopped")
dev.pct = 70; Ctl.resume()
eq(Ctl.check("resume"), true, "resume at 70: pause carries on")
dev.pct = 45; Ctl.suspend(); dev.pct = 35; Ctl.resume()
eq(Ctl.check("resume"), false, "resume at 35: charging")
-- suspend while not paused does nothing
fresh{ usb = true, pct = 60 }; Ctl.suspend(); eq(opstr(), "", "suspend unpaused: no writes")

-- exit
fresh{ usb = true, pct = 85 }
Ctl.check("t"); ops = {}
Ctl.shutdown("exit")
eq(dev.chg_sw, 1, "exit: battery on"); eq(dev.wpc_sw, 1, "exit: receiver on")
eq(dev.state, nil, "exit: state cleared"); eq(dev.wd, false, "exit: watchdog stopped")
eq(Ctl.paused, false, "exit: not paused")

-- turning the limit off while paused switches charging on
fresh{ usb = true, pct = 85 }
Ctl.check("t"); cfg.enabled = false
eq(Ctl.check("t"), false, "disabled: on"); eq(dev.chg_sw, 1, "disabled: switch on")
dev.pct = 95; eq(Ctl.check("t"), false, "disabled: never pauses")
-- no charge switch at all
fresh{ usb = true, pct = 95, has_chg = false }
eq(Ctl.check("t"), false, "no charge switch: nothing"); eq(opstr(), "", "no charge switch: no writes")
eq(Ctl.supported().usb, false, "supported usb false")

-- crash / reboot: next process restores from the state file, once
fresh{ usb = true, pct = 85 }
Ctl.check("t")
local left = dev.state
Ctl._reset()                     -- "new process"; the device is still paused
dev.state = left; ops = {}
Ctl.boot()
eq(dev.chg_sw, 1, "boot: battery switched back on"); eq(dev.wpc_sw, 1, "boot: receiver on")
eq(dev.state, nil, "boot: state cleared")
eq(opstr(), "wd-,chg=1,wpc=1,clear", "boot: old watchdog stopped first")
ops = {}; Ctl.boot(); eq(opstr(), "", "boot runs once per process")
-- a second plugin instance (file browser -> reader) never flaps charging
fresh{ usb = true, pct = 85 }
Ctl.check("t"); ops = {}
Ctl.boot()
eq(opstr(), "", "second instance: no restore of our own live pause")
eq(dev.chg_sw, 0, "second instance: still paused")
-- boot with a thermal cut on the battery
fresh{ usb = true, cut = true, chg_sw = 0 }
dev.state = { chg = 1 }; Ctl._reset(); Ctl.boot()
eq(dev.chg_sw, 0, "boot under thermal cut: left off")
eq(dev.state, nil, "boot under thermal cut: state cleared")
fresh{ usb = true, chg_sw = 0 }
dev.state = { chg = 1 }; Ctl._reset(); Ctl.boot()
eq(dev.chg_sw, 1, "boot without a cut: switched on")

-- Review fixes (Fable, 2026-12-11) -------------------------------------------

-- Between KOReader's Suspend and Resume nothing pauses again: not a late
-- timer, not a Charging event, not an API call.
fresh{ usb = true, pct = 85 }
Ctl.check("t"); eq(Ctl.paused, true, "latch: paused first")
dev.pct = 45; Ctl.suspend(); ops = {}
eq(Ctl.check("timer"), false, "latch: late check after suspend does not pause")
eq(Ctl.check("deskclock"), false, "latch: API check after suspend does not pause")
eq(dev.chg_sw, 1, "latch: charging stays on"); eq(opstr(), "", "latch: no writes")
Ctl.resume()
eq(Ctl.check("event"), true, "latch: paused again after resume")

-- Review fixes (Fable, 2026-12-20) -------------------------------------------

-- Well above the resume level the pause holds through sleep: no writes at
-- suspend, late checks change nothing, and it is still paused after wake.
fresh{ puck = true, pct = 85 }
Ctl.check("t"); eq(dev.wpc_sw, 0, "keep asleep: Qi paused first")
ops = {}; Ctl.suspend()
eq(Ctl.paused, true, "keep asleep: still paused"); eq(opstr(), "", "keep asleep: no writes at suspend")
eq(dev.state ~= nil, true, "keep asleep: state file kept"); eq(dev.wd, true, "keep asleep: watchdog kept")
eq(Ctl.check("timer"), true, "keep asleep: late check keeps the pause"); eq(opstr(), "", "keep asleep: late check no writes")
Ctl.resume(); clock = clock + 3600
eq(Ctl.check("event"), true, "keep asleep: paused after wake"); eq(opstr(), "", "keep asleep: wake no writes")
eq(dev.wpc_sw, 0, "keep asleep: receiver still off")
-- at exactly resume + margin it holds; one below, it hands back
fresh{ usb = true, pct = 85 }; Ctl.check("t"); dev.pct = 50; Ctl.suspend()
eq(Ctl.paused, true, "keep asleep at 50 (40+10)")
fresh{ usb = true, pct = 85 }; Ctl.check("t"); dev.pct = 49; Ctl.suspend()
eq(Ctl.paused, false, "hand back at 49"); eq(dev.chg_sw, 1, "hand back at 49: battery on")
-- held, limit off, unreadable battery: hand back as before
fresh{ usb = true, pct = 85 }; Ctl.check("t"); cfg.enabled = false; Ctl.suspend()
eq(Ctl.paused, false, "keep asleep: not when the limit is off")
fresh{ usb = true, pct = 85 }; Ctl.check("t"); dev.pct = nil; Ctl.suspend()
eq(Ctl.paused, false, "keep asleep: not with an unreadable battery")
-- a hold during the kept sleep switches charging on at once
fresh{ usb = true, pct = 85 }; Ctl.check("t"); Ctl.suspend(); Ctl.hold("x")
eq(Ctl.paused, false, "keep asleep: hold switches on"); eq(dev.chg_sw, 1, "keep asleep: hold battery on")
eq(Ctl.check("t"), false, "keep asleep: held, still on")
-- exit during the kept sleep switches charging on
fresh{ puck = true, pct = 85 }; Ctl.check("t"); Ctl.suspend(); Ctl.shutdown("exit")
eq(dev.wpc_sw, 1, "keep asleep: exit switches the receiver on")
eq(Ctl.check("late"), false, "keep asleep: after exit never paused")

-- Qi pause carried over a sleep: just after wake the charger is not back yet
-- (receiver on, but puck not powering it). Only the receiver goes off again.
fresh{ puck = true, pct = 85 }
Ctl.check("t"); dev.pct = 45; Ctl.suspend()
eq(dev.wpc_sw, 1, "qi relatch: receiver on for sleep")
dev.puck = false                 -- woke, the charger hasn't restarted yet
Ctl.resume(); ops = {}
eq(Ctl.check("event"), true, "qi relatch: paused again")
eq(dev.chg_sw, 1, "qi relatch: battery switch NOT touched")
eq(dev.wpc_sw, 0, "qi relatch: receiver off")
eq(opstr(), "state,wd+,wpc=0", "qi relatch: only the receiver")
eq(Ctl.qi_since ~= nil, true, "qi relatch: receiver check scheduled")
-- same, but now on USB: the battery switch goes off too
fresh{ puck = true, pct = 85 }
Ctl.check("t"); dev.pct = 45; Ctl.suspend(); dev.puck = false; dev.usb = true; Ctl.resume()
eq(Ctl.check("event"), true, "relatch onto USB: paused")
eq(dev.chg_sw, 0, "relatch onto USB: battery switch off")
-- a USB pause carried over sleep stays a USB pause
fresh{ usb = true, pct = 85 }
Ctl.check("t"); dev.pct = 45; Ctl.suspend(); Ctl.resume()
Ctl.check("event"); eq(dev.chg_sw, 0, "usb relatch: battery switch off")

-- a check during a kept sleep that finds the battery at the resume level: on
fresh{ usb = true, pct = 85 }; Ctl.check("t"); Ctl.suspend()
dev.pct = 40; eq(Ctl.check("event"), false, "kept sleep at 40: charging on"); eq(dev.chg_sw, 1, "kept sleep at 40: battery on")
dev.pct = 85; eq(Ctl.check("event"), false, "kept sleep then: no pause until wake")
Ctl.resume(); eq(Ctl.check("event"), true, "kept sleep: pauses again after wake")
fresh{ usb = true, pct = 85 }; Ctl.check("t"); Ctl.suspend(); dev.pct = nil
eq(Ctl.check("event"), false, "kept sleep, battery unreadable: charging on")
-- second suspend without a resume, after a hand-back: no stale keep
fresh{ usb = true, pct = 85 }; Ctl.check("t"); dev.pct = 45; Ctl.suspend(); dev.pct = 85; Ctl.suspend()
eq(Ctl.kept_asleep, false, "double suspend: not kept"); eq(Ctl.paused, false, "double suspend: charging on")
-- Amazon switching charging on at every wake after a kept sleep: never trips the cap
fresh{ usb = true, pct = 85, has_wpc = false, wpc_sw = 0 }
Ctl.check("t")
for n = 1, 8 do
    Ctl.suspend(); clock = clock + 30; Ctl.resume(); dev.chg_sw = 1
    eq(Ctl.check("event"), true, "wake reset " .. n .. ": paused again")
end
eq(Ctl.broken, nil, "wake resets: limit stays on")
-- but a second re-pause in the same wake still counts
fresh{ usb = true, pct = 85, has_wpc = false, wpc_sw = 0 }
Ctl.check("t"); Ctl.suspend(); Ctl.resume(); dev.chg_sw = 1; Ctl.check("event")
eq(#Ctl.repauses, 0, "wake reset not counted")
clock = clock + 60; dev.chg_sw = 1; Ctl.check("t")
eq(#Ctl.repauses, 1, "later re-pause counted")
-- window edge: a re-pause exactly REPAUSE_WINDOW_S old has dropped out
fresh{ usb = true, pct = 85, has_wpc = false, wpc_sw = 0 }
Ctl.check("t")
for n = 1, L.REPAUSE_MAX do clock = clock + 1; dev.chg_sw = 1; Ctl.check("t") end
clock = clock + L.REPAUSE_WINDOW_S - L.REPAUSE_MAX + 1; dev.chg_sw = 1
eq(Ctl.check("t"), true, "window edge: oldest dropped, still paused"); eq(Ctl.broken, nil, "window edge: not broken")

-- Re-pause cap: something keeps switching charging back on
fresh{ usb = true, pct = 85, has_wpc = false, wpc_sw = 0 }
Ctl.check("t")
for n = 1, L.REPAUSE_MAX do
    clock = clock + 60; dev.chg_sw = 1
    eq(Ctl.check("t"), true, "repause " .. n .. ": paused again")
end
clock = clock + 60; dev.chg_sw = 1
eq(Ctl.check("t"), false, "repause cap: gives up")
eq(Ctl.broken, "repause", "repause cap: limit off"); eq(dev.chg_sw, 1, "repause cap: charging on")
dev.pct = 95; eq(Ctl.check("t"), false, "repause cap: stays off this run")
-- spread out over time it never trips
fresh{ usb = true, pct = 85, has_wpc = false, wpc_sw = 0 }
Ctl.check("t")
for n = 1, 10 do
    clock = clock + L.REPAUSE_WINDOW_S / 2; dev.chg_sw = 1
    Ctl.check("t")
end
eq(Ctl.broken, nil, "repause spread out: limit stays on"); eq(dev.chg_sw, 0, "repause spread out: paused")
-- the Qi receiver kind counts too
fresh{ puck = true, pct = 85 }
Ctl.check("t")
for n = 1, L.REPAUSE_MAX + 1 do
    clock = clock + L.QI_VERIFY_S; dev.wpc_sw = 1
    Ctl.check("t")
end
eq(Ctl.broken, "repause", "qi repause cap: limit off"); eq(dev.wpc_sw, 1, "qi repause cap: receiver on")
-- suspend while not paused still latches
fresh{ usb = true, pct = 85 }
Ctl.suspend(); eq(Ctl.check("t"), false, "latch unpaused: no pause while suspended")
Ctl.resume(); eq(Ctl.check("t"), true, "latch unpaused: pauses after resume")
-- after shutdown, never again
fresh{ usb = true, pct = 85 }
Ctl.check("t"); Ctl.shutdown("exit"); ops = {}
eq(Ctl.check("late"), false, "down: late check does not pause"); eq(opstr(), "", "down: no writes")

-- No state file, no pause (and nothing switched)
fresh{ usb = true, pct = 85, state_fail = true }
eq(Ctl.check("t"), false, "state fail: not paused")
eq(dev.chg_sw, 1, "state fail: battery switch untouched"); eq(dev.wpc_sw, 1, "state fail: receiver untouched")
eq(Ctl.broken, "state", "state fail: limit off for this run")
eq(Ctl.check("t"), false, "state fail: stays off")
-- No watchdog, no pause; the state file is removed again
fresh{ usb = true, pct = 85, wd_fail = true }
eq(Ctl.check("t"), false, "wd fail: not paused")
eq(dev.chg_sw, 1, "wd fail: battery switch untouched"); eq(dev.state, nil, "wd fail: state file removed")
eq(opstr(), "state,clear", "wd fail: only state then clear")
-- A failed re-pause while paused switches charging back on
fresh{ usb = true, pct = 85 }
Ctl.check("t"); dev.chg_sw = 1; dev.state_fail = true
eq(Ctl.check("t"), false, "re-pause fail: switched on"); eq(dev.state, nil, "re-pause fail: state cleared")

-- Qi verify: receiver switched back on by something else -> pause again
fresh{ puck = true, pct = 85 }
eq(Ctl.check("t"), true, "qi re-enable: paused")
dev.wpc_sw = 1; clock = clock + L.QI_VERIFY_S; ops = {}
eq(Ctl.check("t"), true, "qi re-enable: paused again, not broken")
eq(Ctl.broken, nil, "qi re-enable: not broken"); eq(dev.wpc_sw, 0, "qi re-enable: receiver off again")
eq(dev.chg_sw, 1, "qi re-enable: battery switch never touched")
clock = clock + L.QI_VERIFY_S
eq(Ctl.check("t"), true, "qi re-enable: fresh window passes")
-- (a receiver that ignores its switch is still caught: see "stuck Qi" above)

-- Unreadable battery level: switch back on
fresh{ usb = true, pct = 85 }
Ctl.check("t"); dev.pct = nil
eq(Ctl.check("t"), false, "pct nil: switched on"); eq(dev.chg_sw, 1, "pct nil: battery switch on")

print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
