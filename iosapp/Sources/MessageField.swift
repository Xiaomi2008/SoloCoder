import SwiftUI
import UIKit

/// The box a message is typed in. A `TextField` answers a press only on its line of text,
/// not on the padding around it, and never offers to paste a picture.
struct MessageField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    /// Nil where pictures cannot be sent: Paste is then not offered for one.
    var onPictures: (([Data]) -> Void)?

    private static let lines: CGFloat = 8

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PasteView {
        let view = PasteView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: PasteView, context: Context) {
        context.coordinator.field = self
        // Setting the same text again would break off a word being composed in Chinese.
        if view.text != text { view.text = text }
        view.placeholder.text = placeholder
        view.placeholder.isHidden = !text.isEmpty
        view.accessibilityLabel = placeholder
        view.onPictures = onPictures
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let wanted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let inset = uiView.textContainerInset
        let most = (uiView.font?.lineHeight ?? 20) * Self.lines + inset.top + inset.bottom
        return CGSize(width: width, height: ceil(min(wanted, most)))
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var field: MessageField
        init(_ field: MessageField) { self.field = field }

        func textViewDidChange(_ view: UITextView) {
            field.text = view.text
            (view as? PasteView)?.placeholder.isHidden = !view.text.isEmpty
        }
    }
}

final class PasteView: UITextView {
    let placeholder = UILabel()
    var onPictures: (([Data]) -> Void)?

    init() {
        super.init(frame: .zero, textContainer: nil)
        placeholder.font = .preferredFont(forTextStyle: .body)
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = .placeholderText
        placeholder.isAccessibilityElement = false
        addSubview(placeholder)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = textContainerInset
        placeholder.frame = CGRect(x: inset.left, y: inset.top, width: max(0, bounds.width - inset.left - inset.right),
                                   height: placeholder.intrinsicContentSize.height)
    }

    /// Text wins where the clipboard has both, as it does after copying from a document.
    private var pictureCopied: Bool {
        onPictures != nil && UIPasteboard.general.hasImages && !UIPasteboard.general.hasStrings
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), pictureCopied { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        guard pictureCopied else { return super.paste(sender) }
        onPictures?((UIPasteboard.general.images ?? []).compactMap { $0.jpegData(compressionQuality: 0.95) })
    }
}
