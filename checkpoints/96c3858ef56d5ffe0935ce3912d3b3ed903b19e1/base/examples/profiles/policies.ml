let standard = Policy.security (Security.require [ "read" ])
let agent_tools = Policy.protocols [ Http; Mcp; Grpc ]
let backend = Policy.protocols [ Http; Grpc ]
let rest_only = Policy.protocols [ Http ]
