import SwiftUI
import UIKit

/// Read-only text the user can select a range of, with the usual drag handles, and copy.
///
/// **Why this bridges UIKit.** CLAUDE.md §8 keeps UI in SwiftUI and allows a
/// `UIViewRepresentable` only where the capability genuinely isn't reachable otherwise. This is
/// one of those places. SwiftUI's `.textSelection(.enabled)` selects a `Text` as one indivisible
/// unit: press it and the whole comment highlights, with no way to grab a phrase out of the
/// middle. A non-editable `UITextView` is the only iOS control that gives per-character
/// selection with start and end handles.
///
/// The edit menu is trimmed to Copy once a range is selected, so Share and the rest of the
/// system suggestions stay out of the way. With nothing selected yet the system's own
/// suggestions are left alone, because that is where Select and Select All live and they are
/// how the user gets a selection in the first place.
///
/// Sizing goes through `sizeThatFits`, which reads the width SwiftUI proposes and returns the
/// height the text needs at that width. Scrolling is off so the view lays out at full height
/// inside the surrounding `ScrollView` instead of becoming a nested scroller.
@available(iOS 17.0, *)
struct SelectableText: UIViewRepresentable {
    let text: String
    var font: UIFont = .preferredFont(forTextStyle: .subheadline)
    var color: UIColor = .label

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        // A UITextView carries default padding that a Text does not. Zeroing both keeps the
        // comment body flush with the author line above it.
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        var needsNewSize = false
        if view.text != text {
            view.text = text
            needsNewSize = true
        }
        if view.font != font {
            view.font = font
            needsNewSize = true
        }
        if view.textColor != color {
            view.textColor = color
        }
        if needsNewSize {
            context.coordinator.invalidateSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIView.layoutFittingCompressedSize.width
        return context.coordinator.sizeThatFits(width: width, view: uiView)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate {
        private var cachedWidth: CGFloat?
        private var cachedSize: CGSize?

        func invalidateSize() {
            cachedWidth = nil
            cachedSize = nil
        }

        func sizeThatFits(width: CGFloat, view: UITextView) -> CGSize {
            if let cachedWidth, let cachedSize, abs(cachedWidth - width) < 0.5 {
                return cachedSize
            }
            let fitted = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            let size = CGSize(width: width, height: fitted.height)
            cachedWidth = width
            cachedSize = size
            return size
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0 else { return UIMenu(children: suggestedActions) }
            let selected = (textView.text as NSString).substring(with: range)
            let copy = UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = selected
            }
            return UIMenu(children: [copy])
        }
    }
}
