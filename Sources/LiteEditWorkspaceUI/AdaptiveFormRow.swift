import AppKit

/// Keeps a form's fields mounted while narrow panes stack the caption above the controls.
package final class AdaptiveFormRow: NSStackView {
    private let label: NSTextField
    private let spacer = NSView()
    private let fields: NSStackView
    private let labelWidth: NSLayoutConstraint
    private let fieldsWidth: NSLayoutConstraint
    private let compactBelow: CGFloat
    private let wideAlignment: NSLayoutConstraint.Attribute
    private let expandsFields: Bool

    package init(label: NSTextField, controls: [NSView], compactBelow: CGFloat,
                 spacing: CGFloat, wideAlignment: NSLayoutConstraint.Attribute = .centerY) {
        self.label = label
        fields = NSStackView(views: controls)
        fields.spacing = spacing
        fields.alignment = wideAlignment
        labelWidth = label.widthAnchor.constraint(equalToConstant: 0)
        fieldsWidth = fields.widthAnchor.constraint(equalToConstant: 0)
        self.compactBelow = compactBelow
        self.wideAlignment = wideAlignment
        expandsFields = controls.contains { ($0 as? NSTextField)?.isEditable == true || $0 is NSSlider }
        super.init(frame: .zero)
        self.spacing = spacing
        alignment = wideAlignment
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = label.stringValue
        addArrangedSubview(label)
        addArrangedSubview(spacer)
        addArrangedSubview(fields)
        labelWidth.priority = .init(999)
        fieldsWidth.priority = .init(998)
        NSLayoutConstraint.activate([labelWidth, fieldsWidth])
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override func layout() {
        let compact = bounds.width < compactBelow
        let layout: NSUserInterfaceLayoutOrientation = compact ? .vertical : .horizontal
        if orientation != layout {
            orientation = layout
            alignment = compact ? .leading : wideAlignment
            spacer.isHidden = compact
        }
        let width = bounds.width
        let labelFit = max(0, label.intrinsicContentSize.width)
        let caption = min(width, labelFit)
        let remainder = compact ? width : max(0, width - caption - 2 * spacing)
        let fieldFit = fields.arrangedSubviews.reduce(fields.spacing * CGFloat(max(0, fields.arrangedSubviews.count - 1))) {
            $0 + $1.fittingSize.width
        }
        let controlWidth = expandsFields ? remainder : min(remainder, fieldFit)
        if labelWidth.constant != caption { labelWidth.constant = caption }
        if fieldsWidth.constant != controlWidth { fieldsWidth.constant = controlWidth }
        super.layout()
    }
}
