import SwiftUI

/// iOS 18 fallback for the Liquid Glass APIs the app was written against.
///
/// The UI uses `Glass`, `glassEffect`, `GlassEffectContainer`, `glassEffectID`,
/// `glassEffectTransition` and `glassEffectUnion`, which only exist on iOS 26.
/// On iOS 18 the same call sites render a thin material in the same shape,
/// tint and interaction affordances, so no call site needs an availability
/// check.
struct OCGlass {
  enum Kind: Equatable {
    case regular
    case identity
  }

  var kind: Kind
  var tintColor: Color?
  var isInteractive: Bool

  init(kind: Kind = .regular, tintColor: Color? = nil, isInteractive: Bool = false) {
    self.kind = kind
    self.tintColor = tintColor
    self.isInteractive = isInteractive
  }

  static let regular = OCGlass()
  /// No glass at all, so a view stays mounted through a morph.
  static let identity = OCGlass(kind: .identity)

  func tint(_ color: Color?) -> OCGlass {
    var glass = self
    glass.tintColor = color
    return glass
  }

  func interactive(_ enabled: Bool = true) -> OCGlass {
    var glass = self
    glass.isInteractive = enabled
    return glass
  }
}

/// Stand-in for `GlassEffectTransition`.
struct OCGlassTransition {
  static let identity = OCGlassTransition()
  static let materialize = OCGlassTransition()
  static let matchedGeometry = OCGlassTransition()
}

/// Stand-in for `GlassEffectContainer`. The container only coordinates morphing
/// between glass surfaces; the material fallback has nothing to coordinate.
struct OCGlassEffectContainer<Content: View>: View {
  var spacing: CGFloat
  let content: () -> Content

  init(spacing: CGFloat = 0, @ViewBuilder content: @escaping () -> Content) {
    self.spacing = spacing
    self.content = content
  }

  var body: some View { content() }
}

extension View {
  func ocGlassEffect<S: Shape>(_ glass: OCGlass = .regular, in shape: S) -> some View {
    modifier(OCGlassModifier(glass: glass, shape: shape))
  }

  func ocGlassEffectID<ID: Hashable>(_ id: ID, in namespace: Namespace.ID) -> some View { self }

  func ocGlassEffectTransition(_ transition: OCGlassTransition) -> some View { self }

  func ocGlassEffectUnion<ID: Hashable>(id: ID, namespace: Namespace.ID) -> some View { self }
}

private struct OCGlassModifier<S: Shape>: ViewModifier {
  let glass: OCGlass
  let shape: S

  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorScheme) private var colorScheme

  func body(content: Content) -> some View {
    content.background {
      if glass.kind == .identity {
        Color.clear
      } else {
        ZStack {
          if reduceTransparency {
            shape.fill(Color(.secondarySystemBackground))
          } else {
            shape.fill(Material.ultraThinMaterial)
          }
          if let tintColor = glass.tintColor {
            shape.fill(tintColor.opacity(reduceTransparency ? 0.35 : 0.22))
          }
          shape.stroke(
            Color.white.opacity(colorScheme == .dark ? 0.16 : 0.35),
            lineWidth: 0.5
          )
        }
      }
    }
  }
}
