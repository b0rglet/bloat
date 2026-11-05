# Glass showcase

An independent Flutter playground for the private `glass` package. Bloat does
not import it. See [the package guide](../README.md) for the API, effect limits,
accessibility behavior and local checks.

Run from this directory:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer flutter run -d macos
```

The example uses offline artwork and simulated controls. It does not require a
Matrix server and does not use Bloat's account or preferences. The macOS bundle
identifier is `dev.slopbot.glassExample`; the product is `Glass.app`.

Use Light, Dark or Custom above the landscape. Custom starts with One Dark Vivid,
a dusky charcoal/slate theme; Palette depth adjusts its backgrounds, materials and
text together, and Reset restores the preset. The inspector's Palette controls
also offer Green (pure green on black) and Orange (orange and grey on black).
Changing the palette resets its accent; swatches can then customize it again.
Green and Orange use solid surfaces; material diffusion is visible in the
translucent palettes. Comfort settings remain available in every appearance.

The package guide includes the current HIG review and local test/capture
commands. Five theme previews can be rendered to `build/previews/` for local
inspection without publishing or uploading them.
