import SwiftUI

/// How well the camera is capturing right now, for the person holding the phone.
struct CaptureHealth: Equatable {
    /// From worst to best: how sharp a photo taken at this moment would be.
    enum Level: Int, Comparable, CaseIterable {
        case tooFast, fast, good, sharp

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    /// From worst to best: whether there is enough light for sharp, clean photos.
    enum Lighting: Int, Comparable {
        case dark, low, good

        static func < (a: Lighting, b: Lighting) -> Bool { a.rawValue < b.rawValue }
    }

    var level: Level = .sharp
    /// True once the phone has been moving too fast for long enough to say so out loud.
    var slowDown = false
    /// What ARKit says is wrong with tracking, when something is; shown instead of the speed reading.
    var trouble: String?
    var lighting: Lighting = .good

    /// A couple of words for the lighting warning, or nil when the light is fine.
    var lightingLabel: String? {
        switch lighting {
        case .good: return nil
        case .low: return "Low light"
        case .dark: return "Too dark"
        }
    }

    /// What to do about the light, or nil when it is fine.
    var lightingAdvice: String? {
        switch lighting {
        case .good: return nil
        case .low: return "Low light: turn on more lights, or move extra slowly"
        case .dark: return "Too dark to scan well: add more light"
        }
    }

    /// A few words for the badge.
    var label: String {
        if let trouble { return trouble }
        switch level {
        case .sharp: return "Sharp"
        case .good: return "Good"
        case .fast: return "A bit fast"
        case .tooFast: return "Too fast"
        }
    }

    /// How many of the badge's four bars are lit.
    var bars: Int { trouble == nil ? level.rawValue + 1 : 1 }

    var isPoor: Bool { trouble != nil || level == .tooFast }
}

/// Turns a stream of per-frame smear readings into a steady health reading.
///
/// One frame's reading jumps about, so readings are smoothed over a quarter of a second, and
/// a level has to be clearly left before the badge changes, so it does not flicker at a
/// boundary. Plain arithmetic, so it can be tested without a camera.
struct CaptureHealthMeter {
    /// Smear, in pixels of the camera picture, up to which each level holds.
    static let sharpBlur: Float = 2
    static let goodBlur: Float = 5
    static let fastBlur: Float = 10
    /// How quickly the reading follows the phone's movement, in seconds.
    static let smoothing: TimeInterval = 0.25
    /// How long the phone must stay too fast before it is asked to slow down.
    static let patience: TimeInterval = 0.5
    /// The shortest gap between two buzzes, in seconds.
    static let buzzGap: TimeInterval = 2.5
    /// To move to a better level the smear must drop this far below that level's limit.
    static let margin: Float = 0.85

    private(set) var health = CaptureHealth()
    /// The smoothed smear, in pixels.
    private(set) var blur: Float = 0
    private var lastTime: TimeInterval?
    private var poorSince: TimeInterval?
    private var lastBuzz: TimeInterval = -.infinity

    private static func limit(of level: CaptureHealth.Level) -> Float {
        switch level {
        case .sharp: return sharpBlur
        case .good: return goodBlur
        case .fast: return fastBlur
        case .tooFast: return .infinity
        }
    }

    /// Takes one camera frame's reading.
    /// - Parameters:
    ///   - blur: how far a photo taken now would be smeared, in pixels.
    ///   - trouble: ARKit's tracking complaint, or nil when tracking is fine.
    ///   - movingTooFast: true when that complaint is itself about moving too fast.
    /// - Returns: true when the phone should buzz to get the person's attention.
    mutating func update(blur reading: Float, time: TimeInterval, trouble: String? = nil, movingTooFast: Bool = false) -> Bool {
        let reading = reading.isFinite ? max(0, reading) : 0
        if let lastTime, time > lastTime {
            let weight = Float(1 - exp(-(time - lastTime) / Self.smoothing))
            blur += (reading - blur) * weight
        } else if lastTime == nil {
            blur = reading
        }
        lastTime = time

        // Getting worse shows at once; getting better has to be clear.
        var level = health.level
        while level > .tooFast, blur > Self.limit(of: level) { level = CaptureHealth.Level(rawValue: level.rawValue - 1) ?? .tooFast }
        while level < .sharp, let better = CaptureHealth.Level(rawValue: level.rawValue + 1), blur < Self.limit(of: better) * Self.margin { level = better }
        health.level = level
        health.trouble = trouble

        let poor = level == .tooFast || movingTooFast
        if poor {
            if poorSince == nil { poorSince = time }
        } else {
            poorSince = nil
        }
        health.slowDown = poorSince.map { time - $0 >= Self.patience } ?? false
        if health.slowDown, time - lastBuzz >= Self.buzzGap {
            lastBuzz = time
            return true
        }
        return false
    }
}

/// Turns the camera's light readings into a steady verdict on the lighting.
///
/// Two readings are used: ARKit's estimate of the light in the room (about 1000 in a well-lit
/// room), and how bright the camera picture itself is. The camera brightens its picture in
/// dim light, so a dark picture means it has run out of room to do so. A change has to last
/// a moment before it is shown, so sweeping past a window or a dark corner does not make
/// the warning flash on and off. Plain arithmetic, so it can be tested without a camera.
struct LightMeter {
    /// ARKit's light estimate below which the light is low, and below which it is too dark.
    static let lowLight: Float = 300
    static let darkLight: Float = 100
    /// Average picture brightness (0...1) below which it is too dark whatever the estimate says.
    static let darkPicture: Float = 0.1
    /// To be judged better again, a reading must rise this far above the limit it fell below.
    static let margin: Float = 1.2
    /// How long a change must last before it is shown, in seconds.
    static let patience: TimeInterval = 1
    /// The shortest gap between two buzzes about darkness, in seconds.
    static let buzzGap: TimeInterval = 10

    private(set) var level: CaptureHealth.Lighting = .good
    private var pending: (level: CaptureHealth.Lighting, since: TimeInterval)?
    private var lastBuzz: TimeInterval = -.infinity

    /// Takes one pair of readings; either may be missing.
    /// - Returns: true when the phone should buzz because it has become too dark.
    mutating func update(ambient: Float?, brightness: Float?, time: TimeInterval) -> Bool {
        let ambient = ambient.flatMap { $0.isFinite ? $0 : nil }, brightness = brightness.flatMap { $0.isFinite ? $0 : nil }
        guard ambient != nil || brightness != nil else { return false }
        // Limits are a little higher on the way back up, so a reading sitting on a limit cannot flicker.
        func below(_ value: Float?, _ limit: Float, whileAt worse: Bool) -> Bool {
            guard let value else { return false }
            return value < limit * (worse ? Self.margin : 1)
        }
        let dark = below(ambient, Self.darkLight, whileAt: level == .dark) || below(brightness, Self.darkPicture, whileAt: level == .dark)
        let low = below(ambient, Self.lowLight, whileAt: level <= .low)
        let reading: CaptureHealth.Lighting = dark ? .dark : low ? .low : .good

        guard reading != level else {
            pending = nil
            return false
        }
        if pending?.level != reading { pending = (reading, time) }
        guard let since = pending?.since, time - since >= Self.patience else { return false }
        level = reading
        pending = nil
        if reading == .dark, time - lastBuzz >= Self.buzzGap {
            lastBuzz = time
            return true
        }
        return false
    }
}

/// The scan screen's health badge: four bars and a few words, coloured by how it is going.
struct CaptureHealthBadge: View {
    let health: CaptureHealth

    static func color(for health: CaptureHealth) -> Color {
        if health.trouble != nil { return .red }
        switch health.level {
        case .sharp, .good: return .green
        case .fast: return .yellow
        case .tooFast: return .red
        }
    }

    var body: some View {
        let color = Self.color(for: health)
        HStack(spacing: 8) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(0..<4, id: \.self) { bar in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(bar < health.bars ? color : Color.white.opacity(0.28))
                        .frame(width: 4, height: CGFloat(6 + bar * 3))
                }
            }
            Text(health.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(color.opacity(health.isPoor ? 0.9 : 0), lineWidth: 1.5))
        .animation(.easeInOut(duration: 0.15), value: health)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Capture quality: \(health.label)")
    }
}

/// The lighting warning beside the health badge. Only shown when the light is not good enough.
struct LightingChip: View {
    let lighting: CaptureHealth.Lighting

    var body: some View {
        let dark = lighting == .dark
        Label(dark ? "Too dark" : "Low light", systemImage: dark ? "lightbulb.slash.fill" : "sun.min.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .symbolRenderingMode(.hierarchical)
            .lineLimit(1)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background((dark ? Color.red : Color.orange).opacity(dark ? 0.85 : 0.75), in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(dark ? "Lighting: too dark" : "Lighting: low light")
    }
}

/// The unmissable version, for when the phone keeps moving too fast: a banner, and a red
/// glow round the edge of the screen that can be seen without looking away from the room.
struct SlowDownPrompt: View {
    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 44)
                .strokeBorder(Color.red.opacity(0.85), lineWidth: 10)
                .blur(radius: 8)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            Label("Slow down", systemImage: "tortoise.fill")
                .font(.title2.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Color.red.opacity(0.92), in: Capsule())
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                .padding(.top, 150)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Slow down")
    }
}
