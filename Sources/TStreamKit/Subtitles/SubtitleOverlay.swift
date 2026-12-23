import SwiftUI

/// Draws the current subtitle over the picture. Sized and placed relative to
/// the video itself, which is letterboxed inside the view.
struct SubtitleOverlay: View {
    let frame: SubtitleFrame?
    let videoSize: CGSize
    /// Height at the bottom of the view the host is using for its controls.
    var bottomInset: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let video = videoRect(in: proxy.size)
            let lift = lift(in: proxy.size, video: video)
            switch frame {
            case .images(let images):
                ZStack(alignment: .topLeading) {
                    ForEach(images.indices, id: \.self) { index in
                        let rect = images[index].rect
                        Image(decorative: images[index].image, scale: 1)
                            .resizable()
                            .frame(width: rect.width * video.width, height: rect.height * video.height)
                            .offset(x: video.minX + rect.minX * video.width,
                                    y: video.minY + rect.minY * video.height - lift)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            case .text(let lines):
                text(lines, height: video.height)
                    .frame(width: video.width, height: video.height,
                           alignment: isAtTop(lines) ? .top : .bottom)
                    .offset(x: video.minX, y: video.minY - lift)
            case nil:
                Color.clear
            }
        }
        .animation(.easeInOut(duration: 0.25), value: bottomInset)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func videoRect(in size: CGSize) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return CGRect(origin: .zero, size: size) }
        let scale = min(size.width / videoSize.width, size.height / videoSize.height)
        let width = videoSize.width * scale, height = videoSize.height * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    /// How far the subtitle has to move up to clear the host's controls. One at
    /// the top of the picture stays where it is.
    private func lift(in size: CGSize, video: CGRect) -> CGFloat {
        guard bottomInset > 0 else { return 0 }
        let bottom: CGFloat
        switch frame {
        case .images(let images):
            let top = images.map(\.rect.minY).min() ?? 0
            guard top > 0.5 else { return 0 }
            bottom = images.map(\.rect.maxY).max() ?? 1
        case .text(let lines):
            guard !isAtTop(lines) else { return 0 }
            bottom = 1 - Self.textMargin
        case nil:
            return 0
        }
        return max(0, video.minY + bottom * video.height - (size.height - bottomInset))
    }

    /// Room above and below text, as a share of the picture's height.
    private static let textMargin: CGFloat = 0.06

    /// Broadcasters move a subtitle up when the bottom of the picture has
    /// something to read. The exact row means little in another typeface.
    private func isAtTop(_ lines: [SubtitleLine]) -> Bool {
        lines.allSatisfy { $0.row <= 12 }
    }

    private func text(_ lines: [SubtitleLine], height: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach(lines.indices, id: \.self) { index in
                lines[index].runs.reduce(Text(verbatim: "")) { text, run in
                    text + Text(verbatim: run.text).foregroundColor(Self.color(run.color))
                }
                .font(.system(size: height * 0.052, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, height * 0.018)
                .padding(.vertical, height * 0.005)
                .background(Color.black.opacity(0.7))
            }
        }
        .padding(.vertical, height * Self.textMargin)
        .padding(.horizontal, height * 0.05)
    }

    private static func color(_ index: UInt8) -> Color {
        // Black would vanish on the dark plate.
        if index == 0 { return .white }
        return Color(red: index & 1 != 0 ? 1 : 0, green: index & 2 != 0 ? 1 : 0, blue: index & 4 != 0 ? 1 : 0)
    }
}
