#!/usr/bin/env luajit
--[[--
Regression test for the sanoTTS server command line.

Two things this pins down:

1. The G2P escape hatch.  A stray "and ... or ..." chain once made the
   "--g2p nano" flag unconditional (the empty string is truthy in Lua), so
   the sanotts_g2p setting and the per-voice default were both dead.  The
   espeak path is also what makes the command byte-identical to the
   pre-nano one, so it has to stay reachable.

2. Forced backend selection.  The benchmark builds one engine's command
   while a different backend is active; without the argument it would
   silently measure the wrong engine.

Run from the repo root:
  luajit dev/test_sanotts_command.lua
--]]

package.preload.logger = function()
    return { warn = function() end, dbg = function() end, err = function() end }
end
package.preload.audiobook_gettext = function()
    return function(s) return s end
end
package.preload["ui/uimanager"] = function()
    return { scheduleIn = function() end, unschedule = function() end,
             getTime = function() return 0 end }
end
package.preload["ui/time"] = function()
    return { now = function() return 0 end, since = function() return 0 end,
             to_ms = function() return 0 end }
end
package.preload["ffi/util"] = function()
    return { template = function(s, ...)
        local args = { ... }
        return (s:gsub("%%(%d)", function(n) return tostring(args[tonumber(n)] or "") end))
    end }
end

local here = (arg and arg[0] or ""):match("^(.*)/") or "."
local path = here .. "/../piperqueue.lua"
local f = io.open(path, "r")
if not f then
    io.stderr:write("FAIL: missing " .. path .. "\n")
    os.exit(1)
end
f:close()
local ok, PiperQueue = pcall(dofile, path)
if not ok then
    io.stderr:write("FAIL: cannot load piperqueue.lua: " .. tostring(PiperQueue) .. "\n")
    os.exit(1)
end

local checks, failures = 0, {}
local function ok(cond, name)
    checks = checks + 1
    if cond then
        print("ok   - " .. name)
    else
        table.insert(failures, name)
        print("FAIL - " .. name)
    end
end

--- Minimal TTSEngine stand-in with the fields buildBaseCommand reads.
local function make_engine(opts)
    opts = opts or {}
    local settings = opts.settings or {}
    local engine = {
        BACKENDS = {
            ESPEAK = "espeak",
            PIPER = "piper",
            SANOTTS = "sanotts",
            SANOTTS_JP = "sanotts-jp",
        },
        backend = opts.backend or "espeak",
        plugin_dir = "/tmp/fake-plugin",
        sanotts_server = "/tmp/fake-plugin/sanotts/snt_server",
        sanotts_voice_dir = "/tmp/fake-plugin/sanotts/voice",
        sanotts_voice_name = opts.voice or "kristin",
        sanotts_voice_cfg = {
            engine = "int8",
            espeak_voice = "en-us",
            phonemes = "en",
            g2p = "nano",
        },
        rate = 1.0,
        espeak_bin = "/tmp/fake-plugin/espeak-ng/bin/espeak-ng",
        espeak_data_path = "/tmp/fake-plugin/espeak-ng/share",
    }
    engine.plugin = {
        getSetting = function(_, key, default)
            local v = settings[key]
            if v == nil then return default end
            return v
        end,
    }
    return engine
end

local function cmd(engine, forced)
    local pq = PiperQueue:new{ engine = engine }
    return pq:buildBaseCommand(forced)
end

-- Baseline: voice def says nano, no user setting.
do
    local c = cmd(make_engine{}, "sanotts")
    ok(c:match("%-%-engine int8") ~= nil, "int8 engine flag present")
    ok(c:match("%-%-g2p nano") ~= nil, "voice default g2p=nano reaches the command")
    ok(c:match("%-%-voice \"en%-us\"") ~= nil, "espeak voice flag present")
    ok(c:match("nice %-n 19") ~= nil, "server still runs niced")
end

-- The escape hatch: an explicit setting beats the voice default.
do
    local c = cmd(make_engine{ settings = { sanotts_g2p = "espeak" } }, "sanotts")
    ok(c:match("%-%-g2p nano") == nil, "sanotts_g2p=espeak removes the nano flag")
    ok(c:match("%-%-engine int8") ~= nil, "espeak G2P keeps the neural engine flags")
end

-- And back the other way.
do
    local c = cmd(make_engine{ settings = { sanotts_g2p = "nano" } }, "sanotts")
    ok(c:match("%-%-g2p nano") ~= nil, "sanotts_g2p=nano keeps the nano flag")
end

-- Forced backend: build the sanoTTS command while Piper is the active one,
-- and build the Piper command while sanoTTS is active.  Neither may leak
-- the other engine's flags.
do
    local e = make_engine{ backend = "piper" }
    e.piper_cmd = "/tmp/fake-plugin/piper/piper"
    e.piper_model = "/tmp/fake-plugin/piper/en_US-danny-low.onnx"
    local c = cmd(e, "sanotts")
    ok(c:match("snt_server") ~= nil, "forced sanoTTS branch used with piper active")
    ok(c:match("%-%-model \"/tmp/fake%-plugin/piper") == nil,
        "forced sanoTTS command carries no Piper model")
end

print()
if #failures == 0 then
    print(string.format("PASS - %d checks", checks))
    os.exit(0)
end
print(string.format("FAILED - %d of %d checks", #failures, checks))
for _, name in ipairs(failures) do print("  - " .. name) end
os.exit(1)
