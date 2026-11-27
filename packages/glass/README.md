# Glass

Private Flutter materials and controls inspired by Apple's Liquid Glass, with a
standalone showcase. Bloat now adopts Glass for its chrome, controls and dialogs
following the user's approval. Glass remains independent of Matrix and app policy;
showcase preferences are separate from Bloat's account preferences.

Glass uses Flutter's renderer: clipped backdrop blur, a translucent body,
directional edge highlights, soft shadows and restrained interaction feedback.
It does not call AppKit's Liquid Glass compositor or reproduce its lens
refraction, background luminance sampling or merging of neighbouring shapes.

The package uses the Flutter SDK and `cupertino_ui`. The showcase contains procedural,
offline artwork; it has no Matrix account, server, credentials or network service.
Its playback controls demonstrate state changes without playing audio.

## Try the showcase

From the repository root:

```sh
flutter pub get
cd packages/glass/example
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer flutter run -d macos
```

The example also has Linux, Windows and web runners; only macOS is validated on
this machine. Its macOS identity is `dev.slopbot.glassExample`, distinct from
Bloat. The resulting macOS product is `Glass.app`.

The landscape preview demonstrates floating navigation and a toolbar. The
inspector changes the regular/clear treatment, diffusion, accent and comfort
settings. The appearance selector offers Light, Dark and Custom. Custom starts
with **One Dark Vivid**, a dusky charcoal/slate palette with blue and violet
accents, inspired by [One Dark's vivid variant](https://github.com/one-dark/vscode-one-dark-theme).
The inspector also offers **Green**, with pure `#00FF00` terminal green on black,
and **Orange**, with `#FF6600` accents, `#4C4C4C` secondary chrome and readable
neutral text on black. Both keep content black and use lighter opaque panels
and headers: muted green-charcoal for Green, charcoal for Orange. Solid material borders
use the palette's border colour at full opacity, without backdrop blur or a
specular wash. One Dark Vivid separates a dark charcoal canvas from lighter
slate panels. Choosing a palette resets its accent override. Palette depth
mixes One Dark Vivid toward neutral dark; Reset restores it.
The lower gallery covers buttons, text editing and playback controls.
Everything remains functional while switching appearance or reducing effects.

## Use a material

Place `GlassTheme` below your app's `MediaQuery`. Application state and callbacks
remain with the host.

```dart
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:glass/glass.dart';

GlassTheme(
  data: GlassThemeData(brightness: CupertinoTheme.brightnessOf(context)),
  child: GlassToolbar(
    children: [
      GlassIconButton(
        icon: CupertinoIcons.heart,
        label: 'Save item',
        style: GlassButtonStyle.plain,
        onPressed: saveItem,
      ),
      GlassButton(
        style: GlassButtonStyle.filled,
        onPressed: shareItem,
        child: const Text('Share'),
      ),
    ],
  ),
)
```

| Widget | Purpose |
| --- | --- |
| `GlassTheme`, `GlassThemeData`, `GlassPalette` | Semantic colors, appearance and effect preferences |
| `GlassSurface` | Bounded regular/clear material with optional tint and focus edge |
| `GlassButton`, `GlassIconButton` | Pointer, keyboard and semantic button actions |
| `GlassToolbar` | Controls grouped on one material plane |
| `GlassNavigationBar` | Labelled floating destinations with selected semantics |
| `GlassSegmentedControl<T>` | A controlled selection between named options |
| `GlassSwitch` | Cupertino switch input and semantics with the shared palette |
| `GlassSlider` | Cupertino drag/adjust semantics plus arrows and Home/End |
| `GlassTextField` | Cupertino editing with a font-independent clear control |
| `showGlassDialog` | Focus-contained, dismissible glass panel |

## Custom themes and control sizing

`GlassPalette.light`, `.dark`, `.oneDarkVivid`, `.green` and `.orange` define all semantic roles: background,
content surface, material body, primary/secondary/disabled text, border, specular
highlight, shadow, accent and focus ring. A custom theme can change each role;
it is not limited to an accent tint. Host content should use the same background
and surface roles. For example:

```dart
final theme = GlassThemeData(
  brightness: Brightness.dark,
  palette: GlassPalette.oneDarkVivid.copyWith(
    accent: const Color(0xffc678dd),
    focusRing: const Color(0xff61afef),
  ),
);
// Or start with const GlassThemeData.oneDarkVivid(), .green() or .orange().
```

An explicit `GlassThemeData.accent` overrides the palette accent. `copyWith`
preserves custom palette and effect preferences. Validate custom foreground,
accent and focus colors on their actual backgrounds; translucency can change
contrast and clear material needs particular care.

`GlassPalette.controlThumb` optionally tints slider and inactive switch thumbs.
An active tinted switch uses contrasting accent ink. Green and Orange set this
role to their green/orange accent; Light, Dark and One Dark Vivid keep native
white thumbs. Increase Contrast uses foreground ink for inactive switch thumbs
to retain thumb/track separation.

`GlassPalette.opaqueSurfaces` makes solid materials part of a palette's
appearance. Green and Orange enable it; the host's separate Reduce Transparency
preference still applies when switching back to a translucent palette.

Buttons, icon buttons and fields accept `GlassControlSize.small`, `.regular`
and `.large`. Their minimum desktop dimensions are 24, 28 and 36 logical pixels;
touch defaults are at least 44 (52 for large). Content can grow beyond these
minimums with text scaling or multiline labels. These are this package's design
choices informed by the [platform-specific accessibility guidance](https://developer.apple.com/design/human-interface-guidelines/accessibility),
which distinguishes macOS controls from iOS touch controls; they are not exact
AppKit measurements. Use regular or large for primary actions and include space
between independent controls.

Labels and icons center within the available content area, including stretched
buttons; explicit padding surrounds that centered area. Segments and navigation
use equal lanes and equal heights, including wrapped labels. Grouped toolbars
keep balanced insets and an 8-point gap between button bounds. The toolbar gap
is a Glass choice, not an Apple-mandated number. The field reserves its clear
affordance so typing does not change its height.

`GlassButtonStyle.tinted` provides a lightly tinted, solid selected fill. Use it
or `.plain` when a control already sits on a shared glass plane. Navigation
items use it so their parent material is blurred once. `.secondary` provides a
neutral bordered action without accent tint or blur. On macOS, segmented
controls use this neutral selection on a shallow solid track, switches and
sliders use compact pointer proportions, and ordinary button labels use regular
weight. Other platforms retain their existing control dimensions and styling.

## Accessibility and material placement

Following Apple's [materials guidance](https://developer.apple.com/design/human-interface-guidelines/materials),
use glass for floating navigation and controls while keeping content on its own
layer. Prefer the regular material around text; the clear treatment needs an
appropriate underlying background and foreground contrast. Avoid stacking many
translucent panels or putting a separate blur on every item in a large list.

High Contrast selects opaque surfaces and stronger edges through `MediaQuery`.
`GlassThemeData.reduceTransparency` removes blur and uses a solid fill. Flutter
has no distinct MediaQuery signal for macOS Reduce Transparency, so a host must
connect that native preference explicitly; the example provides a simulator.
`reduceMotion`, `MediaQuery.disableAnimations` and accessible navigation remove
Glass's press scaling and dialog transitions. Cupertino controls retain their
framework input behavior. These choices follow Apple's
[accessibility guidance](https://developer.apple.com/design/human-interface-guidelines/accessibility).

Buttons provide focus feedback, Enter/Space activation and labels. Sliders
support arrow keys and Home/End; horizontal keys follow the visible track in
right-to-left layouts. Segmented groups have one Tab stop on the selected item;
Left/Right select adjacent items, Home/End reach the first/last item, and Tab
leaves the group. The horizontal keys respect reading direction. Text fields keep Flutter's native editing,
selection and IME behavior. Values, controllers and focus nodes belong to the
host when supplied. Controls and navigation can reflow as text grows.
The sizing and spacing above also follow Apple's emphasis on
[recognizable button states and space around controls](https://developer.apple.com/design/human-interface-guidelines/buttons)
and [aligned, adaptive layouts](https://developer.apple.com/design/human-interface-guidelines/layout).
Disabled labels have a separate palette role instead of fading the whole glass
layer. Preset text colors meet a 4.5:1 contrast check on solid palette backgrounds;
focus rings and disabled labels have a 3:1 check. The latter is our readability
goal for disabled controls, which are exempt from WCAG contrast requirements.
These checks do not guarantee contrast over every translucent background.

Effects are clipped to each material's bounds. There are no repeating background
animations or wheel-delta changes. GPU cost still depends on surface size,
overlap and the content beneath it; profile a real host before adopting glass
throughout an app. Native VoiceOver and platform preference bridging still need
a manual acceptance pass.

## Human Interface Guidelines review

Reviewed Apple's current guidance on 30 October 2026. These are Flutter design
choices informed by the HIG, rather than a claim of pixel-identical AppKit controls.

| Guidance | Glass behavior and checks |
| --- | --- |
| [Accessible control geometry](https://developer.apple.com/design/human-interface-guidelines/accessibility) | The platform-specific table recommends 28-point macOS targets, with a 20-point minimum; regular Glass desktop controls use 28, small controls use 24, and touch controls use at least 44. Text grows rather than clipping. |
| [Button states and separation](https://developer.apple.com/design/human-interface-guidelines/buttons) | Painted text and icons center inside balanced insets. Button styles share geometry; focus, press and disabled states remain visible. Toolbars provide explicit gaps rather than relying on text padding. |
| [Consistent segments](https://developer.apple.com/design/human-interface-guidelines/segmented-controls) | Equal-width, equal-height segments retain their grouping with wrapped labels. Keyboard traversal enters the selected option and leaves in one step. |
| [Adaptive layouts](https://developer.apple.com/design/human-interface-guidelines/layout) | The showcase's palette choices wrap, its header keeps actions separate from the caption, and all custom themes remain usable at 200% text in a 360-point window. Dialogs preserve the caller's text size and line height. |
| [Material hierarchy](https://developer.apple.com/design/human-interface-guidelines/materials) | Floating navigation and controls share one glass plane. Selected items use a solid tint instead of another backdrop filter; the content gallery uses solid panels. Regular material is the default. |

HIG spacing recommendations depend on the platform and surrounding controls.
Glass's insets, radii and toolbar gap are not universal Apple constants. Keep
independent controls sufficiently separated when composing a host interface.
The contrast checks cover semantic text and focus roles on solid palette colors;
arbitrary media behind clear material still needs visual review. The showcase
keeps content captions on the landscape legible independently of the custom
control palette.

## Local checks and visual review

```sh
(cd packages/glass && flutter test)
(cd packages/glass/example && flutter test)
dart analyze packages/glass
```

To render all five presets using local system fonts:

```sh
cd packages/glass/example
flutter test test/widget_test.dart --plain-name capture \
  --dart-define=GLASS_CAPTURE_PREVIEW=true
```

Captures go to `example/build/previews/glass-light.png`, `glass-dark.png`,
`glass-oneDarkVivid.png`, `glass-green.png` and `glass-orange.png`, plus
`glass-green-high-contrast.png` and `glass-orange-high-contrast.png`.
The fonts are read locally for this optional test; they are not bundled or
redistributed. Normal tests cover input methods, disabling controls, semantic
actions, slider bounds, controller ownership, theme propagation, filtering,
large text and reduced effects. No publishing or GitHub workflow is configured.

The layout refinement used a red/green widget-test pass. Before changing the
widgets, six assertions reproduced off-center painted button labels (42.875
logical pixels), unequal segmented/navigation lanes, and a text field growing
from 40 to 44 pixels when its clear button appeared. Regression tests measure
painted word bounds, equal lane geometry, balanced insets, real gaps, stable
field height and large text. See `test/layout_regression_test.dart`; palette and
keyboard-focus checks live in `test/theme_test.dart`.

The next red/green pass reproduced duplicate blur layers in grouped controls,
incorrect segment Tab entry, missing arrow selection, reversed RTL slider keys,
and a dialog body inheriting Flutter's 48-pixel fallback typography. Their
regressions live in `test/interaction_polish_test.dart`. The package has 65 tests,
and the showcase has 10, including custom-palette switching and narrow layouts.

The functionality pass in `test/control_state_test.dart` covers switching off a
held button, external segment selection and removal, disabled traversal, switch
pointer/keyboard/accessibility actions, slider dragging and tick alignment,
zero-range sliders, keyboard clearing, and dialog focus restoration. It also
checks painted switch focus and the clear-button outline across custom themes;
both now use the palette's focus role. Tests reproduced a build-time press
cancellation error, stale segment focus, off-tick keyboard values, a zero-range
slider assertion, mismatched focus colors, and a dialog overlapping the keyboard.
The fixes retain Flutter's underlying input controls and their semantics.

Dialogs avoid the onscreen keyboard and retain the outer margin as window
insets change; reduced motion removes that inset animation. The showcase also
keeps an active filtered text field intact when crossing its layout breakpoint.
These checks apply Apple's [keyboard guidance](https://developer.apple.com/design/human-interface-guidelines/keyboards)
and [slider guidance](https://developer.apple.com/design/human-interface-guidelines/sliders)
to the package's controlled state and focus behavior.


The HIG follow-up checks effective rendered sizes for every showcase caption;
its three caption styles now use at least 10 points on macOS. High-contrast
checks inspect actual text colors and ancestor fills for glass, filled, tinted,
plain and disabled buttons, segments and placeholders, including keyboard focus
and hover. Green and Orange remain black, with accent slider thumbs and
contrasting active switch thumbs in either contrast mode. Toggling
Increase Contrast preserves the switch's value. The other three presets retain
their existing native thumb styling; focused regressions cover that boundary.
The 3:1 thumb/track check is Glass's graphical-control readability target, not an
Apple-specific measurement for a switch thumb.

Apple's [color guidance](https://developer.apple.com/design/human-interface-guidelines/color)
also describes automatic Liquid Glass appearance adaptation. Glass's custom
presets remain chosen appearances; they do not sample the content beneath a
surface to switch between light and dark foregrounds. Opaque high-contrast
surfaces avoid that background dependency for the tested controls.
