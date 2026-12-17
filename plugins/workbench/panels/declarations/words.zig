//! What kinds of declaration are called, and which a filter lets by.

const W = @import("wraith").Wraith;

pub fn kind(of: W.DeclaredKind) []const u8 {
    return switch (of) {
        .object => "class",
        .structure => "struct",
        .variant => "union",
        .bitfield => "bitfield",
        .enumeration => "enum",
        .errors => "error",
        .trait => "trait",
        .thin => "thin",
        .alias => "alias",
        .unsized => "opaque",
        .attribute => "attribute",
        .constant => "const",
        .variable => "static",
        .function => "fn",
        _ => "",
    };
}

/// Whether it can exist in the game with fields.
pub fn hasFields(of: W.DeclaredKind) bool {
    return switch (of) {
        .object, .structure, .variant, .bitfield => true,
        else => false,
    };
}

pub const Filter = enum(usize) {
    all,
    types,
    layouts,
    enums,
    code,

    /// Every name there is, and where it is.
    places,

    /// The ones that weren't found.
    missing,

    pub const labels = [_][]const u8{ "Everything", "Types", "Classes and structs", "Enums and errors", "Functions and statics", "Addresses", "Not found" };

    pub fn isPlaces(f: Filter) bool {
        return f == .places or f == .missing;
    }

    pub fn lets(f: Filter, of: W.DeclaredKind) bool {
        return switch (f) {
            .all => true,
            .types => switch (of) {
                .constant, .variable, .function, .attribute => false,
                else => true,
            },
            .layouts => hasFields(of),
            .enums => of == .enumeration or of == .errors,
            .code => of == .function or of == .variable,
            .places, .missing => false,
        };
    }
};
