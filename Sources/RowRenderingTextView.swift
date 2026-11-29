#if ROW_RENDERER
import AppKit
import QuartzCore

// Retain NSTextView's input, layout, undo, accessibility and finder. Only its
// full-surface rendering is replaced with visible line images and vector selection.
class RowRenderingTextView: NSTextView, NSLayoutManagerDelegate {
    private struct TemporaryRun: Equatable {
        let range: NSRange
        let attributes: NSDictionary
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.range == rhs.range && lhs.attributes.isEqual(rhs.attributes)
        }
    }
    private struct Tile {
        let layer: CALayer
        var characters: NSRange
        var frame: NSRect
        var line: NSRect
        let signature: NSAttributedString
        let temporaryRuns: [TemporaryRun]
        let scale: CGFloat
        let bytes: Int
        let image: CGImage?
        var lastUsed: Int
        let containsMarkedText: Bool
        let containsBackground: Bool
    }
    private var tiles: [Int: Tile] = [:]
    private let selectionLayer = CAShapeLayer()
    private var rendering = false
    private var drawingRowImage = false
    private var rowSelections: [NSValue]?
    private var scheduled = false
    private var observers: [NSObjectProtocol] = []
    private var installed = false
    private weak var observedStorage: NSTextStorage?
    private var storageObserver: NSObjectProtocol?
    private var cacheWidth: CGFloat = -1
    private var visibleKeys = Set<Int>()
    private var generation = 0
    private var scrollY: CGFloat = 0
    private var idleTrimTimer: Timer?
    // Visible rows are the minimum working set; only offscreen rows are evicted.
    let rowCacheBudgetBytes = (Int(ProcessInfo.processInfo.environment["TEXTLET_ROW_CACHE_MIB"] ?? "32") ?? 32).clamped(to: 0...128) * 1024 * 1024
    private(set) var rowCacheHits = 0
    private(set) var rowRenderPasses = 0
    private let nativeTouchBarUpdates = ProcessInfo.processInfo.environment["TEXTLET_NATIVE_TOUCHBAR_UPDATES"] == "1"
    private(set) var skippedTouchBarFormatUpdates = 0
    private lazy var pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private(set) var renderedBitmapBytes = 0
    private(set) var rowRasterizations = 0
    var rowDiagnostics: [String] { tiles.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.signature.attributes(at: 0, effectiveRange: nil)) image=\($0.value.image?.width ?? 0)x\($0.value.image?.height ?? 0)" } }
    private(set) var renderedGlyphRange = NSRange(location: 0, length: 0)
    var renderedTileCount: Int { visibleKeys.count }
    var cachedTileCount: Int { tiles.count }
    var renderedLineImages: [CGImage] { visibleKeys.sorted().compactMap { tiles[$0]?.image } }
    var renderedLineFrames: [NSRect] { visibleKeys.sorted().compactMap { tiles[$0]?.frame } }

    override var wantsUpdateLayer: Bool { true }
    // This public AppKit hook updates rich-text formatting controls only. Plain
    // text has none; candidate/character-picker updates use separate AppKit hooks.
    override func updateTextTouchBarItems() {
        if isRichText || nativeTouchBarUpdates { super.updateTextTouchBarItems() }
        else { skippedTouchBarFormatUpdates += 1 }
    }
    override func updateLayer() {
        layer?.backgroundColor = backgroundColor.cgColor
        renderRows()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layoutManager?.delegate = self
        installObservers()
        invalidateRows()
    }
    // TextKit normally omits temporary colors when drawing into a bitmap (printing).
    // Our bitmaps are screen tiles, so syntax colors and marked-text attributes apply.
    func layoutManager(_ layoutManager: NSLayoutManager,
                       shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any],
                       forDrawingToScreen toScreen: Bool, atCharacterIndex charIndex: Int,
                       effectiveRange effectiveCharRange: NSRangePointer?) -> [NSAttributedString.Key: Any]? {
        attrs
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); invalidateRows() }
    override func setFrameSize(_ size: NSSize) {
        let changed = size != frame.size
        super.setFrameSize(size)
        if changed { invalidateRows() }
    }
    override func didChangeText() { super.didChangeText(); invalidateRows() }
    override func setNeedsDisplay(_ rect: NSRect) {
        super.setNeedsDisplay(rect)
        if !rendering { invalidateRows() }
    }
    // TextKit's background primitive also draws the current selection. Hide it
    // only while drawing a cached row; the vector layer draws the real selection.
    // No selection setter, delegate notification, or undo state is involved.
    override func selectedRange() -> NSRange {
        if drawingRowImage, let range = rowSelections?.first?.rangeValue { return range }
        return super.selectedRange()
    }
    override var selectedRanges: [NSValue] {
        get { drawingRowImage ? rowSelections ?? super.selectedRanges : super.selectedRanges }
        set { super.selectedRanges = newValue }
    }
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        queueRender()
    }
    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) }
        idleTrimTimer?.invalidate()
        if installed { pressure.cancel() }
    }

    // Edits shift character offsets, but leave later paragraphs' pixels unchanged.
    // Invalidate the whole affected paragraph, including wrap/shaping neighbours.
    private func storageEdited(_ storage: NSTextStorage) {
        let edited = storage.editedRange
        guard edited.location != NSNotFound else { discardRowCache(); return }
        let delta = storage.editedMask.contains(.editedCharacters) ? storage.changeInLength : 0
        let start = min(edited.location, storage.length)
        let length = min(edited.length, storage.length - start)
        let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: start, length: length))
        let oldEnd = max(paragraph.location, NSMaxRange(paragraph) - delta)
        var shifted: [Int: Tile] = [:]
        for var tile in tiles.values {
            if NSMaxRange(tile.characters) <= paragraph.location {
                shifted[tile.characters.location] = tile
            } else if tile.characters.location >= oldEnd {
                tile.characters.location += delta
                shifted[tile.characters.location] = tile
            } else { tile.layer.removeFromSuperlayer() }
        }
        tiles = shifted
        visibleKeys.removeAll()
        queueRender()
    }

    func discardRowCache() { clearRows(); queueRender() }

    private func trimCache(to budget: Int) {
        var bytes = tiles.values.reduce(0) { $0 + $1.bytes }
        for (key, tile) in tiles.filter({ !visibleKeys.contains($0.key) }).sorted(by: { $0.value.lastUsed < $1.value.lastUsed }) where bytes > budget {
            tile.layer.removeFromSuperlayer(); tiles.removeValue(forKey: key); bytes -= tile.bytes
        }
        renderedBitmapBytes = bytes
    }

    private func viewportDidChange(_ clip: NSClipView) {
        queueRender()
        let y = clip.bounds.minY
        guard y != scrollY else { return }
        scrollY = y
        let idleDelay: TimeInterval = 2
        if let idleTrimTimer {
            idleTrimTimer.fireDate = Date(timeIntervalSinceNow: idleDelay)
        } else {
            let timer = Timer(timeInterval: idleDelay, repeats: false) { [weak self] _ in
                self?.trimIdleRows()
            }
            timer.tolerance = 0.2
            idleTrimTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func trimIdleRows() {
        idleTrimTimer = nil
        guard tiles.count > visibleKeys.count else { return }
        // Keep the displayed rows and a small margin for short scroll reversals.
        let nearby = visibleRect.insetBy(dx: 0, dy: -128)
        for (key, tile) in tiles where !visibleKeys.contains(key) && !nearby.intersects(tile.frame) {
            tile.layer.removeFromSuperlayer()
            tiles.removeValue(forKey: key)
        }
        renderedBitmapBytes = tiles.values.reduce(0) { $0 + $1.bytes }
    }

    private func installObservers() {
        observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll()
        let center = NotificationCenter.default
        if let clip = enclosingScrollView?.contentView {
            scrollY = clip.bounds.minY
            clip.postsBoundsChangedNotifications = true
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self, weak clip] _ in
                if let clip { self?.viewportDidChange(clip) }
            })
        }
        if let window {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.queueRender() })
            }
        }
    }
    func invalidateRows() {
        queueRender()
    }
    private func queueRender() {
        guard !scheduled, !rendering else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.scheduled else { return }; self.scheduled = false
            self.renderRows()
        }
    }
    private func drawRow(_ glyphs: NSRange, at origin: NSPoint, using layout: NSLayoutManager) {
        if rowSelections == nil {
            let ranges = super.selectedRanges
            // Collapse highlight lengths without moving the insertion points.
            // Read once per render with cache misses; reuse the native array when
            // it already contains only carets, without allocating replacement values.
            rowSelections = ranges.contains { $0.rangeValue.length > 0 }
                ? ranges.map { NSValue(range: NSRange(location: $0.rangeValue.location, length: 0)) } : ranges
        }
        drawingRowImage = true
        defer { drawingRowImage = false }
        // Keep document/temporary backgrounds and marked-text decoration. Only
        // the live selection is excluded from the reusable image.
        layout.drawBackground(forGlyphRange: glyphs, at: origin)
        layout.drawGlyphs(forGlyphRange: glyphs, at: origin)
    }
    func renderRows() {
        guard !rendering, let root = layer, let layout = layoutManager, let container = textContainer,
              let storage = textStorage, window != nil else { return }
        rendering = true
        scheduled = false
        generation += 1; rowRenderPasses += 1
        defer {
            rendering = false
            rowSelections = nil
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if !installed {
            root.insertSublayer(selectionLayer, at: 0)
            installed = true
            pressure.setEventHandler { [weak self] in self?.trimCache(to: 0) }
            pressure.resume()
        }
        if observedStorage !== storage {
            clearRows()
            if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) }
            observedStorage = storage
            storageObserver = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: .main) { [weak self, weak storage] _ in
                if let storage { self?.storageEdited(storage) }
            }
        }
        if cacheWidth != container.size.width { clearRows(); cacheWidth = container.size.width }
        root.backgroundColor = backgroundColor.cgColor
        let origin = textContainerOrigin
        let viewPort = visibleRect
        var visible = viewPort.offsetBy(dx: -origin.x, dy: -origin.y)
        visible = visible.intersection(NSRect(origin: .zero, size: container.size))
        guard !visible.isNull, visible.height > 0 else {
            clearRows(); selectionLayer.path = nil; return
        }
        layout.ensureLayout(forBoundingRect: visible, in: container)
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: visible, in: container)
        renderedGlyphRange = glyphs
        let scale = window?.backingScaleFactor ?? 2
        let marked = markedRange()
        var keep = Set<Int>(), glyph = glyphs.location
        let limit = min(NSMaxRange(glyphs), layout.firstUnlaidGlyphIndex())
        while glyph < limit {
            var range = NSRange()
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range, withoutAdditionalLayout: true)
            guard range.length > 0, NSMaxRange(range) > glyph else { break }
            let characters = layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            let containsMarkedText = marked.location != NSNotFound && NSIntersectionRange(marked, characters).length > 0
            // Newline control glyphs have a full-fragment bounding box; they carry no ink.
            var end = NSMaxRange(characters)
            let string = storage.mutableString
            while end > characters.location {
                let c = string.character(at: end - 1)
                if c == 10 || c == 13 || c == 0x2028 || c == 0x2029 { end -= 1 } else { break }
            }
            let inkCharacters = NSRange(location: characters.location, length: end - characters.location)
            let inkGlyphs = layout.glyphRange(forCharacterRange: inkCharacters, actualCharacterRange: nil)
            var temporaryRuns: [TemporaryRun] = []
            var attributeIndex = characters.location
            while attributeIndex < NSMaxRange(characters) {
                var effective = NSRange()
                let attributes = layout.temporaryAttributes(atCharacterIndex: attributeIndex, effectiveRange: &effective)
                let part = NSIntersectionRange(effective, characters)
                if part.length == 0 { break }
                if !attributes.isEmpty {
                    temporaryRuns.append(TemporaryRun(range: NSRange(location: part.location - characters.location, length: part.length), attributes: attributes as NSDictionary))
                }
                attributeIndex = NSMaxRange(part)
            }
            let key = characters.location
            let previous = tiles[key]
            let anchor = line.offsetBy(dx: origin.x, dy: origin.y)
            let dx = anchor.minX - (previous?.line.minX ?? anchor.minX)
            let dy = anchor.minY - (previous?.line.minY ?? anchor.minY)
            // Keep the glyphs' pixel phase when reusing a moved image.
            let aligned = abs(dx * scale - (dx * scale).rounded()) < 0.0001 && abs(dy * scale - (dy * scale).rounded()) < 0.0001
            // Native background rectangles can settle after shaping/IME updates
            // without a storage edit. Refresh only decorated rows; ordinary
            // plaintext and foreground syntax colors retain the fast cache path.
            if var old = previous, old.characters == characters, old.line.size == anchor.size,
               old.scale == scale, aligned, old.temporaryRuns == temporaryRuns,
               !containsMarkedText, !old.containsMarkedText, !old.containsBackground {
                old.frame = old.frame.offsetBy(dx: dx, dy: dy); old.line = anchor
                old.layer.frame = old.frame; old.lastUsed = generation
                if old.layer.superlayer == nil { root.insertSublayer(old.layer, above: selectionLayer) }
                tiles[key] = old; keep.insert(key); rowCacheHits += 1
                glyph = NSMaxRange(range); continue
            }
            // Storage notifications invalidate changed paragraphs; unchanged rows
            // need only check temporary (syntax/IME) attributes, not copy their text.
            let signature = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: characters))
            for run in temporaryRuns {
                signature.addAttributes(run.attributes as! [NSAttributedString.Key: Any], range: run.range)
            }
            var containsBackground = false
            signature.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: signature.length)) { value, _, stop in
                if value != nil { containsBackground = true; stop.pointee = true }
            }
            // Include overhanging glyphs/underlines, bounded by the view's width.
            var rect = inkGlyphs.length > 0 ? layout.boundingRect(forGlyphRange: inkGlyphs, in: container) : NSRect(x: line.minX, y: line.minY, width: 1, height: line.height)
            rect = rect.union(NSRect(x: rect.minX, y: line.minY, width: max(1, rect.width), height: line.height))
            rect = rect.insetBy(dx: -3, dy: -2).offsetBy(dx: origin.x, dy: origin.y)
            // Keep full row height: scrolling must not change edge-row images.
            rect = rect.intersection(NSRect(x: bounds.minX - 3, y: rect.minY, width: bounds.width + 6, height: rect.height))
            if !rect.isNull, rect.width > 0, rect.height > 0 {
                rect = NSRect(x: floor(rect.minX * scale) / scale, y: floor(rect.minY * scale) / scale,
                              width: ceil(rect.maxX * scale) / scale - floor(rect.minX * scale) / scale,
                              height: ceil(rect.maxY * scale) / scale - floor(rect.minY * scale) / scale)
                keep.insert(key)
                let w = max(1, Int(ceil(rect.width * scale))), h = max(1, Int(ceil(rect.height * scale)))
                if let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    context.translateBy(x: 0, y: CGFloat(h)); context.scaleBy(x: scale, y: -scale)
                    let graphics = NSGraphicsContext(cgContext: context, flipped: true)
                    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = graphics
                    let offset = NSPoint(x: origin.x - rect.minX, y: origin.y - rect.minY)
                    drawRow(inkGlyphs, at: offset, using: layout)
                    NSGraphicsContext.restoreGraphicsState()
                    let tile = previous?.layer ?? CALayer()
                    tile.contentsScale = scale; tile.contentsGravity = .resize
                    let image = context.makeImage()
                    rowRasterizations += 1
                    tile.frame = rect; tile.contents = image
                    if tile.superlayer == nil { root.insertSublayer(tile, above: selectionLayer) }
                    // Marked-text decoration can change outside storage edits.
                    // Refresh only its rows, including once after composition ends.
                    tiles[key] = Tile(layer: tile, characters: characters, frame: rect, line: anchor, signature: signature, temporaryRuns: temporaryRuns, scale: scale, bytes: context.bytesPerRow * h, image: image, lastUsed: generation, containsMarkedText: containsMarkedText, containsBackground: containsBackground)
                }
            }
            glyph = NSMaxRange(range)
        }
        for key in tiles.keys where !keep.contains(key) { tiles[key]?.layer.removeFromSuperlayer() }
        visibleKeys = keep
        trimCache(to: rowCacheBudgetBytes)
        let path = CGMutablePath()
        for value in selectedRanges {
            let selected = NSIntersectionRange(value.rangeValue, NSRange(location: 0, length: storage.length))
            guard selected.length > 0 else { continue }
            let selectedGlyphs = layout.glyphRange(forCharacterRange: selected, actualCharacterRange: nil)
            let shown = NSIntersectionRange(selectedGlyphs, glyphs)
            guard shown.length > 0 else { continue }
            layout.enumerateEnclosingRects(forGlyphRange: shown, withinSelectedGlyphRange: selectedGlyphs, in: container) { rect, _ in
                let rect = rect.offsetBy(dx: origin.x, dy: origin.y).intersection(viewPort)
                if !rect.isNull { path.addRect(rect) }
            }
        }
        selectionLayer.path = path
        selectionLayer.fillColor = (window?.isKeyWindow == true ? Theme.selection : NSColor.unemphasizedSelectedTextBackgroundColor).cgColor
    }
    private func clearRows() {
        idleTrimTimer?.invalidate()
        idleTrimTimer = nil
        tiles.values.forEach { $0.layer.removeFromSuperlayer() }; tiles.removeAll()
        visibleKeys.removeAll()
        renderedBitmapBytes = 0; renderedGlyphRange = NSRange(location: 0, length: 0)
    }
}
private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int { Swift.min(range.upperBound, Swift.max(range.lowerBound, self)) }
}
#endif
