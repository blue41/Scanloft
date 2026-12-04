import PhotosUI
import SwiftUI

/// Makes an item from a photo of a real object: pick or take the photo, check the cut-out,
/// type the object's real size.
struct AddPhotoItemSheet: View {
    let imperial: Bool
    let onAdd: (String, SIMD3<Float>, PreparedPhoto) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var claude: ClaudeAccess

    private enum Field { case name, width, height, depth }

    @State private var pickerItem: PhotosPickerItem?
    @State private var source: UIImage?
    @State private var prepared: PreparedPhoto?
    @State private var cutOut = true
    @State private var working = false
    @State private var failed = false
    @State private var showCamera = false
    @State private var name = "Item"
    @State private var width = ""
    @State private var height = ""
    @State private var depth = ""
    @State private var keepProportions = true
    @State private var estimating = false
    @State private var estimateNote: String?
    @State private var estimateFailed = false
    @FocusState private var focus: Field?

    private var size: SIMD3<Float>? {
        guard let w = LengthFormat.metres(fromInput: width, imperial: imperial),
              let h = LengthFormat.metres(fromInput: height, imperial: imperial),
              let d = LengthFormat.metres(fromInput: depth, imperial: imperial) else { return nil }
        return SIMD3(w, h, d)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    photoArea
                    if source != nil {
                        Toggle("Cut the object out", isOn: $cutOut)
                    }
                } footer: {
                    if let prepared, cutOut, !prepared.isCutOut {
                        Text("The object could not be separated from its background, so the whole photo is used. A plain background works best.")
                    }
                }
                Section {
                    TextField("Name", text: $name).focused($focus, equals: .name)
                    field("Width", $width, .width)
                    field("Height", $height, .height)
                    field("Depth", $depth, .depth)
                    Toggle("Keep the photo's proportions", isOn: $keepProportions)
                    if claude.hasKey, prepared != nil {
                        Button {
                            estimate()
                        } label: {
                            HStack {
                                Label("Estimate name and size with Claude", systemImage: "bubble.left.and.text.bubble.right")
                                if estimating { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(estimating || working)
                    }
                    if let estimateNote {
                        Text(estimateNote)
                            .font(.footnote)
                            .foregroundStyle(estimateFailed ? Color.red : Color.secondary)
                    }
                } header: {
                    Text("Real size")
                } footer: {
                    Text("The photo covers the front at exactly this size and is given the depth you enter. One photo cannot show the hidden sides: the back repeats the front and the edges take the colours nearest them.")
                }
            }
            .navigationTitle("Item from Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        if let size, let prepared {
                            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            onAdd(trimmed.isEmpty ? "Item" : trimmed, size, prepared)
                            dismiss()
                        }
                    }
                    .disabled(size == nil || prepared == nil || working)
                }
            }
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        source = image
                    } else {
                        failed = true
                    }
                }
            }
            .task(id: PrepareKey(image: source, cutOut: cutOut)) { await prepare() }
            .onChange(of: width) { _, _ in if focus == .width { matchProportions(from: .width) } }
            .onChange(of: height) { _, _ in if focus == .height { matchProportions(from: .height) } }
            .onChange(of: keepProportions) { _, on in if on { matchProportions(from: .width) } }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { image in source = image }.ignoresSafeArea()
            }
            .alert("That photo could not be opened", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private var photoArea: some View {
        VStack(spacing: 12) {
            if let prepared {
                Image(uiImage: prepared.preview)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .frame(height: 190)
                    .padding(8)
                    .background(Checkerboard().clipShape(RoundedRectangle(cornerRadius: 12)))
                    .overlay { if working { ProgressView() } }
                    .accessibilityLabel(prepared.isCutOut ? "The object cut out of the photo" : "The whole photo")
            } else if working {
                ProgressView("Finding the object…").frame(maxWidth: .infinity).frame(height: 120)
            }
            HStack(spacing: 10) {
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label(source == nil ? "Choose Photo" : "Change Photo", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        showCamera = true
                    } label: {
                        Label("Take Photo", systemImage: "camera").frame(maxWidth: .infinity)
                    }
                }
            }
            .buttonStyle(.bordered)
        }
        .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
    }

    private func field(_ title: String, _ value: Binding<String>, _ which: Field) -> some View {
        HStack {
            Text(title)
            TextField("0", text: value)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .focused($focus, equals: which)
            Text(LengthFormat.inputUnit(imperial: imperial)).foregroundStyle(.secondary)
        }
    }

    /// Identifies one preparation job: a given photo with a given cut-out choice.
    private struct PrepareKey: Equatable {
        var image: UIImage?
        var cutOut: Bool
        static func == (a: PrepareKey, b: PrepareKey) -> Bool { a.image === b.image && a.cutOut == b.cutOut }
    }

    private func prepare() async {
        guard let source else { return }
        working = true
        let wantsCutOut = cutOut
        let result = await Task.detached(priority: .userInitiated) {
            PhotoItemBuilder.prepare(source, cutOut: wantsCutOut)
        }.value
        guard !Task.isCancelled else { return }
        working = false
        prepared = result
        if result == nil { failed = true }
        matchProportions(from: width.isEmpty && !height.isEmpty ? .height : .width)
    }

    /// Sends the cut-out to Claude and fills the fields with what such an object usually
    /// measures. The fields stay editable: this is an estimate, not a measurement.
    private func estimate() {
        guard let prepared, let client = claude.client(), let jpeg = ItemSizeAdvisor.jpeg(of: prepared.preview) else { return }
        estimating = true
        estimateNote = nil
        focus = nil
        Task {
            do {
                let suggestion = try await ItemSizeAdvisor(client: client).suggest(jpeg: jpeg)
                name = suggestion.name
                height = LengthFormat.inputText(suggestion.height, imperial: imperial)
                depth = LengthFormat.inputText(suggestion.depth, imperial: imperial)
                if keepProportions, prepared.aspect > 0 {
                    // The photo fixes the shape of the front, so only the height is taken from the estimate.
                    width = LengthFormat.inputText(ItemProportions.width(forHeight: suggestion.height, aspect: prepared.aspect), imperial: imperial)
                } else {
                    width = LengthFormat.inputText(suggestion.width, imperial: imperial)
                }
                estimateNote = "Claude's estimate, not a measurement. \(suggestion.basis) Check it against the real object."
                estimateFailed = false
            } catch {
                estimateNote = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                estimateFailed = true
            }
            estimating = false
        }
    }

    /// Fills in the other side of the front so the item keeps the photo's shape.
    private func matchProportions(from edited: Field) {
        guard keepProportions, let aspect = prepared?.aspect, aspect > 0 else { return }
        if edited == .width, let w = LengthFormat.metres(fromInput: width, imperial: imperial) {
            height = LengthFormat.inputText(ItemProportions.height(forWidth: w, aspect: aspect), imperial: imperial)
        } else if edited == .height, let h = LengthFormat.metres(fromInput: height, imperial: imperial) {
            width = LengthFormat.inputText(ItemProportions.width(forHeight: h, aspect: aspect), imperial: imperial)
        }
    }
}

/// Keeps a photo item's front in the same proportions as the object in the photo.
enum ItemProportions {
    static func height(forWidth width: Float, aspect: Float) -> Float { width / aspect }
    static func width(forHeight height: Float, aspect: Float) -> Float { height * aspect }
}

/// The grey squares that conventionally mean "transparent here".
private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let side: CGFloat = 12
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.22)))
            for row in 0...Int(size.height / side) {
                for column in 0...Int(size.width / side) where (row + column) % 2 == 0 {
                    context.fill(Path(CGRect(x: CGFloat(column) * side, y: CGFloat(row) * side, width: side, height: side)),
                                 with: .color(Color(white: 0.3)))
                }
            }
        }
    }
}

/// The system camera, for taking the photo on the spot.
private struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
