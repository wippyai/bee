-- SPDX-License-Identifier: MIT
local test = require("test")
local json = require("json")
local spec_fixture = require("spec_fixture")
local spec = require("spec")
local profiles = require("profiles")
local types = require("types")
local profile_home = require("profile_home")
local bounds = require("bounds")
local preparation = require("preparation")
local HOME = "/placement/attempts/owned/home"
local IMAGE_ID = "sha256:" .. string.rep("e", 64)
local function admitted(): spec.Spec
    return {profile_ref = "bee.test:docker", profile_digest = string.rep("a", 64), image = "node@sha256:" .. string.rep("b", 64),
        interactive_route_ref = nil, user = "1000:1000", network = "bee-agents", limits = {memory = 2147483648, cpu = 200000, pids = 256}, mounts = {},
        attempt_id = "attempt-1"}
end
local function inspect(value: spec.Spec): {[string]: unknown}
    return {Id = string.rep("d", 64), Image = IMAGE_ID,
        Config = {Image = value.image, Env = {"HOME=/home/bee", "BEE_ATTEMPT_ID=" .. value.attempt_id}},
        Mounts = {{Type = "bind", Source = HOME, Destination = "/home/bee", RW = true}},
        State = {Status = "exited", ExitCode = 137}}
end
local function run()
    test.describe("Docker ownership evidence", function()
        test.it("requires attempt environment and the exact provider home mount without labels", function()
            local value = admitted()
            local raw = inspect(value)
            test.not_nil(spec.inspect(raw, value, HOME, IMAGE_ID))
            raw.Config = {Image = value.image, Env = {"BEE_ATTEMPT_ID=foreign"}}
            test.is_nil(spec.inspect(raw, value, HOME, IMAGE_ID))
            raw = inspect(value)
            raw.Mounts = {{Type = "bind", Source = "/foreign/home", Destination = "/home/bee", RW = true}}
            test.is_nil(spec.inspect(raw, value, HOME, IMAGE_ID))
        end)
        test.it("requires every mask the launch planned as a read-only bind over its folder", function()
            local value = admitted()
            local function planned(mounts: {{[string]: unknown}}): {[string]: unknown}
                local raw = inspect(value)
                local config = assert(bounds.object(raw.Config))
                local environment: {unknown} = {}
                for _, item in ipairs(assert(bounds.array(config.Env, 64))) do environment[#environment + 1] = item end
                environment[#environment + 1] = spec.MASKS .. '=["/workspace/.bee"]'
                config.Env = environment
                local listed: {unknown} = {}
                for _, item in ipairs(assert(bounds.array(raw.Mounts, 32))) do listed[#listed + 1] = item end
                for _, mount in ipairs(mounts) do listed[#listed + 1] = mount end
                raw.Mounts = listed
                return raw
            end
            local mask = {Type = "bind", Source = "/srv/attempt/mask", Destination = "/workspace/.bee", RW = false}
            local EMPTY = "/srv/attempt/mask"
            local function inspected(mounts: {{[string]: unknown}}): unknown return (spec.inspect(planned(mounts), value, HOME, IMAGE_ID, EMPTY)) end
            test.not_nil(inspected({mask}))
            test.is_nil((spec.inspect(planned({mask}), value, HOME, IMAGE_ID)), "a mask with no folder to compare")
            test.is_nil(inspected({}), "a dropped mask")
            for _, change in ipairs({{RW = true}, {Type = "volume"}, {Source = "/srv/project/.bee"}, {Source = "/srv/other/mask"},
                {Destination = "/workspace/other"}}) do
                local altered: {[string]: unknown} = {}
                for key, item in pairs(mask) do altered[key] = item end
                for key, item in pairs(change) do altered[key] = item end
                test.is_nil(inspected({altered}))
            end
            test.is_nil(inspected({mask, mask}))
        end)
        test.it("keys homes by saved identity, independent of launch and profile revisions", function()
            local name = profile_home.name("node", "workspace", "profile")
            test.eq(name, profile_home.name("node", "workspace", "profile"))
            test.is_true(name ~= profile_home.name("node", "workspace", "other"))
            test.is_true(name ~= profile_home.name("node", "other", "profile"))
            test.is_true(name ~= profile_home.name("other", "workspace", "profile"))
            test.is_true(name:match("^bee%-home%-[0-9a-f]+$") ~= nil)
        end)
        test.it("recognizes a named profile home by volume name, never its daemon path", function()
            local value = admitted()
            local raw = inspect(value)
            local name = "bee-home-" .. string.rep("a", 64)
            raw.Mounts = {{Type = "volume", Name = name, Source = "/var/lib/docker/volumes/private/_data", Destination = "/home/bee", RW = true}}
            test.not_nil(spec.inspect(raw, value, name, IMAGE_ID))
            raw.Mounts = {{Type = "volume", Name = "foreign", Destination = "/home/bee", RW = true}}
            test.is_nil(spec.inspect(raw, value, name, IMAGE_ID))
        end)
        test.it("renders a Docker delivery with the hook command inside the container, never the host path", function()
            local host = "/opt/node/bin/bee"
            local request = spec_fixture.spec({idempotency_key = "hook", owner_id = "bee.owner", action_id = "action-1", attempt_id = "attempt-1", binding_ref = "bee.drivers.claude.binding:binding",
                launch = {executable = "claude", argv = {}, environment = {}, readiness = "none"},
                configuration = {target = "bee.drivers.claude.binding:configure", request = {fixture = false, gateway = {endpoint = "172.18.0.1:4312", action_id = "action-1", tools = {}, hooks = {"SessionStart"},
                    token_environment = "BEE_GATEWAY_TOKEN", hook_token_environment = "BEE_HOOK_TOKEN", hook_command = host}}}})
            local function context(command: string?): {[string]: unknown}
                return {binding = spec.BINDING, kind = "docker", spec_json = "{}", home_directory = spec.HOME, hook_command = command,
                    capability = "contained_tree", exit_observation = "independent", stdin_close = true}
            end
            local placed = assert(preparation.render_input(request, spec.HOME, context(spec.HOOK_COMMAND)))
            test.eq(assert(placed.gateway).hook_command, spec.HOOK_COMMAND)
            test.eq(placed.home_directory, spec.HOME)
            test.is_true(placed.private_home)
            test.is_nil(preparation.render_input(request, spec.HOME, context(nil)))
            local native = assert(preparation.render_input(request, "/homes/one", nil))
            test.eq(assert(native.gateway).hook_command, host)
            test.eq(assert(request.configuration.request.gateway).hook_command, host)
            test.is_nil(request.configuration.request.home_directory)
        end)
        test.it("names the gateway host a container's hook command may post to", function()
            test.eq(spec.hook_gateway("172.18.0.1:4312"), "172.18.0.1")
            test.is_nil(spec.hook_gateway("gateway.local:4312"))
            test.is_nil(spec.hook_gateway("[fd00::1]:4312"))
        end)
        test.it("runs a host-user profile as the node's own uid and gid, never as root", function()
            test.eq(spec.container_user("host", 501, 20), "501:20")
            test.eq(spec.container_user("1000:1000", 501, 20), "1000:1000")
            local root, refused = spec.container_user("host", 0, 0)
            test.is_nil(root)
            test.is_true(tostring(refused):find("root", 1, true) ~= nil)
            local missing, unavailable = spec.container_user("host", nil, nil)
            test.is_nil(missing)
            test.is_true(tostring(unavailable):find("host user", 1, true) ~= nil)
        end)
        test.it("requires an immutable container ID and verifies actual image bytes", function()
            local value = admitted()
            local raw = inspect(value)
            raw.Id = "bee-current"
            test.is_nil(spec.inspect(raw, value, HOME, IMAGE_ID))
            raw = inspect(value)
            raw.Image = "sha256:" .. string.rep("f", 64)
            test.is_nil(spec.inspect(raw, value, HOME, IMAGE_ID))
            raw = inspect(value)
            raw.Config = {Image = "other:latest", Env = {"BEE_ATTEMPT_ID=" .. value.attempt_id}}
            test.is_nil(spec.inspect(raw, value, HOME, IMAGE_ID))
        end)
        test.it("rejects duplicate identity environment and malformed exit status", function()
            local value = admitted()
            local raw = inspect(value)
            raw.Config = {Image = value.image, Env = {"BEE_ATTEMPT_ID=" .. value.attempt_id, "BEE_ATTEMPT_ID=foreign"}}
            test.is_nil(spec.inspect(raw, value, HOME, IMAGE_ID))
            raw = inspect(value)
            local observed = assert(spec.inspect(raw, value, HOME, IMAGE_ID))
            test.eq(observed.observed_image_digest, IMAGE_ID)
            test.eq(observed.exit_code, 137)
            raw.State = {Status = "exited", ExitCode = "zero"}
            test.is_nil(spec.inspect(raw, value, HOME, IMAGE_ID))
        end)
        test.it("builds a Docker specification and restores it only for its own attempt", function()
            local profile: profiles.Resolved = {
                ref = "bee.test:docker",
                digest = string.rep("a", 64),
                profile = {
                    schema_revision = "bee.placement-profile@1",
                    placement_binding = spec.BINDING,
                    image_ref = "node@sha256:" .. string.rep("b", 64),
                    user = "1000:1000",
                    network = "bee-agents",
                    limits = {memory = 2147483648, cpu = 200000, pids = 256},
                    mounts = {},
                },
            }
            local request = spec_fixture.spec({
                idempotency_key = "key-1", owner_id = "bee.owner", owner_incarnation = 1,
                action_id = "action-1", attempt_id = "attempt-1",
                binding_ref = "bee.drivers.claude.binding:binding", policy_ref = "bee.host:launch_policy",
                profile_id = "session", binding_digest = string.rep("c", 64), profile_digest = string.rep("c", 64),
                placement_profile = profile,
                launch = {executable = "claude", argv = {}, environment = {}, readiness = "protocol:system.init", provider_home = {provider = "claude", private = true, files = {}}},
                resources = {}, environment = {}, environment_refs = {}, secrets = {},
                required_cleanup = "contained_tree", required_exit_observation = "independent",
                timeouts = {stop_grace_ms = 5000, drain_ms = 5000, retain_ms = 30000},
            })
            test.is_nil(spec.admit(profile, request))
            local built = assert(spec.build(profile, request, nil, nil))
            test.eq(built.image, profile.profile.image_ref)
            test.eq(built.user, "1000:1000")
            test.eq(built.attempt_id, "attempt-1")
            local encoded = assert(json.encode(built))
            local decoded = assert(spec.decode(encoded, "attempt-1"))
            test.eq(decoded.profile_ref, profile.ref)
            test.eq(decoded.limits.pids, 256)
            test.is_nil(spec.decode(encoded, "other"))
            test.is_nil(spec.decode("{not-json", "attempt-1"))
        end)
    end)
end
return test.run_cases(run)
