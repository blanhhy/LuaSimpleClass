-- <lua> run test [<args>]
-- Run the runtime and LuaLS regression suites.
--
-- Usage:
--   lua scripts/test.lua             Run all suites
--   lua scripts/test.lua runtime     Run the runtime suite
--   lua scripts/test.lua unit        Run the plugin unit suite
--   lua scripts/test.lua luals       Run the LuaLS suite
--
-- Runtime suite: every tests/runtime/**/*.lua runs; a failed assertion fails that file.
-- Unit suite: every tests/unit/**/*.lua runs against the plugin's parse helpers
-- (exported by .luals/simpleclass.plugin.lua as `require 'luals.plugin'`).
--
-- LuaLS suite: every tests/luals/**/*.lua is copied into one temporary workspace and
-- lua-language-server runs once for all of them, so:
--   * class and interface names (class "X", interface "X", ---@class X) must be unique across files;
--   * `-- expect: <code>` declares a diagnostic reported on the same line (several per line allowed);
--     a file without any expect must produce no diagnostic.

local sep = package.config:sub(1, 1)
local isWin = sep == '\\'

local source = debug.getinfo(1, 'S').source:match('^@?(.*)[/\\]') or 'scripts'
local root = source:gsub('[/\\]+$', '')
if root == 'scripts' then
    root = '.'
else
    root = root:gsub('[/\\]scripts$', '')
end

local function join(...) return table.concat({ ... }, sep) end

local function trim(s) return (s:gsub('^%s+', ''):gsub('%s+$', '')) end

local function readFile(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local s = f:read('*a')
    f:close()
    return s
end

local function writeFile(path, s)
    local f = assert(io.open(path, 'wb'))
    f:write(s)
    f:close()
end

local function run(cmd)
    local f = io.popen(cmd)
    if not f then return '' end
    local out = f:read('*a')
    f:close()
    return out or ''
end

local function makeDir(dir)
    os.execute(isWin and ('if not exist "%s" mkdir "%s"'):format(dir, dir)
        or ('mkdir -p "%s"'):format(dir))
end

local function removeDir(dir)
    os.execute(isWin and ('rmdir /s /q "%s" 2>nul'):format(dir)
        or ('rm -rf "%s"'):format(dir))
end

local function which(exe)
    local cmd = isWin and ('where.exe "%s" 2>nul'):format(exe)
        or ('command -v "%s" 2>/dev/null'):format(exe)
    return run(cmd):match('[^\r\n]+')
end

if root == '.' then root = trim(run(isWin and 'cd' or 'pwd')) end

local function jsonString(s)
    return '"' .. s:gsub('\\', '\\\\') .. '"'
end

-- Relative paths of all *.lua files under dir (recursive, sorted).
local function findLua(dir)
    local cmd = isWin and ('dir /s /b /a-d "%s\\*.lua" 2>nul'):format(dir)
        or ('find "%s" -type f -name "*.lua"'):format(dir)
    local list = {}
    for line in run(cmd):gmatch('[^\r\n]+') do
        list[#list + 1] = line:sub(#dir + 2)
    end
    table.sort(list)
    return list
end

local function runFiles(dir)
    local passed, failed = 0, 0
    for _, rel in ipairs(findLua(dir)) do
        local ok, err = pcall(dofile, join(dir, rel))
        if ok then
            passed = passed + 1
            print(('PASS  %s'):format(rel))
        else
            failed = failed + 1
            print(('FAIL  %s'):format(rel))
            print(err)
        end
    end
    print(('----  %d passed, %d failed'):format(passed, failed))
    return failed == 0
end

local function runRuntime()
    package.path = table.concat({
        join(root, '?.lua'),
        join(root, '?', 'init.lua'),
        package.path,
    }, ';')
    return runFiles(join(root, 'tests', 'runtime'))
end

local function runUnit()
    package.loaded['luals.plugin'] = dofile(join(root, '.luals', 'simpleclass.plugin.lua'))
    return runFiles(join(root, 'tests', 'unit'))
end

local function parseExpects(text)
    local list, n = {}, 0
    for line in (text .. '\n'):gmatch('([^\n]*)\n') do
        n = n + 1
        for code in line:gmatch('%-%-%s*expect:%s*([%a][%w%-]*)') do
            list[#list + 1] = { line = n, code = code }
        end
    end
    return list
end

local function declaredNames(text)
    local names, seen = {}, {}
    local function add(name)
        if not seen[name] then
            seen[name] = true
            names[#names + 1] = name
        end
    end
    for kind, name in text:gmatch('%f[%w_](%a+)%s*%(?%s*["\']([%w_]+)["\']') do
        if kind == 'class' or kind == 'interface' then add(name) end
    end
    for name in text:gmatch('%-%-%-@class%s+([%w_]+)') do add(name) end
    return names
end

local function runLuals()
    local dir = join(root, 'tests', 'luals')
    local rels = findLua(dir)
    local texts, owners, duplicates = {}, {}, {}
    for _, rel in ipairs(rels) do
        local text = readFile(join(dir, rel))
        texts[rel] = text
        for _, name in ipairs(declaredNames(text)) do
            if owners[name] then
                duplicates[#duplicates + 1] = ('%s: %s, %s'):format(name, owners[name], rel)
            else
                owners[name] = rel
            end
        end
    end
    if #duplicates > 0 then
        print('class/interface names must be unique across tests/luals:')
        for _, line in ipairs(duplicates) do print('  ' .. line) end
        return false
    end

    local ws = os.tmpname()
    os.remove(ws)
    makeDir(ws)

    local relOf = {}
    for _, rel in ipairs(rels) do
        local flat = rel:gsub('[/\\]', '__')
        relOf[flat] = rel
        writeFile(join(ws, flat), texts[rel])
    end
    writeFile(join(ws, 'simpleclass.d.lua'), readFile(join(root, 'simpleclass.d.lua')))
    writeFile(join(ws, '.luarc.json'), ('{"runtime.plugin":%s,"workspace":{"useGitIgnore":false}}')
        :format(jsonString(join(root, '.luals', 'simpleclass.plugin.lua'))))

    local luals = os.getenv('LUA_LS') or which('lua-language-server')
        or which('lua-language-server.exe') or which('lua_ls')
    if not luals then
        io.stderr:write('lua-language-server not found.\n')
        removeDir(ws)
        return false
    end
    local prefix = isWin and 'call ' or ''
    local out = run(('%s"%s" --configpath "%s" --check "%s" 2>&1'):format(
        prefix, luals, join(ws, '.luarc.json'), ws))
    removeDir(ws)

    local actual = {}
    local clean = out:gsub('\27%[[;%-%d]+m', ''):gsub('\r', '')
    local pendingFile, pendingLine
    for raw in clean:gmatch('[^\n]*') do
        local file, ln = raw:match('([^/\\]+%.lua):(%d+):%d+')
        if file then
            pendingFile, pendingLine = file, tonumber(ln)
        end
        local code = pendingFile and raw:match('%(([%w%-]+)%)$')
        if code then
            actual[pendingFile] = actual[pendingFile] or {}
            actual[pendingFile][pendingLine .. ':' .. code] = true
            pendingFile, pendingLine = nil, nil
        end
    end

    local names = {}
    for flat in pairs(relOf) do names[#names + 1] = flat end
    for flat in pairs(actual) do
        if not relOf[flat] then names[#names + 1] = flat end
    end
    table.sort(names)

    local pass, fail = 0, 0
    for _, flat in ipairs(names) do
        local rel = relOf[flat] or flat
        local got = actual[flat] or {}
        local expected, expectSet, missing, extra = {}, {}, {}, {}
        for _, e in ipairs(parseExpects(texts[rel] or '')) do
            local key = e.line .. ':' .. e.code
            expected[#expected + 1] = key
            expectSet[key] = true
            if not got[key] then missing[#missing + 1] = key end
        end
        local gotCount = 0
        for key in pairs(got) do
            gotCount = gotCount + 1
            if not expectSet[key] then extra[#extra + 1] = key end
        end
        table.sort(extra)

        if #missing == 0 and #extra == 0 then
            pass = pass + 1
            print(('PASS  %-44s (%d diag)'):format(rel, gotCount))
        else
            fail = fail + 1
            print(('FAIL  %-44s (expected %d, got %d)'):format(rel, #expected, gotCount))
            if #missing > 0 then print('  missing(expected but absent):\n    ' .. table.concat(missing, '\n    ')) end
            if #extra > 0 then print('  extra(reported but unexpected):\n    ' .. table.concat(extra, '\n    ')) end
        end
    end
    print(('----  %d passed, %d failed'):format(pass, fail))
    return fail == 0
end

local suites = { runtime = runRuntime, unit = runUnit, luals = runLuals }
local titles = {
    runtime = 'Running SimpleClass runtime test...',
    unit    = 'Running LuaLS plugin unit test...',
    luals   = 'Running LuaLS plugin test...',
}
local everything = { 'runtime', 'unit', 'luals' }

local selected = {}
for i = 1, #arg do
    local name = arg[i]:lower()
    if name == 'all' or name == 'both' then
        selected = everything
        break
    elseif suites[name] then
        selected[#selected + 1] = name
    else
        io.stderr:write(('unknown test suite: %s\n'):format(arg[i]))
        io.stderr:write('usage: lua scripts/test.lua [runtime|unit|luals|all]\n')
        os.exit(2)
    end
end
if #selected == 0 then selected = everything end

local ok = true
for _, name in ipairs(selected) do
    print(titles[name])
    ok = suites[name]() and ok
end
os.exit(ok and 0 or 1)
