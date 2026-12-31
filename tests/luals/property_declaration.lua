require "simpleclass"

class "DeclaredProperty_7c8a" {
    property.value;
    ['get.value'] = function(self)
        return 1
    end;
}

local declared = DeclaredProperty_7c8a:new()
local value = declared.value
local number = value + 1

class "UndeclaredProperty_7c8a" {
    ['get.value'] = function(self)
        return 1
    end;
}

local undeclared = UndeclaredProperty_7c8a:new()
-- expect: 22:undefined-field
local missing = undeclared.value

class "SetterOnlyProperty_7c8a" {
    ---@field _value number
    property.value;
    ['set.value'] = function(self, value)
        self._value = value
    end;
}

local setterOnly = SetterOnlyProperty_7c8a:new()
setterOnly.value = 1

class "ManualProperty_7c8a" {
    ---@field value string
    property.value;
    ['get.value'] = function(self)
        return 1
    end;
}

local manual = ManualProperty_7c8a:new()
local upper = manual.value:upper()
print(number, missing, upper)

class "OptionalDeclaredProperty_7c8a" {
    ---@field value? string
    property.value;
    ['get.value'] = function(self)
        return self.value
    end;
}

local optionalDeclared = OptionalDeclaredProperty_7c8a:new()
local optionalValue = optionalDeclared.value
---@param x string
local function wantString(x) end
wantString(optionalValue) -- expect: 59:param-type-mismatch
local optionalUpper = optionalValue and optionalValue:upper()
print(optionalUpper)
