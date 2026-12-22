// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! DNS wire format (RFC 1035): encoding queries and reading replies. No I/O.

const std = @import("std");

/// The largest UDP reply we ask servers for (https://dnsflagday.net/2020/).
pub const max_udp_size = 1232;

/// The longest encoded name, including the root label.
const max_encoded_name_len = 255;

pub const header_len = 12;
/// QTYPE and QCLASS.
const question_tail_len = 4;
/// An OPT record without options.
const opt_len = 11;
const max_query_len = header_len + max_encoded_name_len + question_tail_len + opt_len;

const class_in = 1;
const type_opt = 41;

pub const QType = enum(u16) {
    a = 1,
    aaaa = 28,

    fn dataLen(self: QType) usize {
        return switch (self) {
            .a => 4,
            .aaaa => 16,
        };
    }
};

pub const RCode = enum(u4) {
    no_error = 0,
    form_err = 1,
    serv_fail = 2,
    nx_domain = 3,
    not_imp = 4,
    refused = 5,
    _,
};

/// An encoded query for the addresses of one name.
pub const Query = struct {
    id: u16,
    qtype: QType,
    /// The message, after the length prefix TCP puts in front of it.
    buf: [2 + max_query_len]u8,
    len: u16,
    question_len: u16,

    /// Encodes a query for `name`, which is always taken as fully qualified,
    /// with or without the root dot.
    pub fn init(self: *Query, id: u16, name: []const u8, qtype: QType) error{InvalidName}!void {
        self.id = id;
        self.qtype = qtype;

        const msg = self.buf[2..];
        std.mem.writeInt(u16, msg[0..2], id, .big);
        std.mem.writeInt(u16, msg[2..4], 0x0100, .big); // RD
        std.mem.writeInt(u16, msg[4..6], 1, .big); // QDCOUNT
        std.mem.writeInt(u16, msg[6..8], 0, .big); // ANCOUNT
        std.mem.writeInt(u16, msg[8..10], 0, .big); // NSCOUNT
        std.mem.writeInt(u16, msg[10..12], 1, .big); // ARCOUNT, the OPT record

        const name_len = try encodeName(msg[header_len..][0..max_encoded_name_len], name);
        const tail = msg[header_len + name_len ..];
        std.mem.writeInt(u16, tail[0..2], @backingInt(qtype), .big);
        std.mem.writeInt(u16, tail[2..4], class_in, .big);
        self.question_len = @intCast(name_len + question_tail_len);

        // EDNS0 (RFC 6891), to announce our UDP reply size.
        const opt = tail[question_tail_len..][0..opt_len];
        @memset(opt, 0);
        std.mem.writeInt(u16, opt[1..3], type_opt, .big);
        std.mem.writeInt(u16, opt[3..5], max_udp_size, .big);

        self.len = header_len + self.question_len + opt_len;
        std.mem.writeInt(u16, self.buf[0..2], self.len, .big);
    }

    /// The query as sent in a UDP datagram.
    pub fn datagram(self: *const Query) []const u8 {
        return self.buf[2..][0..self.len];
    }

    /// The query as sent over TCP, with its length in front.
    pub fn stream(self: *const Query) []const u8 {
        return self.buf[0 .. 2 + @as(usize, self.len)];
    }

    fn question(self: *const Query) []const u8 {
        return self.datagram()[header_len..][0..self.question_len];
    }
};

fn encodeName(buf: *[max_encoded_name_len]u8, name: []const u8) error{InvalidName}!usize {
    const bare = if (std.mem.endsWith(u8, name, ".")) name[0 .. name.len - 1] else name;
    var pos: usize = 0;
    var labels = std.mem.splitScalar(u8, bare, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidName;
        // Leaves room for the root label.
        if (pos + 1 + label.len + 1 > buf.len) return error.InvalidName;
        buf[pos] = @intCast(label.len);
        @memcpy(buf[pos + 1 ..][0..label.len], label);
        pos += 1 + label.len;
    }
    buf[pos] = 0;
    return pos + 1;
}

/// A reply to a `Query`. Points into the message it was parsed from.
pub const Reply = struct {
    msg: []const u8,
    qtype: QType,
    rcode: RCode,
    /// The server left records out; the full reply is available over TCP.
    truncated: bool,
    /// The server does not resolve names for us, and has nothing to say about
    /// this one either. Not an answer that there are no records.
    referral: bool,
    answers_pos: usize,
    answer_count: u16,

    /// Reads the header and question of `msg`. Null if it does not answer
    /// `query`, in which case the real reply may still come. The records are
    /// only checked by the iterator.
    pub fn parse(msg: []const u8, query: *const Query) ?Reply {
        if (msg.len < header_len) return null;
        if (std.mem.readInt(u16, msg[0..2], .big) != query.id) return null;
        const flags = std.mem.readInt(u16, msg[2..4], .big);
        if (flags & 0x8000 == 0) return null; // QR: a query, not a reply
        const rcode: RCode = @fromBackingInt(@as(u4, @truncate(flags)));

        var pos: usize = header_len;
        switch (std.mem.readInt(u16, msg[4..6], .big)) {
            // A server that could not read the query has no question to repeat.
            0 => if (rcode == .no_error) return null,
            1 => {
                const question = query.question();
                if (msg.len - pos < question.len) return null;
                // Label lengths and the type are never letters, so the whole
                // question can be compared as text.
                if (!std.ascii.eqlIgnoreCase(msg[pos..][0..question.len], question)) return null;
                pos += question.len;
            },
            else => return null,
        }

        return .{
            .msg = msg,
            .qtype = query.qtype,
            .rcode = rcode,
            .truncated = flags & 0x0200 != 0,
            .referral = rcode == .no_error and flags & 0x0480 == 0 and // neither AA nor RA
                std.mem.readInt(u16, msg[6..8], .big) == 0 and // ANCOUNT
                std.mem.readInt(u16, msg[10..12], .big) == 0, // ARCOUNT
            .answers_pos = pos,
            .answer_count = std.mem.readInt(u16, msg[6..8], .big),
        };
    }

    /// Iterates over the address records of the queried type.
    pub fn addresses(self: *const Reply) AddressIterator {
        return .{
            .msg = self.msg,
            .qtype = self.qtype,
            .pos = self.answers_pos,
            .remaining = self.answer_count,
        };
    }
};

pub const AddressIterator = struct {
    msg: []const u8,
    qtype: QType,
    pos: usize,
    remaining: u16,

    pub const Record = struct {
        /// Where the record's owner name starts, for `decodeName`. That is
        /// the canonical name, once any CNAMEs have been followed.
        name_pos: usize,
        /// 4 bytes for an A record, 16 for AAAA.
        data: []const u8,
    };

    pub fn next(self: *AddressIterator) error{InvalidMessage}!?Record {
        while (self.remaining > 0) {
            self.remaining -= 1;
            const name_pos = self.pos;
            const fixed_pos = try skipName(self.msg, name_pos);
            if (self.msg.len - fixed_pos < 10) return error.InvalidMessage;
            const fixed = self.msg[fixed_pos..][0..10];
            const data_len = std.mem.readInt(u16, fixed[8..10], .big);
            const data_pos = fixed_pos + 10;
            if (self.msg.len - data_pos < data_len) return error.InvalidMessage;
            self.pos = data_pos + data_len;

            if (std.mem.readInt(u16, fixed[0..2], .big) != @backingInt(self.qtype)) continue;
            if (std.mem.readInt(u16, fixed[2..4], .big) != class_in) continue;
            if (data_len != self.qtype.dataLen()) return error.InvalidMessage;
            return .{ .name_pos = name_pos, .data = self.msg[data_pos..][0..data_len] };
        }
        return null;
    }
};

/// Returns the position after the name at `start`.
fn skipName(msg: []const u8, start: usize) error{InvalidMessage}!usize {
    var pos = start;
    while (pos < msg.len) {
        const len = msg[pos];
        switch (len & 0xc0) {
            0x00 => {
                pos += 1 + @as(usize, len);
                if (pos > msg.len) return error.InvalidMessage;
                if (len == 0) return pos;
            },
            // A pointer to the rest of the name ends it.
            0xc0 => {
                if (msg.len - pos < 2) return error.InvalidMessage;
                return pos + 2;
            },
            else => return error.InvalidMessage,
        }
    }
    return error.InvalidMessage;
}

/// Decodes the name at `start` into `out` as text without the root dot. The
/// labels are whatever the server sent, dots and control bytes included.
pub fn decodeName(msg: []const u8, start: usize, out: []u8) error{ InvalidMessage, NameTooLong }![]u8 {
    var pos = start;
    // A pointer may only go back, which also rules out loops.
    var limit = start;
    var len: usize = 0;
    while (pos < msg.len) {
        const b = msg[pos];
        switch (b & 0xc0) {
            0x00 => {
                if (b == 0) return out[0..len];
                if (msg.len - pos - 1 < b) return error.InvalidMessage;
                const dot: usize = @intFromBool(len > 0);
                if (out.len - len < dot + b) return error.NameTooLong;
                if (dot == 1) out[len] = '.';
                @memcpy(out[len + dot ..][0..b], msg[pos + 1 ..][0..b]);
                len += dot + b;
                pos += 1 + @as(usize, b);
            },
            0xc0 => {
                if (msg.len - pos < 2) return error.InvalidMessage;
                const target = std.mem.readInt(u16, msg[pos..][0..2], .big) & 0x3fff;
                if (target >= limit) return error.InvalidMessage;
                limit = target;
                pos = target;
            },
            else => return error.InvalidMessage,
        }
    }
    return error.InvalidMessage;
}

// -- Tests ---------------------------------------------------------------------

/// Builds replies to a query, for tests.
pub const TestReply = struct {
    buf: [max_udp_size]u8 = undefined,
    len: usize,

    pub const Options = struct { rcode: RCode = .no_error, truncated: bool = false, recursion: bool = true };

    /// `query` is the message as received by the server.
    pub fn init(query: []const u8, options: Options) TestReply {
        var self: TestReply = .{ .len = query.len - opt_len };
        @memcpy(self.buf[0..self.len], query[0..self.len]);
        const flags = 0x8100 | (if (options.recursion) @as(u16, 0x0080) else 0) | @as(u16, @backingInt(options.rcode)) | if (options.truncated) @as(u16, 0x0200) else 0;
        std.mem.writeInt(u16, self.buf[2..4], flags, .big);
        std.mem.writeInt(u16, self.buf[10..12], 0, .big); // ARCOUNT
        return self;
    }

    /// Appends a record owned by the queried name.
    pub fn add(self: *TestReply, rtype: u16, data: []const u8) void {
        const record = self.buf[self.len..][0 .. 12 + data.len];
        std.mem.writeInt(u16, record[0..2], 0xc000 | header_len, .big);
        std.mem.writeInt(u16, record[2..4], rtype, .big);
        std.mem.writeInt(u16, record[4..6], class_in, .big);
        std.mem.writeInt(u32, record[6..10], 60, .big); // TTL
        std.mem.writeInt(u16, record[10..12], @intCast(data.len), .big);
        @memcpy(record[12..], data);
        self.len += record.len;
        const count = std.mem.readInt(u16, self.buf[6..8], .big);
        std.mem.writeInt(u16, self.buf[6..8], count + 1, .big);
    }

    pub fn bytes(self: *const TestReply) []const u8 {
        return self.buf[0..self.len];
    }
};

test "Query: wire format" {
    var query: Query = undefined;
    try query.init(0x1234, "example.com", .aaaa);

    const expected = "\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x01" ++
        "\x07example\x03com\x00" ++ "\x00\x1c\x00\x01" ++
        "\x00\x00\x29\x04\xd0\x00\x00\x00\x00\x00\x00";
    try std.testing.expectEqualSlices(u8, expected, query.datagram());
    try std.testing.expectEqualSlices(u8, "\x00\x28" ++ expected, query.stream());

    try query.init(0x1234, "example.com.", .aaaa);
    try std.testing.expectEqualSlices(u8, expected, query.datagram());
}

test "Query: names that do not encode" {
    var query: Query = undefined;
    const label: [63]u8 = @splat('a');
    const longest = label ++ "." ++ label ++ "." ++ label ++ "." ++ @as([61]u8, @splat('a'));
    try query.init(1, longest, .a);
    try std.testing.expectEqual(max_query_len, query.datagram().len);

    for ([_][]const u8{ "", ".", "a..b", ".a", label ++ "a.b", longest ++ "a" }) |name| {
        try std.testing.expectError(error.InvalidName, query.init(1, name, .a));
    }
}

test "Reply: addresses" {
    var query: Query = undefined;
    try query.init(0x1234, "example.com", .a);
    var msg: TestReply = .init(query.datagram(), .{});
    msg.add(5, "\x03www\xc0\x0c"); // CNAME
    msg.add(1, &.{ 10, 0, 0, 1 });
    msg.add(1, &.{ 10, 0, 0, 2 });

    const reply = Reply.parse(msg.bytes(), &query).?;
    try std.testing.expectEqual(.no_error, reply.rcode);
    try std.testing.expect(!reply.truncated);

    var it = reply.addresses();
    const first = (try it.next()).?;
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, first.data);
    var name_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("example.com", try decodeName(reply.msg, first.name_pos, &name_buf));
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 0, 2 }, (try it.next()).?.data);
    try std.testing.expectEqual(null, try it.next());
}

test "Reply: AAAA records, truncation and a wrong record length" {
    var query: Query = undefined;
    try query.init(1, "example.com", .aaaa);
    const addr: [16]u8 = .{ 0x20, 0x01 } ++ @as([13]u8, @splat(0)) ++ .{1};
    var msg: TestReply = .init(query.datagram(), .{ .truncated = true });
    msg.add(1, &.{ 10, 0, 0, 1 }); // not what was asked for
    msg.add(28, &addr);
    msg.add(28, addr[0..15]);

    const reply = Reply.parse(msg.bytes(), &query).?;
    try std.testing.expect(reply.truncated);
    var it = reply.addresses();
    try std.testing.expectEqualSlices(u8, &addr, (try it.next()).?.data);
    try std.testing.expectError(error.InvalidMessage, it.next());
}

test "Reply: only an answer to the query is accepted" {
    var query: Query = undefined;
    try query.init(0x1234, "example.com", .a);

    var other: Query = undefined;
    try other.init(0x1235, "example.com", .a);
    try std.testing.expectEqual(null, Reply.parse(TestReply.init(other.datagram(), .{}).bytes(), &query));
    try other.init(0x1234, "example.org", .a);
    try std.testing.expectEqual(null, Reply.parse(TestReply.init(other.datagram(), .{}).bytes(), &query));
    try other.init(0x1234, "example.com", .aaaa);
    try std.testing.expectEqual(null, Reply.parse(TestReply.init(other.datagram(), .{}).bytes(), &query));
    try std.testing.expectEqual(null, Reply.parse(query.datagram(), &query));

    try other.init(0x1234, "EXAMPLE.com", .a);
    try std.testing.expect(Reply.parse(TestReply.init(other.datagram(), .{}).bytes(), &query) != null);

    // Without a question, only an error is an answer.
    const no_question = "\x12\x34\x81\x81" ++ @as([8]u8, @splat(0));
    try std.testing.expectEqual(.form_err, Reply.parse(no_question, &query).?.rcode);
    try std.testing.expectEqual(null, Reply.parse("\x12\x34\x81\x80" ++ @as([8]u8, @splat(0)), &query));
}

test "Reply: a message cut short anywhere is an error, not a crash" {
    var query: Query = undefined;
    try query.init(0x1234, "example.com", .a);
    var msg: TestReply = .init(query.datagram(), .{});
    msg.add(1, &.{ 10, 0, 0, 1 });

    for (0..msg.len) |len| {
        const reply = Reply.parse(msg.bytes()[0..len], &query) orelse continue;
        var it = reply.addresses();
        try std.testing.expectError(error.InvalidMessage, it.next());
    }
}

test "decodeName: pointers that do not go back are rejected" {
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.InvalidMessage, decodeName("\xc0\x00", 0, &out));
    try std.testing.expectError(error.InvalidMessage, decodeName("\x01a\xc0\x00", 0, &out));
    try std.testing.expectError(error.InvalidMessage, decodeName("\x01a\xc0\x05\x00\x00", 0, &out));
    try std.testing.expectError(error.NameTooLong, decodeName("\x03abc\x00", 0, out[0..2]));
    try std.testing.expectEqualStrings("b.a", try decodeName("\x01a\x00\x01b\xc0\x00", 3, &out));
}
