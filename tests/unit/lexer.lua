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

local src = '--x\n"a" [[b]] c'
local nextPos, kind, finish = Lexer.step(src, 1)
assert(nextPos == 4 and kind == 'comment' and finish == 3)
nextPos, kind, finish = Lexer.step(src, 5)
assert(nextPos == 8 and kind == 'short' and finish == 7)
nextPos, kind, finish = Lexer.step(src, 9)
assert(nextPos == 14 and kind == 'long' and finish == 13)
nextPos, kind, finish = Lexer.step('`a`x', 1, true)
assert(nextPos == 4 and kind == 'backtick' and finish == 3)
nextPos, kind, finish = Lexer.step('`a`x', 1, false)
assert(nextPos == 2 and kind == 'code' and finish == 1)

assert(Lexer.nextCode(src, 1, #src) == 4)
assert(src:sub(4, 4) == '\n')
assert(Lexer.nextCode(src, 5, #src) == 8)
assert(Lexer.nextCode(src, 9, #src) == 14)
assert(Lexer.nextCode(src, 15, #src) == 15)
assert(Lexer.nextCode(src, 16, #src) == nil)
