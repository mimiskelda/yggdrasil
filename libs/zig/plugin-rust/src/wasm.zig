const sdk = @import("sindri_plugin");
const p = @import("plugin_rust");

pub const panic = sdk.wasm.panic;

comptime {
    sdk.wasm.exportPlugin("rust plugin", .{ .resolve = p.respond, .plugin = p.plugin, .store = p.store.respond });
}
