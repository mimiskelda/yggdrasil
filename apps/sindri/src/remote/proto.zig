const std = @import("std");
const Allocator = std.mem.Allocator;
const digest_mod = @import("../cas/digest.zig");

pub const CasDigest = digest_mod.Digest;

pub const ProtoError = error{
    UnexpectedEof,
    VarintOverflow,
    InvalidWireType,
    InvalidFieldNumber,
    LengthExceedsInput,
    InvalidBoolean,
    InvalidDigest,
} || Allocator.Error;

pub const WireType = enum(u3) {
    varint = 0,
    fixed64 = 1,
    bytes = 2,
    start_group = 3,
    end_group = 4,
    fixed32 = 5,
};

pub const Encoder = struct {
    allocator: Allocator,
    buf: std.ArrayList(u8),

    pub fn init(allocator: Allocator) Encoder {
        return .{
            .allocator = allocator,
            .buf = .empty,
        };
    }

    pub fn deinit(self: *Encoder) void {
        self.buf.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn toOwnedSlice(self: *Encoder) Allocator.Error![]u8 {
        return self.buf.toOwnedSlice(self.allocator);
    }

    pub fn writeVarint(self: *Encoder, value: u64) Allocator.Error!void {
        var v = value;
        while (v >= 0x80) {
            try self.buf.append(self.allocator, @as(u8, @truncate(v)) | 0x80);
            v >>= 7;
        }
        try self.buf.append(self.allocator, @truncate(v));
    }

    pub fn writeSignedVarint(self: *Encoder, value: i64) Allocator.Error!void {
        try self.writeVarint(@bitCast(value));
    }

    pub fn writeTag(self: *Encoder, field_number: u32, wire_type: WireType) Allocator.Error!void {
        const tag: u64 = (@as(u64, field_number) << 3) | @backingInt(wire_type);
        try self.writeVarint(tag);
    }

    pub fn writeStringField(self: *Encoder, field_number: u32, value: []const u8) Allocator.Error!void {
        if (value.len == 0) return;
        try self.writeBytesFieldAlways(field_number, value);
    }

    pub fn writeBytesField(self: *Encoder, field_number: u32, value: []const u8) Allocator.Error!void {
        if (value.len == 0) return;
        try self.writeBytesFieldAlways(field_number, value);
    }

    pub fn writeBytesFieldAlways(self: *Encoder, field_number: u32, value: []const u8) Allocator.Error!void {
        try self.writeTag(field_number, .bytes);
        try self.writeVarint(value.len);
        try self.buf.appendSlice(self.allocator, value);
    }

    pub fn writeInt64Field(self: *Encoder, field_number: u32, value: i64) Allocator.Error!void {
        if (value == 0) return;
        try self.writeTag(field_number, .varint);
        try self.writeSignedVarint(value);
    }

    pub fn writeInt32Field(self: *Encoder, field_number: u32, value: i32) Allocator.Error!void {
        if (value == 0) return;
        try self.writeTag(field_number, .varint);
        try self.writeSignedVarint(@as(i64, value));
    }

    pub fn writeBoolField(self: *Encoder, field_number: u32, value: bool) Allocator.Error!void {
        if (!value) return;
        try self.writeTag(field_number, .varint);
        try self.buf.append(self.allocator, 1);
    }

    pub fn writeSubMessage(self: *Encoder, field_number: u32, sub_bytes: []const u8) Allocator.Error!void {
        try self.writeBytesFieldAlways(field_number, sub_bytes);
    }
};

pub const FieldTag = struct {
    field_number: u32,
    wire_type: WireType,
};

pub const Decoder = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) Decoder {
        return .{ .data = data, .pos = 0 };
    }

    pub fn hasMore(self: *const Decoder) bool {
        return self.pos < self.data.len;
    }

    pub fn readVarint(self: *Decoder) ProtoError!u64 {
        var result: u64 = 0;
        var shift: u6 = 0;
        var count: usize = 0;
        while (count < 10) : (count += 1) {
            if (self.pos >= self.data.len) return error.UnexpectedEof;
            const byte = self.data[self.pos];
            self.pos += 1;
            const low: u64 = byte & 0x7F;
            if (count == 9 and low > 1) return error.VarintOverflow;
            result |= low << shift;
            if ((byte & 0x80) == 0) return result;
            shift +|= 7;
        }
        return error.VarintOverflow;
    }

    pub fn readInt64(self: *Decoder) ProtoError!i64 {
        const raw = try self.readVarint();
        return @bitCast(raw);
    }

    pub fn readInt32(self: *Decoder) ProtoError!i32 {
        const raw = try self.readVarint();
        const signed: i64 = @bitCast(raw);
        return @truncate(signed);
    }

    pub fn readBool(self: *Decoder) ProtoError!bool {
        const raw = try self.readVarint();
        return raw != 0;
    }

    pub fn readTag(self: *Decoder) ProtoError!FieldTag {
        const raw = try self.readVarint();
        const wire_bits: u3 = @truncate(raw & 0x07);
        const wire_type: WireType = switch (wire_bits) {
            0 => .varint,
            1 => .fixed64,
            2 => .bytes,
            3 => .start_group,
            4 => .end_group,
            5 => .fixed32,
            else => return error.InvalidWireType,
        };
        const field_num = raw >> 3;
        if (field_num == 0 or field_num > std.math.maxInt(u32)) return error.InvalidFieldNumber;
        return .{
            .field_number = @intCast(field_num),
            .wire_type = wire_type,
        };
    }

    pub fn readBytes(self: *Decoder) ProtoError![]const u8 {
        const len_u64 = try self.readVarint();
        if (len_u64 > self.data.len - self.pos) return error.LengthExceedsInput;
        const len: usize = @intCast(len_u64);
        const slice = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return slice;
    }

    pub fn skipField(self: *Decoder, wire_type: WireType) ProtoError!void {
        switch (wire_type) {
            .varint => _ = try self.readVarint(),
            .fixed64 => {
                if (self.data.len - self.pos < 8) return error.UnexpectedEof;
                self.pos += 8;
            },
            .bytes => _ = try self.readBytes(),
            .fixed32 => {
                if (self.data.len - self.pos < 4) return error.UnexpectedEof;
                self.pos += 4;
            },
            .start_group, .end_group => return error.InvalidWireType,
        }
    }
};

pub const Digest = struct {
    hash: []const u8 = "",
    size_bytes: i64 = 0,

    pub fn fromCas(cas_digest: CasDigest, hex_buf: *[64]u8) Digest {
        hex_buf.* = cas_digest.toHex();
        return .{
            .hash = hex_buf[0..64],
            .size_bytes = @intCast(cas_digest.size_bytes),
        };
    }

    pub fn toCas(self: Digest) ProtoError!CasDigest {
        if (self.size_bytes < 0) return error.InvalidDigest;
        const hash = CasDigest.parseHexHash(self.hash) catch return error.InvalidDigest;
        return .{
            .hash = hash,
            .size_bytes = @intCast(self.size_bytes),
        };
    }

    pub fn encode(self: Digest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.hash);
        try enc.writeInt64Field(2, self.size_bytes);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!Digest {
        var dec = Decoder.init(bytes);
        var out: Digest = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.hash = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.size_bytes = try dec.readInt64();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const FileNode = struct {
    name: []const u8 = "",
    digest: ?Digest = null,
    is_executable: bool = false,

    pub fn encode(self: FileNode, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.name);
        if (self.digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        try enc.writeBoolField(4, self.is_executable);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!FileNode {
        var dec = Decoder.init(bytes);
        var out: FileNode = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.digest = try Digest.decode(try dec.readBytes());
                },
                4 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.is_executable = try dec.readBool();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const DirectoryNode = struct {
    name: []const u8 = "",
    digest: ?Digest = null,

    pub fn encode(self: DirectoryNode, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.name);
        if (self.digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!DirectoryNode {
        var dec = Decoder.init(bytes);
        var out: DirectoryNode = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.digest = try Digest.decode(try dec.readBytes());
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const Directory = struct {
    files: []const FileNode = &.{},
    directories: []const DirectoryNode = &.{},

    pub fn encode(self: Directory, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        for (self.files) |f| {
            const sub = try f.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(1, sub);
        }
        for (self.directories) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!Directory {
        var dec = Decoder.init(bytes);
        var files: std.ArrayList(FileNode) = .empty;
        errdefer files.deinit(allocator);
        var dirs: std.ArrayList(DirectoryNode) = .empty;
        errdefer dirs.deinit(allocator);

        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try files.append(allocator, try FileNode.decode(try dec.readBytes()));
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try dirs.append(allocator, try DirectoryNode.decode(try dec.readBytes()));
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        const owned_files = try files.toOwnedSlice(allocator);
        errdefer allocator.free(owned_files);
        return .{
            .files = owned_files,
            .directories = try dirs.toOwnedSlice(allocator),
        };
    }

    pub fn freeDecoded(self: Directory, allocator: Allocator) void {
        allocator.free(self.files);
        allocator.free(self.directories);
    }
};

pub const Platform = struct {
    pub const Property = struct {
        name: []const u8 = "",
        value: []const u8 = "",

        pub fn encode(self: Property, allocator: Allocator) Allocator.Error![]u8 {
            var enc = Encoder.init(allocator);
            errdefer enc.deinit();
            try enc.writeStringField(1, self.name);
            try enc.writeStringField(2, self.value);
            return enc.toOwnedSlice();
        }

        pub fn decode(bytes: []const u8) ProtoError!Property {
            var dec = Decoder.init(bytes);
            var out: Property = .{};
            while (dec.hasMore()) {
                const tag = try dec.readTag();
                switch (tag.field_number) {
                    1 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.name = try dec.readBytes();
                    },
                    2 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.value = try dec.readBytes();
                    },
                    else => try dec.skipField(tag.wire_type),
                }
            }
            return out;
        }
    };

    properties: []const Property = &.{},

    pub fn encode(self: Platform, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        for (self.properties) |p| {
            const sub = try p.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(1, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!Platform {
        var dec = Decoder.init(bytes);
        var props: std.ArrayList(Property) = .empty;
        errdefer props.deinit(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try props.append(allocator, try Property.decode(try dec.readBytes()));
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return .{ .properties = try props.toOwnedSlice(allocator) };
    }

    pub fn freeDecoded(self: Platform, allocator: Allocator) void {
        allocator.free(self.properties);
    }
};

pub const Command = struct {
    pub const EnvironmentVariable = struct {
        name: []const u8 = "",
        value: []const u8 = "",

        pub fn encode(self: EnvironmentVariable, allocator: Allocator) Allocator.Error![]u8 {
            var enc = Encoder.init(allocator);
            errdefer enc.deinit();
            try enc.writeStringField(1, self.name);
            try enc.writeStringField(2, self.value);
            return enc.toOwnedSlice();
        }

        pub fn decode(bytes: []const u8) ProtoError!EnvironmentVariable {
            var dec = Decoder.init(bytes);
            var out: EnvironmentVariable = .{};
            while (dec.hasMore()) {
                const tag = try dec.readTag();
                switch (tag.field_number) {
                    1 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.name = try dec.readBytes();
                    },
                    2 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.value = try dec.readBytes();
                    },
                    else => try dec.skipField(tag.wire_type),
                }
            }
            return out;
        }
    };

    arguments: []const []const u8 = &.{},
    environment_variables: []const EnvironmentVariable = &.{},
    output_files: []const []const u8 = &.{},
    output_directories: []const []const u8 = &.{},
    platform: ?Platform = null,
    working_directory: []const u8 = "",
    output_paths: []const []const u8 = &.{},

    pub fn encode(self: Command, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        for (self.arguments) |arg| {
            try enc.writeBytesFieldAlways(1, arg);
        }
        for (self.environment_variables) |ev| {
            const sub = try ev.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        for (self.output_files) |of| {
            try enc.writeBytesFieldAlways(3, of);
        }
        for (self.output_directories) |od| {
            try enc.writeBytesFieldAlways(4, od);
        }
        if (self.platform) |plat| {
            const sub = try plat.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(5, sub);
        }
        try enc.writeStringField(6, self.working_directory);
        for (self.output_paths) |op| {
            try enc.writeBytesFieldAlways(7, op);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!Command {
        var dec = Decoder.init(bytes);
        var args: std.ArrayList([]const u8) = .empty;
        errdefer args.deinit(allocator);
        var envs: std.ArrayList(EnvironmentVariable) = .empty;
        errdefer envs.deinit(allocator);
        var out_files: std.ArrayList([]const u8) = .empty;
        errdefer out_files.deinit(allocator);
        var out_dirs: std.ArrayList([]const u8) = .empty;
        errdefer out_dirs.deinit(allocator);
        var out_paths: std.ArrayList([]const u8) = .empty;
        errdefer out_paths.deinit(allocator);
        var plat: ?Platform = null;
        errdefer if (plat) |p| p.freeDecoded(allocator);
        var work_dir: []const u8 = "";

        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try args.append(allocator, try dec.readBytes());
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try envs.append(allocator, try EnvironmentVariable.decode(try dec.readBytes()));
                },
                3 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try out_files.append(allocator, try dec.readBytes());
                },
                4 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try out_dirs.append(allocator, try dec.readBytes());
                },
                5 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    const decoded = try Platform.decode(allocator, try dec.readBytes());
                    if (plat) |p| p.freeDecoded(allocator);
                    plat = decoded;
                },
                6 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    work_dir = try dec.readBytes();
                },
                7 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try out_paths.append(allocator, try dec.readBytes());
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        var out: Command = .{ .platform = plat, .working_directory = work_dir };
        plat = null;
        errdefer out.freeDecoded(allocator);
        out.arguments = try args.toOwnedSlice(allocator);
        out.environment_variables = try envs.toOwnedSlice(allocator);
        out.output_files = try out_files.toOwnedSlice(allocator);
        out.output_directories = try out_dirs.toOwnedSlice(allocator);
        out.output_paths = try out_paths.toOwnedSlice(allocator);
        return out;
    }

    pub fn freeDecoded(self: Command, allocator: Allocator) void {
        allocator.free(self.arguments);
        allocator.free(self.environment_variables);
        allocator.free(self.output_files);
        allocator.free(self.output_directories);
        if (self.platform) |p| p.freeDecoded(allocator);
        allocator.free(self.output_paths);
    }
};

pub const Duration = struct {
    seconds: i64 = 0,
    nanos: i32 = 0,

    pub fn encode(self: Duration, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeInt64Field(1, self.seconds);
        try enc.writeInt32Field(2, self.nanos);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!Duration {
        var dec = Decoder.init(bytes);
        var out: Duration = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.seconds = try dec.readInt64();
                },
                2 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.nanos = try dec.readInt32();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const Action = struct {
    command_digest: ?Digest = null,
    input_root_digest: ?Digest = null,
    timeout: ?Duration = null,
    do_not_cache: bool = false,
    platform: ?Platform = null,

    pub fn encode(self: Action, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        if (self.command_digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(1, sub);
        }
        if (self.input_root_digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        if (self.timeout) |t| {
            const sub = try t.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(6, sub);
        }
        try enc.writeBoolField(7, self.do_not_cache);
        if (self.platform) |plat| {
            const sub = try plat.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(10, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!Action {
        var dec = Decoder.init(bytes);
        var out: Action = .{};
        errdefer if (out.platform) |p| p.freeDecoded(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.command_digest = try Digest.decode(try dec.readBytes());
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.input_root_digest = try Digest.decode(try dec.readBytes());
                },
                6 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.timeout = try Duration.decode(try dec.readBytes());
                },
                7 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.do_not_cache = try dec.readBool();
                },
                10 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    const decoded = try Platform.decode(allocator, try dec.readBytes());
                    if (out.platform) |p| p.freeDecoded(allocator);
                    out.platform = decoded;
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }

    pub fn freeDecoded(self: Action, allocator: Allocator) void {
        if (self.platform) |p| p.freeDecoded(allocator);
    }
};

pub const OutputFile = struct {
    path: []const u8 = "",
    digest: ?Digest = null,
    is_executable: bool = false,
    contents: []const u8 = "",

    pub fn encode(self: OutputFile, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.path);
        if (self.digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        try enc.writeBoolField(4, self.is_executable);
        try enc.writeBytesField(5, self.contents);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!OutputFile {
        var dec = Decoder.init(bytes);
        var out: OutputFile = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.path = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.digest = try Digest.decode(try dec.readBytes());
                },
                4 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.is_executable = try dec.readBool();
                },
                5 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.contents = try dec.readBytes();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const ActionResult = struct {
    output_files: []const OutputFile = &.{},
    exit_code: i32 = 0,
    stdout_raw: []const u8 = "",
    stdout_digest: ?Digest = null,
    stderr_raw: []const u8 = "",
    stderr_digest: ?Digest = null,

    pub fn encode(self: ActionResult, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        for (self.output_files) |of| {
            const sub = try of.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        try enc.writeInt32Field(4, self.exit_code);
        try enc.writeBytesField(5, self.stdout_raw);
        if (self.stdout_digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(6, sub);
        }
        try enc.writeBytesField(7, self.stderr_raw);
        if (self.stderr_digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(8, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!ActionResult {
        var dec = Decoder.init(bytes);
        var out_files: std.ArrayList(OutputFile) = .empty;
        errdefer out_files.deinit(allocator);
        var out: ActionResult = .{};

        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try out_files.append(allocator, try OutputFile.decode(try dec.readBytes()));
                },
                4 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.exit_code = try dec.readInt32();
                },
                5 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.stdout_raw = try dec.readBytes();
                },
                6 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.stdout_digest = try Digest.decode(try dec.readBytes());
                },
                7 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.stderr_raw = try dec.readBytes();
                },
                8 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.stderr_digest = try Digest.decode(try dec.readBytes());
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        out.output_files = try out_files.toOwnedSlice(allocator);
        return out;
    }

    pub fn freeDecoded(self: ActionResult, allocator: Allocator) void {
        allocator.free(self.output_files);
    }
};

pub const Status = struct {
    code: i32 = 0,
    message: []const u8 = "",

    pub fn encode(self: Status, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeInt32Field(1, self.code);
        try enc.writeStringField(2, self.message);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!Status {
        var dec = Decoder.init(bytes);
        var out: Status = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.code = try dec.readInt32();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.message = try dec.readBytes();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const Any = struct {
    type_url: []const u8 = "",
    value: []const u8 = "",

    pub fn encode(self: Any, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.type_url);
        try enc.writeBytesField(2, self.value);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!Any {
        var dec = Decoder.init(bytes);
        var out: Any = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.type_url = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.value = try dec.readBytes();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const Operation = struct {
    name: []const u8 = "",
    metadata: ?Any = null,
    done: bool = false,
    err: ?Status = null,
    response: ?Any = null,

    pub fn encode(self: Operation, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.name);
        if (self.metadata) |m| {
            const sub = try m.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        try enc.writeBoolField(3, self.done);
        if (self.err) |e| {
            const sub = try e.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(4, sub);
        }
        if (self.response) |r| {
            const sub = try r.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(5, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!Operation {
        var dec = Decoder.init(bytes);
        var out: Operation = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.metadata = try Any.decode(try dec.readBytes());
                },
                3 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.done = try dec.readBool();
                },
                4 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.err = try Status.decode(try dec.readBytes());
                },
                5 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.response = try Any.decode(try dec.readBytes());
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const ExecutionStage = enum(i32) { unknown = 0, cache_check = 1, queued = 2, executing = 3, completed = 4, _ };

pub const ExecuteOperationMetadata = struct {
    stage: ExecutionStage = .unknown,
    worker: []const u8 = "",

    pub const type_url = "type.googleapis.com/build.bazel.remote.execution.v2.ExecuteOperationMetadata";

    pub fn encode(self: ExecuteOperationMetadata, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeInt32Field(1, @backingInt(self.stage));
        if (self.worker.len > 0) {
            var partial = Encoder.init(allocator);
            defer partial.deinit();
            try partial.writeStringField(1, self.worker);
            try enc.writeSubMessage(5, partial.buf.items);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!ExecuteOperationMetadata {
        var dec = Decoder.init(bytes);
        var out: ExecuteOperationMetadata = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.stage = @fromBackingInt(@intCast(try dec.readInt32()));
                },
                5 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    var partial = Decoder.init(try dec.readBytes());
                    while (partial.hasMore()) {
                        const ptag = try partial.readTag();
                        if (ptag.field_number == 1) {
                            if (ptag.wire_type != .bytes) return error.InvalidWireType;
                            out.worker = try partial.readBytes();
                        } else try partial.skipField(ptag.wire_type);
                    }
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }

    pub fn of(op: Operation) ProtoError!?ExecuteOperationMetadata {
        const any = op.metadata orelse return null;
        if (!std.mem.eql(u8, any.type_url, type_url)) return null;
        return try decode(any.value);
    }
};

pub const GetActionResultRequest = struct {
    instance_name: []const u8 = "",
    action_digest: ?Digest = null,
    inline_stdout: bool = false,
    inline_stderr: bool = false,
    inline_output_files: []const []const u8 = &.{},

    pub fn encode(self: GetActionResultRequest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.instance_name);
        if (self.action_digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        try enc.writeBoolField(3, self.inline_stdout);
        try enc.writeBoolField(4, self.inline_stderr);
        for (self.inline_output_files) |f| {
            try enc.writeBytesFieldAlways(5, f);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!GetActionResultRequest {
        var dec = Decoder.init(bytes);
        var out: GetActionResultRequest = .{};
        var inlines: std.ArrayList([]const u8) = .empty;
        errdefer inlines.deinit(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.instance_name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.action_digest = try Digest.decode(try dec.readBytes());
                },
                3 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.inline_stdout = try dec.readBool();
                },
                4 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.inline_stderr = try dec.readBool();
                },
                5 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try inlines.append(allocator, try dec.readBytes());
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        out.inline_output_files = try inlines.toOwnedSlice(allocator);
        return out;
    }

    pub fn freeDecoded(self: GetActionResultRequest, allocator: Allocator) void {
        allocator.free(self.inline_output_files);
    }
};

pub const FindMissingBlobsRequest = struct {
    instance_name: []const u8 = "",
    blob_digests: []const Digest = &.{},

    pub fn encode(self: FindMissingBlobsRequest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.instance_name);
        for (self.blob_digests) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!FindMissingBlobsRequest {
        var dec = Decoder.init(bytes);
        var out: FindMissingBlobsRequest = .{};
        var digests: std.ArrayList(Digest) = .empty;
        errdefer digests.deinit(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.instance_name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try digests.append(allocator, try Digest.decode(try dec.readBytes()));
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        out.blob_digests = try digests.toOwnedSlice(allocator);
        return out;
    }

    pub fn freeDecoded(self: FindMissingBlobsRequest, allocator: Allocator) void {
        allocator.free(self.blob_digests);
    }
};

pub const FindMissingBlobsResponse = struct {
    missing_blob_digests: []const Digest = &.{},

    pub fn encode(self: FindMissingBlobsResponse, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        for (self.missing_blob_digests) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!FindMissingBlobsResponse {
        var dec = Decoder.init(bytes);
        var digests: std.ArrayList(Digest) = .empty;
        errdefer digests.deinit(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try digests.append(allocator, try Digest.decode(try dec.readBytes()));
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return .{ .missing_blob_digests = try digests.toOwnedSlice(allocator) };
    }

    pub fn freeDecoded(self: FindMissingBlobsResponse, allocator: Allocator) void {
        allocator.free(self.missing_blob_digests);
    }
};

pub fn varintLen(value: u64) usize {
    var n: usize = 1;
    var v = value >> 7;
    while (v != 0) : (v >>= 7) n += 1;
    return n;
}

pub fn lenFieldLen(len: usize) usize {
    return 1 + varintLen(len) + len;
}

pub const BatchUpdateBlobsRequest = struct {
    pub fn baseLen(instance_name: []const u8) usize {
        return if (instance_name.len == 0) 0 else lenFieldLen(instance_name.len);
    }

    pub fn entryLen(digest: CasDigest) usize {
        const size_field: usize = if (digest.size_bytes == 0) 0 else 1 + varintLen(digest.size_bytes);
        const digest_len = lenFieldLen(64) + size_field;
        const data_field: usize = if (digest.size_bytes == 0) 0 else lenFieldLen(@intCast(digest.size_bytes));
        return lenFieldLen(lenFieldLen(digest_len) + data_field);
    }

    pub const Request = struct {
        digest: ?Digest = null,
        data: []const u8 = "",

        pub fn encode(self: Request, allocator: Allocator) Allocator.Error![]u8 {
            var enc = Encoder.init(allocator);
            errdefer enc.deinit();
            if (self.digest) |d| {
                const sub = try d.encode(allocator);
                defer allocator.free(sub);
                try enc.writeSubMessage(1, sub);
            }
            try enc.writeBytesField(2, self.data);
            return enc.toOwnedSlice();
        }

        pub fn decode(bytes: []const u8) ProtoError!Request {
            var dec = Decoder.init(bytes);
            var out: Request = .{};
            while (dec.hasMore()) {
                const tag = try dec.readTag();
                switch (tag.field_number) {
                    1 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.digest = try Digest.decode(try dec.readBytes());
                    },
                    2 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.data = try dec.readBytes();
                    },
                    else => try dec.skipField(tag.wire_type),
                }
            }
            return out;
        }
    };

    instance_name: []const u8 = "",
    requests: []const Request = &.{},

    pub fn encode(self: BatchUpdateBlobsRequest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.instance_name);
        for (self.requests) |r| {
            const sub = try r.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!BatchUpdateBlobsRequest {
        var dec = Decoder.init(bytes);
        var out: BatchUpdateBlobsRequest = .{};
        var reqs: std.ArrayList(Request) = .empty;
        errdefer reqs.deinit(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.instance_name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try reqs.append(allocator, try Request.decode(try dec.readBytes()));
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        out.requests = try reqs.toOwnedSlice(allocator);
        return out;
    }

    pub fn freeDecoded(self: BatchUpdateBlobsRequest, allocator: Allocator) void {
        allocator.free(self.requests);
    }
};

pub const BatchUpdateBlobsResponse = struct {
    pub const Response = struct {
        digest: ?Digest = null,
        status: ?Status = null,

        pub fn encode(self: Response, allocator: Allocator) Allocator.Error![]u8 {
            var enc = Encoder.init(allocator);
            errdefer enc.deinit();
            if (self.digest) |d| {
                const sub = try d.encode(allocator);
                defer allocator.free(sub);
                try enc.writeSubMessage(1, sub);
            }
            if (self.status) |s| {
                const sub = try s.encode(allocator);
                defer allocator.free(sub);
                try enc.writeSubMessage(2, sub);
            }
            return enc.toOwnedSlice();
        }

        pub fn decode(bytes: []const u8) ProtoError!Response {
            var dec = Decoder.init(bytes);
            var out: Response = .{};
            while (dec.hasMore()) {
                const tag = try dec.readTag();
                switch (tag.field_number) {
                    1 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.digest = try Digest.decode(try dec.readBytes());
                    },
                    2 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.status = try Status.decode(try dec.readBytes());
                    },
                    else => try dec.skipField(tag.wire_type),
                }
            }
            return out;
        }
    };

    responses: []const Response = &.{},

    pub fn encode(self: BatchUpdateBlobsResponse, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        for (self.responses) |r| {
            const sub = try r.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(1, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!BatchUpdateBlobsResponse {
        var dec = Decoder.init(bytes);
        var resps: std.ArrayList(Response) = .empty;
        errdefer resps.deinit(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try resps.append(allocator, try Response.decode(try dec.readBytes()));
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return .{ .responses = try resps.toOwnedSlice(allocator) };
    }

    pub fn freeDecoded(self: BatchUpdateBlobsResponse, allocator: Allocator) void {
        allocator.free(self.responses);
    }
};

pub const UpdateActionResultRequest = struct {
    instance_name: []const u8 = "",
    action_digest: ?Digest = null,
    action_result: ?ActionResult = null,

    pub fn encode(self: UpdateActionResultRequest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.instance_name);
        if (self.action_digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        if (self.action_result) |r| {
            const sub = try r.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(3, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!UpdateActionResultRequest {
        var dec = Decoder.init(bytes);
        var out: UpdateActionResultRequest = .{};
        errdefer out.freeDecoded(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.instance_name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.action_digest = try Digest.decode(try dec.readBytes());
                },
                3 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    const result = try ActionResult.decode(allocator, try dec.readBytes());
                    if (out.action_result) |prev| prev.freeDecoded(allocator);
                    out.action_result = result;
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }

    pub fn freeDecoded(self: UpdateActionResultRequest, allocator: Allocator) void {
        if (self.action_result) |r| r.freeDecoded(allocator);
    }
};

pub const BatchReadBlobsRequest = struct {
    instance_name: []const u8 = "",
    digests: []const Digest = &.{},

    pub fn encode(self: BatchReadBlobsRequest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.instance_name);
        for (self.digests) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(2, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!BatchReadBlobsRequest {
        var dec = Decoder.init(bytes);
        var out: BatchReadBlobsRequest = .{};
        var digests: std.ArrayList(Digest) = .empty;
        errdefer digests.deinit(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.instance_name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try digests.append(allocator, try Digest.decode(try dec.readBytes()));
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        out.digests = try digests.toOwnedSlice(allocator);
        return out;
    }

    pub fn freeDecoded(self: BatchReadBlobsRequest, allocator: Allocator) void {
        allocator.free(self.digests);
    }
};

pub const BatchReadBlobsResponse = struct {
    pub const Response = struct {
        digest: ?Digest = null,
        data: []const u8 = "",
        status: ?Status = null,

        pub fn encode(self: Response, allocator: Allocator) Allocator.Error![]u8 {
            var enc = Encoder.init(allocator);
            errdefer enc.deinit();
            if (self.digest) |d| {
                const sub = try d.encode(allocator);
                defer allocator.free(sub);
                try enc.writeSubMessage(1, sub);
            }
            try enc.writeBytesField(2, self.data);
            if (self.status) |s| {
                const sub = try s.encode(allocator);
                defer allocator.free(sub);
                try enc.writeSubMessage(3, sub);
            }
            return enc.toOwnedSlice();
        }

        pub fn decode(bytes: []const u8) ProtoError!Response {
            var dec = Decoder.init(bytes);
            var out: Response = .{};
            while (dec.hasMore()) {
                const tag = try dec.readTag();
                switch (tag.field_number) {
                    1 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.digest = try Digest.decode(try dec.readBytes());
                    },
                    2 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.data = try dec.readBytes();
                    },
                    3 => {
                        if (tag.wire_type != .bytes) return error.InvalidWireType;
                        out.status = try Status.decode(try dec.readBytes());
                    },
                    else => try dec.skipField(tag.wire_type),
                }
            }
            return out;
        }
    };

    responses: []const Response = &.{},

    pub fn encode(self: BatchReadBlobsResponse, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        for (self.responses) |r| {
            const sub = try r.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(1, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!BatchReadBlobsResponse {
        var dec = Decoder.init(bytes);
        var resps: std.ArrayList(Response) = .empty;
        errdefer resps.deinit(allocator);
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    try resps.append(allocator, try Response.decode(try dec.readBytes()));
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return .{ .responses = try resps.toOwnedSlice(allocator) };
    }

    pub fn freeDecoded(self: BatchReadBlobsResponse, allocator: Allocator) void {
        allocator.free(self.responses);
    }
};

pub const ExecuteRequest = struct {
    instance_name: []const u8 = "",
    skip_cache_lookup: bool = false,
    action_digest: ?Digest = null,

    pub fn encode(self: ExecuteRequest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.instance_name);
        try enc.writeBoolField(3, self.skip_cache_lookup);
        if (self.action_digest) |d| {
            const sub = try d.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(6, sub);
        }
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!ExecuteRequest {
        var dec = Decoder.init(bytes);
        var out: ExecuteRequest = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.instance_name = try dec.readBytes();
                },
                3 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.skip_cache_lookup = try dec.readBool();
                },
                6 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.action_digest = try Digest.decode(try dec.readBytes());
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const ExecuteResponse = struct {
    result: ?ActionResult = null,
    cached_result: bool = false,
    status: ?Status = null,
    message: []const u8 = "",

    pub fn encode(self: ExecuteResponse, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        if (self.result) |r| {
            const sub = try r.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(1, sub);
        }
        try enc.writeBoolField(2, self.cached_result);
        if (self.status) |s| {
            const sub = try s.encode(allocator);
            defer allocator.free(sub);
            try enc.writeSubMessage(3, sub);
        }
        try enc.writeStringField(5, self.message);
        return enc.toOwnedSlice();
    }

    pub fn decode(allocator: Allocator, bytes: []const u8) ProtoError!ExecuteResponse {
        var dec = Decoder.init(bytes);
        var out: ExecuteResponse = .{};
        errdefer if (out.result) |r| r.freeDecoded(allocator);

        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    const decoded = try ActionResult.decode(allocator, try dec.readBytes());
                    if (out.result) |r| r.freeDecoded(allocator);
                    out.result = decoded;
                },
                2 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.cached_result = try dec.readBool();
                },
                3 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.status = try Status.decode(try dec.readBytes());
                },
                5 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.message = try dec.readBytes();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }

    pub fn freeDecoded(self: ExecuteResponse, allocator: Allocator) void {
        if (self.result) |r| r.freeDecoded(allocator);
    }
};

pub const ReadRequest = struct {
    resource_name: []const u8 = "",
    read_offset: i64 = 0,
    read_limit: i64 = 0,

    pub fn encode(self: ReadRequest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.resource_name);
        try enc.writeInt64Field(2, self.read_offset);
        try enc.writeInt64Field(3, self.read_limit);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!ReadRequest {
        var dec = Decoder.init(bytes);
        var out: ReadRequest = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.resource_name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.read_offset = try dec.readInt64();
                },
                3 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.read_limit = try dec.readInt64();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const ReadResponse = struct {
    data: []const u8 = "",

    pub fn encode(self: ReadResponse, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeBytesField(10, self.data);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!ReadResponse {
        var dec = Decoder.init(bytes);
        var out: ReadResponse = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                10 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.data = try dec.readBytes();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const WriteRequest = struct {
    resource_name: []const u8 = "",
    write_offset: i64 = 0,
    finish_write: bool = false,
    data: []const u8 = "",

    pub fn encode(self: WriteRequest, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeStringField(1, self.resource_name);
        try enc.writeInt64Field(2, self.write_offset);
        try enc.writeBoolField(3, self.finish_write);
        try enc.writeBytesField(10, self.data);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!WriteRequest {
        var dec = Decoder.init(bytes);
        var out: WriteRequest = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.resource_name = try dec.readBytes();
                },
                2 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.write_offset = try dec.readInt64();
                },
                3 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.finish_write = try dec.readBool();
                },
                10 => {
                    if (tag.wire_type != .bytes) return error.InvalidWireType;
                    out.data = try dec.readBytes();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

pub const WriteResponse = struct {
    committed_size: i64 = 0,

    pub fn encode(self: WriteResponse, allocator: Allocator) Allocator.Error![]u8 {
        var enc = Encoder.init(allocator);
        errdefer enc.deinit();
        try enc.writeInt64Field(1, self.committed_size);
        return enc.toOwnedSlice();
    }

    pub fn decode(bytes: []const u8) ProtoError!WriteResponse {
        var dec = Decoder.init(bytes);
        var out: WriteResponse = .{};
        while (dec.hasMore()) {
            const tag = try dec.readTag();
            switch (tag.field_number) {
                1 => {
                    if (tag.wire_type != .varint) return error.InvalidWireType;
                    out.committed_size = try dec.readInt64();
                },
                else => try dec.skipField(tag.wire_type),
            }
        }
        return out;
    }
};

test "Digest matches known REAPI v2 Protobuf golden wire bytes" {
    const gpa = std.testing.allocator;
    const empty_hash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    const empty_digest = Digest{ .hash = empty_hash, .size_bytes = 0 };
    const encoded_empty = try empty_digest.encode(gpa);
    defer gpa.free(encoded_empty);

    try std.testing.expectEqual(@as(usize, 66), encoded_empty.len);
    try std.testing.expectEqual(@as(u8, 0x0a), encoded_empty[0]);
    try std.testing.expectEqual(@as(u8, 0x40), encoded_empty[1]);
    try std.testing.expectEqualStrings(empty_hash, encoded_empty[2..]);

    const golden = [_]u8{ 0x0a, 0x04, 'a', 'b', 'c', 'd', 0x10, 0xac, 0x02 };
    const d = Digest{ .hash = "abcd", .size_bytes = 300 };
    const enc = try d.encode(gpa);
    defer gpa.free(enc);
    try std.testing.expectEqualSlices(u8, &golden, enc);

    const dec = try Digest.decode(&golden);
    try std.testing.expectEqualStrings("abcd", dec.hash);
    try std.testing.expectEqual(@as(i64, 300), dec.size_bytes);
}

test "Directory, FileNode, DirectoryNode wire bytes and round-trip" {
    const gpa = std.testing.allocator;
    const fn_golden = [_]u8{
        0x0a, 0x05, 'a',  'b',  'c',  '.', 'z',
        0x12, 0x08, 0x0a, 0x04, 'd',  'e', 'a',
        'd',  0x10, 0x05, 0x20, 0x01,
    };
    const fnode = FileNode{
        .name = "abc.z",
        .digest = .{ .hash = "dead", .size_bytes = 5 },
        .is_executable = true,
    };
    const fn_bytes = try fnode.encode(gpa);
    defer gpa.free(fn_bytes);
    try std.testing.expectEqualSlices(u8, &fn_golden, fn_bytes);

    const dir = Directory{
        .files = &.{fnode},
        .directories = &.{.{
            .name = "sub",
            .digest = .{ .hash = "beef", .size_bytes = 12 },
        }},
    };
    const dir_bytes = try dir.encode(gpa);
    defer gpa.free(dir_bytes);

    const decoded = try Directory.decode(gpa, dir_bytes);
    defer decoded.freeDecoded(gpa);
    try std.testing.expectEqual(@as(usize, 1), decoded.files.len);
    try std.testing.expectEqualStrings("abc.z", decoded.files[0].name);
    try std.testing.expect(decoded.files[0].is_executable);
    try std.testing.expectEqual(@as(i64, 5), decoded.files[0].digest.?.size_bytes);
    try std.testing.expectEqual(@as(usize, 1), decoded.directories.len);
    try std.testing.expectEqualStrings("sub", decoded.directories[0].name);
    try std.testing.expectEqualStrings("beef", decoded.directories[0].digest.?.hash);
}

test "Command, Platform.Property, Action, and ActionResult round-trip + golden field tags" {
    const gpa = std.testing.allocator;

    const cmd = Command{
        .arguments = &.{ "/bin/sh", "-c", "echo hi > out.txt" },
        .environment_variables = &.{
            .{ .name = "CC", .value = "zig" },
            .{ .name = "LANG", .value = "C" },
        },
        .output_files = &.{"out.txt"},
        .output_paths = &.{"out.txt"},
        .platform = .{
            .properties = &.{
                .{ .name = "OSFamily", .value = "Linux" },
                .{ .name = "container-image", .value = "docker://alpine:3.20" },
            },
        },
        .working_directory = "work",
    };
    const cmd_bytes = try cmd.encode(gpa);
    defer gpa.free(cmd_bytes);

    const cmd_dec = try Command.decode(gpa, cmd_bytes);
    defer cmd_dec.freeDecoded(gpa);
    try std.testing.expectEqual(@as(usize, 3), cmd_dec.arguments.len);
    try std.testing.expectEqualStrings("/bin/sh", cmd_dec.arguments[0]);
    try std.testing.expectEqual(@as(usize, 2), cmd_dec.environment_variables.len);
    try std.testing.expectEqualStrings("CC", cmd_dec.environment_variables[0].name);
    try std.testing.expectEqualStrings("zig", cmd_dec.environment_variables[0].value);
    try std.testing.expectEqualStrings("work", cmd_dec.working_directory);
    try std.testing.expectEqual(@as(usize, 2), cmd_dec.platform.?.properties.len);
    try std.testing.expectEqualStrings("OSFamily", cmd_dec.platform.?.properties[0].name);

    const act = Action{
        .command_digest = .{ .hash = "1111", .size_bytes = 42 },
        .input_root_digest = .{ .hash = "2222", .size_bytes = 99 },
        .do_not_cache = true,
        .platform = .{ .properties = &.{.{ .name = "arch", .value = "x86_64" }} },
    };
    const act_bytes = try act.encode(gpa);
    defer gpa.free(act_bytes);
    const act_dec = try Action.decode(gpa, act_bytes);
    defer act_dec.freeDecoded(gpa);
    try std.testing.expectEqualStrings("1111", act_dec.command_digest.?.hash);
    try std.testing.expectEqualStrings("2222", act_dec.input_root_digest.?.hash);
    try std.testing.expect(act_dec.do_not_cache);
    try std.testing.expectEqualStrings("arch", act_dec.platform.?.properties[0].name);

    const ar = ActionResult{
        .output_files = &.{.{
            .path = "apps/c/out",
            .digest = .{ .hash = "cafe", .size_bytes = 7 },
            .is_executable = true,
        }},
        .exit_code = -15,
        .stdout_digest = .{ .hash = "aaaa", .size_bytes = 3 },
        .stderr_digest = .{ .hash = "bbbb", .size_bytes = 0 },
    };
    const ar_bytes = try ar.encode(gpa);
    defer gpa.free(ar_bytes);
    const ar_dec = try ActionResult.decode(gpa, ar_bytes);
    defer ar_dec.freeDecoded(gpa);
    try std.testing.expectEqual(@as(i32, -15), ar_dec.exit_code);
    try std.testing.expectEqual(@as(usize, 1), ar_dec.output_files.len);
    try std.testing.expectEqualStrings("apps/c/out", ar_dec.output_files[0].path);
    try std.testing.expectEqualStrings("aaaa", ar_dec.stdout_digest.?.hash);
}

test "Action.timeout encodes as a google.protobuf.Duration at field 6, before do_not_cache" {
    const gpa = std.testing.allocator;

    const act = Action{ .timeout = .{ .seconds = 600 }, .do_not_cache = true };
    const bytes = try act.encode(gpa);
    defer gpa.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x32, 0x03, 0x08, 0xd8, 0x04, 0x38, 0x01 }, bytes);

    const dec = try Action.decode(gpa, bytes);
    defer dec.freeDecoded(gpa);
    try std.testing.expectEqual(@as(i64, 600), dec.timeout.?.seconds);

    const no_limit = try (Action{ .do_not_cache = true }).encode(gpa);
    defer gpa.free(no_limit);
    try std.testing.expectEqualSlices(u8, &.{ 0x38, 0x01 }, no_limit);
}

test "RPC envelopes (GetActionResult, FindMissingBlobs, BatchUpdateBlobs, Execute/Operation, ByteStream) round-trip" {
    const gpa = std.testing.allocator;

    const gar = GetActionResultRequest{
        .instance_name = "main",
        .action_digest = .{ .hash = "abcd", .size_bytes = 10 },
    };
    const gar_bytes = try gar.encode(gpa);
    defer gpa.free(gar_bytes);
    const gar_dec = try GetActionResultRequest.decode(gpa, gar_bytes);
    defer gar_dec.freeDecoded(gpa);
    try std.testing.expectEqualStrings("main", gar_dec.instance_name);
    try std.testing.expectEqualStrings("abcd", gar_dec.action_digest.?.hash);

    const fmb_resp = FindMissingBlobsResponse{
        .missing_blob_digests = &.{.{ .hash = "ff", .size_bytes = 1 }},
    };
    const fmb_resp_bytes = try fmb_resp.encode(gpa);
    defer gpa.free(fmb_resp_bytes);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x12, 0x06, 0x0a, 0x02, 'f', 'f', 0x10, 0x01 }, fmb_resp_bytes);
    const fmb_dec = try FindMissingBlobsResponse.decode(gpa, fmb_resp_bytes);
    defer fmb_dec.freeDecoded(gpa);
    try std.testing.expectEqual(@as(usize, 1), fmb_dec.missing_blob_digests.len);

    const bub_req = BatchUpdateBlobsRequest{
        .instance_name = "ci",
        .requests = &.{.{
            .digest = .{ .hash = "ab", .size_bytes = 3 },
            .data = "xyz",
        }},
    };
    const bub_bytes = try bub_req.encode(gpa);
    defer gpa.free(bub_bytes);
    const bub_dec = try BatchUpdateBlobsRequest.decode(gpa, bub_bytes);
    defer bub_dec.freeDecoded(gpa);
    try std.testing.expectEqualStrings("ci", bub_dec.instance_name);
    try std.testing.expectEqualStrings("xyz", bub_dec.requests[0].data);

    const exec_req = ExecuteRequest{
        .instance_name = "prod",
        .skip_cache_lookup = false,
        .action_digest = .{ .hash = "9999", .size_bytes = 55 },
    };
    const exec_req_bytes = try exec_req.encode(gpa);
    defer gpa.free(exec_req_bytes);
    const exec_req_dec = try ExecuteRequest.decode(exec_req_bytes);
    try std.testing.expectEqualStrings("prod", exec_req_dec.instance_name);
    try std.testing.expectEqualStrings("9999", exec_req_dec.action_digest.?.hash);

    const exec_resp = ExecuteResponse{
        .result = .{ .exit_code = 0, .output_files = &.{.{
            .path = "out.bin",
            .digest = .{ .hash = "beef", .size_bytes = 4 },
        }} },
        .cached_result = true,
        .status = .{ .code = 0, .message = "" },
    };
    const exec_resp_bytes = try exec_resp.encode(gpa);
    defer gpa.free(exec_resp_bytes);
    const op = Operation{
        .name = "operations/op-1",
        .done = true,
        .response = .{
            .type_url = "type.googleapis.com/build.bazel.remote.execution.v2.ExecuteResponse",
            .value = exec_resp_bytes,
        },
    };
    const op_bytes = try op.encode(gpa);
    defer gpa.free(op_bytes);
    const op_dec = try Operation.decode(op_bytes);
    try std.testing.expect(op_dec.done);
    try std.testing.expectEqualStrings("operations/op-1", op_dec.name);
    const inner = try ExecuteResponse.decode(gpa, op_dec.response.?.value);
    defer inner.freeDecoded(gpa);
    try std.testing.expect(inner.cached_result);
    try std.testing.expectEqualStrings("out.bin", inner.result.?.output_files[0].path);

    const rr = ReadResponse{ .data = "hi" };
    const rr_bytes = try rr.encode(gpa);
    defer gpa.free(rr_bytes);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x52, 0x02, 'h', 'i' }, rr_bytes);

    const wr = WriteRequest{
        .resource_name = "main/uploads/u1/blobs/abcd/4",
        .write_offset = 0,
        .finish_write = true,
        .data = "test",
    };
    const wr_bytes = try wr.encode(gpa);
    defer gpa.free(wr_bytes);
    const wr_dec = try WriteRequest.decode(wr_bytes);
    try std.testing.expect(wr_dec.finish_write);
    try std.testing.expectEqualStrings("test", wr_dec.data);

    const wresp = WriteResponse{ .committed_size = 4 };
    const wresp_bytes = try wresp.encode(gpa);
    defer gpa.free(wresp_bytes);
    const wresp_dec = try WriteResponse.decode(wresp_bytes);
    try std.testing.expectEqual(@as(i64, 4), wresp_dec.committed_size);
}

test "RPC envelopes (UpdateActionResult, BatchReadBlobs) round-trip" {
    const gpa = std.testing.allocator;

    const uar = UpdateActionResultRequest{
        .instance_name = "main",
        .action_digest = .{ .hash = "a1", .size_bytes = 7 },
        .action_result = .{
            .exit_code = 3,
            .stdout_raw = "out",
            .output_files = &.{
                .{ .path = "bin/a", .digest = .{ .hash = "b2", .size_bytes = 9 }, .is_executable = true },
                .{ .path = "lib/b.o", .digest = .{ .hash = "c3", .size_bytes = 0 } },
            },
        },
    };
    const uar_bytes = try uar.encode(gpa);
    defer gpa.free(uar_bytes);
    const uar_dec = try UpdateActionResultRequest.decode(gpa, uar_bytes);
    defer uar_dec.freeDecoded(gpa);
    try std.testing.expectEqualStrings("main", uar_dec.instance_name);
    try std.testing.expectEqualStrings("a1", uar_dec.action_digest.?.hash);
    try std.testing.expectEqual(@as(i64, 7), uar_dec.action_digest.?.size_bytes);
    const result = uar_dec.action_result.?;
    try std.testing.expectEqual(@as(i32, 3), result.exit_code);
    try std.testing.expectEqualStrings("out", result.stdout_raw);
    try std.testing.expectEqual(@as(usize, 2), result.output_files.len);
    try std.testing.expectEqualStrings("bin/a", result.output_files[0].path);
    try std.testing.expect(result.output_files[0].is_executable);
    try std.testing.expectEqualStrings("c3", result.output_files[1].digest.?.hash);
    try std.testing.expect(!result.output_files[1].is_executable);

    const brb_req = BatchReadBlobsRequest{
        .instance_name = "ci",
        .digests = &.{ .{ .hash = "d4", .size_bytes = 2 }, .{ .hash = "e5", .size_bytes = 0 } },
    };
    const brb_req_bytes = try brb_req.encode(gpa);
    defer gpa.free(brb_req_bytes);
    const brb_req_dec = try BatchReadBlobsRequest.decode(gpa, brb_req_bytes);
    defer brb_req_dec.freeDecoded(gpa);
    try std.testing.expectEqualStrings("ci", brb_req_dec.instance_name);
    try std.testing.expectEqual(@as(usize, 2), brb_req_dec.digests.len);
    try std.testing.expectEqualStrings("d4", brb_req_dec.digests[0].hash);
    try std.testing.expectEqualStrings("e5", brb_req_dec.digests[1].hash);
    try std.testing.expectEqual(@as(i64, 0), brb_req_dec.digests[1].size_bytes);

    const brb_resp = BatchReadBlobsResponse{
        .responses = &.{
            .{ .digest = .{ .hash = "d4", .size_bytes = 2 }, .data = "hi", .status = .{ .code = 0 } },
            .{ .digest = .{ .hash = "e5", .size_bytes = 0 }, .data = "", .status = .{ .code = 0 } },
            .{ .digest = .{ .hash = "f6", .size_bytes = 5 }, .status = .{ .code = 5, .message = "missing" } },
        },
    };
    const brb_resp_bytes = try brb_resp.encode(gpa);
    defer gpa.free(brb_resp_bytes);
    const brb_resp_dec = try BatchReadBlobsResponse.decode(gpa, brb_resp_bytes);
    defer brb_resp_dec.freeDecoded(gpa);
    try std.testing.expectEqual(@as(usize, 3), brb_resp_dec.responses.len);
    const found = brb_resp_dec.responses[0];
    try std.testing.expectEqualStrings("d4", found.digest.?.hash);
    try std.testing.expectEqualStrings("hi", found.data);
    try std.testing.expectEqual(@as(i32, 0), found.status.?.code);
    const empty = brb_resp_dec.responses[1];
    try std.testing.expectEqualStrings("e5", empty.digest.?.hash);
    try std.testing.expectEqualStrings("", empty.data);
    try std.testing.expectEqual(@as(i32, 0), empty.status.?.code);
    const missing = brb_resp_dec.responses[2];
    try std.testing.expectEqualStrings("f6", missing.digest.?.hash);
    try std.testing.expectEqualStrings("", missing.data);
    try std.testing.expectEqual(@as(i32, 5), missing.status.?.code);
    try std.testing.expectEqualStrings("missing", missing.status.?.message);
}

test "ExecuteOperationMetadata decodes the stages NativeLink streams" {
    const recorded = [_][]const u8{
        "0a296d61696e2f39316634653430382d626236352d346262622d386334622d3534663761396535303430621299010a4c747970652e676f6f676c65617069732e636f6d2f6275696c642e62617a656c2e72656d6f74652e657865637574696f6e2e76322e457865637574654f7065726174696f6e4d657461646174611249080212450a4063643139653561383562356438333363663830323464383938326639353764363134316630326465346666653934306230373334303135626666633230356136109201",
        "0a296d61696e2f39316634653430382d626236352d346262622d386334622d3534663761396535303430621299010a4c747970652e676f6f676c65617069732e636f6d2f6275696c642e62617a656c2e72656d6f74652e657865637574696f6e2e76322e457865637574654f7065726174696f6e4d657461646174611249080312450a4063643139653561383562356438333363663830323464383938326639353764363134316630326465346666653934306230373334303135626666633230356136109201",
    };
    const expected = [_]ExecutionStage{ .queued, .executing };
    for (recorded, expected) |hex, stage| {
        var buf: [256]u8 = undefined;
        const op = try Operation.decode(try std.fmt.hexToBytes(&buf, hex));
        try std.testing.expect(!op.done);
        const meta = (try ExecuteOperationMetadata.of(op)).?;
        try std.testing.expectEqual(stage, meta.stage);
        try std.testing.expectEqualStrings("", meta.worker);
    }
}

test "ExecuteOperationMetadata reads the worker, keeps unknown stages and ignores other metadata" {
    const gpa = std.testing.allocator;
    const bytes = try (ExecuteOperationMetadata{ .stage = .executing, .worker = "worker-7" }).encode(gpa);
    defer gpa.free(bytes);
    const meta = try ExecuteOperationMetadata.decode(bytes);
    try std.testing.expectEqual(ExecutionStage.executing, meta.stage);
    try std.testing.expectEqualStrings("worker-7", meta.worker);

    try std.testing.expectEqual(@as(i32, 9), @backingInt((try ExecuteOperationMetadata.decode(&.{ 0x08, 0x09 })).stage));
    try std.testing.expectEqual(null, try ExecuteOperationMetadata.of(.{ .metadata = .{ .type_url = "type.googleapis.com/other.Metadata", .value = bytes } }));
    try std.testing.expectEqual(null, try ExecuteOperationMetadata.of(.{}));
}

test "BatchUpdateBlobsRequest.entryLen and baseLen give the encoded request size" {
    const gpa = std.testing.allocator;
    const sizes = [_]usize{ 0, 1, 127, 128, 16_383, 16_384, 2_097_152 };
    for ([_][]const u8{ "", "main" }) |instance| {
        var datas: [sizes.len][]u8 = undefined;
        var hexes: [sizes.len][64]u8 = undefined;
        var reqs: [sizes.len]BatchUpdateBlobsRequest.Request = undefined;
        var expected = BatchUpdateBlobsRequest.baseLen(instance);
        for (sizes, &datas, &hexes, &reqs) |n, *d, *hex, *r| {
            d.* = try gpa.alloc(u8, n);
            @memset(d.*, 'x');
            const cas_digest = CasDigest.fromBytes(d.*);
            r.* = .{ .digest = Digest.fromCas(cas_digest, hex), .data = d.* };
            expected += BatchUpdateBlobsRequest.entryLen(cas_digest);
        }
        defer for (datas) |d| gpa.free(d);
        const bytes = try (BatchUpdateBlobsRequest{ .instance_name = instance, .requests = &reqs }).encode(gpa);
        defer gpa.free(bytes);
        try std.testing.expectEqual(expected, bytes.len);
    }
}

fn decodeAndFree(comptime T: type) fn (Allocator, []const u8) ProtoError!void {
    return struct {
        fn run(allocator: Allocator, bytes: []const u8) ProtoError!void {
            const decoded = try T.decode(allocator, bytes);
            decoded.freeDecoded(allocator);
        }
    }.run;
}

test "decoders free each allocation once when an allocation fails partway" {
    const gpa = std.testing.allocator;
    const platform: Platform = .{ .properties = &.{.{ .name = "OSFamily", .value = "Linux" }} };

    const cmd = try (Command{
        .arguments = &.{"/bin/true"},
        .environment_variables = &.{.{ .name = "LANG", .value = "C" }},
        .output_files = &.{"out.txt"},
        .output_directories = &.{"out"},
        .output_paths = &.{"out.txt"},
        .platform = platform,
    }).encode(gpa);
    defer gpa.free(cmd);
    const cmd_twice = try std.mem.concat(gpa, u8, &.{ cmd, cmd });
    defer gpa.free(cmd_twice);
    try std.testing.checkAllAllocationFailures(gpa, decodeAndFree(Command), .{cmd_twice});

    const act = try (Action{ .platform = platform }).encode(gpa);
    defer gpa.free(act);
    const act_twice = try std.mem.concat(gpa, u8, &.{ act, act });
    defer gpa.free(act_twice);
    try std.testing.checkAllAllocationFailures(gpa, decodeAndFree(Action), .{act_twice});

    const resp = try (ExecuteResponse{ .result = .{
        .output_files = &.{.{ .path = "out", .digest = .{ .hash = "cafe", .size_bytes = 1 } }},
    } }).encode(gpa);
    defer gpa.free(resp);
    const resp_twice = try std.mem.concat(gpa, u8, &.{ resp, resp });
    defer gpa.free(resp_twice);
    try std.testing.checkAllAllocationFailures(gpa, decodeAndFree(ExecuteResponse), .{resp_twice});

    const dir = try (Directory{
        .files = &.{.{ .name = "a", .digest = .{ .hash = "aa", .size_bytes = 1 } }},
        .directories = &.{.{ .name = "b", .digest = .{ .hash = "bb", .size_bytes = 1 } }},
    }).encode(gpa);
    defer gpa.free(dir);
    try std.testing.checkAllAllocationFailures(gpa, decodeAndFree(Directory), .{dir});
}

test "Command and Action free the earlier platform once when a repeated platform is malformed" {
    const gpa = std.testing.allocator;
    const platform = try (Command{ .platform = .{ .properties = &.{.{ .name = "k", .value = "v" }} } }).encode(gpa);
    defer gpa.free(platform);
    const malformed_cmd = [_]u8{ 0x2a, 0x02, 0x08, 0x01 };
    const cmd_bytes = try std.mem.concat(gpa, u8, &.{ platform, &malformed_cmd });
    defer gpa.free(cmd_bytes);
    try std.testing.expectError(error.InvalidWireType, Command.decode(gpa, cmd_bytes));

    const act = try (Action{ .platform = .{ .properties = &.{.{ .name = "k", .value = "v" }} } }).encode(gpa);
    defer gpa.free(act);
    const malformed_act = [_]u8{ 0x52, 0x02, 0x08, 0x01 };
    const act_bytes = try std.mem.concat(gpa, u8, &.{ act, &malformed_act });
    defer gpa.free(act_bytes);
    try std.testing.expectError(error.InvalidWireType, Action.decode(gpa, act_bytes));
}
