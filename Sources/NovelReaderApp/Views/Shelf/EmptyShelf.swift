import SwiftUI

struct EmptyShelf: View {
    let onImport: () -> Void

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 0) {
                    heroBadge
                        .accessibilityHidden(true)

                    Text("从第一本书开始")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                        .padding(.top, 24)

                    Text("支持 TXT、EPUB、PDF 和 CBZ / ZIP 漫画，可一次多选批量导入")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.mutedInk)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                        .padding(.top, 8)

                    Button(action: onImport) {
                        Label("导入本地书籍", systemImage: "plus")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(maxWidth: 240, minHeight: 48)
                            .background(AppTheme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 28)

                    Text(secondaryHint)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.mutedInk)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                        .padding(.top, 16)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(AppTheme.background.ignoresSafeArea())
    }

    private var secondaryHint: String {
        #if os(macOS)
        "也可在左侧「NAS」或「书源」页获取书籍"
        #else
        "也可在底部「NAS」或「书源」页获取书籍"
        #endif
    }

    private var heroBadge: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(AppTheme.surface)
                .frame(width: 96, height: 96)
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(AppTheme.hairline, lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.06), radius: 12, y: 4)

            Image(systemName: "books.vertical.fill")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(AppTheme.accent)
        }
    }
}
