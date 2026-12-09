import UIKit

/// `UIScrollEdgeEffect.Style` without the iOS 26 type.
enum OCScrollEdgeEffectStyle: String {
  case soft
  case hard
}

/// iOS 18 fallback for the iOS 26 scroll edge effect APIs. Before iOS 26 a
/// scroll view has no system edge effect to show or configure, so every
/// getter reports the effect as hidden and every setter is a no-op.
///
/// The getter contract is deliberate: below iOS 26 `true` means "there is no
/// system edge", and callers already treat that as "the app draws its own
/// edge". Keep that in mind when adding a caller.
extension UIScrollView {
  var ocTopEdgeEffectIsHidden: Bool {
    get {
      if #available(iOS 26.0, *) { return topEdgeEffect.isHidden }
      return true
    }
    set {
      if #available(iOS 26.0, *) { topEdgeEffect.isHidden = newValue }
    }
  }

  var ocTopEdgeEffectStyle: OCScrollEdgeEffectStyle {
    get {
      if #available(iOS 26.0, *) { return topEdgeEffect.style == .hard ? .hard : .soft }
      return .soft
    }
    set {
      if #available(iOS 26.0, *) { topEdgeEffect.style = newValue == .hard ? .hard : .soft }
    }
  }

  var ocBottomEdgeEffectIsHidden: Bool {
    get {
      if #available(iOS 26.0, *) { return bottomEdgeEffect.isHidden }
      return true
    }
    set {
      if #available(iOS 26.0, *) { bottomEdgeEffect.isHidden = newValue }
    }
  }

  var ocBottomEdgeEffectStyle: OCScrollEdgeEffectStyle {
    get {
      if #available(iOS 26.0, *) { return bottomEdgeEffect.style == .hard ? .hard : .soft }
      return .soft
    }
    set {
      if #available(iOS 26.0, *) { bottomEdgeEffect.style = newValue == .hard ? .hard : .soft }
    }
  }
}

/// `UIScrollEdgeElementContainerInteraction` without referencing the iOS 26
/// type from a stored property. On iOS 18 it is inert: there is no system
/// edge effect for the container to define.
@MainActor
final class OCScrollEdgeElementContainerInteraction {
  private let interaction: AnyObject?

  init(edge: UIRectEdge) {
    if #available(iOS 26.0, *) {
      let interaction = UIScrollEdgeElementContainerInteraction()
      interaction.edge = edge
      self.interaction = interaction
    } else {
      interaction = nil
    }
  }

  var scrollView: UIScrollView? {
    get {
      if #available(iOS 26.0, *),
         let interaction = interaction as? UIScrollEdgeElementContainerInteraction {
        return interaction.scrollView
      }
      return nil
    }
    set {
      if #available(iOS 26.0, *),
         let interaction = interaction as? UIScrollEdgeElementContainerInteraction {
        interaction.scrollView = newValue
      }
    }
  }

  func attach(to view: UIView) {
    if #available(iOS 26.0, *),
       let interaction = interaction as? UIScrollEdgeElementContainerInteraction {
      view.addInteraction(interaction)
    }
  }
}
