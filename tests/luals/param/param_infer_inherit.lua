class "ParamInferBase_7c8a" {
    ---@field inherited number
}

class "ParamInferChild_7c8a" : extends "ParamInferBase_7c8a" {
    update = function(self, value)
        print(value.noSuchField) -- expect: undefined-field
        self.inherited = value
    end;
}
