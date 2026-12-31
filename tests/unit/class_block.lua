local P = require 'luals.plugin'

local name, parent, impls = P.parseClassBlock('class "Child" : extends "Base" : implements(I1, I2) {\n  x = 1\n}', 1)
assert(name == 'Child' and parent == 'Base' and table.concat(impls, ',') == 'I1,I2')

name, parent = P.parseClassBlock('class "C" : Base { x = 1 }', 1)
assert(name == 'C' and parent == 'Base')

name, parent = P.parseClassBlock('class "A" --[[x]] : extends "B" {}', 1)
assert(name == 'A' and parent == 'B')

assert(P.parseClassBlock('class Foo {}', 1) == nil)

assert(P.findBraceEnd('{ a = "}" }', 1) == 11)
assert(P.findBraceEnd('{ s = [[}]] }', 1) == 13)
assert(P.findBraceEnd('{ -- }\n }', 1) == 9)
assert(P.findBraceEnd('{ a', 1) == nil)

assert(P.findFieldEnd('a = {1, 2}, b', 1) == 11)
assert(P.findFieldEnd('t = {\n a = 1\n}; c', 1) == 15)

assert(P.findMatchingParen('(a, ")") b', 1) == 8)
assert(P.findMatchingParen('(-- )\n)', 1) == 7)
assert(P.findMatchingParen('(a', 1) == nil)
