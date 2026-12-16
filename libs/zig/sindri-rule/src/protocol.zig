const std = @import("std");

pub const protocol_version = 5;

pub const ProviderValue = union(enum) {
    string: []const u8,
    integer: i64,
    boolean: bool,
    depset: u64,
    string_list: []const []const u8,
};

pub const ProviderField = struct { key: []const u8, value: ProviderValue };

pub const Provider = struct { name: []const u8, fields: []const ProviderField = &.{} };

pub const Dep = struct { label: []const u8, providers: []const Provider = &.{} };

pub const AttrEntry = struct { key: []const u8, value: std.json.Value };

pub const KeyValue = struct { key: []const u8, value: []const u8 };

pub const EnvVar = KeyValue;

pub const DepsetFiles = struct { key: u64, value: []const []const u8 };

pub const Input = struct {
    label: []const u8 = "//:blank",
    pkg: []const u8 = "",
    name: []const u8 = "blank",
    rule: []const u8 = "",
    srcs: []const []const u8 = &.{},
    src_artifact_ids: []const u64 = &.{},
    deps: []const Dep = &.{},
    attrs: []const AttrEntry = &.{},
    externals: []const KeyValue = &.{},
    depset_files: []const DepsetFiles = &.{},
};

pub const DepsetDecl = struct {
    direct: []const u64 = &.{},
    generated: []const []const u8 = &.{},
    transitive: []const u64 = &.{},
};

pub const Exec = enum { any, target };

pub const StoreRequest = struct { role: []const u8, label: []const u8 };

pub const StoreDef = struct { plugin: []const u8, lockfiles: []const []const u8 };

pub const Action = struct {
    argv: []const []const u8,
    env: []const EnvVar = &.{},
    input_depset: u64 = 0,
    outputs: []const []const u8 = &.{},
    platform_properties: []const EnvVar = &.{},
    toolchains: []const []const u8 = &.{},
    stores: []const StoreRequest = &.{},
    exec: Exec = .any,
};

pub const RunSpec = struct {
    entrypoint: []const []const u8,
    pass_through_env: []const []const u8 = &.{},
    input_depset: u64 = 0,
    toolchains: []const []const u8 = &.{},
    stores: []const StoreRequest = &.{},
    exec: Exec = .any,
    locks: []const []const u8 = &.{},
    stops_without_args: bool = false,
};

pub const Output = struct {
    depsets: []const DepsetDecl = &.{},
    actions: []const Action = &.{},
    run_spec: ?RunSpec = null,
    providers: []const Provider = &.{},
    externals: []const []const u8 = &.{},
    store: ?StoreDef = null,
};

pub const behaviours = [_][]const u8{ "TestInfo", "CheckInfo", "FixInfo", "PublishInfo", "ServeInfo" };
