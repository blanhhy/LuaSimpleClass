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

local docBody = '---@param x number\n--- doc\nfoo'
local docs = {}
for _, doc in Lexer.leadingDocs(docBody, docBody:find('foo', 1, true)) do
    docs[#docs + 1] = doc.text
end
assert(#docs == 2 and docs[1] == '--- doc' and docs[2] == '---@param x number')

local fieldBody = '--- field\n    ---@field x number\n    --- method\n    foo'
local fieldDocs = {}
for _, doc in Lexer.leadingDocs(fieldBody, fieldBody:find('foo', 1, true)) do
    fieldDocs[#fieldDocs + 1] = doc
end
assert(#fieldDocs == 1)
assert(fieldDocs[1].text == '--- method')
assert(fieldDocs[1].indent == '    ')
assert(fieldBody:sub(fieldDocs[1].start, fieldDocs[1].finish) == '    --- method')

local mixedBody = '---@static\n-- description\nvalue = 1'
local mixedDocs = {}
for _, doc in Lexer.leadingDocs(mixedBody, mixedBody:find('value', 1, true)) do
    mixedDocs[#mixedDocs + 1] = doc.text
end
assert(#mixedDocs == 2 and mixedDocs[1] == '-- description' and mixedDocs[2] == '---@static')

local noDocs = 0
for _, _ in Lexer.leadingDocs('x\ny', 3) do
    noDocs = noDocs + 1
end
assert(noDocs == 0)

