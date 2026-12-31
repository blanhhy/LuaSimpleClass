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
local ENABLE_PATCHES = {
    'overload_dispatch';
    'for_call_operator';
}

-- 插件级状态，跨阶段、跨文件记录工作区信息
local __sc_implpos = {}
local __sc_overridepos = {}
local __sc_classmeta = {}

-- ===== 词法助手：统一处理 Lua 字符串 / 长字符串 / 注释，避免手写扫描被转义和长括号干扰 =====

-- 跳过一段短字符串（含 \ 转义）。i 指向开引号 " 或 '，返回闭引号后的位置
local function skipShortString(text, i)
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

-- 若 text 从 pos 起是长括号 `[[` 或 `[=[`，跳到其闭合 `]]`/`]=]` 之后；否则返回 nil
local function skipLongBracket(text, pos)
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

-- 跳过注释：`--[[...]]` 块注释或 `--...` 行注释。i 指向 '-'，返回注释结束后的位置
local function skipComment(text, i)
    local n = #text
    local after = i + 2
    if after <= n and text:sub(after, after) == '[' then
        local e = skipLongBracket(text, after)
        if e then return e end
    end
    local j = i
    while j <= n and text:sub(j, j) ~= '\n' do
        j = j + 1
    end
    return j
end

local function findBraceEnd(text, startPos)
    local depth = 0
    local n = #text
    local i = startPos
    while i <= n do
        local c = text:sub(i, i)
        if c == '"' or c == "'" then
            i = skipShortString(text, i)
        elseif c == '[' and (text:sub(i + 1, i + 1) == '[' or text:sub(i + 1, i + 1) == '=') then
            local e = skipLongBracket(text, i)
            i = e or (i + 1)
        elseif c == '-' and text:sub(i + 1, i + 1) == '-' then
            i = skipComment(text, i)
        elseif c == '{' then
            depth = depth + 1
            i = i + 1
        elseif c == '}' then
            depth = depth - 1
            if depth == 0 then
                return i
            end
            i = i + 1
        else
            i = i + 1
        end
    end
    return nil
end

-- 若 collect 提供，则把类体表层出现的单行 `---@field ...` 注释收集为类字段声明（透传至 ---@class 块）
local function skipCommentsAndWhitespace(body, i, collect, generics)
    local n = #body
    while i <= n do
        local c = body:sub(i, i)
        if c:match('%s') or c == ';' or c == ',' then
            i = i + 1
        elseif c == '-' and body:sub(i + 1, i + 1) == '-' then
            if collect or generics then
                local cl = body:sub(i)
                local ce = cl:find('\n', 1, true) or (#cl + 1)
                local lineTxt = (cl:sub(1, ce - 1)):gsub('^%s+', '')
                if collect and lineTxt:match('^%-%-%-@field') then
                    collect[#collect + 1] = lineTxt
                elseif generics and lineTxt:match('^%-%-%-@generic%s') then
                    local lineStart = i
                    while lineStart > 1 and body:sub(lineStart - 1, lineStart - 1) ~= '\n' do
                        lineStart = lineStart - 1
                    end
                    generics[#generics + 1] = {
                        text = lineTxt,
                        start = lineStart,
                    }
                end
            end
            i = skipComment(body, i)
        else
            break
        end
    end
    return i
end

local function parseClassBlock(text, startPos)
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
    local parentName = nil
    local implementsList = {}
    local braceStart
    local impKwStart, impFin

    while true do
        pos = skipCommentsAndWhitespace(text, pos) or pos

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
                        pos = skipComment(text, pos)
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
    local braceEnd = findBraceEnd(text, braceStart)
    if not braceEnd then return nil end
    return className, parentName, implementsList, startPos, braceEnd,
        text:sub(braceStart + 1, braceEnd - 1), braceStart, impKwStart, impFin
end

-- A standalone DSL class has no Lua assignment to retain the generated class
-- object. Preserve expressions such as `local X = class "X" {}` unchanged.
local function classResultIsRhs(text, classStart)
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

local function isWordBoundary(body, pos, n)
    if pos <= 1 or pos > n then return true end
    local c = body:sub(pos, pos)
    return not c:match('[%w_]')
end

-- 找字段值的结束位置：跳过字符串/注释/嵌套括号，返回顶层 `,`、`;` 或换行（depth==0）处的下标。
-- 用于支持跨行 table/表达式作为字段值（否则单行截断会切错类体）。
local function findFieldEnd(body, start)
    local n = #body
    local i = start
    local depth = 0
    while i <= n do
        local c = body:sub(i, i)
        if c == '"' or c == "'" then
            i = skipShortString(body, i)
        elseif c == '[' and (body:sub(i + 1, i + 1) == '[' or body:sub(i + 1, i + 1) == '=') then
            local e = skipLongBracket(body, i)
            i = e or (i + 1)
        elseif c == '-' and body:sub(i + 1, i + 1) == '-' then
            i = skipComment(body, i)
        elseif c == '{' or c == '(' or c == '[' then
            depth = depth + 1; i = i + 1
        elseif c == '}' or c == ')' or c == ']' then
            if depth > 0 then depth = depth - 1 end; i = i + 1
        elseif (c == '\n' or c == ';' or c == ',') and depth == 0 then
            return i
        else
            i = i + 1
        end
    end
    return n + 1
end

-- Find the closing parenthesis of a call while ignoring strings and comments.
local function findMatchingParen(text, open)
    local depth = 1
    local i = open + 1
    while i <= #text do
        local c = text:sub(i, i)
        if c == '"' or c == "'" then
            i = skipShortString(text, i)
        elseif c == '[' then
            local e = skipLongBracket(text, i)
            i = e or (i + 1)
        elseif c == '-' and text:sub(i + 1, i + 1) == '-' then
            i = skipComment(text, i)
        elseif c == '(' then
            depth = depth + 1
            i = i + 1
        elseif c == ')' then
            depth = depth - 1
            if depth == 0 then return i end
            i = i + 1
        else
            i = i + 1
        end
    end
    return nil
end

local function getFirstParamName(params)
    return params:match('^%s*([%w_]+)')
end

local function pl_leadingDocs(body, start)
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

-- All Lua metamethods are listed here. An empty value means that LuaLS has
-- no matching @operator spelling, but the method is still a meta method.
local PL_OP_FROM_META = {
    __add = 'add', __sub = 'sub', __mul = 'mul', __div = 'div', __mod = 'mod',
    __pow = 'pow', __idiv = 'idiv', __band = 'band', __bor = 'bor', __bxor = 'bxor',
    __shl = 'shl', __shr = 'shr', __concat = 'concat', __unm = 'unm',
    __bnot = 'bnot', __len = 'len', __call = 'call',
    __eq = '', __lt = '', __le = '', __tostring = '', __index = '',
    __newindex = '', __gc = '', __mode = '', __metatable = '', __name = '',
    __pairs = '', __ipairs = '', __close = '',
}

local function parseAliasEntry(body, start, aliasNames)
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
        close = findMatchingParen(body, start + open - 2)
        if not close then return nil end
        local args = body:sub(start + open - 1, close - 1)
        if args:match('%S') then return nil end
        finish = findFieldEnd(body, close + 1)
    else
        finish = findFieldEnd(body, start)
    end
    local before = body:sub(1, start - 1)
    local docs = pl_leadingDocs(body, start)
    local isOverride = before:match('^%s*%-%-%-@override%s*$')
        or before:match('\n%s*%-%-%-@override%s*$')
    return {
        origin = origin,
        target = target,
        isStatic = separator == '.',
        start = start,
        finish = close,
        fieldFinish = finish,
        isOverride = isOverride ~= nil,
        docs = docs,
    }, finish
end

local function findAliasNames(text)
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

local function parseMethods(body, aliasNames)
    local methods = {}
    local fields = {}
    local declareFields = {}
    local classGenerics = {}
    local aliases = {}
    local declaredProperties = {}
    local n = #body
    local i = 1
    while i <= n do
        i = skipCommentsAndWhitespace(body, i, declareFields, classGenerics)
        if i > n then break end

        local aliasEntry, aliasEnd = parseAliasEntry(body, i, aliasNames or {})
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
            local fieldEnd = findFieldEnd(body, i)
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
            local parenDepth = 1
            local j = parenStart + 1
            while j <= n and parenDepth > 0 do
                local c = body:sub(j, j)
                if c == '(' then
                    parenDepth = parenDepth + 1
                    j = j + 1
                elseif c == ')' then
                    parenDepth = parenDepth - 1
                    if parenDepth == 0 then break end
                    j = j + 1
                elseif c == '"' or c == "'" then
                    j = skipShortString(body, j)
                elseif c == '[' and (body:sub(j + 1, j + 1) == '[' or body:sub(j + 1, j + 1) == '=') then
                    local e = skipLongBracket(body, j)
                    j = e or (j + 1)
                elseif c == '-' and body:sub(j + 1, j + 1) == '-' then
                    j = skipComment(body, j)
                else
                    j = j + 1
                end
            end
            local params = body:sub(parenStart + 1, j - 1)
            local funcBodyStart = j + 1

            -- 方法体深度匹配：`function/if/for/while/repeat/do` 开块，`end` 关块，`repeat...until` 特判
            -- 独立 `do`（非 while/for 尾部）也会开块，避免 `do return end` 提前截断方法体
            local depth = 1
            local lastKw = ''
            local k = funcBodyStart
            while k <= n and depth > 0 do
                local c = body:sub(k, k)
                if c == '"' or c == "'" then
                    k = skipShortString(body, k)
                elseif c == '[' and (body:sub(k + 1, k + 1) == '[' or body:sub(k + 1, k + 1) == '=') then
                    local e = skipLongBracket(body, k)
                    k = e or (k + 1)
                elseif c == '-' and body:sub(k + 1, k + 1) == '-' then
                    k = skipComment(body, k)
                else
                    if isWordBoundary(body, k - 1, n) then
                        if body:sub(k, k + 7) == 'function' and isWordBoundary(body, k + 8, n) then
                            depth = depth + 1; lastKw = 'function'; k = k + 8
                        elseif body:sub(k, k + 1) == 'if' and isWordBoundary(body, k + 2, n) then
                            depth = depth + 1; lastKw = 'if'; k = k + 2
                        elseif body:sub(k, k + 2) == 'for' and isWordBoundary(body, k + 3, n) then
                            depth = depth + 1; lastKw = 'for'; k = k + 3
                        elseif body:sub(k, k + 4) == 'while' and isWordBoundary(body, k + 5, n) then
                            depth = depth + 1; lastKw = 'while'; k = k + 5
                        elseif body:sub(k, k + 5) == 'repeat' and isWordBoundary(body, k + 6, n) then
                            depth = depth + 1; lastKw = 'repeat'; k = k + 6
                        elseif body:sub(k, k + 1) == 'do' and isWordBoundary(body, k + 2, n) then
                            -- while/for 尾部的 do 已由 while/for 计了一次，这里不能再加
                            if lastKw ~= 'while' and lastKw ~= 'for' then depth = depth + 1 end
                            lastKw = 'do'; k = k + 2
                        elseif body:sub(k, k + 3) == 'then' and isWordBoundary(body, k + 4, n) then
                            lastKw = 'then'; k = k + 4
                        elseif body:sub(k, k + 4) == 'until' and isWordBoundary(body, k + 5, n) then
                            depth = depth - 1; lastKw = 'until'
                            if depth == 0 then k = k + 5; break end
                            k = k + 5
                        elseif body:sub(k, k + 2) == 'end' and isWordBoundary(body, k + 3, n) then
                            depth = depth - 1; lastKw = 'end'
                            if depth == 0 then
                                k = k + 3
                                break
                            end
                            k = k + 3
                        else
                            k = k + 1
                        end
                    else
                        k = k + 1
                    end
                end
            end

            local getterName = name:match('^get%.(.+)$')
            local setterName = name:match('^set%.(.+)$')
            local isGetter = getterName ~= nil
            local isSetter = setterName ~= nil
            name = isGetter and getterName
                or isSetter and setterName
                or name

            local operatorName = PL_OP_FROM_META[name]
            local first = getFirstParamName(params)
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

            local kind
            if name == 'new'            then kind = 'new'
            elseif name == '__init' or name == 'constructor' then kind = 'init'
            elseif operatorName ~= nil  then kind = 'meta'
            elseif isGetter             then kind = 'getter'
            elseif isSetter             then kind = 'setter'
            elseif isStatic and (
                first == 'cls' or
                first == 'self' )       then kind = 'class'
            elseif isStatic             then kind = 'static'
                                        else kind = 'instance'
            end

            -- `constructor` is consumed as the initialization source during
            -- class definition; the generated class only keeps `__init`.
            if name == 'constructor' then name = '__init' end

            local funcBody = body:sub(funcBodyStart, k - 4)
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
                sigEnd = j + 1,
            }
            i = k
        else
            local fieldEnd = findFieldEnd(body, afterFieldStart)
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
        if type(entry) == 'table' then
            if not methodGenericStarts[entry.start] then
                explicitGenerics[#explicitGenerics + 1] = entry.text
            end
        else
            explicitGenerics[#explicitGenerics + 1] = entry
        end
    end
    return methods, fields, declareFields, aliases, declaredProperties, explicitGenerics
end

local function stripFirstParam(params)
    local firstComma = params:find(',')
    if firstComma then
        local rest = params:sub(firstComma + 1)
        rest = rest:gsub('^%s+', '')
        return rest
    else
        return ''
    end
end

local function trimBody(body)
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

local function findDslKeyword(text, from, keyword)
    local n = #text
    local i = from
    while i <= n do
        local c = text:sub(i, i)
        if c == '"' or c == "'" then
            i = skipShortString(text, i)
        elseif c == '[' then
            local e = skipLongBracket(text, i)
            i = e or (i + 1)
        elseif c == '-' and text:sub(i + 1, i + 1) == '-' then
            i = skipComment(text, i)
        elseif text:sub(i, i + #keyword - 1) == keyword then
            local before = i > 1 and text:sub(i - 1, i - 1) or '\n'
            local afterStart = i + #keyword
            local restStart = afterStart
            while restStart <= n and text:sub(restStart, restStart):match('%s') do
                restStart = restStart + 1
            end
            if not before:match('[%w_.]')
                and restStart <= n
                and (text:sub(restStart, restStart) == '"'
                    or text:sub(restStart, restStart) == "'") then
                return i
            end
            i = i + #keyword
        else
            i = i + 1
        end
    end
    return nil
end

local function findClassKeyword(text, from)
    return findDslKeyword(text, from, 'class')
end

local function findInterfaceKeyword(text, from)
    return findDslKeyword(text, from, 'interface')
end

-- Interface bodies are a flat list of string members. Only collect literals at
-- the body root; strings inside comments, long strings, or nested expressions
-- are data and must not become interface requirements.
local function collectInterfaceFields(body)
    local fields = {}
    local round, curly, square = 0, 0, 0
    local i = 1
    while i <= #body do
        local c = body:sub(i, i)
        if c == '"' or c == "'" then
            local e = skipShortString(body, i)
            if round == 0 and curly == 0 and square == 0 and e > i + 1 then
                fields[#fields + 1] = body:sub(i + 1, e - 2)
            end
            i = e
        elseif c == '[' then
            local e = skipLongBracket(body, i)
            if e then
                i = e
            else
                square = square + 1
                i = i + 1
            end
        elseif c == '-' and body:sub(i + 1, i + 1) == '-' then
            i = skipComment(body, i)
        elseif c == '(' then
            round = round + 1
            i = i + 1
        elseif c == ')' then
            if round > 0 then round = round - 1 end
            i = i + 1
        elseif c == '{' then
            curly = curly + 1
            i = i + 1
        elseif c == '}' then
            if curly > 0 then curly = curly - 1 end
            i = i + 1
        elseif c == ']' then
            if square > 0 then square = square - 1 end
            i = i + 1
        else
            i = i + 1
        end
    end
    return fields
end

local function splitInterfaceMembers(fields)
    local instanceFields = {}
    local metaFields = {}
    for _, name in ipairs(fields or {}) do
        if PL_OP_FROM_META[name] ~= nil then
            metaFields[#metaFields + 1] = name
        else
            instanceFields[#instanceFields + 1] = name
        end
    end
    return instanceFields, metaFields
end

local INTERFACE_OPERATOR_RETURNS = {
    eq = 'boolean',
    lt = 'boolean',
    le = 'boolean',
    len = 'integer',
    tostring = 'string',
}

local function interfaceOperatorDoc(interfaceName, metaName)
    local operatorName = PL_OP_FROM_META[metaName]
    if not operatorName then return nil end
    local returnType = INTERFACE_OPERATOR_RETURNS[operatorName] or interfaceName
    return ('---@operator %s: %s'):format(operatorName, returnType)
end

local function parseInterfaceBlock(text, startPos)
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

    pos = skipCommentsAndWhitespace(text, pos) or pos
    local extStart, extEnd = text:find('^:%s*extends%s*%(', pos)
    if extStart then
        pos = extEnd + 1
        while pos <= n do
            local c = text:sub(pos, pos)
            if c == ')' then
                break
            elseif c == '-' and text:sub(pos + 1, pos + 1) == '-' then
                pos = skipComment(text, pos)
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
        pos = skipCommentsAndWhitespace(text, pos) or pos
    end

    while pos <= n do
        local c = text:sub(pos, pos)
        if c == '{' then
            local braceEnd = findBraceEnd(text, pos)
            if not braceEnd then return nil end
            local body = text:sub(pos + 1, braceEnd - 1)
            fields = collectInterfaceFields(body)
            return iname, extendsList, fields, startPos, braceEnd
        elseif c == '\n' or c == ';' then
            return iname, extendsList, fields, startPos, pos - 1
        elseif c == '-' and pos < n and text:sub(pos + 1, pos + 1) == '-' then
            while pos <= n and text:sub(pos, pos) ~= '\n' do
                pos = pos + 1
            end
            return iname, extendsList, fields, startPos, pos - 1
        else
            pos = pos + 1
        end
    end

    return iname, extendsList, fields, startPos, n
end

-- 从参数列表字符串提取参数名（含 self）
local function pl_paramNames(params)
    local names = {}
    for p in (params or ''):gmatch('[%w_]+') do
        names[#names + 1] = p
    end
    return names
end

local function pl_overloadParts(line)
    local funStart = line:find('fun', 1, true)
    if not funStart then return nil end
    local n = #line
    local pos = funStart + 3
    while pos <= n and line:sub(pos, pos):match('%s') do
        pos = pos + 1
    end
    local generics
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
        pos = line:find('(', pos, true)
        if not pos then return nil end
    end
    local open = pos
    local close = findMatchingParen(line, open)
    if not close then return nil end
    local params = line:sub(open + 1, close - 1)
    local ret = line:sub(close + 1):match('^%s*:%s*(.-)%s*$')
    return params, ret, generics, open
end

local function pl_splitFirstOverloadParam(params)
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
            return params:sub(1, i - 1), params:sub(i + 1):gsub('^%s+', '')
        end
    end
    return params, ''
end

-- Add or normalize the receiver in a user-written @overload signature.
local function pl_normalizeOverloadLine(line, receiverName, receiverType, overloadReturnType)
    if not receiverType then return line end
    local params, ret, _, open = pl_overloadParts(line)
    if not params or not open then return line end

    local first, rest = pl_splitFirstOverloadParam(params)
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

local pl_genericSpecs, pl_genericNames

local function pl_genericSpecText(spec)
    return spec.bound and (spec.name .. ': ' .. spec.bound) or spec.name
end

local function pl_genericSpecListText(specs)
    local parts = {}
    for _, spec in ipairs(specs or {}) do
        parts[#parts + 1] = pl_genericSpecText(spec)
    end
    return table.concat(parts, ', ')
end

local function pl_missingGenericSpecs(docs, classGenericSpecs)
    if not classGenericSpecs or #classGenericSpecs == 0 then
        return {}
    end
    local declared = {}
    for _, spec in ipairs(pl_genericSpecs(docs or {})) do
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

local function pl_stripQuotedTypeText(text)
    local out = {}
    local i = 1
    local n = #text
    while i <= n do
        local c = text:sub(i, i)
        if c == '"' or c == "'" then
            local quote = c
            i = i + 1
            while i <= n do
                local ch = text:sub(i, i)
                if ch == '\\' then
                    i = i + 2
                elseif ch == quote then
                    i = i + 1
                    break
                else
                    i = i + 1
                end
            end
            out[#out + 1] = ' '
        elseif c == '`' then
            i = i + 1
            while i <= n and text:sub(i, i) ~= '`' do
                i = i + 1
            end
            if i <= n then i = i + 1 end
            out[#out + 1] = ' '
        elseif c == '[' and (text:sub(i + 1, i + 1) == '[' or text:sub(i + 1, i + 1) == '=') then
            local e = skipLongBracket(text, i)
            i = e or (i + 1)
            out[#out + 1] = ' '
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

local function pl_textReferencesName(text, name)
    if not text or not name or name == '' then return false end
    local stripped = pl_stripQuotedTypeText(text)
    local escaped = name:gsub('[%^%$%(%)%%%.%[%]%*%+%-%?]', '%%%1')
    return stripped:find('%f[%w_]' .. escaped .. '%f[^%w_]') ~= nil
end

local function pl_docLineTypeText(line)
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

local function pl_missingReferencedGenerics(docs, classGenericSpecs)
    local missing = pl_missingGenericSpecs(docs, classGenericSpecs)
    if #missing == 0 then return missing end
    local used = {}
    local function markBoundDependencies()
        local changed = true
        while changed do
            changed = false
            for _, spec in ipairs(missing) do
                if used[spec.name] and spec.bound then
                    for _, dep in ipairs(missing) do
                        if not used[dep.name]
                            and pl_textReferencesName(spec.bound, dep.name) then
                            used[dep.name] = true
                            changed = true
                        end
                    end
                end
            end
        end
    end
    for _, line in ipairs(docs or {}) do
        local typeText = pl_docLineTypeText(line)
        if typeText then
            for _, spec in ipairs(missing) do
                if not used[spec.name]
                    and pl_textReferencesName(typeText, spec.name) then
                    used[spec.name] = true
                end
            end
        end
    end
    -- 已写入方法文档的泛型约束（如 V: K）也可能依赖缺失的类泛型。
    for _, spec in ipairs(pl_genericSpecs(docs or {})) do
        if spec.bound then
            for _, dep in ipairs(missing) do
                if not used[dep.name]
                    and pl_textReferencesName(spec.bound, dep.name) then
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

-- Add class-level generics to source method docs only when those docs actually
-- reference the generic without declaring it. Otherwise a virtual AST doc
-- binds inferred params/self without changing the user's source text.
local function pl_rewriteMethodSourceGenerics(diffs, text, braceStart, method, classGenericSpecs)
    local missingGenerics = pl_missingReferencedGenerics(method.docs, classGenericSpecs)
    if #missingGenerics == 0 then return end
    local genericLine = '---@generic ' .. pl_genericSpecListText(missingGenerics)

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

local function pl_methodDocs(method, receiverType, skipReturn, overloadReturnType, classGenericSpecs)
    local docs = {}
    local receiverName = getFirstParamName(method.params) or 'self'
    for _, line in ipairs(method.docs or {}) do
        if not (skipReturn and (line:match('^%-%-%-@return%s')
            or line:match('^%-%-%-@return$')
            or line:match('^%-%-%-@type%s'))) then
            if line:match('^%-%-%-@overload%s') then
                line = pl_normalizeOverloadLine(
                    line, receiverName, receiverType, overloadReturnType)
            end
            docs[#docs + 1] = line
        end
    end
    local missingGenerics = pl_missingGenericSpecs(method.docs, classGenericSpecs)
    if #missingGenerics > 0 then
        table.insert(docs, 1, '---@generic ' .. pl_genericSpecListText(missingGenerics))
    end
    return docs
end

-- Emit a callable type for the constructor without its receiver parameter.
local function pl_constructorAlias(className, method, receiverType, returnType, genericNames)
    returnType = returnType or className
    local funGeneric = ''
    if genericNames and #genericNames > 0 then
        funGeneric = '<' .. table.concat(genericNames, ', ') .. '>'
    end
    local params = method and stripFirstParam(method.params) or ''
    local names = pl_paramNames(params)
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
    local receiverName = getFirstParamName(method and method.params or '') or 'self'
    for _, line in ipairs(method and method.docs or {}) do
        if line:match('^%-%-%-@overload%s') then
            local normalized = pl_normalizeOverloadLine(
                line, receiverName, receiverType or className .. '.class')
            local overloadParams, overloadRet, overloadGenericText =
                pl_overloadParts(normalized)
            if overloadParams then
                local first, rest = pl_splitFirstOverloadParam(overloadParams)
                local firstName = first:match('^%s*([%w_]+)')
                if firstName == 'self' or firstName == 'cls' then
                    overloadParams = rest
                end
                local resolvedRet = overloadRet or returnType
                local overloadGenerics = {}
                local seenOverloadGeneric = {}
                local function addOverloadGeneric(name)
                    if name and name ~= '' and not seenOverloadGeneric[name] then
                        seenOverloadGeneric[name] = true
                        overloadGenerics[#overloadGenerics + 1] = name
                    end
                end
                local ownGenerics = {}
                if overloadGenericText and overloadGenericText ~= '' then
                    ownGenerics = pl_genericNames({
                        '---@generic ' .. overloadGenericText,
                    })
                end
                local typeText = overloadParams .. ' ' .. resolvedRet
                for _, name in ipairs(genericNames or {}) do
                    if pl_textReferencesName(typeText, name) then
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

-- 从某方法的 docs 注解中返回 `@return <type>`，无则 nil
local function pl_methodReturn(docs)
    for _, dl in ipairs(docs or {}) do
        local ret = dl:match('^%-%-%-@return%s+([%S]+)')
        if ret then return ret end
    end
    return nil
end

local function pl_startsFunctionType(prefix)
    local trimmed = prefix:gsub('^%s+', '')
    return trimmed:match('^fun%f[^%w_]') ~= nil
        or trimmed:match('^async%s+fun%f[^%w_]') ~= nil
end

local function pl_docTypePrefix(text)
    local depth = 0
    local n = #text
    local i = 1
    local quote = nil
    local inFunReturn = false
    while i <= n do
        local c = text:sub(i, i)
        if quote then
            if c == '\\' and i < n then
                i = i + 2
            elseif c == quote then
                quote = nil
                i = i + 1
            else
                i = i + 1
            end
        elseif c == '"' or c == "'" or c == '`' then
            quote = c
            i = i + 1
        else
            if c == '(' or c == '[' or c == '{' or c == '<' then
                depth = depth + 1
                i = i + 1
            elseif c == ')' or c == ']' or c == '}' or c == '>' then
                if depth > 0 then depth = depth - 1 end
                i = i + 1
            elseif c == ':' and depth == 0 and not inFunReturn then
                if pl_startsFunctionType(text:sub(1, i - 1)) then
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

local function pl_docsParamTypes(docs)
    local types = {}
    for _, line in ipairs(docs or {}) do
        local name, rest = line:match('^%-%-%-@param%s+([%w_]+)%s+(.*)$')
        local optional = false
        if not name then
            name, rest = line:match('^%-%-%-@param%s+([%w_]+)%?%s+(.*)$')
            optional = name ~= nil
        end
        if name and rest then
            local typ = pl_docTypePrefix(rest)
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

local function pl_tokenizeBody(body)
    local tokens = {}
    local i = 1
    local n = #body
    local line = 1
    local function countNewlines(text)
        local _, count = text:gsub('\n', '')
        return count
    end
    while i <= n do
        local c = body:sub(i, i)
        if c == '\n' then
            line = line + 1
            i = i + 1
        elseif c == ' ' or c == '\t' or c == '\r' or c == '\f' or c == '\v' then
            i = i + 1
        elseif c == '-' and body:sub(i + 1, i + 1) == '-' then
            local e = skipComment(body, i)
            line = line + countNewlines(body:sub(i, e - 1))
            i = e
        elseif c == '"' or c == "'" then
            local startLine = line
            local e = skipShortString(body, i)
            line = line + countNewlines(body:sub(i, e - 1))
            tokens[#tokens + 1] = { kind = 'string', value = 'string', line = startLine }
            i = e
        elseif c == '[' and (body:sub(i + 1, i + 1) == '[' or body:sub(i + 1, i + 1) == '=') then
            local e = skipLongBracket(body, i)
            if e then
                local startLine = line
                line = line + countNewlines(body:sub(i, e - 1))
                tokens[#tokens + 1] = { kind = 'string', value = 'string', line = startLine }
                i = e
            else
                tokens[#tokens + 1] = { kind = 'symbol', value = '[', line = line }
                i = i + 1
            end
        elseif c:match('[%a_]') then
            local word = body:match('^[%a_][%w_]*', i)
            tokens[#tokens + 1] = { kind = 'word', value = word, line = line }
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
                tokens[#tokens + 1] = { kind = 'number', value = num, line = line }
                i = i + #num
            else
                tokens[#tokens + 1] = { kind = 'symbol', value = c, line = line }
                i = i + 1
            end
        else
            tokens[#tokens + 1] = { kind = 'symbol', value = c, line = line }
            i = i + 1
        end
    end
    return tokens
end

local pl_bodyContinuationSymbols = {
    ['.'] = true, ['['] = true, ['('] = true, [':'] = true, [','] = true,
    ['+'] = true, ['-'] = true, ['*'] = true, ['/'] = true, ['%'] = true, ['^'] = true,
    ['='] = true, ['~'] = true, ['<'] = true, ['>'] = true, ['&'] = true, ['|'] = true,
}

local function pl_blockKind(tok)
    if tok and tok.kind == 'word' then
        local v = tok.value
        if v == 'if' or v == 'do' or v == 'function' or v == 'repeat' then
            return v
        end
    end
    return nil
end

local function pl_findBlockEnd(tokens, startIdx)
    local kind = pl_blockKind(tokens[startIdx])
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

local function pl_findLoopEnd(tokens, startIdx)
    local i = startIdx + 1
    while i <= #tokens do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'do' then
                return pl_findBlockEnd(tokens, i)
            elseif v == 'function' or v == 'if' or v == 'repeat' then
                local e = pl_findBlockEnd(tokens, i)
                if not e then return nil end
                i = e
            end
        end
        i = i + 1
    end
    return nil
end

local function pl_splitIfBranches(tokens, ifIdx, endIdx)
    local branches = {}
    local hasElse = false
    local branchStart = ifIdx + 1
    local i = ifIdx + 1
    while i < endIdx do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'if' or v == 'do' or v == 'function' or v == 'repeat' then
                local e = pl_findBlockEnd(tokens, i)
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

local pl_blockAlwaysReturns
pl_blockAlwaysReturns = function(tokens, startIdx, endIdx)
    local i = startIdx
    while i <= endIdx do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'return' then
                return true
            elseif v == 'if' then
                local e = pl_findBlockEnd(tokens, i)
                if not e or e > endIdx then return false end
                local branches, hasElse = pl_splitIfBranches(tokens, i, e)
                if branches and hasElse then
                    local allReturn = true
                    for _, br in ipairs(branches) do
                        if not pl_blockAlwaysReturns(tokens, br[1], br[2]) then
                            allReturn = false
                            break
                        end
                    end
                    if allReturn then return true end
                end
                i = e + 1
            elseif v == 'do' then
                local e = pl_findBlockEnd(tokens, i)
                if not e or e > endIdx then return false end
                if pl_blockAlwaysReturns(tokens, i + 1, e - 1) then return true end
                i = e + 1
            elseif v == 'while' or v == 'for' then
                local e = pl_findLoopEnd(tokens, i)
                if not e or e > endIdx then return false end
                i = e + 1
            elseif v == 'repeat' then
                local e = pl_findBlockEnd(tokens, i)
                if not e or e > endIdx then return false end
                if pl_blockAlwaysReturns(tokens, i + 1, e - 1) then return true end
                i = e + 1
            elseif v == 'function' then
                local e = pl_findBlockEnd(tokens, i)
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

local function pl_bodyUnsafeNames(tokens)
    local unsafe = {}
    local n = #tokens
    local function markAssignmentBefore(eqIdx)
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
                markAssignmentBefore(i)
            end
        end
    end
    return unsafe
end

local function pl_bodyReturns(body)
    local tokens = pl_tokenizeBody(body)
    local stack = {}
    local returns = {}
    local function inNestedFunction()
        for _, block in ipairs(stack) do
            if block.kind == 'function' then return true end
        end
        return false
    end
    local i = 1
    while i <= #tokens do
        local tok = tokens[i]
        if tok.kind == 'word' then
            local v = tok.value
            if v == 'function' then
                stack[#stack + 1] = { kind = 'function' }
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
                if #stack > 0 then stack[#stack] = nil end
            elseif v == 'return' and not inNestedFunction() then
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
                        and pl_bodyContinuationSymbols[nextTok.value] == true
                    if not continues and nextTok.kind == 'word' then
                        continues = nextTok.value == 'and' or nextTok.value == 'or'
                    end
                    if not continues and #expr > 0 then
                        local prev = expr[#expr]
                        if prev.kind == 'symbol'
                            and pl_bodyContinuationSymbols[prev.value] == true then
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

local function pl_inferReturnTokenType(tokens, receiverName, instanceType, paramTypes, fieldTypes)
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

local function pl_inferMethodReturnType(method, classmeta, instanceType, allmeta)
    if not method or not method.body or method.body == '' then return nil end
    for _, line in ipairs(method.docs or {}) do
        if line:match('^%-%-%-@return%s') or line:match('^%-%-%-@return$')
            or line:match('^%-%-%-@overload%s')
            or line:match('^%-%-%-@type%s') then
            return nil
        end
    end
    local returns, tokens = pl_bodyReturns(method.body)
    if #returns == 0 then return nil end
    local unsafe = pl_bodyUnsafeNames(tokens)
    local paramTypes = pl_docsParamTypes(method.docs)
    local receiverName = getFirstParamName(method.params) or 'self'
    if unsafe[receiverName] then receiverName = nil end
    if receiverName then paramTypes[receiverName] = nil end
    for name in pairs(unsafe) do paramTypes[name] = nil end
    local fieldTypes = {}
    local seenMeta = {}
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
        local typ = pl_inferReturnTokenType(
            expr, receiverName, instanceType, paramTypes, fieldTypes)
        if not typ then return nil end
        if typ == 'nil' then
            hasNil = true
        elseif not seenType[typ] then
            seenType[typ] = true
            types[#types + 1] = typ
        end
    end
    if not pl_blockAlwaysReturns(tokens, 1, #tokens) then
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

-- 若除首参外所有参数都已标注 `@param <名> <类型>`，返回第 2 参数类型（二元操作符操作数）
local function pl_operatorOperand(docs, params)
    local names = pl_paramNames(params)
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

local function pl_emitOperator(out, operatorName, docs, params)
    local userOperator
    for _, line in ipairs(docs or {}) do
        userOperator = line:match('^%-%-%-@operator%s+(.+)')
        if userOperator then
            out[#out + 1] = '---@operator ' .. userOperator
            return
        end
    end
    if not operatorName or operatorName == '' then return end
    local ret = pl_methodReturn(docs)
    if not ret then return end
    if operatorName == 'len' or #pl_paramNames(params or '') < 2 then
        out[#out + 1] = '---@operator ' .. operatorName .. ': ' .. ret
    else
        local operand = pl_operatorOperand(docs, params)
        if operand then
            out[#out + 1] = ('---@operator %s(%s): %s')
                :format(operatorName, operand, ret)
        else
            out[#out + 1] = '---@operator ' .. operatorName .. ': ' .. ret
        end
    end
end

local function pl_tokenizeDocType(text)
    local tokens = {}
    local i = 1
    local n = #text
    local function push(kind, s, e)
        tokens[#tokens + 1] = {
            kind = kind,
            start = s,
            finish = e,
            value = text:sub(s, e),
        }
    end
    while i <= n do
        local c = text:sub(i, i)
        if c:match('%s') then
            i = i + 1
        elseif c == '"' or c == "'" then
            local s = i
            local quote = c
            i = i + 1
            while i <= n do
                local ch = text:sub(i, i)
                if ch == '\\' then
                    i = i + 2
                elseif ch == quote then
                    i = i + 1
                    break
                else
                    i = i + 1
                end
            end
            push('string', s, math.min(i - 1, n))
        elseif c == '`' then
            local s = i
            i = i + 1
            while i <= n and text:sub(i, i) ~= '`' do
                i = i + 1
            end
            if i <= n then i = i + 1 end
            push('code', s, math.min(i - 1, n))
        elseif c == '[' and (text:sub(i + 1, i + 1) == '[' or text:sub(i + 1, i + 1) == '=') then
            local s = i
            local e = skipLongBracket(text, i)
            i = e or (i + 1)
            push('string', s, math.min(i - 1, n))
        elseif text:sub(i, i + 3) == '...' then
            push('symbol', i, i + 2)
            i = i + 3
        elseif text:sub(i, i + 1) == '..' then
            push('symbol', i, i + 1)
            i = i + 2
        elseif text:sub(i, i + 1) == '[]' then
            push('symbol', i, i + 1)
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
            push('name', s, i - 1)
        elseif c:match('%d') or (c == '-' and text:sub(i + 1, i + 1):match('%d')) then
            local s = i
            if c == '-' then i = i + 1 end
            while i <= n and text:sub(i, i):match('%d') do
                i = i + 1
            end
            push('integer', s, i - 1)
        else
            push('symbol', i, i)
            i = i + 1
        end
    end
    return tokens
end

local function pl_extractDocType(text)
    if not text then return nil end
    text = text:gsub('^%s+', '')
    local tokens = pl_tokenizeDocType(text)
    if #tokens == 0 then return nil end

    local pos = 1
    local parseType, parseTypeUnit, parseFunctionType

    local function consume()
        local t = tokens[pos]
        pos = pos + 1
        return t
    end

    local function consumeSymbol(sym)
        local t = tokens[pos]
        if t and t.kind == 'symbol' and t.value == sym then
            pos = pos + 1
            return t
        end
        return nil
    end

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

local function pl_declareFieldNameType(line)
    local spec = line:match('^%-%-%-@field%s+(.+)$')
    if not spec then return nil, nil end
    local first, rest = spec:match('^([%w_]+)%s+(.+)$')
    if first == 'public' or first == 'protected'
        or first == 'private' or first == 'package' then
        spec = rest
    end
    local name, optional, typText = spec:match('^([%w_]+)(%??)%s+(.+)$')
    if not (name and typText) then return nil, nil end
    local typ, isOptional, compound = pl_extractDocType(typText)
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

-- 从类体字段声明和 getter 返回值建立属性类型索引。
local function pl_fieldTypes(declareFields, methods)
    local types = {}
    for _, line in ipairs(declareFields or {}) do
        local name, typ = pl_declareFieldNameType(line)
        if name and typ then
            types[name] = typ
        end
    end
    for _, method in ipairs(methods or {}) do
        if method.kind == 'getter' and not types[method.name] then
            local ret = pl_methodReturn(method.docs)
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

local function pl_hasParamDoc(docs, name)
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

-- 只从单一、直接的字段赋值推导参数，避免把复杂表达式误认为参数类型来源。
local function pl_methodParamTypes(method, fieldTypes)
    local params = pl_paramNames(method.params)
    if #params < 2 then return {} end
    local inferred = method.inferred or {}

    local function add(name, typ)
        if not name or not typ or name == params[1] or pl_hasParamDoc(method.docs, name) then
            return
        end
        if inferred[name] and inferred[name] ~= typ then
            inferred[name] = false
        else
            inferred[name] = typ
        end
    end

    if method.kind == 'setter' then
        -- set.<property> 的属性名已经在 parseMethods 中去掉了 set. 前缀。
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

    for name, typ in pairs(inferred) do
        if not typ then inferred[name] = nil end
    end
    return inferred
end

-- 把顶层逗号分隔的参数列表切成字符串表，忽略括号/字符串/长注释/长字符串内的逗号。
-- 起始位置位于 `(` 之后，结束位置在匹配的 `)` 之前。
local function pl_splitCallArgs(body, open, close)
    local args = {}
    local round, curly, square = 0, 0, 0
    local i = open
    local start = open
    while i <= close do
        local c = body:sub(i, i)
        if c == '"' or c == "'" then
            i = skipShortString(body, i)
        elseif c == '[' then
            local e = skipLongBracket(body, i)
            if e then
                i = e
            else
                square = square + 1
                i = i + 1
            end
        elseif c == '-' and body:sub(i + 1, i + 1) == '-' then
            i = skipComment(body, i)
        elseif c == '(' then
            round = round + 1
            i = i + 1
        elseif c == ')' then
            if round > 0 then round = round - 1 end
            i = i + 1
        elseif c == '{' then
            curly = curly + 1
            i = i + 1
        elseif c == '}' then
            if curly > 0 then curly = curly - 1 end
            i = i + 1
        elseif c == ']' then
            if square > 0 then square = square - 1 end
            i = i + 1
        elseif c == ',' and round == 0 and curly == 0 and square == 0 then
            args[#args + 1] = body:sub(start, i - 1)
            start = i + 1
            i = i + 1
        else
            i = i + 1
        end
    end
    if i > start then args[#args + 1] = body:sub(start, close) end
    return args
end

local function pl_isCodePosition(text, target)
    local i = 1
    while i < target do
        local c = text:sub(i, i)
        if c == '"' or c == "'" then
            local e = skipShortString(text, i)
            if e > target then return false end
            i = e
        elseif c == '[' then
            local e = skipLongBracket(text, i)
            if e then
                if e > target then return false end
                i = e
            else
                i = i + 1
            end
        elseif c == '-' and text:sub(i + 1, i + 1) == '-' then
            local e = skipComment(text, i)
            if e > target then return false end
            i = e
        else
            i = i + 1
        end
    end
    return true
end

-- 在 body 中找出对名字 `name` 的调用，并把实参列表表返回，每条以 `parentParamName` 形式追加。
local function pl_collectSuperCalls(body, name)
    local calls = {}
    local i = 1
    while i <= #body do
        -- super(Cls, self):name(args)
        local found, finish = body:find('super%s*%(%s*[%w_]+%s*,%s*self%s*%)%s*:%s*' .. name .. '%s*%(', i)
        if not found then
            -- super():name(args)
            found, finish = body:find('super%s*%(%s*%)%s*:%s*' .. name .. '%s*%(', i)
        end
        if found and pl_isCodePosition(body, found) then
            local close = findMatchingParen(body, finish)
            if close then
                calls[#calls + 1] = pl_splitCallArgs(body, finish + 1, close - 1)
                i = close + 1
            else
                i = finish + 1
            end
        else
            -- Parent.name(self, args...)  或  Parent:name(args)
            found, finish = body:find('[%w_]+%s*%:%s*' .. name .. '%s*%(', i)
            if not found then
                found, finish = body:find('[%w_]+%s*%.%s*' .. name .. '%s*%(%s*self%s*,', i)
            end
            if found and pl_isCodePosition(body, found) then
                local close = findMatchingParen(body, finish)
                if close then
                    local args = pl_splitCallArgs(body, finish + 1, close - 1)
                    -- 对 Parent.name(self, ...) 形式：跳过首个 self 实参
                    local isDotCall = body:sub(finish - 1, finish - 1) == '.'
                    if isDotCall and args[1] and args[1]:match('^%s*self%s*$') then
                        table.remove(args, 1)
                    end
                    calls[#calls + 1] = args
                    i = close + 1
                else
                    i = finish + 1
                end
            else
                i = i + 1
            end
        end
    end
    return calls
end

-- Constructor-only shorthand: `super()(args...)` forwards to the parent
-- constructor without naming `__init` explicitly.
local function pl_collectConstructorSuperCalls(body)
    local calls = {}
    local i = 1
    while i <= #body do
        local found, finish = body:find('super%s*%(%s*%)%s*%(', i)
        if not found then break end
        if pl_isCodePosition(body, found) then
            local close = findMatchingParen(body, finish)
            if close then
                calls[#calls + 1] = pl_splitCallArgs(body, finish + 1, close - 1)
                i = close + 1
            else
                i = finish + 1
            end
        else
            i = finish + 1
        end
    end
    return calls
end

-- 若子类方法 body 调用了父类同名方法并按位置转发参数，则继承父类参数已知类型。
local function pl_superParamTypes(method, classmeta, allmeta)
    if not classmeta or not classmeta.parent then return {} end
    local params = pl_paramNames(method.params)
    if #params < 2 then return {} end
    local myInferred = method.inferred or {}
    local extra = {}

    local function need(name) return params[1] ~= name and not myInferred[name] and not pl_hasParamDoc(method.docs, name) end

    local function add(name, typ)
        if not name or not typ or not need(name) then return end
        extra[name] = typ
    end

    local calls = pl_collectSuperCalls(method.body or '', method.name)
    if method.kind == 'init' then
        for _, args in ipairs(pl_collectConstructorSuperCalls(method.body or '')) do
            calls[#calls + 1] = args
        end
    end
    if #calls == 0 then return extra end

    local visit, curClass = 0, classmeta
    while curClass and curClass.parent do
        visit = visit + 1
        if visit > 16 then break end
        local parentMeta = allmeta and allmeta[curClass.parent]
        local parentMethod = parentMeta and parentMeta.methods[method.name]
        local parentParamTypes = {}
        if parentMethod then
            for i, pname in ipairs(pl_paramNames(parentMethod.params)) do
                local typ = parentMethod.inferred and parentMethod.inferred[pname]
                if not typ then
                    for _, line in ipairs(parentMethod.docs or {}) do
                        local docName, docType = line:match('^%-%-%-@param%s+([%w_]+)%s+(.+)$')
                        if docName == pname and docType then typ = docType:gsub('%s+$', '') end
                    end
                end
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

-- Find the @static annotation in the comment lines
local function pl_isStaticMember(docs)
    for _, line in ipairs(docs or {}) do
        if line:match('^%-%-%-@static') then
            return true
        end
    end
    return false
end

-- Derive class-dependent placement from the classification produced by
-- parseMethods. This function must not reclassify the method.
local function pl_methodInfo(method, classname, instanceType)
    instanceType = instanceType or classname
    local kind = method.kind
    local first = getFirstParamName(method.params)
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

-- An alias has two independent method identities: its exposed name decides
-- the owner, while its target supplies the callable signature.
local function pl_aliasMethodInfo(alias, target, classname, instanceType)
    local name = alias.origin
    local first = target and getFirstParamName(target.params or '')
    local operatorName = PL_OP_FROM_META[name]
    local kind
    if name == 'new' then
        kind = 'new'
    elseif name == '__init' or name == 'constructor' then
        kind = 'init'
    elseif operatorName ~= nil then
        kind = 'meta'
    elseif alias.isStatic then
        kind = (first == 'cls' or first == 'self') and 'class' or 'static'
    else
        kind = 'instance'
    end
    local info = pl_methodInfo({
        kind = kind,
        params = target and target.params or '',
    }, classname, instanceType)
    info.kind = kind
    info.operatorName = operatorName
    return info
end

-- Alias stubs must not assume that the DSL class name is a visible global.
-- Keep the class object local to the generated expression instead.
local function pl_aliasTargetExpression(owner, target, suppressUndefined)
    local className = owner:gsub('%.__proto$', '')
    local member = owner == className and target or '__proto.' .. target
    local diagnostic = suppressUndefined and 'undefined-field' or nil
    return '(function()\n'
        .. '    ---@class ' .. className .. '.class\n'
        .. '    local ' .. className .. '\n'
        .. (diagnostic and '    ---@diagnostic disable-next-line: ' .. diagnostic .. '\n' or '')
        .. '    return ' .. className .. '.' .. member .. '\n'
        .. 'end)()'
end

local function pl_hasGetClassOverride(classmeta, allmeta)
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

local function pl_inferredParamTypes(method, fieldTypes, classmeta, allmeta)
    local inferred = pl_methodParamTypes(method, fieldTypes)
    method.inferred = inferred
    if classmeta and allmeta then
        for name, typ in pairs(pl_superParamTypes(method, classmeta, allmeta)) do
            inferred[name] = typ
        end
    end
    return inferred
end

local function pl_inferredParamDocs(method, fieldTypes, classmeta, allmeta)
    local inferred = pl_inferredParamTypes(method, fieldTypes, classmeta, allmeta)
    local docs = {}
    for _, name in ipairs(pl_paramNames(method.params)) do
        if inferred[name] and not pl_hasParamDoc(method.docs, name) then
            docs[#docs + 1] = ('---@param %s %s'):format(name, inferred[name])
        end
    end
    return docs
end

-- Force the source `new` declaration to declare a single return of its own
-- class.  Rewriting the original docs keeps the declaration honest and lets
-- LuaLS's built-in `return-type-mismatch`, `missing-return` and
-- `missing-return-value` diagnostics check the original constructor body.
local function pl_rewriteNewSourceDocs(diffs, text, className, returnType, braceStart, method, classGenericSpecs)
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

    local missingGenerics = pl_missingGenericSpecs(method.docs, classGenericSpecs)
    local genericLine = #missingGenerics > 0
        and ('---@generic ' .. pl_genericSpecListText(missingGenerics)) or nil

    local docLines = method.docLines or {}
    if #docLines > 0 then
        local receiverName = getFirstParamName(method.params) or 'self'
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
                replacement = pl_normalizeOverloadLine(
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

pl_genericSpecs = function(lines)
    local specs = {}
    local seen = {}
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

pl_genericNames = function(lines)
    local names = {}
    for _, spec in ipairs(pl_genericSpecs(lines)) do
        names[#names + 1] = spec.name
    end
    return names
end

-- 顶层没有独立类级声明时，从构造器文档中提取“实际被使用”的泛型符号作为
-- 类泛型；构造器多出的未使用泛型（例如仅出现在 @generic 行里的临时符号）
-- 仍保留为构造器方法级泛型。
local function pl_resolveClassGenericSpecs(classGenerics, methods, declareFields)
    local explicit = pl_genericSpecs(classGenerics)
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

    local declared = pl_genericSpecs(ctor.docs)
    if #declared == 0 then return {} end

    local typeTexts = {}
    for _, line in ipairs(ctor.docs or {}) do
        if not line:match('^%-%-%-@generic%s') and not line:match('^%-%-%-@generic$') then
            local typeText = pl_docLineTypeText(line)
            if typeText then
                typeTexts[#typeTexts + 1] = typeText
            end
        end
    end
    for _, df in ipairs(declareFields or {}) do
        local _, fieldType = pl_declareFieldNameType(df)
        if fieldType then
            typeTexts[#typeTexts + 1] = fieldType
        end
    end

    local used = {}
    local usedCount = 0
    for _, spec in ipairs(declared) do
        for _, typeText in ipairs(typeTexts) do
            if pl_textReferencesName(typeText, spec.name) then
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
                        and pl_textReferencesName(spec.bound, dep.name) then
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

---@class diff
---@field start  integer
---@field finish integer
---@field text   string

---@param uri  string
---@param text string
---@return diff[]?
function OnSetText(uri, text)
    -- A file may lose its last DSL declaration during reload. Clear the
    -- per-file caches before the early return so old diagnostics cannot leak.
    __sc_implpos[uri] = {}
    __sc_overridepos[uri] = {}
    __sc_classmeta[uri] = {}
    local hasClass = findClassKeyword(text, 1)
    local hasInterface = findInterfaceKeyword(text, 1)
    if not hasClass and not hasInterface then
        return
    end
    local diffs = {}
    local aliasNames = findAliasNames(text)

    local pos = 1
    local n = #text
    while pos <= n do
        local nextClass = findClassKeyword(text, pos)
        local nextInterface = findInterfaceKeyword(text, pos)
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
            local iname, extendsList, fields, iStart, iEnd = parseInterfaceBlock(text, nextPos)
            if not iname then
                pos = nextPos + 9
            else
                local instanceFields, metaFields = splitInterfaceMembers(fields)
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
                    local operatorDoc = interfaceOperatorDoc(iname, f)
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
                    start  = iEnd + 1,
                    finish = iEnd,
                    text   = '\n' .. table.concat(out, '\n') .. '\n',
                }
                pos = iEnd + 1
            end
        else
            local className, parentName, implementsList, classStart, classEnd, body, braceStart, impKwStart, impFin = parseClassBlock(text, nextPos)
            if not className then
                pos = nextPos + 5
            else
                if not classResultIsRhs(text, classStart) then
                    diffs[#diffs + 1] = {
                        start = classStart,
                        finish = classStart - 1,
                        text = className .. ' = ',
                    }
                end
                local methods, fields, declareFields, aliases, declaredProperties, classGenerics = parseMethods(body, aliasNames)
                local classGenericSpecs = pl_resolveClassGenericSpecs(classGenerics, methods, declareFields)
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
                local newMethod = nil
                local initMethod = nil
                for _, m in ipairs(methods) do
                    if m.kind == 'new' then newMethod = m end
                    if m.kind == 'init' then initMethod = m end
                end
                local newSource = newMethod or initMethod
                local inheritedNewSource = false
                if not newSource and parentName then
                    local parentMeta = __sc_classmeta[uri][parentName]
                    if parentMeta then
                        newSource = parentMeta.newSource
                        inheritedNewSource = newSource ~= nil
                    end
                end
                local constructorGenericNames = {}
                local seenConstructorGeneric = {}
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
                    for _, name in ipairs(pl_genericNames(newSource.docs)) do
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
                    aliasInfoMeta[aliasEntry.origin] = pl_aliasMethodInfo(
                        aliasEntry, methodMeta[aliasEntry.target], className, instanceType)
                end
                __sc_classmeta[uri][className] = {
                    methods = methodMeta,
                    properties = propertyMeta,
                    declaredProperties = declaredProperties,
                    fieldTypes = pl_fieldTypes(declareFields, methods),
                    parent = parentName,
                    implements = implementsList or {},
                    aliases = aliases,
                    aliasInfo = aliasInfoMeta,
                    genericNames = classGenericNames,
                    genericSpecs = classGenericSpecs,
                    genericInstanceType = instanceType,
                }
                local classmeta = __sc_classmeta[uri][className]
                classmeta.newSource = newSource
                if #classGenericNames > 0 then
                    for _, m in ipairs(methods) do
                        if m.kind ~= 'static' and m.kind ~= 'class' and m.kind ~= 'new' then
                            pl_rewriteMethodSourceGenerics(
                                diffs, text, braceStart, m, classGenericSpecs)
                        end
                    end
                end
                local parent = parentName or 'object'
                local out = {}

                local metaMembers = {}
                for _, m in ipairs(methods) do
                    if m.isMeta and m.kind ~= 'new' and m.kind ~= 'init' then
                        metaMembers[#metaMembers + 1] = m.name
                    end
                end
                for _, a in ipairs(aliases) do
                    local aliasInfo = aliasInfoMeta[a.origin]
                    if aliasInfo and aliasInfo.kind == 'meta' then
                        metaMembers[#metaMembers + 1] = a.origin
                    end
                end

                local overrideMethods = {}
                local seenOverride = {}
                for _, m in ipairs(methods) do
                    if m.isOverride and m.name ~= 'new' and not seenOverride[m.name] then
                        seenOverride[m.name] = true
                        overrideMethods[#overrideMethods + 1] = {
                            name = m.name,
                            isMeta = m.isMeta,
                            start = braceStart + m.sourceStart,
                            finish = braceStart + m.sourceFinish,
                        }
                    end
                end
                for _, a in ipairs(aliases) do
                    local aliasInfo = aliasInfoMeta[a.origin]
                    if a.isOverride and not seenOverride[a.origin] then
                        seenOverride[a.origin] = true
                        overrideMethods[#overrideMethods + 1] = {
                            name = a.origin,
                            isMeta = aliasInfo and aliasInfo.kind == 'meta' or false,
                            start = braceStart + a.start,
                            finish = braceStart + a.finish,
                        }
                    end
                end
                if #overrideMethods > 0 then
                    __sc_overridepos[uri][className] = {
                        parent = parentName,
                        interfaces = implementsList or {},
                        methods = overrideMethods,
                    }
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
                    local fieldName = pl_declareFieldNameType(df)
                    if fieldName then
                        explicitFieldNames[fieldName] = true
                    end
                end
                -- 声明过的 property 也需要成为类字段，才能让泛型类的属性类型随实例类型绑定。
                for propertyName, property in pairs(classmeta.properties) do
                    if property.declared and property.getter and not explicitFieldNames[propertyName] then
                        local propertyType = classmeta.fieldTypes[propertyName]
                        if not propertyType then
                            propertyType = pl_inferMethodReturnType(
                                property.getter, classmeta, instanceType, __sc_classmeta[uri])
                        end
                        if propertyType then
                            out[#out + 1] = '---@field ' .. propertyName .. ' ' .. propertyType
                        end
                    end
                end
                -- 元方法 → @operator 标注（元方法带 @return 才生成；参数全标注则附操作数类型）
                for _, m in ipairs(methods) do
                    pl_emitOperator(out, m.operatorName, m.docs, m.params)
                end
                for _, a in ipairs(aliases) do
                    local aliasInfo = aliasInfoMeta[a.origin]
                    if aliasInfo and aliasInfo.kind == 'meta' then
                        local targetMethod = methodMeta[a.target]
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
                        pl_emitOperator(out, aliasInfo.operatorName, docs,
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
                        local aliasInfo = aliasInfoMeta[a.origin]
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

                if newMethod then
                    pl_rewriteNewSourceDocs(diffs, text, className, genericReturnType, braceStart, newMethod, classGenericSpecs)
                    local paramStr = stripFirstParam(newMethod.params)
                    for _, docLine in ipairs(pl_methodDocs(
                        newMethod, className .. '.class', true, genericReturnType, classGenericSpecs)) do
                        out[#out + 1] = docLine
                    end
                    for _, docLine in ipairs(pl_inferredParamDocs(newMethod, classmeta.fieldTypes, classmeta, __sc_classmeta[uri])) do
                        out[#out + 1] = docLine
                    end
                    out[#out + 1] = '---@return ' .. genericReturnType
                    out[#out + 1] = 'function ' .. className .. ':new(' .. paramStr .. ')return self.__proto end'
                    out[#out + 1] = pl_constructorAlias(
                        className, newMethod, className .. '.class',
                        genericReturnType, constructorGenericNames)
                elseif initMethod then
                    local paramStr = stripFirstParam(initMethod.params)
                    for _, docLine in ipairs(pl_methodDocs(
                        initMethod, className .. '.class', true, genericReturnType, classGenericSpecs)) do
                        out[#out + 1] = docLine
                    end
                    for _, docLine in ipairs(pl_inferredParamDocs(initMethod, classmeta.fieldTypes, classmeta, __sc_classmeta[uri])) do
                        out[#out + 1] = docLine
                    end
                    out[#out + 1] = '---@return ' .. genericReturnType
                    out[#out + 1] = 'function ' .. className .. ':new(' .. paramStr .. ')return self.__proto end'
                    out[#out + 1] = pl_constructorAlias(
                        className, initMethod, className .. '.class',
                        genericReturnType, constructorGenericNames)
                else
                    local paramStr = newSource and stripFirstParam(newSource.params) or ''
                    if inheritedNewSource and newSource then
                        local sourceDocs = pl_methodDocs(
                            newSource, className .. '.class', true, genericReturnType, classGenericSpecs)
                        local sourceParams = newSource.params or ''
                        local sourceInferred = newSource.inferred or {}
                        for _, docLine in ipairs(sourceDocs) do
                            out[#out + 1] = docLine
                        end
                        for _, name in ipairs(pl_paramNames(sourceParams)) do
                            local typ = sourceInferred[name]
                            if typ and not pl_hasParamDoc(sourceDocs, name) then
                                out[#out + 1] = ('---@param %s %s'):format(name, typ)
                            end
                        end
                    elseif #classGenericNames > 0 then
                        out[#out + 1] = '---@generic ' .. pl_genericSpecListText(classGenericSpecs)
                    end
                    out[#out + 1] = '---@return ' .. genericReturnType
                    out[#out + 1] = 'function ' .. className .. ':new(' .. paramStr .. ')return self.__proto end'
                    out[#out + 1] = pl_constructorAlias(
                        className, newSource, className .. '.class',
                        genericReturnType, constructorGenericNames)
                end

                -- object:getClass() returns the concrete class object at runtime.
                -- Keep an explicit override authoritative, including inherited ones.
                if not pl_hasGetClassOverride(classmeta, __sc_classmeta[uri]) then
                    out[#out + 1] = '---@return ' .. className .. '.class'
                    out[#out + 1] = 'function ' .. className .. '.__proto:getClass() return self.__class end'
                end

                for _, f in ipairs(fields) do
                    local isStatic = pl_isStaticMember(f.docs)
                    for _, docLine in ipairs(f.docs) do
                        out[#out + 1] = docLine
                    end
                    if isStatic then
                        out[#out + 1] = className .. '.' .. f.name .. ' = ' .. (f.value or 'nil')
                    else
                        out[#out + 1] = className .. '.__proto.' .. f.name .. ' = ' .. (f.value or 'nil')
                    end
                end

                for propertyName, property in pairs(classmeta.properties) do
                    if property.declared then
                        local getter = property.getter
                        local info = getter and pl_methodInfo(getter, className, instanceType)
                        local receiverType = info and info.receiverType or instanceType
                        local params = getter and getter.params or 'self'
                        if params:match('^%s*$') then
                            params = '_self'
                        end
                        local hasSelf = params:match('^%s*self%s*$') ~= nil
                            or params:match('^%s*self%s*[,)]') ~= nil
                        out[#out + 1] = className .. '.__proto.' .. propertyName .. ' = ('
                        if #classGenericNames > 0 then
                            out[#out + 1] = '    ---@generic ' .. pl_genericSpecListText(classGenericSpecs)
                        end
                        if hasSelf then
                            out[#out + 1] = '    ---@param self ' .. receiverType
                        end
                        local propertyType = getter and classmeta.fieldTypes[propertyName]
                        if not propertyType and getter then
                            propertyType = pl_inferMethodReturnType(
                                getter, classmeta, instanceType, __sc_classmeta[uri])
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
                            local trimmed = trimBody(getter.body)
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

                for _, m in ipairs(methods) do
                    local info = pl_methodInfo(m, className, instanceType)
                    if m.kind == 'new' then
                    elseif m.isProperty then
                    else
                        local receiverType = info.receiverType
                        local methodClassGenerics = nil
                        if m.kind == 'instance' or m.kind == 'meta' or m.kind == 'init' then
                            methodClassGenerics = classGenericSpecs
                        end
                        for _, docLine in ipairs(pl_methodDocs(
                            m, info.receiverType, nil, nil, methodClassGenerics)) do
                            out[#out + 1] = docLine
                        end
                        for _, docLine in ipairs(pl_inferredParamDocs(m, classmeta.fieldTypes, classmeta, __sc_classmeta[uri])) do
                            out[#out + 1] = docLine
                        end
                        -- 挂载目标：元方法/静态方法挂类对象，其余挂实例
                        if receiverType and info.receiverName and not info.usesColon
                        and not pl_hasParamDoc(m.docs, info.receiverName) then
                            out[#out + 1] = '---@param ' .. info.receiverName .. ' ' .. receiverType
                        end
                        if methodClassGenerics and #methodClassGenerics > 0 then
                            local inferredReturn = pl_inferMethodReturnType(
                                m, classmeta, instanceType, __sc_classmeta[uri])
                            if inferredReturn then
                                out[#out + 1] = '---@return ' .. inferredReturn
                            end
                        end
                        if info.usesColon then
                            local cleanParams = stripFirstParam(m.params)
                            out[#out + 1] = 'function ' .. info.target .. ':' .. m.name .. '(' .. cleanParams .. ')'
                        else
                            out[#out + 1] = 'function ' .. info.target .. '.' .. m.name .. '(' .. m.params .. ')'
                        end
                        if receiverType and info.receiverName then
                            out[#out + 1] = '    ' .. info.receiverName .. ' = ' .. info.receiverName .. ' ---@class ' .. receiverType
                        end
                        if m.body and #m.body > 0 then
                            local trimmed = trimBody(m.body)
                            if #trimmed > 0 then
                                out[#out + 1] = '    ---@diagnostic disable'
                                out[#out + 1] = trimmed
                                out[#out + 1] = '    ---@diagnostic enable'
                            end
                        end
                        out[#out + 1] = 'end'
                    end
                end

                local methodByName = {}
                for _, m in ipairs(methods) do
                    methodByName[m.name] = m
                end
                for _, a in ipairs(aliases) do
                    local targetMethod = methodByName[a.target]
                    local originInfo = pl_aliasMethodInfo(a, targetMethod, className, instanceType)
                    local targetInfo = targetMethod
                        and pl_methodInfo(targetMethod, className, instanceType)
                    local originOwner = originInfo.target
                    local targetOwner = targetInfo and targetInfo.target or originOwner
                    local fieldFinish = tonumber(a.fieldFinish)
                        or tonumber(a.finish)
                        or 1
                    local sourceText = '\n '
                        .. a.origin .. ' = '
                        .. pl_aliasTargetExpression(targetOwner, a.target) .. ';'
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
                if #declareFields > 0 then
                    -- 原始类体里的 ---@field（其前无 ---@class）会触发 doc-field-no-class。
                    -- 在此（表体开始处）禁用，到生成的类注解块前再启用，仅覆盖这一小段。
                    diffs[#diffs + 1] = {
                        start  = braceStart + 1,
                        finish = braceStart,
                        text   = '---@diagnostic disable: doc-field-no-class\n',
                    }
                    out[#out + 1] = '---@diagnostic enable: doc-field-no-class'
                end

                -- 旧的 @override 检查实现：通过访问伪造的父类字段间接触发
                -- undefined-field。现在由下方的 invalid-override 诊断器直接检查，
                -- 保留这段注释作为旧实现的对照，避免与新诊断重复报警。
                --[[
                local overrideNames = {}
                local seenOv = {}
                for _, m in ipairs(methods) do
                    if m.isOverride and m.name ~= 'new' and not seenOv[m.name] then
                        seenOv[m.name] = true
                        overrideNames[#overrideNames + 1] = m.name
                    end
                end
                table.sort(overrideNames)
                if #overrideNames > 0 and parentName then
                    out[#out + 1] = '---@diagnostic disable-next-line: unused-function, unused-local, redefined-local'
                    out[#out + 1] = 'local function __ls_override_check__()'
                    out[#out + 1] = '    ---@class ' .. parentName
                    out[#out + 1] = '    local _ = {}'
                    out[#out + 1] = '    local override_method'
                    for _, nm in ipairs(overrideNames) do
                        out[#out + 1] = '    override_method = _.' .. nm
                    end
                    out[#out + 1] = '    return override_method'
                    out[#out + 1] = 'end'
                end
                ]]--

                diffs[#diffs + 1] = {
                    start  = classEnd + 1,
                    finish = classEnd,
                    text   = '\n' .. table.concat(out, '\n'),
                }

                -- 直接在用到 super 的方法内注入局部 `super`（返回基类实例类型），把 `super(Child, self)` 的
                -- 接收者锚定为基类实例。插入点放在方法签名右括号后的下一行，避免挤占用户的签名行。
                for _, m in ipairs(methods) do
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
                if #implementsList > 0 and impKwStart and impFin then
                    __sc_implpos[uri][className] = { start = impKwStart, finish = impFin }
                end
                pos = classEnd + 1
            end
        end
    end

    local allmeta = __sc_classmeta[uri]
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

-- ==================================== OnTransformAst 自注入 ====================================
-- 通过 luadoc.buildAndBindDoc 把原始 DSL 方法体里的 self 参数绑定为类类型。
-- 目的：让编辑器对原始 `foo = function(self)` 中的 self 悬停出类型，并参与 field 检查。
-- 这与 OnSetText 的"方法体重发"互补（后者只类型化重发副本，不作用于原始 self）。
-- markVirtual 标记保证不污染高亮。
-- 注：parser.luadoc / parser.guide 是 LuaLS 内部模块，用 pcall + ok_ 兜底，缺省时静默降级。

---构造虚拟短注释、绑定到指定源节点，并可选加入绑定组
---@param ast table
---@param src table 目标源节点
---@param t string   注释标签，如 "param"
---@param value string 注释内容
---@param pos integer
---@param group? table 成功绑定后的文档组
---@return table?
local function pl_addDoc(ast, src, t, value, pos, group)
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

-- LuaLS treats `---@param self Class` as a type reference only.  Bind a
-- virtual class doc to the receiver as well, so visibility checks can see
-- that the original DSL method body executes in Class's context.
local function pl_bindClassToParam(ast, param, classname)
    if not param or not classname then
        return
    end
    local doc = pl_addDoc(ast, param, 'class', classname, param.start - 1)
    if not doc then
        return
    end
    param.bindDocs = param.bindDocs or {}
    param.bindDocs[#param.bindDocs + 1] = doc
    doc.bindSource = param
end

-- A class-owned method may create an instance through its class receiver:
-- `local value = cls:new(...)`. The return type has no @class annotation
-- which causes visibility and inject-field checks to fail.
-- So bind the local reference to the concrete class as well.
local function pl_unwrapAssignedValue(value)
    while value and value.type == 'select' do
        value = value.vararg
    end
    return value
end

local function pl_bindCreatedInstance(ast, source, classname)
    if not source or source.type ~= 'local' or not classname
    or guide.isParam(source) then
        return
    end
    local value = pl_unwrapAssignedValue(source.value)
    if not value or value.type ~= 'call' then
        return
    end
    local callee = value.node
    if not callee or callee.type ~= 'getmethod'
    or guide.getKeyName(callee) ~= 'new' then
        return
    end
    pl_addDoc(ast, source, 'class', classname, source.start - 1)
end

---沿 callee 链向上解析 class 调用，取回类名（即 `class "Name"` 中的 Name）
---@param outerCall table 外层 call 节点
---@return string?
local function pl_getClassName(outerCall)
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

---遍历类体 table，给每个方法的接收者参数绑定类型：
---  实例方法首参数 → `<类名>`；@static 且首参数为 cls/self → `<类名>.class`
---  首参类型与归属类型一致且名字为 self 时，重发副本使用冒号语法
---  赋值给已知字段的参数 → `@param <参数名> <字段类型>`
---@param ast table  AST 根
---@param classname string
---@param tableNode table 类体 table 节点
local function pl_injectParams(ast, uri, classname, tableNode, classmeta)
    if not tableNode or tableNode.type ~= 'table' then
        return
    end
    for i = 1, #tableNode do
        local field = tableNode[i]
        local value = field and field.value
        if value and value.type == 'function' and value.args then
            local tableKey = guide.getKeyName(field)
            local methodName = type(tableKey) == 'string' -- 键名不一定是 string
                and tableKey:gsub('^get%.', ''):gsub('^set%.', '')
            local method
            if classmeta and methodName then
                local propertyKind = tableKey:match('^([gs]et)%.')
                if propertyKind then
                    local property = classmeta.properties[methodName]
                    local methodKind = propertyKind == 'get' and 'getter' or 'setter'
                    method = property and property[methodKind]
                else
                    method = classmeta.methods[methodName]
                end
            end
            if method then
                local hasClassGenerics = classmeta and classmeta.genericNames and #classmeta.genericNames > 0
                local instanceType = classname
                if hasClassGenerics then
                    instanceType = classname .. '<' .. table.concat(classmeta.genericNames, ', ') .. '>'
                end
                local docGroup
                if hasClassGenerics and method.kind ~= 'static' and method.kind ~= 'class' then
                    docGroup = {}
                    pl_addDoc(ast, value, 'generic',
                        pl_genericSpecListText(classmeta.genericSpecs),
                        value.start - 1, docGroup)
                end
                local methodInfo = pl_methodInfo(method, classname, instanceType)
                local receiverType = methodInfo.receiverType
                local receiverName = receiverType and getFirstParamName(method.params) or nil
                local inferred
                if classmeta.fieldTypes then
                    inferred = pl_inferredParamTypes(
                        method,
                        classmeta.fieldTypes,
                        classmeta,
                        __sc_classmeta[uri]
                    )
                end
                for j = 1, #value.args do
                    local p = value.args[j]
                    local key = guide.getKeyName(p)
                    if receiverType and key == receiverName then
                        pl_addDoc(ast, value, 'param',
                            ('%s %s'):format(receiverName, receiverType), p.start - 1, docGroup)
                        pl_bindClassToParam(ast, p, receiverType)
                    end
                    if inferred then
                        local typ = key and inferred[key]
                        if typ then
                            pl_addDoc(ast, value, 'param',
                                ('%s %s'):format(key, typ), p.start - 1, docGroup)
                        end
                    end
                end
                if methodInfo.ownerType == classname .. '.class'
                and methodInfo.receiverName then
                    guide.eachSource(value, function(source)
                        if source.type ~= 'local' then
                            return
                        end
                        local object = pl_unwrapAssignedValue(source.value)
                        local callee = object and object.type == 'call' and object.node
                        local receiver = callee and callee.type == 'getmethod' and callee.node
                        if receiver and guide.getKeyName(receiver) == methodInfo.receiverName then
                            pl_bindCreatedInstance(ast, source, classname)
                        end
                    end)
                end
            end
        end
    end
end

local function pl_docClassSets(global, uri)
    local sets = {}
    if not global then return sets end
    for _, set in ipairs(global:getSets(uri)) do
        if set.type == 'doc.class' then
            sets[#sets + 1] = set
        end
    end
    return sets
end

local function pl_vmFieldNames(set)
    local names = {}
    for _, field in ipairs(vm.getFields(set)) do
        local name = vm.getKeyName(field)
        if name and type(name) == 'string' then
            names[name] = true
        end
    end
    return names
end

---LS 插件回调：在 luadoc 解析前改写 AST，注入自绑定
---@param uri string
---@param ast table
---@return table
function OnTransformAst(uri, ast)
    if ok_luadoc and ok_guide and type(ast) == 'table' and ast.type == 'main' then
        guide.eachSource(ast, function(node)
            if node.type == 'call' and node.args then
                local classname = pl_getClassName(node)
                if classname then
                    local classmeta = __sc_classmeta[uri] and __sc_classmeta[uri][classname]
                    if classmeta and classmeta.parent and ok_vm then
                        local parent = vm.getGlobal('type', classmeta.parent)
                        if parent then
                            for _, set in ipairs(pl_docClassSets(parent, uri)) do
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
                            pl_injectParams(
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
        end)
    end
    return ast
end

-- ==================================== 自定义诊断器 ====================================
-- 机制：core.diagnostics.<name> 由 LS 按名动态 require，此处通过 package.loaded 预置

---@alias diagnostic.severity 'Hint' | 'Information' | 'Warning' | 'Error'      诊断级别
---@alias diagnostic.fstatus  'Any' | 'Opened' | 'None'                         文件状态要求
---@alias diagnostic.callback fun(diag: diagnostic)                             诊断回调
---@alias diagnostic.handler  fun(uri: string, callback: diagnostic.callback)   诊断器实现
---@class diagnostic
---@field start integer
---@field finish integer
---@field message string

if ok_files and ok_define and ok_diag and ok_vm and ok_guide then
    -- 注册自定义的 LuaLS 诊断器
    ---@param name     string
    ---@param severity diagnostic.severity
    ---@param status   diagnostic.fstatus
    ---@param handler? diagnostic.handler
    local function registerDiagnostic(name, severity, status, handler)
        diag.register { name } {
            group    = 'simpleclass',
            severity = severity,
            status   = status,
        }
        define.DiagnosticDefaultSeverity[name] = severity
        define.DiagnosticDefaultNeededFileStatus[name] = status
        package.loaded['core.diagnostics.' .. name] = handler or nil
    end

    local function diagflush() diag._diagAndErrNames = nil end

    -- The marker may share the leading comment preamble with LuaLS file-level
    -- annotations such as @meta and @diagnostic.  Stop at the first code line
    -- so strings and later comments cannot turn into directives.
    local function hasLocalImportMarker(text)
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
                local longEnd = after <= n and skipLongBracket(text, after)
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

    local function getCanonicalVariableName(source, uri)
        local module = vm.getGlobal('type', 'simpleclass')
        if module then
            for _, set in ipairs(pl_docClassSets(module, uri)) do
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

    -- 把原始源码字节偏移转换为诊断器需要的 diff 后 packed 位置。
    ---@param startOffset  integer 原始源码字节偏移
    ---@param finishOffset integer 原始源码字节偏移
    local function diagRangeFromOriginal(state, startOffset, finishOffset)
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

    local function isBuiltinDisabled(uri, name)
        if not ok_config or not config.get then return false end
        local ok, builtin = pcall(config.get, uri, 'Lua.runtime.builtin')
        return ok and type(builtin) == 'table' and builtin[name] == 'disable'
    end

    -- 由 OnSetText 生成 X.__own 类（extends 只含父类、不含接口），
    -- 在类型解析后的周期诊断中检查每个 implements 接口的类是否实现了接口要求的全部成员。
    registerDiagnostic('missing-implements', 'Error', 'Any', function (uri, callback)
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
                        local ownDef = ownG and pl_docClassSets(ownG, uri)[1]
                        if ownDef then
                            -- 类实现成员集合（X.__own 不含接口，展开即类自己写的）
                            local clsFields = pl_vmFieldNames(ownDef)
                            local clsMetaFields = {}
                            local classGlobal = vm.getGlobal('type', selfName .. '.class')
                            if classGlobal then
                                for _, classSet in ipairs(pl_docClassSets(classGlobal, uri)) do
                                    if classSet.class and classSet.class[1] == selfName .. '.class' then
                                        for name in pairs(pl_vmFieldNames(classSet)) do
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
                                            for name in pairs(pl_vmFieldNames(metaSet)) do
                                                interfaceMetaFields[name] = true
                                            end
                                        end
                                    end
                                end
                                if ig then
                                    for _, s2 in ipairs(ig:getSets(uri)) do
                                        if s2.type == 'doc.class' then
                                            -- VM 已经展开接口继承链；不要在插件中重复递归。
                                            for k in pairs(pl_vmFieldNames(s2)) do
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
                                            for name in pairs(pl_vmFieldNames(metaSet)) do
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
                                local posRange = __sc_implpos[uri] and __sc_implpos[uri][selfName]
                                local start, finish = set.start, set.finish
                                if posRange then
                                    local rangeStart, rangeFinish = diagRangeFromOriginal(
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
    end)

    registerDiagnostic('invalid-override', 'Warning', 'Any', function (uri, callback)
        local state = files.getState(uri)
        local classes = __sc_overridepos[uri]
        if not state or not classes then return end

        for className, info in pairs(classes) do
            local instanceCandidates = {}
            local metaCandidates = {}
            local function addCandidates(candidates, global)
                if not global then return end
                for _, set in ipairs(pl_docClassSets(global, uri)) do
                    for name in pairs(pl_vmFieldNames(set)) do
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
                    local start, finish = diagRangeFromOriginal(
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
    end)

    -- LuaLS global declarations are workspace-wide.  This diagnostic is
    -- intentionally file-local and therefore does not use vm.isUndefinedGlobal.
    registerDiagnostic('simpleclass-missing-import', 'Warning', 'Any', function (uri, callback)
        local state = files.getState(uri)
        if not state then return end

        local text = state.originText or state.text or state.lua
        if not hasLocalImportMarker(text) then
            return
        end

        guide.eachSourceType(state.ast, 'getglobal', function (source)
            local canonicalName = getCanonicalVariableName(source, uri)
            if canonicalName and canonicalName:match('^simpleclass%.') then
                callback {
                    start = source.start,
                    finish = source.finish,
                    message = ('simpleclass API `%s` is not locally imported')
                        :format(source[1]),
                }
            end
        end)
    end)

    -- Zero-argument super() uses debug.getinfo/getlocal at runtime.  LuaLS
    -- already knows when that builtin library is disabled for this workspace.
    registerDiagnostic('simpleclass-zero-arg-super', 'Error', 'Any', function (uri, callback)
        if not isBuiltinDisabled(uri, 'debug') then return end
        local state = files.getState(uri)
        local text = state and (state.originText or files.getOriginText(uri))
        if not state or type(text) ~= 'string' then return end

        local pos = 1
        while pos <= #text do
            local start, finish = text:find('super%s*%(%s*%)', pos)
            if not start or not finish then break end
            if pl_isCodePosition(text, start) then
                local rangeStart, rangeFinish = diagRangeFromOriginal(
                    state, start, finish)
                if rangeStart and rangeFinish then
                    callback {
                        start = rangeStart,
                        finish = rangeFinish,
                        message = 'zero-argument super requires the debug library, which is disabled',
                    }
                end
            end
            pos = finish + 1
        end
    end)

    diagflush()
end



-- ==================================== VM 补丁 ====================================
-- Optional patcher for LuaLS.
-- This relies on LuaLS VM internals and is intentionally opt-in per function.

local _pl_src = debug and debug.getinfo(1, 'S').source
local _pl_dir = _pl_src and _pl_src:match('^@?(.*)[/\\][^/\\]+$')
local _pt_dir = _pl_dir and _pl_dir .. '/patches/'
local apply_patch = nil

if _pt_dir and ok_vm and ok_guide then
    local M = {} ---@class LLSPatch
    M.vm = vm
    M.guide = guide

    ---Declare the type requirement for a patch.
    ---@param vt_list [any, type, any, type, any, type]
    function M.t_require(vt_list)
        if not vt_list or #vt_list == 0 then
            return true
        end
        for i = 1, #vt_list, 2 do
            local v = vt_list[i]
            local t = vt_list[i+1]
            if type(v) ~= t then
                return false
            end
        end
        return true
    end

    ---Apply a patch. This is a no-op if the patch is already applied.  
    -- Patch must exist in `patches` directory.
    ---@param name string
    function apply_patch(name)
        if type(name) ~= 'string' or name == '' then
            print(("Invalid patch name '%s'"):format(name))
            return false
        end

        local state = vm.__simpleclass_patcher_state
        if not state then
            state = {}
            vm.__simpleclass_patcher_state = state
        end

        if state[name] then return true end

        local patch, err1 = loadfile(_pt_dir .. name .. '.lua', "bt", _ENV)
        if not patch then
            state[name] = false
            print(("Failed to load patch '%s': %s."):format(name, err1))
            return false
        end

        state[name] = {}
        local do_ok, pt_ok, err2 = pcall(patch, M, state[name])

        if not do_ok or not pt_ok then
            state[name] = false
            print(("Failed to apply patch '%s': %s."):format(name, pt_ok or err2))
            return false
        end
        return true
    end

    for _, name in ipairs(ENABLE_PATCHES) do
        apply_patch(name)
    end
end

-- 纯解析函数导出：LuaLS 忽略插件返回值，scripts/test.lua 的 unit 套件借此直接测试词法与解析逻辑。
return {
    skipShortString = skipShortString,
    skipLongBracket = skipLongBracket,
    skipComment = skipComment,
    findBraceEnd = findBraceEnd,
    findFieldEnd = findFieldEnd,
    findMatchingParen = findMatchingParen,
    parseClassBlock = parseClassBlock,
    pl_tokenizeBody = pl_tokenizeBody,
    pl_findBlockEnd = pl_findBlockEnd,
    pl_bodyReturns = pl_bodyReturns,
    pl_bodyUnsafeNames = pl_bodyUnsafeNames,
    pl_splitCallArgs = pl_splitCallArgs,
    pl_isCodePosition = pl_isCodePosition,
    pl_collectSuperCalls = pl_collectSuperCalls,
    pl_collectConstructorSuperCalls = pl_collectConstructorSuperCalls,
    pl_tokenizeDocType = pl_tokenizeDocType,
    pl_extractDocType = pl_extractDocType,
    pl_declareFieldNameType = pl_declareFieldNameType,
}
