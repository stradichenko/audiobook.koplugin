--[[--
Second-core control for the Chotu-TTS runtime.

The stock Kobo kernel leaves CPU1 offline. With it online, chotu_server runs
the predictor and the vocoder as a pipeline across two cores, which measured
0.192 RTF against 0.254 on one core. The cost is battery, so this is a setting
that defaults off, and it is only engaged for the Chotu backend.

The module keeps two pieces of state: whether it turned the core on, and
whether it was already on before. It never takes a core offline that it did
not bring online.

@module chotucpu
--]]

local ChotuCpu = {}

local ONLINE_PATH = "/sys/devices/system/cpu/cpu1/online"
local _engaged = false

-- True when the kernel exposes the online switch for CPU1. File existence is
-- the test; writing is attempted only from acquire().
function ChotuCpu.canToggle()
    local f = io.open(ONLINE_PATH, "r")
    if not f then return false end
    f:close()
    return true
end

function ChotuCpu.isOnline()
    local f = io.open(ONLINE_PATH, "r")
    if not f then return false end
    local v = f:read("*l")
    f:close()
    return v == "1"
end

local function write_state(online)
    local f = io.open(ONLINE_PATH, "w")
    if not f then return false end
    local ok = f:write(online and "1\n" or "0\n")
    f:close()
    return ok ~= nil
end

-- Brings CPU1 online if the setting asks for it and the core is currently
-- offline. Returns true when the module is now responsible for the core.
function ChotuCpu.acquire(enabled)
    if not enabled or _engaged then return _engaged end
    if not ChotuCpu.canToggle() or ChotuCpu.isOnline() then return false end
    if not write_state(true) then return false end
    _engaged = true
    return true
end

-- Restores the core only when acquire() brought it online.
function ChotuCpu.release()
    if not _engaged then return end
    _engaged = false
    if ChotuCpu.canToggle() then write_state(false) end
end

-- Exposed for tests and for the menu label.
function ChotuCpu.isEngaged()
    return _engaged
end

return ChotuCpu
