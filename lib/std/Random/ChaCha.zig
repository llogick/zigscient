//! CSPRNG based on the ChaCha8 stream cipher, with forward security.
//!
//! References:
//! - Fast-key-erasure random-number generators https://blog.cr.yp.to/20170723-random.html

const std = @import("std");
const mem = std.mem;
const Self = @This();

const Cipher = std.crypto.stream.chacha.ChaCha8IETF;

const State = [8 * Cipher.block_length]u8;

state: State,
offset: usize,

const nonce: [Cipher.nonce_length]u8 = @splat(0);

pub const secret_seed_length = Cipher.key_length;

/// The seed must be uniform, secret and `secret_seed_length` bytes long.
pub fn init(secret_seed: [secret_seed_length]u8) Self {
    var self: Self = .{ .state = undefined, .offset = 0 };
    Cipher.stream(&self.state, 0, secret_seed, nonce);
    return self;
}

/// Inserts entropy to refresh the internal state.
pub fn addEntropy(self: *Self, bytes: []const u8) void {
    const absorb_counter = 1 << 31; // far from the 0 to 7 range used by refill()
    var i: usize = 0;
    while (i + Cipher.nonce_length < bytes.len) : (i += Cipher.nonce_length) {
        Cipher.stream(
            self.state[0..Cipher.key_length],
            absorb_counter,
            self.state[0..Cipher.key_length].*,
            bytes[i..][0..Cipher.nonce_length].*,
        );
    }
    var k: [Cipher.nonce_length]u8 = @splat(0);
    const src = bytes[i..];
    @memcpy(k[0..src.len], src);
    Cipher.stream(
        self.state[0..Cipher.key_length],
        @intCast(absorb_counter + 1 + src.len), // tag the last chunk, even an empty one, with its length
        self.state[0..Cipher.key_length].*,
        k,
    );
    self.refill();
}

/// Returns a `std.Random` structure backed by the current RNG.
pub fn random(self: *Self) std.Random {
    return std.Random.init(self, fill);
}

// Refills the buffer with random bytes, overwriting the previous key.
fn refill(self: *Self) void {
    Cipher.stream(&self.state, 0, self.state[0..Cipher.key_length].*, nonce);
    self.offset = 0;
}

/// Fills the buffer with random bytes.
pub fn fill(self: *Self, buf_: []u8) void {
    const bytes = self.state[Cipher.key_length..];
    var buf = buf_;

    const avail = bytes.len - self.offset;
    if (avail > 0) {
        // Bytes from the current block
        const n = @min(avail, buf.len);
        @memcpy(buf[0..n], bytes[self.offset..][0..n]);
        @memset(bytes[self.offset..][0..n], 0);
        buf = buf[n..];
        self.offset += n;
    }
    if (buf.len == 0) return;

    self.refill();

    // Full blocks
    while (buf.len >= bytes.len) {
        @memcpy(buf[0..bytes.len], bytes);
        buf = buf[bytes.len..];
        self.refill();
    }

    // Remaining bytes
    if (buf.len > 0) {
        @memcpy(buf, bytes[0..buf.len]);
        @memset(bytes[0..buf.len], 0);
        self.offset = buf.len;
    }
}

test addEntropy {
    const a: [Cipher.nonce_length]u8 = @splat(0xaa);
    const b: [Cipher.nonce_length]u8 = @splat(0xbb);
    const c: [Cipher.nonce_length]u8 = @splat(0xcc);
    const different_inputs = [_][2][]const u8{
        .{ &c, &(a ++ a ++ c) },
        .{ &(a ++ b ++ c), &(b ++ a ++ c) },
        .{ "abc", "abc\x00" },
    };
    for (different_inputs) |inputs| {
        var x = init(@splat(0x42));
        var y = x;
        x.addEntropy(inputs[0]);
        y.addEntropy(inputs[1]);
        try std.testing.expect(!mem.eql(u8, &x.state, &y.state));
    }

    var x = init(@splat(0x42));
    var y = x;
    x.addEntropy(&.{});
    y.refill();
    try std.testing.expect(!mem.eql(u8, &x.state, &y.state));

    var rng = init(@splat(0x42));
    rng.addEntropy("Together, we serve the users!");
    try std.testing.expectFmt("ceaa5460090ead399b012c5619d4b432765f3bcda62cee3ad58ed9be46efa62a", "{x}", .{rng.state[0..Cipher.key_length]});
}
