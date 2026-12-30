-- Bare ---@generic annotations in a class body upgrade the generated
-- @class declaration: generic fields accept the declared type parameters.

require "simpleclass"

class "GenericBox_gen" {
    ---@generic T
    ---@field value T
}

---@param x integer
local function wantInt(x) end
---@param x string
local function wantStr(x) end

---@type GenericBox_gen<integer>
local intBox
wantInt(intBox.value)
wantStr(intBox.value) -- expect: 19:param-type-mismatch

---@type GenericBox_gen<string>
local strBox
wantStr(strBox.value)
wantInt(strBox.value) -- expect: 24:param-type-mismatch

class "GenericPair_gen" {
    ---@generic K, V
    ---@field key K
    ---@field value V
}

---@type GenericPair_gen<string, integer>
local pair
wantStr(pair.key)
wantInt(pair.value)
wantInt(pair.key) -- expect: 36:param-type-mismatch
wantStr(pair.value) -- expect: 37:param-type-mismatch

class "GenericMulti_gen" {
    ---@generic A
    ---@generic B: object
    ---@field first A
    ---@field second B
}

---@type GenericMulti_gen<number, string>
local multi
wantInt(multi.first)
wantStr(multi.second)
wantStr(multi.first) -- expect: 50:param-type-mismatch
wantInt(multi.second) -- expect: 51:param-type-mismatch

-- Constructor generics infer the generic result type.
class "GenericCtor_gen" {
    ---@generic T
    ---@field value T

    ---@generic T
    ---@param value T
    new = function(cls, value)
        return cls.__proto
    end;
}

local inferredInt = GenericCtor_gen:new(42)
wantInt(inferredInt.value)
wantStr(inferredInt.value) -- expect: 67:param-type-mismatch
local inferredStr = GenericCtor_gen:new("hi")
wantStr(inferredStr.value)
wantInt(inferredStr.value) -- expect: 70:param-type-mismatch

-- Extra constructor generics are allowed as long as all class generics appear.
class "GenericDict_gen" {
    ---@generic K, V
    ---@field v1 K
    ---@field v2 V

    ---@generic K, V
    ---@generic Unrelated
    ---@param k K
    ---@param v V
    __init = function(self, k, v)
        self.v1 = k
        self.v2 = v
    end;
}

local dict = GenericDict_gen:new("key", 1)
wantStr(dict.v1)
wantInt(dict.v2)
wantInt(dict.v1) -- expect: 91:param-type-mismatch
wantStr(dict.v2) -- expect: 92:param-type-mismatch

---@class Marker_gen

-- A generic attached to an ordinary method does not make the class generic.
class "GenericMethodOnly_gen" {
    ---@field value Marker_gen

    ---@generic Marker_gen
    ---@param value Marker_gen
    ---@return Marker_gen
    identity = function(self, value)
        return value
    end;
}

local methodOnly = GenericMethodOnly_gen:new()
wantInt(methodOnly:identity(1))
wantStr(methodOnly:identity("hi"))
---@type GenericMethodOnly_gen<integer>
local methodOnlyWithArg
wantInt(methodOnlyWithArg.value) -- expect: 113:param-type-mismatch

-- Constructor generics that do not include every class generic fall back to a
-- non-generic return type.
class "GenericFallback_gen" {
    ---@generic T
    ---@field value T
    ---@generic U
    ---@param value U
    new = function(cls, value)
        return cls.__proto
    end;
}

local fallback = GenericFallback_gen:new(42)
wantInt(fallback.value)
wantStr(fallback.value)
---@type GenericFallback_gen<integer>
local fallbackTyped
wantInt(fallbackTyped.value)
wantStr(fallbackTyped.value) -- expect: 133:param-type-mismatch
