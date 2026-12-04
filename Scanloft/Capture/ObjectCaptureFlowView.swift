import RealityKit
import SwiftUI

/// Guided photogrammetry: Apple's Object Capture session gathers the images,
/// then an on-device `PhotogrammetrySession` reconstructs a textured USDZ.
struct ObjectCaptureFlowView: View {
    @EnvironmentObject private var store: CaptureStore
    @Environment(\.dismiss) private var dismiss

    @State private var session: ObjectCaptureSession?
    @State private var workFolder: URL?
    @State private var reconstructing = false
    @State private var progress: Double = 0
    @State private var stage: String?
    @State private var errorMessage: String?
    @State private var reconstruction: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let session, !reconstructing {
                ObjectCaptureView(session: session)
                    .ignoresSafeArea()
                controls(for: session)
            }
            if reconstructing {
                ProcessingOverlay(title: "Reconstructing model…", progress: progress, detail: stage)
                VStack {
                    Spacer()
                    PrimaryCapsuleButton(title: "Cancel", prominent: false) { close() }
                        .padding(.bottom, 40)
                }
            }
        }
        .statusBarHidden()
        .keepsScreenAwake()
        .onAppear(perform: begin)
        .onChange(of: session?.state) { _, state in
            guard let state else { return }
            switch state {
            case .completed:
                startReconstruction()
            case .failed(let error):
                errorMessage = error.localizedDescription
            default:
                break
            }
        }
        .alert("Capture failed", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("Close", role: .cancel) { close() }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func controls(for session: ObjectCaptureSession) -> some View {
        VStack {
            HStack {
                CircleButton(symbol: "xmark") { close() }
                Spacer()
                if case .capturing = session.state {
                    StatPill(symbol: "camera", text: "\(session.numberOfShotsTaken) / \(session.maximumNumberOfInputImages)")
                }
            }
            Spacer()
            if let message = feedbackMessage(session) {
                Text(message)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 10)
            }
            switch session.state {
            case .ready:
                PrimaryCapsuleButton(title: "Continue") { _ = session.startDetecting() }
            case .detecting:
                HStack(spacing: 12) {
                    PrimaryCapsuleButton(title: "Reset box", prominent: false) { session.resetDetection() }
                    PrimaryCapsuleButton(title: "Start capture") { session.startCapturing() }
                }
            case .capturing:
                if session.userCompletedScanPass {
                    HStack(spacing: 12) {
                        PrimaryCapsuleButton(title: "Another pass", prominent: false) { session.beginNewScanPass() }
                        PrimaryCapsuleButton(title: "Finish") { session.finish() }
                    }
                } else {
                    PrimaryCapsuleButton(title: "Finish early", prominent: false) { session.finish() }
                }
            case .finishing:
                ProgressView().controlSize(.large)
            default:
                EmptyView()
            }
        }
        .padding(20)
    }

    private func feedbackMessage(_ session: ObjectCaptureSession) -> String? {
        switch session.state {
        case .ready: return "Aim at your object, then continue"
        case .detecting: return "Adjust the box to fit the object"
        default: break
        }
        let feedback = session.feedback
        if feedback.contains(.objectTooClose) { return "Move farther away" }
        if feedback.contains(.objectTooFar) { return "Move closer" }
        if feedback.contains(.movingTooFast) { return "Slow down" }
        if feedback.contains(.environmentTooDark) || feedback.contains(.environmentLowLight) { return "More light needed" }
        if feedback.contains(.outOfFieldOfView) { return "Keep the object in view" }
        return nil
    }

    private func begin() {
        guard session == nil, workFolder == nil else { return }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("ObjectCapture-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: folder.appendingPathComponent("Images"), withIntermediateDirectories: true)
            try fm.createDirectory(at: folder.appendingPathComponent("Checkpoints"), withIntermediateDirectories: true)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        workFolder = folder

        var configuration = ObjectCaptureSession.Configuration()
        configuration.checkpointDirectory = folder.appendingPathComponent("Checkpoints")
        let newSession = ObjectCaptureSession()
        newSession.start(imagesDirectory: folder.appendingPathComponent("Images"), configuration: configuration)
        session = newSession
    }

    private func startReconstruction() {
        guard !reconstructing, let folder = workFolder else { return }
        reconstructing = true
        // The capture session must be released before photogrammetry can use the camera pipeline's memory.
        session = nil
        let name = store.suggestedName(for: .photo)

        reconstruction = Task {
            do {
                var configuration = PhotogrammetrySession.Configuration()
                configuration.checkpointDirectory = folder.appendingPathComponent("Checkpoints")
                let photogrammetry = try PhotogrammetrySession(input: folder.appendingPathComponent("Images"),
                                                               configuration: configuration)
                let output = folder.appendingPathComponent("model.usdz")
                try photogrammetry.process(requests: [.modelFile(url: output)])

                for try await event in photogrammetry.outputs {
                    if Task.isCancelled {
                        photogrammetry.cancel()
                        break
                    }
                    switch event {
                    case .requestProgress(_, let fraction):
                        progress = fraction
                    case .requestProgressInfo(_, let info):
                        stage = Self.describe(info.processingStage)
                    case .requestError(_, let error):
                        throw error
                    case .processingComplete:
                        try store.add(usdzAt: output, name: name, kind: .photo)
                        close()
                        return
                    case .processingCancelled:
                        return
                    default:
                        break
                    }
                }
            } catch {
                reconstructing = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private static func describe(_ stage: PhotogrammetrySession.Output.ProcessingStage?) -> String? {
        switch stage {
        case .preProcessing: return "Preparing images"
        case .imageAlignment: return "Aligning images"
        case .pointCloudGeneration: return "Building point cloud"
        case .meshGeneration: return "Generating mesh"
        case .textureMapping: return "Mapping textures"
        case .optimization: return "Optimising"
        default: return nil
        }
    }

    private func close() {
        reconstruction?.cancel()
        session?.cancel()
        session = nil
        if let workFolder { try? FileManager.default.removeItem(at: workFolder) }
        dismiss()
    }
}
