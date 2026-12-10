const std = @import("std");
const Allocator = std.mem.Allocator;
const digest_mod = @import("../cas/digest.zig");
const merkle = @import("../cas/merkle.zig");
const depset_mod = @import("../depset/depset.zig");

const Digest = digest_mod.Digest;
const ArtifactId = depset_mod.ArtifactId;
const DepsetId = depset_mod.DepsetId;
const DepsetStore = depset_mod.DepsetStore;

pub const ArtifactEntry = struct {
    exec_path: []const u8,
    digest: ?Digest = null,
    is_executable: bool = false,
};

pub const ArtifactRegistry = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(ArtifactEntry),
    by_path: std.StringHashMapUnmanaged(ArtifactId),

    pub fn init(gpa: Allocator) ArtifactRegistry {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .entries = .empty,
            .by_path = .empty,
        };
    }

    pub fn deinit(self: *ArtifactRegistry) void {
        self.by_path.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn registerSource(
        self: *ArtifactRegistry,
        exec_path: []const u8,
        digest: Digest,
        is_executable: bool,
    ) Allocator.Error!ArtifactId {
        if (self.by_path.get(exec_path)) |existing_id| {
            self.entries.items[@intCast(existing_id)].digest = digest;
            self.entries.items[@intCast(existing_id)].is_executable = is_executable;
            return existing_id;
        }
        const owned = try self.arena.allocator().dupe(u8, exec_path);
        const id: ArtifactId = @intCast(self.entries.items.len);
        try self.entries.append(self.gpa, .{
            .exec_path = owned,
            .digest = digest,
            .is_executable = is_executable,
        });
        try self.by_path.put(self.gpa, owned, id);
        return id;
    }

    pub fn registerGenerated(self: *ArtifactRegistry, exec_path: []const u8) Allocator.Error!ArtifactId {
        if (self.by_path.get(exec_path)) |existing_id| return existing_id;
        const owned = try self.arena.allocator().dupe(u8, exec_path);
        const id: ArtifactId = @intCast(self.entries.items.len);
        try self.entries.append(self.gpa, .{
            .exec_path = owned,
            .digest = null,
            .is_executable = false,
        });
        try self.by_path.put(self.gpa, owned, id);
        return id;
    }

    pub fn get(self: *const ArtifactRegistry, id: ArtifactId) ?ArtifactEntry {
        if (id >= self.entries.items.len) return null;
        return self.entries.items[@intCast(id)];
    }

    pub fn getByPath(self: *const ArtifactRegistry, exec_path: []const u8) ?ArtifactEntry {
        const id = self.by_path.get(exec_path) orelse return null;
        return self.entries.items[@intCast(id)];
    }

    pub fn setDigest(self: *ArtifactRegistry, id: ArtifactId, digest: Digest, is_executable: bool) void {
        self.entries.items[@intCast(id)].digest = digest;
        self.entries.items[@intCast(id)].is_executable = is_executable;
    }

    pub fn setDigestByPath(self: *ArtifactRegistry, exec_path: []const u8, digest: Digest, is_executable: bool) bool {
        const id = self.by_path.get(exec_path) orelse return false;
        self.setDigest(id, digest, is_executable);
        return true;
    }

    pub fn buildMerkleTreeForDepset(
        self: *const ArtifactRegistry,
        allocator: Allocator,
        depsets: *const DepsetStore,
        depset_id: DepsetId,
    ) !merkle.BuiltTree {
        const artifact_ids = try depsets.flatten(allocator, depset_id);
        defer allocator.free(artifact_ids);
        const tree_entries = try allocator.alloc(merkle.TreeEntry, artifact_ids.len);
        defer allocator.free(tree_entries);
        try self.treeEntries(artifact_ids, tree_entries);
        return merkle.buildTree(allocator, tree_entries);
    }

    pub fn treeEntries(
        self: *const ArtifactRegistry,
        artifact_ids: []const ArtifactId,
        out: []merkle.TreeEntry,
    ) error{ MissingArtifact, UnresolvedArtifactDigest }!void {
        for (artifact_ids, out) |aid, *tree_entry| {
            const entry = self.get(aid) orelse return error.MissingArtifact;
            tree_entry.* = .{
                .path = entry.exec_path,
                .digest = entry.digest orelse return error.UnresolvedArtifactDigest,
                .is_executable = entry.is_executable,
            };
        }
    }
};
