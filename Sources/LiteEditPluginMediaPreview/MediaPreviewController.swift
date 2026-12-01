import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import IOSurface
import LiteEditCore
import PDFKit

@MainActor
package final class MediaPreviewController: NSViewController, PDFDocumentDelegate {
    package let asset: MediaAsset
    package let tabID: EditorTabID
    private let cache: MediaRasterCache
    private let openSource: () -> Void
    private let source: String?
    package var onViewportChange: (() -> Void)?
    private var initial: SessionMediaViewState
    private var work: Task<Void, Never>?
    private var resolutionWork: Task<Void, Never>?
    private var imageHost: ImageZoomScroll?
    package private(set) var pdfView: MediaPDFView?
    package private(set) var tablePreview: DelimitedTablePreview?
    package private(set) var isReady = false
    package private(set) var previewError: String?
    private var closed = false
    private var resolution = 0
    private var rasterMaximum: CGFloat?
    private var matches: [PDFSelection] = []
    private var matchIndex = -1
    private var query = ""
    private let pageLabel = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let body = NSView()
    private let toolbar = NSStackView()
    private let controls = NSStackView()
    private let find = NSSearchField()
    private var unlockButton: NSButton?
    private var lastCanvasSize = CGSize.zero

    package init(asset: MediaAsset, tabID: EditorTabID, state: SessionMediaViewState, cache: MediaRasterCache,
         source: String? = nil, openSource: @escaping () -> Void) {
        self.asset = asset
        self.tabID = tabID
        initial = state
        self.cache = cache
        self.openSource = openSource
        self.source = source
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override func loadView() {
        let canvas = AppearanceBackgroundView(fillColor: .textBackgroundColor)
        view = canvas
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 6
        toolbar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        controls.spacing = 4
        controls.alignment = .centerY
        toolbar.addArrangedSubview(controls)
        pageLabel.lineBreakMode = .byTruncatingTail
        pageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toolbar.addArrangedSubview(pageLabel)
        if asset.kind.hasEditableSource {
            let button = NSButton(title: L10n.text("Open Source"), target: self, action: #selector(showSource))
            button.bezelStyle = .rounded
            toolbar.addArrangedSubview(button)
        }
        if asset.kind == .pdf {
            controls.addArrangedSubview(button("chevron.left", "Previous Page", #selector(previousPage)))
            controls.addArrangedSubview(button("chevron.right", "Next Page", #selector(nextPage)))
            find.placeholderString = L10n.text("Find in PDF")
            find.setAccessibilityLabel(L10n.text("Find in PDF"))
            find.sendsSearchStringImmediately = false
            find.sendsWholeSearchString = true
            find.target = self
            find.action = #selector(searchPDF)
            find.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
            toolbar.addArrangedSubview(find)
        }
        if asset.kind.tableDelimiter == nil {
            controls.addArrangedSubview(button("minus.magnifyingglass", "Zoom Out", #selector(zoomOut)))
            controls.addArrangedSubview(button("plus.magnifyingglass", "Zoom In", #selector(zoomIn)))
            controls.addArrangedSubview(button("arrow.up.left.and.arrow.down.right", "Zoom to Fit", #selector(zoomFit)))
        }

        for item in [toolbar, body, message] { item.translatesAutoresizingMaskIntoConstraints = false }
        canvas.addSubview(toolbar)
        canvas.addSubview(body)
        body.addSubview(message)
        message.alignment = .center
        message.stringValue = L10n.text("Loading preview…")
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: canvas.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            body.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            message.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor, multiplier: 0.85),
        ])
        start()
    }

    package override func viewDidLayout() {
        super.viewDidLayout()
        guard let host = imageHost, host.fitMode, host.contentSize != lastCanvasSize else { return }
        lastCanvasSize = host.contentSize
        host.fit()
    }

    private func button(_ symbol: String, _ english: String, _ action: Selector) -> NSButton {
        let label = L10n.text(english)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
        let button = NSButton(image: image, target: self, action: action)
        button.bezelStyle = .texturedRounded
        button.toolTip = label
        button.setAccessibilityLabel(label)
        return button
    }

    private func showCanvas(_ canvas: NSView) {
        canvas.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(canvas, positioned: .below, relativeTo: message)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: body.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        body.layoutSubtreeIfNeeded()
    }

    private func start() {
        let asset = self.asset
        switch asset.kind {
        case .raster:
            loadRaster(at: 1024)
        case .svg:
            work = Task { [weak self, source] in
                let decode = Task.detached(priority: .userInitiated) {
                    if let source {
                        guard source.utf8.count <= MediaSVG.sourceByteLimit else { throw MediaError.svg }
                        return try MediaSVG.inspect(Data(source.utf8))
                    }
                    return try MediaSVG.inspect(asset.url)
                }
                do {
                    let source = try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
                    try Task.checkCancellation()
                    let image = try await MediaSVG.image(from: source)
                    guard let self, !self.closed, !Task.isCancelled else { return }
                    self.showImage(image, naturalSize: source.size ?? image.size)
                    self.pageLabel.stringValue = source.metadata ?? ""
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.showError(error is MediaError ? error : MediaError.svg)
                }
            }
        case .csv, .tsv:
            if let delimiter = asset.kind.tableDelimiter { loadTable(delimiter) }
        case .pdf:
            work = Task { [weak self] in
                let decode = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    guard let document = PDFDocument(url: asset.url) else { throw MediaError.pdf }
                    return document
                }
                do {
                    let document = try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
                    guard let self, !self.closed, !Task.isCancelled else { return }
                    self.showPDF(document)
                } catch {
                    if !Task.isCancelled { self?.showError(error) }
                }
            }
        }
    }

    private func loadTable(_ delimiter: DelimitedTableParser.Delimiter) {
        let url = asset.url
        work = Task { [weak self, source] in
            let parse = Task.detached(priority: .userInitiated) {
                if let source { return try DelimitedTableParser.parse(source, delimiter: delimiter) }
                return try DelimitedTableParser.parse(url, delimiter: delimiter)
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await parse.value
                } onCancel: {
                    parse.cancel()
                }
                guard let self, !self.closed, !Task.isCancelled else { return }
                let preview = DelimitedTablePreview(result, delimiter: delimiter)
                self.tablePreview = preview
                self.showCanvas(preview)
                self.message.isHidden = true
                self.pageLabel.stringValue = L10n.count(result.rows.count, singular: "%ld row", plural: "%ld rows")
                self.observeScroll(preview.scroll.contentView)
                let clip = preview.scroll.contentView
                clip.scroll(to: NSPoint(x: self.initial.x, y: self.initial.y))
                preview.scroll.reflectScrolledClipView(clip)
                self.isReady = true
                if self.view.window?.firstResponder === self.view { self.focus() }
            } catch {
                guard !Task.isCancelled else { return }
                self?.showError(error)
            }
        }
    }

    private func loadRaster(at target: Int) {
        work?.cancel()
        let asset = self.asset
        work = Task { [weak self, cache] in
            let decode = Task.detached(priority: .userInitiated) { try cache.decode(asset, at: target) }
            do {
                let raster = try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
                guard let self, !self.closed, !Task.isCancelled else { return }
                self.resolution = target
                self.rasterMaximum = min(max(raster.pixelSize.width, raster.pixelSize.height),
                    sqrt(8_000_000 / raster.pixelSize.width / raster.pixelSize.height) *
                    max(raster.pixelSize.width, raster.pixelSize.height))
                let size = CGSize(width: raster.image.width, height: raster.image.height)
                self.showImage(NSImage(cgImage: raster.image, size: size), naturalSize: raster.pixelSize)
                self.pageLabel.stringValue = "\(Int(raster.pixelSize.width)) × \(Int(raster.pixelSize.height))"
                self.refreshRasterResolution()
            } catch {
                guard !Task.isCancelled, let self, self.imageHost == nil else { return }
                self.showError(MediaError.image)
            }
        }
    }

    private func showImage(_ image: NSImage, naturalSize: CGSize) {
        if let imageHost {
            imageHost.imageView.image = image
            return
        }
        let scale = min(1, 2048 / max(naturalSize.width, naturalSize.height, 1))
        let size = CGSize(width: max(1, naturalSize.width * scale), height: max(1, naturalSize.height * scale))
        let host = ImageZoomScroll(image: image, size: size)
        host.onZoom = { [weak self] in self?.refreshRasterResolution() }
        observeScroll(host.contentView)
        imageHost = host
        showCanvas(host)
        message.isHidden = true
        if initial.fit {
            host.fit()
        } else {
            host.setZoom(initial.zoom)
            host.pan(to: NSPoint(x: initial.x, y: initial.y))
        }
        isReady = true
        refreshRasterResolution()
        if view.window?.firstResponder === view { focus() }
    }

    private func refreshRasterResolution() {
        guard isReady, let host = imageHost, let rasterMaximum else { return }
        let wanted = min(rasterMaximum, max(host.imageView.bounds.width, host.imageView.bounds.height)
                         * host.magnification * (view.window?.backingScaleFactor ?? 2))
        let next = [1024, 2048, 4096, 8192].first { CGFloat($0) >= wanted } ?? 8192
        resolutionWork?.cancel()
        guard next > resolution else { return }
        resolutionWork = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            self?.loadRaster(at: next)
        }
    }

    private func showPDF(_ document: PDFDocument) {
        let host = MediaPDFView()
        pdfView = host
        host.backgroundColor = .textBackgroundColor
        host.displayMode = .singlePageContinuous
        host.minScaleFactor = 0.08
        host.maxScaleFactor = 12
        if document.isLocked {
            host.document = document
            message.stringValue = L10n.text("This PDF is password protected.")
            let unlock = NSButton(title: L10n.text("Unlock PDF…"), target: self, action: #selector(unlockPDF))
            unlockButton = unlock
            unlock.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(unlock)
            NSLayoutConstraint.activate([
                unlock.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 10),
                unlock.centerXAnchor.constraint(equalTo: message.centerXAnchor),
            ])
            return
        }
        installPDF(host, document: document)
    }

    private func installPDF(_ host: MediaPDFView, document: PDFDocument) {
        guard document.pageCount > 0 else { host.document = nil; showError(MediaError.pdf); return }
        // PDFKit's tile renderer needs an IOSurface. In a restricted graphics
        // session, the framework can trap while releasing a failed tile.
        guard Self.canRenderPDF else {
            host.document = nil
            showError(MediaError.pdfGraphicsUnavailable)
            return
        }
        host.document = document
        document.delegate = self
        showCanvas(host)
        message.isHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(updatePage),
                                               name: .PDFViewPageChanged, object: host)
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                                               name: .PDFViewScaleChanged, object: host)
        if let clip = host.documentView?.enclosingScrollView?.contentView { observeScroll(clip) }
        host.autoScales = initial.fit
        if !initial.fit { host.scaleFactor = min(host.maxScaleFactor, max(host.minScaleFactor, initial.zoom)) }
        if let page = document.page(at: min(initial.page, document.pageCount - 1)) { host.go(to: page) }
        if initial.x != 0 || initial.y != 0 { host.restoreOrigin(NSPoint(x: initial.x, y: initial.y)) }
        isReady = true
        updatePage()
        if view.window?.firstResponder === view { focus() }
    }

    package static let canRenderPDF = IOSurface(properties: [
        .width: 32, .height: 32, .bytesPerElement: 4, .bytesPerRow: 128, .allocSize: 4096,
    ]) != nil

    @objc private func unlockPDF() {
        guard let host = pdfView, let document = host.document, document.isLocked, let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("Unlock PDF")
        alert.informativeText = L10n.text("Enter the password for this PDF.")
        let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        input.placeholderString = L10n.text("Password")
        alert.accessoryView = input
        alert.addButton(withTitle: L10n.text("Unlock"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, !self.closed, response == .alertFirstButtonReturn, let document = host.document else { return }
            if document.unlock(withPassword: input.stringValue) {
                self.unlockButton?.removeFromSuperview()
                self.unlockButton = nil
                self.installPDF(host, document: document)
            } else {
                self.message.stringValue = L10n.text("Incorrect PDF password.")
            }
        }
    }

    private func observeScroll(_ clip: NSClipView) {
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                                               name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func viewportChanged() {
        if isReady { onViewportChange?() }
    }

    @objc private func updatePage() {
        guard let pdfView, let document = pdfView.document, let page = pdfView.currentPage else { return }
        pageLabel.stringValue = L10n.format("Page %ld of %ld", document.index(for: page) + 1, document.pageCount)
        viewportChanged()
    }

    @objc private func searchPDF() {
        guard isReady, let pdfView, let document = pdfView.document else { return }
        let string = find.stringValue
        if string == query, !matches.isEmpty {
            selectMatch((matchIndex + 1) % matches.count)
            return
        }
        document.cancelFindString()
        matches.removeAll()
        matchIndex = -1
        query = string
        pdfView.highlightedSelections = nil
        if !string.isEmpty { document.beginFindString(string, withOptions: [.caseInsensitive]) }
    }

    package nonisolated func didMatchString(_ instance: PDFSelection) {
        Task { @MainActor [weak self] in
            guard let self, !self.closed, !self.query.isEmpty, self.matches.count < 500,
                  instance.string?.range(of: self.query, options: .caseInsensitive) != nil else { return }
            self.matches.append(instance)
            if self.matches.count == 1 { self.selectMatch(0) }
        }
    }

    private func selectMatch(_ index: Int) {
        guard let pdfView, matches.indices.contains(index) else { return }
        matchIndex = index
        let selection = matches[index]
        pdfView.setCurrentSelection(selection, animate: false)
        pdfView.go(to: selection)
    }

    @objc private func showSource() { openSource() }
    @objc private func previousPage() { if isReady { pdfView?.goToPreviousPage(nil) } }
    @objc private func nextPage() { if isReady { pdfView?.goToNextPage(nil) } }
    @objc private func zoomIn() { zoom(.inwards) }
    @objc private func zoomOut() { zoom(.outwards) }
    @objc private func zoomFit() { zoom(.fit) }

    package func zoom(_ command: MediaZoom) {
        guard isReady else { return }
        if let host = imageHost {
            switch command {
            case .inwards: host.setZoom(host.magnification * 1.25)
            case .outwards: host.setZoom(host.magnification / 1.25)
            case .fit: host.fit()
            }
        } else if let pdfView {
            switch command {
            case .inwards: pdfView.zoom(by: 1.25)
            case .outwards: pdfView.zoom(by: 1 / 1.25)
            case .fit: pdfView.autoScales = true
            }
        }
    }

    package func focusSearch() {
        _ = view
        if asset.kind == .pdf { find.window?.makeFirstResponder(find) }
    }

    package func focus() {
        _ = view
        if let host = imageHost { host.window?.makeFirstResponder(host) }
        else if let pdfView, isReady { pdfView.window?.makeFirstResponder(pdfView) }
        else if let table = tablePreview?.table { table.window?.makeFirstResponder(table) }
        else { view.window?.makeFirstResponder(view) }
    }

    package var state: SessionMediaViewState {
        guard isReady else { return initial }
        if let host = imageHost {
            let origin = host.contentView.bounds.origin
            return .init(zoom: host.magnification, x: origin.x, y: origin.y, fit: host.fitMode)
        }
        if let host = pdfView, let document = host.document, let page = host.currentPage {
            let origin = host.scrollOrigin
            return .init(zoom: host.scaleFactor, x: origin.x, y: origin.y,
                         page: document.index(for: page), fit: host.autoScales)
        }
        if let preview = tablePreview {
            let origin = preview.scroll.contentView.bounds.origin
            return .init(x: origin.x, y: origin.y)
        }
        return initial
    }

    private func showError(_ error: Error) {
        guard !closed else { return }
        let description = LocalizedIssue.message(error)
        previewError = description
        message.stringValue = description
        message.isHidden = false
    }

    package func cancelRendering() {
        work?.cancel()
        resolutionWork?.cancel()
        work = nil
        resolutionWork = nil
        tablePreview?.cancelSorting()
    }

    package func close() {
        initial = state
        isReady = false
        closed = true
        cancelRendering()
        NotificationCenter.default.removeObserver(self)
        pdfView?.document?.cancelFindString()
        pdfView?.document?.delegate = nil
        pdfView?.currentSelection = nil
        pdfView?.highlightedSelections = nil
        matches.removeAll()
        pdfView?.document = nil
        imageHost?.imageView.image = nil
        pdfView?.removeFromSuperview()
        imageHost?.removeFromSuperview()
        tablePreview?.removeFromSuperview()
        pdfView = nil
        imageHost = nil
        tablePreview = nil
    }
}

package final class ImageZoomScroll: NSScrollView {
    package let imageView: ImagePanView
    package private(set) var fitMode = true
    package var onZoom: (() -> Void)?

    package init(image: NSImage, size: CGSize) {
        imageView = ImagePanView(frame: NSRect(origin: .zero, size: size))
        super.init(frame: .zero)
        documentView = imageView
        imageView.image = image
        imageView.imageScaling = .scaleAxesIndependently
        imageView.setAccessibilityLabel(L10n.text("Image Preview"))
        allowsMagnification = true
        minMagnification = 0.001
        maxMagnification = 24
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        backgroundColor = .textBackgroundColor
        imageView.host = self
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override var acceptsFirstResponder: Bool { true }

    package func setZoom(_ zoom: CGFloat, at point: NSPoint? = nil) {
        fitMode = false
        let clip = contentView
        let anchor = point ?? NSPoint(x: clip.bounds.midX, y: clip.bounds.midY)
        setMagnification(zoom, centeredAt: anchor)
        onZoom?()
    }

    package func fit() {
        fitMode = true
        guard contentSize.width > 0, contentSize.height > 0 else { return }
        magnify(toFit: imageView.bounds)
        onZoom?()
    }

    package func pan(to origin: NSPoint) {
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
    }

    package override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let point = contentView.convert(event.locationInWindow, from: nil)
            setZoom(magnification * exp(event.scrollingDeltaY * 0.018), at: point)
        } else {
            super.scrollWheel(with: event)
        }
    }

    package override func magnify(with event: NSEvent) {
        fitMode = false
        super.magnify(with: event)
        onZoom?()
    }
}

package final class ImagePanView: NSImageView {
    package weak var host: ImageZoomScroll?
    private var dragStart: NSPoint?
    private var originalOrigin = NSPoint.zero

    package override func mouseDown(with event: NSEvent) {
        guard let host else { return }
        window?.makeFirstResponder(host)
        if event.clickCount == 2 { host.fit(); return }
        dragStart = event.locationInWindow
        originalOrigin = host.contentView.bounds.origin
    }

    package override func mouseDragged(with event: NSEvent) {
        guard let host, let start = dragStart else { return }
        let end = event.locationInWindow
        let sign: CGFloat = host.contentView.isFlipped ? 1 : -1
        host.pan(to: NSPoint(x: originalOrigin.x - (end.x - start.x) / host.magnification,
                             y: originalOrigin.y + sign * (end.y - start.y) / host.magnification))
    }

    package override func mouseUp(with event: NSEvent) { dragStart = nil }
}

package final class MediaPDFView: PDFView {
    package var scrollOrigin: NSPoint { documentView?.enclosingScrollView?.contentView.bounds.origin ?? .zero }

    package func restoreOrigin(_ origin: NSPoint) {
        guard let scroll = documentView?.enclosingScrollView else { return }
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    package func zoom(by factor: CGFloat, at preferredPoint: NSPoint? = nil) {
        let point = preferredPoint ?? NSPoint(x: bounds.midX, y: bounds.midY)
        let page = page(for: point, nearest: true)
        let anchor = page.map { convert(point, to: $0) }
        let oldScale = scaleFactor
        autoScales = false
        scaleFactor = min(maxScaleFactor, max(minScaleFactor, oldScale * factor))
        layoutDocumentView()
        guard let page, let anchor, let clip = documentView?.enclosingScrollView?.contentView else { return }
        let desired = clip.convert(point, from: self)
        let actual = clip.convert(convert(anchor, from: page), from: self)
        restoreOrigin(NSPoint(x: clip.bounds.minX + actual.x - desired.x,
                              y: clip.bounds.minY + actual.y - desired.y))
    }

    package override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            zoom(by: exp(event.scrollingDeltaY * 0.018), at: convert(event.locationInWindow, from: nil))
        } else {
            super.scrollWheel(with: event)
        }
    }
}
