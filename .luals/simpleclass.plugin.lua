---@param m string
---@return boolean ok
---@return any module
local function prequire(m)
    local ok, ret = pcall(require, m)
    ok = ok and ret ~= nil
    return ok, ret
end

local ok_vm,     vm     = prequire 'vm'
local ok_files,  files  = prequire 'files'
local ok_guide,  guide  = prequire 'parser.guide'
local ok_luadoc, luadoc = prequire 'parser.luadoc'
local ok_define, define = prequire 'proto.define'
local ok_diag,   diag   = prequire 'proto.diagnostic'
local ok_config, config = prequire 'config'

-- 需要应用的补丁
---@type string[]
local ENABLE_PATCHES = {
    'overload_dispatch';
    'for_call_operator';
}

--[[
插件结构总览（自底向上，贴近文本的模块在前，业务逻辑与钩子在最后）：

  1. Lexer      纯文本扫描基元（字符串/长括号/注释/括号匹配）
  2. DocType    LuaDoc 类型表达式解析
  3. DocTags    LuaDoc 标签、重载、泛型与参数类型
  4. Body       方法体词法、块结构与 super 调用分析
  5. Syntax     DSL 语法块与类体方法表解析
  6. Analyzer   类型推导、类元数据构建与语义查询
  7. Emitter    差分生成与虚拟声明代码输出
  8. Generator  文本重写主流程（解析 -> 建模 -> 生成）
  9. AstBridge  LuaLS AST 注入（编辑器悬停/字段推断）
 10. Diagnostics 自定义诊断器（LuaLS 诊断回调）
 11. Patcher    LuaLS VM 补丁加载
 12. Hooks      OnSetText / OnTransformAst 与单元测试导出
]]

-- ============================================================================
-- 0. 公共类型定义
-- ============================================================================

---LuaLS OnSetText 钩子的差分结构。
---@class diff
---@field start integer
---@field finish integer
---@field text string

---@alias SimpleClassPlugin.MethodKind
---| 'new'
---| 'init'
---| 'meta'
---| 'getter'
---| 'setter'
---| 'class'
---| 'static'
---| 'instance'

---@class SimpleClassPlugin.Range
---@field start integer
---@field finish integer

---@class SimpleClassPlugin.GenericSpec
---@field name string
---@field bound? string

---@class SimpleClassPlugin.GenericLine
---@field text string
---@field start integer

---@class SimpleClassPlugin.DocLine
---@field text string
---@field start integer
---@field finish integer
---@field indent string

---@class SimpleClassPlugin.DocTypeToken
---@field kind 'string'|'code'|'name'|'symbol'|'integer'
---@field start integer
---@field finish integer
---@field value string

---@class SimpleClassPlugin.Token
---@field kind 'word'|'string'|'number'|'symbol'
---@field value string
---@field line integer
---@field start integer
---@field finish integer

---@class SimpleClassPlugin.ParseTrivia
---@field fields string[]
---@field generics SimpleClassPlugin.GenericLine[]

---@class SimpleClassPlugin.AliasEntry
---@field origin string
---@field target string
---@field isStatic boolean
---@field start integer
---@field finish integer
---@field fieldFinish integer
---@field isOverride boolean
---@field docs string[]

---@class SimpleClassPlugin.MethodDescriptor
---@field kind SimpleClassPlugin.MethodKind
---@field params string

---@class SimpleClassPlugin.Method : SimpleClassPlugin.MethodDescriptor
---@field name string
---@field params string
---@field body string
---@field docs string[]
---@field docLines SimpleClassPlugin.DocLine[]
---@field kind SimpleClassPlugin.MethodKind
---@field operatorName? string
---@field isMeta boolean
---@field isStatic boolean
---@field isProperty boolean
---@field isOverride boolean
---@field sourceStart integer
---@field sourceFinish integer
---@field sigEnd integer
---@field inferred? table<string, string>

---@class SimpleClassPlugin.Field
---@field name string
---@field value string
---@field docs string[]

---@class SimpleClassPlugin.ParseMethodsResult
---@field methods SimpleClassPlugin.Method[]
---@field fields SimpleClassPlugin.Field[]
---@field declareFields string[]
---@field aliases SimpleClassPlugin.AliasEntry[]
---@field declaredProperties table<string, boolean>
---@field explicitGenerics string[]

---@class SimpleClassPlugin.ClassBlock
---@field className string
---@field parentName? string
---@field implementsList string[]
---@field startPos integer
---@field finish integer
---@field body string
---@field braceStart integer
---@field implementsKwStart? integer
---@field implementsFinish? integer

---@class SimpleClassPlugin.InterfaceBlock
---@field name string
---@field extends string[]
---@field fields string[]
---@field startPos integer
---@field finish integer

---@class SimpleClassPlugin.PropertyMeta
---@field declared boolean
---@field getter? SimpleClassPlugin.Method
---@field setter? SimpleClassPlugin.Method

---@class SimpleClassPlugin.MethodPlacement
---@field ownerType string
---@field receiverType? string
---@field receiverName? string
---@field target string
---@field usesColon boolean
---@field kind? SimpleClassPlugin.MethodKind
---@field operatorName? string

---@class SimpleClassPlugin.OverrideMethod
---@field name string
---@field isMeta boolean
---@field start integer
---@field finish integer

---@class SimpleClassPlugin.OverrideRecord
---@field parent? string
---@field interfaces string[]
---@field methods SimpleClassPlugin.OverrideMethod[]

---@class SimpleClassPlugin.ClassMeta
---@field methods table<string, SimpleClassPlugin.Method>
---@field properties table<string, SimpleClassPlugin.PropertyMeta>
---@field declaredProperties table<string, boolean>
---@field fieldTypes table<string, string>
---@field parent? string
---@field implements string[]
---@field aliases SimpleClassPlugin.AliasEntry[]
---@field aliasInfo table<string, SimpleClassPlugin.MethodPlacement>
---@field genericNames string[]
---@field genericSpecs SimpleClassPlugin.GenericSpec[]
---@field genericInstanceType string
---@field newSource? SimpleClassPlugin.Method

---@class SimpleClassPlugin.ClassBuild
---@field classMeta SimpleClassPlugin.ClassMeta
---@field parsed SimpleClassPlugin.ParseMethodsResult
---@field newMethod? SimpleClassPlugin.Method
---@field initMethod? SimpleClassPlugin.Method
---@field newSource? SimpleClassPlugin.Method
---@field inheritedNewSource boolean
---@field constructorGenericNames string[]
---@field genericSpecs SimpleClassPlugin.GenericSpec[]
---@field genericNames string[]
---@field instanceType string
---@field genericReturnType string
---@field overrideRecord? SimpleClassPlugin.OverrideRecord

---@class SimpleClassPlugin.StateStore
---@field implPos table<string, table<string, SimpleClassPlugin.Range>>
---@field overridePos table<string, table<string, SimpleClassPlugin.OverrideRecord>>
---@field classMeta table<string, table<string, SimpleClassPlugin.ClassMeta>>

---@class SimpleClassPlugin.Diagnostic
---@field start integer
---@field finish integer
---@field message string

---@alias SimpleClassPlugin.DiagnosticSeverity 'Hint'|'Information'|'Warning'|'Error'
---@alias SimpleClassPlugin.FileStatus 'Any'|'Opened'|'None'
---@alias SimpleClassPlugin.DiagnosticCallback fun(diag: SimpleClassPlugin.Diagnostic)
---@alias SimpleClassPlugin.DiagnosticHandler fun(uri: string, callback: SimpleClassPlugin.DiagnosticCallback)

---@class LLSPatch
---@field vm any
---@field guide any
---@field t_require fun(vt_list: any[]): boolean


-- 插件级状态：跨阶段、跨文件记录工作区信息。
---@type SimpleClassPlugin.StateStore
local State = {
    implPos = {},
    overridePos = {},
    classMeta = {},
}


-- ============================================================================
-- 1. Lexer：纯文本扫描基元
-- ============================================================================
local Lexer = {}
---@param text string
---@param i integer
---@return integer
function Lexer.skipShortString(text, i)
    local n = #text
    local q = text:sub(i, i)
    i = i + 1
    while i <= n do
        local c = text:sub(i, i)
        if c == '\\' then
            i = i + 2
        elseif c == q then
            return i + 1
        else
            i = i + 1
        end
    end
    return n + 1
end

---@param text string
---@param pos integer
---@return integer?
function Lexer.skipLongBracket(text, pos)
    local n = #text
    if text:sub(pos, pos) ~= '[' then return nil end
    local eq = 0
    local j = pos + 1
    while j <= n and text:sub(j, j) == '=' do eq = eq + 1; j = j + 1 end
    if j > n or text:sub(j, j) ~= '[' then return nil end
    local close = ']' .. string.rep('=', eq) .. ']'
    local idx = text:find(close, j + 1, true)
    if idx then return idx + #close end
    return n + 1
end

---@param text string
---@param i integer
---@return integer
function Lexer.skipComment(text, i)
    local n = #text
    local after = i + 2
    if after <= n and text:sub(after, after) == '[' then
        local e = Lexer.skipLongBracket(text, after)
        if e then return e end
    end
    local j = i
    while j <= n and text:sub(j, j) ~= '\n' do
        j = j + 1
    end
    return j
end

---@param text string
---@param i integer
---@return integer
function Lexer.skipBacktick(text, i)
    local n = #text
    local j = i + 1
    while j <= n and text:sub(j, j) ~= '`' do
        j = j + 1
    end
    if j <= n then return j + 1 end
    return n + 1
end

---@alias SimpleClassPlugin.LexKind 'code'|'short'|'long'|'comment'|'backtick'

---读取从 i 开始的下一段词法片段；code 每次前进一个字符，其余整段跳过。
---@param text string
---@param i integer
---@param skipBacktick? boolean 是否把反引号内容也视为独立片段
---@return integer nextPos
---@return SimpleClassPlugin.LexKind kind
---@return integer finish
function Lexer.step(text, i, skipBacktick)
    local n = #text
    local c = text:sub(i, i)
    if c == '"' or c == "'" then
        local e = Lexer.skipShortString(text, i)
        return e, 'short', math.min(e - 1, n)
    elseif c == '[' then
        local e = Lexer.skipLongBracket(text, i)
        if e then
            return e, 'long', math.min(e - 1, n)
        end
    elseif c == '-' and text:sub(i + 1, i + 1) == '-' then
        local e = Lexer.skipComment(text, i)
        return e, 'comment', math.min(e - 1, n)
    elseif skipBacktick and c == '`' then
        local e = Lexer.skipBacktick(text, i)
        return e, 'backtick', math.min(e - 1, n)
    end
    return i + 1, 'code', i
end

local stringByte = string.byte

---查找 [from, limit] 范围内的下一个代码字符，跳过字符串、长括号与注释。
---调用方须保证 1 <= from 且 limit <= #text。
---@param text string
---@param from integer
---@param limit integer
---@return integer? pos
function Lexer.nextCode(text, from, limit)
    local i = from
    while i <= limit do
        local b = stringByte(text, i)
        if b == 34 or b == 39 then
            i = Lexer.skipShortString(text, i)
        elseif b == 91 then
            local e = Lexer.skipLongBracket(text, i)
            if e then
                i = e
            else
                return i
            end
        elseif b == 45 and stringByte(text, i + 1) == 45 then
            i = Lexer.skipComment(text, i)
        else
            return i
        end
    end
    return nil
end

-- 候选中止字符集：用 string.find 在 C 层跳过普通代码字符，避免逐字符调用 nextCode。
local CODE_SPECIALS = '["\'%[%-]'
local BRACE_SPECIALS = '[{}"\'%[%-]'
local FIELD_SPECIALS = '[(){}%[%]"\'\n,;%-]'
local PAREN_SPECIALS = '[()"\'%[%-]'
local ARG_SPECIALS = '[(){}%[%],"\'%-]'

---@param text string
---@return integer
function Lexer.countNewlines(text)
    local _, count = text:gsub('\n', '')
    return count
end

---@param text string
---@param startPos integer
---@return integer?
function Lexer.findBraceEnd(text, startPos)
    local depth = 0
    local i = startPos
    local n = #text
    while i <= n do
        local pos = text:find(BRACE_SPECIALS, i)
        if not pos then return nil end
        local c = text:sub(pos, pos)
        if c == '"' or c == "'" then
            i = Lexer.skipShortString(text, pos)
        elseif c == '[' then
            local e = Lexer.skipLongBracket(text, pos)
            i = e or (pos + 1)
        elseif c == '-' then
            if text:sub(pos + 1, pos + 1) == '-' then
                i = Lexer.skipComment(text, pos)
            else
                i = pos + 1
            end
        elseif c == '{' then
            depth = depth + 1
            i = pos + 1
        else
            depth = depth - 1
            if depth == 0 then return pos end
            i = pos + 1
        end
    end
    return nil
end

---@param body string
---@param pos integer
---@param n integer
---@return boolean
function Lexer.isWordBoundary(body, pos, n)
    if pos <= 1 or pos > n then return true end
    local c = body:sub(pos, pos)
    return not c:match('[%w_]')
end

---@param body string
---@param start integer
---@return integer
function Lexer.findFieldEnd(body, start)
    local n = #body
    local depth = 0
    local i = start
    while i <= n do
        local pos = body:find(FIELD_SPECIALS, i)
        if not pos then return n + 1 end
        local c = body:sub(pos, pos)
        if c == '"' or c == "'" then
            i = Lexer.skipShortString(body, pos)
        elseif c == '[' then
            local e = Lexer.skipLongBracket(body, pos)
            if e then
                i = e
            else
                depth = depth + 1
                i = pos + 1
            end
        elseif c == '-' then
            if body:sub(pos + 1, pos + 1) == '-' then
                i = Lexer.skipComment(body, pos)
            else
                i = pos + 1
            end
        elseif c == '{' or c == '(' then
            depth = depth + 1
            i = pos + 1
        elseif c == '}' or c == ')' or c == ']' then
            if depth > 0 then depth = depth - 1 end
            i = pos + 1
        elseif depth == 0 then
            return pos
        else
            i = pos + 1
        end
    end
    return n + 1
end

---@param text string
---@param open integer
---@return integer?
function Lexer.findMatchingParen(text, open)
    local depth = 1
    local i = open + 1
    local n = #text
    while i <= n do
        local pos = text:find(PAREN_SPECIALS, i)
        if not pos then return nil end
        local c = text:sub(pos, pos)
        if c == '"' or c == "'" then
            i = Lexer.skipShortString(text, pos)
        elseif c == '[' then
            local e = Lexer.skipLongBracket(text, pos)
            i = e or (pos + 1)
        elseif c == '-' then
            if text:sub(pos + 1, pos + 1) == '-' then
                i = Lexer.skipComment(text, pos)
            else
                i = pos + 1
            end
        elseif c == '(' then
            depth = depth + 1
            i = pos + 1
        else
            depth = depth - 1
            if depth == 0 then return pos end
            i = pos + 1
        end
    end
    return nil
end

---@param body string
---@return string
function Lexer.trimBody(body)
    local lines = {}
    for line in body:gmatch('([^\n]*)\n?') do
        -- 方法体会被重新拼接到 diff 文本中，不能把原始行尾空白带入生成代码。
        local cleanLine = line:gsub('%s+$', '')
        if not cleanLine:match('^%s*$') then
            lines[#lines + 1] = cleanLine
        end
    end
    if #lines == 0 then return '' end
    return table.concat(lines, '\n')
end

---@param text string
---@param from integer
---@param keyword string
---@return integer?
function Lexer.findDslKeyword(text, from, keyword)
    local n = #text
    local klen = #keyword
    local i = from
    while i <= n do
        local special = text:find(CODE_SPECIALS, i)
        local segEnd = (special and special - 1) or n
        local search = i
        while search + klen - 1 <= segEnd do
            local pos = text:find(keyword, search, true)
            if not pos or pos + klen - 1 > segEnd then break end
            local before = pos > 1 and text:sub(pos - 1, pos - 1) or '\n'
            if not before:match('[%w_.]') then
                local restStart = pos + klen
                while restStart <= n and text:sub(restStart, restStart):match('%s') do
                    restStart = restStart + 1
                end
                if restStart <= n
                    and (text:sub(restStart, restStart) == '"'
                        or text:sub(restStart, restStart) == "'") then
                    return pos
                end
            end
            search = pos + 1
        end
        if not special then return nil end
        local c = text:sub(special, special)
        if c == '"' or c == "'" then
            i = Lexer.skipShortString(text, special)
        elseif c == '[' then
            local e = Lexer.skipLongBracket(text, special)
            i = e or (special + 1)
        elseif text:sub(special + 1, special + 1) == '-' then
            i = Lexer.skipComment(text, special)
        else
            i = special + 1
        end
    end
    return nil
end

---@param text string
---@param target integer
---@return boolean
function Lexer.isCodePosition(text, target)
    local i = 1
    while i < target do
        local pos = text:find(CODE_SPECIALS, i)
        if not pos or pos >= target then return true end
        local c = text:sub(pos, pos)
        if c == '"' or c == "'" then
            local e = Lexer.skipShortString(text, pos)
            if e - 1 >= target then return false end
            i = e
        elseif c == '[' then
            local e = Lexer.skipLongBracket(text, pos)
            if e then
                if e - 1 >= target then return false end
                i = e
            else
                i = pos + 1
            end
        elseif text:sub(pos + 1, pos + 1) == '-' then
            local e = Lexer.skipComment(text, pos)
            if e - 1 >= target then return false end
            i = e
        else
            i = pos + 1
        end
    end
    return true
end

---@param body string
---@param start integer
---@return string[]
function Lexer.leadingDocs(body, start)
    local docs = {}
    local ci = start - 1
    while ci >= 1 do
        while ci >= 1 and (body:sub(ci, ci) == ' ' or body:sub(ci, ci) == '\t') do
            ci = ci - 1
        end
        if ci >= 1 and body:sub(ci, ci) == '\n' then
            ci = ci - 1
            local lineEnd = ci
            while ci >= 1 and body:sub(ci, ci) ~= '\n' do
                ci = ci - 1
            end
            local line = body:sub(ci + 1, lineEnd):gsub('^%s+', '')
            if line:match('^%-%-%-') then
                table.insert(docs, 1, line)
            else
                break
            end
        else
            break
        end
    end
    return docs
end

-- ============================================================================
-- 2. DocType：LuaDoc 类型文本解析
-- ============================================================================
local DocType = {}
---@param tokens SimpleClassPlugin.DocTypeToken[]
---@param text string
---@param kind 'string'|'code'|'name'|'symbol'|'integer'
---@param s integer
---@param e integer
---@return nil
local function pushDocTypeToken(tokens, text, kind, s, e)
    tokens[#tokens + 1] = {
        kind = kind,
        start = s,
        finish = e,
        value = text:sub(s, e),
    }
end

---@param text string
---@return SimpleClassPlugin.DocTypeToken[]
function DocType.tokenize(text)
    local tokens = {}
    local i = 1
    local n = #text
    while i <= n do
        local c = text:sub(i, i)
        if c:match('%s') then
            i = i + 1
        elseif c == '"' or c == "'" then
            local s = i
            local e = Lexer.skipShortString(text, i)
            pushDocTypeToken(tokens, text, 'string', s, math.min(e - 1, n))
            i = e
        elseif c == '`' then
            local s = i
            local e = Lexer.skipBacktick(text, i)
            pushDocTypeToken(tokens, text, 'code', s, math.min(e - 1, n))
            i = e
        elseif c == '[' then
            local e = Lexer.skipLongBracket(text, i)
            if e then
                pushDocTypeToken(tokens, text, 'string', i, math.min(e - 1, n))
                i = e
            elseif text:sub(i, i + 1) == '[]' then
                pushDocTypeToken(tokens, text, 'symbol', i, i + 1)
                i = i + 2
            else
                pushDocTypeToken(tokens, text, 'symbol', i, i)
                i = i + 1
            end
        elseif text:sub(i, i + 3) == '...' then
            pushDocTypeToken(tokens, text, 'symbol', i, i + 2)
            i = i + 3
        elseif text:sub(i, i + 1) == '..' then
            pushDocTypeToken(tokens, text, 'symbol', i, i + 1)
            i = i + 2
        elseif text:sub(i, i + 1) == '[]' then
            pushDocTypeToken(tokens, text, 'symbol', i, i + 1)
            i = i + 2
        elseif c:match('[%a_]') then
            local s = i
            i = i + 1
            while i <= n do
                local ch = text:sub(i, i)
                if ch:match('[%w_%.%-%*]') then
                    i = i + 1
                else
                    break
                end
            end
            pushDocTypeToken(tokens, text, 'name', s, i - 1)
        elseif c:match('%d') or (c == '-' and text:sub(i + 1, i + 1):match('%d')) then
            local s = i
            if c == '-' then i = i + 1 end
            while i <= n and text:sub(i, i):match('%d') do
                i = i + 1
            end
            pushDocTypeToken(tokens, text, 'integer', s, i - 1)
        else
            pushDocTypeToken(tokens, text, 'symbol', i, i)
            i = i + 1
        end
    end
    return tokens
end

---@param text string
---@return string? typ
---@return boolean? outerOptional
---@return boolean? compound
function DocType.extract(text)
    if not text then return nil end
    text = text:gsub('^%s+', '')
    local tokens = DocType.tokenize(text)
    if #tokens == 0 then return nil end

    local pos = 1
    local parseType ---@type fun(): SimpleClassPlugin.DocTypeToken?, boolean?, boolean?
    local parseTypeUnit ---@type fun(): SimpleClassPlugin.DocTypeToken?, string?
    local parseFunctionType ---@type fun(): SimpleClassPlugin.DocTypeToken?, string?

    ---@return SimpleClassPlugin.DocTypeToken
    local function consume()
        local t = tokens[pos]
        pos = pos + 1
        return t
    end

    ---@param sym string
    ---@return SimpleClassPlugin.DocTypeToken?
    local function consumeSymbol(sym)
        local t = tokens[pos]
        if t and t.kind == 'symbol' and t.value == sym then
            pos = pos + 1
            return t
        end
        return nil
    end

    ---@return SimpleClassPlugin.DocTypeToken?
    local function consumeBalanced()
        local open = tokens[pos]
        if not open or open.kind ~= 'symbol'
            or (open.value ~= '(' and open.value ~= '{') then
            return nil
        end
        local stack = { open.value == '(' and ')' or '}' }
        pos = pos + 1
        local last = open
        while pos <= #tokens do
            local t = tokens[pos]
            if t.kind == 'symbol' and (t.value == '(' or t.value == '{' or t.value == '[') then
                stack[#stack + 1] = (t.value == '(' and ')')
                    or (t.value == '{' and '}') or ']'
                last = t
                pos = pos + 1
            elseif t.kind == 'symbol'
                and (t.value == ')' or t.value == '}' or t.value == ']') then
                if stack[#stack] ~= t.value then return nil end
                stack[#stack] = nil
                last = t
                pos = pos + 1
                if #stack == 0 then return last end
            else
                last = t
                pos = pos + 1
            end
        end
        return nil
    end

    parseFunctionType = function()
        local keep = pos
        local funToken = tokens[pos]
        if not funToken or funToken.kind ~= 'name' or funToken.value ~= 'fun' then
            return nil
        end
        pos = pos + 1
        if tokens[pos] and tokens[pos].kind == 'symbol' and tokens[pos].value == '<' then
            local saveSigns = pos
            pos = pos + 1
            local parsed = parseType()
            if parsed then
                while consumeSymbol(',') do
                    if not parseType() then
                        parsed = nil
                        break
                    end
                end
            end
            if not parsed or not consumeSymbol('>') then
                pos = saveSigns
            end
        end
        local open = tokens[pos]
        if not (open and open.kind == 'symbol' and open.value == '(') then
            pos = keep
            return nil
        end
        local close = consumeBalanced()
        if not close then
            pos = keep
            return nil
        end
        local last = close
        if tokens[pos] and tokens[pos].kind == 'symbol' and tokens[pos].value == ':' then
            pos = pos + 1
            local ret
            if tokens[pos] and tokens[pos].kind == 'symbol' and tokens[pos].value == '(' then
                ret = consumeBalanced()
            else
                ret = parseType()
                if ret and tokens[pos] and tokens[pos].kind == 'symbol'
                    and tokens[pos].value == ':' then
                    pos = pos + 1
                    local namedRet = parseType()
                    if namedRet then ret = namedRet end
                end
                while ret and tokens[pos] and tokens[pos].kind == 'symbol'
                    and tokens[pos].value == ',' do
                    local saveComma = pos
                    pos = pos + 1
                    local nextRet = parseType()
                    if nextRet then
                        if tokens[pos] and tokens[pos].kind == 'symbol'
                            and tokens[pos].value == ':' then
                            pos = pos + 1
                            nextRet = parseType() or nextRet
                        end
                        ret = nextRet
                    else
                        pos = saveComma
                        break
                    end
                end
            end
            if ret then last = ret end
        end
        return last, 'function'
    end

    parseTypeUnit = function()
        local t = tokens[pos]
        if not t then return nil end
        if t.kind == 'name' and t.value == 'async' then
            local nt = tokens[pos + 1]
            if nt and nt.kind == 'name' and nt.value == 'fun' then
                local save = pos
                pos = pos + 1
                local last, kind = parseFunctionType()
                if last then return last, kind end
                pos = save
            end
        end
        t = tokens[pos]
        if not t then return nil end
        local last
        local kind = 'other'
        if t.kind == 'name' and t.value == 'fun' then
            local save = pos
            local fLast, fKind = parseFunctionType()
            if fLast then
                last = fLast
                kind = fKind or 'function'
            else
                pos = save
            end
        end
        if not last then
            t = tokens[pos]
            if not t then return nil end
            if t.kind == 'symbol' and (t.value == '{' or t.value == '(') then
                local saved = pos
                last = consumeBalanced()
                if not last then
                    pos = saved
                    return nil
                end
            elseif t.kind == 'string' or t.kind == 'integer' or t.kind == 'code' then
                last = consume()
            elseif t.kind == 'name' then
                last = consume()
                while tokens[pos] and tokens[pos].kind == 'code'
                    and tokens[pos].start == last.finish + 1 do
                    last = consume()
                end
            elseif t.kind == 'symbol' and t.value == '...' then
                last = consume()
            else
                return nil
            end
        end
        while tokens[pos] do
            local nxt = tokens[pos]
            if nxt.kind == 'symbol' and nxt.value == '<' then
                local save = pos
                pos = pos + 1
                local ok = parseType() ~= nil
                if ok then
                    while tokens[pos] and tokens[pos].kind == 'symbol'
                        and tokens[pos].value == ',' do
                        pos = pos + 1
                        if not parseType() then
                            ok = false
                            break
                        end
                    end
                end
                local close = ok and consumeSymbol('>') or nil
                if close then
                    last = close
                else
                    pos = save
                    break
                end
            elseif nxt.kind == 'symbol' and nxt.value == '[]' then
                last = consume()
            else
                break
            end
        end
        return last, kind
    end

    parseType = function()
        local last, kind = parseTypeUnit()
        if not last then return nil end
        local unitCount = 1
        while tokens[pos] and tokens[pos].kind == 'symbol' and tokens[pos].value == '|' do
            local save = pos
            pos = pos + 1
            local unitLast = parseTypeUnit()
            if unitLast then
                last = unitLast
                unitCount = unitCount + 1
            else
                pos = save
                break
            end
        end
        local outerOptional = false
        if consumeSymbol('?') then
            outerOptional = true
            last = tokens[pos - 1]
        end
        return last, outerOptional, (unitCount > 1 or kind == 'function')
    end

    local last, outerOptional, compound = parseType()
    if not last then return nil end
    local typ = text:sub(tokens[1].start, last.finish)
    return typ, outerOptional, compound
end

---@param line string
---@return string? name
---@return string? typ
function DocType.declareFieldNameType(line)
    local spec = line:match('^%-%-%-@field%s+(.+)$')
    if not spec then return nil, nil end
    local first, rest = spec:match('^([%w_]+)%s+(.+)$')
    if first == 'public' or first == 'protected'
        or first == 'private' or first == 'package' then
        spec = rest
    end
    local name, optional, typText = spec:match('^([%w_]+)(%??)%s+(.+)$')
    if not (name and typText) then return nil, nil end
    local typ, isOptional, compound = DocType.extract(typText)
    if not typ then
        typ = typText:gsub('%s+$', '')
        isOptional = typ:sub(-1) == '?'
        compound = typ:find('|', 1, true) ~= nil
            or typ:match('^fun%f[%W]') ~= nil
            or typ:match('^async%s+fun%f[%W]') ~= nil
    end
    if optional == '?' and not isOptional then
        if compound then
            typ = '(' .. typ .. ')?'
        else
            typ = typ .. '?'
        end
    end
    return name, typ
end

---@param text string
---@return string
function DocType.stripQuotedText(text)
    local out = {}
    local n = #text
    local i = 1
    while i <= n do
        local c = text:sub(i, i)
        if c == '"' or c == "'" then
            i = Lexer.skipShortString(text, i)
            out[#out + 1] = ' '
        elseif c == '`' then
            i = Lexer.skipBacktick(text, i)
            out[#out + 1] = ' '
        elseif c == '[' then
            local e = Lexer.skipLongBracket(text, i)
            if e then
                i = e
                out[#out + 1] = ' '
            else
                out[#out + 1] = c
                i = i + 1
            end
        elseif c == '-' and text:sub(i + 1, i + 1) == '-' then
            i = Lexer.skipComment(text, i)
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

---@param text string?
---@param name string?
---@return boolean
function DocType.textReferencesName(text, name)
    if not text or not name or name == '' then return false end
    local stripped = DocType.stripQuotedText(text)
    local escaped = name:gsub('[%^%$%(%)%%%.%[%]%*%+%-%?]', '%%%1')
    return stripped:find('%f[%w_]' .. escaped .. '%f[^%w_]') ~= nil
end

---@param prefix string
---@return boolean
function DocType.startsFunctionType(prefix)
    local trimmed = prefix:gsub('^%s+', '')
    return trimmed:match('^fun%f[^%w_]') ~= nil
        or trimmed:match('^async%s+fun%f[^%w_]') ~= nil
end

---@param text string
---@return string?
function DocType.typePrefix(text)
    local depth = 0
    local n = #text
    local i = 1
    local inFunReturn = false
    while i <= n do
        local c = text:sub(i, i)
        if c == '"' or c == "'" then
            i = Lexer.skipShortString(text, i)
        elseif c == '`' then
            i = Lexer.skipBacktick(text, i)
        elseif c == '[' then
            local e = Lexer.skipLongBracket(text, i)
            if e then
                i = e
            else
                depth = depth + 1
                i = i + 1
            end
        else
            if c == '(' or c == '[' or c == '{' or c == '<' then
                depth = depth + 1
                i = i + 1
            elseif c == ')' or c == ']' or c == '}' or c == '>' then
                if depth > 0 then depth = depth - 1 end
                i = i + 1
            elseif c == ':' and depth == 0 and not inFunReturn then
                if DocType.startsFunctionType(text:sub(1, i - 1)) then
                    inFunReturn = true
                end
                i = i + 1
            elseif (c == ' ' or c == '\t') and depth == 0 then
                local j = i
                while j <= n and (text:sub(j, j) == ' ' or text:sub(j, j) == '\t') do
                    j = j + 1
                end
                local prevC = text:sub(i - 1, i - 1)
                local nextC = text:sub(j, j)
                local continues = nextC == '|' or nextC == '&'
                    or prevC == '|' or prevC == '&'
                    or (inFunReturn and prevC == ':')
                if continues then
                    i = j
                else
                    break
                end
            else
                i = i + 1
            end
        end
    end
    local typ = text:sub(1, i - 1):gsub('%s+$', '')
    if typ == '' then return nil end
    return typ
end

-- ============================================================================
-- 3. DocTags：LuaDoc 标签、参数、重载与泛型
-- ============================================================================
local DocTags = {}
---@param params string?
---@return string?
function DocTags.firstParamName(params)
    return (params or ''):match('^%s*([%w_]+)')
end

---@param params string
---@return string
function DocTags.stripFirstParam(params)
    local firstComma = params:find(',')
    if firstComma then
        local rest = params:sub(firstComma + 1)
        rest = rest:gsub('^%s+', '')
        return rest
    else
        return ''
    end
end

---@param params string?
---@return string[]
function DocTags.paramNames(params)
    local names = {}
    for p in (params or ''):gmatch('[%w_]+') do
        names[#names + 1] = p
    end
    return names
end

---@param line string
---@return string? params
---@return string? ret
---@return string? generics
---@return integer? open
function DocTags.overloadParts(line)
    local funStart = line:find('fun', 1, true)
    if not funStart then return nil end
    local n = #line
    local pos = funStart + 3
    while pos <= n and line:sub(pos, pos):match('%s') do
        pos = pos + 1
    end
    local generics ---@type string?
    if line:sub(pos, pos) == '<' then
        local depth = 0
        local start = pos + 1
        local i = pos
        while i <= n do
            local c = line:sub(i, i)
            if c == '<' then
                depth = depth + 1
            elseif c == '>' then
                depth = depth - 1
                if depth == 0 then
                    generics = line:sub(start, i - 1)
                    pos = i + 1
                    break
                end
            end
            i = i + 1
        end
        if not generics then return nil end
        while pos <= n and line:sub(pos, pos):match('%s') do
            pos = pos + 1
        end
    end
    if line:sub(pos, pos) ~= '(' then
        local foundOpen = line:find('(', pos, true)
        if not foundOpen then return nil end
        pos = foundOpen
    end
    local open = pos
    local close = Lexer.findMatchingParen(line, open)
    if not close then return nil end
    local params = line:sub(open + 1, close - 1)
    local ret = line:sub(close + 1):match('^%s*:%s*(.-)%s*$')
    return params, ret, generics, open
end

---@param params string
---@return string first
---@return string rest
function DocTags.splitFirstOverloadParam(params)
    local depth = 0
    local quote
    for i = 1, #params do
        local c = params:sub(i, i)
        if quote then
            if c == quote and params:sub(i - 1, i - 1) ~= '\\' then
                quote = nil
            end
        elseif c == '"' or c == "'" then
            quote = c
        elseif c == '(' or c == '{' or c == '[' then
            depth = depth + 1
        elseif c == ')' or c == '}' or c == ']' then
            depth = depth - 1
        elseif c == ',' and depth == 0 then
            local rest = params:sub(i + 1):gsub('^%s+', '')
            return params:sub(1, i - 1), rest
        end
    end
    return params, ''
end

---@param line string
---@param receiverName string
---@param receiverType string?
---@param overloadReturnType string?
---@return string
function DocTags.normalizeOverloadLine(line, receiverName, receiverType, overloadReturnType)
    if not receiverType then return line end
    local params, ret, _, open = DocTags.overloadParts(line)
    if not params or not open then return line end

    local first, rest = DocTags.splitFirstOverloadParam(params)
    local firstName = first:match('^%s*([%w_]+)')
    if firstName == 'self' or firstName == 'cls' then
        first = firstName .. ': ' .. receiverType
    else
        first = receiverName .. ': ' .. receiverType
        rest = params
    end
    local normalized = first
    if rest ~= '' then normalized = normalized .. ', ' .. rest end
    local prefix = line:sub(1, open)
    ret = overloadReturnType or ret
    return prefix .. normalized .. ')' .. (ret and ': ' .. ret or '')
end

---@param spec SimpleClassPlugin.GenericSpec
---@return string
function DocTags.genericSpecText(spec)
    return spec.bound and (spec.name .. ': ' .. spec.bound) or spec.name
end

---@param specs SimpleClassPlugin.GenericSpec[]?
---@return string
function DocTags.genericSpecListText(specs)
    local parts = {}
    for _, spec in ipairs(specs or {}) do
        parts[#parts + 1] = DocTags.genericSpecText(spec)
    end
    return table.concat(parts, ', ')
end

---@param docs string[]?
---@param classGenericSpecs SimpleClassPlugin.GenericSpec[]?
---@return SimpleClassPlugin.GenericSpec[]
function DocTags.missingGenericSpecs(docs, classGenericSpecs)
    if not classGenericSpecs or #classGenericSpecs == 0 then
        return {}
    end
    local declared = {}
    for _, spec in ipairs(DocTags.genericSpecs(docs or {})) do
        declared[spec.name] = true
    end
    local missing = {}
    for _, spec in ipairs(classGenericSpecs) do
        if not declared[spec.name] then
            missing[#missing + 1] = spec
        end
    end
    return missing
end

---@param line string
---@return string?
function DocTags.docLineTypeText(line)
    local tag, rest = line:match('^%-%-%-@([%w_]+)%s*(.*)$')
    if not tag or tag == 'generic' then
        return nil
    end
    if tag == 'param' then
        rest = rest:gsub('^%S+%s*', '')
    end
    if rest == '' then
        return nil
    end
    return rest
end

---@param docs string[]?
---@param classGenericSpecs SimpleClassPlugin.GenericSpec[]?
---@return SimpleClassPlugin.GenericSpec[]
function DocTags.missingReferencedGenerics(docs, classGenericSpecs)
    local missing = DocTags.missingGenericSpecs(docs, classGenericSpecs)
    if #missing == 0 then return missing end
    local used = {}
    ---@return nil
    local function markBoundDependencies()
        local changed = true
        while changed do
            changed = false
            for _, spec in ipairs(missing) do
                if used[spec.name] and spec.bound then
                    for _, dep in ipairs(missing) do
                        if not used[dep.name]
                            and DocType.textReferencesName(spec.bound, dep.name) then
                            used[dep.name] = true
                            changed = true
                        end
                    end
                end
            end
        end
    end
    for _, line in ipairs(docs or {}) do
        local typeText = DocTags.docLineTypeText(line)
        if typeText then
            for _, spec in ipairs(missing) do
                if not used[spec.name]
                    and DocType.textReferencesName(typeText, spec.name) then
                    used[spec.name] = true
                end
            end
        end
    end
    -- 已写入方法文档的泛型约束（如 V: K）也可能依赖缺失的类泛型。
    for _, spec in ipairs(DocTags.genericSpecs(docs or {})) do
        if spec.bound then
            for _, dep in ipairs(missing) do
                if not used[dep.name]
                    and DocType.textReferencesName(spec.bound, dep.name) then
                    used[dep.name] = true
                end
            end
        end
    end
    markBoundDependencies()
    local result = {}
    for _, spec in ipairs(missing) do
        if used[spec.name] then
            result[#result + 1] = spec
        end
    end
    return result
end

---@param docs string[]?
---@return string?
function DocTags.methodReturn(docs)
    for _, dl in ipairs(docs or {}) do
        local ret = dl:match('^%-%-%-@return%s+([%S]+)')
        if ret then return ret end
    end
    return nil
end

---@param docs string[]?
---@return table<string, string>
function DocTags.paramTypes(docs)
    local types = {}
    for _, line in ipairs(docs or {}) do
        local name, rest = line:match('^%-%-%-@param%s+([%w_]+)%s+(.*)$')
        local optional = false
        if not name then
            name, rest = line:match('^%-%-%-@param%s+([%w_]+)%?%s+(.*)$')
            optional = name ~= nil
        end
        if name and rest then
            local typ = DocType.typePrefix(rest)
            if typ then
                if optional and typ ~= 'nil' then
                    if typ:find('[%s%(%)]') or typ:find('|') then
                        typ = '(' .. typ .. ')'
                    end
                    typ = typ .. '|nil'
                end
                types[name] = typ
            end
        end
    end
    return types
end

---@param docs string[]?
---@param name string
---@return boolean
function DocTags.hasParamDoc(docs, name)
    for _, line in ipairs(docs or {}) do
        local docName = line:match('^%-%-%-@param%s+([%w_]+)%s')
        if docName == name then
            return true
        end
        docName = line:match('^%-%-%-@param%s+([%w_]+)%?%s')
        if docName == name then
            return true
        end
    end
    return false
end

---@param lines string[]?
---@return SimpleClassPlugin.GenericSpec[]
function DocTags.genericSpecs(lines)
    local specs = {}
    local seen = {}
    ---@param name string?
    ---@param bound string?
    ---@return nil
    local function add(name, bound)
        if name and name ~= '' and not seen[name] then
            seen[name] = true
            specs[#specs + 1] = { name = name, bound = bound }
        end
    end
    for _, line in ipairs(lines or {}) do
        local rest = line:match('^%-%-%-@generic%s+(.+)$')
        if rest then
            local i = 1
            local n = #rest
            while i <= n do
                while i <= n and rest:sub(i, i):match('[%s,]') do
                    i = i + 1
                end
                if i > n then break end
                local name = rest:match('^([%a_][%w_]*)', i)
                if not name then break end
                i = i + #name
                while i <= n and rest:sub(i, i):match('%s') do
                    i = i + 1
                end
                local bound
                if rest:sub(i, i) == ':' then
                    i = i + 1
                    while i <= n and rest:sub(i, i):match('%s') do
                        i = i + 1
                    end
                    local start = i
                    local depth = 0
                    local quote
                    while i <= n do
                        local ch = rest:sub(i, i)
                        if quote then
                            if ch == quote and rest:sub(i - 1, i - 1) ~= '\\' then
                                quote = nil
                            end
                        elseif ch == '"' or ch == "'" then
                            quote = ch
                        elseif ch == '(' or ch == '[' or ch == '{' or ch == '<' then
                            depth = depth + 1
                        elseif ch == ')' or ch == ']' or ch == '}' or ch == '>' then
                            if depth > 0 then depth = depth - 1 end
                        elseif ch == ',' and depth == 0 then
                            break
                        end
                        i = i + 1
                    end
                    bound = rest:sub(start, i - 1):gsub('^%s+', ''):gsub('%s+$', '')
                    if bound == '' then bound = nil end
                end
                while i <= n do
                    local ch = rest:sub(i, i)
                    if ch == ',' then
                        i = i + 1
                        break
                    end
                    i = i + 1
                end
                add(name, bound)
            end
        end
    end
    return specs
end

---@param lines string[]?
---@return string[]
function DocTags.genericNames(lines)
    local names = {}
    for _, spec in ipairs(DocTags.genericSpecs(lines)) do
        names[#names + 1] = spec.name
    end
    return names
end

-- ============================================================================
-- 4. Body：Lua 方法体词法与块结构分析
-- ============================================================================
local Body = {}
---@param body string
---@return SimpleClassPlugin.Token[]
function Body.tokenize(body)
    local tokens = {}
    local i = 1
    local n = #body
    local line = 1
    while i <= n do
        local c = body:sub(i, i)
        if c == '\n' then
            line = line + 1
            i = i + 1
        elseif c == ' ' or c == '\t' or c == '\r' or c == '\f' or c == '\v' then
            i = i + 1
        elseif c == '-' and body:sub(i + 1, i + 1) == '-' then
            local e = Lexer.skipComment(body, i)
            line = line + Lexer.countNewlines(body:sub(i, e - 1))
            i = e
        elseif c == '"' or c == "'" then
            local startLine = line
            local startPos = i
            local e = Lexer.skipShortString(body, i)
            line = line + Lexer.countNewlines(body:sub(i, e - 1))
            tokens[#tokens + 1] = {
                kind = 'string', value = 'string', line = startLine,
                start = startPos, finish = math.min(e - 1, n),
            }
            i = e
        elseif c == '[' and (body:sub(i + 1, i + 1) == '[' or body:sub(i + 1, i + 1) == '=') then
            local e = Lexer.skipLongBracket(body, i)
            if e then
                local startLine = line
                local startPos = i
                line = line + Lexer.countNewlines(body:sub(i, e - 1))
                tokens[#tokens + 1] = {
                    kind = 'string', value = 'string', line = startLine,
                    start = startPos, finish = math.min(e - 1, n),
                }
                i = e
            else
                tokens[#tokens + 1] = {
                    kind = 'symbol', value = '[', line = line,
                    start = i, finish = i,
                }
                i = i + 1
            end
        elseif c:match('[%a_]') then
            local word = body:match('^[%a_][%w_]*', i)
            tokens[#tokens + 1] = {
                kind = 'word', value = word, line = line,
                start = i, finish = i + #word - 1,
            }
            i = i + #word
        elseif c:match('%d') or (c == '.' and body:sub(i + 1, i + 1):match('%d')) then
            local rest = body:sub(i)
            local num = rest:match('^0[xX][%x%.]+[pP][%+%-]?%d+')
                or rest:match('^0[xX][%x%.]+')
                or rest:match('^%d+%.?%d*[eE][%+%-]?%d+')
                or rest:match('^%d+%.?%d*')
                or rest:match('^%.%d+[eE][%+%-]?%d+')
                or rest:match('^%.%d+')
            if num and num ~= '' then
                tokens[#tokens + 1] = {
                    kind = 'number', value = num, line = line,
                    start = i, finish = i + #num - 1,
                }
                i = i + #num
            else
                tokens[#tokens + 1] = {
                    kind = 'symbol', value = c, line = line,
                    start = i, finish = i,
                }
                i = i + 1
            end
        else
            tokens[#tokens + 1] = {
                kind = 'symbol', value = c, line = line,
                start = i, finish = i,
            }
            i = i + 1
        end
    end
    return tokens
end

---@param tokens SimpleClassPlugin.Token[]
---@param openIdx integer
---@param openChar string
---@param closeChar string
---@return integer?
function Body.findMatchingToken(tokens, openIdx, openChar, closeChar)
    local depth = 0
    local i = openIdx
    while i <= #tokens do
        local tok = tokens[i]
        if tok.kind == 'symbol' then
            if tok.value == openChar then
                depth = depth + 1
            elseif tok.value == closeChar then
                depth = depth - 1
                if depth == 0 then return i end
            end
        end
        i = i + 1
    end
    return nil
end

---@param tok SimpleClassPlugin.Token?
---@return string?
function Body.blockKind(tok)
    if tok and tok.kind == 'word' then
        local v = tok.value
        if v == 'if' or v == 'do' or v == 'function' or v == 'repeat' then
            return v
        end
    end
    return nil
end

---@param tokens SimpleClassPlugin.Token[]
---@param startIdx integer
---@return integer?
function Body.findBlockEnd(tokens, startIdx)
    local kind = Body.blockKind(tokens[startIdx])
    if not kind then return nil end
    local stack = { kind }
    local i = startIdx + 1
    while i <= #tokens do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'if' or v == 'do' or v == 'function' or v == 'repeat' then
                stack[#stack + 1] = v
            elseif v == 'end' then
                if stack[#stack] ~= 'repeat' then
                    stack[#stack] = nil
                    if #stack == 0 then return i end
                end
            elseif v == 'until' then
                if stack[#stack] == 'repeat' then
                    stack[#stack] = nil
                    if #stack == 0 then return i end
                end
            end
        end
        i = i + 1
    end
    return nil
end

---@param tokens SimpleClassPlugin.Token[]
---@param startIdx integer
---@return integer?
function Body.findLoopEnd(tokens, startIdx)
    local i = startIdx + 1
    while i <= #tokens do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'do' then
                return Body.findBlockEnd(tokens, i)
            elseif v == 'function' or v == 'if' or v == 'repeat' then
                local e = Body.findBlockEnd(tokens, i)
                if not e then return nil end
                i = e
            end
        end
        i = i + 1
    end
    return nil
end

---@param tokens SimpleClassPlugin.Token[]
---@param ifIdx integer
---@param endIdx integer
---@return SimpleClassPlugin.Range[]? branches
---@return boolean hasElse
function Body.splitIfBranches(tokens, ifIdx, endIdx)
    local branches = {}
    local hasElse = false
    local branchStart = ifIdx + 1
    local i = ifIdx + 1
    while i < endIdx do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'if' or v == 'do' or v == 'function' or v == 'repeat' then
                local e = Body.findBlockEnd(tokens, i)
                if not e then return nil, false end
                i = e
            elseif v == 'elseif' or v == 'else' then
                branches[#branches + 1] = { branchStart, i - 1 }
                if v == 'else' then hasElse = true end
                branchStart = i + 1
            end
        end
        i = i + 1
    end
    branches[#branches + 1] = { branchStart, endIdx - 1 }
    return branches, hasElse
end

---跨行表达式续行时，位于行尾或行首仍表示表达式未结束的符号。
---@type table<string, boolean>
Body.CONTINUATION_SYMBOLS = {
    ['.'] = true, ['['] = true, ['('] = true, [':'] = true, [','] = true,
    ['+'] = true, ['-'] = true, ['*'] = true, ['/'] = true, ['%'] = true, ['^'] = true,
    ['='] = true, ['~'] = true, ['<'] = true, ['>'] = true, ['&'] = true, ['|'] = true,
}

---@param tokens SimpleClassPlugin.Token[]
---@param startIdx integer
---@param endIdx integer
---@return boolean
function Body.blockAlwaysReturns(tokens, startIdx, endIdx)
    local i = startIdx
    while i <= endIdx do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'return' then
                return true
            elseif v == 'if' then
                local e = Body.findBlockEnd(tokens, i)
                if not e or e > endIdx then return false end
                local branches, hasElse = Body.splitIfBranches(tokens, i, e)
                if branches and hasElse then
                    local allReturn = true
                    for _, br in ipairs(branches) do
                        if not Body.blockAlwaysReturns(tokens, br[1], br[2]) then
                            allReturn = false
                            break
                        end
                    end
                    if allReturn then return true end
                end
                i = e + 1
            elseif v == 'do' then
                local e = Body.findBlockEnd(tokens, i)
                if not e or e > endIdx then return false end
                if Body.blockAlwaysReturns(tokens, i + 1, e - 1) then return true end
                i = e + 1
            elseif v == 'while' or v == 'for' then
                local e = Body.findLoopEnd(tokens, i)
                if not e or e > endIdx then return false end
                i = e + 1
            elseif v == 'repeat' then
                local e = Body.findBlockEnd(tokens, i)
                if not e or e > endIdx then return false end
                if Body.blockAlwaysReturns(tokens, i + 1, e - 1) then return true end
                i = e + 1
            elseif v == 'function' then
                local e = Body.findBlockEnd(tokens, i)
                if not e or e > endIdx then return false end
                i = e + 1
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    return false
end

---@param tokens SimpleClassPlugin.Token[]
---@param unsafe table<string, boolean>
---@param eqIdx integer
---@return nil
local function markAssignmentBefore(tokens, unsafe, eqIdx)
    local j = eqIdx - 1
    while j >= 1 do
        local t = tokens[j]
        if t.kind ~= 'word' then break end
        local prev = tokens[j - 1]
        if not (prev and prev.kind == 'symbol'
            and (prev.value == '.' or prev.value == ':')) then
            unsafe[t.value] = true
        end
        if prev and prev.kind == 'symbol' and prev.value == ',' then
            j = j - 2
        else
            break
        end
    end
end

---@param tokens SimpleClassPlugin.Token[]
---@return table<string, boolean>
function Body.unsafeNames(tokens)
    local unsafe = {}
    local n = #tokens
    for i = 1, n do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'local' then
                local j = i + 1
                if tokens[j] and tokens[j].kind == 'word' and tokens[j].value == 'function' then
                    j = j + 1
                    if tokens[j] and tokens[j].kind == 'word' then
                        unsafe[tokens[j].value] = true
                    end
                else
                    while j <= n and tokens[j].kind == 'word' do
                        unsafe[tokens[j].value] = true
                        j = j + 1
                        if tokens[j] and tokens[j].kind == 'symbol' and tokens[j].value == ',' then
                            j = j + 1
                        else
                            break
                        end
                    end
                end
            elseif v == 'for' then
                local j = i + 1
                while j <= n do
                    local t = tokens[j]
                    if t.kind == 'word' then
                        if t.value == 'in' then break end
                        unsafe[t.value] = true
                    elseif t.kind == 'symbol' and t.value == '=' then
                        break
                    elseif not (t.kind == 'symbol' and t.value == ',') then
                        break
                    end
                    j = j + 1
                end
            end
        elseif tok.kind == 'symbol' and tok.value == '=' then
            local prev = tokens[i - 1]
            local nextTok = tokens[i + 1]
            local isComparison = (prev and prev.kind == 'symbol' and prev.value == '=')
                or (nextTok and nextTok.kind == 'symbol' and nextTok.value == '=')
            if not isComparison then
                markAssignmentBefore(tokens, unsafe, i)
            end
        end
    end
    return unsafe
end

---@param body string
---@return SimpleClassPlugin.Token[][] returns
---@return SimpleClassPlugin.Token[] tokens
function Body.returns(body)
    local tokens = Body.tokenize(body)
    local stack = {}
    local returns = {}
    local functionDepth = 0
    local i = 1
    while i <= #tokens do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'function' then
                stack[#stack + 1] = { kind = 'function' }
                functionDepth = functionDepth + 1
            elseif v == 'if' then
                stack[#stack + 1] = { kind = 'if' }
            elseif v == 'for' or v == 'while' then
                stack[#stack + 1] = { kind = 'loop', hasDo = false }
            elseif v == 'do' then
                local top = stack[#stack]
                if top and top.kind == 'loop' and not top.hasDo then
                    top.hasDo = true
                else
                    stack[#stack + 1] = { kind = 'do' }
                end
            elseif v == 'repeat' then
                stack[#stack + 1] = { kind = 'repeat' }
            elseif v == 'until' then
                if stack[#stack] and stack[#stack].kind == 'repeat' then
                    stack[#stack] = nil
                end
            elseif v == 'end' then
                local top = stack[#stack]
                if top then
                    stack[#stack] = nil
                    if top.kind == 'function' then
                        functionDepth = functionDepth - 1
                    end
                end
            elseif v == 'return' and functionDepth == 0 then
                local expr = {}
                local j = i + 1
                local depth = 0
                local endedByLine = false
                while j <= #tokens do
                    local t = tokens[j]
                    if t.line ~= tok.line then
                        endedByLine = true
                        break
                    end
                    if depth == 0 then
                        if t.kind == 'symbol' and t.value == ';' then break end
                        if t.kind == 'word' and (t.value == 'end'
                            or t.value == 'else' or t.value == 'elseif'
                            or t.value == 'until') then
                            break
                        end
                    end
                    if t.kind == 'symbol' and (t.value == '(' or t.value == '['
                        or t.value == '{') then
                        depth = depth + 1
                    elseif t.kind == 'symbol' and (t.value == ')' or t.value == ']'
                        or t.value == '}') then
                        if depth > 0 then depth = depth - 1 end
                    end
                    expr[#expr + 1] = t
                    j = j + 1
                end
                if depth > 0 then
                    expr = {}
                elseif endedByLine and j <= #tokens then
                    local nextTok = tokens[j]
                    local continues = nextTok.kind == 'symbol'
                        and Body.CONTINUATION_SYMBOLS[nextTok.value] == true
                    if not continues and nextTok.kind == 'word' then
                        continues = nextTok.value == 'and' or nextTok.value == 'or'
                    end
                    if not continues and #expr > 0 then
                        local prev = expr[#expr]
                        if prev.kind == 'symbol'
                            and Body.CONTINUATION_SYMBOLS[prev.value] == true then
                            continues = true
                        elseif prev.kind == 'word' and (
                            prev.value == 'and' or prev.value == 'or') then
                            continues = true
                        end
                    end
                    if continues then expr = {} end
                end
                returns[#returns + 1] = expr
            end
        end
        i = i + 1
    end
    return returns, tokens
end

---@param body string
---@param open integer
---@param close integer
---@return string[]
function Body.splitCallArgs(body, open, close)
    local args = {}
    local round, curly, square = 0, 0, 0
    local start = open
    local limit = close
    if limit > #body then limit = #body end
    local i = open
    while i <= limit do
        local pos = body:find(ARG_SPECIALS, i)
        if not pos or pos > limit then break end
        local c = body:sub(pos, pos)
        if c == '"' or c == "'" then
            i = Lexer.skipShortString(body, pos)
        elseif c == '[' then
            local e = Lexer.skipLongBracket(body, pos)
            if e then
                i = e
            else
                square = square + 1
                i = pos + 1
            end
        elseif c == '-' then
            if body:sub(pos + 1, pos + 1) == '-' then
                i = Lexer.skipComment(body, pos)
            else
                i = pos + 1
            end
        elseif c == '(' then
            round = round + 1
            i = pos + 1
        elseif c == ')' then
            if round > 0 then round = round - 1 end
            i = pos + 1
        elseif c == '{' then
            curly = curly + 1
            i = pos + 1
        elseif c == '}' then
            if curly > 0 then curly = curly - 1 end
            i = pos + 1
        elseif c == ']' then
            if square > 0 then square = square - 1 end
            i = pos + 1
        elseif c == ',' and round == 0 and curly == 0 and square == 0 then
            args[#args + 1] = body:sub(start, pos - 1)
            start = pos + 1
            i = pos + 1
        else
            i = pos + 1
        end
    end
    if close >= start then
        args[#args + 1] = body:sub(start, close)
    end
    return args
end

---@param tokens SimpleClassPlugin.Token[]
---@param idx integer
---@return boolean
function Body.isMemberAccess(tokens, idx)
    local prev = tokens[idx - 1]
    return prev ~= nil and prev.kind == 'symbol'
        and (prev.value == '.' or prev.value == ':')
end

---@param body string
---@param name string
---@return string[][]
function Body.collectSuperCalls(body, name)
    local calls = {}
    local tokens = Body.tokenize(body)
    local i = 1
    while i <= #tokens do
        local tok = tokens[i]
        local argsOpen ---@type integer?
        local skipSelf = false

        -- super(Cls, self):name(args) / super():name(args)
        if tok.kind == 'word' and tok.value == 'super'
            and not Body.isMemberAccess(tokens, i) then
            local openIdx = i + 1
            local openTok = tokens[openIdx]
            if openTok and openTok.kind == 'symbol' and openTok.value == '(' then
                local closeIdx = Body.findMatchingToken(tokens, openIdx, '(', ')')
                if closeIdx then
                    local validReceiver = closeIdx == openIdx + 1
                    if closeIdx == openIdx + 4 then
                        local arg1 = tokens[openIdx + 1]
                        local comma = tokens[openIdx + 2]
                        local selfTok = tokens[openIdx + 3]
                        validReceiver = arg1 ~= nil and arg1.kind == 'word'
                            and comma ~= nil and comma.kind == 'symbol' and comma.value == ','
                            and selfTok ~= nil and selfTok.kind == 'word'
                            and selfTok.value == 'self'
                    end
                    if validReceiver then
                        local colon = tokens[closeIdx + 1]
                        local methodTok = tokens[closeIdx + 2]
                        local callOpen = tokens[closeIdx + 3]
                        if colon and colon.kind == 'symbol' and colon.value == ':'
                            and methodTok and methodTok.kind == 'word'
                            and methodTok.value == name
                            and callOpen and callOpen.kind == 'symbol'
                            and callOpen.value == '(' then
                            argsOpen = closeIdx + 3
                        end
                    end
                end
            end
        end

        -- Parent:name(args) / Parent.name(self, args...)
        if not argsOpen and tok.kind == 'word'
            and tok.value ~= 'self' and tok.value ~= 'super'
            and not Body.isMemberAccess(tokens, i) then
            local sep = tokens[i + 1]
            local methodTok = tokens[i + 2]
            local callOpen = tokens[i + 3]
            if sep and sep.kind == 'symbol' and (sep.value == ':' or sep.value == '.')
                and methodTok and methodTok.kind == 'word' and methodTok.value == name
                and callOpen and callOpen.kind == 'symbol' and callOpen.value == '(' then
                if sep.value == ':' then
                    argsOpen = i + 3
                else
                    local selfTok = tokens[i + 4]
                    local commaTok = tokens[i + 5]
                    if selfTok and selfTok.kind == 'word' and selfTok.value == 'self'
                        and commaTok and commaTok.kind == 'symbol' and commaTok.value == ',' then
                        argsOpen = i + 3
                        skipSelf = true
                    end
                end
            end
        end

        if argsOpen then
            local closeIdx = Body.findMatchingToken(tokens, argsOpen, '(', ')')
            if closeIdx then
                local args = Body.splitCallArgs(body,
                    tokens[argsOpen].finish + 1, tokens[closeIdx].start - 1)
                if skipSelf and args[1] and args[1]:match('^%s*self%s*$') then
                    table.remove(args, 1)
                end
                calls[#calls + 1] = args
                i = closeIdx + 1
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    return calls
end

---@param body string
---@return string[][]
function Body.collectConstructorSuperCalls(body)
    local calls = {}
    local tokens = Body.tokenize(body)
    local i = 1
    while i <= #tokens do
        local tok = tokens[i]
        if tok.kind == 'word' and tok.value == 'super'
            and not Body.isMemberAccess(tokens, i) then
            local open1 = tokens[i + 1]
            local close1 = tokens[i + 2]
            local open2 = tokens[i + 3]
            if open1 and open1.kind == 'symbol' and open1.value == '('
                and close1 and close1.kind == 'symbol' and close1.value == ')'
                and open2 and open2.kind == 'symbol' and open2.value == '(' then
                local closeIdx = Body.findMatchingToken(tokens, i + 3, '(', ')')
                if closeIdx then
                    calls[#calls + 1] = Body.splitCallArgs(body,
                        tokens[i + 3].finish + 1, tokens[closeIdx].start - 1)
                    i = closeIdx + 1
                else
                    i = i + 1
                end
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    return calls
end

-- ============================================================================
-- 5. Syntax：DSL 块解析与方法表提取
-- ============================================================================
local Syntax = {}
---@param body string
---@param i integer
---@param trivia? SimpleClassPlugin.ParseTrivia
---@return integer
function Syntax.skipTrivia(body, i, trivia)
    local n = #body
    while i <= n do
        local c = body:sub(i, i)
        if c:match('%s') or c == ';' or c == ',' then
            i = i + 1
        elseif c == '-' and body:sub(i + 1, i + 1) == '-' then
            if trivia then
                local cl = body:sub(i)
                local ce = cl:find('\n', 1, true) or (#cl + 1)
                local lineTxt = (cl:sub(1, ce - 1)):gsub('^%s+', '')
                if lineTxt:match('^%-%-%-@field') then
                    trivia.fields[#trivia.fields + 1] = lineTxt
                elseif lineTxt:match('^%-%-%-@generic%s') then
                    local lineStart = i
                    while lineStart > 1 and body:sub(lineStart - 1, lineStart - 1) ~= '\n' do
                        lineStart = lineStart - 1
                    end
                    trivia.generics[#trivia.generics + 1] = {
                        text = lineTxt,
                        start = lineStart,
                    }
                end
            end
            i = Lexer.skipComment(body, i)
        else
            break
        end
    end
    return i
end

---拆分 `get.props` / `set.props` 字段前缀，返回属性名与访问器种类。
---@param rawName string
---@return string name
---@return 'get'|'set'|nil accessor
function Syntax.splitAccessor(rawName)
    local name = rawName:match('^get%.(.+)$')
    if name then return name, 'get' end
    name = rawName:match('^set%.(.+)$')
    if name then return name, 'set' end
    return rawName, nil
end

---@param text string
---@param startPos integer
---@return SimpleClassPlugin.ClassBlock?
function Syntax.parseClassBlock(text, startPos)
    local n = #text
    local pos = startPos
    local classKwEnd = pos + 4
    local restStart = classKwEnd + 1
    while restStart <= n and text:sub(restStart, restStart):match('%s') do
        restStart = restStart + 1
    end
    local classQuote = text:sub(restStart, restStart)
    if restStart > n or (classQuote ~= '"' and classQuote ~= "'") then
        return nil
    end
    local nameStart = restStart + 1
    local nameEnd = text:find(classQuote, nameStart, true)
    if not nameEnd then return nil end
    local className = text:sub(nameStart, nameEnd - 1)
    pos = nameEnd + 1
    local parentName ---@type string?
    local implementsList = {}
    local braceStart ---@type integer?
    local impKwStart ---@type integer?
    local impFin ---@type integer?

    while true do
        pos = Syntax.skipTrivia(text, pos)

        local extStart, extEnd, extQuote = text:find("^:%s*extends?%s*([\"'])", pos)
        if extStart then
            local pnameStart = extEnd + 1
            local pnameEnd = text:find(extQuote, pnameStart, true)
            if not pnameEnd then return nil end
            parentName = text:sub(pnameStart, pnameEnd - 1)
            pos = pnameEnd + 1
        else
            local impStart, impEnd, impKeyword = text:find('^:%s*([%a_]+)%s*%(', pos)
            if impStart and (impKeyword == 'implements' or impKeyword == 'impl') then
                -- implements 关键字起点（跳过冒号与空白），供诊断定位到原始 implements(...) 块
                local k = impStart + 1
                while text:sub(k, k):match('%s') do k = k + 1 end
                impKwStart = impKwStart or k
                pos = impEnd + 1
                while pos <= n do
                    local c = text:sub(pos, pos)
                    if c == ')' then
                        impFin = pos
                        pos = pos + 1
                        break
                    elseif c == '-' and text:sub(pos + 1, pos + 1) == '-' then
                        pos = Lexer.skipComment(text, pos)
                    elseif c:match('[%w_]') then
                        local iend = text:find('[%s,)]', pos)
                        if iend then
                            local iname = text:sub(pos, iend - 1)
                            implementsList[#implementsList + 1] = iname
                            pos = iend
                        else
                            break
                        end
                    else
                        pos = pos + 1
                    end
                end
            else
                -- Short form: `class "Child" : Base { ... }`.
                local shortStart, shortEnd, shortParent, shortBrace = text:find(
                    '^:%s*([%w_]+)%s*()', pos)
                if shortStart and text:sub(shortBrace, shortBrace) == '{' then
                    parentName = shortParent
                    braceStart = shortBrace
                end
                break
            end
        end
    end
    braceStart = braceStart or text:find('{', pos)
    if not braceStart then return nil end
    local braceEnd = Lexer.findBraceEnd(text, braceStart)
    if not braceEnd then return nil end
    return {
        className = className,
        parentName = parentName,
        implementsList = implementsList,
        startPos = startPos,
        finish = braceEnd,
        body = text:sub(braceStart + 1, braceEnd - 1),
        braceStart = braceStart,
        implementsKwStart = impKwStart,
        implementsFinish = impFin,
    }
end

---@param text string
---@param classStart integer
---@return boolean
function Syntax.classResultIsRhs(text, classStart)
    local lineStart = classStart
    while lineStart > 1 and text:sub(lineStart - 1, lineStart - 1) ~= '\n' do
        lineStart = lineStart - 1
    end
    local prefix = text:sub(lineStart, classStart - 1):gsub('%s+$', '')
    if prefix == '' then return false end
    if prefix:match('[=,(%[%{]%s*$') then return true end
    if prefix:match('%f[%w_]return%s*$')
    or prefix:match('%f[%w_]and%s*$')
    or prefix:match('%f[%w_]or%s*$')
    or prefix:match('%f[%w_]not%s*$') then
        return true
    end
    return false
end

---Lua 元方法名到 LuaLS `@operator` 名称的映射；空字符串表示无对应操作符拼写。
---@type table<string, string>
Syntax.OP_FROM_META = {
    __add = 'add', __sub = 'sub', __mul = 'mul', __div = 'div', __mod = 'mod',
    __pow = 'pow', __idiv = 'idiv', __band = 'band', __bor = 'bor', __bxor = 'bxor',
    __shl = 'shl', __shr = 'shr', __concat = 'concat', __unm = 'unm',
    __bnot = 'bnot', __len = 'len', __call = 'call',
    __eq = '', __lt = '', __le = '', __tostring = '', __index = '',
    __newindex = '', __gc = '', __mode = '', __metatable = '', __name = '',
    __pairs = '', __ipairs = '', __close = '',
}

---统一分类类体方法，保证解析与方法信息推导使用同一套判定。
---@param name string
---@param isStatic boolean
---@param firstParam string?
---@param isGetter boolean
---@param isSetter boolean
---@return SimpleClassPlugin.MethodKind kind
---@return string? operatorName
function Syntax.classifyMethod(name, isStatic, firstParam, isGetter, isSetter)
    local operatorName = Syntax.OP_FROM_META[name]
    local kind ---@type SimpleClassPlugin.MethodKind
    if name == 'new' then
        kind = 'new'
    elseif name == '__init' or name == 'constructor' then
        kind = 'init'
    elseif operatorName ~= nil then
        kind = 'meta'
    elseif isGetter then
        kind = 'getter'
    elseif isSetter then
        kind = 'setter'
    elseif isStatic and (firstParam == 'cls' or firstParam == 'self') then
        kind = 'class'
    elseif isStatic then
        kind = 'static'
    else
        kind = 'instance'
    end
    return kind, operatorName
end

---@param body string
---@param start integer
---@param aliasNames table<string, boolean>
---@return SimpleClassPlugin.AliasEntry? entry
---@return integer? fieldFinish
function Syntax.parseAliasEntry(body, start, aliasNames)
    local suffix = body:sub(start)
    local prefix, origin, separator, target, open = suffix:match(
        '^([%w_]+)%s*%.%s*([%w_]+)%s*([:.])%s*([%w_]+)%s*%(()')
    local noCall = false
    if not prefix then
        local plainEnd
        prefix, origin, separator, target, plainEnd = suffix:match(
            '^([%w_]+)%s*%.%s*([%w_]+)%s*([:.])%s*([%w_]+)%s*()')
        local tail = plainEnd and suffix:sub(plainEnd) or ''
        if not prefix or separator ~= '.'
        or (tail ~= '' and not tail:match('^%s*[,;}]')) then
            prefix = nil
        else
            noCall = true
        end
    end
    if not prefix or not aliasNames[prefix] then
        local moduleName, moduleOrigin, moduleSeparator, moduleTarget, moduleOpen = suffix:match(
            '^([%w_]+)%s*%.%s*alias%s*%.%s*([%w_]+)%s*([:.])%s*([%w_]+)%s*%(()')
        if not moduleName then
            local moduleEnd
            moduleName, moduleOrigin, moduleSeparator, moduleTarget, moduleEnd = suffix:match(
                '^([%w_]+)%s*%.%s*alias%s*%.%s*([:.])%s*([%w_]+)%s*()')
            local tail = moduleEnd and suffix:sub(moduleEnd) or ''
            if moduleName and (moduleSeparator ~= '.'
                or (tail ~= '' and not tail:match('^%s*[,;}]'))) then
                moduleName = nil
            end
        end
        if not moduleName or not aliasNames[moduleName] then
            return nil
        end
        prefix = moduleName
        origin = moduleOrigin
        separator = moduleSeparator
        target = moduleTarget
        open = moduleOpen
        noCall = open == nil
    end

    local close
    local finish
    if not noCall then
        close = Lexer.findMatchingParen(body, start + open - 2)
        if not close then return nil end
        local args = body:sub(start + open - 1, close - 1)
        if args:match('%S') then return nil end
        finish = Lexer.findFieldEnd(body, close + 1)
    else
        finish = Lexer.findFieldEnd(body, start)
    end
    local before = body:sub(1, start - 1)
    local docs = Lexer.leadingDocs(body, start)
    local isOverride = before:match('^%s*%-%-%-@override%s*$')
        or before:match('\n%s*%-%-%-@override%s*$')
    return {
        origin = origin,
        target = target,
        isStatic = separator == '.',
        start = start,
        finish = close or finish,
        fieldFinish = finish,
        isOverride = isOverride ~= nil,
        docs = docs,
    }, finish
end

---@param text string
---@return table<string, boolean>
function Syntax.findAliasNames(text)
    local names = { alias = true }
    for name in text:gmatch('local%s+([%w_]+)%s*=%s*[%w_%.]+%s*%.%s*alias%f[%W]') do
        names[name] = true
    end
    for name in text:gmatch('local%s+([%w_]+)%s*=%s*require%s*%(%s*["\']simpleclass') do
        names[name] = true
    end
    for name in text:gmatch('local%s+([%w_]+)%s*=%s*require%s*["\']simpleclass') do
        names[name] = true
    end
    return names
end

---@param body string
---@param aliasNames table<string, boolean>?
---@return SimpleClassPlugin.ParseMethodsResult
function Syntax.parseMethods(body, aliasNames)
    local methods = {}
    local fields = {}
    local declareFields = {}
    local classGenerics = {}
    local aliases = {}
    local declaredProperties = {}
    local n = #body
    local tokens = Body.tokenize(body)
    local tokenIndexByStart = {}
    for idx, tok in ipairs(tokens) do
        tokenIndexByStart[tok.start] = idx
    end
    local trivia = {
        fields = declareFields,
        generics = classGenerics,
    }
    local i = 1
    while i <= n do
        i = Syntax.skipTrivia(body, i, trivia)
        if i > n then break end

        local aliasEntry, aliasEnd = Syntax.parseAliasEntry(body, i, aliasNames or {})
        if aliasEntry and aliasEnd then
            aliases[#aliases + 1] = aliasEntry
            i = aliasEnd
        else
        local name, afterFieldStart
        local nameStart, nameFinish
        do
            local n1, p1 = body:match('^([%w_]+)%s*=%s*()', i)
            local n2, p2 = body:match("^%['([^']+)'%]%s*=%s*()", i)
            local n3, p3 = body:match('^%["([^"]+)"%]%s*=%s*()', i)
            if n1 then
                name = n1; afterFieldStart = p1
                nameStart = i; nameFinish = i + #n1 - 1
            elseif n2 then
                name = n2; afterFieldStart = p2
                nameStart = i + 2; nameFinish = nameStart + #n2 - 1
            elseif n3 then
                name = n3; afterFieldStart = p3
                nameStart = i + 2; nameFinish = nameStart + #n3 - 1
            end
        end
        if not name then
            -- 类体中的无键字段是 Lua table 的数组元素。普通数组元素不影响
            -- 后续方法扫描；property.name 则是 simpleclass 的属性声明语法。
            local fieldEnd = Lexer.findFieldEnd(body, i)
            local arrayValue = body:sub(i, fieldEnd - 1)
                :gsub('^%s+', ''):gsub('%s+$', '')
            local propertyName = arrayValue:match('^property%s*%.%s*([%w_]+)$')
            if propertyName then
                declaredProperties[propertyName] = true
            end
            i = fieldEnd
        else

        local commentLines = {}
        local docLines = {}
        local ci = i - 1
        while ci >= 1 do
            while ci >= 1 and (body:sub(ci, ci) == ' ' or body:sub(ci, ci) == '\t') do
                ci = ci - 1
            end
            if ci >= 1 and body:sub(ci, ci) == '\n' then
                ci = ci - 1
                local lineEnd = ci
                while ci >= 1 and body:sub(ci, ci) ~= '\n' do
                    ci = ci - 1
                end
                local lineStart = ci + 1
                local line = body:sub(lineStart, lineEnd)
                local tline = line:gsub('^%s+', '')
                if tline:match('^%-%-%-@field') then
                    -- ---@field 属于类字段声明而非函数文档，并截断其上方注解
                    break
                elseif line:match('^%s*---') then
                    table.insert(commentLines, 1, tline)
                    table.insert(docLines, 1, {
                        text = tline,
                        start = lineStart,
                        finish = lineEnd,
                        indent = line:match('^[ \t]*') or '',
                    })
                else
                    break
                end
            else
                break
            end
        end

        local rest = body:sub(afterFieldStart, math.min(afterFieldStart + 30, n))
        local funcMatchStart, funcMatchEnd = rest:find('^function%s*%(')

        if funcMatchStart then
            local parenStart = afterFieldStart + funcMatchEnd - 1
            local parenClose = Lexer.findMatchingParen(body, parenStart) or (n + 1)
            local params = body:sub(parenStart + 1, parenClose - 1)
            local funcBodyStart = parenClose + 1

            local functionTokenIdx = tokenIndexByStart[afterFieldStart]
            local endTokenIdx = functionTokenIdx
                and Body.findBlockEnd(tokens, functionTokenIdx) or nil
            local endToken = endTokenIdx and tokens[endTokenIdx]
            local funcBody = endToken
                and body:sub(funcBodyStart, endToken.start - 1)
                or body:sub(funcBodyStart)
            local nextPos = endToken and (endToken.finish + 1) or (n + 1)

            local accessor
            name, accessor = Syntax.splitAccessor(name)
            local isGetter = accessor == 'get'
            local isSetter = accessor == 'set'
            local first = DocTags.firstParamName(params)
            local isStatic   = false
            local isOverride = false
            for _, line in ipairs(commentLines) do
                if line:match('^%-%-%-@[Ss]tatic') then
                    isStatic = true
                end
                if line:match('^%-%-%-@[Oo]verride') then
                    isOverride = true
                end
            end

            local kind, operatorName = Syntax.classifyMethod(
                name, isStatic, first, isGetter, isSetter)

            -- `constructor` is consumed as the initialization source during
            -- class definition; the generated class only keeps `__init`.
            if name == 'constructor' then name = '__init' end

            methods[#methods + 1] = {
                name = name,
                params = params,
                body = funcBody,
                docs = commentLines,
                docLines = docLines,
                kind = kind,
                operatorName = operatorName,
                isMeta = kind == 'meta',
                isStatic = isStatic,
                isProperty = kind == 'getter' or kind == 'setter',
                isOverride = isOverride,
                sourceStart = nameStart,
                sourceFinish = nameFinish,
                -- body 内"方法签名右括号之后"的位置（相对 body），用于插入 super 遮蔽
                sigEnd = parenClose + 1,
            }
            i = nextPos
        else
            local fieldEnd = Lexer.findFieldEnd(body, afterFieldStart)
            local fieldValue = (body:sub(afterFieldStart, fieldEnd - 1)):gsub('^%s+', ''):gsub('%s+$', '')
            fields[#fields + 1] = {
                name = name,
                value = fieldValue,
                docs = commentLines,
            }
            i = fieldEnd
        end
        end
    end
    end

    -- 只把顶层、且未附着于普通成员方法的 @generic 视为类级泛型声明。
    local methodGenericStarts = {}
    for _, method in ipairs(methods) do
        for _, dl in ipairs(method.docLines or {}) do
            if dl.text:match('^%-%-%-@generic%s') or dl.text:match('^%-%-%-@generic$') then
                methodGenericStarts[dl.start] = true
            end
        end
    end
    local explicitGenerics = {}
    for _, entry in ipairs(classGenerics) do
        if not methodGenericStarts[entry.start] then
            explicitGenerics[#explicitGenerics + 1] = entry.text
        end
    end
    return {
        methods = methods,
        fields = fields,
        declareFields = declareFields,
        aliases = aliases,
        declaredProperties = declaredProperties,
        explicitGenerics = explicitGenerics,
    }
end

---@param body string
---@return string[]
function Syntax.collectInterfaceFields(body)
    local fields = {}
    local round, curly, square = 0, 0, 0
    local n = #body
    local i = 1
    while i <= n do
        local nextPos, kind, finish = Lexer.step(body, i, false)
        if kind == 'code' then
            local c = body:sub(i, i)
            if c == '(' then
                round = round + 1
            elseif c == ')' then
                if round > 0 then round = round - 1 end
            elseif c == '{' then
                curly = curly + 1
            elseif c == '}' then
                if curly > 0 then curly = curly - 1 end
            elseif c == '[' then
                square = square + 1
            elseif c == ']' then
                if square > 0 then square = square - 1 end
            end
        elseif kind == 'short' then
            if round == 0 and curly == 0 and square == 0 and finish > i + 1 then
                fields[#fields + 1] = body:sub(i + 1, finish - 1)
            end
        end
        i = nextPos
    end
    return fields
end

---@param fields string[]?
---@return string[] instanceFields
---@return string[] metaFields
function Syntax.splitInterfaceMembers(fields)
    local instanceFields = {}
    local metaFields = {}
    for _, name in ipairs(fields or {}) do
        if Syntax.OP_FROM_META[name] ~= nil then
            metaFields[#metaFields + 1] = name
        else
            instanceFields[#instanceFields + 1] = name
        end
    end
    return instanceFields, metaFields
end

---接口元方法对应操作符的默认返回类型。
---@type table<string, string>
Syntax.INTERFACE_OPERATOR_RETURNS = {
    eq = 'boolean',
    lt = 'boolean',
    le = 'boolean',
    len = 'integer',
    tostring = 'string',
}

---@param interfaceName string
---@param metaName string
---@return string?
function Syntax.interfaceOperatorDoc(interfaceName, metaName)
    local operatorName = Syntax.OP_FROM_META[metaName]
    if not operatorName then return nil end
    local returnType = Syntax.INTERFACE_OPERATOR_RETURNS[operatorName] or interfaceName
    return ('---@operator %s: %s'):format(operatorName, returnType)
end

---@param text string
---@param startPos integer
---@return SimpleClassPlugin.InterfaceBlock?
function Syntax.parseInterfaceBlock(text, startPos)
    local n = #text
    local pos = startPos
    local kwEnd = pos + 8
    local restStart = kwEnd + 1
    while restStart <= n and text:sub(restStart, restStart):match('%s') do
        restStart = restStart + 1
    end
    local interfaceQuote = text:sub(restStart, restStart)
    if restStart > n or (interfaceQuote ~= '"' and interfaceQuote ~= "'") then
        return nil
    end
    local nameStart = restStart + 1
    local nameEnd = text:find(interfaceQuote, nameStart, true)
    if not nameEnd then return nil end
    local iname = text:sub(nameStart, nameEnd - 1)
    pos = nameEnd + 1
    local extendsList = {}
    local fields = {}

    pos = Syntax.skipTrivia(text, pos)
    local extStart, extEnd = text:find('^:%s*extends%s*%(', pos)
    if extStart then
        pos = extEnd + 1
        while pos <= n do
            local c = text:sub(pos, pos)
            if c == ')' then
                break
            elseif c == '-' and text:sub(pos + 1, pos + 1) == '-' then
                pos = Lexer.skipComment(text, pos)
            elseif c:match('[%w_]') then
                local eend = text:find('[%s,)]', pos)
                if eend then
                    local ename = text:sub(pos, eend - 1)
                    extendsList[#extendsList + 1] = ename
                    pos = eend
                else
                    break
                end
            else
                pos = pos + 1
            end
        end
        pos = Syntax.skipTrivia(text, pos)
    end

    while pos <= n do
        local c = text:sub(pos, pos)
        if c == '{' then
            local braceEnd = Lexer.findBraceEnd(text, pos)
            if not braceEnd then return nil end
            local body = text:sub(pos + 1, braceEnd - 1)
            fields = Syntax.collectInterfaceFields(body)
            return {
                name = iname,
                extends = extendsList,
                fields = fields,
                startPos = startPos,
                finish = braceEnd,
            }
        elseif c == '\n' or c == ';' then
            return {
                name = iname,
                extends = extendsList,
                fields = fields,
                startPos = startPos,
                finish = pos - 1,
            }
        elseif c == '-' and pos < n and text:sub(pos + 1, pos + 1) == '-' then
            while pos <= n and text:sub(pos, pos) ~= '\n' do
                pos = pos + 1
            end
            return {
                name = iname,
                extends = extendsList,
                fields = fields,
                startPos = startPos,
                finish = pos - 1,
            }
        else
            pos = pos + 1
        end
    end

    return {
        name = iname,
        extends = extendsList,
        fields = fields,
        startPos = startPos,
        finish = n,
    }
end

---@param docs string[]?
---@return boolean
function Syntax.isStaticMember(docs)
    for _, line in ipairs(docs or {}) do
        if line:match('^%-%-%-@static') then
            return true
        end
    end
    return false
end

-- ============================================================================
-- 6. Analyzer：类型推导与类语义模型
-- ============================================================================
local Analyzer = {}
---@param tokens SimpleClassPlugin.Token[]
---@param receiverName string?
---@param instanceType string
---@param paramTypes table<string, string>
---@param fieldTypes table<string, string>
---@return string?
function Analyzer.inferTokenType(tokens, receiverName, instanceType, paramTypes, fieldTypes)
    ---@param ts SimpleClassPlugin.Token[]
    ---@return SimpleClassPlugin.Token[]
    local function stripOuterParens(ts)
        while #ts >= 2 and ts[1].kind == 'symbol' and ts[1].value == '('
            and ts[#ts].kind == 'symbol' and ts[#ts].value == ')' do
            local depth = 0
            local closesAtEnd = true
            for i = 1, #ts do
                local t = ts[i]
                if t.kind == 'symbol' then
                    if t.value == '(' or t.value == '[' or t.value == '{' then
                        depth = depth + 1
                    elseif t.value == ')' or t.value == ']' or t.value == '}' then
                        depth = depth - 1
                        if depth == 0 and i < #ts then
                            closesAtEnd = false
                            break
                        end
                    end
                end
            end
            if not closesAtEnd then break end
            local inner = {}
            for i = 2, #ts - 1 do inner[#inner + 1] = ts[i] end
            ts = inner
        end
        return ts
    end

    local t = stripOuterParens(tokens)
    if #t == 0 then return nil end
    local depth = 0
    for _, tk in ipairs(t) do
        if tk.kind == 'symbol' then
            if tk.value == '(' or tk.value == '[' or tk.value == '{' then
                depth = depth + 1
            elseif tk.value == ')' or tk.value == ']' or tk.value == '}' then
                depth = depth - 1
            elseif tk.value == ',' and depth == 0 then
                return nil
            end
        end
    end
    if #t == 1 then
        local tk = t[1]
        if tk.kind == 'string' then return 'string' end
        if tk.kind == 'number' then return 'number' end
        if tk.kind == 'word' then
            if tk.value == 'true' or tk.value == 'false' then return 'boolean' end
            if tk.value == 'nil' then return 'nil' end
            if tk.value == receiverName then return instanceType end
            return paramTypes[tk.value]
        end
        return nil
    end
    if #t == 2 and t[1].kind == 'symbol' and t[1].value == '-'
        and t[2].kind == 'number' then
        return 'number'
    end
    if #t == 3 and t[1].kind == 'word' and t[1].value == receiverName
        and t[2].kind == 'symbol' and t[2].value == '.'
        and t[3].kind == 'word' then
        return fieldTypes[t[3].value]
    end
    return nil
end

---@param method SimpleClassPlugin.Method?
---@param classmeta SimpleClassPlugin.ClassMeta?
---@param instanceType string
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>?
---@return string?
function Analyzer.inferMethodReturnType(method, classmeta, instanceType, allmeta)
    if not method or not method.body or method.body == '' then return nil end
    for _, line in ipairs(method.docs or {}) do
        if line:match('^%-%-%-@return%s') or line:match('^%-%-%-@return$')
            or line:match('^%-%-%-@overload%s')
            or line:match('^%-%-%-@type%s') then
            return nil
        end
    end
    local returns, tokens = Body.returns(method.body)
    if #returns == 0 then return nil end
    local unsafe = Body.unsafeNames(tokens)
    local paramTypes = DocTags.paramTypes(method.docs)
    local firstParam = DocTags.firstParamName(method.params) or 'self'
    local receiverName ---@type string?
    if not unsafe[firstParam] then receiverName = firstParam end
    if receiverName then paramTypes[receiverName] = nil end
    for name in pairs(unsafe) do paramTypes[name] = nil end
    local fieldTypes = {}
    local seenMeta = {}
    ---@param meta SimpleClassPlugin.ClassMeta?
    ---@return nil
    local function addFields(meta)
        if not meta or seenMeta[meta] then return end
        seenMeta[meta] = true
        for name, typ in pairs(meta.fieldTypes or {}) do
            if not fieldTypes[name] then fieldTypes[name] = typ end
        end
        if meta.parent and allmeta then
            addFields(allmeta[meta.parent])
        end
    end
    addFields(classmeta)
    local types = {}
    local seenType = {}
    local hasNil = false
    for _, expr in ipairs(returns) do
        local typ = Analyzer.inferTokenType(
            expr, receiverName, instanceType, paramTypes, fieldTypes)
        if not typ then return nil end
        if typ == 'nil' then
            hasNil = true
        elseif not seenType[typ] then
            seenType[typ] = true
            types[#types + 1] = typ
        end
    end
    if not Body.blockAlwaysReturns(tokens, 1, #tokens) then
        hasNil = true
    end
    if #types == 0 then return nil end
    if hasNil then types[#types + 1] = 'nil' end
    if #types == 1 then return types[1] end
    for i, typ in ipairs(types) do
        if typ:find('[%s%(%)]') or typ:find('|') then
            types[i] = '(' .. typ .. ')'
        end
    end
    return table.concat(types, '|')
end

---@param docs string[]?
---@param params string?
---@return string?
function Analyzer.operatorOperand(docs, params)
    local names = DocTags.paramNames(params)
    if #names < 2 then return nil end
    local typeOf = {}
    for _, dl in ipairs(docs or {}) do
        local pn, pt = dl:match('^%-%-%-@param%s+([%w_]+)%s+([%S]+)')
        if pn and pt then typeOf[pn] = pt end
    end
    for i = 2, #names do
        if not typeOf[names[i]] then return nil end
    end
    return typeOf[names[2]]
end

---@param declareFields string[]?
---@param methods SimpleClassPlugin.Method[]?
---@return table<string, string>
function Analyzer.fieldTypes(declareFields, methods)
    local types = {}
    for _, line in ipairs(declareFields or {}) do
        local name, typ = DocType.declareFieldNameType(line)
        if name and typ then
            types[name] = typ
        end
    end
    for _, method in ipairs(methods or {}) do
        if method.kind == 'getter' and not types[method.name] then
            local ret = DocTags.methodReturn(method.docs)
            if ret then
                types[method.name] = ret
            else
                local backing = method.body:match(
                    'return%s+self%s*%.%s*([%w_]+)%s*$')
                if backing and types[backing] then
                    types[method.name] = types[backing]
                end
            end
        elseif method.kind == 'setter' and not types[method.name] then
            local backing = method.body:match('self%s*%.%s*([%w_]+)%s*=%s*[%w_]+%f[%W]')
            if backing and types[backing] then
                types[method.name] = types[backing]
            end
        end
    end
    return types
end

---@param method SimpleClassPlugin.Method
---@param fieldTypes table<string, string>
---@return table<string, string>
function Analyzer.methodParamTypes(method, fieldTypes)
    local params = DocTags.paramNames(method.params)
    if #params < 2 then return {} end
    local inferred = {}
    local conflicted = {}

    ---@param name string?
    ---@param typ string?
    ---@return nil
    local function add(name, typ)
        if not name or not typ or name == params[1]
            or conflicted[name] or DocTags.hasParamDoc(method.docs, name) then
            return
        end
        if inferred[name] and inferred[name] ~= typ then
            inferred[name] = nil
            conflicted[name] = true
        else
            inferred[name] = typ
        end
    end

    if method.kind == 'setter' then
        -- set.<property> 的属性名已经在 Syntax.parseMethods 中去掉了 set. 前缀。
        if #params == 2 then
            local typ = fieldTypes[method.name]
            if not typ then
                local backing = method.body:match('self%s*%.%s*([%w_]+)%s*=%s*' .. params[2] .. '%f[%W]')
                typ = backing and fieldTypes[backing]
            end
            add(params[2], typ)
        end
    else
        for field, param in method.body:gmatch('self%s*%.%s*([%w_]+)%s*=%s*([%w_]+)') do
            add(param, fieldTypes[field])
        end
    end

    return inferred
end

---@param method SimpleClassPlugin.Method
---@param classmeta SimpleClassPlugin.ClassMeta?
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>?
---@return table<string, string>
function Analyzer.superParamTypes(method, classmeta, allmeta)
    if not classmeta or not classmeta.parent then return {} end
    local params = DocTags.paramNames(method.params)
    if #params < 2 then return {} end
    local myInferred = method.inferred or {}
    local extra = {}

    ---@param name string
    ---@return boolean
    local function need(name) return params[1] ~= name and not myInferred[name] and not DocTags.hasParamDoc(method.docs, name) end

    ---@param name string?
    ---@param typ string?
    ---@return nil
    local function add(name, typ)
        if not name or not typ or not need(name) then return end
        extra[name] = typ
    end

    local calls = Body.collectSuperCalls(method.body or '', method.name)
    if method.kind == 'init' then
        for _, args in ipairs(Body.collectConstructorSuperCalls(method.body or '')) do
            calls[#calls + 1] = args
        end
    end
    if #calls == 0 then return extra end

    local visit = 0
    local curClass ---@type SimpleClassPlugin.ClassMeta?
    curClass = classmeta
    while curClass and curClass.parent do
        visit = visit + 1
        if visit > 16 then break end
        local parentMeta ---@type SimpleClassPlugin.ClassMeta?
        if allmeta and curClass.parent then
            parentMeta = allmeta[curClass.parent]
        end
        local parentMethod ---@type SimpleClassPlugin.Method?
        if parentMeta then
            parentMethod = parentMeta.methods[method.name]
        end
        local parentParamTypes = {}
        if parentMethod then
            local documented = DocTags.paramTypes(parentMethod.docs)
            for i, pname in ipairs(DocTags.paramNames(parentMethod.params)) do
                local typ = parentMethod.inferred and parentMethod.inferred[pname]
                if not typ then typ = documented[pname] end
                if typ and i >= 2 then
                    parentParamTypes[i - 1] = typ
                end
            end
        end

        for _, argList in ipairs(calls) do
            for pi, pname in pairs(parentParamTypes) do
                local argText = argList[pi]
                if argText then
                    local argName = argText:match('^%s*([%w_]+)%s*$')
                    if argName then
                        add(argName, pname)
                    end
                end
            end
        end

        curClass = parentMeta
    end

    return extra
end

---@param method SimpleClassPlugin.MethodDescriptor
---@param classname string
---@param instanceType string?
---@return SimpleClassPlugin.MethodPlacement
function Analyzer.methodInfo(method, classname, instanceType)
    instanceType = instanceType or classname
    local kind = method.kind
    local first = DocTags.firstParamName(method.params)
    local isClassOwner = kind == 'new'
        or kind == 'meta'
        or kind == 'class'
        or kind == 'static'
    local ownerType = isClassOwner and (classname .. '.class') or classname
    local receiverType
    if kind == 'new' then
        receiverType = first and (classname .. '.class') or nil
    elseif kind == 'static' then
        receiverType = nil
    elseif kind == 'class' then
        receiverType = classname .. '.class'
    else
        receiverType = first and instanceType or nil
    end

    return {
        ownerType = ownerType,
        receiverType = receiverType,
        receiverName = first,
        target = isClassOwner and classname or (classname .. '.__proto'),
        usesColon = receiverType == ownerType and first == 'self',
    }
end

---@param alias SimpleClassPlugin.AliasEntry
---@param target SimpleClassPlugin.Method?
---@param classname string
---@param instanceType string?
---@return SimpleClassPlugin.MethodPlacement
function Analyzer.aliasMethodInfo(alias, target, classname, instanceType)
    local name = alias.origin
    local first = target and DocTags.firstParamName(target.params or '')
    local kind, operatorName = Syntax.classifyMethod(
        name, alias.isStatic, first, false, false)
    local info = Analyzer.methodInfo({
        kind = kind,
        params = target and target.params or '',
    }, classname, instanceType)
    info.kind = kind
    info.operatorName = operatorName
    return info
end

---@param classmeta SimpleClassPlugin.ClassMeta?
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>?
---@return boolean
function Analyzer.hasGetClassOverride(classmeta, allmeta)
    local seen = {}
    while classmeta and not seen[classmeta] do
        seen[classmeta] = true
        if classmeta.methods and classmeta.methods.getClass then
            return true
        end
        if not classmeta.parent then
            break
        end
        classmeta = allmeta and allmeta[classmeta.parent]
    end
    return false
end

---@param method SimpleClassPlugin.Method
---@param fieldTypes table<string, string>
---@param classmeta SimpleClassPlugin.ClassMeta?
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>?
---@return table<string, string>
function Analyzer.inferredParamTypes(method, fieldTypes, classmeta, allmeta)
    local inferred = Analyzer.methodParamTypes(method, fieldTypes)
    method.inferred = inferred
    if classmeta and allmeta then
        for name, typ in pairs(Analyzer.superParamTypes(method, classmeta, allmeta)) do
            inferred[name] = typ
        end
    end
    return inferred
end

---@param method SimpleClassPlugin.Method
---@param fieldTypes table<string, string>
---@param classmeta SimpleClassPlugin.ClassMeta?
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>?
---@return string[]
function Analyzer.inferredParamDocs(method, fieldTypes, classmeta, allmeta)
    local inferred = Analyzer.inferredParamTypes(method, fieldTypes, classmeta, allmeta)
    local docs = {}
    for _, name in ipairs(DocTags.paramNames(method.params)) do
        if inferred[name] and not DocTags.hasParamDoc(method.docs, name) then
            docs[#docs + 1] = ('---@param %s %s'):format(name, inferred[name])
        end
    end
    return docs
end

---@param classGenerics string[]?
---@param methods SimpleClassPlugin.Method[]
---@param declareFields string[]?
---@return SimpleClassPlugin.GenericSpec[]
function Analyzer.resolveClassGenericSpecs(classGenerics, methods, declareFields)
    local explicit = DocTags.genericSpecs(classGenerics)
    if #explicit > 0 then return explicit end

    local ctor = nil
    for _, m in ipairs(methods) do
        if m.kind == 'new' then ctor = m; break end
    end
    if not ctor then
        for _, m in ipairs(methods) do
            if m.kind == 'init' then ctor = m; break end
        end
    end
    if not ctor then return {} end

    local declared = DocTags.genericSpecs(ctor.docs)
    if #declared == 0 then return {} end

    local typeTexts = {}
    for _, line in ipairs(ctor.docs or {}) do
        if not line:match('^%-%-%-@generic%s') and not line:match('^%-%-%-@generic$') then
            local typeText = DocTags.docLineTypeText(line)
            if typeText then
                typeTexts[#typeTexts + 1] = typeText
            end
        end
    end
    for _, df in ipairs(declareFields or {}) do
        local _, fieldType = DocType.declareFieldNameType(df)
        if fieldType then
            typeTexts[#typeTexts + 1] = fieldType
        end
    end

    local used = {}
    local usedCount = 0
    for _, spec in ipairs(declared) do
        for _, typeText in ipairs(typeTexts) do
            if DocType.textReferencesName(typeText, spec.name) then
                used[spec.name] = true
                usedCount = usedCount + 1
                break
            end
        end
    end
    if usedCount == 0 then return declared end
    -- 约束中引用的其他类泛型（例如 V: K）必须一并保留。
    local changed = true
    while changed do
        changed = false
        for _, spec in ipairs(declared) do
            if used[spec.name] and spec.bound then
                for _, dep in ipairs(declared) do
                    if not used[dep.name]
                        and DocType.textReferencesName(spec.bound, dep.name) then
                        used[dep.name] = true
                        changed = true
                    end
                end
            end
        end
    end
    local result = {}
    for _, spec in ipairs(declared) do
        if used[spec.name] then
            result[#result + 1] = spec
        end
    end
    return result
end

---构造类元数据并登记到当前文件的类表中。
---@param block SimpleClassPlugin.ClassBlock
---@param parsed SimpleClassPlugin.ParseMethodsResult
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>
---@return SimpleClassPlugin.ClassBuild
function Analyzer.buildClassMeta(block, parsed, allmeta)
    local className = block.className
    local parentName = block.parentName
    local methods = parsed.methods
    local declareFields = parsed.declareFields
    local declaredProperties = parsed.declaredProperties
    local aliases = parsed.aliases

    local classGenericSpecs = Analyzer.resolveClassGenericSpecs(parsed.explicitGenerics, methods, declareFields)
    local classGenericNames = {}
    for _, spec in ipairs(classGenericSpecs) do
        classGenericNames[#classGenericNames + 1] = spec.name
    end
    local instanceType = className
    if #classGenericNames > 0 then
        instanceType = className .. '<'
            .. table.concat(classGenericNames, ', ') .. '>'
    end
    local genericReturnType = instanceType

    local newMethod, initMethod
    for _, m in ipairs(methods) do
        if m.kind == 'new' then newMethod = m end
        if m.kind == 'init' then initMethod = m end
    end

    local newSource = newMethod or initMethod
    local inheritedNewSource = false
    if not newSource and parentName then
        local parentMeta = allmeta[parentName]
        if parentMeta then
            newSource = parentMeta.newSource
            inheritedNewSource = newSource ~= nil
        end
    end

    local constructorGenericNames = {}
    local seenConstructorGeneric = {}
    ---@param name string?
    ---@return nil
    local function addConstructorGeneric(name)
        if name and name ~= '' and not seenConstructorGeneric[name] then
            seenConstructorGeneric[name] = true
            constructorGenericNames[#constructorGenericNames + 1] = name
        end
    end
    for _, name in ipairs(classGenericNames) do
        addConstructorGeneric(name)
    end
    if newSource then
        for _, name in ipairs(DocTags.genericNames(newSource.docs)) do
            addConstructorGeneric(name)
        end
    end

    local methodMeta = {}
    local propertyMeta = {}
    for propertyName in pairs(declaredProperties) do
        propertyMeta[propertyName] = { declared = true }
    end
    for _, method in ipairs(methods) do
        if method.isProperty then
            local property = propertyMeta[method.name]
            if not property then
                property = {}
                propertyMeta[method.name] = property
            end
            property.declared = declaredProperties[method.name] == true
            property[method.kind] = method
        else
            methodMeta[method.name] = method
        end
    end

    local aliasInfoMeta = {}
    for _, aliasEntry in ipairs(aliases) do
        aliasInfoMeta[aliasEntry.origin] = Analyzer.aliasMethodInfo(
            aliasEntry, methodMeta[aliasEntry.target], className, instanceType)
    end

    local classmeta = {
        methods = methodMeta,
        properties = propertyMeta,
        declaredProperties = declaredProperties,
        fieldTypes = Analyzer.fieldTypes(declareFields, methods),
        parent = parentName,
        implements = block.implementsList or {},
        aliases = aliases,
        aliasInfo = aliasInfoMeta,
        genericNames = classGenericNames,
        genericSpecs = classGenericSpecs,
        genericInstanceType = instanceType,
        newSource = newSource,
    }
    allmeta[className] = classmeta

    return {
        classMeta = classmeta,
        parsed = parsed,
        newMethod = newMethod,
        initMethod = initMethod,
        newSource = newSource,
        inheritedNewSource = inheritedNewSource,
        constructorGenericNames = constructorGenericNames,
        genericSpecs = classGenericSpecs,
        genericNames = classGenericNames,
        instanceType = instanceType,
        genericReturnType = genericReturnType,
        overrideRecord = Analyzer.overrideRecord(block, parsed, classmeta),
    }
end

---收集类中标记 @override 的方法与别名，供 invalid-override 诊断使用。
---@param block SimpleClassPlugin.ClassBlock
---@param parsed SimpleClassPlugin.ParseMethodsResult
---@param classmeta SimpleClassPlugin.ClassMeta
---@return SimpleClassPlugin.OverrideRecord?
function Analyzer.overrideRecord(block, parsed, classmeta)
    local overrideMethods = {}
    local seenOverride = {}
    local braceStart = block.braceStart
    for _, method in ipairs(parsed.methods) do
        if method.isOverride and method.name ~= 'new' and not seenOverride[method.name] then
            seenOverride[method.name] = true
            overrideMethods[#overrideMethods + 1] = {
                name = method.name,
                isMeta = method.isMeta,
                start = braceStart + method.sourceStart,
                finish = braceStart + method.sourceFinish,
            }
        end
    end
    for _, alias in ipairs(parsed.aliases) do
        local aliasInfo = classmeta.aliasInfo[alias.origin]
        if alias.isOverride and not seenOverride[alias.origin] then
            seenOverride[alias.origin] = true
            overrideMethods[#overrideMethods + 1] = {
                name = alias.origin,
                isMeta = aliasInfo ~= nil and aliasInfo.kind == 'meta',
                start = braceStart + alias.start,
                finish = braceStart + alias.finish,
            }
        end
    end
    if #overrideMethods == 0 then
        return nil
    end
    return {
        parent = block.parentName,
        interfaces = block.implementsList or {},
        methods = overrideMethods,
    }
end

-- ============================================================================
-- 7. Emitter：差分生成与虚拟声明输出
-- ============================================================================
local Emitter = {}
---@param diffs diff[]
---@param text string
---@param braceStart integer
---@param method SimpleClassPlugin.Method
---@param classGenericSpecs SimpleClassPlugin.GenericSpec[]?
---@return nil
function Emitter.rewriteMethodSourceGenerics(diffs, text, braceStart, method, classGenericSpecs)
    local missingGenerics = DocTags.missingReferencedGenerics(method.docs, classGenericSpecs)
    if #missingGenerics == 0 then return end
    local genericLine = '---@generic ' .. DocTags.genericSpecListText(missingGenerics)

    local docLines = method.docLines or {}
    if #docLines > 0 then
        local dl = docLines[1]
        local abs = braceStart + dl.start
        diffs[#diffs + 1] = {
            start  = abs,
            finish = abs - 1,
            text   = dl.indent .. genericLine .. '\n',
        }
        return
    end

    local fieldAbs = braceStart + method.sourceStart
    local lineStart = fieldAbs
    while lineStart > 1 and text:sub(lineStart - 1, lineStart - 1) ~= '\n' do
        lineStart = lineStart - 1
    end
    local beforeField = text:sub(lineStart, fieldAbs - 1)
    local fieldOnOwnLine = beforeField:match('^[ \t]*$') ~= nil
    local fieldIndent = beforeField:match('^[ \t]*') or ''
    if not fieldOnOwnLine and fieldIndent == '' then
        fieldIndent = '    '
    end
    local insertPrefix = fieldOnOwnLine and '' or ('\n' .. fieldIndent)
    diffs[#diffs + 1] = {
        start  = fieldAbs,
        finish = fieldAbs - 1,
        text   = insertPrefix .. genericLine .. '\n' .. fieldIndent,
    }
end

---@param method SimpleClassPlugin.Method
---@param receiverType string?
---@param skipReturn boolean?
---@param overloadReturnType string?
---@param classGenericSpecs SimpleClassPlugin.GenericSpec[]?
---@return string[]
function Emitter.methodDocs(method, receiverType, skipReturn, overloadReturnType, classGenericSpecs)
    local docs = {}
    local receiverName = DocTags.firstParamName(method.params) or 'self'
    for _, line in ipairs(method.docs or {}) do
        if not (skipReturn and (line:match('^%-%-%-@return%s')
            or line:match('^%-%-%-@return$')
            or line:match('^%-%-%-@type%s'))) then
            if line:match('^%-%-%-@overload%s') then
                line = DocTags.normalizeOverloadLine(
                    line, receiverName, receiverType, overloadReturnType)
            end
            docs[#docs + 1] = line
        end
    end
    local missingGenerics = DocTags.missingGenericSpecs(method.docs, classGenericSpecs)
    if #missingGenerics > 0 then
        table.insert(docs, 1, '---@generic ' .. DocTags.genericSpecListText(missingGenerics))
    end
    return docs
end

---@param className string
---@param method SimpleClassPlugin.Method?
---@param receiverType string?
---@param returnType string?
---@param genericNames string[]?
---@return string
function Emitter.constructorAlias(className, method, receiverType, returnType, genericNames)
    returnType = returnType or className
    local funGeneric = ''
    if genericNames and #genericNames > 0 then
        funGeneric = '<' .. table.concat(genericNames, ', ') .. '>'
    end
    local params = method and DocTags.stripFirstParam(method.params) or ''
    local names = DocTags.paramNames(params)
    local documented = {}
    local optional = {}
    for _, line in ipairs(method and method.docs or {}) do
        local name, typ = line:match(
            '^%-%-%-@param%s+([%w_%.]+)%?%s+(.+)$')
        local optionalParam = name ~= nil
        if not name then
            name, typ = line:match(
                '^%-%-%-@param%s+([%w_%.]+)%s+(.+)$')
        end
        if name and typ then
            documented[name] = typ:gsub('%s+$', '')
            optional[name] = optionalParam
        end
    end

    local inferred = method and method.inferred or {}
    local baseParams
    if params:match('^%s*%.%.%.%s*$') then
        local typ = documented['...'] or inferred['...'] or 'any'
        baseParams = '...: ' .. typ
    else
        local parts = {}
        for _, name in ipairs(names) do
            local typ = documented[name] or inferred[name] or 'any'
            parts[#parts + 1] = name .. (optional[name] and '?' or '') .. ': ' .. typ
        end
        baseParams = table.concat(parts, ', ')
    end

    local overloads = {}
    local receiverName = DocTags.firstParamName(method and method.params or '') or 'self'
    for _, line in ipairs(method and method.docs or {}) do
        if line:match('^%-%-%-@overload%s') then
            local normalized = DocTags.normalizeOverloadLine(
                line, receiverName, receiverType or className .. '.class')
            local overloadParams, overloadRet, overloadGenericText =
                DocTags.overloadParts(normalized)
            if overloadParams then
                local first, rest = DocTags.splitFirstOverloadParam(overloadParams)
                local firstName = first:match('^%s*([%w_]+)')
                if firstName == 'self' or firstName == 'cls' then
                    overloadParams = rest
                end
                local resolvedRet = overloadRet or returnType
                local overloadGenerics = {}
                local seenOverloadGeneric = {}
                ---@param name string?
                ---@return nil
                local function addOverloadGeneric(name)
                    if name and name ~= '' and not seenOverloadGeneric[name] then
                        seenOverloadGeneric[name] = true
                        overloadGenerics[#overloadGenerics + 1] = name
                    end
                end
                local ownGenerics = {}
                if overloadGenericText and overloadGenericText ~= '' then
                    ownGenerics = DocTags.genericNames({
                        '---@generic ' .. overloadGenericText,
                    })
                end
                local typeText = overloadParams .. ' ' .. resolvedRet
                for _, name in ipairs(genericNames or {}) do
                    if DocType.textReferencesName(typeText, name) then
                        addOverloadGeneric(name)
                    end
                end
                for _, name in ipairs(ownGenerics) do
                    addOverloadGeneric(name)
                end
                local overloadFunGeneric = #overloadGenerics > 0
                    and ('<' .. table.concat(overloadGenerics, ', ') .. '>') or ''
                overloads[#overloads + 1] = '---| fun' .. overloadFunGeneric .. '('
                    .. overloadParams .. '): ' .. resolvedRet
            end
        end
    end

    if #overloads == 0 then
        return '---@alias ' .. className .. '.constructor fun' .. funGeneric
            .. '(' .. baseParams .. '): ' .. returnType
    end
    local out = {
        '---@alias ' .. className .. '.constructor',
        '---| fun' .. funGeneric .. '(' .. baseParams .. '): ' .. returnType,
    }
    for _, line in ipairs(overloads) do out[#out + 1] = line end
    return table.concat(out, '\n')
end

---@param out string[]
---@param operatorName string?
---@param docs string[]?
---@param params string?
---@return nil
function Emitter.emitOperator(out, operatorName, docs, params)
    local userOperator
    for _, line in ipairs(docs or {}) do
        userOperator = line:match('^%-%-%-@operator%s+(.+)')
        if userOperator then
            out[#out + 1] = '---@operator ' .. userOperator
            return
        end
    end
    if not operatorName or operatorName == '' then return end
    local ret = DocTags.methodReturn(docs)
    if not ret then return end
    if operatorName == 'len' or #DocTags.paramNames(params or '') < 2 then
        out[#out + 1] = '---@operator ' .. operatorName .. ': ' .. ret
    else
        local operand = Analyzer.operatorOperand(docs, params)
        if operand then
            out[#out + 1] = ('---@operator %s(%s): %s')
                :format(operatorName, operand, ret)
        else
            out[#out + 1] = '---@operator ' .. operatorName .. ': ' .. ret
        end
    end
end

---@param owner string
---@param target string
---@return string
function Emitter.aliasTargetExpression(owner, target)
    local className = owner:gsub('%.__proto$', '')
    local member = owner == className and target or '__proto.' .. target
    return '(function()\n'
        .. '    ---@class ' .. className .. '.class\n'
        .. '    local ' .. className .. '\n'
        .. '    return ' .. className .. '.' .. member .. '\n'
        .. 'end)()'
end

---@param diffs diff[]
---@param text string
---@param className string
---@param returnType string
---@param braceStart integer
---@param method SimpleClassPlugin.Method?
---@param classGenericSpecs SimpleClassPlugin.GenericSpec[]?
---@return nil
function Emitter.rewriteNewSourceDocs(diffs, text, className, returnType, braceStart, method, classGenericSpecs)
    if not method then return end

    local fieldAbs = braceStart + method.sourceStart
    local lineStart = fieldAbs
    while lineStart > 1 and text:sub(lineStart - 1, lineStart - 1) ~= '\n' do
        lineStart = lineStart - 1
    end
    local beforeField = text:sub(lineStart, fieldAbs - 1)
    local fieldOnOwnLine = beforeField:match('^[ \t]*$') ~= nil
    local fieldIndent = beforeField:match('^[ \t]*') or ''
    if not fieldOnOwnLine and fieldIndent == '' then
        fieldIndent = '    '
    end
    local insertPrefix = fieldOnOwnLine and '' or ('\n' .. fieldIndent)

    local missingGenerics = DocTags.missingGenericSpecs(method.docs, classGenericSpecs)
    local genericLine = #missingGenerics > 0
        and ('---@generic ' .. DocTags.genericSpecListText(missingGenerics)) or nil

    local docLines = method.docLines or {}
    if #docLines > 0 then
        local receiverName = DocTags.firstParamName(method.params) or 'self'
        local hasReturnDoc = false
        local replacements = {}
        for idx, dl in ipairs(docLines) do
            local line = dl.text
            local replacement
            if line:match('^%-%-%-@return%s')
            or line:match('^%-%-%-@return%s*$') then
                if hasReturnDoc then
                    replacement = '---'
                else
                    hasReturnDoc = true
                    replacement = '---@return ' .. returnType
                end
            elseif line:match('^%-%-%-@overload%s') then
                replacement = DocTags.normalizeOverloadLine(
                    line, receiverName, className .. '.class', returnType)
            elseif line:match('^%-%-%-@type%s') then
                replacement = '---'
            end
            replacements[idx] = replacement or line
        end
        for idx, dl in ipairs(docLines) do
            local newText = replacements[idx]
            if idx == 1 and genericLine then
                newText = genericLine .. '\n' .. dl.indent .. newText
            end
            if newText ~= dl.text then
                local abs = braceStart + dl.start
                diffs[#diffs + 1] = {
                    start  = abs,
                    finish = braceStart + dl.finish,
                    text   = dl.indent .. newText,
                }
            end
        end

        if not hasReturnDoc then
            diffs[#diffs + 1] = {
                start  = fieldAbs,
                finish = fieldAbs - 1,
                text   = insertPrefix
                    .. '---@return ' .. returnType .. '\n' .. fieldIndent,
            }
        end
    else
        local genericPrefix = genericLine
            and (genericLine .. '\n' .. fieldIndent) or ''
        diffs[#diffs + 1] = {
            start  = fieldAbs,
            finish = fieldAbs - 1,
            text   = insertPrefix
                .. genericPrefix
                .. '---@return ' .. returnType .. '\n'
                .. fieldIndent,
        }
    end
end

-- ============================================================================
-- 8. Generator：类/接口输出与文本重写主流程
-- ============================================================================
local Generator = {}

---输出接口对应的虚拟类型声明。
---@param block SimpleClassPlugin.InterfaceBlock
---@param diffs diff[]
---@return nil
function Emitter.emitInterface(block, diffs)
    local iname = block.name
    local extendsList = block.extends
    local instanceFields, metaFields = Syntax.splitInterfaceMembers(block.fields)
    local out = {}
    -- 第一部分：接口变量标注为 interface 的子类
    out[#out + 1] = iname .. ' = {} ---@class I.' .. iname .. ' : interface'
    -- 第二部分：虚拟类型，给类多态用，不继承 interface
    local classLine = '---@class ' .. iname
    if extendsList and #extendsList > 0 then
        classLine = classLine .. ' : ' .. table.concat(extendsList, ', ')
    else
        classLine = classLine .. ' : object'
    end
    out[#out + 1] = classLine
    for _, f in ipairs(instanceFields) do
        out[#out + 1] = '---@field ' .. f .. ' function'
    end
    for _, f in ipairs(metaFields) do
        local operatorDoc = Syntax.interfaceOperatorDoc(iname, f)
        if operatorDoc then
            out[#out + 1] = operatorDoc
        end
    end
    local metaClassLine = '---@class ' .. iname .. '.meta'
    if extendsList and #extendsList > 0 then
        local metaParents = {}
        for _, parentName in ipairs(extendsList) do
            metaParents[#metaParents + 1] = parentName .. '.meta'
        end
        metaClassLine = metaClassLine .. ' : ' .. table.concat(metaParents, ', ')
    end
    out[#out + 1] = metaClassLine
    for _, f in ipairs(metaFields) do
        out[#out + 1] = '---@field ' .. f .. ' function'
    end
    diffs[#diffs + 1] = {
        start  = block.finish + 1,
        finish = block.finish,
        text   = '\n' .. table.concat(out, '\n') .. '\n',
    }
end

---输出类对象、实例、元方法、属性字段与接口自身成员的虚拟类型声明。
---@param out string[]
---@param block SimpleClassPlugin.ClassBlock
---@param build SimpleClassPlugin.ClassBuild
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>
---@return nil
function Emitter.emitTypeDeclarations(out, block, build, allmeta)
    local className = block.className
    local parentName = block.parentName
    local implementsList = block.implementsList or {}
    local parsed = build.parsed
    local methods = parsed.methods
    local aliases = parsed.aliases
    local declareFields = parsed.declareFields
    local classmeta = build.classMeta
    local classGenericNames = build.genericNames
    local classGenericSpecs = build.genericSpecs
    local instanceType = build.instanceType
    local parent = parentName or 'object'

    local metaMembers = {}
    for _, m in ipairs(methods) do
        if m.isMeta and m.kind ~= 'new' and m.kind ~= 'init' then
            metaMembers[#metaMembers + 1] = m.name
        end
    end
    for _, a in ipairs(aliases) do
        local aliasInfo = classmeta.aliasInfo[a.origin]
        if aliasInfo and aliasInfo.kind == 'meta' then
            metaMembers[#metaMembers + 1] = a.origin
        end
    end

    -- 类对象只继承公共 class 能力和本类的元方法视图。
    -- 元方法单独沿实例类的继承链继承，普通静态成员不继承。
    out[#out + 1] = 'if false then'
    out[#out + 1] = '---@diagnostic disable: unused-local, redefined-local, unused-vararg'
    local metaTypeLine = '---@class ' .. className .. '.meta'
    if parentName then
        metaTypeLine = metaTypeLine .. ' : ' .. parentName .. '.meta'
    end
    out[#out + 1] = metaTypeLine
    for _, mn in ipairs(metaMembers) do
        out[#out + 1] = '---@field protected ' .. mn .. ' function'
    end
    local classTypeLine = '---@class ' .. className .. '.class : class<' .. className .. '>, ' .. className .. '.meta'
    out[#out + 1] = classTypeLine
    out[#out + 1] = '---@operator call:' .. className
    out[#out + 1] = 'local ' .. className .. ' = {}'
    -- 实例：X 继承父类实例 parent
    local classLine = '---@class ' .. className
    if #classGenericNames > 0 then
        classLine = classLine .. '<' .. table.concat(classGenericNames, ', ') .. '>'
    end
    classLine = classLine .. ' : ' .. parent
    if implementsList and #implementsList > 0 then
        classLine = classLine .. ', ' .. table.concat(implementsList, ', ')
    end
    out[#out + 1] = '---@private'
    out[#out + 1] = classLine
    out[#out + 1] = '---@field private __class ' .. className .. '.class'
    -- 表表层手写的 ---@field 透传到 ---@class 下的连续注释行，声明未在 __init 赋值的字段
    local explicitFieldNames = {}
    for _, df in ipairs(declareFields) do
        out[#out + 1] = df
        local fieldName = DocType.declareFieldNameType(df)
        if fieldName then
            explicitFieldNames[fieldName] = true
        end
    end
    -- 声明过的 property 也需要成为类字段，才能让泛型类的属性类型随实例类型绑定。
    for propertyName, property in pairs(classmeta.properties) do
        if property.declared and property.getter and not explicitFieldNames[propertyName] then
            local propertyType ---@type string?
            propertyType = classmeta.fieldTypes[propertyName]
            if not propertyType then
                propertyType = Analyzer.inferMethodReturnType(
                    property.getter, classmeta, instanceType, allmeta)
            end
            if propertyType then
                out[#out + 1] = '---@field ' .. propertyName .. ' ' .. propertyType
            end
        end
    end
    -- 元方法 → @operator 标注（元方法带 @return 才生成；参数全标注则附操作数类型）
    for _, m in ipairs(methods) do
        Emitter.emitOperator(out, m.operatorName, m.docs, m.params)
    end
    for _, a in ipairs(aliases) do
        local aliasInfo = classmeta.aliasInfo[a.origin]
        if aliasInfo and aliasInfo.kind == 'meta' then
            local targetMethod = classmeta.methods[a.target]
            local docs = a.docs
            local hasUserOperator = false
            for _, line in ipairs(docs or {}) do
                if line:match('^%-%-%-@operator%s+') then
                    hasUserOperator = true
                    break
                end
            end
            if not hasUserOperator and targetMethod then
                docs = targetMethod.docs
            end
            Emitter.emitOperator(out, aliasInfo.operatorName, docs,
                targetMethod and targetMethod.params or '')
        end
    end
    out[#out + 1] = className .. '.__proto = {}'

    -- 若实现了接口，额外生成 "未继承接口" 的 X.__own 类型，
    -- 仅列出本类自身声明的实例方法，供接口约束（missing-implements）检查。
    -- X.__own 的 extends 只含父类、不含接口，故 vm.getFields 展开时
    -- 不会把接口方法当作继承可达，从而能判定"该类缺哪些接口方法"。
    if #implementsList > 0 then
        local ownMembers = {}
        for _, m in ipairs(methods) do
            if m.kind ~= 'new' and m.kind ~= 'init' then
                if not m.isMeta and not m.isStatic and not m.isProperty then
                    ownMembers[#ownMembers + 1] = m.name
                end
            end
        end
        for _, a in ipairs(aliases) do
            local aliasInfo = classmeta.aliasInfo[a.origin]
            if aliasInfo and aliasInfo.ownerType == className then
                ownMembers[#ownMembers + 1] = a.origin
            end
        end
        -- 空类体也要生成（空类型），否则"一个方法都没实现"的场景会被诊断器跳过而漏报
        out[#out + 1] = '---@class ' .. className .. '.__own : ' .. parent
        for _, mn in ipairs(ownMembers) do
            out[#out + 1] = '---@field ' .. mn .. ' function'
        end
    end
end

---输出构造器方法、构造器别名与 getClass 声明。
---@param out string[]
---@param block SimpleClassPlugin.ClassBlock
---@param build SimpleClassPlugin.ClassBuild
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>
---@return nil
function Emitter.emitConstructor(out, block, build, allmeta)
    local className = block.className
    local classmeta = build.classMeta
    local genericReturnType = build.genericReturnType
    local classGenericSpecs = build.genericSpecs
    local classGenericNames = build.genericNames
    local newMethod = build.newMethod
    local initMethod = build.initMethod
    local newSource = build.newSource
    local constructorGenericNames = build.constructorGenericNames

    if newMethod then
        local paramStr = DocTags.stripFirstParam(newMethod.params)
        for _, docLine in ipairs(Emitter.methodDocs(
            newMethod, className .. '.class', true, genericReturnType, classGenericSpecs)) do
            out[#out + 1] = docLine
        end
        for _, docLine in ipairs(Analyzer.inferredParamDocs(newMethod, classmeta.fieldTypes, classmeta, allmeta)) do
            out[#out + 1] = docLine
        end
        out[#out + 1] = '---@return ' .. genericReturnType
        out[#out + 1] = 'function ' .. className .. ':new(' .. paramStr .. ')return self.__proto end'
        out[#out + 1] = Emitter.constructorAlias(
            className, newMethod, className .. '.class',
            genericReturnType, constructorGenericNames)
    elseif initMethod then
        local paramStr = DocTags.stripFirstParam(initMethod.params)
        for _, docLine in ipairs(Emitter.methodDocs(
            initMethod, className .. '.class', true, genericReturnType, classGenericSpecs)) do
            out[#out + 1] = docLine
        end
        for _, docLine in ipairs(Analyzer.inferredParamDocs(initMethod, classmeta.fieldTypes, classmeta, allmeta)) do
            out[#out + 1] = docLine
        end
        out[#out + 1] = '---@return ' .. genericReturnType
        out[#out + 1] = 'function ' .. className .. ':new(' .. paramStr .. ')return self.__proto end'
        out[#out + 1] = Emitter.constructorAlias(
            className, initMethod, className .. '.class',
            genericReturnType, constructorGenericNames)
    else
        local paramStr = newSource and DocTags.stripFirstParam(newSource.params) or ''
        if build.inheritedNewSource and newSource then
            local sourceDocs = Emitter.methodDocs(
                newSource, className .. '.class', true, genericReturnType, classGenericSpecs)
            local sourceParams = newSource.params or ''
            local sourceInferred = newSource.inferred or {}
            for _, docLine in ipairs(sourceDocs) do
                out[#out + 1] = docLine
            end
            for _, name in ipairs(DocTags.paramNames(sourceParams)) do
                local typ = sourceInferred[name]
                if typ and not DocTags.hasParamDoc(sourceDocs, name) then
                    out[#out + 1] = ('---@param %s %s'):format(name, typ)
                end
            end
        elseif #classGenericNames > 0 then
            out[#out + 1] = '---@generic ' .. DocTags.genericSpecListText(classGenericSpecs)
        end
        out[#out + 1] = '---@return ' .. genericReturnType
        out[#out + 1] = 'function ' .. className .. ':new(' .. paramStr .. ')return self.__proto end'
        out[#out + 1] = Emitter.constructorAlias(
            className, newSource, className .. '.class',
            genericReturnType, constructorGenericNames)
    end

    -- object:getClass() returns the concrete class object at runtime.
    -- Keep an explicit override authoritative, including inherited ones.
    if not Analyzer.hasGetClassOverride(classmeta, allmeta) then
        out[#out + 1] = '---@return ' .. className .. '.class'
        out[#out + 1] = 'function ' .. className .. '.__proto:getClass() return self.__class end'
    end
end

---输出类字段赋值声明。
---@param out string[]
---@param className string
---@param fields SimpleClassPlugin.Field[]
---@return nil
function Emitter.emitFields(out, className, fields)
    for _, f in ipairs(fields) do
        local isStatic = Syntax.isStaticMember(f.docs)
        for _, docLine in ipairs(f.docs) do
            out[#out + 1] = docLine
        end
        if isStatic then
            out[#out + 1] = className .. '.' .. f.name .. ' = ' .. (f.value or 'nil')
        else
            out[#out + 1] = className .. '.__proto.' .. f.name .. ' = ' .. (f.value or 'nil')
        end
    end
end

---输出 property 声明对应的 getter 包装函数。
---@param out string[]
---@param block SimpleClassPlugin.ClassBlock
---@param build SimpleClassPlugin.ClassBuild
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>
---@return nil
function Emitter.emitProperties(out, block, build, allmeta)
    local className = block.className
    local classmeta = build.classMeta
    local classGenericNames = build.genericNames
    local classGenericSpecs = build.genericSpecs
    local instanceType = build.instanceType

    for propertyName, property in pairs(classmeta.properties) do
        if property.declared then
            local getter = property.getter
            local info = getter and Analyzer.methodInfo(getter, className, instanceType)
            local receiverType = info and info.receiverType or instanceType
            local params = getter and getter.params or 'self'
            if params:match('^%s*$') then
                params = '_self'
            end
            local hasSelf = params:match('^%s*self%s*$') ~= nil
                or params:match('^%s*self%s*[,)]') ~= nil
            out[#out + 1] = className .. '.__proto.' .. propertyName .. ' = ('
            if #classGenericNames > 0 then
                out[#out + 1] = '    ---@generic ' .. DocTags.genericSpecListText(classGenericSpecs)
            end
            if hasSelf then
                out[#out + 1] = '    ---@param self ' .. receiverType
            end
            local propertyType = getter and classmeta.fieldTypes[propertyName]
            if not propertyType and getter then
                propertyType = Analyzer.inferMethodReturnType(
                    getter, classmeta, instanceType, allmeta)
            end
            if propertyType then
                -- 手写 ---@field 或 getter/setter 推导出的字段类型优先。
                out[#out + 1] = '    ---@return ' .. propertyType
            end
            out[#out + 1] = '    function(' .. params .. ')'
            if hasSelf then
                out[#out + 1] = '        self = self ---@class ' .. receiverType
            end
            if getter and getter.body and #getter.body > 0 then
                local trimmed = Lexer.trimBody(getter.body)
                if #trimmed > 0 then
                    out[#out + 1] = '        ---@diagnostic disable'
                    for line in trimmed:gmatch('([^\n]+)') do
                        out[#out + 1] = '    ' .. line
                    end
                    out[#out + 1] = '        ---@diagnostic enable'
                end
            end
            out[#out + 1] = '    end'
            out[#out + 1] = ')(' .. className .. '.__proto)'
        end
    end
end

---输出普通、静态与元方法声明。
---@param out string[]
---@param block SimpleClassPlugin.ClassBlock
---@param build SimpleClassPlugin.ClassBuild
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>
---@return nil
function Emitter.emitMethods(out, block, build, allmeta)
    local className = block.className
    local classmeta = build.classMeta
    local classGenericSpecs = build.genericSpecs
    local instanceType = build.instanceType

    for _, m in ipairs(build.parsed.methods) do
        local info = Analyzer.methodInfo(m, className, instanceType)
        if m.kind ~= 'new' and not m.isProperty then
            local receiverType = info.receiverType
            local methodClassGenerics = nil
            if m.kind == 'instance' or m.kind == 'meta' or m.kind == 'init' then
                methodClassGenerics = classGenericSpecs
            end
            for _, docLine in ipairs(Emitter.methodDocs(
                m, info.receiverType, nil, nil, methodClassGenerics)) do
                out[#out + 1] = docLine
            end
            for _, docLine in ipairs(Analyzer.inferredParamDocs(m, classmeta.fieldTypes, classmeta, allmeta)) do
                out[#out + 1] = docLine
            end
            -- 挂载目标：元方法/静态方法挂类对象，其余挂实例
            if receiverType and info.receiverName and not info.usesColon
            and not DocTags.hasParamDoc(m.docs, info.receiverName) then
                out[#out + 1] = '---@param ' .. info.receiverName .. ' ' .. receiverType
            end
            if methodClassGenerics and #methodClassGenerics > 0 then
                local inferredReturn = Analyzer.inferMethodReturnType(
                    m, classmeta, instanceType, allmeta)
                if inferredReturn then
                    out[#out + 1] = '---@return ' .. inferredReturn
                end
            end
            if info.usesColon then
                local cleanParams = DocTags.stripFirstParam(m.params)
                out[#out + 1] = 'function ' .. info.target .. ':' .. m.name .. '(' .. cleanParams .. ')'
            else
                out[#out + 1] = 'function ' .. info.target .. '.' .. m.name .. '(' .. m.params .. ')'
            end
            if receiverType and info.receiverName then
                out[#out + 1] = '    ' .. info.receiverName .. ' = ' .. info.receiverName .. ' ---@class ' .. receiverType
            end
            if m.body and #m.body > 0 then
                local trimmed = Lexer.trimBody(m.body)
                if #trimmed > 0 then
                    out[#out + 1] = '    ---@diagnostic disable'
                    out[#out + 1] = trimmed
                    out[#out + 1] = '    ---@diagnostic enable'
                end
            end
            out[#out + 1] = 'end'
        end
    end
end

---输出方法别名声明及源文本差分，并结束类声明块。
---@param out string[]
---@param diffs diff[]
---@param block SimpleClassPlugin.ClassBlock
---@param build SimpleClassPlugin.ClassBuild
---@return nil
function Emitter.emitAliases(out, diffs, block, build)
    local className = block.className
    local braceStart = block.braceStart
    local instanceType = build.instanceType
    local methods = build.parsed.methods
    local aliases = build.parsed.aliases

    local methodByName = {}
    for _, m in ipairs(methods) do
        methodByName[m.name] = m
    end
    for _, a in ipairs(aliases) do
        local targetMethod = methodByName[a.target]
        local originInfo = Analyzer.aliasMethodInfo(a, targetMethod, className, instanceType)
        local targetInfo = targetMethod
            and Analyzer.methodInfo(targetMethod, className, instanceType)
        local originOwner = originInfo.target
        local targetOwner = targetInfo and targetInfo.target or originOwner
        local fieldFinish = tonumber(a.fieldFinish)
            or tonumber(a.finish)
            or 1
        local sourceText = '\n '
            .. a.origin .. ' = '
            .. Emitter.aliasTargetExpression(targetOwner, a.target) .. ';'
        diffs[#diffs + 1] = {
            start = braceStart + fieldFinish + 1,
            finish = braceStart + fieldFinish,
            text = sourceText,
        }
        out[#out + 1] = '---@diagnostic disable-next-line: undefined-field'
        out[#out + 1] = originOwner .. '.' .. a.origin .. ' = '
            .. targetOwner .. '.' .. a.target
    end
    out[#out + 1] = '---@diagnostic enable: unused-local, redefined-local, unused-vararg'
    out[#out + 1] = 'end'
end

---若类体上有 ---@field 声明，在类体开始处禁用 doc-field-no-class。
---@param out string[]
---@param diffs diff[]
---@param block SimpleClassPlugin.ClassBlock
---@param parsed SimpleClassPlugin.ParseMethodsResult
---@return nil
function Emitter.emitDeclareFieldGuard(out, diffs, block, parsed)
    if #parsed.declareFields > 0 then
        -- 原始类体里的 ---@field（其前无 ---@class）会触发 doc-field-no-class。
        -- 在此（表体开始处）禁用，到生成的类注解块前再启用，仅覆盖这一小段。
        diffs[#diffs + 1] = {
            start  = block.braceStart + 1,
            finish = block.braceStart,
            text   = '---@diagnostic disable: doc-field-no-class\n',
        }
        out[#out + 1] = '---@diagnostic enable: doc-field-no-class'
    end
end

---在使用了 super 的方法体前注入局部 super 声明。
---@param diffs diff[]
---@param text string
---@param block SimpleClassPlugin.ClassBlock
---@param build SimpleClassPlugin.ClassBuild
---@return nil
function Emitter.emitSuperStubs(diffs, text, block, build)
    local className = block.className
    local parentName = block.parentName
    local braceStart = block.braceStart
    local instanceType = build.instanceType

    for _, m in ipairs(build.parsed.methods) do
        if m.sigEnd and m.body and m.body:find('super%s*%(') then
            -- body[i] 对应 text[braceStart+i]；sigEnd 指向右括号之后。
            local at = braceStart + m.sigEnd
            local lineStart = at
            local after = text:sub(at, at)
            if after == '\r' and text:sub(at + 1, at + 1) == '\n' then
                lineStart = at + 2
            elseif after == '\n' then
                lineStart = at + 1
            end

            local indent = text:match('^[ \t]*', lineStart) or ''
            if lineStart == at then
                local currentLine = text:sub(1, at):match('[^\n]*$') or ''
                indent = (currentLine:match('^[ \t]*') or '') .. '    '
            end
            local isClassMethod = m.kind == 'class' or m.kind == 'new'
            local clsType = className .. '.class'
            local selfType = isClassMethod and clsType or instanceType
            local baseType = parentName or 'object'
            local returnType
            if isClassMethod then
                returnType = baseType .. '.class'
            else
                returnType = baseType .. '|' .. baseType .. '.constructor'
            end
            local stub = {
                '---@param cls ' .. clsType,
                '---@param self ' .. selfType,
                '---@return ' .. returnType,
                '---@overload fun():' .. returnType,
                '---@diagnostic disable-next-line: redefined-local, unused-local, missing-return',
                'local function super(cls, self) end',
            }
            local prefix = lineStart == at and '\n' or ''
            diffs[#diffs + 1] = {
                start  = lineStart,
                finish = lineStart - 1,
                text   = prefix .. indent .. table.concat(stub, '\n' .. indent) .. '\n',
            }
        end
    end
end

---输出单个类的全部虚拟声明与源码差分。
---@param uri string
---@param text string
---@param block SimpleClassPlugin.ClassBlock
---@param build SimpleClassPlugin.ClassBuild
---@param allmeta table<string, SimpleClassPlugin.ClassMeta>
---@param diffs diff[]
---@return nil
function Emitter.emitClass(uri, text, block, build, allmeta, diffs)
    local className = block.className
    local braceStart = block.braceStart
    local parsed = build.parsed

    if #build.genericNames > 0 then
        for _, m in ipairs(parsed.methods) do
            if m.kind ~= 'static' and m.kind ~= 'class' and m.kind ~= 'new' then
                Emitter.rewriteMethodSourceGenerics(
                    diffs, text, braceStart, m, build.genericSpecs)
            end
        end
    end
    if build.newMethod then
        Emitter.rewriteNewSourceDocs(
            diffs, text, className, build.genericReturnType, braceStart,
            build.newMethod, build.genericSpecs)
    end

    local out = {}
    Emitter.emitTypeDeclarations(out, block, build, allmeta)
    Emitter.emitConstructor(out, block, build, allmeta)
    Emitter.emitFields(out, className, parsed.fields)
    Emitter.emitProperties(out, block, build, allmeta)
    Emitter.emitMethods(out, block, build, allmeta)
    Emitter.emitAliases(out, diffs, block, build)
    Emitter.emitDeclareFieldGuard(out, diffs, block, parsed)

    diffs[#diffs + 1] = {
        start  = block.finish + 1,
        finish = block.finish,
        text   = '\n' .. table.concat(out, '\n'),
    }

    -- 直接在用到 super 的方法内注入局部 `super`（返回基类实例类型），把 `super(Child, self)` 的
    -- 接收者锚定为基类实例。插入点放在方法签名右括号后的下一行，避免挤占用户的签名行。
    Emitter.emitSuperStubs(diffs, text, block, build)
end

---解析整份文本并返回 LuaLS 差分列表。
---@param uri string
---@param text string
---@return diff[]?
function Generator.rewrite(uri, text)
    -- A file may lose its last DSL declaration during reload. Clear the
    -- per-file caches before the early return so old diagnostics cannot leak.
    State.implPos[uri] = {}
    State.overridePos[uri] = {}
    State.classMeta[uri] = {}
    local hasClass = Lexer.findDslKeyword(text, 1, 'class')
    local hasInterface = Lexer.findDslKeyword(text, 1, 'interface')
    if not hasClass and not hasInterface then
        return
    end
    local diffs = {}
    local aliasNames = Syntax.findAliasNames(text)

    local pos = 1
    local n = #text
    while pos <= n do
        local nextClass = Lexer.findDslKeyword(text, pos, 'class')
        local nextInterface = Lexer.findDslKeyword(text, pos, 'interface')
        local nextPos, isInterface
        if nextClass and nextInterface then
            if nextClass < nextInterface then
                nextPos, isInterface = nextClass, false
            else
                nextPos, isInterface = nextInterface, true
            end
        elseif nextClass then
            nextPos, isInterface = nextClass, false
        elseif nextInterface then
            nextPos, isInterface = nextInterface, true
        else
            break
        end

        if isInterface then
            local block = Syntax.parseInterfaceBlock(text, nextPos)
            if not block then
                pos = nextPos + 9
            else
                Emitter.emitInterface(block, diffs)
                pos = block.finish + 1
            end
        else
            local block = Syntax.parseClassBlock(text, nextPos)
            if not block then
                pos = nextPos + 5
            else
                local className = block.className
                local parentName = block.parentName
                local implementsList = block.implementsList
                local classStart = block.startPos
                local classEnd = block.finish
                local body = block.body
                local braceStart = block.braceStart
                local impKwStart = block.implementsKwStart
                local impFin = block.implementsFinish
                if not Syntax.classResultIsRhs(text, classStart) then
                    diffs[#diffs + 1] = {
                        start = classStart,
                        finish = classStart - 1,
                        text = className .. ' = ',
                    }
                end
                local parsed = Syntax.parseMethods(body, aliasNames)
                local build = Analyzer.buildClassMeta(block, parsed, State.classMeta[uri])
                if build.overrideRecord then
                    State.overridePos[uri][className] = build.overrideRecord
                end
                Emitter.emitClass(uri, text, block, build, State.classMeta[uri], diffs)
                if #implementsList > 0 and impKwStart and impFin then
                    State.implPos[uri][className] = { start = impKwStart, finish = impFin }
                end
                pos = classEnd + 1
            end
        end
    end

    local allmeta = State.classMeta[uri]
    local classCount = 0
    for _ in pairs(allmeta) do classCount = classCount + 1 end
    for _ = 1, classCount do
        for _, classmeta in pairs(allmeta) do
            local parent = classmeta.parent and allmeta[classmeta.parent]
            if parent then
                for name, typ in pairs(parent.fieldTypes) do
                    if not classmeta.fieldTypes[name] then
                        classmeta.fieldTypes[name] = typ
                    end
                end
            end
        end
    end

    if #diffs == 0 then return nil end
    return diffs
end

-- ============================================================================
-- 9. AstBridge：LuaLS AST 自注入
-- ============================================================================
local AstBridge = {}
---@param ast table
---@param src table
---@param t string
---@param value string
---@param pos integer
---@param group? table[]
---@return table?
function AstBridge.addDoc(ast, src, t, value, pos, group)
    local doc = luadoc.buildAndBindDoc(ast, src, {
        type    = 'comment.short',
        start   = pos,
        finish  = pos,
        text    = '-@' .. t .. ' ' .. value,
        virtual = true,
    }, group)
    if doc and group then
        group[#group + 1] = doc
    end
    return doc
end

---@param ast table
---@param param table?
---@param classname string?
---@return nil
function AstBridge.bindClassToParam(ast, param, classname)
    if not param or not classname then
        return
    end
    local doc = AstBridge.addDoc(ast, param, 'class', classname, param.start - 1)
    if not doc then
        return
    end
    param.bindDocs = param.bindDocs or {}
    param.bindDocs[#param.bindDocs + 1] = doc
    doc.bindSource = param
end

---@param value table?
---@return table?
function AstBridge.unwrapAssignedValue(value)
    while value and value.type == 'select' do
        value = value.vararg
    end
    return value
end

---@param ast table
---@param source table?
---@param classname string?
---@return nil
function AstBridge.bindCreatedInstance(ast, source, classname)
    if not source or source.type ~= 'local' or not classname
    or guide.isParam(source) then
        return
    end
    local value = AstBridge.unwrapAssignedValue(source.value)
    if not value or value.type ~= 'call' then
        return
    end
    local callee = value.node
    if not callee or callee.type ~= 'getmethod'
    or guide.getKeyName(callee) ~= 'new' then
        return
    end
    AstBridge.addDoc(ast, source, 'class', classname, source.start - 1)
end

---@param outerCall table?
---@return string?
function AstBridge.getClassName(outerCall)
    local callee = outerCall and outerCall.node
    while callee do
        if callee.type == 'call' then
            -- class 既可以是全局（全局导入），也可能是手动 `local class = ...` 的局部变量（非全局导入）。
            -- README 约定非全局导入须使函数名与全局导入一致，故这里对 getglobal/getlocal 名 'class' 一并识别。
            if callee.node
            and (callee.node.type == 'getglobal' or callee.node.type == 'getlocal')
            and guide.getKeyName(callee.node) == 'class' then
                local nameNode = callee.args and callee.args[1]
                if nameNode and nameNode.type == 'string' then
                    return guide.getLiteral(nameNode)
                end
                return nil
            end
            callee = callee.node
        elseif callee.type == 'getmethod' then
            callee = callee.node
        else
            callee = nil
        end
    end
    return nil
end

---@param ast table
---@param uri string
---@param classname string
---@param tableNode table?
---@param classmeta SimpleClassPlugin.ClassMeta?
---@return nil
function AstBridge.injectParams(ast, uri, classname, tableNode, classmeta)
    if not tableNode or tableNode.type ~= 'table' then
        return
    end
    for i = 1, #tableNode do
        local field = tableNode[i]
        local value = field and field.value
        if value and value.type == 'function' and value.args then
            local tableKey = guide.getKeyName(field)
            local methodName ---@type string?
            local accessor ---@type 'get'|'set'|nil
            if type(tableKey) == 'string' then
                methodName, accessor = Syntax.splitAccessor(tableKey)
            end
            local method
            if classmeta and methodName then
                if accessor then
                    local property = classmeta.properties[methodName]
                    local methodKind = accessor == 'get' and 'getter' or 'setter'
                    method = property and property[methodKind]
                else
                    method = classmeta.methods[methodName]
                end
            end
            if method and classmeta then
                local hasClassGenerics = classmeta.genericNames and #classmeta.genericNames > 0
                local instanceType = classname
                if hasClassGenerics then
                    instanceType = classname .. '<' .. table.concat(classmeta.genericNames, ', ') .. '>'
                end
                local docGroup
                if hasClassGenerics and method.kind ~= 'static' and method.kind ~= 'class' then
                    docGroup = {}
                    AstBridge.addDoc(ast, value, 'generic',
                        DocTags.genericSpecListText(classmeta.genericSpecs),
                        value.start - 1, docGroup)
                end
                local methodInfo = Analyzer.methodInfo(method, classname, instanceType)
                local receiverType = methodInfo.receiverType
                local receiverName = receiverType and DocTags.firstParamName(method.params) or nil
                local inferred = Analyzer.inferredParamTypes(
                    method,
                    classmeta.fieldTypes,
                    classmeta,
                    State.classMeta[uri]
                )
                for j = 1, #value.args do
                    local p = value.args[j]
                    local key = guide.getKeyName(p)
                    if receiverType and key == receiverName then
                        AstBridge.addDoc(ast, value, 'param',
                            ('%s %s'):format(receiverName, receiverType), p.start - 1, docGroup)
                        AstBridge.bindClassToParam(ast, p, receiverType)
                    end
                    local typ = key and inferred[key]
                    if typ then
                        AstBridge.addDoc(ast, value, 'param',
                            ('%s %s'):format(key, typ), p.start - 1, docGroup)
                    end
                end
                if methodInfo.ownerType == classname .. '.class'
                and methodInfo.receiverName then
                    ---@param source table
                    ---@return nil
                    local function bindCreated(source)
                        if source.type ~= 'local' then
                            return
                        end
                        local object = AstBridge.unwrapAssignedValue(source.value)
                        local callee = object and object.type == 'call' and object.node
                        local receiver = callee and callee.type == 'getmethod' and callee.node
                        if receiver and guide.getKeyName(receiver) == methodInfo.receiverName then
                            AstBridge.bindCreatedInstance(ast, source, classname)
                        end
                    end
                    guide.eachSource(value, bindCreated)
                end
            end
        end
    end
end

---@param global table?
---@param uri string
---@return table[]
function AstBridge.docClassSets(global, uri)
    local sets = {}
    if not global then return sets end
    for _, set in ipairs(global:getSets(uri)) do
        if set.type == 'doc.class' then
            sets[#sets + 1] = set
        end
    end
    return sets
end

---@param set table?
---@return table<string, boolean>
function AstBridge.vmFieldNames(set)
    local names = {}
    for _, field in ipairs(vm.getFields(set)) do
        local name = vm.getKeyName(field)
        if name and type(name) == 'string' then
            names[name] = true
        end
    end
    return names
end

---@param uri string
---@param ast table
---@return table
function AstBridge.transform(uri, ast)
    if ok_luadoc and ok_guide and type(ast) == 'table' and ast.type == 'main' then
        ---@param node table
        ---@return nil
        local function transformNode(node)
            if node.type == 'call' and node.args then
                local classname = AstBridge.getClassName(node)
                if classname then
                    local classmeta = State.classMeta[uri] and State.classMeta[uri][classname]
                    if classmeta and classmeta.parent and ok_vm then
                        local parent = vm.getGlobal('type', classmeta.parent)
                        if parent then
                            for _, set in ipairs(AstBridge.docClassSets(parent, uri)) do
                                for _, field in ipairs(vm.getFields(set)) do
                                    local name = vm.getKeyName(field)
                                    if name and not classmeta.fieldTypes[name] then
                                        local okInfer, infer = pcall(vm.getInfer, field)
                                        if okInfer and infer then
                                            local okView, typ = pcall(infer.view, infer, uri)
                                            if okView and typ and typ ~= 'unknown' then
                                                classmeta.fieldTypes[name] = typ
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    for _, a in ipairs(node.args) do
                        if a.type == 'table' then
                            AstBridge.injectParams(
                                ast,
                                uri,
                                classname,
                                a,
                                classmeta
                            )
                        end
                    end
                end
            end
        end
        guide.eachSource(ast, transformNode)
    end
    return ast
end

-- ============================================================================
-- 10. Diagnostics：自定义诊断器
-- ============================================================================
-- 机制：core.diagnostics.<name> 由 LS 按名动态 require，此处通过 package.loaded 预置。
local Diagnostics = {}

---@param name string
---@param severity SimpleClassPlugin.DiagnosticSeverity
---@param status SimpleClassPlugin.FileStatus
---@param handler? SimpleClassPlugin.DiagnosticHandler
---@return nil
function Diagnostics.register(name, severity, status, handler)
    diag.register { name } {
        group    = 'simpleclass',
        severity = severity,
        status   = status,
    }
    define.DiagnosticDefaultSeverity[name] = severity
    define.DiagnosticDefaultNeededFileStatus[name] = status
    package.loaded['core.diagnostics.' .. name] = handler or nil
end

---清除 LuaLS 诊断注册缓存，强制下次重建。
---@return nil
function Diagnostics.flush()
    diag._diagAndErrNames = nil
end

---@param text any
---@return boolean
function Diagnostics.hasImportMarker(text)
    if type(text) ~= 'string' then
        return false
    end
    local n = #text
    local i = 1
    if text:sub(1, 3) == '\239\187\191' then
        i = 4
    end
    while i <= n do
        while i <= n and text:sub(i, i):match('%s') do
            i = i + 1
        end
        if i > n then
            return false
        end

        if text:sub(i, i) == '-' and text:sub(i + 1, i + 1) == '-' then
            local after = i + 2
            local longEnd = after <= n and Lexer.skipLongBracket(text, after)
            if longEnd then
                i = longEnd
            else
                local finish = text:find('\n', i, true) or (n + 1)
                local line = text:sub(i, finish - 1)
                if line:match('^%-%-%-%s*@simpleclass%s+local%-import%s*$') then
                    return true
                end
                i = finish
            end
        else
            return false
        end
    end
    return false
end

---@param source any
---@param uri string
---@return string?
function Diagnostics.getCanonicalVariableName(source, uri)
    local module = vm.getGlobal('type', 'simpleclass')
    if module then
        for _, set in ipairs(AstBridge.docClassSets(module, uri)) do
            for _, field in ipairs(vm.getFields(set)) do
                if vm.getKeyName(field) == vm.getKeyName(source) then
                    return 'simpleclass.' .. vm.getKeyName(source)
                end
            end
        end
    end

    local variable = vm.getVariableNode(source)
    if variable and variable.getCodeName then
        return variable:getCodeName()
    end

    for _, definition in ipairs(vm.getDefs(source) or {}) do
        local value = vm.getObjectValue(definition)
        local parent = value and value.node
        local fieldName = value and vm.getKeyName(value)
        if parent and fieldName then
            local okInfer, infer = pcall(vm.getInfer, value)
            local okClass, parentClass
            if okInfer then
                okClass, parentClass = pcall(infer.viewClass, infer)
            end
            if okClass and parentClass == 'simpleclass' then
                return 'simpleclass.' .. fieldName
            end
        end

        local valueVariable = value and vm.getVariableNode(value)
        if valueVariable and valueVariable.getCodeName then
            return valueVariable:getCodeName()
        end
    end
end

---@param state any
---@param startOffset integer
---@param finishOffset integer
---@return integer? start
---@return integer? finish
function Diagnostics.rangeFromOriginal(state, startOffset, finishOffset)
    if state.diffInfo then
        -- diffedPackPosition 的列重测包含目标字节，起点需后退一个字节；
        -- finish 保持在目标字符上，使范围包含方法名最后一个字符。
        local okStart,  diffedStart  = pcall(files.diffedOffset, state, startOffset - 1)
        local okFinish, diffedFinish = pcall(files.diffedOffset, state, finishOffset)
        if okStart and okFinish and diffedStart and diffedFinish then
            return guide.offsetToPosition(state, diffedStart)
                ,  guide.offsetToPosition(state, diffedFinish)
        end
    else
        return guide.offsetToPosition(state, startOffset)
            ,  guide.offsetToPosition(state, finishOffset)
    end
end

---@param uri string
---@param name string
---@return boolean
function Diagnostics.isBuiltinDisabled(uri, name)
    if not ok_config or not config.get then return false end
    local ok, builtin = pcall(config.get, uri, 'Lua.runtime.builtin')
    return ok and type(builtin) == 'table' and builtin[name] == 'disable'
end

---@param uri string
---@param callback SimpleClassPlugin.DiagnosticCallback
---@return nil
function Diagnostics.checkMissingImplements(uri, callback)
    local state = files.getState(uri)
    if not state then return end

    -- 与内置诊断器一致：枚举 vm 已编译的全局类型，而非遍历 state.ast 的 doc 注释节点。
    local seen = {}
    for _, gv in ipairs(vm.getGlobals('type')) do
        for _, set in ipairs(gv:getSets(uri)) do
            if      set.type == 'doc.class'
                and set.extends and #set.extends >= 2
                and set.class   and set.class[1]
                and guide.getUri(set) == uri
            then
                local selfName = set.class[1]
                if not seen[selfName] then
                    seen[selfName] = true

                    -- 仅检查插件生成的类：需存在 X.__own 类型
                    local ownG = vm.getGlobal('type', selfName .. '.__own')
                    local ownDef = ownG and AstBridge.docClassSets(ownG, uri)[1]
                    if ownDef then
                        -- 类实现成员集合（X.__own 不含接口，展开即类自己写的）
                        local clsFields = AstBridge.vmFieldNames(ownDef)
                        local clsMetaFields = {}
                        local classGlobal = vm.getGlobal('type', selfName .. '.class')
                        if classGlobal then
                            for _, classSet in ipairs(AstBridge.docClassSets(classGlobal, uri)) do
                                if classSet.class and classSet.class[1] == selfName .. '.class' then
                                    for name in pairs(AstBridge.vmFieldNames(classSet)) do
                                        clsMetaFields[name] = true
                                    end
                                end
                            end
                        end

                        -- 接口要求成员：extends[2..] 都是接口，读其 ---@field
                        local missing = {}
                        local required = {}
                        for idx = 2, #set.extends do
                            local ifname = set.extends[idx][1]
                            local ig = ifname and vm.getGlobal('type', ifname)
                            local interfaceMetaFields = {}
                            local metaG = ifname and vm.getGlobal('type', ifname .. '.meta')
                            if metaG then
                                for _, metaSet in ipairs(metaG:getSets(uri)) do
                                    if metaSet.type == 'doc.class'
                                        and metaSet.class and metaSet.class[1] == ifname .. '.meta' then
                                        for name in pairs(AstBridge.vmFieldNames(metaSet)) do
                                            interfaceMetaFields[name] = true
                                        end
                                    end
                                end
                            end
                            if ig then
                                for _, s2 in ipairs(ig:getSets(uri)) do
                                    if s2.type == 'doc.class' then
                                        -- VM 已经展开接口继承链；不要在插件中重复递归。
                                        for k in pairs(AstBridge.vmFieldNames(s2)) do
                                            if not interfaceMetaFields[k]
                                                and not clsFields[k] and not required[k] then
                                                required[k] = true
                                                missing[#missing + 1] = ('%s.%s'):format(ifname, k)
                                            end
                                        end
                                    end
                                end
                            end
                            if metaG then
                                for _, metaSet in ipairs(metaG:getSets(uri)) do
                                    if metaSet.type == 'doc.class'
                                        and metaSet.class and metaSet.class[1] == ifname .. '.meta' then
                                        for name in pairs(AstBridge.vmFieldNames(metaSet)) do
                                            local key = '@meta:' .. name
                                            if not clsMetaFields[name] and not required[key] then
                                                required[key] = true
                                                missing[#missing + 1] = ('%s.meta.%s'):format(ifname, name)
                                            end
                                        end
                                    end
                                end
                            end
                        end

                        if #missing > 0 then
                            -- posRange 记录原始源码中 implements(...) 的字节偏移；
                            -- 诊断 start/finish 须为 diff 后文本的 packed 位置（row*10000+col），
                            -- packPosition 会再经 diffedOffsetBack 映射回原始行/列。
                            local posRange = State.implPos[uri] and State.implPos[uri][selfName]
                            local start, finish = set.start, set.finish
                            if posRange then
                                local rangeStart, rangeFinish = Diagnostics.rangeFromOriginal(
                                    state, posRange.start, posRange.finish)
                                if rangeStart and rangeFinish then
                                    start, finish = rangeStart, rangeFinish
                                end
                            end
                            callback {
                                start   = start,
                                finish  = finish,
                                message = ('%s implements interfaces but does not implement method: %s')
                                    :format(selfName, table.concat(missing, ', ')),
                            }
                        end
                    end
                end
            end
        end
    end
end

---@param uri string
---@param callback SimpleClassPlugin.DiagnosticCallback
---@return nil
function Diagnostics.checkInvalidOverride(uri, callback)
    local state = files.getState(uri)
    local classes = State.overridePos[uri]
    if not state or not classes then return end

    for className, info in pairs(classes) do
        local instanceCandidates = {}
        local metaCandidates = {}
        ---@param candidates table<string, boolean>
        ---@param global table?
        ---@return nil
        local function addCandidates(candidates, global)
            if not global then return end
            for _, set in ipairs(AstBridge.docClassSets(global, uri)) do
                for name in pairs(AstBridge.vmFieldNames(set)) do
                    candidates[name] = true
                end
            end
        end
        addCandidates(
            instanceCandidates,
            vm.getGlobal('type', info.parent or 'object')
        )
        for _, interfaceName in ipairs(info.interfaces or {}) do
            addCandidates(instanceCandidates, vm.getGlobal('type', interfaceName))
        end
        addCandidates(
            metaCandidates,
            vm.getGlobal('type', info.parent and (info.parent .. '.class') or 'object.class')
        )

        for _, method in ipairs(info.methods) do
            local candidates = method.isMeta and metaCandidates or instanceCandidates
            if not candidates[method.name] then
                local start, finish = Diagnostics.rangeFromOriginal(
                    state, method.start, method.finish)
                if start and finish then
                    callback {
                        start = start,
                        finish = finish,
                        message = ("%s marks '%s' with @override, but no parent or interface has such a method")
                            :format(className, method.name),
                    }
                end
            end
        end
    end
end

---@param uri string
---@param callback SimpleClassPlugin.DiagnosticCallback
---@return nil
function Diagnostics.checkMissingImport(uri, callback)
    local state = files.getState(uri)
    if not state then return end

    local text = state.originText or state.text or state.lua
    if not Diagnostics.hasImportMarker(text) then
        return
    end

    ---@param source table
    ---@return nil
    local function checkGlobal(source)
        local canonicalName = Diagnostics.getCanonicalVariableName(source, uri)
        if canonicalName and canonicalName:match('^simpleclass%.') then
            callback {
                start = source.start,
                finish = source.finish,
                message = ('simpleclass API `%s` is not locally imported')
                    :format(source[1]),
            }
        end
    end
    guide.eachSourceType(state.ast, 'getglobal', checkGlobal)
end

---@param uri string
---@param callback SimpleClassPlugin.DiagnosticCallback
---@return nil
function Diagnostics.checkZeroArgSuper(uri, callback)
    if not Diagnostics.isBuiltinDisabled(uri, 'debug') then return end
    local state = files.getState(uri)
    local text = state and (state.originText or files.getOriginText(uri))
    if not state or type(text) ~= 'string' then return end

    local tokens = Body.tokenize(text)
    for idx, tok in ipairs(tokens) do
        if tok.kind == 'word' and tok.value == 'super'
            and not Body.isMemberAccess(tokens, idx)
        then
            local open = tokens[idx + 1]
            local close = tokens[idx + 2]
            if open and close
                and open.kind == 'symbol' and open.value == '('
                and close.kind == 'symbol' and close.value == ')'
            then
                local rangeStart, rangeFinish = Diagnostics.rangeFromOriginal(
                    state, tok.start, close.finish)
                if rangeStart and rangeFinish then
                    callback {
                        start = rangeStart,
                        finish = rangeFinish,
                        message = 'zero-argument super requires the debug library, which is disabled',
                    }
                end
            end
        end
    end
end

---注册全部插件诊断器；LuaLS 内部模块缺失时静默跳过。
---@return nil
function Diagnostics.setup()
    if not (ok_files and ok_define and ok_diag and ok_vm and ok_guide) then
        return
    end
    Diagnostics.register('missing-implements', 'Error', 'Any', Diagnostics.checkMissingImplements)
    Diagnostics.register('invalid-override', 'Warning', 'Any', Diagnostics.checkInvalidOverride)
    Diagnostics.register('simpleclass-missing-import', 'Warning', 'Any', Diagnostics.checkMissingImport)
    Diagnostics.register('simpleclass-zero-arg-super', 'Error', 'Any', Diagnostics.checkZeroArgSuper)
    Diagnostics.flush()
end

-- ============================================================================
-- 11. Patcher：LuaLS VM 补丁加载
-- ============================================================================
-- 可选补丁器：依赖 LuaLS VM 内部结构，按补丁名逐个动态加载 patches/ 下的文件。
local Patcher = {}

---@class SimpleClassPlugin.PatchState
---@field [string] table|false|nil

---补丁器上下文与 `patches/` 中补丁共享同一类型契约。
---@alias SimpleClassPlugin.PatchContext LLSPatch

---@return string?
local function resolvePatchDir()
    local src = debug and debug.getinfo(1, 'S').source
    local dir = src and src:match('^@?(.*)[/\\][^/\\]+$')
    return dir and (dir .. '/patches/') or nil
end

local patchDir = resolvePatchDir()
local patchContext = nil ---@type SimpleClassPlugin.PatchContext?
local patchState = nil ---@type SimpleClassPlugin.PatchState?

---初始化补丁上下文（vm/guide 可用时）。
---@return SimpleClassPlugin.PatchContext?
function Patcher.context()
    if patchContext or not patchDir or not ok_vm or not ok_guide then
        return patchContext
    end
    ---声明补丁的类型要求：成对传入值与期望的 Lua 类型。
    ---@param vt_list any[]
    ---@return boolean
    local function t_require(vt_list)
        if not vt_list or #vt_list == 0 then
            return true
        end
        for i = 1, #vt_list, 2 do
            local v = vt_list[i]
            local t = vt_list[i + 1]
            if type(v) ~= t then
                return false
            end
        end
        return true
    end

    local M = { ---@type SimpleClassPlugin.PatchContext
        vm = vm,
        guide = guide,
        t_require = t_require,
    }
    patchContext = M
    return patchContext
end

---应用一个补丁；已成功应用时幂等跳过。
---@param name string
---@return boolean
function Patcher.apply(name)
    if type(name) ~= 'string' or name == '' then
        print(("Invalid patch name '%s'"):format(name))
        return false
    end
    local ctx = Patcher.context()
    if not ctx or not patchDir then return false end
    if not patchState then
        patchState = vm.__simpleclass_patcher_state or {}
        vm.__simpleclass_patcher_state = patchState
    end
    if patchState[name] then return true end

    local patch, err1 = loadfile(patchDir .. name .. '.lua', 'bt', _ENV)
    if not patch then
        patchState[name] = false
        print(("Failed to load patch '%s': %s."):format(name, err1))
        return false
    end

    patchState[name] = {}
    local do_ok, pt_ok, err2 = pcall(patch, ctx, patchState[name])
    if not do_ok or not pt_ok then
        patchState[name] = false
        print(("Failed to apply patch '%s': %s."):format(name, pt_ok or err2))
        return false
    end
    return true
end

---按顺序应用一组补丁。
---@param names string[]
---@return nil
function Patcher.run(names)
    for _, name in ipairs(names or {}) do
        Patcher.apply(name)
    end
end

-- ============================================================================
-- 12. Hooks：LuaLS 插件入口与诊断/补丁挂载
-- ============================================================================

---OnSetText 钩子：把 DSL 类的原始文本改写为等价 Lua，并注入类型注解。
---@param uri string
---@param text string
---@return diff[]?
function OnSetText(uri, text)
    return Generator.rewrite(uri, text)
end

---OnTransformAst 钩子：为原始 DSL 方法体注入 self/参数绑定。
---@param uri string
---@param ast table
---@return table
function OnTransformAst(uri, ast)
    return AstBridge.transform(uri, ast)
end

Diagnostics.setup()
Patcher.run(ENABLE_PATCHES)

-- 纯解析模块导出：LuaLS 忽略插件返回值，scripts/test.lua 的 unit 套件借此直接测试词法与解析逻辑。
---@class SimpleClassPlugin.TestExports
---@field lexer table
---@field doctype table
---@field doctags table
---@field body table
---@field syntax table

---@type SimpleClassPlugin.TestExports
return {
    lexer = Lexer,
    doctype = DocType,
    doctags = DocTags,
    body = Body,
    syntax = Syntax,
}
