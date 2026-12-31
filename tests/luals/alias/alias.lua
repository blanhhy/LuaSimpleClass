local sc = require "simpleclass"
local exported = sc.alias

class "AliasTypeCheck_73a1" {
    ---@param value string
    ---@return string
    echo = function(self, value)
        return value
    end;
    exported.shortEcho:echo(),
}

local instance = AliasTypeCheck_73a1:new()
local text = instance:shortEcho("ok")
---@type string
local valid = text

local invalid = instance:shortEcho(123) -- expect: param-type-mismatch

class "AliasStaticTypeCheck_73a1" {
    ---@static
    ---@param left integer
    ---@param right integer
    ---@return integer
    add = function(left, right)
        return left + right
    end;
    exported.addAlias.add,
}

local sum = AliasStaticTypeCheck_73a1.addAlias(7, 5)
---@type integer
local validSum = sum

local invalidSum = AliasStaticTypeCheck_73a1.addAlias("7", 5) -- expect: param-type-mismatch

class "AliasMissingTarget_73a1" {
    exported.missing:doesNotExist(), -- 不存在的方法，会报诊断 -- expect: undefined-field
}
