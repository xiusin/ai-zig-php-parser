const std = @import("std");

/// Configuration structure for php-aot
/// Loaded from .zigphp.json or zigphp.config.json files
pub const Config = struct {
    /// List of extension paths to auto-load
    extensions: []const []const u8 = &.{},
    /// Include paths for file resolution
    include_paths: []const []const u8 = &.{},
    /// Error reporting level
    error_reporting: u32 = 0xFFFF,

    /// Free allocated memory
    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        for (self.extensions) |ext| {
            allocator.free(ext);
        }
        if (self.extensions.len > 0) {
            allocator.free(self.extensions);
        }

        for (self.include_paths) |path| {
            allocator.free(path);
        }
        if (self.include_paths.len > 0) {
            allocator.free(self.include_paths);
        }
    }
};

/// Configuration loader for php-aot
pub const ConfigLoader = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    pub const default_config_files = [_][]const u8{
        ".zigphp.json",
        "zigphp.config.json",
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io) ConfigLoader {
        return ConfigLoader{
            .allocator = allocator,
            .io = io,
        };
    }

    pub fn load(self: *ConfigLoader, path: []const u8) !Config {
        const cwd = std.Io.Dir.cwd();
        const file = cwd.openFile(self.io, path, .{}) catch |err| {
            if (err == error.FileNotFound) {
                return Config{};
            }
            return err;
        };
        defer file.close(self.io);

        const st = try file.stat(self.io);
        const file_size = st.size;
        if (file_size > 1024 * 1024) {
            return error.FileTooLarge;
        }

        const content = try self.allocator.alloc(u8, file_size);
        defer self.allocator.free(content);
        _ = try file.readPositionalAll(self.io, content, 0);

        return self.parseJson(content);
    }

    pub fn loadDefault(self: *ConfigLoader) !Config {
        const cwd = std.Io.Dir.cwd();
        for (default_config_files) |filename| {
            const file = cwd.openFile(self.io, filename, .{}) catch |err| {
                if (err == error.FileNotFound) {
                    continue;
                }
                return err;
            };
            defer file.close(self.io);

            const st = try file.stat(self.io);
            const file_size = st.size;
            if (file_size > 1024 * 1024) {
                return error.FileTooLarge;
            }

            const content = try self.allocator.alloc(u8, file_size);
            defer self.allocator.free(content);
            _ = try file.readPositionalAll(self.io, content, 0);

            return self.parseJson(content);
        }

        return Config{};
    }

    fn parseJson(self: *ConfigLoader, content: []const u8) !Config {
        var config = Config{};
        errdefer config.deinit(self.allocator);

        if (content.len == 0) {
            return config;
        }

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, content, .{}) catch {
            return error.InvalidJson;
        };
        defer parsed.deinit();

        const root = parsed.value;

        if (root != .object) {
            return error.InvalidJson;
        }

        const obj = root.object;

        if (obj.get("extensions")) |exts_value| {
            if (exts_value == .array) {
                var ext_list: std.ArrayListUnmanaged([]const u8) = .empty;
                errdefer {
                    for (ext_list.items) |item| {
                        self.allocator.free(item);
                    }
                    ext_list.deinit(self.allocator);
                }

                for (exts_value.array.items) |item| {
                    if (item == .string) {
                        const ext_copy = try self.allocator.dupe(u8, item.string);
                        try ext_list.append(self.allocator, ext_copy);
                    }
                }

                config.extensions = try ext_list.toOwnedSlice(self.allocator);
            }
        }

        if (obj.get("include_paths")) |paths_value| {
            if (paths_value == .array) {
                var path_list: std.ArrayListUnmanaged([]const u8) = .empty;
                errdefer {
                    for (path_list.items) |item| {
                        self.allocator.free(item);
                    }
                    path_list.deinit(self.allocator);
                }

                for (paths_value.array.items) |item| {
                    if (item == .string) {
                        const path_copy = try self.allocator.dupe(u8, item.string);
                        try path_list.append(self.allocator, path_copy);
                    }
                }

                config.include_paths = try path_list.toOwnedSlice(self.allocator);
            }
        }

        if (obj.get("error_reporting")) |err_value| {
            if (err_value == .integer) {
                config.error_reporting = @intCast(err_value.integer);
            }
        }

        return config;
    }

    pub fn parseFromString(self: *ConfigLoader, content: []const u8) !Config {
        return self.parseJson(content);
    }
};

fn testIo() std.Io {
    const environ: [0:null]?[*:0]u8 = [_:null]?[*:0]u8{};
    const threaded = std.Io.Threaded.init(std.testing.allocator, .{
        .argv0 = .init(.{ .vector = &.{} }),
        .environ = .{ .block = .{ .slice = @constCast(&environ) } },
    });
    return threaded.io();
}

test "Config default values" {
    const config = Config{};
    try std.testing.expectEqual(@as(usize, 0), config.extensions.len);
    try std.testing.expectEqual(@as(usize, 0), config.include_paths.len);
    try std.testing.expectEqual(@as(u32, 0xFFFF), config.error_reporting);
}

test "ConfigLoader init" {
    const loader = ConfigLoader.init(std.testing.allocator, testIo());
    _ = loader;
}

test "ConfigLoader parseJson empty object" {
    var loader = ConfigLoader.init(std.testing.allocator, testIo());
    var config = try loader.parseFromString("{}");
    defer config.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), config.extensions.len);
}

test "ConfigLoader parseJson extensions array" {
    var loader = ConfigLoader.init(std.testing.allocator, testIo());
    var config = try loader.parseFromString(
        \\{"extensions": ["./ext1.so", "./ext2.so"]}
    );
    defer config.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), config.extensions.len);
    try std.testing.expectEqualStrings("./ext1.so", config.extensions[0]);
    try std.testing.expectEqualStrings("./ext2.so", config.extensions[1]);
}

test "ConfigLoader parseJson include_paths array" {
    var loader = ConfigLoader.init(std.testing.allocator, testIo());
    var config = try loader.parseFromString(
        \\{"include_paths": ["./lib", "./vendor"]}
    );
    defer config.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), config.include_paths.len);
    try std.testing.expectEqualStrings("./lib", config.include_paths[0]);
    try std.testing.expectEqualStrings("./vendor", config.include_paths[1]);
}

test "ConfigLoader parseJson error_reporting" {
    var loader = ConfigLoader.init(std.testing.allocator, testIo());
    var config = try loader.parseFromString(
        \\{"error_reporting": 32767}
    );
    defer config.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 32767), config.error_reporting);
}

test "ConfigLoader parseJson empty content" {
    var loader = ConfigLoader.init(std.testing.allocator, testIo());
    var config = try loader.parseFromString("");
    defer config.deinit(std.testing.allocator);
}

test "ConfigLoader parseJson invalid json" {
    var loader = ConfigLoader.init(std.testing.allocator, testIo());
    const result = loader.parseFromString("not valid json");
    try std.testing.expectError(error.InvalidJson, result);
}
