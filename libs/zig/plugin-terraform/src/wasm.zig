const sdk = @import("sindri_plugin");
const p = @import("plugin_terraform");

pub const panic = sdk.wasm.panic;

comptime {
    sdk.wasm.exportPlugin("terraform resolver", .{ .resolve = p.respond, .plugin = p.plugin, .store = p.store.respond });
}
