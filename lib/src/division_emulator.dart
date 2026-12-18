import 'dart:math' as math;
import 'dart:ui'
    show DisplayFeature, DisplayFeatureState, DisplayFeatureType, Rect, Size;

import 'package:flutter/painting.dart' show Axis;

import 'package:foldable/foldable.dart';

import 'emulated_device.dart';
import 'fold_division_config.dart';

/// The `FoldableCapabilities.strategy` of every snapshot this package builds.
const String kFoldDivisionStrategy = 'android-display-features';

/// Hinge angles at or below this many degrees read as `HingeStatus.closed`.
const double kClosedAngleThreshold = 20;

/// Hinge angles at or above this many degrees read as `HingeStatus.fullyOpen`.
const double kFlatAngleThreshold = 160;

/// Windows at least this wide, in logical pixels, are `SizeClass.regular`
/// in width.
const double kRegularWidthBreakpoint = 600;

/// Windows at least this tall, in logical pixels, are `SizeClass.regular`
/// in height.
const double kRegularHeightBreakpoint = 480;

/// The posture a hinge [angle] in degrees stands for.
///
/// - [kClosedAngleThreshold] or less: `closed`.
/// - [kFlatAngleThreshold] or more: `fullyOpen`.
/// - Anything between: `partiallyOpen`.
/// - No reading: `unknown`.
HingeStatus postureForAngle(double? angle) {
  if (angle == null || angle.isNaN) return HingeStatus.unknown;
  if (angle <= kClosedAngleThreshold) return HingeStatus.closed;
  if (angle >= kFlatAngleThreshold) return HingeStatus.fullyOpen;
  return HingeStatus.partiallyOpen;
}

/// The size class of a window [width] logical pixels wide.
///
/// `regular` from [kRegularWidthBreakpoint] up, `compact` below, and
/// `unspecified` for a window with no width yet.
///
/// 600 is where Android's own window size classes leave "compact". It also
/// sorts the iPhone Duo windows the way the `foldable` README says iOS does:
/// the inner display (951 or 669 wide) is regular, the cover display and a
/// Split View half (about 475 wide) are compact.
SizeClass sizeClassForWidth(double width) {
  if (!(width > 0)) return SizeClass.unspecified;
  return width >= kRegularWidthBreakpoint
      ? SizeClass.regular
      : SizeClass.compact;
}

/// The size class of a window [height] logical pixels tall.
///
/// `regular` from [kRegularHeightBreakpoint] up, `compact` below, and
/// `unspecified` for a window with no height yet.
///
/// 480 is Android's compact height breakpoint. iOS reports a compact height
/// for a phone on its side (440 or less) and a regular one for a phone
/// upright and for an iPad. The iPhone Duo inner display is 669 tall at its
/// shortest, which lands on regular. What iOS reports there is not confirmed.
SizeClass sizeClassForHeight(double height) {
  if (!(height > 0)) return SizeClass.unspecified;
  return height >= kRegularHeightBreakpoint
      ? SizeClass.regular
      : SizeClass.compact;
}

/// [features] with their bounds divided by [devicePixelRatio].
///
/// For a feature list that holds physical pixels, such as one read from a
/// platform channel. `FlutterView.displayFeatures` and
/// `MediaQuery.displayFeatures` need no conversion: the engine reports them
/// in logical pixels.
List<DisplayFeature> logicalDisplayFeatures(
  Iterable<DisplayFeature> features,
  double devicePixelRatio,
) {
  final double ratio = devicePixelRatio > 0 ? devicePixelRatio : 1;
  return <DisplayFeature>[
    for (final DisplayFeature feature in features)
      DisplayFeature(
        bounds: Rect.fromLTRB(
          feature.bounds.left / ratio,
          feature.bounds.top / ratio,
          feature.bounds.right / ratio,
          feature.bounds.bottom / ratio,
        ),
        type: feature.type,
        state: feature.state,
      ),
  ];
}

/// Builds the `FoldableData` an Android window stands for.
///
/// A pure function: the same inputs give the same snapshot.
///
/// - [logicalFeatures]: the window's display features, bounds in logical
///   pixels, as `FlutterView.displayFeatures` holds them.
/// - [viewSize]: the window size in logical pixels.
/// - [hingeAngle]: the last hinge sensor reading in degrees (0 closed, 180
///   flat), or null.
/// - [hasHingeSensor]: whether the device has a hinge angle sensor.
/// - [config]: the division mode settings.
///
/// ## Posture
///
/// The hinge angle is the direct reading, so it decides whenever there is
/// one. The engine can list a fold as `postureFlat` while the hinge stands
/// at 90 degrees, and can keep listing a fold that is no longer in the
/// window.
///
/// With an angle reading:
///
/// - [kClosedAngleThreshold] or less reads `closed`, with or without a fold
///   in the window.
/// - Above it [postureForAngle] decides: `partiallyOpen` below
///   [kFlatAngleThreshold] and `fullyOpen` from there up. The state of the
///   engine's fold is ignored, a `postureHalfOpened` included.
///
/// With no angle reading:
///
/// - A fold listed as `postureHalfOpened` gives `partiallyOpen` and one
///   listed as `postureFlat` gives `fullyOpen`.
/// - A fold in any other state, and a window with no fold, read `unknown`.
///   The base widgets treat `unknown` as no fold in effect.
///
/// A device with no hinge sensor and no fold in the window has no hinge:
/// `unknown`, `isFoldable` false.
///
/// `DivisionActivation.always` reports `partiallyOpen` whenever a fold is in
/// the window and the angle does not read `closed`.
///
/// ## Regions
///
/// - Division mode on: each fold or hinge becomes a `division` region,
///   centred on the centre line of the feature and running the full window
///   along the fold.
///   - It is `config.divisionExtent` across, or as wide as the hinge when
///     the hinge is wider.
///   - It stands upright when the feature reaches the top and bottom window
///     edges, and lies flat when it reaches the left and right ones. The
///     shape of the feature decides when the edges do not.
///   - It is cut to the window, so a fold near an edge gives a narrower
///     division.
/// - Division mode off: each fold or hinge becomes a `division` region with
///   the feature's own bounds.
/// - Either way `isActive` is true while the posture is `partiallyOpen`.
/// - Each cutout becomes an active `occlusion` region.
///
/// ## The rest
///
/// - `displayFeatures` is empty. `FoldableProvider` fills it from its bridge
///   mode, as it does on iOS.
/// - Size classes come from [sizeClassForWidth] and [sizeClassForHeight],
///   with or without a hinge.
/// - `supportLevel` is `available` with a hinge and `availableNoHinge`
///   without one.
FoldableData emulateDivision({
  required List<DisplayFeature> logicalFeatures,
  required Size viewSize,
  required double? hingeAngle,
  required bool hasHingeSensor,
  required FoldDivisionConfig config,
}) {
  final List<DisplayFeature> folds = <DisplayFeature>[
    for (final DisplayFeature feature in logicalFeatures)
      if (feature.type == DisplayFeatureType.fold ||
          feature.type == DisplayFeatureType.hinge)
        feature,
  ];
  final bool isFoldable = hasHingeSensor || folds.isNotEmpty;
  final double? angle =
      (hingeAngle == null || hingeAngle.isNaN) ? null : hingeAngle;

  final List<ReservedRegion> occlusions = <ReservedRegion>[
    for (final DisplayFeature feature in logicalFeatures)
      if (feature.type == DisplayFeatureType.cutout)
        ReservedRegion(
          kind: ReservedRegionKind.occlusion,
          bounds: feature.bounds,
          isActive: true,
        ),
  ];

  final SizeClass horizontal = sizeClassForWidth(viewSize.width);
  final SizeClass vertical = sizeClassForHeight(viewSize.height);

  if (!isFoldable) {
    return FoldableData(
      capabilities: const FoldableCapabilities(
        supportLevel: FoldableSupportLevel.availableNoHinge,
        isFoldable: false,
        hingeApiPresent: false,
        regionApiPresent: true,
        angleUnitVerified: false,
        strategy: kFoldDivisionStrategy,
      ),
      status: HingeStatus.unknown,
      angleDegrees: null,
      regions: List<ReservedRegion>.unmodifiable(occlusions),
      displayFeatures: const <DisplayFeature>[],
      horizontalSizeClass: horizontal,
      verticalSizeClass: vertical,
    );
  }

  final HingeStatus status = _posture(folds, angle, config);
  final bool divisionActive = status == HingeStatus.partiallyOpen;

  final List<ReservedRegion> regions = <ReservedRegion>[
    for (final DisplayFeature fold in folds)
      ReservedRegion(
        kind: ReservedRegionKind.division,
        bounds: config.enabled
            ? _divisionBounds(fold.bounds, viewSize, config.divisionExtent)
            : fold.bounds,
        isActive: divisionActive,
      ),
    ...occlusions,
  ];

  return FoldableData(
    capabilities: FoldableCapabilities(
      supportLevel: FoldableSupportLevel.available,
      isFoldable: true,
      hingeApiPresent: hasHingeSensor,
      regionApiPresent: true,
      // Android documents its hinge angle sensor in degrees, 0 closed.
      angleUnitVerified: hasHingeSensor,
      strategy: kFoldDivisionStrategy,
    ),
    status: status,
    angleDegrees: angle,
    regions: List<ReservedRegion>.unmodifiable(regions),
    displayFeatures: const <DisplayFeature>[],
    horizontalSizeClass: horizontal,
    verticalSizeClass: vertical,
  );
}

HingeStatus _posture(
  List<DisplayFeature> folds,
  double? angle,
  FoldDivisionConfig config,
) {
  final bool always = folds.isNotEmpty &&
      config.enabled &&
      config.activation == DivisionActivation.always;

  if (angle != null) {
    // A shut device shows no fold. One still listed is stale.
    if (angle <= kClosedAngleThreshold) return HingeStatus.closed;
    return always ? HingeStatus.partiallyOpen : postureForAngle(angle);
  }

  // No reading says nothing about the hinge. `closed` needs an angle.
  if (folds.isEmpty) return HingeStatus.unknown;
  if (always) return HingeStatus.partiallyOpen;
  // Not a switch: the web `dart:ui` has a fourth state, `postureFlipped`,
  // that the native one lacks, so no switch is exhaustive on both. Any state
  // other than these two says nothing about the hinge.
  final DisplayFeatureState state = folds.first.state;
  if (state == DisplayFeatureState.postureHalfOpened) {
    return HingeStatus.partiallyOpen;
  }
  if (state == DisplayFeatureState.postureFlat) return HingeStatus.fullyOpen;
  return HingeStatus.unknown;
}

/// Whether [fold] runs top to bottom in a window of [viewSize].
///
/// The window edges decide: a feature that reaches the top and the bottom
/// edge stands upright, one that reaches the left and the right edge lies
/// flat. A feature that reaches both pairs, or neither, or a window with no
/// size yet, falls back to the shape of the feature.
bool _standsUpright(Rect fold, Size viewSize) {
  if (viewSize.width > 0 && viewSize.height > 0) {
    final bool spansHeight = fold.top <= 0 && fold.bottom >= viewSize.height;
    final bool spansWidth = fold.left <= 0 && fold.right >= viewSize.width;
    if (spansHeight != spansWidth) return spansHeight;
  }
  return fold.height >= fold.width;
}

Rect _divisionBounds(Rect fold, Size viewSize, double extent) {
  final bool hasSize = viewSize.width > 0 && viewSize.height > 0;
  final Rect division;
  if (_standsUpright(fold, viewSize)) {
    // Never narrower than a hinge that hides pixels.
    final double half = math.max(extent, fold.width) / 2;
    final double centre = fold.center.dx;
    division = Rect.fromLTRB(
      centre - half,
      hasSize ? 0 : fold.top,
      centre + half,
      hasSize ? viewSize.height : fold.bottom,
    );
  } else {
    final double half = math.max(extent, fold.height) / 2;
    final double centre = fold.center.dy;
    division = Rect.fromLTRB(
      hasSize ? 0 : fold.left,
      centre - half,
      hasSize ? viewSize.width : fold.right,
      centre + half,
    );
  }
  if (!hasSize) return division;
  // A fold near an edge would reach outside the window. Cut it to fit.
  return Rect.fromLTRB(
    division.left.clamp(0.0, viewSize.width),
    division.top.clamp(0.0, viewSize.height),
    division.right.clamp(0.0, viewSize.width),
    division.bottom.clamp(0.0, viewSize.height),
  );
}

/// The direction the first fold or hinge in [logicalFeatures] runs in, or
/// null when there is none.
///
/// [Axis.vertical] is a fold that runs top to bottom. The window edges the
/// feature reaches decide, and its shape when they do not.
Axis? foldAxisOf({
  required Size windowSize,
  required Iterable<DisplayFeature> logicalFeatures,
}) {
  for (final DisplayFeature feature in logicalFeatures) {
    if (feature.type == DisplayFeatureType.fold ||
        feature.type == DisplayFeatureType.hinge) {
      return _standsUpright(feature.bounds, windowSize)
          ? Axis.vertical
          : Axis.horizontal;
    }
  }
  return null;
}

/// Picks the window of an emulated device that stands for the real one.
///
/// With a hinge sensor that has delivered a [hingeAngle], the angle decides
/// which display it is. The engine's feature list cannot: it can be empty on
/// an open device and can hold a stale fold on a shut one.
///
/// - [kClosedAngleThreshold] or less: the outer display, even with a fold
///   listed.
/// - Above it: the inner display, even with no fold listed. The fold axis
///   comes from the first of these that answers:
///   1. A fold or hinge in [logicalFeatures] (see [foldAxisOf]).
///   2. [rememberedFoldAxis], the axis last seen for a window of this
///      orientation.
///   3. The window aspect: wider than tall gives a fold that runs top to
///      bottom, any other window one that runs left to right.
///
/// With no hinge sensor, or no angle reading yet, the feature list decides:
///
/// - A fold or hinge that crosses the window means the inner display. It
///   crosses when its centre line lies between two opposite window edges. A
///   fold on an edge, such as the one beside a split screen half, splits
///   nothing and counts as no fold.
/// - No such fold means the outer display.
///
/// A fold that runs top to bottom gives [EmulatedWindowKind.innerLandscape]
/// and one that runs left to right gives [EmulatedWindowKind.innerPortrait].
/// The outer display is [EmulatedWindowKind.outerLandscape] for a window
/// wider than it is tall and [EmulatedWindowKind.outerPortrait] otherwise.
///
/// [windowSize] and the feature bounds are in logical pixels.
EmulatedWindowKind selectEmulatedWindow({
  required Size windowSize,
  required Iterable<DisplayFeature> logicalFeatures,
  double? hingeAngle,
  bool hasHingeSensor = false,
  Axis? rememberedFoldAxis,
}) {
  final bool landscape = windowSize.width > windowSize.height;
  final EmulatedWindowKind outer = landscape
      ? EmulatedWindowKind.outerLandscape
      : EmulatedWindowKind.outerPortrait;
  EmulatedWindowKind inner(Axis axis) => axis == Axis.vertical
      ? EmulatedWindowKind.innerLandscape
      : EmulatedWindowKind.innerPortrait;

  if (hasHingeSensor && hingeAngle != null && !hingeAngle.isNaN) {
    if (hingeAngle <= kClosedAngleThreshold) return outer;
    return inner(
      foldAxisOf(windowSize: windowSize, logicalFeatures: logicalFeatures) ??
          rememberedFoldAxis ??
          (landscape ? Axis.vertical : Axis.horizontal),
    );
  }

  for (final DisplayFeature feature in logicalFeatures) {
    if (feature.type != DisplayFeatureType.fold &&
        feature.type != DisplayFeatureType.hinge) {
      continue;
    }
    final Rect fold = feature.bounds;
    if (_standsUpright(fold, windowSize)) {
      if (fold.center.dx > 0 && fold.center.dx < windowSize.width) {
        return inner(Axis.vertical);
      }
    } else if (fold.center.dy > 0 && fold.center.dy < windowSize.height) {
      return inner(Axis.horizontal);
    }
  }
  return outer;
}

/// [data] as an app in the emulated window [state] sees it.
///
/// A pure function. [data] is a snapshot of the real window, as
/// [emulateDivision] builds it. The result is in the coordinates of the
/// emulated window:
///
/// - The regions are replaced. A state with a fold gets one `division`,
///   `config.divisionExtent` thick, centred on the fold of the state and
///   running the whole window. It is active while the posture is
///   `partiallyOpen`. Each occlusion of the state becomes an
///   active `occlusion` region. Regions of the real window (the real fold,
///   the camera cutout) are dropped: their bounds belong to another
///   coordinate space and the emulated device does not have them.
/// - The size classes come from the window size of the state.
/// - `displayFeatures` is empty, for the scope to fill from its bridge mode.
/// - Capabilities and hinge angle are kept. So is the posture, with one
///   exception: under `DivisionActivation.always` a state with a fold reads
///   `partiallyOpen` unless the posture is `closed`. The real window can
///   lack a fold where the emulated one has it, and [emulateDivision] only
///   applies `always` to a fold it was given.
FoldableData emulateDeviceData({
  required FoldableData data,
  required EmulatedDeviceState state,
  required FoldDivisionConfig config,
}) {
  final Rect? division = state.divisionRect(config.divisionExtent);
  final HingeStatus status = division != null &&
          config.enabled &&
          config.activation == DivisionActivation.always &&
          data.status != HingeStatus.closed
      ? HingeStatus.partiallyOpen
      : data.status;
  return FoldableData(
    capabilities: data.capabilities,
    status: status,
    angleDegrees: data.angleDegrees,
    regions: List<ReservedRegion>.unmodifiable(<ReservedRegion>[
      if (division != null)
        ReservedRegion(
          kind: ReservedRegionKind.division,
          bounds: division,
          isActive: status == HingeStatus.partiallyOpen,
        ),
      for (final Rect occlusion in state.occlusions)
        ReservedRegion(
          kind: ReservedRegionKind.occlusion,
          bounds: occlusion,
          isActive: true,
        ),
    ]),
    displayFeatures: const <DisplayFeature>[],
    horizontalSizeClass: sizeClassForWidth(state.windowSize.width),
    verticalSizeClass: sizeClassForHeight(state.windowSize.height),
  );
}
