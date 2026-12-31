local P = require 'luals.plugin'
local Lexer = P.lexer
local Body = P.body

local function texts(tokens)
    local out = {}
    for i, t in ipairs(tokens) do out[i] = t.kind .. ':' .. t.value end
    return table.concat(out, ' ')
end

assert(Lexer.skipShortString('"ab"', 1) == 5)
assert(Lexer.skipShortString([['a\'b']], 1) == 7)
assert(Lexer.skipShortString('"x}\\"y"', 1) == 8)

assert(Lexer.skipLongBracket('[[abc]]', 1) == 8)
assert(Lexer.skipLongBracket('[==[x]]y]==]', 1) == 13)
assert(Lexer.skipLongBracket('[x', 1) == nil)

assert(Lexer.skipComment('-- hi\nx', 1) == 6)
assert(Lexer.skipComment('--[[ a ]] x', 1) == 10)
assert(Lexer.skipBacktick('`a`x', 1) == 4)

local tokens = Body.tokenize('local s = "a" -- c\n x [[a\nb]] 0x1Fp+2 1.5e3 .5')
assert(texts(tokens)
    == 'word:local word:s symbol:= string:string word:x string:string number:0x1Fp+2 number:1.5e3 number:.5')
assert(tokens[1].start == 1 and tokens[1].finish == 5)
assert(tokens[4].start == 11 and tokens[4].finish == 13)

local lines = Body.tokenize('[[a\nb]] x')
assert(lines[1].kind == 'string' and lines[1].line == 1)
assert(lines[2].value == 'x' and lines[2].line == 2)

local events = {}
Lexer.walk('--x\n"a" [[b]] c', 1, 99, {
    onCode = function(_, i, c)
        if c == '"' or c == '[' then error('string treated as code') end
        if i == 1 then error('comment treated as code') end
        if c == 'c' then return false end
    end,
    onShortString = function(_, s, f) events[#events + 1] = ('short:%d-%d'):format(s, f) end,
    onLongString = function(_, s, f) events[#events + 1] = ('long:%d-%d'):format(s, f) end,
    onComment = function(_, s, f) events[#events + 1] = ('comment:%d-%d'):format(s, f) end,
})
assert(table.concat(events, ',') == 'comment:1-3,short:5-7,long:9-13')
