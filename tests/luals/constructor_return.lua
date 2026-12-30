-- `__init` only supplies constructor parameters; its @return and @overload
-- return annotations must not override the instance type produced by `new`.
-- A user-defined `new` is a constructor too: its @return must not change the type.

-- (expectations at end of file)
class "InitReturn_9a4e" {
    ---@field tag string
    ---@return number
    __init = function(self)
        return 1
    end;
}

---@param value InitReturn_9a4e
local function acceptsBase(value) end

local base = InitReturn_9a4e:new()
acceptsBase(base)
print(base.tag)

class "InitReturnOverload_9a4e" {
    ---@return number
    ---@overload fun(seed: integer): number
    __init = function(self, seed)
        return seed
    end;
}

---@param value InitReturnOverload_9a4e
local function acceptsOverload(value) end

local overload = InitReturnOverload_9a4e:new(1)
acceptsOverload(overload)

class "InitReturnParent_9a4e" {
    ---@return string
    __init = function(self)
        return "ignored"
    end;
}

class "InitReturnChild_9a4e" : extends "InitReturnParent_9a4e" {}

---@param value InitReturnChild_9a4e
local function acceptsChild(value) end

local child = InitReturnChild_9a4e:new()
acceptsChild(child)
print(base, overload, child)

class "NewReturn_9a4e" {
    ---@return string
    new = function(self, seed)
        return "text"
    end;
}

---@param value NewReturn_9a4e
local function acceptsNew(value) end
---@param text string
local function acceptsText(text) end

local made = NewReturn_9a4e:new(1)
acceptsNew(made)
acceptsText(made)
print(made)

-- Doc annotations on a user-defined `new` are replaced by the class return
-- type: @return/@overload/@type must not change the constructor result or hide
-- a bad return expression.
class "NewReturnOverloadValid_9a4e" {
    ---@return string
    ---@overload fun(seed: integer): string
    ---@type string
    new = function(cls, seed)
        local o = setmetatable({__class = cls}, cls)
        ---@cast o NewReturnOverloadValid_9a4e
        return o
    end;
}

---@param value NewReturnOverloadValid_9a4e
local function acceptsOverloadNew(value) end
---@param text string
local function acceptsOverloadText(text) end

local overloadNew = NewReturnOverloadValid_9a4e:new(1)
acceptsOverloadNew(overloadNew)
acceptsOverloadText(overloadNew)

class "NewReturnOverloadInvalid_9a4e" {
    ---@overload fun(seed: integer): string
    new = function(cls, seed)
        return "text"
    end;
}

-- Built-in return-type-mismatch checks the forced declaration. `any`, `unknown`
-- and `table` pass by normal assignment semantics; superclass/object returns
-- require an explicit ---@cast.
class "NewReturnValidCast_9a4e" {
    new = function(cls)
        local super_new = super(cls, cls):new()
        ---@cast super_new NewReturnValidCast_9a4e
        return super_new
    end;
}

class "NewReturnValidTable_9a4e" {
    new = function(cls)
        return setmetatable({__class = cls}, cls)
    end;
}

class "NewReturnValidUnknown_9a4e" {
    new = function(cls)
        local o
        return o
    end;
}

class "NewReturnValidAny_9a4e" {
    new = function(cls)
        ---@type any
        local o
        return o
    end;
}

class "NewReturnBase_9a4e" {
    ---@field tag string
    new = function(cls)
        local o = setmetatable({__class = cls}, cls)
        ---@cast o NewReturnBase_9a4e
        return o
    end;
}

class "NewReturnChildCast_9a4e" : extends "NewReturnBase_9a4e" {
    new = function(cls)
        local o = NewReturnBase_9a4e:new()
        ---@cast o NewReturnChildCast_9a4e
        return o
    end;
}

class "NewReturnChildUncast_9a4e" : extends "NewReturnBase_9a4e" {
    new = function(cls)
        return NewReturnBase_9a4e:new()
    end;
}

class "NewReturnValidBranch_9a4e" {
    new = function(cls, flag)
        if flag then
            local a = setmetatable({__class = cls}, cls)
            ---@cast a NewReturnValidBranch_9a4e
            return a
        else
            local b = setmetatable({__class = cls}, cls)
            ---@cast b NewReturnValidBranch_9a4e
            return b
        end
    end;
}

class "NewReturnValidError_9a4e" {
    new = function(cls, value)
        if not value then
            error("missing value")
        end
        local o = setmetatable({__class = cls}, cls)
        ---@cast o NewReturnValidError_9a4e
        return o
    end;
}

class "NewReturnValidDynamicLoop_9a4e" {
    new = function(cls, count)
        for i = 1, count do
            local o = setmetatable({__class = cls}, cls)
            ---@cast o NewReturnValidDynamicLoop_9a4e
            return o
        end
        local o = setmetatable({__class = cls}, cls)
        ---@cast o NewReturnValidDynamicLoop_9a4e
        return o
    end;
}

class "NewReturnValidNestedFunction_9a4e" {
    new = function(cls)
        local function helper()
            return "not a constructor return"
        end
        local o = setmetatable({__class = cls}, cls)
        ---@cast o NewReturnValidNestedFunction_9a4e
        print(helper())
        return o
    end;
}

class "NewReturnInvalidString_9a4e" {
    new = function(cls)
        return "text"
    end;
}

class "NewReturnInvalidNil_9a4e" {
    new = function(cls)
        return nil
    end;
}

class "NewReturnInvalidNoValue_9a4e" {
    new = function(cls)
        return
    end;
}

class "NewReturnInvalidOptional_9a4e" {
    new = function(cls)
        ---@type NewReturnInvalidOptional_9a4e?
        local o
        return o
    end;
}

class "NewReturnInvalidUnion_9a4e" {
    new = function(cls)
        ---@type NewReturnInvalidUnion_9a4e|string
        local o = "text"
        return o
    end;
}

class "NewReturnInvalidMissingPath_9a4e" {
    new = function(cls, flag)
        if flag then
            local o = setmetatable({__class = cls}, cls)
            ---@cast o NewReturnInvalidMissingPath_9a4e
            return o
        end
    end;
}

class "NewReturnInvalidEmptyFunction_9a4e" {
    new = function(cls)
    end;
}

class "NewReturnInvalidIfBranches_9a4e" {
    new = function(cls, value)
        if value == 1 then
            return "text"
        elseif value == 2 then
            return nil
        else
            local o = setmetatable({__class = cls}, cls)
            ---@cast o NewReturnInvalidIfBranches_9a4e
            return o
        end
    end;
}

class "NewReturnInvalidLoop_9a4e" {
    new = function(cls, count)
        for i = 1, count do
            if i > 2 then
                return "text"
            end
        end
    end;
}

-- Multiple @return docs and missing @return are normalized to the class return.
class "NewReturnDuplicateReturns_9a4e" {
    ---@return string
    ---@return number
    new = function(cls)
        return "text"
    end;
}

class "NewReturnNoReturnDoc_9a4e" {
    ---@param seed integer
    new = function(cls, seed)
        return "text"
    end;
}

class "NewReturnOuterMethod_9a4e" {
    new = function(cls)
        local o = setmetatable({__class = cls}, cls)
        ---@cast o NewReturnOuterMethod_9a4e
        return o
    end;
    ---@return number
    bad = function(self)
        return "text"
    end;
}

-- expect: 54:return-type-mismatch
-- expect: 65:param-type-mismatch
-- expect: 89:param-type-mismatch
-- expect: 94:return-type-mismatch
-- expect: 149:return-type-mismatch
-- expect: 205:return-type-mismatch
-- expect: 211:return-type-mismatch
-- expect: 217:missing-return-value
-- expect: 225:return-type-mismatch
-- expect: 233:return-type-mismatch
-- expect: 243:missing-return
-- expect: 249:missing-return
-- expect: 255:return-type-mismatch
-- expect: 257:return-type-mismatch
-- expect: 270:return-type-mismatch
-- expect: 272:missing-return
-- expect: 281:return-type-mismatch
-- expect: 288:return-type-mismatch
-- expect: 300:return-type-mismatch
