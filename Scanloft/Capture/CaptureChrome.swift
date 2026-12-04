import SwiftUI

/// Small shared controls for the full-screen capture experiences.
struct CircleButton: View {
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(.ultraThinMaterial, in: Circle())
        }
    }
}

struct StatPill: View {
    let symbol: String
    let text: String

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.ultraThinMaterial, in: Capsule())
    }
}

struct PrimaryCapsuleButton: View {
    let title: String
    var prominent = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .foregroundStyle(prominent ? .black : .white)
                .padding(.horizontal, 26).padding(.vertical, 14)
                .background(prominent ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
        }
    }
}

struct ProcessingOverlay: View {
    let title: String
    let progress: Double?
    var detail: String?

    var body: some View {
        ZStack {
            Color.black.opacity(0.72).ignoresSafeArea()
            VStack(spacing: 16) {
                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(width: 220)
                    Text("\(Int(progress * 100))%")
                        .font(.title3.weight(.semibold).monospacedDigit())
                } else {
                    ProgressView().controlSize(.large)
                }
                Text(title).font(.headline)
                if let detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(28)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22))
        }
    }
}

/// The single owner of the system idle timer. Several features need the screen kept on
/// (capturing, reconstructing, web sharing) and can overlap, so each holds a named claim
/// and auto-lock only returns when the last claim is released.
@MainActor
enum ScreenAwake {
    private static var claims: Set<String> = []

    static func hold(_ claim: String) {
        claims.insert(claim)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    static func release(_ claim: String) {
        claims.remove(claim)
        UIApplication.shared.isIdleTimerDisabled = !claims.isEmpty
    }

    static var isHeld: Bool { !claims.isEmpty }
}

/// Keeps the screen on while a capture or reconstruction is running: scanning involves
/// no touches, so the device would otherwise auto-lock and interrupt the session.
private struct KeepAwake: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { ScreenAwake.hold("capture") }
            .onDisappear { ScreenAwake.release("capture") }
    }
}

extension View {
    func keepsScreenAwake() -> some View { modifier(KeepAwake()) }
}
