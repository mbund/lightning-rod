//! SignBlockEntity's data as clients are sent it, getUpdateTag: each side's four lines, its colour
//! and whether it glows, then whether the sign is waxed. Lines are components kept as their NBT,
//! so imported styles and click events stay as they were. Filtered messages are never kept, as
//! no text filter runs.

const std = @import("std");
const nbt = @import("nbt");
const custom_data = @import("vanilla_content").custom_data;

const assert = std.debug.assert;

/// What a player types on a line: readUtf(384).
pub const typed_max = 384;
/// The most a line takes as an element of a list of compounds, wrapped if it is no compound: at
/// most what a line a player can type takes as a string, three bytes a character, and the
/// compound that wraps it in a list of mixed elements. Imported lines larger than that are made
/// plain.
pub const line_max = (2 + typed_max * 3) + (1 + 2 + 1);
/// A side of a sign in its tag: its four messages, colour and glow, then its end. Filtered
/// messages are never kept, as no text filter runs.
const side_max = (3 + 8 + 1 + 4 + 4 * line_max) + (3 + 5 + 2 + "light_gray".len) + (3 + 16 + 1) + 1;
/// The most SignBlockEntity.getUpdateTag takes: the root, both sides, whether it is waxed, the end.
pub const data_max = 1 + (3 + "front_text".len + side_max) + (3 + "back_text".len + side_max) + (3 + 8 + 1) + 1;
const wrapper_bytes = 1 + 2 + 1;
/// The frames skipping a tag in a sign takes, one for each level it nests: each level takes two
/// bytes at the least.
pub const frames_max = data_max / 2;
pub const Frame = nbt.Frame;

pub const Color = enum(u4) { white, orange, magenta, light_blue, yellow, lime, pink, gray, light_gray, cyan, purple, blue, brown, green, red, black };

/// An entry of a compound's payload.
const Entry = struct { tag: nbt.Tag, name: []const u8, payload: []const u8 };

/// The entries of a compound's payload, in order.
const Entries = struct {
    bytes: []const u8,
    frames: []nbt.Frame,
    at: usize = 0,

    fn next(self: *Entries) !?Entry {
        if (self.at >= self.bytes.len) return error.Corrupt;
        const tag = try nbt.Tag.fromByte(self.bytes[self.at]);
        if (tag == .end) {
            self.at += 1;
            return null;
        }
        if (self.at + 3 > self.bytes.len) return error.Corrupt;
        const name_end = self.at + 3 + std.mem.readInt(u16, self.bytes[self.at + 1 ..][0..2], .big);
        if (name_end > self.bytes.len) return error.Corrupt;
        const rest = try nbt.skip_named(self.bytes[self.at..], self.frames);
        const end = self.bytes.len - rest.len;
        defer self.at = end;
        return .{ .tag = tag, .name = self.bytes[self.at + 3 .. name_end], .payload = self.bytes[name_end..end] };
    }
};

/// A compound payload's entry with a name.
fn entry(payload: []const u8, name: []const u8, frames: []nbt.Frame) !?Entry {
    var entries = Entries{ .bytes = payload, .frames = frames };
    while (try entries.next()) |found| if (std.mem.eql(u8, found.name, name)) return found;
    return null;
}

fn stringOf(value: Entry) ?[]const u8 {
    return if (value.tag == .string and value.payload.len >= 2) value.payload[2..] else null;
}

pub const Line = struct {
    tag: nbt.Tag,
    /// The component's payload as NBT holds it: a string's with its length, a compound's with
    /// its end.
    payload: []const u8,
    /// Whether its contents are PlainTextContents: a string, or a compound of type text, which a
    /// compound with a text and no type is.
    plain: bool,
    /// Whether Component.getString would not be empty. Contents that are not plain text count
    /// as something, which a translation to nothing is not.
    shows: bool,
    /// Whether its style runs a command when clicked: ClickEvent.Action.RUN_COMMAND.
    command: bool,
    /// A compound whose one entry is named "" reads as the wrapper of a list of mixed elements,
    /// so it is wrapped itself.
    wrapped: bool,

    pub const empty: Line = .{ .tag = .string, .payload = &.{ 0, 0 }, .plain = true, .shows = false, .command = false, .wrapped = false };

    /// A component's NBT, and what is known of it.
    pub fn analyze(tag: nbt.Tag, payload: []const u8, frames: []nbt.Frame) !Line {
        var line: Line = .{ .tag = tag, .payload = payload, .plain = tag == .string, .shows = false, .command = false, .wrapped = false };
        switch (tag) {
            .string => {
                if (payload.len < 2 or payload.len != 2 + @as(usize, std.mem.readInt(u16, payload[0..2], .big))) return error.Corrupt;
                line.shows = payload.len > 2;
                return line;
            },
            .compound => {},
            // A list is a component and its siblings, which this takes as no plain text.
            .list => {
                line.plain = false;
                line.shows = true;
                return line;
            },
            else => return error.UnsupportedSignLine,
        }
        line.plain = if (try entry(payload, "type", frames)) |kind| std.mem.eql(u8, stringOf(kind) orelse @as([]const u8, ""), "text") else try entry(payload, "text", frames) != null;
        if (!line.plain) {
            line.shows = true;
        } else if (try entry(payload, "text", frames)) |text| {
            line.shows = (stringOf(text) orelse @as([]const u8, "")).len != 0;
        }
        // Siblings each have text of their own, or contents that are not plain.
        if (!line.shows) if (try entry(payload, "extra", frames)) |extra| {
            line.shows = extra.tag == .list and extra.payload.len >= 5 and std.mem.readInt(i32, extra.payload[1..5], .big) > 0;
        };
        if (try entry(payload, "click_event", frames)) |click| if (click.tag == .compound) {
            if (try entry(click.payload, "action", frames)) |action| line.command = std.mem.eql(u8, stringOf(action) orelse @as([]const u8, ""), "run_command");
        };
        var entries = Entries{ .bytes = payload, .frames = frames };
        if (try entries.next()) |first| line.wrapped = first.name.len == 0 and try entries.next() == null;
        return line;
    }

    /// The command its style runs when clicked, as ClickEvent.RunCommand holds it: null where it
    /// runs none, or the command is no UTF-8 a command reads.
    pub fn clickCommand(self: Line, frames: []nbt.Frame) !?[]const u8 {
        if (!self.command) return null;
        const click = (try entry(self.payload, "click_event", frames)).?;
        const command = stringOf(try entry(click.payload, "command", frames) orelse return null) orelse return null;
        return if (std.unicode.utf8ValidateSlice(command)) command else null;
    }

    /// The bytes it takes in a list of compounds.
    pub fn elementBytes(self: Line) usize {
        return self.payload.len + @as(usize, if (self.tag == .compound and !self.wrapped) 0 else wrapper_bytes);
    }
};

pub const Side = struct {
    lines: [4]Line = @splat(Line.empty),
    color: Color = .black,
    glowing: bool = false,

    /// SignText.hasMessage: some line shows something.
    pub fn hasMessage(self: *const Side) bool {
        for (self.lines) |line| if (line.shows) return true;
        return false;
    }

    /// SignBlock.hasEditableText: every line plain text, so the editor shows what it holds.
    pub fn editable(self: *const Side) bool {
        for (self.lines) |line| if (!line.plain) return false;
        return true;
    }

    /// SignText.hasAnyClickCommands.
    pub fn runsCommands(self: *const Side) bool {
        for (self.lines) |line| if (line.command) return true;
        return false;
    }

    /// SignText.DIRECT_CODEC: four messages, then colour and glow leniently. Null where the
    /// messages cannot be read, which loadAdditional makes a blank side.
    fn decode(payload: []const u8, frames: []nbt.Frame) !?Side {
        var side: Side = .{};
        var found = false;
        var entries = Entries{ .bytes = payload, .frames = frames };
        while (try entries.next()) |value| {
            if (std.mem.eql(u8, value.name, "messages")) {
                side.lines = try decodeLines(value.tag, value.payload, frames) orelse return null;
                found = true;
            } else if (std.mem.eql(u8, value.name, "color")) {
                side.color = std.meta.stringToEnum(Color, stringOf(value) orelse continue) orelse .black;
            } else if (std.mem.eql(u8, value.name, "has_glowing_text")) {
                side.glowing = numeric(value.tag, value.payload) orelse false;
            }
        }
        return if (found) side else null;
    }

    fn decodeLines(tag: nbt.Tag, payload: []const u8, frames: []nbt.Frame) !?[4]Line {
        if (tag != .list or payload.len < 5) return null;
        const element = nbt.Tag.fromByte(payload[0]) catch return null;
        if (std.mem.readInt(i32, payload[1..5], .big) != 4) return null;
        var lines: [4]Line = undefined;
        var at: usize = 5;
        for (&lines) |*line| {
            switch (element) {
                .string => {
                    if (at + 2 > payload.len) return null;
                    const end = at + 2 + @as(usize, std.mem.readInt(u16, payload[at..][0..2], .big));
                    if (end > payload.len) return null;
                    line.* = try Line.analyze(.string, payload[at..end], frames);
                    at = end;
                },
                .compound => {
                    var entries = Entries{ .bytes = payload[at..], .frames = frames };
                    while (try entries.next()) |_| {}
                    const end = at + entries.at;
                    line.* = Line.analyze(.compound, payload[at..end], frames) catch |err| switch (err) {
                        error.UnsupportedSignLine => return null,
                        else => return err,
                    };
                    // ListTag wraps what is no compound in a compound of one entry named "".
                    if (line.wrapped) {
                        var inner = Entries{ .bytes = line.payload, .frames = frames };
                        const wrapped = (try inner.next()).?;
                        line.* = Line.analyze(wrapped.tag, wrapped.payload, frames) catch |err| switch (err) {
                            error.UnsupportedSignLine => return null,
                            else => return err,
                        };
                    }
                    at = end;
                },
                else => return null,
            }
        }
        return if (at == payload.len) lines else null;
    }

    fn encode(self: *const Side, writer: *std.Io.Writer, name: []const u8) !void {
        try tagName(writer, .compound, name);
        try tagName(writer, .list, "messages");
        const strings = for (self.lines) |line| {
            if (line.tag != .string) break false;
        } else true;
        try writer.writeByte(@backingInt(if (strings) nbt.Tag.string else nbt.Tag.compound));
        try writer.writeInt(i32, 4, .big);
        for (self.lines) |line| {
            assert(line.elementBytes() <= line_max);
            if (strings or (line.tag == .compound and !line.wrapped)) {
                try writer.writeAll(line.payload);
                continue;
            }
            try writer.writeByte(@backingInt(line.tag));
            try writer.writeInt(u16, 0, .big);
            try writer.writeAll(line.payload);
            try writer.writeByte(0);
        }
        try tagName(writer, .string, "color");
        try writer.writeInt(u16, @intCast(@tagName(self.color).len), .big);
        try writer.writeAll(@tagName(self.color));
        try tagName(writer, .byte, "has_glowing_text");
        try writer.writeByte(@intFromBool(self.glowing));
        try writer.writeByte(0);
    }
};

/// Codec.BOOL from NBT: any number, true when it is not zero.
fn numeric(tag: nbt.Tag, payload: []const u8) ?bool {
    const size = tag.scalar_payload_size() orelse return null;
    if (payload.len != size) return null;
    for (payload) |byte| if (byte != 0) return true;
    return false;
}

fn tagName(writer: *std.Io.Writer, tag: nbt.Tag, name: []const u8) !void {
    try writer.writeByte(@backingInt(tag));
    try writer.writeInt(u16, @intCast(name.len), .big);
    try writer.writeAll(name);
}

pub const Sign = struct {
    front: Side = .{},
    back: Side = .{},
    waxed: bool = false,

    pub fn side(self: *Sign, front: bool) *Side {
        return if (front) &self.front else &self.back;
    }

    /// SignBlockEntity.loadAdditional from an update tag: a side that cannot be read is blank,
    /// and a line too large for the bound makes its side so. Lines borrow the bytes.
    pub fn decode(bytes: []const u8, frames: []nbt.Frame) !Sign {
        if (bytes.len < 2 or bytes[0] != @backingInt(nbt.Tag.compound)) return error.Corrupt;
        return decodeCompound(bytes[1..], frames);
    }

    /// The same from a compound's payload, a saved block entity's.
    pub fn decodeCompound(payload: []const u8, frames: []nbt.Frame) !Sign {
        var sign: Sign = .{};
        var entries = Entries{ .bytes = payload, .frames = frames };
        while (try entries.next()) |value| {
            if (std.mem.eql(u8, value.name, "front_text") and value.tag == .compound) {
                sign.front = try Side.decode(value.payload, frames) orelse .{};
            } else if (std.mem.eql(u8, value.name, "back_text") and value.tag == .compound) {
                sign.back = try Side.decode(value.payload, frames) orelse .{};
            } else if (std.mem.eql(u8, value.name, "is_waxed")) {
                sign.waxed = numeric(value.tag, value.payload) orelse false;
            }
        }
        return sign;
    }

    /// Whether it holds what a sign never written does, which needs no record.
    pub fn blank(self: *const Sign) bool {
        if (self.waxed) return false;
        for ([_]*const Side{ &self.front, &self.back }) |each| {
            if (each.color != .black or each.glowing) return false;
            for (each.lines) |line| if (line.tag != .string or line.payload.len != 2) return false;
        }
        return true;
    }

    /// Whether every line fits its bound, so that it can be kept.
    pub fn bounded(self: *const Sign) bool {
        for ([_]*const Side{ &self.front, &self.back }) |each| for (each.lines) |line| if (line.elementBytes() > line_max) return false;
        return true;
    }

    pub fn encode(self: *const Sign, output: *[data_max]u8) ![]const u8 {
        assert(self.bounded());
        var writer: std.Io.Writer = .fixed(output);
        try writer.writeByte(@backingInt(nbt.Tag.compound));
        try self.front.encode(&writer, "front_text");
        try self.back.encode(&writer, "back_text");
        try tagName(&writer, .byte, "is_waxed");
        try writer.writeByte(@intFromBool(self.waxed));
        try writer.writeByte(0);
        return writer.buffered();
    }
};

/// ChatFormatting.stripFormatting: a section sign and the code after it go, case aside.
pub fn stripFormatting(text: []const u8, output: []u8) []const u8 {
    assert(output.len >= text.len);
    var length: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        if (at + 2 < text.len and text[at] == 0xc2 and text[at + 1] == 0xa7) {
            const code = std.ascii.toLower(text[at + 2]);
            if (std.ascii.isDigit(code) or (code >= 'a' and code <= 'f') or (code >= 'k' and code <= 'o') or code == 'r') {
                at += 3;
                continue;
            }
        }
        output[length] = text[at];
        length += 1;
        at += 1;
    }
    return output[0..length];
}

/// readUtf(384): valid UTF-8 of at most 384 UTF-16 units.
pub fn typed(text: []const u8) bool {
    if (text.len > typed_max * 3 or !std.unicode.utf8ValidateSlice(text)) return false;
    var units: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (view.nextCodepoint()) |point| units += if (point >= 0x10000) 2 else 1;
    return units <= typed_max;
}

/// The style keys a component's compound carries, Style.Serializer's fields.
const style_keys = [_][]const u8{ "color", "shadow_color", "bold", "italic", "underlined", "strikethrough", "obfuscated", "click_event", "hover_event", "insertion", "font" };

/// Component.literal(text).setStyle(the old line's style), written into output in NBT's modified UTF-8: a string where
/// the style is empty, and made plain where the style would take it past a line's bound.
pub fn literal(old: Line, text: []const u8, output: *[line_max]u8, frames: []nbt.Frame) !Line {
    assert(typed(text));
    if (old.tag == .compound) styled: {
        var writer: std.Io.Writer = .fixed(output);
        tagName(&writer, .string, "text") catch break :styled;
        custom_data.writeString(&writer, text) catch break :styled;
        var kept = false;
        var entries = Entries{ .bytes = old.payload, .frames = frames };
        while (try entries.next()) |value| {
            const style = for (style_keys) |key| {
                if (std.mem.eql(u8, value.name, key)) break true;
            } else false;
            if (!style) continue;
            tagName(&writer, value.tag, value.name) catch break :styled;
            writer.writeAll(value.payload) catch break :styled;
            kept = true;
        }
        writer.writeByte(0) catch break :styled;
        if (!kept) break :styled;
        const line = try Line.analyze(.compound, writer.buffered(), frames);
        if (line.elementBytes() <= line_max) return line;
    }
    var writer: std.Io.Writer = .fixed(output);
    // Modified UTF-8 takes at most three bytes for each unit a line may hold.
    custom_data.writeString(&writer, text) catch unreachable;
    return Line.analyze(.string, writer.buffered(), frames);
}

test "a sign's tag is what vanilla sends, and reads back as it was" {
    const frames = try std.testing.allocator.alloc(nbt.Frame, frames_max);
    defer std.testing.allocator.free(frames);
    var sign: Sign = .{};
    sign.front.lines[0] = try Line.analyze(.string, "\x00\x05hello", frames);
    sign.back.color = .light_gray;
    sign.back.glowing = true;
    sign.waxed = true;
    var bytes: [data_max]u8 = undefined;
    const tag = try sign.encode(&bytes);
    const side_tag = struct {
        fn of(comptime name: []const u8, comptime lines: []const u8, comptime color: []const u8, comptime glowing: u8) []const u8 {
            return .{ 10, 0, name.len } ++ name ++ .{ 9, 0, 8 } ++ "messages" ++ .{ 8, 0, 0, 0, 4 } ++ lines ++ .{ 8, 0, 5 } ++ "color" ++ .{ 0, color.len } ++ color ++ .{ 1, 0, 16 } ++ "has_glowing_text" ++ .{ glowing, 0 };
        }
    }.of;
    const expected = comptime .{10} ++ side_tag("front_text", "\x00\x05hello" ++ repeat("\x00\x00", 3), "black", 0) ++ side_tag("back_text", repeat("\x00\x00", 4), "light_gray", 1) ++ .{ 1, 0, 8 } ++ "is_waxed" ++ .{ 1, 0 };
    try std.testing.expectEqualSlices(u8, expected, tag);
    const read = try Sign.decode(tag, frames);
    try std.testing.expectEqualSlices(u8, sign.front.lines[0].payload, read.front.lines[0].payload);
    try std.testing.expectEqual(Color.light_gray, read.back.color);
    try std.testing.expect(read.back.glowing and read.waxed and !read.front.glowing);
    try std.testing.expect(read.front.hasMessage() and !read.back.hasMessage());
}

test "styled lines keep their style when edited, go in a list of compounds, and run commands when clicked" {
    const frames = try std.testing.allocator.alloc(nbt.Frame, frames_max);
    defer std.testing.allocator.free(frames);
    // {text:"go",color:"red",click_event:{action:"run_command",command:"/say hi"}}
    const styled_payload = .{ 8, 0, 4 } ++ "text" ++ .{ 0, 2 } ++ "go" ++ .{ 8, 0, 5 } ++ "color" ++ .{ 0, 3 } ++ "red" ++ .{ 10, 0, 11 } ++ "click_event" ++ .{ 8, 0, 6 } ++ "action" ++ .{ 0, 11 } ++ "run_command" ++ .{ 8, 0, 7 } ++ "command" ++ .{ 0, 7 } ++ "/say hi" ++ .{ 0, 0 };
    const styled = try Line.analyze(.compound, styled_payload, frames);
    try std.testing.expect(styled.plain and styled.shows and styled.command and !styled.wrapped);
    var sign: Sign = .{};
    sign.front.lines[1] = styled;
    try std.testing.expect(sign.front.runsCommands() and sign.front.editable());
    var bytes: [data_max]u8 = undefined;
    const read = try Sign.decode(try sign.encode(&bytes), frames);
    // The plain lines were wrapped and come back as strings.
    try std.testing.expectEqual(nbt.Tag.string, read.front.lines[0].tag);
    try std.testing.expectEqualSlices(u8, styled_payload, read.front.lines[1].payload);
    // A new text keeps the style, click event and all.
    var line_bytes: [line_max]u8 = undefined;
    const edited = try literal(styled, "stop", &line_bytes, frames);
    try std.testing.expect(edited.command);
    try std.testing.expectEqualStrings("/say hi", (try edited.clickCommand(frames)).?);
    try std.testing.expectEqualSlices(u8, .{ 8, 0, 4 } ++ "text" ++ .{ 0, 4 } ++ "stop", edited.payload[0..13]);
    // Text past the basic plane goes as a surrogate pair, as NBT writes Java strings.
    try std.testing.expectEqualSlices(u8, "\x00\x06\xed\xa0\xbd\xed\xb8\x80", (try literal(Line.empty, "\u{1f600}", &line_bytes, frames)).payload);
    // A plain line stays a string.
    try std.testing.expectEqualSlices(u8, "\x00\x03new", (try literal(Line.empty, "new", &line_bytes, frames)).payload);
    // A translation is no plain text, and counts as something shown.
    const translated = try Line.analyze(.compound, .{ 8, 0, 9 } ++ "translate" ++ .{ 0, 1 } ++ "x" ++ .{0}, frames);
    try std.testing.expect(!translated.plain and translated.shows);
}

test "sides that cannot be read are blank, and lines typed are bounded" {
    const frames = try std.testing.allocator.alloc(nbt.Frame, frames_max);
    defer std.testing.allocator.free(frames);
    // Three messages are not four.
    const short = comptime .{ 10, 10, 0, 10 } ++ "front_text" ++ .{ 9, 0, 8 } ++ "messages" ++ .{ 8, 0, 0, 0, 3 } ++ repeat("\x00\x01a", 3) ++ .{ 0, 0 };
    const read = try Sign.decode(short, frames);
    try std.testing.expect(!read.front.hasMessage());
    var stripped: [16]u8 = undefined;
    try std.testing.expectEqualStrings("redbold\u{a7}", stripFormatting("\u{a7}cred\u{a7}Lbold\u{a7}", &stripped));
    try std.testing.expect(typed(comptime repeat("a", 384)));
    try std.testing.expect(!typed(comptime repeat("a", 385)));
    try std.testing.expect(typed(comptime repeat("\u{e9}", 384)));
    try std.testing.expect(!typed("\xff"));
}

fn repeat(comptime text: []const u8, comptime count: usize) []const u8 {
    @setEvalBranchQuota(count * 4 + 1000);
    comptime var result: []const u8 = "";
    inline for (0..count) |_| result = result ++ text;
    return result;
}
