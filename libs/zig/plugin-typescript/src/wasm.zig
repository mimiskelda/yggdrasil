const sdk = @import("sindri_plugin");
const p = @import("plugin_typescript");

pub const panic = sdk.wasm.panic;

comptime {
    sdk.wasm.exportPlugin("typescript resolver", .{ .resolve = p.respond, .plugin = p.plugin, .store = p.store.respond });
}
