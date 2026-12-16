#!/usr/bin/env luajit
--[[--
Test for Utils.withFullRerender (issues #126, #133).

The read-along bar reserves its height by changing the page margins while
the book is on screen.  With KOReader's partial renderings enabled, that
change puts the document into the degraded state where statistics stops
accounting pages for the rest of the session.  The helper disables partial
rendering around the change and restores it afterwards; this pins that
contract, including the cases where it must not touch the document.

Run from the repo root:
  luajit dev/test_full_rerender.lua
--]]

package.preload.logger = function()
    return { warn = function() end, dbg = function() end, err = function() end }
end

local here = (arg and arg[0] or ""):match("^(.*)/") or "."
local Utils = dofile(here .. "/../utils.lua")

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

--- Fake ReaderUI with a document that records the partial-render toggle.
local function makeUi(opts)
    opts = opts or {}
    local calls = {}
    local doc = {
        partial_enabled = opts.partial ~= false,
        isPartialRerenderingEnabled = function(self)
            table.insert(calls, "is")
            return self.partial_enabled
        end,
        enablePartialRerendering = function(self, enable)
            table.insert(calls, enable and "enable" or "disable")
            self.partial_enabled = enable
            return true
        end,
    }
    local ui = { document = doc, calls = calls }
    if opts.no_rolling ~= true then
        ui.rolling = { rendering_state = opts.rendering_state }
    end
    return ui
end

-- 1. Partial rendering on: disabled before the change, restored after.
do
    local ui = makeUi()
    local order = {}
    local ret, forced = Utils.withFullRerender(ui, function()
        table.insert(order, "apply")
        table.insert(order, ui.document.partial_enabled and "applied-partial" or "applied-full")
        return "ok"
    end)
    ok(ret == "ok", "closure return value passed through")
    ok(forced == true, "helper reports that it forced a full rerender")
    ok(order[2] == "applied-full", "change ran with partial rendering off")
    ok(ui.document.partial_enabled == true, "partial rendering restored afterwards")
    local seq = table.concat(ui.calls, ",")
    ok(seq == "is,disable,enable", "toggle sequence is is,disable,enable (" .. seq .. ")")
end

-- 2. Partial rendering already off: no toggling at all.
do
    local ui = makeUi{ partial = false }
    Utils.withFullRerender(ui, function() end)
    local seq = table.concat(ui.calls, ",")
    ok(seq == "is", "no disable/enable when already off (" .. seq .. ")")
end

-- 3. Inside ReaderRolling's rerendering automation: hands off.
do
    local ui = makeUi{ rendering_state = 2 }
    Utils.withFullRerender(ui, function() end)
    ok(#ui.calls == 0, "no toggling during a rerendering automation")
end

-- 4. No rolling module (paged documents): hands off.
do
    local ui = makeUi{ no_rolling = true }
    Utils.withFullRerender(ui, function() end)
    ok(#ui.calls == 0, "no toggling without a rolling module")
end

-- 5. A raising closure still restores partial rendering.
do
    local ui = makeUi()
    local okc, ret = pcall(function()
        return Utils.withFullRerender(ui, function() error("boom") end)
    end)
    ok(okc, "helper does not propagate the closure error")
    ok(ret == false, "failed change reports false")
    ok(ui.document.partial_enabled == true, "partial rendering restored after an error")
end

-- 6. Missing document is a no-op, and the closure still runs.
do
    local ran = false
    local ret = Utils.withFullRerender({}, function() ran = true; return 7 end)
    ok(ran and ret == 7, "closure runs without a document")
end

-- 7. A missing closure is refused; a missing ui still runs it (paged
--    documents have no rolling module, and some callers pass a bare table).
do
    ok(Utils.withFullRerender({}, nil) == false, "nil closure refused")
    ok(Utils.withFullRerender(nil, function() end) == nil, "nil ui runs the closure")
end

print()
if #failures == 0 then
    print(string.format("PASS - %d checks", checks))
    os.exit(0)
end
print(string.format("FAILED - %d of %d checks", #failures, checks))
for _, n in ipairs(failures) do print("  - " .. n) end
os.exit(1)
