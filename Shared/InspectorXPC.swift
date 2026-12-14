import CInspectorXPC

enum InspectorXPC {
    static var typeBool: xpc_type_t { inspector_xpc_type_bool() }
    static var typeConnection: xpc_type_t { inspector_xpc_type_connection() }
    static var typeDictionary: xpc_type_t { inspector_xpc_type_dictionary() }
    static var typeError: xpc_type_t { inspector_xpc_type_error() }
}
