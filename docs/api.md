# Embedding xmc

## Swift

Add the package and use the `XMC` product (`XMCCore` and `XMCRender`).
[Examples/MiniPlayer](../Examples/MiniPlayer/main.swift) is a complete player in 35 lines.

- `Player` opens one file or address. Create a new one for each, and always `close()` it.
- `PlayerView` shows a player in an AppKit window, with frame pacing, HDR and subtitles.
- `PlayerSurface` draws into a Metal texture of yours instead.

## C

Link the `XMCEmbed` dynamic library and include [xmc.h](../Sources/CXMC/include/xmc.h).
[Examples/HostScene](../Examples/HostScene/main.m) puts a video on a tilted rectangle in a scene
of its own.

```bash
swift build --product XMCEmbed
B="$(swift build --show-bin-path)"
clang -fobjc-arc -ISources/CXMC/include Examples/HostScene/main.m -L"$B" -lXMCEmbed -Wl,-rpath,"$B" \
  -framework AppKit -framework Metal -framework QuartzCore -o hostscene
./hostscene movie.mkv scene.png
```

## Versions

Semantic versioning, starting with 1.0. Before that, minor versions may break things.

- **Covered:** public declarations of `XMCCore` and `XMCRender`, and everything in `xmc.h`.
- `XMC_API_VERSION` goes up when a C function changes or disappears. Compare it with
  `xmc_api_version()` when loading the library at run time.
- **Not covered:** the look of the picture, timing, statistics, `XMCApp`, and `CFFmpeg`.
