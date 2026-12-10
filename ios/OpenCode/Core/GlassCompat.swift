import SwiftUI
import UIKit

/// Liquid Glass on iOS 26, and a native material on iOS 18.
///
/// The UI is written against `Glass`, `glassEffect`, `GlassEffectContainer`,
/// `glassEffectID`, `glassEffectTransition` and `glassEffectUnion`. Every
/// helper here forwards to the real API behind `#available(iOS 26)` and falls
/// back to the platform's own material below it: no call site needs a version
/// check, and iOS 26 keeps its native glass and morphs.
struct OCGlass {
  enum Kind: Equatable {
    case regular
    /// No glass at all, so a view stays mounted through a morph.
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

  @available(iOS 26.0, *)
  var native: Glass {
    if kind == .identity { return .identity }
    let base = tintColor.map { Glass.regular.tint($0) } ?? Glass.regular
    return isInteractive ? base.interactive() : base
  }
}

/// Stand-in for `GlassEffectTransition`.
enum OCGlassTransition {
  case identity
  case materialize
  case matchedGeometry

  @available(iOS 26.0, *)
  var native: GlassEffectTransition {
    switch self {
    case .identity: .identity
    case .materialize: .materialize
    case .matchedGeometry: .matchedGeometry
    }
  }
}

/// `GlassEffectContainer` on iOS 26; the content on iOS 18, where there is no
/// glass morph to coordinate.
struct OCGlassEffectContainer<Content: View>: View {
  var spacing: CGFloat
  let content: () -> Content

  init(spacing: CGFloat = 0, @ViewBuilder content: @escaping () -> Content) {
    self.spacing = spacing
    self.content = content
  }

  var body: some View {
    if #available(iOS 26.0, *) {
      GlassEffectContainer(spacing: spacing) { content() }
    } else {
      content()
    }
  }
}

extension View {
  @ViewBuilder
  func ocGlassEffect<S: Shape>(_ glass: OCGlass = .regular, in shape: S) -> some View {
    if #available(iOS 26.0, *) {
      glassEffect(glass.native, in: shape)
    } else {
      modifier(OCGlassModifier(glass: glass, shape: shape))
    }
  }

  @ViewBuilder
  func ocGlassEffectID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
    if #available(iOS 26.0, *) {
      glassEffectID(id, in: namespace)
    } else {
      self
    }
  }

  @ViewBuilder
  func ocGlassEffectTransition(_ transition: OCGlassTransition) -> some View {
    if #available(iOS 26.0, *) {
      glassEffectTransition(transition.native)
    } else {
      self
    }
  }

  @ViewBuilder
  func ocGlassEffectUnion<ID: Hashable & Sendable>(id: ID, namespace: Namespace.ID) -> some View {
    if #available(iOS 26.0, *) {
      glassEffectUnion(id: id, namespace: namespace)
    } else {
      self
    }
  }
}

extension ButtonRole {
  /// `ButtonRole.close` arrived in iOS 26; before it, cancellation is the
  /// system's closest treatment for a sheet's X.
  static var ocClose: ButtonRole {
    if #available(iOS 26.0, *) { .close } else { .cancel }
  }
}

/// A sheet's toolbar X.
///
/// Both `ButtonRole.close` and the label-less `Button(role:action:)` are
/// iOS 26, so a bare `Button(role: .ocClose)` still resolves to an
/// unavailable initializer below it. iOS 26 keeps the system's own close
/// button; earlier releases draw the same xmark the system would.
struct OCCloseButton: View {
  var action: () -> Void

  var body: some View {
    if #available(iOS 26.0, *) {
      Button(role: .close) { action() }
    } else {
      Button(action: { action() }) {
        Image(systemName: "xmark")
      }
      // `ButtonRole.close` carries the label on iOS 26; the drawn xmark needs
      // its own.
      .accessibilityLabel(Text("Close"))
    }
  }
}

/// The iOS 18 fallback: the platform's material in the control's shape, with
/// the caller's tint and the system's Reduce Transparency behavior. No stroke
/// and no synthetic highlight, so it reads as a standard iOS 18 surface.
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
            shape.fill(
              colorScheme == .dark
                ? Color.white.opacity(0.08)
                : Color.white.opacity(0.72)
            )
          }
          if let tintColor = glass.tintColor {
            shape.fill(tintColor)
          }
          shape.stroke(
            colorScheme == .dark
              ? Color.white.opacity(0.16)
              : Color.black.opacity(0.09),
            lineWidth: 0.5
          )
        }
      }
    }
  }
}
