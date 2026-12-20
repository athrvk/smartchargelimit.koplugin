--[[
Smart charge limit: the pure decision rules. No I/O, no KOReader requires, so
every rule is unit-tested on a PC (tests/test_logic.lua).

Ported unchanged from deskclock.koplugin 1.3.0 (tested on a Kindle PW5 SE on
USB and on a Qi/MagSafe stand). The I/O layer (smartcharge_hw) only reads
values in and carries out the writes these functions ask for.
]]

local M = {}

M.DEFAULT_STOP = 80
M.DEFAULT_RESUME = 40
M.MIN_GAP = 5           -- resume is always at least this far below stop
M.QI_VERIFY_S = 45      -- after a Qi pause, judge the receiver no sooner than this
M.SLEEP_KEEP_MARGIN = 10 -- stay paused through sleep only this far above resume
M.REPAUSE_MAX = 3       -- more re-pauses than this within REPAUSE_WINDOW_S:
M.REPAUSE_WINDOW_S = 600 -- something keeps undoing the pause, so the limit turns off

-- Sanitised limits: stop in 50..100, resume in 5..stop-MIN_GAP.
function M.limits(stop, resume)
    stop = math.floor(tonumber(stop) or M.DEFAULT_STOP)
    if stop > 100 then stop = 100 elseif stop < 50 then stop = 50 end
    resume = math.floor(tonumber(resume) or M.DEFAULT_RESUME)
    if resume > stop - M.MIN_GAP then resume = stop - M.MIN_GAP end
    if resume < 5 then resume = 5 end
    return stop, resume
end

--[[
Should charging be paused after this check?  `i` holds:
  paused     we have it paused now
  relatch    a pause was undone only because KOReader suspended: carry on
  pct        battery %
  stop, resume
  online     a charger (USB or Qi) is connected right now
  qi         the Qi charger is powering the receiver right now
  wpc_ok     the receiver's own off switch exists
  held       some plugin holds charging on (API hold())
  full_once  "Charge to full once" is pending
Hysteresis: pause at >= stop with a charger, switch back on at <= resume,
otherwise keep what we have. While paused on Qi the receiver is off, so
"online"/"qi" read false then: that must never count as "unplugged".
]]
function M.want_paused(i)
    if i.held or i.full_once then return false end
    local stop, resume_at = M.limits(i.stop, i.resume)
    local want = (i.paused or i.relatch) and true or false
    if i.pct <= resume_at then
        want = false
    elseif i.pct >= stop and i.online then
        -- On Qi only with the receiver switch: the battery switch alone
        -- leaves the charger powering an idle receiver (link drops, chip heats).
        want = (not i.qi) or (i.wpc_ok and true or false)
    end
    return want
end

--[[
Stay paused while KOReader sleeps? Asleep the Kindle draws about 1-2 mA, so
it can't fall SLEEP_KEEP_MARGIN points in one sleep; nearer the resume level
charging goes back on for the sleep, as before. Never while held.
]]
function M.keep_asleep(pct, resume, held)
    return not held and pct ~= nil and pct >= resume + M.SLEEP_KEEP_MARGIN
end

-- A pause that switched off only the Qi receiver (not the battery switch).
function M.qi_only_plan(plan)
    return type(plan) == "table" and plan.wpc == 1 and plan.chg ~= 1
end

-- "Charge to full once" is done: the battery reads 100 % or Full.
function M.full_reached(pct, status)
    return (pct ~= nil and pct >= 100) or (type(status) == "string" and status:match("Full") ~= nil)
end

--[[
What a pause switches off. `prev` = an earlier pause's plan (merged in).
  qi       Qi charger online now
  wpc_on   the receiver switch exists and reads "on"
  wpc_lim  bd71827_bat/thermal_input_power_limit now (nil if unknown)
Qi: only the receiver goes off; the battery switch stays on, so nobody
re-enabling the receiver can make the bad "receiver on, battery off" state.
Elsewhere (USB): the receiver too if it's on, then the battery switch.
Returns plan (chg / wpc / tlnz = 1 for what we turn off), write_wpc, write_chg.
]]
function M.pause_plan(prev, qi, wpc_on, wpc_lim)
    local plan = {}
    for k, v in pairs(prev or {}) do plan[k] = v end
    if wpc_on then
        plan.wpc = 1
        plan.tlnz = (wpc_lim ~= nil and wpc_lim ~= 0) and 1 or nil
    end
    if not qi then plan.chg = 1 end
    return plan, wpc_on and true or false, (not qi) and true or false
end

--[[
Undo a pause: battery switch first, then the receiver; each only if we
switched it off and Amazon's thermal code hasn't cut it since.
  chg_cut  cooling device "bd71827_cooling_dev" cur_state reads 0
  wpc_lim  thermal_input_power_limit now; 0 is a cut only if it was
           non-zero when we paused (plan.tlnz), since it also reads 0 when
           Amazon never set it
  wpc_ok   the receiver switch exists
Returns write_chg, write_wpc, and a list of what was left off (for the log).
]]
function M.resume_writes(plan, chg_cut, wpc_lim, wpc_ok)
    plan = plan or {}
    local w_chg, w_wpc, held_off = false, false, {}
    if plan.chg == 1 then
        if chg_cut then held_off[#held_off + 1] = "battery (thermal cut-off)" else w_chg = true end
    end
    if plan.wpc == 1 and wpc_ok then
        if wpc_lim == 0 and plan.tlnz == 1 then held_off[#held_off + 1] = "Qi receiver (thermal cut-off)"
        else w_wpc = true end
    end
    return w_chg, w_wpc, held_off
end

-- true if a plan (or a state file) says we switched something off
function M.plan_active(plan)
    return type(plan) == "table" and (plan.chg == 1 or plan.wpc == 1)
end

-- Where the power comes from, for the status line. While paused on Qi the
-- receiver is off and reads offline, so the plan says it was Qi.
function M.source(usb, qi, plan)
    if qi then return "qi" end
    if usb then return "usb" end
    if type(plan) == "table" and plan.wpc == 1 and plan.chg ~= 1 then return "qi" end
    return "none"
end

return M
