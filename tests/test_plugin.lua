-- PC smoke test of main.lua with stubbed KOReader modules and a fake sysfs:
-- the real smartcharge_hw writes files under a temp dir.
-- Run:  cd tests && luajit test_plugin.lua
package.path = "./?.lua;../?.lua;" .. package.path

local pass, fail = 0, 0
local function eq(a, b, msg)
    if a == b then pass = pass + 1 else
        fail = fail + 1
        print(("FAIL %s: got %s, want %s"):format(msg, tostring(a), tostring(b)))
    end
end

local W = os.tmpname(); os.remove(W)
assert(os.execute("mkdir -p " .. W .. "/settings") == 0 or true)
local function sh(cmd) os.execute(cmd) end
local function put(rel, v)
    local path = W .. "/sys" .. rel
    sh("mkdir -p '" .. path:match("^(.*)/[^/]*$") .. "'")
    local f = assert(io.open(path, "w")); f:write(tostring(v), "\n"); f:close()
end
local function get(rel)
    local f = io.open(W .. "/sys" .. rel, "r"); if not f then return nil end
    local s = f:read("*l"); f:close(); return s
end
local PS = "/sys/class/power_supply/"
put(PS .. "bd71827_bat/capacity", 85)
put(PS .. "bd71827_bat/status", "Charging")
put(PS .. "bd71827_bat/charging", 1)
put(PS .. "bd71827_bat/thermal_input_power_limit", 0)
put(PS .. "bd71827_ac/online", 1)
put(PS .. "Wireless/online", 0)
put(PS .. "Wireless/input_current_limit", 1)
put("/sys/class/thermal/cooling_device49/type", "bd71827_cooling_dev")
put("/sys/class/thermal/cooling_device49/cur_state", 1)

-- ---- KOReader stubs
local tasks, events, logs = {}, {}, {}
local UIManager = {}
function UIManager:scheduleIn(t, fn) self:unschedule(fn); tasks[#tasks + 1] = { t = t, fn = fn } end
function UIManager:nextTick(fn) return self:scheduleIn(0, fn) end
function UIManager:unschedule(fn)
    for i = #tasks, 1, -1 do if tasks[i].fn == fn then table.remove(tasks, i) end end
end
function UIManager:broadcastEvent(ev) events[#events + 1] = ev end
function UIManager:show() end
local function run_tasks()
    local list = tasks; tasks = {}
    table.sort(list, function(a, b) return a.t < b.t end)
    for _, t in ipairs(list) do t.fn() end
    return #list
end
local function scheduled_after(fn)
    for _, t in ipairs(tasks) do if t.fn == fn then return t.t end end
end

local store = {}
G_reader_settings = {
    readSetting = function(_, k) return store[k] end,
    saveSetting = function(_, k, v) store[k] = v end,
}
local function stub(name, val) package.loaded[name] = val end
stub("device", { isKindle = function() return true end })
stub("ui/event", { new = function(_, name, arg) return { name = name, arg = arg } end })
stub("pluginshare", {})
stub("ui/uimanager", UIManager)
stub("ui/widget/container/widgetcontainer", { extend = function(_, t)
    t.new = function(cls, o) o = o or {}; setmetatable(o, { __index = cls }); if o.init then o:init() end; return o end
    return t end })
stub("logger", { info = function(...) logs[#logs + 1] = table.concat({ ... }, " ") end,
                 warn = function(...) logs[#logs + 1] = table.concat({ ... }, " ") end,
                 err = function(...) logs[#logs + 1] = "ERR " .. table.concat({ ... }, " ") end,
                 dbg = function() end })
stub("gettext", function(s) return s end)
stub("ffi/util", { template = function(s, ...)
    local a = { ... }; return (s:gsub("%%(%d)", function(i) return tostring(a[tonumber(i)]) end)) end })
stub("datastorage", { getSettingsDir = function() return W .. "/settings" end })

local hw = require("smartcharge_hw")
hw.SYS = W .. "/sys"
hw.WATCHDOG = W .. "/wd.sh"
hw.WATCHDOG_PID = W .. "/wd.pid"

-- deskclock 1.3.0 had the limit on at 75/35: taken over on first start
store.deskclock = { charge_limit = true, charge_stop = 75, charge_resume = 35 }

local Plugin = dofile("../main.lua")
local api = package.loaded.pluginshare.smartcharge
eq(type(api), "table", "API published at load")
eq(api.api, 1, "API version 1")

local menu_items = {}
local inst = Plugin:new{ ui = { menu = { registerToMainMenu = function(_, p) p:addToMainMenu(menu_items) end } } }
eq(store.smartchargelimit.enabled, true, "migration: enabled from deskclock")
eq(store.smartchargelimit.stop, 75, "migration: stop"); eq(store.smartchargelimit.resume, 35, "migration: resume")
eq(store.smartchargelimit.imported, "deskclock", "migration noted")
eq(#tasks, 1, "one timer after init")

-- second instance (file browser -> reader): still one timer
local inst2 = Plugin:new{ ui = { menu = { registerToMainMenu = function() end } } }
eq(#tasks, 1, "second instance: still one timer")

eq(api.supported().usb, true, "supported usb"); eq(api.supported().qi, true, "supported qi")

-- first timer tick: 85 % on USB -> paused
run_tasks()
eq(get(PS .. "bd71827_bat/charging"), "0", "timer: USB paused")
eq(get(PS .. "Wireless/input_current_limit"), "0", "timer: receiver off too")
local sf = io.open(W .. "/settings/smartcharge.state"); eq(sf ~= nil, true, "state file written"); if sf then sf:close() end
eq(api.status().paused, true, "status paused")
-- the broadcast comes on the next tick
local n_ev = #events
run_tasks()
eq(#events > n_ev, true, "ChargeLimitChanged broadcast")
eq(events[#events].name, "ChargeLimitChanged", "event name")
eq(events[#events].arg.paused, true, "event carries status")

-- menu
local sub = menu_items.smartchargelimit.sub_item_table
eq(menu_items.smartchargelimit.sorting_hint, "device", "menu in Device")
local line = sub[1].text_func()
eq(line:find("85", 1, true) ~= nil, true, "status line has % (" .. line .. ")")
eq(line:find("paused", 1, true) ~= nil, true, "status line says paused")
eq(sub[3].text_func(), "Pause charging at: 75 %", "stop item")
eq(sub[4].text_func(), "Resume charging at: 35 %", "resume item")

-- KOReader suspend near the resume level (40 < 35 + 10): back on; resume: paused again
put(PS .. "bd71827_bat/capacity", 40)
inst:onSuspend()
eq(get(PS .. "bd71827_bat/charging"), "1", "suspend: charging on")
-- a Charging event and the pending timer between Suspend and Resume
inst:onCharging(); run_tasks(); run_tasks()
eq(get(PS .. "bd71827_bat/charging"), "1", "suspend: late event/timer does not pause again")
eq(api.check("deskclock"), false, "suspend: API check does not pause")
inst:onResume(); run_tasks(); run_tasks()
eq(get(PS .. "bd71827_bat/charging"), "0", "resume: paused again")
-- well above it (85 >= 45): the pause holds through sleep
put(PS .. "bd71827_bat/capacity", 85)
inst:onSuspend(); run_tasks(); run_tasks()
eq(get(PS .. "bd71827_bat/charging"), "0", "suspend at 85: stays paused")
inst:onResume(); run_tasks(); run_tasks()
eq(get(PS .. "bd71827_bat/charging"), "0", "resume at 85: still paused")
-- Qi pause handed back for sleep, then relatched before the stand powers the
-- receiver again: the real hw layer turns off only the receiver
put(PS .. "bd71827_ac/online", 0); put(PS .. "Wireless/online", 1)
api.hold("q"); api.release("q"); run_tasks()
eq(get(PS .. "Wireless/input_current_limit"), "0", "qi: receiver off")
eq(get(PS .. "bd71827_bat/charging"), "1", "qi: battery switch on")
put(PS .. "bd71827_bat/capacity", 40)
inst:onSuspend()
eq(get(PS .. "Wireless/input_current_limit"), "1", "qi suspend near resume: receiver on")
put(PS .. "Wireless/online", 0)   -- woke; the stand hasn't restarted yet
-- With no charger input the real battery switch reads 0. "00" also reads 0,
-- but any write by the plugin would replace it, so it shows "not touched".
put(PS .. "bd71827_bat/charging", "00")
inst:onResume(); run_tasks(); run_tasks()
eq(get(PS .. "Wireless/input_current_limit"), "0", "qi relatch: receiver off")
eq(get(PS .. "bd71827_bat/charging"), "00", "qi relatch: battery switch NOT touched")
put(PS .. "bd71827_bat/charging", 1)
put(PS .. "bd71827_ac/online", 1); put(PS .. "bd71827_bat/capacity", 85)

-- hold / release through the API
eq(api.hold("test"), true, "hold ok")
eq(get(PS .. "bd71827_bat/charging"), "1", "hold: on at once")
eq(api.check("x"), false, "check while held: not paused")
api.release("test"); run_tasks()
eq(get(PS .. "bd71827_bat/charging"), "0", "release: paused again on the next check")

-- full once from the menu
sub[5].callback()
eq(get(PS .. "bd71827_bat/charging"), "1", "full once: on")
put(PS .. "bd71827_bat/capacity", 100)
api.check("x")
eq(store.smartchargelimit.full_once, false, "full once cleared at 100")
eq(get(PS .. "bd71827_bat/charging"), "0", "after full once: paused")

-- turning it off from the menu switches charging on
sub[2].callback()
eq(store.smartchargelimit.enabled, false, "menu: off")
eq(get(PS .. "bd71827_bat/charging"), "1", "off: charging on")
sub[2].callback()
api.check("x"); eq(get(PS .. "bd71827_bat/charging"), "0", "on again: paused")

-- exit
inst2:onExit()
eq(get(PS .. "bd71827_bat/charging"), "1", "exit: charging on")
eq(get(PS .. "Wireless/input_current_limit"), "1", "exit: receiver on")
sf = io.open(W .. "/settings/smartcharge.state"); eq(sf, nil, "exit: state file gone"); if sf then sf:close() end

-- API is pcall-safe: a broken hw layer never raises
local saved = hw.battery_percent
hw.battery_percent = function() error("boom") end
local ok = pcall(api.check, "x"); eq(ok, true, "check never raises")
ok = pcall(api.status); eq(ok, true, "status never raises")
hw.battery_percent = saved
eq(pcall(api.hold, nil), true, "hold(nil) never raises")

for _, l in ipairs(logs) do if l:find("^ERR") then print("log: " .. l) end end
sh("rm -rf '" .. W .. "'")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
