//! zighand library root: session layout, SSE reduction, bash execution,
//! HTTP transport, pure loop logic and the agent loop itself.
pub const session = @import("session.zig");
pub const provider = @import("provider.zig");
pub const bash = @import("bash.zig");
pub const http = @import("http.zig");
pub const loop = @import("loop.zig");
pub const agent = @import("agent.zig");
pub const hooks = @import("hooks.zig");
pub const compaction = @import("compaction.zig");
pub const imagefiles = @import("imagefiles.zig");
pub const snapshots = @import("snapshots.zig");
pub const context = @import("context.zig");
pub const connection = @import("connection.zig");

test {
    _ = @import("session_contract_test.zig");
}
test {
    _ = @import("provider_bash_contract_test.zig");
}
test {
    _ = @import("http_contract_test.zig");
}
test {
    _ = @import("loop_contract_test.zig");
}
test {
    _ = @import("hooks_contract_test.zig");
}
test {
    _ = @import("compaction_contract_test.zig");
}
test {
    _ = @import("imagefiles_contract_test.zig");
}
test {
    _ = @import("snapshots_contract_test.zig");
}
test {
    _ = @import("context_contract_test.zig");
}
test {
    _ = @import("connection_contract_test.zig");
}
