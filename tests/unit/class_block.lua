local P = require 'luals.plugin'
local Syntax = P.syntax
local Lexer = P.lexer

local block = Syntax.parseClassBlock('class "Child" : extends "Base" : implements(I1, I2) {\n  x = 1\n}', 1)
assert(block and block.className == 'Child' and block.parentName == 'Base')
assert(table.concat(block.implementsList, ',') == 'I1,I2')
assert(block.startPos == 1 and block.body:match('^%s*x = 1%s*$'))

block = Syntax.parseClassBlock('class "C" : Base { x = 1 }', 1)
assert(block and block.className == 'C' and block.parentName == 'Base')

block = Syntax.parseClassBlock('class "A" --[[x]] : extends "B" {}', 1)
assert(block and block.className == 'A' and block.parentName == 'B')

assert(Syntax.parseClassBlock('class Foo {}', 1) == nil)

local iface = Syntax.parseInterfaceBlock('interface "I" : extends(Base) { "run", "idle" }', 1)
assert(iface and iface.name == 'I' and iface.extends[1] == 'Base')
assert(table.concat(iface.fields, ',') == 'run,idle')
assert(Syntax.parseInterfaceBlock('interface Foo {}', 1) == nil)

assert(Lexer.findBraceEnd('{ a = "}" }', 1) == 11)
assert(Lexer.findBraceEnd('{ s = [[}]] }', 1) == 13)
assert(Lexer.findBraceEnd('{ -- }\n }', 1) == 9)
assert(Lexer.findBraceEnd('{ a', 1) == nil)

assert(Lexer.findFieldEnd('a = {1, 2}, b', 1) == 11)
assert(Lexer.findFieldEnd('t = {\n a = 1\n}; c', 1) == 15)

assert(Lexer.findMatchingParen('(a, ")") b', 1) == 8)
assert(Lexer.findMatchingParen('(-- )\n)', 1) == 7)
assert(Lexer.findMatchingParen('(a', 1) == nil)
