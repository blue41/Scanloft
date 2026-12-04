import RoomPlan
import SwiftUI

/// RoomPlan capture: Apple's guided UI produces a parametric room, exported here as USDZ.
struct RoomScanView: View {
    @EnvironmentObject private var store: CaptureStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = RoomScanModel()
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            RoomCaptureContainer(model: model).ignoresSafeArea()
            VStack {
                HStack {
                    CircleButton(symbol: "xmark") {
                        model.cancel()
                        dismiss()
                    }
                    Spacer()
                }
                Spacer()
                switch model.phase {
                case .scanning:
                    PrimaryCapsuleButton(title: "Done") { model.finishScanning() }
                case .processing:
                    ProgressView().controlSize(.large)
                case .review:
                    HStack(spacing: 12) {
                        PrimaryCapsuleButton(title: "Discard", prominent: false) { dismiss() }
                        PrimaryCapsuleButton(title: "Save room", action: save)
                    }
                }
            }
            .padding(20)
        }
        .statusBarHidden()
        .keepsScreenAwake()
        .onChange(of: model.failure) { _, failure in
            if let failure { errorMessage = failure }
        }
        .alert("Room scan failed", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("Close", role: .cancel) { dismiss() }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func save() {
        guard let room = model.result else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Room-\(UUID().uuidString).usdz")
        do {
            try room.export(to: url, exportOptions: .mesh)
            try store.add(usdzAt: url, name: store.suggestedName(for: .room), kind: .room,
                          roomSummary: RoomSummary(room: room))
            try? FileManager.default.removeItem(at: url)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension RoomSummary {
    /// Copies RoomPlan's measured surfaces and objects into the summariser.
    init(room: CapturedRoom) {
        func surfaces(_ list: [CapturedRoom.Surface], _ kind: RoomSummarizer.SurfaceKind) -> [RoomSummarizer.Surface] {
            list.map {
                RoomSummarizer.Surface(kind: kind, dimensions: $0.dimensions, transform: $0.transform,
                                       polygon: $0.polygonCorners)
            }
        }
        let all = surfaces(room.walls, .wall) + surfaces(room.doors, .door) + surfaces(room.windows, .window)
            + surfaces(room.openings, .opening) + surfaces(room.floors, .floor)
        let objects = room.objects.map {
            RoomSummarizer.Object(label: Self.label(for: $0.category), dimensions: $0.dimensions, transform: $0.transform)
        }
        self = RoomSummarizer.summarize(surfaces: all, objects: objects)
    }

    private static func label(for category: CapturedRoom.Object.Category) -> String {
        switch category {
        case .storage: return "Storage"
        case .refrigerator: return "Refrigerator"
        case .stove: return "Stove"
        case .bed: return "Bed"
        case .sink: return "Sink"
        case .washerDryer: return "Washer/Dryer"
        case .toilet: return "Toilet"
        case .bathtub: return "Bathtub"
        case .oven: return "Oven"
        case .dishwasher: return "Dishwasher"
        case .table: return "Table"
        case .sofa: return "Sofa"
        case .chair: return "Chair"
        case .fireplace: return "Fireplace"
        case .television: return "Television"
        case .stairs: return "Stairs"
        @unknown default: return "Object"
        }
    }
}

final class RoomScanModel: NSObject, ObservableObject, RoomCaptureViewDelegate {
    enum Phase { case scanning, processing, review }

    @Published var phase: Phase = .scanning
    @Published var result: CapturedRoom?
    @Published var failure: String?
    weak var captureView: RoomCaptureView?

    override init() { super.init() }

    // RoomCaptureViewDelegate inherits NSCoding; nothing here needs archiving.
    required init?(coder: NSCoder) { super.init() }
    func encode(with coder: NSCoder) {}

    func start(in view: RoomCaptureView) {
        captureView = view
        view.delegate = self
        view.captureSession.run(configuration: RoomCaptureSession.Configuration())
    }

    func finishScanning() {
        phase = .processing
        captureView?.captureSession.stop()
    }

    func cancel() {
        captureView?.captureSession.stop()
    }

    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool {
        if let error {
            DispatchQueue.main.async { self.failure = error.localizedDescription }
            return false
        }
        return true
    }

    func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
        DispatchQueue.main.async {
            if let error {
                self.failure = error.localizedDescription
            } else {
                self.result = processedResult
                self.phase = .review
            }
        }
    }
}

private struct RoomCaptureContainer: UIViewRepresentable {
    let model: RoomScanModel

    func makeUIView(context: Context) -> RoomCaptureView {
        let view = RoomCaptureView(frame: .zero)
        model.start(in: view)
        return view
    }

    func updateUIView(_ uiView: RoomCaptureView, context: Context) {}
}
