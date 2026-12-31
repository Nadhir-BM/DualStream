import AVFoundation
import SwiftUI

/// Scenes of the presentation: the two pages about the editors, then those of the third and fifth builds. Each one plays
/// again and again while its page is on screen.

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

// MARK: - Build 3

/// Captures are chosen, the phone scans the code, and they fly into it.
struct NewsPhoneSending: View {
    let pictures: [CGImage]
    let isCurrent: Bool
    let size: CGSize
    @State private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let code = PhoneShare.code("DualStream")

    var body: some View {
        let tall = size.height * 0.84, wide = tall * 0.5, phone = CGPoint(x: size.width * 0.74, y: size.height / 2)
        let tile = min(size.width * 0.36, size.height * 0.42), small = wide - 38, gap = small * 9 / 16 + 9
        ZStack {
            if let first = pictures.first {
                Image(decorative: first, scale: 1).resizable().scaledToFill().frame(width: size.width + 40, height: size.height).clipped()
                    .blur(radius: 34).overlay(Color.black.opacity(0.5)).offset(x: 20)
            }
            RoundedRectangle(cornerRadius: wide * 0.17).fill(Color(red: 0.05, green: 0.06, blue: 0.1))
                .overlay(RoundedRectangle(cornerRadius: wide * 0.17).strokeBorder(Color.white.opacity(0.4), lineWidth: 4))
                .overlay(alignment: .top) { Capsule().fill(Color.white.opacity(0.3)).frame(width: wide * 0.28, height: 7).padding(.top, 15) }
                .frame(width: wide, height: tall).shadow(color: .black.opacity(0.4), radius: 18, y: 9)
                .scaleEffect(step == 3 && !reduceMotion ? 1.02 : 1)
                .position(phone)
            RoundedRectangle(cornerRadius: 16).fill(Color.white)
                .overlay { if let code = Self.code { Image(nsImage: code).interpolation(.none).resizable().padding(9) } }
                .frame(width: wide * 0.68, height: wide * 0.68)
                .scaleEffect(step > 2 ? 0.5 : step > 1 ? 1 : 0.8).opacity(step == 2 ? 1 : 0)
                .position(phone)
            ForEach(Array(pictures.prefix(3).enumerated()), id: \.offset) { i, picture in
                let sent = step > 2, chosen = step > 0
                Image(decorative: picture, scale: 1).resizable().scaledToFill()
                    .frame(width: sent ? small : tile, height: (sent ? small : tile) * 9 / 16)
                    .clipShape(RoundedRectangle(cornerRadius: sent ? 10 : 14))
                    .overlay(RoundedRectangle(cornerRadius: sent ? 10 : 14).strokeBorder(Color.white, lineWidth: chosen && !sent ? 3 : 0))
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: "checkmark").font(.system(size: 12, weight: .heavy)).foregroundStyle(.black)
                            .frame(width: 25, height: 25).background(Color.white, in: Circle()).padding(9)
                            .scaleEffect(chosen && !sent ? 1 : 0.2).opacity(chosen && !sent ? 1 : 0)
                    }
                    .shadow(color: .black.opacity(0.3), radius: 9, y: 5)
                    .position(x: sent ? phone.x : size.width * 0.26, y: size.height / 2 + CGFloat(i - 1) * (sent ? gap : tile * 9 / 16 + 18) - (sent ? 18 : 0))
                    .animation(motion(Double(i) * 0.13), value: step)
            }
            HStack(spacing: 7) {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold))
                Text("Envoyé").font(.system(size: 15, weight: .semibold)).lineLimit(1).fixedSize()
            }
            .foregroundStyle(.black).padding(.horizontal, 17).frame(height: 36).background(Color(red: 0.43, green: 0.86, blue: 0.49), in: Capsule())
            .scaleEffect(step > 3 ? 1 : 0.5).opacity(step > 3 ? 1 : 0)
            .position(x: phone.x, y: phone.y + tall / 2 - 40)
        }
        .frame(width: size.width, height: size.height)
        .animation(motion(0), value: step)
        .modifier(Steps(isPlaying: isCurrent, seconds: [0.8, 1.3, 1.5, 1.1], step: $step))
    }

    private func motion(_ delay: Double) -> Animation { reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.62, dampingFraction: 0.8).delay(delay) }
}

/// The fan, the keyboard and the echo go away one by one: only the voice is left.
struct NewsCleanVoice: View {
    let picture: CGImage?
    let isCurrent: Bool
    let size: CGSize
    @State private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let noises: [(String, String)] = [("wind", L("Ventilateur")), ("keyboard", L("Clavier")), ("speaker.wave.2.fill", L("Écho"))]
        ZStack {
            if let picture {
                Image(decorative: picture, scale: 1).resizable().scaledToFill().frame(width: size.width + 40, height: size.height).clipped()
                    .blur(radius: 34).overlay(Color.black.opacity(0.55)).offset(x: 20)
            }
            VStack(spacing: size.height * 0.07) {
                Image(systemName: "mic.fill").font(.system(size: size.height * 0.075)).foregroundStyle(.black)
                    .frame(width: size.height * 0.17, height: size.height * 0.17).background(Color.white, in: Circle())
                    .background { Circle().fill(Color.white.opacity(0.16)).scaleEffect(step > 3 ? 1.45 : 1) }
                NewsWave(noise: Double(max(0, 3 - max(0, step - 1))), isPlaying: isCurrent && !reduceMotion)
                    .frame(width: size.width * 0.8, height: size.height * 0.3)
                HStack(spacing: 12) {
                    ForEach(Array(noises.enumerated()), id: \.offset) { i, noise in
                        let isGone = step > i + 1
                        HStack(spacing: 8) {
                            ZStack {
                                Image(systemName: noise.0).opacity(isGone ? 0 : 1)
                                Image(systemName: "checkmark").opacity(isGone ? 1 : 0)
                            }
                            .font(.system(size: 14, weight: .semibold)).frame(width: 18)
                            Text(verbatim: noise.1).font(.system(size: 14, weight: .semibold)).lineLimit(1).fixedSize()
                                .overlay { Capsule().fill(Color.white).frame(height: 2).scaleEffect(x: isGone ? 1 : 0, anchor: .leading) }
                        }
                        .padding(.horizontal, 15).frame(height: 38)
                        .background(isGone ? Color.white.opacity(0.1) : Color(red: 0.95, green: 0.5, blue: 0.24).opacity(0.85), in: Capsule())
                        .opacity(isGone ? 0.55 : 1)
                        .offset(y: step > 0 ? 0 : 26).opacity(step > 0 ? 1 : 0)
                        .animation(motion(step == 1 ? Double(i) * 0.09 : 0), value: step)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .animation(motion(0), value: step)
        .modifier(Steps(isPlaying: isCurrent, seconds: [0.4, 1.3, 1.1, 1.1], step: $step))
    }

    private func motion(_ delay: Double) -> Animation { reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.55, dampingFraction: 0.82).delay(delay) }
}

/// The sound of the microphone: white for the voice, orange for what is around it (`noise`: 3 sources, then none).
private struct NewsWave: View, Animatable {
    var noise: Double
    let isPlaying: Bool
    var animatableData: Double { get { noise } set { noise = newValue } }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !isPlaying)) { timeline in
            let time = isPlaying ? timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1_000) : 3.3
            Canvas { context, area in
                let count = 46, pitch = area.width / CGFloat(count)
                for i in 0..<count {
                    let x = Double(i), middle = (x - 22.5) / 13
                    let speech = 0.5 + 0.5 * sin(time * 2.3) * cos(time * 1.1)
                    let voice = exp(-middle * middle) * (0.25 + 0.75 * speech) * (0.45 + 0.55 * abs(sin(x * 0.62 + time * 5) * cos(x * 0.23 - time * 3.1)))
                    let around = noise / 3 * (0.2 + 0.32 * abs(sin(x * 1.9 + time * 9) * sin(x * 3.7 - time * 6.3)))
                    func bar(_ part: Double, _ color: Color) {
                        let height = max(5, area.height * CGFloat(min(1, part)))
                        context.fill(Path(roundedRect: CGRect(x: CGFloat(i) * pitch + pitch * 0.2, y: (area.height - height) / 2, width: pitch * 0.6, height: height), cornerRadius: pitch * 0.3), with: .color(color))
                    }
                    if noise > 0.01 { bar(voice * 0.9 + around, Color(red: 0.95, green: 0.5, blue: 0.24).opacity(0.85)) }
                    bar(voice * 0.9, .white)
                }
            }
        }
    }
}

/// A button changes place, another one leaves, then the whole bar goes to the side.
struct NewsGameBar<Clip: View>: View {
    let isCurrent: Bool
    let size: CGSize
    @ViewBuilder let clip: Clip
    @State private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var buttons: [StreamButton] {
        switch step {
        case 0: return [.sound, .microphone, .refresh, .screenshot, .record, .quit]
        case 1: return [.record, .sound, .microphone, .refresh, .screenshot, .quit]
        default: return [.record, .sound, .microphone, .screenshot, .quit]
        }
    }

    var body: some View {
        let isAside = step > 2, side = min(58, size.width * 0.095), long = CGFloat(buttons.count) * side + 14
        let centre = isAside ? CGPoint(x: 24 + side / 2 + 7, y: size.height / 2) : CGPoint(x: size.width / 2, y: size.height - side / 2 - 34)
        ZStack {
            clip.frame(width: size.width, height: size.height)
            RoundedRectangle(cornerRadius: side * 0.42).fill(Color.black.opacity(0.72))
                .overlay(RoundedRectangle(cornerRadius: side * 0.42).strokeBorder(Color.white.opacity(0.16)))
                .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
                .frame(width: isAside ? side + 14 : long, height: isAside ? long : side + 14)
                .position(centre)
            ForEach([StreamButton.sound, .microphone, .refresh, .screenshot, .record, .quit], id: \.self) { button in
                let place = buttons.firstIndex(of: button), along = (CGFloat(place ?? 2) - CGFloat(buttons.count - 1) / 2) * side
                // The one being moved is lifted while it travels.
                let isMoving = button == .record && step == 1
                Image(systemName: button.icon).font(.system(size: side * 0.36, weight: .medium)).foregroundStyle(button == .record ? .black : .white)
                    .frame(width: side - 10, height: side - 10)
                    .background(button == .record ? Color.white : .white.opacity(0.12), in: RoundedRectangle(cornerRadius: side * 0.3))
                    .modifier(NewsLift(progress: isMoving ? 1 : 0, height: reduceMotion ? 0 : side * 0.75))
                    .scaleEffect(place == nil ? 0.2 : 1).opacity(place == nil ? 0 : 1)
                    .position(x: centre.x + (isAside ? 0 : along), y: centre.y + (isAside ? along : 0))
                    .zIndex(button == .record ? 1 : 0)
            }
        }
        .frame(width: size.width, height: size.height)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.75, dampingFraction: 0.82), value: step)
        .modifier(Steps(isPlaying: isCurrent, seconds: [1.2, 1.5, 1.4], step: $step))
    }
}

/// Up, then down again, on the way from one place to another.
private struct NewsLift: ViewModifier, Animatable {
    var progress: Double
    let height: CGFloat
    var animatableData: Double { get { progress } set { progress = newValue } }
    func body(content: Content) -> some View {
        let up = sin(min(1, max(0, progress)) * .pi)
        content.scaleEffect(1 + up * 0.14).shadow(color: .black.opacity(up * 0.5), radius: 9, y: 6).offset(y: -height * up)
    }
}

/// The headphones go away: the game stops, then the sound is off.
struct NewsCare<Clip: View>: View {
    let isCurrent: Bool
    let size: CGSize
    @ViewBuilder let clip: (_ isPlaying: Bool) -> Clip
    @State private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isPaused = step > 1, unit = size.height * 0.2
        ZStack {
            clip(!isPaused).frame(width: size.width + 40, height: size.height).offset(x: 20)
            Color.black.opacity(isPaused ? 0.55 : 0.12)
            Image(systemName: "headphones").font(.system(size: unit * 0.52, weight: .medium)).foregroundStyle(.black)
                .frame(width: unit, height: unit).background(Color.white, in: Circle()).shadow(color: .black.opacity(0.35), radius: 12, y: 6)
                .rotationEffect(.degrees(step > 1 && !reduceMotion ? 24 : 0))
                .scaleEffect(step == 0 ? 0.4 : 1)
                .offset(y: step > 1 && !reduceMotion ? size.height * 0.5 : 0).opacity(step == 1 ? 1 : 0)
                .animation(reduceMotion ? .easeOut(duration: 0.2) : step == 2 ? .easeIn(duration: 0.45) : motion, value: step)
            VStack(spacing: 18) {
                Image(systemName: "pause.fill").font(.system(size: unit * 0.55)).frame(width: unit * 1.25, height: unit * 1.25)
                    .background(Color.white.opacity(0.2), in: Circle())
                Label { Text("Son coupé") } icon: { Image(systemName: "speaker.slash.fill") }.font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 16).frame(height: 36).background(Color.black.opacity(0.6), in: Capsule())
                    .offset(y: step == 3 ? 0 : 12).opacity(step == 3 ? 1 : 0)
            }
            .scaleEffect(isPaused ? 1 : 0.7).opacity(isPaused ? 1 : 0)
            .animation(step == 2 ? motion.delay(reduceMotion ? 0 : 0.3) : motion, value: step)
        }
        .frame(width: size.width, height: size.height)
        .animation(motion, value: step)
        .modifier(Steps(isPlaying: isCurrent, seconds: [0.5, 1.6, 1.1], step: $step))
    }

    private var motion: Animation { reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.55, dampingFraction: 0.78) }
}

// MARK: - Build 5

/// The same moment of a game twice in one video, one above the other: as the console sends it (30 FPS), then as DualStream
/// shows it (its network, and the added pictures: 60 FPS). Both halves are layers of one player: they cannot drift apart.
@MainActor final class NewsPairPlayer: ObservableObject {
    let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?

    init() {
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        if let url = WhatsNew.resource("News-pair", "mp4") { looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url)) }
    }

    func play(_ plays: Bool) { if plays { player.play() } else { player.pause() } }
}

/// One half of it, filling its frame.
private struct NewsHalf: NSViewRepresentable {
    let player: AVPlayer
    let isAfter: Bool

    func makeNSView(context: Context) -> HalfView { HalfView(player: player, isAfter: isAfter) }
    func updateNSView(_ view: HalfView, context: Context) {}
    static func dismantleNSView(_ view: HalfView, coordinator: ()) { view.picture.player = nil }

    final class HalfView: NSView {
        static let half = CGSize(width: 1120, height: 784)
        let picture: AVPlayerLayer
        private let isAfter: Bool

        init(player: AVPlayer, isAfter: Bool) {
            picture = AVPlayerLayer(player: player)
            self.isAfter = isAfter
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            picture.videoGravity = .resize
            layer?.addSublayer(picture)
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            let k = max(bounds.width / Self.half.width, bounds.height / Self.half.height), w = Self.half.width * k, h = Self.half.height * k
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // The second half is the lower one.
            picture.frame = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2 - (isAfter ? 0 : h), width: w, height: 2 * h)
            CATransaction.commit()
        }
    }
}

/// One half, over its still picture (all there is with reduced motion).
private struct NewsGame: View {
    let still: CGImage?
    let player: AVPlayer
    let isAfter: Bool
    let area: CGSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color(red: 0.08, green: 0.09, blue: 0.15)
            .overlay { if let still { Image(decorative: still, scale: 1).resizable().interpolation(.high).scaledToFill() } }
            .overlay { if !reduceMotion { NewsHalf(player: player, isAfter: isAfter) } }
            .frame(width: area.width, height: area.height).clipped()
    }
}

private struct NewsLabel: View {
    let text: LocalizedStringKey
    let symbol: String
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
            Text(text).font(.system(size: 14, weight: .semibold)).lineLimit(1).fixedSize()
        }
        .padding(.horizontal, 14).frame(height: 32).background(Color.black.opacity(0.65), in: Capsule())
    }
}

/// Before on the left of the line, after on its right (`line`: 0…1 of the width).
private struct NewsBeforeAfter: View {
    let soft: CGImage?, sharp: CGImage?
    let player: AVPlayer
    let line: CGFloat
    let area: CGSize

    var body: some View {
        ZStack(alignment: .leading) {
            NewsGame(still: soft, player: player, isAfter: false, area: area)
            NewsGame(still: sharp, player: player, isAfter: true, area: area)
                .mask(alignment: .trailing) { Rectangle().frame(width: max(0, area.width * (1 - line))) }
            Rectangle().fill(Color.white).frame(width: 3).shadow(color: .black.opacity(0.5), radius: 6)
                .overlay {
                    Image(systemName: "arrow.left.and.right").font(.system(size: 13, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 36, height: 36).background(Color.white, in: Circle()).shadow(color: .black.opacity(0.3), radius: 6, y: 2)
                }
                .frame(width: 3).offset(x: area.width * line - 1.5)
        }
        .frame(width: area.width, height: area.height).clipped()
    }
}

/// 30, then 60.
private struct NewsRate: View {
    let isDoubled: Bool
    let height: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: height * 0.05) {
            ZStack {
                ForEach([30, 60], id: \.self) { rate in
                    let isShown = (rate == 60) == isDoubled
                    Text(verbatim: "\(rate)").font(.system(size: height, weight: .bold).monospacedDigit())
                        .offset(y: isShown || reduceMotion ? 0 : rate == 60 ? height * 0.3 : -height * 0.3).opacity(isShown ? 1 : 0)
                }
            }
            Text(verbatim: "FPS").font(.system(size: height * 0.36, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
        }
    }
}

/// Three pictures of the game, then the two that DualStream adds.
private struct NewsStrip: View {
    let picture: CGImage?
    let isHere: Bool, isDoubled: Bool
    let slot: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let height = slot * 1.25
        ZStack {
            ForEach(0..<5, id: \.self) { i in
                let isAdded = i % 2 == 1, isShown = isAdded ? isDoubled : isHere
                Color(red: 0.08, green: 0.09, blue: 0.15)
                    .overlay { if let picture { Image(decorative: picture, scale: 1).resizable().interpolation(.high).scaledToFill().offset(x: CGFloat(2 - i) * slot * 0.1) } }
                    .frame(width: slot * 0.92, height: height).clipShape(RoundedRectangle(cornerRadius: slot * 0.1))
                    .overlay(RoundedRectangle(cornerRadius: slot * 0.1).strokeBorder(Color.white.opacity(isAdded ? 1 : 0.25), lineWidth: isAdded ? 3 : 1))
                    .overlay(alignment: .top) {
                        if isAdded {
                            Image(systemName: "plus").font(.system(size: slot * 0.11, weight: .heavy)).foregroundStyle(.black)
                                .frame(width: slot * 0.23, height: slot * 0.23).background(Color.white, in: Circle()).offset(y: -slot * 0.115)
                        }
                    }
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 6)
                    .scaleEffect(isShown ? 1 : 0.6).offset(x: CGFloat(i - 2) * slot, y: isShown || reduceMotion ? 0 : isAdded ? 60 : 24).opacity(isShown ? 1 : 0)
                    .animation(NewsMove.spring(isShown ? Double(i / 2) * 0.1 : 0, reduced: reduceMotion), value: isShown)
            }
        }
        .frame(height: height)
    }
}

private enum NewsMove {
    static func spring(_ delay: Double = 0, reduced: Bool) -> Animation { reduced ? .easeOut(duration: 0.2) : .spring(response: 0.6, dampingFraction: 0.78).delay(delay) }
}

/// A DualSense whose left stick is pushed to the right.
private struct NewsPad: View {
    let isPushed: Bool
    let width: CGFloat

    var body: some View {
        let k = width / ControllerGeometry.canvas.width, stick = ControllerGeometry.dualSense.leftStick, r = 58 * k
        ControllerArt(model: .dualSense, light: ArtRGB(r: 0.35, g: 0.55, b: 1))
            .frame(width: width, height: width * ControllerGeometry.canvas.height / ControllerGeometry.canvas.width)
            .overlay(alignment: .topLeading) {
                ZStack {
                    Circle().strokeBorder(Color.white, lineWidth: max(2, 5 * k)).frame(width: r * 2.7, height: r * 2.7).opacity(isPushed ? 0.9 : 0.35)
                    Circle().fill(Color.white).frame(width: r * 1.35, height: r * 1.35).shadow(color: .black.opacity(0.5), radius: 5, y: 2).offset(x: isPushed ? r * 0.75 : 0)
                }
                .position(x: stick.x * k, y: stick.y * k)
            }
    }
}

/// From the stick to the screen, before and now, slowed down about 17 times: 95 ms in all, 20 of them saved at the start.
private struct NewsLag: View {
    let isPushed: Bool
    let width: CGFloat
    static let late = 0.34, trip = 1.6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            lane("Avant", late: Self.late, Color.white.opacity(0.75))
            lane("Maintenant", late: 0, Color(red: 0.43, green: 0.86, blue: 0.49))
            HStack(spacing: 5) {
                Image(systemName: "tortoise.fill")
                Text("Au ralenti")
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.65)).frame(maxWidth: .infinity, alignment: .trailing).padding(.top, -4)
        }
        .frame(width: width)
    }

    private func lane(_ name: LocalizedStringKey, late: Double, _ color: Color) -> some View {
        HStack(spacing: 12) {
            Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1).fixedSize().frame(width: 86, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18)).frame(height: 5)
                    Capsule().fill(color).frame(width: isPushed ? geo.size.width : 5, height: 5).opacity(isPushed ? 1 : 0)
                    Circle().fill(color).frame(width: 17, height: 17).offset(x: isPushed ? geo.size.width - 17 : 0)
                }
                .frame(maxHeight: .infinity)
                .animation(isPushed && !reduceMotion ? .linear(duration: Self.trip).delay(late) : .easeOut(duration: 0.2), value: isPushed)
            }
            Image(systemName: "display").font(.system(size: 19, weight: .medium)).foregroundStyle(isPushed ? color : .white.opacity(0.35))
                .scaleEffect(isPushed ? 1.15 : 1)
                .animation(isPushed && !reduceMotion ? .spring(response: 0.3, dampingFraction: 0.5).delay(late + Self.trip) : .easeOut(duration: 0.2), value: isPushed)
        }
        .frame(height: 24)
    }
}

private struct NewsBackdrop: View {
    let picture: CGImage?
    let size: CGSize
    var body: some View {
        if let picture {
            Image(decorative: picture, scale: 1).resizable().scaledToFill().frame(width: size.width + 40, height: size.height).clipped()
                .blur(radius: 30).brightness(0.04).overlay(Color.black.opacity(0.42)).offset(x: 20)
        }
    }
}

/// The three novelties at once, each one in its tile.
struct NewsBetter: View {
    let soft: CGImage?, sharp: CGImage?
    let isCurrent: Bool
    let size: CGSize
    @State private var step = 0
    @StateObject private var game = NewsPairPlayer()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let gap: CGFloat = 4, left = size.width * 0.54, right = size.width - left - gap + 40, half = (size.height - gap) / 2
        let line: CGFloat = [1.05, 0.5, 0.2, 0.72, 0.45][step]
        HStack(spacing: gap) {
            NewsBeforeAfter(soft: soft, sharp: sharp, player: game.player, line: line, area: CGSize(width: left, height: size.height))
                .animation(reduceMotion ? .easeOut(duration: 0.2) : .easeInOut(duration: 1.3), value: step)
                .overlay(alignment: .bottomLeading) { NewsLabel(text: "Plus de détails", symbol: "sparkles").padding(16) }
                .modifier(arrival(0))
            VStack(spacing: gap) {
                tile(CGSize(width: right, height: half), "30 → 60 FPS", "square.stack.3d.down.right.fill") {
                    VStack(spacing: half * 0.09) {
                        NewsRate(isDoubled: step > 1, height: half * 0.24)
                        NewsStrip(picture: sharp, isHere: step > 0, isDoubled: step > 1, slot: (right - 40) * 0.178)
                    }
                    .padding(.bottom, 34)
                }
                .modifier(arrival(1))
                tile(CGSize(width: right, height: half), "Moins de latence", "gamecontroller.fill") {
                    VStack(spacing: 8) {
                        NewsPad(isPushed: step > 2, width: half * 0.6)
                        NewsLag(isPushed: step > 2, width: (right - 40) * 0.88)
                    }
                    .padding(.bottom, 40)
                }
                .modifier(arrival(2))
            }
        }
        .offset(x: 20).frame(width: size.width, height: size.height)
        .animation(NewsMove.spring(reduced: reduceMotion), value: step)
        .onChange(of: isCurrent) { game.play($0) }.onAppear { game.play(isCurrent) }
        .modifier(Steps(isPlaying: isCurrent, seconds: [0.4, 1.8, 1.8, 2.2], step: $step))
    }

    private func tile<C: View>(_ area: CGSize, _ name: LocalizedStringKey, _ symbol: String, @ViewBuilder _ content: () -> C) -> some View {
        ZStack {
            NewsBackdrop(picture: sharp, size: CGSize(width: area.width, height: area.height)).frame(width: area.width, height: area.height)
            content().padding(.trailing, 40) // past the edge of the window
        }
        .frame(width: area.width, height: area.height).clipped()
        .overlay(alignment: .bottomLeading) { NewsLabel(text: name, symbol: symbol).padding(16) }
    }

    private struct Arrival: ViewModifier {
        let isHere: Bool, delay: Double, reduced: Bool
        func body(content: Content) -> some View {
            content.clipShape(RoundedRectangle(cornerRadius: isHere ? 0 : 14)).scaleEffect(isHere ? 1 : 0.9)
                .animation(NewsMove.spring(delay, reduced: reduced), value: isHere)
        }
    }
    private func arrival(_ i: Int) -> Arrival { Arrival(isHere: step > 0, delay: Double(i) * 0.09, reduced: reduceMotion) }
}
