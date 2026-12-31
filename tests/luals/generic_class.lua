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

-- Constructor generics that omit class generics are extended with them.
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
wantStr(fallbackTyped.value) -- expect: 132:param-type-mismatch

-- Instance methods inherit class generics, tying their generic self to the
-- receiver's type arguments.
class "GenericInstance_gen" {
    ---@generic T
    ---@field value T

    get = function(self)
        return self.value
    end;

    ---@generic U
    ---@param other U
    ---@return U
    swap = function(self, other)
        return other
    end;
}

---@type GenericInstance_gen<string>
local instanceBox
local instanceValue = instanceBox:get()
wantStr(instanceValue)
wantInt(instanceValue) -- expect: 156:param-type-mismatch
local swappedValue = instanceBox:swap(123)
wantInt(swappedValue)
wantStr(swappedValue) -- expect: 159:param-type-mismatch

-- Constructors without class generic declarations receive them automatically.
class "GenericAutoCtor_gen" {
    ---@generic T
    ---@field value T

    ---@param value T
    new = function(cls, value)
        return cls.__proto
    end;
}

local autoCtorInt = GenericAutoCtor_gen:new(42)
wantInt(autoCtorInt.value)
wantStr(autoCtorInt.value) -- expect: 174:param-type-mismatch
local autoCtorStr = GenericAutoCtor_gen:new("hi")
wantStr(autoCtorStr.value)
wantInt(autoCtorStr.value) -- expect: 177:param-type-mismatch

-- Partial constructor generic declarations are extended with missing class
-- generics.
class "GenericPartial_gen" {
    ---@generic K, V
    ---@field key K
    ---@field value V

    ---@generic K
    ---@param key K
    ---@param value V
    new = function(cls, key, value)
        return cls.__proto
    end;
}

local partial = GenericPartial_gen:new("key", 1)
wantStr(partial.key)
wantInt(partial.value)
wantInt(partial.key) -- expect: 197:param-type-mismatch
wantStr(partial.value) -- expect: 198:param-type-mismatch

-- __init without generic declarations also receives class generics.
class "GenericInit_gen" {
    ---@generic T
    ---@field value T

    __init = function(self, value)
        self.value = value
    end;
}

-- Source docs that reference a class generic still get a source-level
-- declaration; docs that do not rely on virtual AST docs only.
class "GenericSourceDocs_gen" {
    ---@generic T
    ---@field value T

    ---@param value T
    take = function(self, value)
        return value
    end;
}

---@type GenericSourceDocs_gen<integer>
local sourceDocs
local taken = sourceDocs:take(1)
wantInt(taken)

-- Generic receivers keep the direct @class binding needed for field checks.
class "GenericPrivate_gen" {
    ---@generic T
    ---@field private secret T

    get = function(self)
        return self.secret
    end;
}

---@type GenericPrivate_gen<string>
local genericPrivate
wantStr(genericPrivate:get())

-- Generic methods without source @return infer simple return expressions.
class "GenericInferReturn_gen" {
    ---@generic T
    ---@field value T

    ---@param item T
    echo = function(self, item)
        return item
    end;

    label = function(self)
        return [[
        return 123
    ]] end;
}

---@type GenericInferReturn_gen<integer>
local inferReturn
local echoValue = inferReturn:echo(1)
wantInt(echoValue)
wantStr(echoValue) -- expect: 261:param-type-mismatch
local label = inferReturn:label()
wantStr(label)
wantInt(label) -- expect: 264:param-type-mismatch

-- Constructor overload aliases preserve their own generics and return types.
class "GenericOverload_gen" {
    ---@generic T
    ---@field value T

    ---@generic T
    ---@param value T
    ---@overload fun<U>(value: U): GenericOverload_gen<U>
    __init = function(self, value)
        self.value = value
    end;
}

---@type GenericOverload_gen.constructor
local makeOverload
local overloadStr = makeOverload("hi")
wantStr(overloadStr.value)
wantInt(overloadStr.value) -- expect: 283:param-type-mismatch

---@class GenericBoundBase_gen

-- Generic bounds are kept on generated @generic declarations.
class "GenericBound_gen" {
    ---@generic T: GenericBoundBase_gen
    ---@field value T

    ---@param value T
    take = function(self, value)
        return value
    end;
}

---@type GenericBound_gen<GenericBoundBase_gen>
local bounded
bounded:take(bounded.value)


-- Return inference handles complex doc types and optional parameters.
class "ReturnInferDocs_gen" {
    ---@generic T
    ---@field value T

    ---@param item string | integer
    union = function(self, item)
        return item
    end;

    ---@param item "hello world"
    quoted = function(self, item)
        return item
    end;

    ---@param item fun(x: integer): string
    callback = function(self, item)
        return item
    end;

    ---@param item? string
    optional = function(self, item)
        return item
    end;
}

---@type ReturnInferDocs_gen<integer>
local returnDocs
local unionStr = returnDocs:union("x")
wantStr(unionStr) -- expect: 332:param-type-mismatch
local unionInt = returnDocs:union(1)
wantInt(unionInt) -- expect: 334:param-type-mismatch
local quotedValue = returnDocs:quoted("hello world")
wantInt(quotedValue) -- expect: 336:param-type-mismatch
local callbackValue = returnDocs:callback(function(x) return tostring(x) end)
local callbackResult = callbackValue(1)
wantInt(callbackResult) -- expect: 339:param-type-mismatch
local optionalValue = returnDocs:optional()
wantStr(optionalValue) -- expect: 341:param-type-mismatch

---@param x boolean
local function wantBool(x) end

-- Cross-line binary operators must not be mistaken for a bare return value.
class "ReturnInferOperators_gen" {
    ---@generic T
    ---@field value T

    ---@param item string
    compare = function(self, item)
        return item
            == "text"
    end;
}

---@type ReturnInferOperators_gen<integer>
local returnOps
local comparison = returnOps:compare("text")
wantBool(comparison)
wantStr(comparison) -- expect: 362:param-type-mismatch

-- Shadowed or reassigned parameters and receivers are not valid type evidence.
class "ReturnInferShadow_gen" {
    ---@generic T
    ---@field value T

    ---@param item integer
    shadow = function(self, item)
        local item = "text"
        return item
    end;

    ---@param item integer|string
    assigned = function(self, item)
        item = "text"
        return item
    end;

    shadowSelf = function(self)
        local self = 1
        return self
    end;
}

---@type ReturnInferShadow_gen<integer>
local returnShadow
wantStr(returnShadow:shadow(1))
wantStr(returnShadow:assigned(1))
wantInt(returnShadow:shadowSelf())

-- Fallthrough and explicit nil returns both contribute nil to the inferred type.
class "ReturnInferFlow_gen" {
    ---@generic T
    ---@field value T

    maybe = function(self, flag)
        if flag then
            return self.value
        end
    end;

    explicitNil = function(self, flag)
        if flag then
            return self.value
        else
            return nil
        end
    end;

    both = function(self, flag)
        if flag then
            return self.value
        else
            return "other"
        end
    end;
}

---@type ReturnInferFlow_gen<integer>
local returnFlow
wantStr(returnFlow:maybe(true)) -- expect: 423:param-type-mismatch
wantStr(returnFlow:explicitNil(true)) -- expect: 424:param-type-mismatch
wantStr(returnFlow:both(true)) -- expect: 425:param-type-mismatch
wantInt(returnFlow:both(true)) -- expect: 426:param-type-mismatch
wantInt(returnFlow:maybe(true)) -- expect: 427:param-type-mismatch
wantInt(returnFlow:explicitNil(true)) -- expect: 428:param-type-mismatch

-- Quoted names in annotations are literals, not generic references.
class "QuotedGenericScope_gen" {
    ---@field tag "V"

    ---@generic K, V
    ---@param key K
    ---@param tag "V"
    __init = function(self, key, tag)
        self.tag = tag
    end;
}

local quotedScope = QuotedGenericScope_gen:new(1, "V")
wantStr(quotedScope.tag)
