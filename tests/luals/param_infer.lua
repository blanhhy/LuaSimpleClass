class "ParamInfer_7c8a" {
    ---@field name string
    ---@field private _count number

    __init = function(self, name)
        print(name.noSuchField) -- 已经写了 @field 无需再写 @param，参数 name 自动推导为 string
        self.name = name
    end;

    property.count;
    ['get.count'] = function(self)
        self._count = self._count or 0
        return self._count
    end;

    ['set.count'] = function(self, value)
        print(value.noSuchField)
        self._count = value
    end;

    initarg = function(self, arg)
        print(arg.noSuchField) -- 只应对直接赋值推断，arg 仍保持 any
        self.arg = arg or {}
    end;
}

local o = ParamInfer_7c8a:new("o")
print(o.count + 1)

-- 如果字段类型已知，可以推导出赋给该字段的参数类型
-- expect: 6:undefined-field
-- expect: 17:undefined-field

class "OptionalUnionFieldInfer_7c8a" {
    ---@field item? string | number # optional union description
    set = function(self, value)
        self.item = value
    end;
}

local optionalUnionInfer = OptionalUnionFieldInfer_7c8a:new()
optionalUnionInfer:set("x")
optionalUnionInfer:set(1)
optionalUnionInfer:set(nil)
optionalUnionInfer:set(true) -- expect: 45:param-type-mismatch

class "OptionalFunctionFieldInfer_7c8a" {
    ---@field callback? fun(): string # optional function description
    set = function(self, callback)
        self.callback = callback
    end;
}

local optionalFunctionInfer = OptionalFunctionFieldInfer_7c8a:new()
optionalFunctionInfer:set(nil)
optionalFunctionInfer:set(function() return "x" end)
optionalFunctionInfer:set("not a function") -- expect: 57:param-type-mismatch

print(optionalUnionInfer, optionalFunctionInfer)
