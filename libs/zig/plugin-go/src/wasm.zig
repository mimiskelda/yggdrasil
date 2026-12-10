const sdk = @import("sindri_plugin");
const p = @import("plugin_go");

pub const panic = sdk.wasm.panic;

comptime {
    sdk.wasm.exportPlugin("go plugin", .{ .plugin = p.plugin, .store = p.store.respond, .resolve = p.resolve, .affected = p.affected.respond });
}
