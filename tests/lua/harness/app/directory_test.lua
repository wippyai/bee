local test = require("test")
local channel = require("channel")
local time = require("time")
local directory = require("directory")
return test.run_cases(function()
    test.describe("Agent directory reads", function()
        test.it("starts independent reads before any of them completes", function()
            local started = channel.new(3)
            local release = channel.new(3)
            local finished = channel.new(1)
            local function begin(name: string)
                started:send(name)
                release:receive()
            end
            coroutine.spawn(function()
                local rows, names, err = directory.load({
                    directory = function() begin("sessions"); return {}, nil end,
                    peers = function() begin("peers"); return {ok = true, value = {items = {}}}, nil end,
                    workspace = function() begin("workspace"); return {label = "Home", folder = "/"} end,
                }, "home", nil, false)
                finished:send({count = #rows, label = names.home.label, error = err})
            end)
            local seen = {}
            local deadline = time.after("1s")
            for _ = 1, 3 do
                local event = channel.select({started:case_receive(), deadline:case_receive()})
                test.is_true(event.channel == started, "directory serialized independent reads")
                seen[event.value] = true
            end
            test.is_true(seen.sessions and seen.peers and seen.workspace)
            for _ = 1, 3 do release:send(true) end
            local result = finished:receive()
            test.eq(result.count, 0)
            test.eq(result.label, "Home")
            test.is_true(result.error == nil)
        end)
        test.it("reads every peer's sessions before any of them completes", function()
            local started = channel.new(2)
            local release = channel.new(2)
            local finished = channel.new(1)
            local function snapshot(session: string): any
                return {session = session, lifecycle = "active", execution = {evidence_at = "2026-01-01T00:00:00Z"}}
            end
            coroutine.spawn(function()
                local rows = directory.load({
                    directory = function(node: string?)
                        if node == nil then return {}, nil end
                        started:send(node)
                        release:receive()
                        return {snapshot("bs:" .. node .. ":ws:s")}, nil
                    end,
                    peers = function() return {ok = true, value = {items = {{node = "n1", scope = "open"}, {node = "n2", scope = "list"}}}}, nil end,
                    workspace = function() return {label = "Home", folder = "/"} end,
                }, "home", nil, false)
                finished:send(rows)
            end)
            local deadline = time.after("1s")
            for _ = 1, 2 do
                local event = channel.select({started:case_receive(), deadline:case_receive()})
                test.is_true(event.channel == started, "peer reads ran one after another")
            end
            for _ = 1, 2 do release:send(true) end
            local rows = finished:receive()
            test.eq(#rows, 2)
            test.eq(rows[1].node, "n1")
            test.eq(rows[1].peer_scope, "open")
            test.eq(rows[2].node, "n2")
        end)
        test.it("delivers this bee's rows while the peer bees are still being found", function()
            local local_ready = channel.new(1)
            local release = channel.new(1)
            local finished = channel.new(1)
            local function snapshot(session: string): any
                return {session = session, lifecycle = "active", execution = {evidence_at = "2026-01-01T00:00:00Z"}}
            end
            coroutine.spawn(function()
                local rows = directory.load({
                    directory = function(node: string?)
                        if node == nil then return {snapshot("bs:n0:home:s")}, nil end
                        return {snapshot("bs:n1:ws:s")}, nil
                    end,
                    peers = function()
                        release:receive()
                        return {ok = true, value = {items = {{node = "n1", scope = "open"}}}}, nil
                    end,
                    workspace = function() return {label = "Home", folder = "/"} end,
                }, "home", nil, false, function(rows: any, names: any)
                    local_ready:send({count = #rows, label = names.home.label})
                end)
                finished:send(#rows)
            end)
            local early = local_ready:receive()
            test.eq(early.count, 1)
            test.eq(early.label, "Home")
            release:send(true)
            test.eq(finished:receive(), 2)
        end)
        test.it("delivers this bee's rows even when the peer bees were found first", function()
            local seen = channel.new(4)
            local function snapshot(session: string): any
                return {session = session, lifecycle = "active", execution = {evidence_at = "2026-01-01T00:00:00Z"}}
            end
            local rows = directory.load({
                directory = function(node: string?)
                    if node == nil then return {snapshot("bs:n0:home:s")}, nil end
                    return {snapshot("bs:n1:ws:s")}, nil
                end,
                peers = function() return {ok = true, value = {items = {{node = "n1", scope = "open"}}}}, nil end,
                workspace = function() return {label = "Home", folder = "/"} end,
            }, "home", nil, false, function(early: any) seen:send(#early) end)
            test.eq(#rows, 2)
            test.eq(seen:receive(), 1)
        end)
        test.it("delivers each peer bee's rows as they arrive while a slower peer is still read", function()
            local seen = channel.new(4)
            local release = channel.new(1)
            local finished = channel.new(1)
            local function snapshot(session: string): any
                return {session = session, lifecycle = "active", execution = {evidence_at = "2026-01-01T00:00:00Z"}}
            end
            coroutine.spawn(function()
                local rows = directory.load({
                    directory = function(node: string?)
                        if node == "slow" then release:receive() end
                        return {snapshot("bs:" .. tostring(node or "n0") .. ":ws:s")}, nil
                    end,
                    peers = function() return {ok = true, value = {items = {{node = "fast", scope = "open"}, {node = "slow", scope = "list"}}}}, nil end,
                    workspace = function() return {label = "Home", folder = "/"} end,
                }, "home", nil, false, function(early: any) seen:send(#early) end)
                finished:send(#rows)
            end)
            test.eq(seen:receive(), 1)
            test.eq(seen:receive(), 2)
            release:send(true)
            test.eq(finished:receive(), 3)
        end)
    end)
end)
