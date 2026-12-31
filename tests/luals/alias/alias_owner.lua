local sc = require "simpleclass"
local alias = sc.alias

class "AliasOwnerProbe_73a1" {
    sub = function(self)
        return self
    end;
    alias.__call:sub(),
}

print(AliasOwnerProbe_73a1.__call)

local instance = AliasOwnerProbe_73a1:new()
print(instance.__call) -- expect: undefined-field
