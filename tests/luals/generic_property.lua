require "simpleclass"

---@param x integer
local function wantInt(x) end

class "GenericProperty_gen" {
    ---@generic T
    ---@field _value T

    property.value;
    ['get.value'] = function(self)
        return self._value
    end;

    ['set.value'] = function(self, value)
        self._value = value
    end;
}

---@type GenericProperty_gen<string>
local prop
local value = prop.value
local upper = value:upper()
wantInt(value) -- expect: 24:param-type-mismatch
print(upper)
