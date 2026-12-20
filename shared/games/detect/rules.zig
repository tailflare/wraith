//! Every table used for detection. Matching ignores case.

const std = @import("std");
const W = @import("wraith").Wraith;

pub const Engine = W.GameEngineKind;

pub fn labelOf(e: Engine) []const u8 {
    return switch (e) {
        .unity => "Unity",
        .unreal => "Unreal Engine",
        .godot => "Godot",
        .gamemaker => "GameMaker",
        .rpg_maker => "RPG Maker",
        .renpy => "Ren'Py",
        .source => "Source",
        .source2 => "Source 2",
        .cryengine => "CRYENGINE",
        .re_engine => "RE Engine",
        .fna => "FNA",
        .monogame => "MonoGame",
        .xna => "XNA",
        .love => "LÖVE",
        .nwjs => "NW.js",
        .electron => "Electron",
        else => "Another engine",
    };
}

/// A known engine's label by its id, or a custom one's name.
pub fn labelOfId(id: []const u8) []const u8 {
    const e = std.meta.stringToEnum(Engine, id) orelse return id;
    return if (e == .custom) id else labelOf(e);
}

/// Apps use NW.js and Electron too, so those don't mean it's a game.
pub fn isForGames(e: Engine) bool {
    return e != .nwjs and e != .electron;
}

/// What in a folder gives an engine away.
pub const How = union(enum) {
    file: []const u8,
    dir: []const u8,

    /// Below the folder, like `bin\engine.dll`.
    path: []const u8,

    /// A file named `prefix…suffix`.
    affix: [2][]const u8,

    /// `UnityPlayer.dll`, or `<Game>_Data`. They also give the variant and version.
    unity,

    /// A `.pck` named after an exe. Other `.pck`s are often Wwise banks.
    godot,

    /// `RGSS<n>*.dll` in the folder or `System`, where `n` is the version.
    rgss,
};

pub const EngineCheck = struct {
    engine: Engine,
    how: How,
    variant: ?[]const u8 = null,
};

/// The first that matches wins, so an engine beats the runtime it ships in, like RPG Maker MV's NW.js.
pub const engine_checks = [_]EngineCheck{
    .{ .engine = .unity, .how = .unity },
    .{ .engine = .unreal, .how = .{ .path = "Engine\\Binaries" } },
    .{ .engine = .source2, .how = .{ .file = "engine2.dll" } },
    .{ .engine = .source, .how = .{ .path = "bin\\engine.dll" } },
    .{ .engine = .godot, .how = .godot },
    .{ .engine = .gamemaker, .how = .{ .file = "data.win" } },
    .{ .engine = .rpg_maker, .variant = "MZ", .how = .{ .path = "js\\rmmz_core.js" } },
    .{ .engine = .rpg_maker, .variant = "MV", .how = .{ .path = "www\\js\\rpg_core.js" } },
    .{ .engine = .rpg_maker, .how = .rgss },
    .{ .engine = .renpy, .how = .{ .dir = "renpy" } },
    .{ .engine = .cryengine, .how = .{ .file = "CrySystem.dll" } },
    .{ .engine = .re_engine, .how = .{ .affix = .{ "re_chunk_", ".pak" } } },
    .{ .engine = .fna, .how = .{ .file = "FNA.dll" } },
    .{ .engine = .monogame, .how = .{ .file = "MonoGame.Framework.dll" } },
    .{ .engine = .xna, .how = .{ .affix = .{ "Microsoft.Xna.Framework", ".dll" } } },
    .{ .engine = .love, .how = .{ .file = "love.dll" } },
    .{ .engine = .nwjs, .how = .{ .file = "nw.dll" } },
    .{ .engine = .electron, .how = .{ .path = "resources\\app.asar" } },
};

/// RGSS1 is XP, 2 VX, 3 VX Ace.
pub const rgss_variants = [_][]const u8{ "XP", "VX", "VX Ace" };

pub const AntiCheat = enum {
    easy_anti_cheat,
    battleye,
    vanguard,
    hoyoverse,
    ea_anticheat,
    faceit,
    esea,
    gameguard,
    xigncode,
    ricochet,
    anti_cheat_expert,
    punkbuster,
    netease_security,
    netease_yidun,
    denuvo,
    vac,
    blackcipher,
    anybrain,
    hackshield,
    tenprotect,
    equ8,
    fredaikis,
    roblox,
    warframe,

    pub fn label(a: AntiCheat) []const u8 {
        return switch (a) {
            .easy_anti_cheat => "Easy Anti-Cheat",
            .battleye => "BattlEye",
            .vanguard => "Riot Vanguard",
            .hoyoverse => "HoYoverse anti-cheat",
            .ea_anticheat => "EA Javelin",
            .faceit => "FACEIT",
            .esea => "ESEA",
            .gameguard => "nProtect GameGuard",
            .xigncode => "XIGNCODE3",
            .ricochet => "Ricochet",
            .anti_cheat_expert => "Anti-Cheat Expert (ACE)",
            .punkbuster => "PunkBuster",
            .netease_security => "NetEase Security",
            .netease_yidun => "NetEase Yidun",
            .denuvo => "Denuvo Anti-Cheat",
            .vac => "Valve Anti-Cheat",
            .blackcipher => "BlackCipher",
            .anybrain => "AnyBrain",
            .hackshield => "HackShield",
            .tenprotect => "TenProtect",
            .equ8 => "EQU8",
            .fredaikis => "Fredaikis Anti-Cheat",
            .roblox => "Roblox Anti-Cheat",
            .warframe => "Warframe Anti-Cheat",
        };
    }
};

/// Files, folders, processes, modules and drivers named exactly so.
pub const anticheat_names = [_]struct { []const u8, AntiCheat }{
    .{ "start_protected_game.exe", .easy_anti_cheat },
    .{ "eac_launcher.exe", .easy_anti_cheat },
    .{ "beclient.dll", .battleye },
    .{ "beclient_x64.dll", .battleye },
    .{ "bedaisy.sys", .battleye },
    .{ "beservice.exe", .battleye },
    .{ "beservice_x64.exe", .battleye },
    .{ "vgk.sys", .vanguard },
    .{ "vgc.exe", .vanguard },
    .{ "hoyokprotect.sys", .hoyoverse },
    .{ "hoyo_kprotect.sys", .hoyoverse },
    .{ "randgrid.sys", .ricochet },
    .{ "faceitclient.dll", .faceit },
    .{ "faceit.sys", .faceit },
    .{ "eseaclient.dll", .esea },
    .{ "npggnt.sys", .gameguard },
    .{ "npggnt64.sys", .gameguard },
    .{ "x3.xem", .xigncode },
    .{ "xnina.xem", .xigncode },
    .{ "xhunter1.sys", .xigncode },
    .{ "ace-base.dat", .anti_cheat_expert },
    .{ "ace-base.sys", .anti_cheat_expert },
    .{ "ace-base64.sys", .anti_cheat_expert },
    .{ "ace-core.sys", .anti_cheat_expert },
    .{ "ace-service64.exe", .anti_cheat_expert },
    .{ "ace-setup64.exe", .anti_cheat_expert },
    .{ "pbag.dll", .punkbuster },
    .{ "pbcl.dll", .punkbuster },
    .{ "pbsv.dll", .punkbuster },
    .{ "pbsvc.exe", .punkbuster },
    .{ "nep2.dll", .netease_yidun },
    .{ "denuvo-anti-cheat.sys", .denuvo },
    .{ "blackcat64.sys", .blackcipher },
    .{ "anybrainsdk.dll", .anybrain },
    .{ "3n.mhe", .hackshield },
    .{ "hshield.dat", .hackshield },
    .{ "asc_main.dll", .hackshield },
    .{ "tp3gameguard.dll", .tenprotect },
    .{ "tp3gameguard64.dll", .tenprotect },
    .{ "tenproxy64.dll", .tenprotect },
    .{ "equ8.db", .equ8 },
    .{ "equ8_conf.json", .equ8 },
    .{ "equ8-launcher.exe", .equ8 },
    .{ "robloxplayer.exe", .roblox },
    .{ "robloxplayerbeta.exe", .roblox },
    .{ "robloxplayer.dll", .roblox },
    .{ "robloxplayerbeta.dll", .roblox },
    .{ "warframe.x64.exe", .warframe },
};

/// Names with these in them.
pub const anticheat_within = [_]struct { []const u8, AntiCheat }{
    .{ "easyanticheat", .easy_anti_cheat },
    .{ "battleye", .battleye },
    .{ "eaanticheat", .ea_anticheat },
    .{ "eajavelin", .ea_anticheat },
    .{ "mhyprot", .hoyoverse },
    .{ "anticheatexpert", .anti_cheat_expert },
    .{ "blackcipher", .blackcipher },
    .{ "anybrain", .anybrain },
    .{ "tenprotect", .tenprotect },
    .{ "equ8_client", .equ8 },
    .{ "fredaikisanticheat", .fredaikis },
};

/// Installers and redistributables a game ships: no engine, anti-cheat or game exes in them.
pub const redist_folders = [_][]const u8{ "_CommonRedist", "CommonRedist", "Redist", "_Redist", "Redistributables", "__Installer", "DirectX", "vcredist", "Prerequisites" };

/// More folders with no game exes, beside the redists and anti-cheat's own.
pub const junk_folders = [_][]const u8{ "Installer", "Installers", "__overlay", "ThirdParty", "DotNetCore", "dotnet" };

/// Exes that aren't the game, beside anti-cheat's: names starting `unins`, or with these in them.
pub const junk_exes = [_][]const u8{
    "crashhandler", "crashreport", "crashpad",  "crash_reporter", "redist", "setup",     "prereq",
    "dotnetfx",     "oalinst",     "physx",     "vc_redist",      "helper", "uninstall", "webengineprocess",
    "subprocess",   "checker",     "-runtime-",
};

/// Clues a process is a game, beside its engine and anti-cheat. Only the best graphics API counts.
pub const Hint = enum {
    steam,
    epic,
    gog,
    xbox,
    middleware,
    d3d12,
    d3d11,
    d3d10,
    d3d9,
    d3d8,
    vulkan,
    opengl,
    gamepad,
    browser,

    pub fn weight(h: Hint) i32 {
        return switch (h) {
            .steam, .epic, .gog, .xbox => 40,
            .middleware, .d3d10, .d3d8 => 25,
            .d3d12, .d3d11, .d3d9, .vulkan => 30,
            .opengl => 15,
            .gamepad => 10,
            .browser => -50,
        };
    }

    pub fn label(h: Hint) []const u8 {
        return switch (h) {
            .steam => "Steam",
            .epic => "Epic",
            .gog => "GOG",
            .xbox => "Xbox",
            .middleware => "Middleware",
            .d3d12 => "D3D12",
            .d3d11 => "D3D11",
            .d3d10 => "D3D10",
            .d3d9 => "D3D9",
            .d3d8 => "D3D8",
            .vulkan => "Vulkan",
            .opengl => "OpenGL",
            .gamepad => "Gamepad",
            .browser => "Browser",
        };
    }

    pub fn isGraphics(h: Hint) bool {
        return switch (h) {
            .d3d12, .d3d11, .d3d10, .d3d9, .d3d8, .vulkan, .opengl => true,
            else => false,
        };
    }
};

pub const window_weight = 20;

/// Only games ship it. For an elevated game it might be the only clue.
pub const anticheat_weight = 60;

pub const engine_weight = 40;

/// From here up it's likely a game, if anything says so but how it draws and takes input.
pub const likely_score = 60;

pub const module_hints = [_]struct { []const u8, Hint }{
    .{ "d3d8.dll", .d3d8 },                      .{ "d3d9.dll", .d3d9 },
    .{ "d3d10.dll", .d3d10 },                    .{ "d3d10_1.dll", .d3d10 },
    .{ "d3d11.dll", .d3d11 },                    .{ "d3d12.dll", .d3d12 },
    .{ "vulkan-1.dll", .vulkan },                .{ "opengl32.dll", .opengl },
    .{ "steam_api.dll", .steam },                .{ "steam_api64.dll", .steam },
    .{ "eossdk-win32-shipping.dll", .epic },     .{ "eossdk-win64-shipping.dll", .epic },
    .{ "galaxy.dll", .gog },                     .{ "galaxy64.dll", .gog },
    .{ "xinput1_3.dll", .gamepad },              .{ "xinput1_4.dll", .gamepad },
    .{ "xinput9_1_0.dll", .gamepad },            .{ "dinput8.dll", .gamepad },
    .{ "libcef.dll", .browser },                 .{ "chrome_elf.dll", .browser },
    .{ "embeddedbrowserwebview.dll", .browser }, .{ "xul.dll", .browser },
};

/// Modules starting so.
pub const middleware_prefixes = [_][]const u8{ "fmod", "bink", "aksoundengine", "physx", "nvngx_dlss", "amd_ags", "amd_fidelityfx", "gfsdk_", "sl.interposer" };

/// Paths with these in them.
pub const path_hints = [_]struct { []const u8, Hint }{
    .{ "\\steamapps\\common\\", .steam },
    .{ "\\epic games\\", .epic },
    .{ "\\gog galaxy\\games\\", .gog },
    .{ "\\gog games\\", .gog },
    .{ "\\xboxgames\\", .xbox },
};

/// Not the store's games: its own launcher.
pub const path_not_hints = [_]struct { []const u8, Hint }{
    .{ "\\epic games\\launcher\\", .epic },
};
