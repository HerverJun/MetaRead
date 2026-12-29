import SwiftUI

enum ShelfDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case grid
    case list

    var id: String { rawValue }

    var title: String {
        switch self {
        case .grid: "封面网格"
        case .list: "简洁列表"
        }
    }

    var toggleIcon: String {
        switch self {
        case .grid: "list.bullet"
        case .list: "square.grid.2x2"
        }
    }

    var toggleAccessibilityLabel: String {
        switch self {
        case .grid: "切换为列表视图"
        case .list: "切换为网格视图"
        }
    }
}

enum ShelfSortOption: String, CaseIterable, Identifiable, Sendable {
    case recentlyRead
    case recentlyAdded
    case title

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentlyRead: "最近阅读"
        case .recentlyAdded: "最近添加"
        case .title: "书名"
        }
    }

    var systemImage: String {
        switch self {
        case .recentlyRead: "clock"
        case .recentlyAdded: "calendar.badge.plus"
        case .title: "textformat"
        }
    }
}

struct ShelfGridView: View {
    let books: [Book]
    @Binding var statusFilter: ReadingStatus?
    @Binding var displayMode: ShelfDisplayMode
    @Binding var sortOption: ShelfSortOption
    let onRead: (Book) -> Void
    let onTogglePin: (Book) -> Void
    let onDetails: (Book) -> Void
    let onDelete: (Book) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var displayedBooks: [Book] {
        let matching: [Book]
        if let statusFilter {
            matching = books.filter { $0.status == statusFilter }
        } else {
            matching = books
        }
        return matching.sorted { lhs, rhs in
            if lhs.effectiveIsPinned != rhs.effectiveIsPinned {
                return lhs.effectiveIsPinned && !rhs.effectiveIsPinned
            }
            switch sortOption {
            case .recentlyRead:
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.addedAt > rhs.addedAt
            case .recentlyAdded:
                if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
                return lhs.updatedAt > rhs.updatedAt
            case .title:
                let order = lhs.title.localizedStandardCompare(rhs.title)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.updatedAt > rhs.updatedAt
            }
        }
    }

    private func count(for status: ReadingStatus?) -> Int {
        guard let status else { return books.count }
        return books.reduce(into: 0) { count, book in
            if book.status == status { count += 1 }
        }
    }

    private static func gridColumnCount(for width: CGFloat) -> Int {
        if width < 540 { return 3 }
        if width < 740 { return 4 }
        if width < 980 { return 5 }
        return 6
    }

    var body: some View {
        GeometryReader { proxy in
            let columns = Array(
                repeating: GridItem(.flexible(), spacing: 14, alignment: .top),
                count: Self.gridColumnCount(for: proxy.size.width)
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    controlBar

                    if displayedBooks.isEmpty {
                        filteredEmptyState
                            .frame(minHeight: max(280, proxy.size.height - 140))
                    } else if displayMode == .grid {
                        LazyVGrid(columns: columns, spacing: 20) {
                            ForEach(displayedBooks) { book in
                                ShelfBookCard(
                                    book: book,
                                    isDark: colorScheme == .dark,
                                    onRead: { onRead(book) }
                                )
                                .contextMenu {
                                    bookActionMenu(for: book)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 28)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(displayedBooks) { book in
                                ShelfBookRow(
                                    book: book,
                                    isDark: colorScheme == .dark,
                                    onRead: { onRead(book) },
                                    menuContent: { bookActionMenu(for: book) }
                                )
                                .contextMenu {
                                    bookActionMenu(for: book)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 28)
                    }
                }
                .padding(.top, 10)
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        .background(AppTheme.background)
    }

    private var controlBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach([nil, .reading, .unread, .finished] as [ReadingStatus?], id: \.self) { status in
                        filterPill(for: status)
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
            }

            Menu {
                ForEach(ShelfSortOption.allCases) { option in
                    Button {
                        sortOption = option
                    } label: {
                        Label(option.title, systemImage: sortOption == option ? "checkmark" : option.systemImage)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                    Text(sortOption.title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(AppTheme.mutedInk)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(AppTheme.surface, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(AppTheme.hairline, lineWidth: 0.8)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("排序方式：\(sortOption.title)")
            .padding(.trailing, 16)
        }
    }

    private func filterPill(for status: ReadingStatus?) -> some View {
        let isSelected = statusFilter == status
        let title = status?.title ?? "全部"
        let itemCount = count(for: status)
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                statusFilter = status
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                Text("\(itemCount)")
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .opacity(isSelected ? 0.9 : 0.72)
            }
            .foregroundStyle(isSelected ? .white : AppTheme.ink)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(
                isSelected ? AppTheme.accent : AppTheme.surface,
                in: Capsule()
            )
            .overlay {
                if !isSelected {
                    Capsule().strokeBorder(AppTheme.hairline, lineWidth: 0.8)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var filteredEmptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "books.vertical")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(AppTheme.mutedInk.opacity(0.65))
            Text("暂无\(statusFilter?.title ?? "")书籍")
                .font(.headline.weight(.medium))
                .foregroundStyle(AppTheme.ink)
            Button("查看全部书籍") {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                    statusFilter = nil
                }
            }
            .buttonStyle(.bordered)
            .tint(AppTheme.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    @ViewBuilder
    private func bookActionMenu(for book: Book) -> some View {
        Button {
            onRead(book)
        } label: {
            Label(book.status == .unread ? "开始阅读" : "继续阅读", systemImage: "book.fill")
        }

        Button {
            onTogglePin(book)
        } label: {
            Label(
                book.effectiveIsPinned ? "取消置顶" : "置顶",
                systemImage: book.effectiveIsPinned ? "pin.slash" : "pin"
            )
        }

        Button {
            onDetails(book)
        } label: {
            Label("书籍详情与缓存", systemImage: "info.circle")
        }

        Divider()

        Button(role: .destructive) {
            onDelete(book)
        } label: {
            Label("删除", systemImage: "trash")
        }
    }
}

// MARK: - Grid Card

private struct ShelfBookCard: View {
    let book: Book
    let isDark: Bool
    let onRead: () -> Void

    private var progressFraction: Double {
        ShelfBookPresentation.progressFraction(for: book)
    }

    var body: some View {
        Button(action: onRead) {
            VStack(alignment: .leading, spacing: 7) {
                coverArea
                titleAndMeta
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(book.title)，\(book.author)，\(ShelfBookPresentation.progressLabel(for: book))")
    }

    private var coverArea: some View {
        let cornerRadius: CGFloat = 8
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return ZStack(alignment: .bottom) {
            WithBookCover(book: book) { cover in
                BookCoverFace(book: book, cover: cover, spineEdition: true)
            }
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .clipShape(shape)

            // Bottom subtle progress track overlaid at the very bottom edge of the cover
            if book.status != .unread {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.black.opacity(0.35))
                        Rectangle()
                            .fill(book.status == .finished ? AppTheme.success : AppTheme.accent)
                            .frame(width: geo.size.width * progressFraction)
                    }
                }
                .frame(height: 3.5)
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(AppTheme.hairline.opacity(isDark ? 0.85 : 0.7), lineWidth: 0.5)
        }
        .overlay(alignment: .topLeading) {
            if book.effectiveIsPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(4.5)
                    .background(AppTheme.accent.opacity(0.92), in: Circle())
                    .padding(6)
                    .accessibilityLabel("已置顶")
            }
        }
        .overlay(alignment: .topTrailing) {
            Text(ShelfBookPresentation.shortFormatTag(for: book.format))
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2.5)
                .background(Color.black.opacity(0.58), in: Capsule())
                .padding(6)
        }
        .shadow(color: .black.opacity(isDark ? 0.34 : 0.10), radius: 6, x: 0, y: 3)
    }

    private var titleAndMeta: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(book.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                Text(ShelfBookPresentation.cardSubtitle(for: book))
                    .font(.caption2)
                    .foregroundStyle(AppTheme.mutedInk)
                    .lineLimit(1)

                Spacer(minLength: 2)

                Text(ShelfBookPresentation.progressLabel(for: book))
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(ShelfBookPresentation.progressColor(for: book))
                    .fixedSize()
            }
        }
    }
}

// MARK: - List Row

private struct ShelfBookRow<MenuContent: View>: View {
    let book: Book
    let isDark: Bool
    let onRead: () -> Void
    @ViewBuilder let menuContent: () -> MenuContent

    private var progressFraction: Double {
        ShelfBookPresentation.progressFraction(for: book)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onRead) {
                HStack(spacing: 12) {
                    thumbnailCover
                    infoColumn
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                menuContent()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(AppTheme.mutedInk)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("更多操作")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AppTheme.hairline.opacity(0.85), lineWidth: 0.6)
        }
    }

    private var thumbnailCover: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return WithBookCover(book: book) { cover in
            BookCoverFace(book: book, cover: cover, spineEdition: true)
        }
        .frame(width: 50, height: 75)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(AppTheme.hairline.opacity(0.75), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(isDark ? 0.3 : 0.08), radius: 4, y: 2)
    }

    private var infoColumn: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if book.effectiveIsPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                }
                Text(book.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                SmallStatusChip(
                    title: ShelfBookPresentation.shortFormatTag(for: book.format),
                    tint: ShelfBookPresentation.formatTint(for: book.format)
                )
            }

            HStack(spacing: 6) {
                Text(book.author.isEmpty ? "未知作者" : book.author)
                    .font(.caption)
                    .foregroundStyle(AppTheme.mutedInk)
                    .lineLimit(1)

                if book.isFullyAvailableOffline {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(AppTheme.success)
                        .accessibilityLabel("已离线缓存")
                }
            }

            HStack(spacing: 8) {
                Text(ShelfBookPresentation.positionHint(for: book))
                    .font(.caption2)
                    .foregroundStyle(AppTheme.mutedInk)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(ShelfBookPresentation.progressLabel(for: book))
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(ShelfBookPresentation.progressColor(for: book))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(AppTheme.hairline)
                    Capsule()
                        .fill(book.status == .finished ? AppTheme.success : AppTheme.accent)
                        .frame(width: geo.size.width * progressFraction)
                }
            }
            .frame(height: 3.5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Presentation Helpers

@MainActor
private enum ShelfBookPresentation {
    static func progressFraction(for book: Book) -> Double {
        switch book.status {
        case .unread:
            return 0
        case .finished:
            return 1
        case .reading:
            let value = book.progress.percentage
            return value.isFinite ? min(1, max(0, value)) : 0
        }
    }

    static func progressLabel(for book: Book) -> String {
        switch book.status {
        case .unread:
            return "未读"
        case .finished:
            return "已读完"
        case .reading:
            let pct = progressFraction(for: book)
            return pct.formatted(.percent.precision(.fractionLength(0)))
        }
    }

    static func progressColor(for book: Book) -> Color {
        switch book.status {
        case .unread: AppTheme.mutedInk
        case .reading: AppTheme.accent
        case .finished: AppTheme.success
        }
    }

    static func shortFormatTag(for format: BookFormat) -> String {
        switch format {
        case .epub: "EPUB"
        case .pdf: "PDF"
        case .txt: "TXT"
        case .cbz: "漫画"
        case .web: "网文"
        }
    }

    static func formatTint(for format: BookFormat) -> Color {
        switch format {
        case .epub: AppTheme.accent
        case .pdf: AppTheme.destructive
        case .txt: AppTheme.mutedInk
        case .cbz: AppTheme.accent
        case .web: AppTheme.success
        }
    }

    static func positionHint(for book: Book) -> String {
        if book.status == .unread {
            return book.chapters.isEmpty ? "尚未开始" : "共 \(book.chapters.count) \(book.format.requiresOriginalFile ? "项" : "章")"
        }
        if let page = book.pagePositionTitle {
            return page
        }
        if book.chapters.indices.contains(book.progress.chapterIndex) {
            return book.chapters[book.progress.chapterIndex].title
        }
        return book.status.title
    }

    static func cardSubtitle(for book: Book) -> String {
        if book.status == .reading {
            if let page = book.pagePositionTitle {
                return page
            }
            if book.chapters.indices.contains(book.progress.chapterIndex) {
                let chapter = book.chapters[book.progress.chapterIndex].title
                if !chapter.isEmpty { return chapter }
            }
        }
        return book.author.isEmpty ? book.sourceName : book.author
    }
}
