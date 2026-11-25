# Duo UI

A private Flutter package for laying out phone UI around active iOS fold and camera regions. Its only runtime dependency is the Flutter SDK. The iOS plugin uses Swift Package Manager.

## Using the layout

Mount `DuoLayoutScope` around the mobile shell. Each scope in the same Flutter engine shares one subscription to the hosting view. The last scope to unmount releases the native observer. Supply a `ValueListenable<DuoLayout>` through `source` to preview a posture or substitute a future Flutter implementation.

```dart
Widget mobileShell(Widget conversation, List<Widget> actions) {
  return DuoLayoutScope(
    child: SafeArea(
      child: DuoBarLayout(
        body: conversation,
        barBuilder: (context, axis) => SizedBox(
          width: axis == Axis.vertical ? 56 : null,
          height: axis == Axis.horizontal ? 56 : null,
          child: Flex(
            direction: axis,
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: actions,
          ),
        ),
      ),
    ),
  );
}
```

`DuoBarLayout` positions an app-owned bar below the body or at the physical left or right edge preferred by UIKit. The bar builder receives its long axis. The same body and bar can retain their state across an edge change. A native tab or navigation controller already lays out its own bars. [Apple’s adaptive bar guidance](https://developer.apple.com/videos/play/tech-talks/111462/)

Read the current snapshot with `DuoLayoutScope.of(context)`. Geometry uses logical pixels measured from the top left of the hosting Flutter view.

| API | When to use it |
| --- | --- |
| `panesIn(contentBounds)` | Get the rectangles on either side of a division that spans the content. A flat view returns the supplied rectangle. |
| `DuoSafeCenter(child: panel)` | Center a dialog-sized panel in a full-screen view or fold pane. Supply the whole viewport so the widget can account for system controls and the keyboard once. |
| `DuoSafeAlign(alignment: ..., child: panel)` | Place edge notices or action sheets in the same coordinate system. The optional `anchorPoint` selects the pane nearest the control that opened a popup. |
| `clearRectsIn(pane)` | Find all maximal rectangles free of cameras and folds within a pane. These rectangles can overlap. |
| `clearRunsIn(barBounds, axis)` | Find uninterrupted segments of a custom control strip around cameras and folds. Place controls within segments large enough to hold them. |
| `navigationBarIn(viewport, safeArea, thickness: …, minimumLength: …)` | Place a custom navigation bar below a reported system corner on either side, with room for its touch targets. Pass the full keyboard-visible viewport and its inset safe area in view coordinates. |
| `occlusions`, `divisions` | Inspect active rectangles for custom placement. The package clips them to the view and preserves UIKit’s margins. |
| `hingeStatus` | Read UIKit’s reported hinge status. A view without hinge data reports `unknown`. Orientation policy belongs to the host app. |
| `viewSize`, `supportsReservedRegions` | Distinguish the initial empty snapshot, an older SDK/runtime, and a supported view with zero active regions. |

For a nested panel, pass its bounds in view coordinates, including its offset from safe areas or navigation chrome. Flutter’s `SafeArea` and `MediaQuery.viewInsetsOf` continue to handle screen edges and the keyboard. The native observer reads regions during UIKit constraint updates so changes at a fixed view size can reach Flutter. [UIKit reserved regions](https://developer.apple.com/documentation/uikit/uiview/reservedregion)

The native bridge targets iOS 15 or later and observes the single view controller for each displayed Flutter engine. Reading reserved regions and the preferred vertical bar edge requires **both** a build with the iOS 27.1+ SDK and an iOS 27.1+ runtime. Earlier configurations report the view dimensions, empty regions and a bottom bar. Other platforms use the ordinary layout. [Apple’s iPhone Duo guidance](https://developer.apple.com/iphone-duo/prepare/)

## Running the tests

Run the Dart geometry and widget tests from this directory.

```sh
fvm flutter test --coverage
```

On a Mac with macOS and Mac Catalyst SDK 27.1 or later, the native probe test runs the public UIKit queries and exercises changing fold and camera fixtures at fixed bounds. Select the developer directory containing the newer Mac SDK if needed.

```sh
tool/test_probe.sh
```

The device tests build a temporary stock Flutter iOS host. On an ordinary iPhone simulator, they can check subscription teardown, reattachment and live rotation.

```sh
tool/test_ios.sh DEVICE_ID --dart-define=DUO_TEST_ROTATION=true
```

For the Duo simulator, select **Partially Open** in Device Hub and rotate the device until the fold runs vertically. Run the test below. Use **Rotate Right** to turn the fold horizontally and repeat with `horizontal`. Select **Open** and repeat with `flat`. Device Hub drives the actual simulated device orientation. [Apple’s simulator controls](https://developer.apple.com/documentation/xcode/interacting-with-your-app-in-device-hub)

```sh
tool/test_ios.sh DUO_DEVICE_ID --dart-define=DUO_EXPECT_REGIONS=true --dart-define=DUO_EXPECT_FOLD=vertical
```
