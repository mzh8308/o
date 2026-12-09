import SwiftUI

nonisolated enum GlassGeometry {
  /// Interactive glass's pressed outline does not clamp oversized radii like
  /// a resting RoundedRectangle path does. Pass it a radius that already fits.
  static func radius(_ radius: CGFloat, height: CGFloat) -> CGFloat {
    min(max(0, radius), max(0, height) / 2)
  }
}

extension View {
  /// Liquid Glass, optionally tinted or interactive. On iOS 18 this renders the
  /// material fallback in `GlassCompat.swift`.
  func openCodeGlass<S: Shape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
    var glass = OCGlass.regular
    if let tint { glass = glass.tint(tint) }
    if interactive { glass = glass.interactive() }
    return ocGlassEffect(glass, in: shape)
  }

  /// Native prominent glass. Keeping this here prevents custom blue rectangles
  /// from drifting away from the platform's interaction and accessibility states.
  func openCodePrimaryButton() -> some View {
    buttonStyle(.borderedProminent)
      .controlSize(.large)
  }

  /// Neutral companion to the primary action.
  func openCodeSecondaryButton() -> some View {
    buttonStyle(.bordered)
      .controlSize(.large)
  }
}
