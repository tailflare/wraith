# Wraith

[![CI](https://img.shields.io/github/actions/workflow/status/tailflare/wraith/main_ci.yml?branch=main&label=CI)](https://github.com/tailflare/wraith/actions/workflows/main_ci.yml)
[![License](https://img.shields.io/github/license/tailflare/wraith)](https://github.com/tailflare/wraith/blob/main/LICENSE)
[![Zig](https://img.shields.io/badge/dynamic/regex?url=https%3A%2F%2Fraw.githubusercontent.com%2Ftailflare%2Fwraith%2Fmain%2Fbuild.zig.zon&search=minimum_zig_version%5Cs%2A%3D%5Cs%2A%22%28%5B%5E%22%2B%5D%2B%29&replace=%241&label=zig&color=f7a41d&logo=zig&logoColor=white)](https://github.com/tailflare/wraith/blob/main/build.zig.zon)

A photo studio, tweaks and plugins for your single-player Windows games, in one overlay.

- **Studio**: fly the camera, pose characters, slow or pause the game and take screenshots.
- **Tweaks**: change how a game plays, with your own keys and settings.
- **Workbench**: look inside a game, with its memory, code, types, files and timings.
- **Plugins**: add to any game in Zig, C, C++, Rust or C#, or with Lua and JavaScript scripts.

What works depends on the game. Only use it offline, as it can get you banned online.

Early days, so expect breaking changes.

## Building

You need Windows and the Zig version in `build.zig.zon`. The .NET SDK is only needed for C#.

```
zig build
zig-out/bin/wraith-launcher.exe
```

`zig build test` runs the tests, and `zig build dist` makes a release in `zig-out/dist`.

APIs are written in [Skry](https://github.com/tailflare/skry), and start in `api/`.

## License

AGPL-3.0, see [LICENSE](LICENSE), with [an exception](licenses/1-Wraith.md) for Microsoft's DXC and .NET builds.
What's used from others is in [licenses](licenses), which Wraith ships and shows in its About.

## AI Policy

Read the [AI policy](https://wraith.io/ai-policy) before you contribute.
