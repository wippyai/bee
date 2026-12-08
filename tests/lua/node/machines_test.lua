-- MIT. Machine names come from the cluster's gossip: one name per machine, the
-- same on every node, and a name two machines claim is told apart by machine id.
local test = require("test")
local machines = require("machines")

local function member(id: string, machine: string?, name: string?): machines.Member
    local meta: {[string]: string} = {}
    if machine then meta[machines.ID] = machine; meta[machines.NAME] = name or "" end
    return {id = id, meta = meta}
end

local function client(id: string, machine: string, name: string): machines.Member
    return {id = id, meta = {[machines.ID] = machine, [machines.NAME] = name, [machines.ROLE] = machines.CLIENT}}
end

local function define_tests()
    test.describe("machine names", function()
        test.it("names every node by the machine it runs on", function()
            local shown = machines.resolve({member("n1", "m1", "laptop"), member("n2", "m1", "laptop"), member("n3", "m2", "studio")})
            test.eq(shown.n1, "laptop")
            test.eq(shown.n2, "laptop")
            test.eq(shown.n3, "studio")
        end)

        test.it("leaves out a node that advertises no machine", function()
            local shown = machines.resolve({member("n1", nil, nil), member("n2", "m1", "laptop")})
            test.is_nil(shown.n1)
            test.eq(shown.n2, "laptop")
        end)

        test.it("tells two machines with one name apart by machine id, whatever order the nodes arrive in", function()
            local one = machines.resolve({member("n1", "m2", "Work"), member("n2", "m1", "work")})
            local other = machines.resolve({member("n2", "m1", "work"), member("n1", "m2", "Work")})
            test.eq(one.n2, "work")
            test.eq(one.n1, "Work-2")
            test.eq(other.n1, one.n1)
            test.eq(other.n2, one.n2)
        end)

        test.it("leaves a display client out of the machines, so a name resolves to one node", function()
            local shown = machines.resolve({member("n1", "m1", "laptop"), client("c1", "m1", "laptop"), member("n2", "m2", "studio")})
            test.eq(shown.n1, "laptop")
            test.is_nil(shown.c1)
            local reversed = machines.resolve({client("c1", "m1", "laptop"), member("n1", "m1", "laptop")})
            test.eq(reversed.n1, "laptop")
            test.is_nil(reversed.c1)
        end)

        test.it("does not name a machine only a display client runs on", function()
            local names = machines.others({member("n1", "m1", "laptop"), client("c1", "m2", "studio")}, "m1")
            test.eq(#names, 0)
        end)

        test.it("lists the bees of the cluster without its display clients", function()
            local ids = machines.bees({member("n1", "m1", "laptop"), client("c1", "m1", "laptop"), member("n2", nil, nil)})
            test.eq(table.concat(ids, ","), "n1,n2")
        end)

        test.it("lists the other machines' bees by name, sorted, without clients", function()
            local names = machines.peers({member("n1", "m1", "laptop"), member("n2", "m2", "Studio"), client("c1", "m3", "ghost"), member("n3", "m4", "attic")}, "n1")
            test.eq(table.concat(names, ","), "attic,Studio")
        end)

        test.it("lists the names of the other machines", function()
            local names = machines.others({member("n1", "m1", "laptop"), member("n2", "m2", "studio"), member("n3", "m2", "studio")}, "m1")
            test.eq(table.concat(names, ","), "studio")
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}
