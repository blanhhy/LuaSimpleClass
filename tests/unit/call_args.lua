local P = require 'luals.plugin'
local Body = P.body
local Lexer = P.lexer

local function trimmed(list)
    local out = {}
    for i, a in ipairs(list) do out[i] = a:match('^%s*(.-)%s*$') end
    return table.concat(out, '|')
end

assert(trimmed(Body.splitCallArgs('f(a, g(1, 2), "x,y")', 3, 19)) == 'a|g(1, 2)|"x,y"')

assert(Lexer.isCodePosition('super()', 1))
assert(not Lexer.isCodePosition('-- super()', 4))
assert(not Lexer.isCodePosition('x = "super()"', 6))

local calls = Body.collectSuperCalls('super(Child, self):init(1, 2)', 'init')
assert(#calls == 1 and trimmed(calls[1]) == '1|2')
calls = Body.collectSuperCalls('Parent.init(self, 3, 4)', 'init')
assert(#calls == 1 and trimmed(calls[1]) == '3|4')
calls = Body.collectSuperCalls('Base:init(5)', 'init')
assert(#calls == 1 and trimmed(calls[1]) == '5')
assert(#Body.collectSuperCalls('local s = "super(C, self):init(9)"', 'init') == 0)
assert(#Body.collectSuperCalls('-- super(C, self):init(9)', 'init') == 0)
assert(#Body.collectSuperCalls('mysuper(C, self):init(9)', 'init') == 0)
assert(#Body.collectSuperCalls('obj.super(C, self):init(9)', 'init') == 0)

calls = Body.collectConstructorSuperCalls('super()(7, 8)')
assert(#calls == 1 and trimmed(calls[1]) == '7|8')
assert(#Body.collectConstructorSuperCalls('-- super()(7)') == 0)
assert(#Body.collectConstructorSuperCalls('local s = "super()(7)"') == 0)
assert(#Body.collectConstructorSuperCalls('mysuper()(7)') == 0)
assert(#Body.collectConstructorSuperCalls('obj.super()(7)') == 0)
calls = Body.collectConstructorSuperCalls('super()(9)')
assert(#calls == 1 and trimmed(calls[1]) == '9')
