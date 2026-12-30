#if os(iOS)
import SwiftUI
import UIKit
import CoreText

@MainActor
@Observable
final class ReaderLocation {
    @ObservationIgnored var anchor: Int
    var fraction = 0.0
    @ObservationIgnored var capture: (() -> Void)?
    @ObservationIgnored var turnPage: ((Int) -> Void)?
    init(anchor: Int) { self.anchor = anchor }
}

@MainActor
struct ReaderNativeContext {
    let chapter: Chapter
    let chapterCount: Int
    let ink: UIColor
    let location: ReaderLocation
    let record: @MainActor (Int, Double) -> Void
    let turnChapter: (Int) -> Void
    let toggleHUD: () -> Void
    var setSidebar: ((Bool) -> Void)? = nil

    func turn(_ direction: Int) {
        guard (0..<chapterCount).contains(chapter.index + direction) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        turnChapter(direction)
    }

    func bookProgress(_ fraction: Double) -> Double {
        (Double(chapter.index) + fraction) / Double(max(1, chapterCount))
    }
}

// Each native page owns its running title and folio. The drawing and measurement paths
// use identical paths and the full chapter so continuation lines retain their indentation.
private final class PrintedPage: SelectablePage {
    var containsImages = false
    var ink = UIColor.label
    var heading = "", folio = "", progressLabel = ""
    var progress = 0.0

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), let textFrame else { return }
        let x = (bounds.width - column.width) / 2
        let top: CGFloat = 32
        drawHighlight(in: ctx)
        ctx.saveGState()
        ctx.setFillColor(ink.cgColor)
        ctx.textMatrix = .identity
        ctx.translateBy(x: x, y: top + column.height)
        ctx.scaleBy(x: 1, y: -1)
        if containsImages {
            ctx.saveGState()
            CTFrameDraw(textFrame, ctx)
            ctx.restoreGState()
            drawImages(in: textFrame, context: ctx)
        } else {
            CTFrameDraw(textFrame, ctx)
        }
        ctx.restoreGState()
        let micro: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10, weight: .medium),
                                                    .foregroundColor: ink.withAlphaComponent(0.6)]
        (heading as NSString).draw(in: CGRect(x: x, y: 8, width: column.width, height: 15), withAttributes: micro)
        let y = bounds.height - 28
        (folio as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: micro)
        let label = progressLabel as NSString
        label.draw(at: CGPoint(x: bounds.width - x - label.size(withAttributes: micro).width, y: y), withAttributes: micro)
        let track = CGRect(x: x, y: bounds.height - 9, width: column.width, height: 1.5)
        ctx.setFillColor(ink.withAlphaComponent(0.10).cgColor)
        ctx.fill(track)
        ctx.setFillColor(ink.withAlphaComponent(0.48).cgColor)
        ctx.fill(CGRect(x: x, y: track.minY, width: track.width * progress, height: track.height))
    }
    private func drawImages(in frame: CTFrame, context: CGContext) {
        let lines = CTFrameGetLines(frame) as! [CTLine]
        guard !lines.isEmpty else { return }
        var origins = Array(repeating: CGPoint.zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        for (line, origin) in zip(lines, origins) {
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard attributes[NSAttributedString.Key.yuanYueInlineImageURL] != nil,
                      let attachment = attributes[NSAttributedString.Key.attachment] as? NSTextAttachment,
                      let image = attachment.image?.cgImage else { continue }
                var position = CGPoint.zero
                CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
                let rect = CGRect(x: origin.x + position.x, y: origin.y + position.y,
                                  width: attachment.bounds.width, height: attachment.bounds.height)
                context.draw(image, in: rect)
            }
        }
    }

}

private final class SpreadCell: UICollectionViewCell {
    let leading = PrintedPage(), trailing = PrintedPage()
    let spine = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        for page in [leading, trailing] {
            page.isOpaque = false
            page.contentMode = .redraw
            page.layer.drawsAsynchronously = true
            page.isAccessibilityElement = true
            contentView.addSubview(page)
        }
        spine.colors = [UIColor.clear.cgColor, UIColor.label.withAlphaComponent(0.14).cgColor]
        contentView.layer.addSublayer(spine)
    }
    required init?(coder: NSCoder) { fatalError() }
}

struct NativeReaderPagedView: UIViewRepresentable {
    let layout: ReaderViewportLayout
    let pagination: ReaderPagination
    @Environment(\.readerLookup) private var lookup
    let context: ReaderNativeContext
    let document: ReaderDocument

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context bridge: Context) -> UICollectionView {
        let flow = UICollectionViewFlowLayout()
        flow.scrollDirection = .horizontal
        flow.minimumLineSpacing = 0
        flow.minimumInteritemSpacing = 0
        let view = UICollectionView(frame: CGRect(origin: .zero, size: layout.size), collectionViewLayout: flow)
        view.semanticContentAttribute = .forceLeftToRight
        view.contentInsetAdjustmentBehavior = .never
        view.backgroundColor = .clear
        view.showsHorizontalScrollIndicator = false
        view.isPagingEnabled = true
        view.alwaysBounceHorizontal = true
        view.register(SpreadCell.self, forCellWithReuseIdentifier: "spread")
        view.delegate = bridge.coordinator
        view.dataSource = bridge.coordinator
        let tap = UITapGestureRecognizer(target: bridge.coordinator, action: #selector(Coordinator.tap(_:)))
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UICollectionView, context bridge: Context) {
        let coordinator = bridge.coordinator
        let previous = coordinator.parent
        coordinator.parent = self
        if previous.document !== document {
            coordinator.framesetter = nil
            coordinator.framesetterDocumentID = nil
        }
        context.location.capture = { [weak coordinator, weak view] in
            if let view { coordinator?.settled(view, preserveAnchor: true) }
        }
        context.location.turnPage = { [weak coordinator, weak view] delta in
            guard let coordinator, let view else { return }
            coordinator.turnPage(delta, in: view, animated: true)
        }
        guard !coordinator.ready || previous.layout != layout || previous.pagination !== pagination ||
                previous.document !== document || previous.context.chapterCount != context.chapterCount ||
                previous.context.ink != context.ink else { return }
        guard layout.size.width > 0, layout.size.height > 0 else { return }
        let isNewChapter = !coordinator.ready || previous.document !== document
        let landedAtEnd = context.location.anchor >= document.text.length
        coordinator.ready = true
        coordinator.pendingTargetSpread = nil
        coordinator.isTurningChapter = false

        var resolvedAnchor = context.location.anchor
        var resolvedFraction = context.location.fraction

        UIView.performWithoutAnimation {
            view.bounds.size = layout.size
            (view.collectionViewLayout as? UICollectionViewFlowLayout)?.itemSize = layout.size
            view.reloadData()
            guard !pagination.pages.isEmpty else {
                view.layoutIfNeeded()
                return
            }
            let page = pagination.pageIndex(anchorLocation: context.location.anchor)
            let spread = page / coordinator.stride
            let pages = pagination.pages
            let first = pages[spread * coordinator.stride]
            let last = pages[min(pages.count - 1, spread * coordinator.stride + coordinator.stride - 1)]
            if landedAtEnd {
                context.location.anchor = first.nsRange.location
            }
            resolvedAnchor = context.location.anchor
            resolvedFraction = Double(NSMaxRange(last.nsRange)) / Double(max(1, document.text.length))

            // Position directly to the target spread BEFORE layoutIfNeeded so backward turns
            // never lay out and draw page 0 before jumping to the last page.
            let targetOffset = CGPoint(x: CGFloat(spread) * layout.size.width, y: 0)
            view.setContentOffset(targetOffset, animated: false)
            view.layoutIfNeeded()
            if abs(view.contentOffset.x - targetOffset.x) > 0.5 {
                view.setContentOffset(targetOffset, animated: false)
            }
        }

        if isNewChapter && !pagination.pages.isEmpty {
            let record = context.record
            let anchorToRecord = resolvedAnchor
            let fractionToRecord = resolvedFraction
            Task { @MainActor in
                record(anchorToRecord, fractionToRecord)
            }
        }
    }

    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        var parent: NativeReaderPagedView
        var ready = false
        var framesetter: CTFramesetter?
        var framesetterDocumentID: UUID?
        var pendingTargetSpread: Int?
        var isTurningChapter = false
        init(_ parent: NativeReaderPagedView) { self.parent = parent }
        var stride: Int { parent.layout.isSpread ? 2 : 1 }
        var count: Int { (parent.pagination.pages.count + stride - 1) / stride }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { count }

        func collectionView(_ view: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
            let cell = view.dequeueReusableCell(withReuseIdentifier: "spread", for: path) as! SpreadCell
            let layout = parent.layout
            let scale = max(1, view.traitCollection.displayScale)
            cell.spine.frame = layout.spine.map { CGRect(x: $0.midX, y: 12, width: 1 / scale, height: max(0, $0.height - 24)) } ?? .zero
            let first = path.item * stride
            configure(cell.leading, at: first, in: layout.left)
            configure(cell.trailing, at: first + 1, in: layout.right)
            return cell
        }

        private func fallbackFramesetter() -> CTFramesetter {
            if let cached = parent.pagination.framesetter { return cached }
            if let existing = framesetter, framesetterDocumentID == parent.document.id {
                return existing
            }
            let created = CTFramesetterCreateWithAttributedString(parent.document.text)
            framesetter = created
            framesetterDocumentID = parent.document.id
            return created
        }

        private func configure(_ page: PrintedPage, at index: Int, in rect: CGRect?) {
            let pages = parent.pagination.pages
            guard let rect, pages.indices.contains(index) else { page.isHidden = true; return }
            let ctx = parent.context
            let slice = pages[index]
            page.frame = rect
            page.column = parent.layout.contentSize
            page.isHidden = false
            let range = slice.nsRange
            if let cachedFrame = slice.frame {
                page.textFrame = cachedFrame
            } else {
                let path = CGPath(rect: CGRect(origin: .zero, size: page.column), transform: nil)
                page.textFrame = CTFramesetterCreateFrame(fallbackFramesetter(),
                                                          CFRange(location: range.location, length: 0), path, nil)
            }
            page.source = parent.document.text.string as NSString
            page.lookup = parent.lookup
            page.containsImages = parent.document.containsImages
            page.ink = ctx.ink
            page.heading = index == 0 ? "" : ctx.chapter.title
            let fraction = Double(index + 1) / Double(pages.count)
            page.progress = ctx.bookProgress(Double(NSMaxRange(range)) / Double(max(1, parent.document.text.length)))
            page.folio = "第 \(ctx.chapter.index + 1) 章    \(index + 1) / \(pages.count)  ·  \(Int(fraction * 100))%"
            page.progressLabel = page.progress.formatted(.percent.precision(.fractionLength(0)))
            page.accessibilityLabel = slice.text.string
            page.accessibilityValue = page.folio
            page.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "阅读工具") { _ in
                ctx.toggleHUD()
                return true
            }]
            page.setNeedsDisplay()
        }

        func turnPage(_ delta: Int, in view: UICollectionView, animated: Bool = true) {
            guard view.bounds.width > 0, count > 0, delta != 0 else { return }
            let step = delta > 0 ? 1 : -1
            let base: Int
            if let pending = pendingTargetSpread, !view.isDragging, !view.isTracking {
                base = pending
            } else {
                base = min(count - 1, max(0, Int((view.contentOffset.x / view.bounds.width).rounded())))
            }
            let target = base + step
            guard (0..<count).contains(target) else {
                pendingTargetSpread = nil
                parent.context.turn(step)
                return
            }
            pendingTargetSpread = target
            view.setContentOffset(CGPoint(x: CGFloat(target) * view.bounds.width, y: 0), animated: animated)
            if !animated { settled(view) }
        }

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UICollectionView,
                  view.bounds.width > 0, view.bounds.height > 0, count > 0 else { return }
            let point = gesture.location(in: view)
            let x = (point.x - view.bounds.minX) / view.bounds.width
            let y = (point.y - view.bounds.minY) / view.bounds.height
            let delta: Int?
            if x < 0.26 {
                delta = -1
            } else if x > 0.66 || (x >= 0.26 && y > 0.74) {
                delta = 1
            } else {
                delta = nil
            }
            guard let delta else {
                parent.context.toggleHUD()
                return
            }
            turnPage(delta, in: view, animated: true)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            pendingTargetSpread = nil
            isTurningChapter = false
        }

        func scrollViewWillEndDragging(_ view: UIScrollView, withVelocity velocity: CGPoint,
                                       targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            let x = view.contentOffset.x
            let end = CGFloat(max(0, count - 1)) * view.bounds.width
            let direction: Int
            if x < -36 {
                direction = -1
            } else if x > end + 36 {
                direction = 1
            } else {
                return
            }
            let targetChapter = parent.context.chapter.index + direction
            guard (0..<parent.context.chapterCount).contains(targetChapter) else { return }
            // Cancel UIKit's bounce-back deceleration immediately so it does not stall or override
            // the incoming chapter's target page offset (especially when landing on the last page).
            targetContentOffset.pointee = view.contentOffset
            isTurningChapter = true
            parent.context.turn(direction)
        }

        func scrollViewDidEndDecelerating(_ view: UIScrollView) { settled(view) }
        func scrollViewDidEndScrollingAnimation(_ view: UIScrollView) { settled(view) }
        func scrollViewDidEndDragging(_ view: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { settled(view) }
        }

        func settled(_ view: UIScrollView, preserveAnchor: Bool = false) {
            pendingTargetSpread = nil
            guard !isTurningChapter, view.bounds.width > 0, count > 0 else { return }
            let spread: Int
            if preserveAnchor && !view.isDragging && !view.isDecelerating {
                // UIKit may already have resized its bounds before SwiftUI delivers a new layout.
                spread = parent.pagination.pageIndex(anchorLocation: parent.context.location.anchor) / stride
            } else {
                spread = min(count - 1, max(0, Int((view.contentOffset.x / view.bounds.width).rounded())))
            }
            let pages = parent.pagination.pages
            let first = pages[spread * stride]
            let last = pages[min(pages.count - 1, spread * stride + stride - 1)]
            let visible = first.nsRange.location..<NSMaxRange(last.nsRange)
            let saved = parent.context.location.anchor
            let anchor = preserveAnchor && visible.contains(saved) ? saved : first.nsRange.location
            parent.context.record(anchor, Double(visible.upperBound) / Double(max(1, parent.document.text.length)))
        }
    }
}

final class ScrollReaderCanvas: UIView {
    let text = UITextView(usingTextLayoutManager: false)
    let heading = UILabel(), folio = UILabel(), pull = UILabel(), topPull = UILabel()
    let line = UIView(), fill = UIView()
    var margin: CGFloat = 22

    override init(frame: CGRect) {
        super.init(frame: frame)
        text.isEditable = false
        text.isSelectable = true
        text.alwaysBounceVertical = true
        text.showsVerticalScrollIndicator = false
        text.backgroundColor = .clear
        text.contentInsetAdjustmentBehavior = .never
        text.textContainer.lineFragmentPadding = 0
        text.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 32, right: 0)
        for label in [heading, folio, pull, topPull] { label.font = .systemFont(ofSize: 10, weight: .medium) }
        line.addSubview(fill)
        pull.textAlignment = .center
        pull.isHidden = true
        topPull.textAlignment = .center
        topPull.isHidden = true
        [text, heading, folio, line, pull, topPull].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = max(0, bounds.width - margin * 2)
        text.frame = CGRect(x: margin, y: 30, width: width, height: max(0, bounds.height - 66))
        heading.frame = CGRect(x: margin, y: 6, width: width, height: 16)
        folio.frame = CGRect(x: margin, y: bounds.height - 29, width: width, height: 16)
        pull.frame = CGRect(x: margin, y: text.frame.maxY - 26, width: width, height: 22)
        topPull.frame = CGRect(x: margin, y: text.frame.minY + 4, width: width, height: 22)
        line.frame = CGRect(x: margin, y: bounds.height - 8, width: width, height: 1.5)
    }
}

struct NativeReaderScrollView: UIViewRepresentable {
    let document: ReaderDocument
    let layout: ReaderViewportLayout
    @Environment(\.readerLookup) private var lookup
    let context: ReaderNativeContext

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context bridge: Context) -> ScrollReaderCanvas {
        let canvas = ScrollReaderCanvas()
        let coordinator = bridge.coordinator
        coordinator.canvas = canvas
        canvas.text.delegate = coordinator
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = coordinator
        coordinator.tapRecognizer = tap
        canvas.text.addGestureRecognizer(tap)
        let twoFingerPan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.twoFingerPanned(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.cancelsTouchesInView = false
        twoFingerPan.delegate = coordinator
        coordinator.twoFingerPan = twoFingerPan
        canvas.addGestureRecognizer(twoFingerPan)
        return canvas
    }

    func updateUIView(_ canvas: ScrollReaderCanvas, context bridge: Context) {
        let coordinator = bridge.coordinator
        let changed = !coordinator.ready || coordinator.parent.document !== document ||
            coordinator.parent.layout.left.size != layout.left.size ||
            coordinator.parent.context.ink != context.ink
        let newDocument = !coordinator.ready || coordinator.parent.document !== document
        coordinator.parent = self
        context.location.turnPage = nil
        context.location.capture = { [weak coordinator] in coordinator?.refreshFolio(save: true) }
        guard changed else { return }
        coordinator.ready = false
        coordinator.armedDirection = 0
        canvas.pull.isHidden = true
        canvas.topPull.isHidden = true
        canvas.margin = layout.horizontalMargin
        canvas.bounds.size = layout.left.size
        canvas.setNeedsLayout()
        canvas.layoutIfNeeded()
        if newDocument { canvas.text.attributedText = document.text }
        canvas.text.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "阅读工具") { [weak coordinator] _ in
            coordinator?.parent.context.toggleHUD()
            return true
        }]
        canvas.heading.text = context.chapter.title
        [canvas.heading, canvas.folio, canvas.pull, canvas.topPull].forEach { $0.textColor = context.ink.withAlphaComponent(0.62) }
        canvas.fill.backgroundColor = context.ink.withAlphaComponent(0.55)
        canvas.line.backgroundColor = context.ink.withAlphaComponent(0.10)
        let length = document.text.length
        let landedAtEnd = length > 0 && context.location.anchor >= length
        UIView.performWithoutAnimation {
            if length > 0 && context.location.anchor > 0 {
                let targetLocation = min(context.location.anchor, length - 1)
                let range = NSRange(location: targetLocation, length: 1)
                let manager = canvas.text.layoutManager
                manager.ensureLayout(forCharacterRange: range)
                let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let y = manager.boundingRect(forGlyphRange: glyphs, in: canvas.text.textContainer).minY
                canvas.text.layoutIfNeeded()
                let end = max(0, canvas.text.contentSize.height - canvas.text.bounds.height)
                canvas.text.setContentOffset(CGPoint(x: 0, y: landedAtEnd ? end : min(y, end)), animated: false)
                if landedAtEnd {
                    context.location.anchor = targetLocation
                }
            } else {
                canvas.text.setContentOffset(.zero, animated: false)
            }
        }
        coordinator.ready = true
        coordinator.refreshFolio(save: false)
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: NativeReaderScrollView
        weak var canvas: ScrollReaderCanvas?
        weak var tapRecognizer: UITapGestureRecognizer?
        weak var twoFingerPan: UIPanGestureRecognizer?
        var ready = false
        var armedDirection = 0
        private var twoFingerHandled = false
        init(_ parent: NativeReaderScrollView) { self.parent = parent }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0, NSMaxRange(range) <= textView.textStorage.length,
                  let selected = textView.selectedTextRange else { return nil }
            let value = (textView.textStorage.string as NSString).substring(with: range)
            let actions = parent.lookup.actions(text: value, view: textView, rect: textView.firstRect(for: selected))
            return UIMenu(children: actions + suggestedActions)
        }

        @objc func tapped() {
            guard canvas?.text.selectedRange.length == 0 else { return }
            parent.context.toggleHUD()
        }

        @objc func twoFingerPanned(_ gesture: UIPanGestureRecognizer) {
            guard let setSidebar = parent.context.setSidebar, let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                twoFingerHandled = false
            case .changed:
                guard !twoFingerHandled else { return }
                guard let visible = TwoFingerSidebarGesture.targetVisibility(
                    translation: gesture.translation(in: view),
                    velocity: gesture.velocity(in: view)
                ) else { return }
                twoFingerHandled = true
                if let pan = canvas?.text.panGestureRecognizer, pan.isEnabled {
                    pan.isEnabled = false
                    pan.isEnabled = true
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                setSidebar(visible)
            case .ended, .cancelled, .failed:
                twoFingerHandled = false
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === tapRecognizer {
                return other is UILongPressGestureRecognizer
                    || (other as? UITapGestureRecognizer)?.numberOfTapsRequired ?? 0 > 1
                    || other === twoFingerPan
            }
            return false
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === twoFingerPan {
                return true
            }
            return !(other is UILongPressGestureRecognizer) && other !== twoFingerPan
        }

        func refreshFolio(save: Bool) {
            guard ready, let canvas, canvas.text.bounds.width > 0 else { return }
            let text = canvas.text
            let point = CGPoint(x: 1, y: max(0, text.contentOffset.y - text.textContainerInset.top + 1))
            let anchor = text.layoutManager.characterIndex(for: point, in: text.textContainer,
                                                          fractionOfDistanceBetweenInsertionPoints: nil)
            let end = max(0, text.contentSize.height - text.bounds.height)
            let fraction = end > 0 ? min(1, max(0, text.contentOffset.y / end)) : 1
            let progress = parent.context.bookProgress(fraction)
            canvas.heading.isHidden = text.contentOffset.y <= 2
            canvas.folio.text = "第 \(parent.context.chapter.index + 1) 章"
            canvas.fill.frame = CGRect(x: 0, y: 0, width: canvas.line.bounds.width * progress, height: 1.5)
            canvas.accessibilityValue = progress.formatted(.percent)
            canvas.folio.textAlignment = .left
            canvas.folio.attributedText = footerText(canvas.folio.text ?? "", progress: progress, width: canvas.folio.bounds.width)
            if save { parent.context.record(anchor, fraction) }
        }

        private func footerText(_ chapter: String, progress: Double, width: CGFloat) -> NSAttributedString {
            let style = NSMutableParagraphStyle()
            style.tabStops = [NSTextTab(textAlignment: .right, location: width)]
            return NSAttributedString(string: chapter + "\t" + progress.formatted(.percent.precision(.fractionLength(0))),
                                      attributes: [.paragraphStyle: style])
        }

        func scrollViewDidScroll(_ view: UIScrollView) {
            guard ready, let canvas, view.isDragging else { return }

            let pullDown = -view.contentOffset.y
            if pullDown > 0, parent.context.chapter.index > 0 {
                let reached = pullDown >= 56
                if reached && armedDirection != -1 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                armedDirection = reached ? -1 : 0
                canvas.topPull.text = reached ? "松手返回上一章" : "下拉返回上一章"
                canvas.topPull.alpha = min(1, pullDown / 36)
                canvas.topPull.isHidden = false
                canvas.pull.isHidden = true
                return
            } else if !canvas.topPull.isHidden {
                canvas.topPull.isHidden = true
                if armedDirection == -1 { armedDirection = 0 }
            }

            guard parent.context.chapter.index + 1 < parent.context.chapterCount else {
                if !canvas.pull.isHidden {
                    canvas.pull.isHidden = true
                    if armedDirection == 1 { armedDirection = 0 }
                }
                return
            }
            let end = max(0, view.contentSize.height - view.bounds.height)
            let over = view.contentOffset.y - end
            guard over > 0 else {
                if !canvas.pull.isHidden {
                    canvas.pull.isHidden = true
                    if armedDirection == 1 { armedDirection = 0 }
                }
                return
            }
            let reached = over >= 56
            if reached && armedDirection != 1 {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            armedDirection = reached ? 1 : 0
            canvas.pull.text = reached ? "松手进入下一章" : "上拉进入下一章"
            canvas.pull.alpha = min(1, over / 36)
            canvas.pull.isHidden = false
        }

        func scrollViewDidEndDragging(_ view: UIScrollView, willDecelerate decelerate: Bool) {
            canvas?.pull.isHidden = true
            canvas?.topPull.isHidden = true
            let direction = armedDirection
            armedDirection = 0
            if direction != 0 {
                parent.context.turnChapter(direction)
            } else if !decelerate {
                refreshFolio(save: true)
            }
        }
        func scrollViewDidEndDecelerating(_ view: UIScrollView) { refreshFolio(save: true) }
        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { refreshFolio(save: true) }
    }
}

struct TwoFingerSidebarSurface: UIViewRepresentable {
    var onVisibilityChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onVisibilityChange: onVisibilityChange) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.panned(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onVisibilityChange = onVisibilityChange
    }

    @MainActor
    final class Coordinator: NSObject {
        var onVisibilityChange: (Bool) -> Void
        private var handled = false

        init(onVisibilityChange: @escaping (Bool) -> Void) {
            self.onVisibilityChange = onVisibilityChange
        }

        @objc func panned(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                handled = false
            case .changed:
                guard !handled, let visible = TwoFingerSidebarGesture.targetVisibility(
                    translation: gesture.translation(in: view),
                    velocity: gesture.velocity(in: view)
                ) else { return }
                handled = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onVisibilityChange(visible)
            case .ended, .cancelled, .failed:
                handled = false
            default:
                break
            }
        }
    }
}
#endif
