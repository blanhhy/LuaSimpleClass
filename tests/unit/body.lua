local P = require 'luals.plugin'

local function summary(body)
    local out = {}
    for i, e in ipairs((P.pl_bodyReturns(body))) do
        local vals = {}
        for j, t in ipairs(e) do vals[j] = t.value end
        out[i] = table.concat(vals, ' ')
    end
    return table.concat(out, ' | ')
end

assert(summary('if false then return "x" end') == 'string')
assert(summary('local f = function() return 1 end return 2') == '2')
assert(summary('for i = 1, 10 do if i == 5 then do return self.probe_do end end end return self.ok')
    == 'self . probe_do | self . ok')
assert(summary('return a\nb = 1') == 'a')
assert(summary('local s = [[ return 1 ]] return 2') == '2')
assert(summary('-- return 1\nreturn 2') == '2')
assert(summary('repeat return 1 until x') == '1')
assert(summary('return 1; x = 2') == '1')

local continued = P.pl_bodyReturns('return a +\n b')
assert(#continued == 1 and #continued[1] == 0)

local function unsafe(body)
    local set = P.pl_bodyUnsafeNames(P.pl_tokenizeBody(body))
    local keys = {}
    for k in pairs(set) do keys[#keys + 1] = k end
    table.sort(keys)
    return table.concat(keys, ',')
end

assert(unsafe('local a, b = 1') == 'a,b')
assert(unsafe('x = 1') == 'x')
assert(unsafe('t.f = 1') == '')
assert(unsafe('if a == b then end') == '')
assert(unsafe('for i, v in pairs(t) do end') == 'i,v')
assert(unsafe('for k = 1, 2 do end') == 'k')
assert(unsafe('local function g() end') == 'g')

local tokens = P.pl_tokenizeBody('if a then if b then x() end end')
assert(P.pl_findBlockEnd(tokens, 1) == 11)
assert(P.pl_findBlockEnd(P.pl_tokenizeBody('repeat x until y'), 1) == 3)
assert(P.pl_findBlockEnd(P.pl_tokenizeBody('x = 1'), 1) == nil)
