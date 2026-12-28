import SwiftUI

/// The two pages about the editors: their tools are used one after the other on a piece of game, again and again
/// while the page is on screen.

/// Plays `last` steps, waits, and starts again. `step` stays at the last one with reduced motion.
private struct Steps: ViewModifier {
    let isPlaying: Bool, seconds: [Double]
    @Binding var step: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.task(id: isPlaying) {
            guard !reduceMotion else { step = seconds.count; return }
            guard isPlaying else {
                // Out of sight first.
                try? await Task.sleep(nanoseconds: 900_000_000)
                if !Task.isCancelled { step = 0 }
                return
            }
            while !Task.isCancelled {
                for (i, wait) in seconds.enumerated() {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                    if Task.isCancelled { return }
                    step = i + 1
                }
                try? await Task.sleep(nanoseconds: 3_200_000_000)
                if Task.isCancelled { return }
                step = 0
            }
        }
    }
}

/// The bar of an editor, with the tools of the page only. The white slides from one to the next.
private struct NewsTools: View {
    let tools: [(name: LocalizedStringKey, symbol: String)]
    let chosen: Int
    private let width: CGFloat = 78, height: CGFloat = 50

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tools.indices, id: \.self) { i in
                VStack(spacing: 5) {
                    Image(systemName: tools[i].symbol).font(.system(size: 16, weight: .medium)).frame(height: 18)
                        .scaleEffect(i == chosen ? 1.12 : 1)
                    Text(tools[i].name).font(.system(size: 11, weight: .semibold)).lineLimit(1).fixedSize()
                }
                .foregroundStyle(i == chosen ? Color.black : .white)
                .frame(width: width, height: height)
            }
        }
        .background(alignment: .leading) {
            RoundedRectangle(cornerRadius: 13).fill(Color.white).frame(width: width, height: height).offset(x: CGFloat(chosen) * width)
        }
        .padding(6)
        .modifier(FloatingBar(radius: 19, strength: 0.92))
    }
}

/// A filter, a text, a hidden face, a sticker.
struct NewsPhotoEditing: View {
    let picture: CGImage?
    let isCurrent: Bool
    let size: CGSize
    @State private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var pop: Animation { reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 0.7) }

    /// Under the right edge of the window like the other pictures.
    private var whole: CGSize { CGSize(width: size.width + 40, height: size.height) }
    /// Where a point of the picture is, once it fills the page.
    private func place(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let w = CGFloat(picture?.width ?? 16), h = CGFloat(picture?.height ?? 9), k = max(whole.width / w, whole.height / h)
        return CGPoint(x: whole.width / 2 + (x - 0.5) * w * k, y: whole.height / 2 + (y - 0.5) * h * k)
    }

    var body: some View {
        let face = place(0.443, 0.405), box = size.height * 0.2
        ZStack {
            scene
            // The same picture, blurred, seen only in the box.
            scene.blur(radius: 13).mask { RoundedRectangle(cornerRadius: 12).frame(width: box, height: box).position(face) }
                .opacity(step > 2 ? 1 : 0)
            RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white, lineWidth: 2).frame(width: box, height: box)
                .scaleEffect(step > 2 ? 1 : 1.6).opacity(step > 2 ? 1 : 0).position(face)
            Text("Bien joué").font(.system(size: size.height * 0.078, weight: .heavy)).foregroundStyle(.black).lineLimit(1).fixedSize()
                .padding(.horizontal, 18).padding(.vertical, 7).background(Color(red: 1, green: 0.84, blue: 0.29), in: RoundedRectangle(cornerRadius: 12))
                .scaleEffect(step > 1 ? 1 : 0.5).opacity(step > 1 ? 1 : 0)
                .position(x: size.width / 2, y: size.height * 0.15)
            Text(verbatim: "GG").font(.system(size: size.height * 0.115, weight: .black)).foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 3).background(Color(red: 0.42, green: 0.3, blue: 1), in: RoundedRectangle(cornerRadius: 16))
                .padding(5).background(Color.white, in: RoundedRectangle(cornerRadius: 21))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                .rotationEffect(.degrees(step > 3 ? -12 : 16)).scaleEffect(step > 3 ? 1 : 0.35).opacity(step > 3 ? 1 : 0)
                .position(x: size.width * 0.8, y: size.height * 0.5)
            NewsTools(tools: [PhotoTool.filter, .title, .hide, .sticker].map { ($0.name, $0.symbol) }, chosen: max(0, step - 1))
                .position(x: size.width / 2, y: size.height - 52)
        }
        .frame(width: whole.width, height: whole.height)
        .clipped()
        .padding(.trailing, -40)
        .animation(pop, value: step)
        .modifier(Steps(isPlaying: isCurrent, seconds: [1.1, 1.7, 1.7, 1.7], step: $step))
    }

    private var scene: some View {
        Color(red: 0.08, green: 0.09, blue: 0.15).overlay {
            if let picture { Image(decorative: picture, scale: 1).resizable().scaledToFill().transition(.opacity) }
        }
        .frame(width: whole.width, height: whole.height)
        .clipped()
        .brightness(step > 0 ? 0.13 : 0).contrast(step > 0 ? 1.18 : 1).saturation(step > 0 ? 1.65 : 1)
        .animation(.easeInOut(duration: reduceMotion ? 0.2 : 0.8), value: step > 0)
    }
}

/// A video is cut at both ends, made vertical, and gets a song.
struct NewsVideoEditing<Clip: View>: View {
    let pictures: [CGImage]
    let isCurrent: Bool
    let size: CGSize
    @ViewBuilder let clip: Clip
    @State private var step = 0
    /// Place of the playhead, part of the bar.
    @State private var head = 0.2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var pop: Animation { reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.6, dampingFraction: 0.8) }

    var body: some View {
        let height = size.height - 176, full = min(height * 16 / 9, size.width - 48), tall = full * 9 / 16
        VStack(spacing: 14) {
            // The clip keeps its size: only what is seen of it changes.
            clip.frame(width: full, height: tall)
                .frame(width: step > 2 ? tall * 9 / 16 : full, height: tall)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(alignment: .bottom) { waves.padding(.bottom, 14).offset(y: step > 3 ? 0 : 12).opacity(step > 3 ? 1 : 0) }
                .frame(height: height)
            bar(size.width - 96)
            NewsTools(tools: [VideoEditorView.Tool.cut, .format, .music].map { ($0.name, $0.symbol) }, chosen: max(0, step - 2))
        }
        .frame(width: size.width, height: size.height)
        .animation(pop, value: step)
        .modifier(Steps(isPlaying: isCurrent, seconds: [1.1, 1.1, 1.6, 1.9], step: $step))
        .onValueChange(of: step) { now in
            if now == 2 {
                head = 0.2
                if !reduceMotion { withAnimation(.linear(duration: 6.6)) { head = 0.72 } }
            }
        }
    }

    private func bar(_ width: CGFloat) -> some View {
        let left = step > 0 ? 0.2 : 0, right = step > 1 ? 0.72 : 1, height: CGFloat = 44, count = 8
        return ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { i in
                    Color(red: 0.12, green: 0.13, blue: 0.2).overlay {
                        if !pictures.isEmpty { Image(decorative: pictures[i % pictures.count], scale: 1).resizable().scaledToFill() }
                    }
                    .frame(width: width / CGFloat(count), height: height).clipped()
                }
            }
            Color(red: 0.05, green: 0.06, blue: 0.1).opacity(0.82).frame(width: width * left)
            Color(red: 0.05, green: 0.06, blue: 0.1).opacity(0.82).frame(width: width * (1 - right)).offset(x: width * right)
            RoundedRectangle(cornerRadius: 9).strokeBorder(Color(red: 1, green: 0.8, blue: 0.16), lineWidth: 4)
                .overlay(alignment: .leading) { grip }.overlay(alignment: .trailing) { grip }
                .frame(width: width * (right - left)).offset(x: width * left)
            Capsule().fill(Color.white).frame(width: 3, height: height - 8).offset(x: width * head + 10 * (0.46 - head) / 0.26)
                .opacity(step > 1 && !reduceMotion ? 1 : 0)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private var grip: some View {
        Capsule().fill(Color.black.opacity(0.6)).frame(width: 2, height: 14).frame(width: 10).frame(maxHeight: .infinity).background(Color(red: 1, green: 0.8, blue: 0.16))
    }

    private var waves: some View {
        TimelineView(.animation(paused: !isCurrent || step < 4 || reduceMotion)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<15, id: \.self) { i in
                    let beat = 0.5 + 0.5 * sin(t * 5.5 + Double(i) * 1.7) * cos(t * 2.3 + Double(i) * 0.6)
                    Capsule().fill(Color.white).frame(width: 3, height: 5 + 21 * beat)
                }
            }
            .frame(height: 26)
            .shadow(color: .black.opacity(0.5), radius: 4)
        }
    }
}
