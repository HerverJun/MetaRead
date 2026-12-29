import SwiftUI

/// Measurements are relative to the safe reading viewport. Only the controls extend
/// into the trailing system rail. Both readers use the same reservations for their content.
struct ReaderOverlayLayout {
    let size: CGSize
    let trailingSafeArea, topSafeArea, bottomSafeArea: CGFloat

    var usesSystemRail: Bool { trailingSafeArea >= 48 }
    var railWidth: CGFloat { usesSystemRail ? min(56, trailingSafeArea) : 56 }
    var trailingPadding: CGFloat { usesSystemRail ? (trailingSafeArea - railWidth) / 2 : 12 }
    var topPadding: CGFloat { usesSystemRail ? max(152, topSafeArea + 128) : 8 }
    var bottomPadding: CGFloat { usesSystemRail ? max(16, bottomSafeArea + 10) : 12 }
    let cardHeight: CGFloat = 116
    private let gap: CGFloat = 8

    private var railLeading: CGFloat {
        size.width + (usesSystemRail ? trailingSafeArea : 0) - trailingPadding - railWidth
    }

    var cardWidth: CGFloat { min(320, max(0, railLeading - 2 * gap)) }

    func readingSize(showsHUD: Bool, showsScrubber: Bool) -> CGSize {
        guard showsHUD else { return size }
        return CGSize(width: usesSystemRail ? size.width : max(1, railLeading - gap),
                      height: showsScrubber ? max(1, size.height - bottomPadding - cardHeight - gap) : size.height)
    }
}

private struct ReaderHUDDeadline: Equatable {
    let interaction: UUID
    let enabled: Bool
}

enum ReaderProgressDisplay {
    /// Text jumps land at a chapter's start. PDF jumps land on the page itself.
    static func fraction(index: Int, count: Int, chapterFraction: Double?) -> Double {
        guard count > 0 else { return 0 }
        let position = min(max(0, index), count - 1)
        if let chapterFraction {
            let inside = chapterFraction.isFinite ? min(1, max(0, chapterFraction)) : 0
            return (Double(position) + inside) / Double(count)
        }
        return count == 1 ? 1 : Double(position) / Double(count - 1)
    }
}

enum ReaderNightModeToggle {
    private static let nameKey = "metaread.reader.lastLightPaperName"
    private static let bgKey = "metaread.reader.lastLightBackgroundHex"
    private static let fgKey = "metaread.reader.lastLightForegroundHex"

    static func isDark(_ theme: ReaderTheme) -> Bool {
        let hex = theme.backgroundHex.uppercased()
        return hex == "#161719" || hex == "#1B1D1F"
    }

    @MainActor
    static func rememberLightPaperIfNeeded(_ theme: ReaderTheme) {
        guard !isDark(theme) else { return }
        let defaults = UserDefaults.standard
        defaults.set(theme.name, forKey: nameKey)
        defaults.set(theme.backgroundHex, forKey: bgKey)
        defaults.set(theme.foregroundHex, forKey: fgKey)
    }

    @MainActor
    static func toggle(in theme: inout ReaderTheme) {
        let defaults = UserDefaults.standard
        if isDark(theme) {
            theme.name = defaults.string(forKey: nameKey) ?? ReaderTheme.classic.name
            theme.backgroundHex = defaults.string(forKey: bgKey) ?? ReaderTheme.classic.backgroundHex
            theme.foregroundHex = defaults.string(forKey: fgKey) ?? ReaderTheme.classic.foregroundHex
        } else {
            rememberLightPaperIfNeeded(theme)
            theme.name = "深墨"
            theme.backgroundHex = "#161719"
            theme.foregroundHex = "#D6D1C7"
        }
    }
}

extension View {
    func readerHUDAutoHide(interaction: UUID, enabled: Bool, hide: @escaping @MainActor () -> Void) -> some View {
        modifier(ReaderHUDTimer(interaction: interaction, enabled: enabled, hide: hide))
    }
}

private struct ReaderHUDTimer: ViewModifier {
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let interaction: UUID
    let enabled: Bool
    let hide: @MainActor () -> Void

    func body(content: Content) -> some View {
        let deadline = ReaderHUDDeadline(interaction: interaction, enabled: enabled && !voiceOver)
        content.task(id: deadline) {
            guard deadline.enabled else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { hide() }
        }
    }
}

struct ReaderOverlayViews: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    let layout: ReaderOverlayLayout
    let title: String
    let index, count: Int
    let isPDF: Bool
    let itemTitle: (Int) -> String
    let mode: ReaderReadingMode
    @Binding var showsScrubber: Bool
    @Binding var isScrubbing: Bool
    let interact, close, catalog, toggleMode, style: () -> Void
    let jump: (Int) -> Void
    var toggleSidebar: (() -> Void)?
    var sidebarIsOpen = false
    var showsCacheMenu: Binding<Bool> = .constant(false)
    var cache: (() -> Void)?
    var download: (() -> Void)?
    var hasCatalog = true
    var chapterFraction: (() -> Double)?
    var bilingualPDF: (() -> Void)?
    var comic: ComicReading?
    var comicProgress: Double?
    var toggleSpread: (() -> Void)?
    var isNightMode: Bool = false
    var toggleNightMode: (() -> Void)?
    @State private var preview: Int?

    private var unit: String { isPDF ? "页" : "章" }
    private var target: Int { min(max(0, preview ?? index), max(0, count - 1)) }
    private var position: String { count > 0 ? "第 \(target + 1) / \(count) \(unit)" : "暂无\(unit)" }
    private var percentage: String {
        if let comicProgress, target == index {
            return comicProgress.formatted(.percent.precision(.fractionLength(0)))
        }
        if comic?.mode == .scroll {
            return ReaderProgressDisplay.fraction(index: target, count: count, chapterFraction: 0)
                .formatted(.percent.precision(.fractionLength(0)))
        }
        let inside = isPDF ? nil : (target == index ? (chapterFraction?() ?? 0) : 0)
        return ReaderProgressDisplay.fraction(index: target, count: count, chapterFraction: inside)
            .formatted(.percent.precision(.fractionLength(0)))
    }

    private var subtitleText: String {
        let currentItem = count > 0 ? itemTitle(target).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if !currentItem.isEmpty && !isPDF {
            return currentItem
        }
        return position
    }

    var body: some View {
        Group {
            if layout.usesSystemRail {
                systemRailOverlay
            } else {
                classicBarsOverlay
            }
        }
        .tint(.primary)
        .onDisappear {
            preview = nil
            isScrubbing = false
        }
    }

    // MARK: - Classic Top & Bottom Bars (iPhone / iPad Portrait & Standard Windows)

    private var classicBarsOverlay: some View {
        VStack(spacing: 0) {
            topBar
                .transition(reduceMotion ? .identity : .move(edge: .top).combined(with: .opacity))
            Spacer(minLength: 0)
            bottomBar
                .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var topBar: some View {
        VStack(spacing: 0) {
            ZStack {
                HStack(spacing: 8) {
                    Button {
                        interact()
                        close()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.backward")
                                .font(.body.weight(.semibold))
                            Text("返回")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.horizontal, 4)
                        .frame(minWidth: 56, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回")

                    Spacer(minLength: 8)

                    topTrailingActions
                }

                VStack(spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 92)
                .allowsHitTesting(false)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Rectangle()
                .fill(.primary.opacity(0.10))
                .frame(height: 0.5)
        }
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: [.top, .horizontal])
    }

    @ViewBuilder
    private var topTrailingActions: some View {
        HStack(spacing: 4) {
            if let toggleSidebar {
                topIconButton("速览", "sidebar.left", action: toggleSidebar)
                    .accessibilityValue(sidebarIsOpen ? "已展开" : "已收起")
            }
            if let bilingualPDF {
                Button {
                    interact()
                    bilingualPDF()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "character.bubble")
                            .font(.subheadline.weight(.medium))
                        Text("双语")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .frame(minHeight: 34)
                    .background(.primary.opacity(0.08), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("PDF 双语对照")
            }
            if let comic, mode == .paged {
                topIconButton(comic.rightToLeft ? "右起" : "左起",
                              comic.rightToLeft ? "arrow.left" : "arrow.right",
                              action: style)
                    .accessibilityLabel(comic.rightToLeft ? "切换为从左向右翻页" : "切换为从右向左翻页")
                if let toggleSpread {
                    topIconButton(comic.doublePage ? "单页" : "双页",
                                  comic.doublePage ? "rectangle.portrait" : "book",
                                  action: toggleSpread)
                }
            }
            if cache != nil || download != nil {
                topIconButton("缓存", "arrow.down.to.line") {
                    showsCacheMenu.wrappedValue = true
                }
                .confirmationDialog("缓存与下载", isPresented: showsCacheMenu) {
                    if let cache { Button("缓存后续 50 章") { interact(); cache() } }
                    if let download { Button("下载整本 / 导出") { interact(); download() } }
                    Button("取消", role: .cancel) { interact() }
                }
            }
        }
    }

    private func topIconButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button {
            interact()
            action()
        } label: {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(.primary.opacity(0.10))
                .frame(height: 0.5)

            VStack(spacing: 10) {
                bottomProgressRow
                bottomActionsRow
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: [.bottom, .horizontal])
    }

    private var bottomProgressRow: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Text(count > 0 ? (itemTitle(target).isEmpty ? title : itemTitle(target)) : title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(position)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(percentage)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 2)

            HStack(spacing: 6) {
                Button {
                    interact()
                    jump(index - 1)
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                        Text("上一\(unit)")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 6)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(index == 0)
                .opacity(index == 0 ? 0.35 : 1)
                .accessibilityLabel("上一\(unit)")

                Slider(value: Binding(get: { Double(target) }, set: { value in
                    preview = Int(value.rounded())
                    interact()
                }), in: 0...Double(max(1, count - 1)), step: 1) { editing in
                    isScrubbing = editing
                    interact()
                    if !editing {
                        jump(target)
                        preview = nil
                    }
                }
                .frame(minHeight: 44)
                .disabled(count < 2)
                .accessibilityLabel(isPDF ? "页码" : "章节进度")
                .accessibilityValue("\(title)，\(position)，\(itemTitle(target))，\(percentage)")
                .accessibilityAdjustableAction { direction in
                    let next = index + (direction == .increment ? 1 : -1)
                    if (0..<count).contains(next) { interact(); jump(next) }
                }

                Button {
                    interact()
                    jump(index + 1)
                } label: {
                    HStack(spacing: 2) {
                        Text("下一\(unit)")
                            .font(.caption.weight(.medium))
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 6)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(index + 1 >= count)
                .opacity(index + 1 >= count ? 0.35 : 1)
                .accessibilityLabel("下一\(unit)")
            }
        }
    }

    private var bottomActionsRow: some View {
        HStack(spacing: 4) {
            bottomTabButton("目录", "list.bullet", action: catalog)
                .disabled(!hasCatalog)
                .opacity(hasCatalog ? 1 : 0.38)

            if let toggleNightMode {
                bottomTabButton(isNightMode ? "日间" : "夜间",
                                isNightMode ? "sun.max" : "moon",
                                action: toggleNightMode)
                    .accessibilityLabel(isNightMode ? "切换到日间模式" : "切换到夜间模式")
            }

            bottomTabButton(mode == .paged ? "滚动" : "翻页",
                            mode == .paged ? "scroll" : "book.pages",
                            action: toggleMode)
                .accessibilityLabel(mode == .paged ? "切换到上下滚动" : "切换到翻页阅读")
                .accessibilityValue(mode.title)

            if let comic {
                if mode == .paged {
                    bottomTabButton(comic.rightToLeft ? "右起" : "左起",
                                    comic.rightToLeft ? "arrow.left" : "arrow.right",
                                    action: style)
                        .accessibilityLabel(comic.rightToLeft ? "切换为从左向右翻页" : "切换为从右向左翻页")
                    if let toggleSpread {
                        bottomTabButton(comic.doublePage ? "单页" : "双页",
                                        comic.doublePage ? "rectangle.portrait" : "book",
                                        action: toggleSpread)
                    }
                }
            } else {
                bottomTabButton("排版", "textformat.size", action: style)
            }
        }
    }

    private func bottomTabButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button {
            interact()
            action()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                Text(title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }

    // MARK: - System Rail Layout (Foldable / Side Rail Devices)

    private var systemRailOverlay: some View {
        HStack(alignment: showsScrubber ? .bottom : .center, spacing: 8) {
            if showsScrubber {
                progressCard
                    .frame(width: layout.cardWidth, height: layout.cardHeight)
                    .readerGlass(radius: 18)
                    .transition(reduceMotion ? .identity : .move(edge: .trailing).combined(with: .opacity))
            }
            ViewThatFits(in: .vertical) {
                tools.fixedSize(horizontal: false, vertical: true)
                ScrollView { tools }.scrollIndicators(.hidden)
            }
            .frame(width: layout.railWidth)
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .readerGlass(radius: 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: showsScrubber ? .bottomTrailing : .trailing)
        .padding(.top, layout.topPadding)
        .padding(.bottom, layout.bottomPadding)
        .padding(.trailing, layout.trailingPadding)
    }

    private var tools: some View {
        VStack(spacing: 0) {
            tool("返回", "chevron.backward", iconOnly: true, action: close)
            Divider().padding(.horizontal, 10)
            tool("目录", "list.bullet", action: catalog)
                .disabled(!hasCatalog)
            if let toggleSidebar {
                tool("速览", "sidebar.left", action: toggleSidebar)
                    .accessibilityValue(sidebarIsOpen ? "已展开" : "已收起")
            }
            tool("进度", "slider.horizontal.3", selected: showsScrubber) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showsScrubber.toggle() }
            }
            .disabled(count == 0)
            .accessibilityValue(showsScrubber ? "已展开" : "已收起")
            if let toggleNightMode {
                tool(isNightMode ? "日间" : "夜间",
                     isNightMode ? "sun.max" : "moon",
                     action: toggleNightMode)
            }
            if let bilingualPDF {
                tool("双语", "character.bubble", action: bilingualPDF)
                    .accessibilityLabel("PDF 双语对照")
            }
            tool(mode == .paged ? "滚动" : "翻页", mode == .paged ? "scroll" : "book.pages", action: toggleMode)
                .accessibilityLabel(mode == .paged ? "切换到上下滚动" : "切换到翻页阅读")
                .accessibilityValue(mode.title)
            if let comic {
                if mode == .paged {
                    tool(comic.rightToLeft ? "右起" : "左起",
                         comic.rightToLeft ? "arrow.left" : "arrow.right", action: style)
                        .accessibilityLabel(comic.rightToLeft ? "切换为从左向右翻页" : "切换为从右向左翻页")
                        .help(comic.rightToLeft ? "切换为从左向右翻页" : "切换为从右向左翻页")
                    if let toggleSpread {
                        tool(comic.doublePage ? "单页" : "双页",
                             comic.doublePage ? "rectangle.portrait" : "book", action: toggleSpread)
                    }
                }
            } else {
                tool("排版", "textformat.size", action: style)
            }
            if cache != nil || download != nil {
                tool("缓存", "arrow.down.to.line") { showsCacheMenu.wrappedValue = true }
                    .confirmationDialog("缓存与下载", isPresented: showsCacheMenu) {
                        if let cache { Button("缓存后续 50 章") { interact(); cache() } }
                        if let download { Button("下载整本 / 导出") { interact(); download() } }
                        Button("取消", role: .cancel) { interact() }
                    }
            }
        }
        .padding(.vertical, 5)
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !typeSize.isAccessibilitySize {
                Text(count > 0 ? itemTitle(target) : title)
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            HStack(spacing: 6) {
                Text(position).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(percentage).fontWeight(.semibold)
            }
            .font(.caption.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .padding(.horizontal, 2)
            HStack(spacing: 0) {
                tool("上一" + unit, "chevron.left", iconOnly: true) { jump(index - 1) }
                    .disabled(index == 0)
                Slider(value: Binding(get: { Double(target) }, set: { value in
                    preview = Int(value.rounded())
                    interact()
                }), in: 0...Double(max(1, count - 1)), step: 1) { editing in
                    isScrubbing = editing
                    interact()
                    if !editing {
                        jump(target)
                        preview = nil
                    }
                }
                .frame(minHeight: 44)
                .disabled(count < 2)
                .accessibilityLabel(isPDF ? "页码" : "章节进度")
                .accessibilityValue("\(title)，\(position)，\(itemTitle(target))，\(percentage)")
                .accessibilityAdjustableAction { direction in
                    let next = index + (direction == .increment ? 1 : -1)
                    if (0..<count).contains(next) { interact(); jump(next) }
                }
                tool("下一" + unit, "chevron.right", iconOnly: true) { jump(index + 1) }
                    .disabled(index + 1 >= count)
            }
        }
        .padding(.horizontal, 14)
    }

    private func tool(_ title: String, _ icon: String, iconOnly: Bool = false, selected: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button {
            interact()
            action()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.callout.weight(.medium))
                if !iconOnly { Text(title).font(.caption2.weight(.medium)).lineLimit(1) }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(width: 44)
            .frame(minHeight: 44)
            .background(.primary.opacity(selected ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }
}

private extension View {
    func readerGlass(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(.ultraThinMaterial, in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.13), lineWidth: 0.5).allowsHitTesting(false) }
            .shadow(color: .black.opacity(0.09), radius: 9, y: 3)
    }
}
