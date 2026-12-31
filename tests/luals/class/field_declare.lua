-- 表表层手写 ---@field 透传为 ---@class 下的类字段声明，声明未在 __init 赋值的字段。
-- title: string       标量     → n.title.missing 触发 undefined-field。
-- meta: {key: string} 结构体表 → meta.nope 触发 undefined-field。
-- tags: string[]      数组表   → tags[1].nope 触发 undefined-field。
-- 未声明的 n.attr      触发 undefined-field，证明字段注释确实生效、且未凭空放行。
-- 裸 table 可含任意字段，故不使用它来演示报警。
require "simpleclass"

class "Note_fldec" {
    ---@field title string
    ---@field meta  {key: string}
    ---@field tags  string[] 

    __init = function(self)
        self.body = "x"
    end;
}

local n = Note_fldec:new()
print(n.title.missing) -- expect: undefined-field
print(n.meta.nope) -- expect: undefined-field
print(n.tags[1].nope) -- expect: undefined-field
print(n.attr.notThere) -- expect: undefined-field
