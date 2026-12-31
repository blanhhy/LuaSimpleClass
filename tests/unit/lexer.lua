local P = require 'luals.plugin'

local function texts(tokens)
    local out = {}
    for i, t in ipairs(tokens) do out[i] = t.kind .. ':' .. t.value end
    return table.concat(out, ' ')
end

assert(P.skipShortString('"ab"', 1) == 5)
assert(P.skipShortString([['a\'b']], 1) == 7)
assert(P.skipShortString('"x}\\"y"', 1) == 8)

assert(P.skipLongBracket('[[abc]]', 1) == 8)
assert(P.skipLongBracket('[==[x]]y]==]', 1) == 13)
assert(P.skipLongBracket('[x', 1) == nil)

assert(P.skipComment('-- hi\nx', 1) == 6)
assert(P.skipComment('--[[ a ]] x', 1) == 10)

assert(texts(P.pl_tokenizeBody('local s = "a" -- c\n x [[a\nb]] 0x1Fp+2 1.5e3 .5'))
    == 'word:local word:s symbol:= string:string word:x string:string number:0x1Fp+2 number:1.5e3 number:.5')

local lines = P.pl_tokenizeBody('[[a\nb]] x')
assert(lines[1].kind == 'string' and lines[1].line == 1)
assert(lines[2].value == 'x' and lines[2].line == 2)
