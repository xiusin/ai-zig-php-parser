const std = @import("std");
const Token = @import("token.zig").Token;
pub const SyntaxMode = @import("syntax_mode.zig").SyntaxMode;
pub const SyntaxConfig = @import("syntax_mode.zig").SyntaxConfig;
const keyword_lookup = @import("keyword_lookup.zig");

pub const Lexer = struct {
    buffer: [:0]const u8,
    pos: usize = 0,
    state: State = .initial,
    heredoc_label: ?[]const u8 = null,
    interp_nesting_level: u32 = 0,
    syntax_mode: SyntaxMode = .php,
    /// R-2（AOT-CODEGEN-010）：关键字查表忽略大小写。仅 AOT 编译入口（main.zig 单文件/多文件
    /// 编译路径）置 true；解释器/字节码等 VM 路径保持默认 false ⇒ token 流逐字节不变（宪法 §五
    /// 分叉边界）。token 文本始终交原始切片，名位语义不受折形影响。
    case_insensitive_keywords: bool = false,
    /// 插值表达式 {$...} 中遇到嵌套双引号字符串时，保存当前 state 与 nesting level
    /// 以便字符串结束后恢复。
    interp_prev_state: ?State = null,
    interp_prev_nesting: u32 = 0,

    pub const State = enum {
        initial,
        script,
        double_quote,
        heredoc,
        nowdoc,
    };

    pub fn init(buffer: [:0]const u8) Lexer {
        return .{ .buffer = buffer };
    }

    pub fn initWithMode(buffer: [:0]const u8, mode: SyntaxMode) Lexer {
        return .{ .buffer = buffer, .syntax_mode = mode };
    }

    pub fn next(self: *Lexer) Token {
        const in_interp_expr = (self.state == .double_quote or self.state == .heredoc) and self.interp_nesting_level > 0;

        if (self.state == .script or in_interp_expr) {
            self.skipWhitespace();
        }

        if (self.pos >= self.buffer.len) return .{ .tag = .eof, .loc = .{ .start = self.pos, .end = self.pos } };

        const start = self.pos;
        const char = self.buffer[self.pos];

        if (in_interp_expr) {
            if (char == '}') {
                self.interp_nesting_level -= 1;
                self.pos += 1;
                return .{ .tag = .r_brace, .loc = .{ .start = start, .end = self.pos } };
            }
            if (char == '{') {
                self.interp_nesting_level += 1;
            }
            // 嵌套双引号字符串：保存当前 state/nesting，切换到 double_quote 模式
            if (char == '"') {
                self.interp_prev_state = self.state;
                self.interp_prev_nesting = self.interp_nesting_level;
                self.interp_nesting_level = 0;
                // 不设 in_interp_expr，让 lexDoubleQuoteString 正常工作
                self.state = .script; // 临时设为 script 以便 lexDoubleQuoteString 能工作
            }
        } else {
            switch (self.state) {
                .initial => {
                    if (char == '<' and std.mem.startsWith(u8, self.buffer[self.pos..], "<?php")) {
                        self.pos += 5;
                        self.state = .script;
                        return .{ .tag = .t_open_tag, .loc = .{ .start = start, .end = self.pos } };
                    }
                    // 扫描 inline HTML：跳过当前字符（可能是 < 但不是 <?php），
                    // 然后扫描到下一个 < 或文件末尾。
                    // ★修复：原实现不跳过当前 <，导致 < 开头的 HTML 无限返回空 token。
                    self.pos += 1;
                    while (self.pos < self.buffer.len and self.buffer[self.pos] != '<') self.pos += 1;
                    return .{ .tag = .t_inline_html, .loc = .{ .start = start, .end = self.pos } };
                },
                .script => {},
                .double_quote => return self.lexInterpolation(start, '"'),
                .heredoc => return self.lexInterpolation(start, 0),
                .nowdoc => return self.lexNowdoc(start),
            }
        }

        self.pos += 1;
        return switch (char) {
            '(' => .{ .tag = .l_paren, .loc = .{ .start = start, .end = self.pos } },
            ')' => .{ .tag = .r_paren, .loc = .{ .start = start, .end = self.pos } },
            '[' => .{ .tag = .l_bracket, .loc = .{ .start = start, .end = self.pos } },
            ']' => .{ .tag = .r_bracket, .loc = .{ .start = start, .end = self.pos } },
            '{' => .{ .tag = .l_brace, .loc = .{ .start = start, .end = self.pos } },
            '}' => .{ .tag = .r_brace, .loc = .{ .start = start, .end = self.pos } },
            ';' => .{ .tag = .semicolon, .loc = .{ .start = start, .end = self.pos } },
            ',' => .{ .tag = .comma, .loc = .{ .start = start, .end = self.pos } },
            '.' => if (self.match('.')) (if (self.match('.')) .{ .tag = .ellipsis, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .invalid, .loc = .{ .start = start, .end = self.pos } }) else if (self.match('=')) .{ .tag = .dot_equal, .loc = .{ .start = start, .end = self.pos } } else blk: {
                // In Go mode, . followed by identifier is property access (like -> in PHP)
                if (self.syntax_mode == .go and self.pos < self.buffer.len) {
                    const next_char = self.buffer[self.pos];
                    if ((next_char >= 'a' and next_char <= 'z') or
                        (next_char >= 'A' and next_char <= 'Z') or next_char == '_')
                    {
                        break :blk .{ .tag = .arrow, .loc = .{ .start = start, .end = self.pos } };
                    }
                }
                break :blk .{ .tag = .dot, .loc = .{ .start = start, .end = self.pos } };
            },
            '$' => blk: {
                // In Go mode, $ is not allowed for variables
                if (self.syntax_mode == .go) {
                    break :blk .{ .tag = .invalid, .loc = .{ .start = start, .end = self.pos } };
                }
                break :blk self.lexVariable(start);
            },
            '+' => if (self.match('+')) .{ .tag = .plus_plus, .loc = .{ .start = start, .end = self.pos } } else if (self.match('=')) .{ .tag = .plus_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .plus, .loc = .{ .start = start, .end = self.pos } },
            '-' => if (self.match('>')) .{ .tag = .arrow, .loc = .{ .start = start, .end = self.pos } } else if (self.match('-')) .{ .tag = .minus_minus, .loc = .{ .start = start, .end = self.pos } } else if (self.match('=')) .{ .tag = .minus_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .minus, .loc = .{ .start = start, .end = self.pos } },
            '*' => if (self.match('*')) (if (self.match('=')) .{ .tag = .star_star_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .star_star, .loc = .{ .start = start, .end = self.pos } }) else if (self.match('=')) .{ .tag = .asterisk_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .asterisk, .loc = .{ .start = start, .end = self.pos } },
            '/' => if (self.match('=')) .{ .tag = .slash_equal, .loc = .{ .start = start, .end = self.pos } } else if (self.match('/')) self.skipLineComment(start) else if (self.match('*')) self.skipBlockComment(start) else .{ .tag = .slash, .loc = .{ .start = start, .end = self.pos } },
            '%' => if (self.match('=')) .{ .tag = .percent_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .percent, .loc = .{ .start = start, .end = self.pos } },
            '^' => if (self.match('=')) .{ .tag = .caret_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .caret, .loc = .{ .start = start, .end = self.pos } },
            '~' => .{ .tag = .tilde, .loc = .{ .start = start, .end = self.pos } },
            '?' => if (self.match('>')) blk: {
                    self.state = .initial;
                    break :blk .{ .tag = .t_close_tag, .loc = .{ .start = start, .end = self.pos } };
                } else if (self.match('?')) (if (self.match('=')) .{ .tag = .double_question_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .double_question, .loc = .{ .start = start, .end = self.pos } }) else if (self.match('-')) {
                // Check for ?-> (safe arrow in PHP mode)
                if (self.match('>')) {
                    return .{ .tag = .safe_arrow, .loc = .{ .start = start, .end = self.pos } };
                }
                // If not ?->, it's invalid
                return .{ .tag = .invalid, .loc = .{ .start = start, .end = self.pos } };
            } else if (self.match('.')) {
                // ?. (safe dot in Go mode)
                return .{ .tag = .safe_dot, .loc = .{ .start = start, .end = self.pos } };
            } else .{ .tag = .question, .loc = .{ .start = start, .end = self.pos } },
            '=' => if (self.match('>')) .{ .tag = .fat_arrow, .loc = .{ .start = start, .end = self.pos } } else if (self.match('=')) (if (self.match('=')) .{ .tag = .equal_equal_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .equal_equal, .loc = .{ .start = start, .end = self.pos } }) else .{ .tag = .equal, .loc = .{ .start = start, .end = self.pos } },
            '!' => if (self.match('=')) (if (self.match('=')) .{ .tag = .bang_equal_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .bang_equal, .loc = .{ .start = start, .end = self.pos } }) else .{ .tag = .bang, .loc = .{ .start = start, .end = self.pos } },
            '&' => if (self.match('&')) .{ .tag = .double_ampersand, .loc = .{ .start = start, .end = self.pos } } else if (self.match('=')) .{ .tag = .and_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .ampersand, .loc = .{ .start = start, .end = self.pos } },
            '|' => if (self.match('|')) .{ .tag = .double_pipe, .loc = .{ .start = start, .end = self.pos } } else if (self.match('=')) .{ .tag = .or_equal, .loc = .{ .start = start, .end = self.pos } } else if (self.match('>')) .{ .tag = .pipe_greater, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .pipe, .loc = .{ .start = start, .end = self.pos } },
            '<' => if (self.match('<')) {
                if (self.match('<')) return self.lexHeredocStart(start);
                if (self.match('=')) return .{ .tag = .less_less_equal, .loc = .{ .start = start, .end = self.pos } };
                return .{ .tag = .less_less, .loc = .{ .start = start, .end = self.pos } };
            } else if (self.match('=')) {
                // Check for <=> (spaceship) first, then <= (less_equal)
                if (self.match('>')) {
                    return .{ .tag = .spaceship, .loc = .{ .start = start, .end = self.pos } };
                }
                return .{ .tag = .less_equal, .loc = .{ .start = start, .end = self.pos } };
            } else .{ .tag = .less, .loc = .{ .start = start, .end = self.pos } },
            '>' => if (self.match('>')) (if (self.match('=')) .{ .tag = .greater_greater_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .greater_greater, .loc = .{ .start = start, .end = self.pos } }) else if (self.match('=')) .{ .tag = .greater_equal, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .greater, .loc = .{ .start = start, .end = self.pos } },
            '#' => if (self.match('[')) .{ .tag = .t_attribute_start, .loc = .{ .start = start, .end = self.pos } } else self.skipLineComment(start),
            ':' => if (self.match(':')) .{ .tag = .double_colon, .loc = .{ .start = start, .end = self.pos } } else .{ .tag = .colon, .loc = .{ .start = start, .end = self.pos } },
            '0'...'9' => self.lexNumber(start),
            'a'...'z', 'A'...'Z', '_' => self.lexIdentifier(start),
            '\\' => if (self.pos < self.buffer.len and ((self.buffer[self.pos] >= 'a' and self.buffer[self.pos] <= 'z') or (self.buffer[self.pos] >= 'A' and self.buffer[self.pos] <= 'Z') or self.buffer[self.pos] == '_')) self.lexIdentifier(start) else .{ .tag = .invalid, .loc = .{ .start = start, .end = self.pos } },
            '\'' => self.lexSingleQuoteString(start),
            '"' => self.lexDoubleQuoteString(start),
            '`' => self.lexBacktickString(start),
            '@' => .{ .tag = .at_sign, .loc = .{ .start = start, .end = self.pos } },
            else => .{ .tag = .invalid, .loc = .{ .start = start, .end = self.pos } },
        };
    }

    fn lexInterpolation(self: *Lexer, start: usize, end_char: u8) Token {
        if (end_char != 0 and self.buffer[self.pos] == end_char) {
            self.pos += 1;
            // 如果是从插值表达式嵌套进入的双引号字符串，恢复之前的 state
            if (self.interp_prev_state) |prev| {
                self.state = prev;
                self.interp_nesting_level = self.interp_prev_nesting;
                self.interp_prev_state = null;
                return .{ .tag = .t_double_quote, .loc = .{ .start = start, .end = self.pos } };
            }
            self.state = .script;
            return .{ .tag = .t_double_quote, .loc = .{ .start = start, .end = self.pos } };
        }

        if (self.heredoc_label) |label| {
            // PHP 7.3+: closing label may be indented; skip leading whitespace
            const saved = self.pos;
            while (self.pos < self.buffer.len and (self.buffer[self.pos] == ' ' or self.buffer[self.pos] == '\t')) self.pos += 1;
            if (std.mem.startsWith(u8, self.buffer[self.pos..], label)) {
                self.pos += label.len;
                self.state = .script;
                self.heredoc_label = null;
                return .{ .tag = .t_heredoc_end, .loc = .{ .start = start, .end = self.pos } };
            }
            self.pos = saved;
        }

        if (self.buffer[self.pos] == '$') {
            if (self.pos + 1 < self.buffer.len) {
                if (self.buffer[self.pos + 1] == '{') {
                    self.pos += 2;
                    self.interp_nesting_level += 1;
                    return .{ .tag = .t_dollar_open_curly_brace, .loc = .{ .start = start, .end = self.pos } };
                }
                if (std.ascii.isAlphabetic(self.buffer[self.pos + 1]) or self.buffer[self.pos + 1] == '_') {
                    return self.lexVariableInInterpolation(start);
                }
                // $$ or $<non-var-char>: treat $ as literal text
                self.pos += 1;
                // fall through to text scanning below
            }
        }

        if (self.buffer[self.pos] == '{' and self.pos + 1 < self.buffer.len and self.buffer[self.pos + 1] == '$') {
            self.pos += 1;
            self.interp_nesting_level += 1;
            return .{ .tag = .t_curly_open, .loc = .{ .start = start, .end = self.pos } };
        }

        var at_heredoc_label = false;
        while (self.pos < self.buffer.len) {
            const c = self.buffer[self.pos];
            if (c == end_char and end_char != 0) break;
            // 处理转义字符：跳过 \$ 等转义序列
            if (c == '\\' and self.pos + 1 < self.buffer.len) {
                self.pos += 2; // 跳过反斜杠和下一个字符
                continue;
            }
            if (c == '$' or (c == '{' and self.pos + 1 < self.buffer.len and self.buffer[self.pos + 1] == '$')) break;
            if (self.heredoc_label) |label| {
                // PHP 7.3+: check for indented closing label at line start
                if (c == '\n') {
                    const next_pos = self.pos + 1;
                    if (next_pos < self.buffer.len) {
                        var indent_end = next_pos;
                        while (indent_end < self.buffer.len and (self.buffer[indent_end] == ' ' or self.buffer[indent_end] == '\t')) indent_end += 1;
                        if (std.mem.startsWith(u8, self.buffer[indent_end..], label)) {
                            at_heredoc_label = true;
                            break;
                        }
                    }
                }
                if (std.mem.startsWith(u8, self.buffer[self.pos..], label)) {
                    at_heredoc_label = true;
                    break;
                }
            }
            self.pos += 1;
        }
        // PHP strips the newline before heredoc closing label (only when we're actually at the label)
        var end_pos = self.pos;
        if (at_heredoc_label and end_pos > start) {
            if (self.buffer[end_pos - 1] == '\n') {
                end_pos -= 1;
                if (end_pos > start and self.buffer[end_pos - 1] == '\r') {
                    end_pos -= 1;
                }
            }
        }
        return .{ .tag = .t_encapsed_and_whitespace, .loc = .{ .start = start, .end = end_pos } };
    }

    fn lexNowdoc(self: *Lexer, start: usize) Token {
        if (self.heredoc_label) |label| {
            // Check if we're at the ending label (must be at start of line, optionally indented)
            if (self.isAtLineStart(start)) {
                const saved = self.pos;
                while (self.pos < self.buffer.len and (self.buffer[self.pos] == ' ' or self.buffer[self.pos] == '\t')) self.pos += 1;
                if (std.mem.startsWith(u8, self.buffer[self.pos..], label)) {
                    self.pos += label.len;
                    self.state = .script;
                    self.heredoc_label = null;
                    return .{ .tag = .t_heredoc_end, .loc = .{ .start = start, .end = self.pos } };
                }
                self.pos = saved;
            }
        }
        var at_nowdoc_label = false;
        while (self.pos < self.buffer.len) {
            if (self.heredoc_label) |label| {
                // Check for label at start of new line (optionally indented)
                if (self.buffer[self.pos] == '\n') {
                    const next_pos = self.pos + 1;
                    if (next_pos < self.buffer.len) {
                        var indent_end = next_pos;
                        while (indent_end < self.buffer.len and (self.buffer[indent_end] == ' ' or self.buffer[indent_end] == '\t')) indent_end += 1;
                        if (std.mem.startsWith(u8, self.buffer[indent_end..], label)) {
                            at_nowdoc_label = true;
                            // Advance past the newline so next call starts at the label
                            self.pos += 1;
                            break;
                        }
                    }
                }
            }
            self.pos += 1;
        }
        // PHP strips the newline before nowdoc closing label
        // Content excludes the trailing newline
        var end_pos = if (at_nowdoc_label) self.pos - 1 else self.pos;
        // Also strip any preceding \r
        if (end_pos > start and self.buffer[end_pos - 1] == '\r') {
            end_pos -= 1;
        }
        return .{ .tag = .t_encapsed_and_whitespace, .loc = .{ .start = start, .end = end_pos } };
    }

    fn isAtLineStart(self: *Lexer, pos: usize) bool {
        if (pos == 0) return true;
        const prev_char = self.buffer[pos - 1];
        return prev_char == '\n' or prev_char == '\r';
    }

    fn lexHeredocStart(self: *Lexer, start: usize) Token {
        self.skipWhitespace();
        var is_nowdoc = false;
        var is_quoted_heredoc = false;

        // Check for nowdoc (single quotes) or quoted heredoc (double quotes)
        if (self.match('\'')) {
            is_nowdoc = true;
        } else if (self.match('"')) {
            is_quoted_heredoc = true;
        }

        const label_start = self.pos;
        while (self.pos < self.buffer.len and (std.ascii.isAlphanumeric(self.buffer[self.pos]) or self.buffer[self.pos] == '_')) self.pos += 1;
        const label = self.buffer[label_start..self.pos];

        // Skip closing quote if present
        if (is_nowdoc) _ = self.match('\'');
        if (is_quoted_heredoc) _ = self.match('"');

        // Skip newline after label
        if (self.pos < self.buffer.len and self.buffer[self.pos] == '\r') self.pos += 1;
        if (self.pos < self.buffer.len and self.buffer[self.pos] == '\n') self.pos += 1;

        self.heredoc_label = label;
        self.state = if (is_nowdoc) .nowdoc else .heredoc;
        return .{ .tag = if (is_nowdoc) .t_nowdoc_start else .t_heredoc_start, .loc = .{ .start = start, .end = self.pos } };
    }

    fn match(self: *Lexer, expected: u8) bool {
        if (self.pos < self.buffer.len and self.buffer[self.pos] == expected) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn skipWhitespace(self: *Lexer) void {
        while (self.pos < self.buffer.len) {
            if (self.pos + 16 <= self.buffer.len) {
                const vector: @Vector(16, u8) = self.buffer[self.pos..][0..16].*;
                const mask = (vector == @as(@Vector(16, u8), @splat(' '))) | (vector == @as(@Vector(16, u8), @splat('\t'))) | (vector == @as(@Vector(16, u8), @splat('\n'))) | (vector == @as(@Vector(16, u8), @splat('\r')));
                const bitmask: u16 = @bitCast(mask);
                if (bitmask == 0xFFFF) {
                    self.pos += 16;
                    continue;
                }
                const first_non_ws = @ctz(~bitmask);
                self.pos += first_non_ws;
                break;
            }
            switch (self.buffer[self.pos]) {
                ' ', '\t', '\r', '\n' => self.pos += 1,
                else => break,
            }
        }
    }

    fn skipLineComment(self: *Lexer, start: usize) Token {
        _ = start;
        while (self.pos < self.buffer.len and self.buffer[self.pos] != '\n') self.pos += 1;
        return self.next();
    }

    fn skipBlockComment(self: *Lexer, start: usize) Token {
        _ = start;
        while (self.pos < self.buffer.len) {
            if (self.buffer[self.pos] == '*' and self.pos + 1 < self.buffer.len and self.buffer[self.pos + 1] == '/') {
                self.pos += 2;
                break;
            }
            self.pos += 1;
        }
        return self.next();
    }

    fn lexVariable(self: *Lexer, start: usize) Token {
        if (self.pos < self.buffer.len and self.buffer[self.pos] == '{') {
            self.pos += 1;
            return .{ .tag = .t_dollar_open_curly_brace, .loc = .{ .start = start, .end = self.pos } };
        }
        if (self.buffer[self.pos] == '$') self.pos += 1;
        while (self.pos < self.buffer.len and (std.ascii.isAlphanumeric(self.buffer[self.pos]) or self.buffer[self.pos] == '_')) self.pos += 1;
        return .{ .tag = .t_variable, .loc = .{ .start = start, .end = self.pos } };
    }

    fn lexVariableInInterpolation(self: *Lexer, start: usize) Token {
        // 在字符串插值中识别变量，支持 $var->prop 和 $var[key]
        if (self.buffer[self.pos] == '$') self.pos += 1;

        // 识别变量名
        while (self.pos < self.buffer.len and (std.ascii.isAlphanumeric(self.buffer[self.pos]) or self.buffer[self.pos] == '_')) {
            self.pos += 1;
        }

        // 检查是否有 -> 属性访问
        if (self.pos + 1 < self.buffer.len and self.buffer[self.pos] == '-' and self.buffer[self.pos + 1] == '>') {
            self.pos += 2; // skip ->

            // 识别属性名
            while (self.pos < self.buffer.len and (std.ascii.isAlphanumeric(self.buffer[self.pos]) or self.buffer[self.pos] == '_')) {
                self.pos += 1;
            }
        }

        // 支持 $var[key] 语法：将 [key] 包含在 token 中
        // 仅支持单层数组访问，不支持 $var[a][b] 嵌套（PHP 要求用 {$var[a][b]} 复杂语法）
        if (self.pos < self.buffer.len and self.buffer[self.pos] == '[') {
            self.pos += 1; // skip [
            // 读取 key 内容直到 ]
            while (self.pos < self.buffer.len and self.buffer[self.pos] != ']') {
                // 处理转义字符
                if (self.buffer[self.pos] == '\\') {
                    self.pos += 1;
                    if (self.pos < self.buffer.len) self.pos += 1;
                } else {
                    self.pos += 1;
                }
            }
            if (self.pos < self.buffer.len and self.buffer[self.pos] == ']') {
                self.pos += 1; // skip ]
            }
        }

        return .{ .tag = .t_variable, .loc = .{ .start = start, .end = self.pos } };
    }

    fn lexIdentifier(self: *Lexer, start: usize) Token {
        while (self.pos < self.buffer.len and (std.ascii.isAlphanumeric(self.buffer[self.pos]) or self.buffer[self.pos] == '_' or self.buffer[self.pos] == '\\')) self.pos += 1;
        const text = self.buffer[start..self.pos];

        // R-2：旗标开启（仅 AOT 编译）⇒ 大小写不敏感查表，覆盖原敏感路径的全部命中
        //（小写关键字与魔术常量、及其任意大小写变体）。
        if (self.case_insensitive_keywords) {
            if (keyword_lookup.lookupIgnoreCase(text)) |tag| {
                return .{ .tag = tag, .loc = .{ .start = start, .end = self.pos } };
            }
        } else {
            // 使用高性能关键词查找（完美哈希表，O(1)复杂度）
            // 短关键词（2-5字符）使用超快速路径，长关键词使用哈希表
            if (text.len <= 5) {
                if (keyword_lookup.lookupFast(text)) |tag| {
                    return .{ .tag = tag, .loc = .{ .start = start, .end = self.pos } };
                }
            } else if (text.len <= keyword_lookup.max_key_len) {
                // R-4：上限按表内最长键计算（原硬编码 15；表内最长键 13 ⇒ 判定行为等价）
                if (keyword_lookup.lookup(text)) |tag| {
                    return .{ .tag = tag, .loc = .{ .start = start, .end = self.pos } };
                }
            }
        }

        // 非关键词：Go模式返回t_go_identifier，PHP模式返回t_string
        const tag: Token.Tag = if (self.syntax_mode == .go) .t_go_identifier else .t_string;
        return .{ .tag = tag, .loc = .{ .start = start, .end = self.pos } };
    }

    fn lexNumber(self: *Lexer, start: usize) Token {
        var has_dot = false;
        var has_exp = false;

        // Handle different number formats (self.pos is already at start+1 due to pos+=1 in next())
        if (self.buffer[start] == '0' and self.pos < self.buffer.len) {
            const next_char = self.buffer[self.pos];
            if (next_char == 'x' or next_char == 'X') {
                // Hexadecimal
                self.pos += 1;
                while (self.pos < self.buffer.len and (std.ascii.isHex(self.buffer[self.pos]) or self.buffer[self.pos] == '_')) {
                    self.pos += 1;
                }
                return .{ .tag = .t_lnumber, .loc = .{ .start = start, .end = self.pos } };
            } else if (next_char == 'b' or next_char == 'B') {
                // Binary
                self.pos += 1;
                while (self.pos < self.buffer.len and (self.buffer[self.pos] == '0' or self.buffer[self.pos] == '1' or self.buffer[self.pos] == '_')) {
                    self.pos += 1;
                }
                return .{ .tag = .t_lnumber, .loc = .{ .start = start, .end = self.pos } };
            } else if (next_char == 'o' or next_char == 'O') {
                // Octal (PHP 8.1+)
                self.pos += 1;
                while (self.pos < self.buffer.len and (self.buffer[self.pos] >= '0' and self.buffer[self.pos] <= '7' or self.buffer[self.pos] == '_')) {
                    self.pos += 1;
                }
                return .{ .tag = .t_lnumber, .loc = .{ .start = start, .end = self.pos } };
            }
        }

        // Decimal number
        while (self.pos < self.buffer.len and (std.ascii.isDigit(self.buffer[self.pos]) or self.buffer[self.pos] == '_')) {
            self.pos += 1;
        }

        // Check for decimal point
        if (self.pos < self.buffer.len and self.buffer[self.pos] == '.' and
            self.pos + 1 < self.buffer.len and std.ascii.isDigit(self.buffer[self.pos + 1]))
        {
            has_dot = true;
            self.pos += 1;
            while (self.pos < self.buffer.len and (std.ascii.isDigit(self.buffer[self.pos]) or self.buffer[self.pos] == '_')) {
                self.pos += 1;
            }
        }

        // Check for scientific notation
        if (self.pos < self.buffer.len and (self.buffer[self.pos] == 'e' or self.buffer[self.pos] == 'E')) {
            has_exp = true;
            self.pos += 1;
            if (self.pos < self.buffer.len and (self.buffer[self.pos] == '+' or self.buffer[self.pos] == '-')) {
                self.pos += 1;
            }
            while (self.pos < self.buffer.len and (std.ascii.isDigit(self.buffer[self.pos]) or self.buffer[self.pos] == '_')) {
                self.pos += 1;
            }
        }

        return .{ .tag = if (has_dot or has_exp) .t_dnumber else .t_lnumber, .loc = .{ .start = start, .end = self.pos } };
    }

    fn lexSingleQuoteString(self: *Lexer, start: usize) Token {
        while (self.pos < self.buffer.len and self.buffer[self.pos] != '\'') {
            if (self.buffer[self.pos] == '\\') self.pos += 1;
            self.pos += 1;
        }
        if (self.pos < self.buffer.len) self.pos += 1;
        return .{ .tag = .t_constant_encapsed_string, .loc = .{ .start = start, .end = self.pos } };
    }

    fn lexDoubleQuoteString(self: *Lexer, start: usize) Token {
        // Check if this is a simple string without interpolation
        var pos = self.pos;
        var has_interpolation = false;

        while (pos < self.buffer.len and self.buffer[pos] != '"') {
            if (self.buffer[pos] == '\\') {
                pos += 2; // Skip escaped character (including \$)
                continue;
            } else if (self.buffer[pos] == '$') {
                // Check if this is variable interpolation
                if (pos + 1 < self.buffer.len and
                    (std.ascii.isAlphabetic(self.buffer[pos + 1]) or self.buffer[pos + 1] == '_' or self.buffer[pos + 1] == '{'))
                {
                    has_interpolation = true;
                    break;
                }
            } else if (self.buffer[pos] == '{' and pos + 1 < self.buffer.len and self.buffer[pos + 1] == '$') {
                has_interpolation = true;
                break;
            }
            pos += 1;
        }

        if (has_interpolation) {
            // Handle interpolated string - set state and return appropriate token
            self.state = .double_quote;
            return .{ .tag = .t_double_quote, .loc = .{ .start = start, .end = self.pos } };
        } else {
            // Simple string without interpolation - consume the whole string
            while (self.pos < self.buffer.len and self.buffer[self.pos] != '"') {
                if (self.buffer[self.pos] == '\\') self.pos += 1; // Skip escaped character
                self.pos += 1;
            }
            if (self.pos < self.buffer.len) self.pos += 1; // Consume closing quote
            return .{ .tag = .t_constant_encapsed_string, .loc = .{ .start = start, .end = self.pos } };
        }
    }

    fn lexString(self: *Lexer, start: usize) Token {
        while (self.pos < self.buffer.len and self.buffer[self.pos] != '"') self.pos += 1;
        if (self.pos < self.buffer.len) self.pos += 1;
        return .{ .tag = .t_constant_encapsed_string, .loc = .{ .start = start, .end = self.pos } };
    }

    /// 解析反引号原始字符串（类似Go的``多行字符串）
    /// 不进行任何转义处理，保留原始内容
    fn lexBacktickString(self: *Lexer, start: usize) Token {
        while (self.pos < self.buffer.len and self.buffer[self.pos] != '`') {
            self.pos += 1;
        }
        if (self.pos < self.buffer.len) self.pos += 1;
        return .{ .tag = .t_backtick_string, .loc = .{ .start = start, .end = self.pos } };
    }
};
