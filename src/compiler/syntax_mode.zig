const std = @import("std");

/// 语法模式枚举
/// 仅支持 PHP 语法
pub const SyntaxMode = enum {
    /// PHP 风格: $var, $obj->prop, $obj->method()
    php,

    /// Parse a syntax mode from a string
    pub fn fromString(str: []const u8) ?SyntaxMode {
        if (std.mem.eql(u8, str, "php")) return .php;
        return null;
    }

    /// Convert the syntax mode to its string representation
    pub fn toString(self: SyntaxMode) []const u8 {
        return switch (self) {
            .php => "php",
        };
    }
};

/// 语法模式配置
pub const SyntaxConfig = struct {
    mode: SyntaxMode = .php,
    error_display_mode: SyntaxMode = .php,

    pub fn init(mode: SyntaxMode) SyntaxConfig {
        return .{
            .mode = mode,
            .error_display_mode = mode,
        };
    }

    pub fn isPhpMode(self: SyntaxConfig) bool {
        return self.mode == .php;
    }
};

test "SyntaxMode.fromString parses valid modes" {
    try std.testing.expectEqual(SyntaxMode.php, SyntaxMode.fromString("php").?);
}

test "SyntaxMode.fromString returns null for invalid modes" {
    try std.testing.expect(SyntaxMode.fromString("invalid") == null);
    try std.testing.expect(SyntaxMode.fromString("") == null);
}

test "SyntaxMode.toString returns correct strings" {
    try std.testing.expectEqualStrings("php", SyntaxMode.php.toString());
}

test "SyntaxConfig default mode is PHP" {
    const config = SyntaxConfig{};
    try std.testing.expectEqual(SyntaxMode.php, config.mode);
    try std.testing.expectEqual(SyntaxMode.php, config.error_display_mode);
}

test "SyntaxConfig.init sets mode and error_display_mode" {
    const php_config = SyntaxConfig.init(.php);
    try std.testing.expectEqual(SyntaxMode.php, php_config.mode);
    try std.testing.expectEqual(SyntaxMode.php, php_config.error_display_mode);
}

test "SyntaxConfig.isPhpMode" {
    const php_config = SyntaxConfig.init(.php);
    try std.testing.expect(php_config.isPhpMode());
}
