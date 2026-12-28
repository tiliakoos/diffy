import CoreGraphics
import SwiftUI
import DiffyCore
import Foundation

/// Live drag-to-reorder for the popover's project cards.
///
/// Built from a snapshot of every card's frame (in scroll-content coordinates) when the drag
/// starts. The grabbed card follows the pointer; the ones it passes slide out of its way.
/// Everything is a visual offset: nothing changes height, so the `NSPopover` never resizes
/// mid-drag. The store is only touched on drop.
struct PlatterReorder: Equatable {
    /// The grabbed card.
    let id: UUID
    /// Every card, in display order.
    let siblings: [UUID]
    /// Each card's vertical extent when the drag started.
    let spans: [UUID: ClosedRange<CGFloat>]
    let spacing: CGFloat
    let startScrollOffset: CGFloat
    var pointerTranslation: CGFloat = 0
    /// Set when dropping or cancelling, so the grabbed card animates into its resting place.
    var settledTranslation: CGFloat?

    /// Nil when the card has nowhere to go or a frame is missing.
    init?(id: UUID, siblings: [UUID], frames: [UUID: CGRect], spacing: CGFloat, scrollOffset: CGFloat) {
        guard siblings.count > 1, siblings.contains(id) else { return nil }
        var spans: [UUID: ClosedRange<CGFloat>] = [:]
        for sibling in siblings {
            guard let frame = frames[sibling] else { return nil }
            spans[sibling] = frame.minY...frame.maxY
        }
        self.id = id
        self.siblings = siblings
        self.spans = spans
        self.spacing = spacing
        self.startScrollOffset = scrollOffset
    }

    var originalIndex: Int { siblings.firstIndex(of: id) ?? 0 }

    /// How far the grabbed card sits from home, kept within the siblings' combined extent.
    func translation(scrollOffset: CGFloat) -> CGFloat {
        if let settledTranslation { return settledTranslation }
        guard let own = spans[id], let first = siblings.first.flatMap({ spans[$0] }),
              let last = siblings.last.flatMap({ spans[$0] })
        else { return 0 }
        let raw = pointerTranslation + scrollOffset - startScrollOffset
        return min(max(raw, first.lowerBound - own.lowerBound), last.upperBound - own.upperBound)
    }

    /// Where the grabbed sibling would land if dropped now. Moving up, it passes a sibling once
    /// its top edge crosses that sibling's middle; moving down, once its bottom edge does. Edges,
    /// not its own middle, so a tall card can still pass a short row at either end.
    func targetIndex(scrollOffset: CGFloat) -> Int {
        guard let own = spans[id] else { return originalIndex }
        let shift = translation(scrollOffset: scrollOffset)
        let top = own.lowerBound + shift
        let bottom = own.upperBound + shift
        var target = originalIndex
        for (index, sibling) in siblings.enumerated() where sibling != id {
            guard let span = spans[sibling] else { continue }
            let middle = (span.lowerBound + span.upperBound) / 2
            if index < originalIndex, top < middle { target = min(target, index) }
            if index > originalIndex, bottom > middle { target = max(target, index) }
        }
        return target
    }

    /// Vertical offset to draw a card at.
    func offset(for card: UUID, scrollOffset: CGFloat) -> CGFloat {
        if card == id { return translation(scrollOffset: scrollOffset) }
        guard let index = siblings.firstIndex(of: card), let own = spans[id] else { return 0 }
        let target = targetIndex(scrollOffset: scrollOffset)
        let shift = own.upperBound - own.lowerBound + spacing
        if index > originalIndex, index <= target { return -shift }
        if index >= target, index < originalIndex { return shift }
        return 0
    }

    /// The translation that puts the grabbed card exactly in the slot at `target`.
    func restingTranslation(for target: Int) -> CGFloat {
        let height: (UUID) -> CGFloat = { sibling in
            guard let span = self.spans[sibling] else { return 0 }
            return span.upperBound - span.lowerBound + self.spacing
        }
        if target > originalIndex {
            return siblings[(originalIndex + 1)...target].map(height).reduce(0, +)
        }
        if target < originalIndex {
            return -siblings[target..<originalIndex].map(height).reduce(0, +)
        }
        return 0
    }

    /// The siblings' new order after dropping at `target`.
    func order(droppingAt target: Int) -> [UUID] {
        var ids = siblings
        ids.remove(at: originalIndex)
        ids.insert(id, at: min(max(target, 0), ids.count))
        return ids
    }
}

/// The scroll view's position and size, as the drag needs them.
struct ScrollMetrics: Equatable {
    var offset: CGFloat = 0
    var viewport: CGFloat = 0
    var content: CGFloat = 0
}

/// Makes a platter's header the place to grab it: an open hand on hover, a closed one while
/// dragging, and the drag gesture. Clicks still reach the ⋯ menu; a drag needs 3 pt of travel.
struct ReorderHandle<DragGestureType: Gesture>: ViewModifier {
    let isEnabled: Bool
    let isDragging: Bool
    let gesture: DragGestureType
    let onHover: (Bool) -> Void

    func body(content: Content) -> some View {
        if isEnabled {
            content
                .contentShape(Rectangle())
                .onHover(perform: onHover)
                .pointerStyle(isDragging ? .grabActive : .grabIdle)
                .gesture(gesture)
        } else {
            content
        }
    }
}
