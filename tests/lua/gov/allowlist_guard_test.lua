-- MIT. Every platform meta.type the authoring guide and docs tell an agent to
-- ship is one the matching host ceiling admits.
local test = require("test")
local registry = require("registry")
local bounds = require("bounds")
local corpus = require("corpus")
local resources = require("resources")
local incoming = require("incoming")
local guide = require("guide")

local function ceiling(name: string): {[string]: boolean}
    local entry = assert(registry.get("bee.gov:activation_profiles"))
    local rule = assert(bounds.object(assert(bounds.object(entry.data))[name]))
    local admitted: {[string]: boolean} = {}
    for _, value in ipairs(assert(bounds.array(rule.types, 64))) do admitted[tostring(value)] = true end
    return admitted
end

local function documented(id: string): {string}
    local volume = assert(corpus.open(assert(resources.corpus())))
    local text = assert(volume:readfile(corpus.path(id)))
    local found: {string} = {}
    for _, pattern in ipairs({'meta%.type: ([%w_.]+)', '"type": "([%w_.]+)"', 'type: ([%w_.]+)'}) do
        for name in text:gmatch(pattern) do
            if incoming.platform_type(name) then found[#found + 1] = name end
        end
    end
    return found
end

local function define_tests()
    test.describe("platform type allow-lists", function()
        test.it("admits every type the driver authoring guide ships", function()
            local admitted = ceiling("workspace_drivers")
            local named = documented("docs/add_driver")
            test.is_true(#named > 0)
            for _, name in ipairs(named) do test.is_true(admitted[name] == true, name) end
        end)
        test.it("admits every type the application guide and docs ship, in workspace and Hub applications", function()
            local named = documented("docs/session_traits")
            for _, name in ipairs(documented("docs/storage")) do named[#named + 1] = name end
            for _, example in ipairs({guide.example(), guide.database_example(), guide.test_example()}) do
                for _, entry in ipairs(example) do
                    local meta = bounds.object(entry.meta)
                    local name = meta and bounds.id(meta.type) or nil
                    if name and incoming.platform_type(name) then named[#named + 1] = name end
                end
            end
            for _, rule in ipairs({"workspace_applications", "packages"}) do
                local admitted = ceiling(rule)
                for _, name in ipairs(named) do test.is_true(admitted[name] == true, rule .. ": " .. name) end
            end
        end)
    end)
end

return test.run_cases(define_tests)
