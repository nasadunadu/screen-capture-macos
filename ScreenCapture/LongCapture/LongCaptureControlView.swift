import SwiftUI

struct LongCapturePreviewView: View {
    @ObservedObject var session: LongCaptureSession

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(session.previewSegments.enumerated()), id: \.offset) { index, image in
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity).id(index)
                    }
                }
            }
            .scrollContentBackground(.hidden).background(.clear)
            .onChange(of: session.previewRevision) {
                if !session.previewSegments.isEmpty { proxy.scrollTo(session.previewSegments.count - 1, anchor: .bottom) }
            }
        }
    }
}

struct LongCaptureActionBarView: View {
    @ObservedObject var session: LongCaptureSession

    var body: some View {
        let isError = session.errorMessage != nil
        let accent = isError ? Color.red : CaptureAppearance.accentSwiftUI
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(accent.opacity(0.14)).frame(width: 24, height: 24)
                    if isError {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(accent)
                    } else {
                        ToolbarAssetIcon(name: "toolbar_long_capture", size: 16)
                    }
                }
                Text(session.errorMessage ?? session.status).lineLimit(1).font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isError ? Color.red : Color.primary.opacity(0.88))
            }.frame(maxWidth: .infinity, alignment: .leading)

            Button(action: session.cancel) {
                ToolbarAssetIcon(name: "toolbar_cancel", size: 17)
                    .frame(width: 32, height: 32)
            }.buttonStyle(.plain).help("取消长截图")

            Button(action: session.finish) {
                ToolbarAssetIcon(name: "toolbar_confirm", size: 18)
                    .frame(width: 34, height: 32)
            }.buttonStyle(.plain).disabled(session.frameCount == 0).opacity(session.frameCount == 0 ? 0.38 : 1).help("完成长截图")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .floatingGlassChrome(cornerRadius: 13)
        .padding(8)
    }
}
