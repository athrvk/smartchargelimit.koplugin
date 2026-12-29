--[[
Smart charge limit for KOReader on Kindle.

On a charger (USB or Qi), charging pauses at the "pause" level (80 %) and
switches back on at the "resume" level (40 %), so the battery doesn't sit
full all day. On Qi the Kindle's wireless receiver is switched off, so the
charger idles with its light off and starts again by itself on resume.

Other plugins use it through require("pluginshare").smartcharge (see the
README, "For plugin authors"). Rules: smartcharge_logic. Sysfs: smartcharge_hw.
State and decisions: smartcharge_ctl.
]]

local Device = require("device")
local Event = require("ui/event")
local PluginShare = require("pluginshare")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local logic = require("smartcharge_logic")
local Ctl = require("smartcharge_ctl")

local IS_KINDLE = Device:isKindle()
local SETTINGS_KEY = "smartchargelimit"
local CHECK_EVERY = 60   -- seconds of awake time (KOReader's timers stop in sleep)
local RETRY_AFTER = 5    -- seconds, if charging can't be switched back on

local function settings()
    local s = G_reader_settings:readSetting(SETTINGS_KEY)
    if type(s) ~= "table" then
        -- First run: take over the desk clock's old charge limit, if it had one.
        s = { enabled = false, stop = logic.DEFAULT_STOP, resume = logic.DEFAULT_RESUME }
        local dc = G_reader_settings:readSetting("deskclock")
        if type(dc) == "table" and dc.charge_limit ~= nil then
            s.enabled = dc.charge_limit == true
            s.stop, s.resume = logic.limits(dc.charge_stop, dc.charge_resume)
            s.imported = "deskclock"
        end
        G_reader_settings:saveSetting(SETTINGS_KEY, s)
    end
    s.stop, s.resume = logic.limits(s.stop, s.resume)
    return s
end

local function save_settings(s)
    G_reader_settings:saveSetting(SETTINGS_KEY, s)
end

-- ===================================================================== controller

local broadcast_fn = function()
    local ok, st = pcall(Ctl.status)
    if ok then UIManager:broadcastEvent(Event:new("ChargeLimitChanged", st)) end
end

if IS_KINDLE then
    Ctl.setup{
        hw = require("smartcharge_hw"),
        get_settings = settings,
        clear_full_once = function()
            local s = settings()
            s.full_once = false
            save_settings(s)
        end,
        now = os.time,
        -- Never broadcast from inside another event (e.g. Suspend): next tick.
        changed = function()
            UIManager:unschedule(broadcast_fn)
            UIManager:nextTick(broadcast_fn)
        end,
        log = function(level, ...)
            if level == "warn" then logger.warn(...) else logger.info(...) end
        end,
    }
end

local tick_fn, soon_fn   -- the timers, below

local function shutdown(why)
    if not IS_KINDLE then return end
    UIManager:unschedule(tick_fn)
    UIManager:unschedule(soon_fn)
    local ok, err = pcall(Ctl.shutdown, why)
    if not ok then logger.err("smartcharge: restore on", why, "failed:", err) end
end

-- Switched off or deleted in KOReader's Plugin management? KOReader keeps
-- making instances of it until it restarts, so from then on nothing may pause.
local stopped = false

local function turn_off()
    stopped = true
    PluginShare.smartcharge = nil
    shutdown("plugin switched off")
    -- Charging couldn't be switched back on: keep trying.
    if Ctl.paused then UIManager:scheduleIn(RETRY_AFTER, tick_fn) end
end

-- KOReader only tells a plugin that has an instance, so look at its setting too.
local function is_off()
    if stopped and not Ctl.paused then return true end
    if stopped or (G_reader_settings:readSetting("plugins_disabled") or {}).smartchargelimit then turn_off() end
    return stopped
end

local function check(reason)
    if not IS_KINDLE or is_off() then return false end
    local ok, r = pcall(Ctl.check, reason)
    if not ok then
        logger.err("smartcharge: check failed:", r)
        -- Something is wrong: switch charging back on rather than leave it off.
        pcall(Ctl.shutdown, "check failed")
        return false
    end
    return r
end

-- One timer per process: a stable function reference, unscheduled before
-- every schedule, so two plugin instances can never run two loops.
tick_fn = function()
    UIManager:unschedule(tick_fn)
    if is_off() then return end
    check("timer")
    -- Still paused with the limit off: charging couldn't be switched back on.
    if IS_KINDLE and (settings().enabled or Ctl.paused) then UIManager:scheduleIn(CHECK_EVERY, tick_fn) end
end

local function schedule(delay)
    if not IS_KINDLE or is_off() then return end
    UIManager:unschedule(tick_fn)
    UIManager:scheduleIn(delay or CHECK_EVERY, tick_fn)
end

soon_fn = function() check("event") end
local function check_soon(delay)
    if not IS_KINDLE or is_off() then return end
    UIManager:unschedule(soon_fn)
    UIManager:scheduleIn(delay or 2, soon_fn)
end

-- ===================================================================== API
-- require("pluginshare").smartcharge: absent = plugin not installed/enabled.
-- Every call is pcall-safe and cheap (a few sysfs reads).

local function safe(fn, fallback)
    return function(...)
        local ok, r = pcall(fn, ...)
        if ok then return r end
        logger.warn("smartcharge: API call failed:", r)
        return fallback
    end
end

PluginShare.smartcharge = {
    api = 1,
    -- { usb = bool, qi = bool }: which switches exist on this device
    supported = safe(function()
        if not IS_KINDLE then return { usb = false, qi = false } end
        return Ctl.supported()
    end, { usb = false, qi = false }),
    -- pct, charging, paused, source "usb"/"qi"/"none", stop, resume, full_once, ...
    status = safe(function() return Ctl.status() end),
    -- run one decision step now; returns true while paused
    check = safe(function(reason) return check(reason) end, false),
    -- keep charging on while any holder exists
    hold = safe(function(name)
        if not IS_KINDLE then return false end
        return Ctl.hold(name)
    end, false),
    release = safe(function(name)
        local r = Ctl.release(name)
        if r and IS_KINDLE then check_soon(1) end
        return r
    end, false),
}

-- ===================================================================== plugin

local SmartChargeLimit = WidgetContainer:extend{
    name = "smartchargelimit",
    is_doc_only = false,
}

function SmartChargeLimit:init()
    if IS_KINDLE then
        pcall(Ctl.boot)   -- once per process: undo a crashed/rebooted run's pause
        if not is_off() and settings().enabled then schedule(15) end
    end
    self.ui.menu:registerToMainMenu(self)
end

-- Plugin management calls this when the plugin is switched off or deleted.
function SmartChargeLimit:stopPlugin() turn_off() end

-- KOReader's own sleep: no timers run, so charging goes back on until resume.
function SmartChargeLimit:onSuspend()
    if IS_KINDLE and not is_off() then
        UIManager:unschedule(tick_fn)
        UIManager:unschedule(soon_fn)
        local ok, err = pcall(Ctl.suspend)
        if not ok then logger.err("smartcharge: suspend:", err) end
    end
end

function SmartChargeLimit:onResume()
    if IS_KINDLE then pcall(Ctl.resume) end
    if IS_KINDLE and not is_off() and settings().enabled then
        check_soon(2)
        schedule()
    end
end

-- Plugged in / unplugged: look again shortly (events collapse into one check).
function SmartChargeLimit:onCharging() if settings().enabled then check_soon(3) end end
function SmartChargeLimit:onNotCharging() if settings().enabled then check_soon(3) end end

-- Broadcast before UIManager:quit() empties the window stack.
function SmartChargeLimit:onExit() shutdown("exit") end
function SmartChargeLimit:onRestart() shutdown("restart") end
function SmartChargeLimit:onReboot() shutdown("reboot") end
function SmartChargeLimit:onPowerOff() shutdown("power off") end

-- ===================================================================== menu

local SOURCE_NAME = { usb = _("USB"), qi = _("Qi"), none = _("no charger") }

local function status_line()
    if not IS_KINDLE then return _("Status: Kindle only") end
    local ok, st = pcall(function()
        -- fresh readings for the menu, without deciding anything
        local hw = Ctl.hw
        return { pct = hw.battery_percent(), usb = hw.on_usb(), qi = hw.on_qi(), charging = hw.charging() }
    end)
    if not ok then return _("Status: unknown") end
    local src = SOURCE_NAME[logic.source(st.usb, st.qi, Ctl.plan)]
    local what
    if Ctl.broken == "qi" then what = _("limit off: the Qi switch didn't react")
    elseif Ctl.broken == "repause" then what = _("limit off: charging kept coming back on")
    elseif Ctl.broken == "state" then what = _("limit off: couldn't save its safety file")
    elseif not Ctl.supported().usb then what = _("no charge switch on this Kindle")
    elseif Ctl.paused then what = _("charging paused")
    elseif st.charging then what = _("charging")
    else what = _("not charging") end
    return T(_("Status: %1 %, %2, %3"), st.pct or "?", src, what)
end

local function spin(title, value, min, max, default, on_set)
    local SpinWidget = require("ui/widget/spinwidget")
    UIManager:show(SpinWidget:new{
        title_text = title,
        value = value, value_min = min, value_max = max,
        value_step = 5, value_hold_step = 10,
        default_value = default,
        unit = "%",
        callback = function(w) on_set(w.value) end,
    })
end

function SmartChargeLimit:addToMainMenu(menu_items)
    menu_items.smartchargelimit = {
        text = _("Smart charge limit"),
        sorting_hint = "device",
        sub_item_table = {
            {
                text_func = status_line,
                help_text = _("Battery level, charger and what the limit is doing right now. Tap to check again."),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    check("menu")
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
                separator = true,
            },
            {
                text = _("Limit charging"),
                help_text = _("Keeps the battery from sitting at 100 % on a charger, which wears it out faster. Charging pauses at the upper level and starts again at the lower one. Works on USB and Qi (on Qi the charger goes idle with its light off, and wakes again by itself).\n\nWhile KOReader sleeps the pause holds if the battery is well above the lower level; nearer to it, charging comes back on for the sleep.\n\nSafe by design: charging always comes back on when KOReader exits, and after a crash or a reboot."),
                enabled_func = function() return IS_KINDLE and not is_off() end,
                checked_func = function() return settings().enabled end,
                callback = function()
                    local s = settings()
                    s.enabled = not s.enabled
                    save_settings(s)
                    check("menu")
                    if s.enabled or Ctl.paused then schedule(5) else UIManager:unschedule(tick_fn) end
                end,
            },
            {
                text_func = function() return T(_("Pause charging at: %1 %"), settings().stop) end,
                help_text = _("Charging stops when the battery reaches this level. 80 % is a good balance between battery life and a full day of use."),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local s = settings()
                    spin(_("Pause charging at"), s.stop, 50, 100, logic.DEFAULT_STOP, function(v)
                        local s2 = settings()
                        s2.stop, s2.resume = logic.limits(v, s2.resume)
                        save_settings(s2)
                        check("menu")
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end)
                end,
            },
            {
                text_func = function() return T(_("Resume charging at: %1 %"), settings().resume) end,
                help_text = _("Once paused, charging starts again only when the battery is down to this level, even if you unplug and plug in again in between. Keep it well below the pause level so the charger doesn't switch on and off all the time."),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local s = settings()
                    spin(_("Resume charging at"), s.resume, 5, s.stop - logic.MIN_GAP, logic.DEFAULT_RESUME, function(v)
                        local s2 = settings()
                        s2.stop, s2.resume = logic.limits(s2.stop, v)
                        save_settings(s2)
                        check("menu")
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end)
                end,
                separator = true,
            },
            {
                text = _("Charge to 100 % once"),
                help_text = _("Need a full battery, e.g. for a trip? Turn this on and the Kindle charges to 100 % one time. Once it's full, the limit turns itself back on."),
                enabled_func = function() return IS_KINDLE and not is_off() and settings().enabled end,
                checked_func = function() return settings().full_once == true end,
                callback = function()
                    local s = settings()
                    s.full_once = not s.full_once
                    save_settings(s)
                    check("menu")
                end,
            },
        },
    }
end

return SmartChargeLimit
