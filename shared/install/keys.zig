//! Ed25519 keys and signatures, as hex. A secret key is its 32-byte seed.

const std = @import("std");

const Ed = std.crypto.sign.Ed25519;

pub const Hex = [64]u8;
pub const SignatureHex = [128]u8;

pub const Pair = struct { secret: Hex, public: Hex };

/// A new key.
pub fn generate(io: std.Io) Pair {
    while (true) {
        var seed: [Ed.KeyPair.seed_length]u8 = undefined;
        io.random(&seed);
        const pair = Ed.KeyPair.generateDeterministic(seed) catch continue;
        return .{ .secret = std.fmt.bytesToHex(seed, .lower), .public = std.fmt.bytesToHex(pair.public_key.toBytes(), .lower) };
    }
}

fn pairOf(secret: []const u8) error{Invalid}!Ed.KeyPair {
    var seed: [Ed.KeyPair.seed_length]u8 = undefined;
    const got = std.fmt.hexToBytes(&seed, std.mem.trim(u8, secret, " \t\r\n")) catch return error.Invalid;
    if (got.len != seed.len) return error.Invalid;
    return Ed.KeyPair.generateDeterministic(seed) catch error.Invalid;
}

pub fn publicOf(secret: []const u8) error{Invalid}!Hex {
    return std.fmt.bytesToHex((try pairOf(secret)).public_key.toBytes(), .lower);
}

pub fn sign(body: []const u8, secret: []const u8) error{Invalid}!SignatureHex {
    const signature = (try pairOf(secret)).sign(body, null) catch return error.Invalid;
    return std.fmt.bytesToHex(signature.toBytes(), .lower);
}

/// Fails unless `signature` is `body`'s by the public `key`.
pub fn verify(body: []const u8, signature: []const u8, key: []const u8) error{BadSignature}!void {
    var key_bytes: [Ed.PublicKey.encoded_length]u8 = undefined;
    var signature_bytes: [Ed.Signature.encoded_length]u8 = undefined;
    const k = std.fmt.hexToBytes(&key_bytes, std.mem.trim(u8, key, " \t\r\n")) catch return error.BadSignature;
    const s = std.fmt.hexToBytes(&signature_bytes, std.mem.trim(u8, signature, " \t\r\n")) catch return error.BadSignature;
    if (k.len != key_bytes.len or s.len != signature_bytes.len) return error.BadSignature;
    const public = Ed.PublicKey.fromBytes(key_bytes) catch return error.BadSignature;
    Ed.Signature.fromBytes(signature_bytes).verify(body, public) catch return error.BadSignature;
}

const tests = struct {
    const testing = std.testing;

    test "signed, checked, and refused once changed or by another key" {
        const pair = generate(testing.io);
        const signature = try sign("example", &pair.secret);
        try verify("example", &signature, &pair.public);
        try testing.expectEqualStrings(&pair.public, &try publicOf(&pair.secret));
        try testing.expectError(error.BadSignature, verify("example!", &signature, &pair.public));
        try testing.expectError(error.BadSignature, verify("example", &signature, &generate(testing.io).public));
        try testing.expectError(error.Invalid, publicOf("not hex"));
    }
};

test {
    _ = tests;
}
