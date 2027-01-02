local P = require 'luals.plugin' ---@type SimpleClassPlugin
local Patch = P.patch
local PatchEnv = Patch._module

-- 普通赋值式左边加 Patch，补丁写入目标表并保留原始值。
local target = {
    answer = function(x) return x + 1 end,
}
local originalAnswer = target.answer
PatchEnv.target = target

Patch.target.answer = function(x) return x + 10 end
assert(target.answer ~= originalAnswer)
assert(target.answer(1) == 11)
assert(originalAnswer(1) == 2)
assert(Patch._origin[target].answer == originalAnswer)
assert(Patch._module == PatchEnv and Patch._valid == true)

-- 同一位置再次补丁不生效，且不覆盖已记录的原始值。
local firstPatched = target.answer
---@diagnostic disable-next-line: duplicate-set-field
Patch.target.answer = function(x) return x + 100 end
assert(target.answer == firstPatched)
assert(target.answer(1) == 11)
assert(Patch._origin[target].answer == originalAnswer)
assert(Patch._module == PatchEnv and Patch._valid == true)

-- 通过别的路径访问同一张表，仍视为同一位置，不重复补丁。
PatchEnv.targetAlias = target
Patch.targetAlias.answer = function(x) return x + 1000 end
assert(target.answer == firstPatched)
assert(target.answer(1) == 11)
assert(Patch._origin[target].answer == originalAnswer)

-- 嵌套模块：按实际持有被改写函数的表记住原始对象。
local nestedHost = {
    nested = {
        tag = { value = 'original' },
        get = function() return 'old' end,
    },
}
local originalGet = nestedHost.nested.get
local originalTag = nestedHost.nested.tag
PatchEnv.nestedHost = nestedHost

Patch.nestedHost.nested.tag = { value = 'patched' }
Patch.nestedHost.nested.get = function() return 'new' end
assert(nestedHost.nested.tag ~= originalTag and nestedHost.nested.tag.value == 'patched')
assert(originalTag.value == 'original')
assert(Patch._origin[nestedHost.nested].tag == originalTag)
assert(nestedHost.nested.get() == 'new')
assert(originalGet() == 'old')
assert(Patch._origin[nestedHost.nested].get == originalGet)
assert(Patch._origin[nestedHost] == nil)

-- 不存在的模块路径：忽略赋值的字段，不报错，状态复位。
Patch.__scNoSuchModule.field = function() end
assert(Patch._module == PatchEnv and Patch._valid == true)
assert(rawget(PatchEnv, '__scNoSuchModule') == nil)

-- 模块存在但字段不存在：忽略，不创建字段也不记录原始值。
Patch.target.missing = function() end
assert(rawget(target, 'missing') == nil)
assert(Patch._origin[target].missing == nil)
assert(Patch._module == PatchEnv and Patch._valid == true)

-- 中间层不存在的路径：同样忽略且不报错。
Patch.nestedHost.nested.missing.deeper = function() end
assert(rawget(nestedHost.nested, 'missing') == nil)
assert(Patch._module == PatchEnv and Patch._valid == true)

-- 失败路径之后仍可正常补丁。
local afterFailure = function() return 'after' end
target.afterFailure = afterFailure
Patch.target.afterFailure = function() return 'patched-after' end
assert(target.afterFailure() == 'patched-after')
assert(Patch._origin[target].afterFailure == afterFailure)

PatchEnv.target = nil
PatchEnv.targetAlias = nil
PatchEnv.nestedHost = nil
Patch._origin[target] = nil
Patch._origin[nestedHost.nested] = nil
assert(Patch._module == PatchEnv and Patch._valid == true)
