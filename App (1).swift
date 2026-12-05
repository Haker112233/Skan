import SwiftUI
import UIKit
import AVFoundation
import Vision
import PDFKit
import PhotosUI
import QuickLook
import CoreImage
import CoreImage.CIFilterBuiltins

@main
struct ScannerApp: App {
    var body: some Scene { WindowGroup { HomeView().preferredColorScheme(.dark).tint(.mint) } }
}

let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
let ciContext = CIContext()
let fullQuad = [CGPoint(x: 0.03, y: 0.03), CGPoint(x: 0.97, y: 0.03), CGPoint(x: 0.97, y: 0.97), CGPoint(x: 0.03, y: 0.97)]

// Углы: верх-лево, верх-право, низ-право, низ-лево; (0,0) сверху слева
func corners(_ r: VNRectangleObservation) -> [CGPoint] {
    [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft].map { CGPoint(x: $0.x, y: 1 - $0.y) }
}

func upright(_ img: UIImage) -> UIImage {
    let k = min(1, 3000 / max(img.size.width, img.size.height))
    let size = CGSize(width: img.size.width * k, height: img.size.height * k)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
}

struct Page {
    var image: UIImage
    var quad: [CGPoint]
    var turns = 0
    var enhance = true

    init(_ source: UIImage) {
        image = upright(source)
        let request = VNDetectDocumentSegmentationRequest()
        if let cg = image.cgImage { try? VNImageRequestHandler(cgImage: cg).perform([request]) }
        if let r = request.results?.first, r.confidence > 0.5 { quad = corners(r) } else { quad = fullQuad }
    }

    func render() -> UIImage {
        guard let cg = image.cgImage else { return image }
        let input = CIImage(cgImage: cg)
        let w = input.extent.width, h = input.extent.height
        let p = quad.map { CGPoint(x: $0.x * w, y: (1 - $0.y) * h) }
        let fix = CIFilter.perspectiveCorrection()
        fix.inputImage = input
        fix.topLeft = p[0]
        fix.topRight = p[1]
        fix.bottomRight = p[2]
        fix.bottomLeft = p[3]
        var out = fix.outputImage ?? input
        if enhance {
            let f = CIFilter.documentEnhancer()
            f.inputImage = out
            f.amount = 1
            out = f.outputImage ?? out
        }
        let sides: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        out = out.oriented(sides[turns % 4])
        guard let result = ciContext.createCGImage(out, from: out.extent) else { return image }
        return UIImage(cgImage: result)
    }
}

final class CameraModel: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
    @Published var quad: [CGPoint]?
    @Published var denied = false
    @Published var auto = true
    @Published var torch = false
    var onPhoto: ((UIImage) -> Void)?
    let session = AVCaptureSession()
    private let photo = AVCapturePhotoOutput()
    private let video = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "camera")
    private var configured = false
    private var last: [CGPoint] = []
    private var stable = 0
    private var busy = false
    private var readyAt = Date()

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async { self.denied = !ok }
            if ok {
                self.queue.async {
                    self.configure()
                    self.stable = 0
                    self.busy = false
                    self.readyAt = Date().addingTimeInterval(1.5)
                    if !self.session.isRunning { self.session.startRunning() }
                }
            }
        }
    }

    func stop() {
        torch = false
        queue.async { self.session.stopRunning() }
    }

    private func configure() {
        if configured { return }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return }
        session.beginConfiguration()
        session.sessionPreset = .photo
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(photo) { session.addOutput(photo) }
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(video) { session.addOutput(video) }
        for c in [photo.connection(with: .video), video.connection(with: .video)] {
            if let c, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        }
        session.commitConfiguration()
        configured = true
    }

    func toggleTorch() {
        guard let d = AVCaptureDevice.default(for: .video), d.hasTorch, (try? d.lockForConfiguration()) != nil else { return }
        torch.toggle()
        d.torchMode = torch ? .on : .off
        d.unlockForConfiguration()
    }

    func shoot() { queue.async { self.capture() } }

    private func capture() {
        if busy || !session.isRunning { return }
        busy = true
        photo.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let request = VNDetectDocumentSegmentationRequest()
        try? VNImageRequestHandler(cvPixelBuffer: buffer).perform([request])
        var found: [CGPoint]?
        if let r = request.results?.first, r.confidence > 0.8 { found = corners(r) }
        if let found, last.count == 4, zip(found, last).allSatisfy({ hypot($0.x - $1.x, $0.y - $1.y) < 0.02 }) {
            stable += 1
        } else {
            stable = 0
        }
        last = found ?? []
        DispatchQueue.main.async {
            self.quad = found
            if self.auto && self.stable > 15 && Date() > self.readyAt { self.shoot() }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = photo.fileDataRepresentation().flatMap { UIImage(data: $0) }
        queue.async {
            if image == nil { self.busy = false }
        }
        if let image { DispatchQueue.main.async { self.onPhoto?(image) } }
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
}

struct Preview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        if let layer = v.layer as? AVCaptureVideoPreviewLayer {
            layer.session = session
            layer.videoGravity = .resizeAspect
        }
        return v
    }
    func updateUIView(_ v: PreviewView, context: Context) {}
}

struct Quad: Shape {
    let points: [CGPoint]
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addLines(points.map { CGPoint(x: $0.x * rect.width, y: $0.y * rect.height) })
        p.closeSubpath()
        return p
    }
}

struct ScanFlow: View {
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraModel()
    @State private var pages: [UIImage] = []
    @State private var current: Page?
    @State private var picked: PhotosPickerItem?
    @State private var failed = false
    @State private var confirmExit = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let page = current {
                Editor(page: Binding(get: { current ?? page }, set: { current = $0 }),
                       count: pages.count + 1,
                       retake: { current = nil; camera.start() },
                       next: { keep(); camera.start() },
                       save: { keep(); savePDF() },
                       close: { confirmExit = true })
            } else {
                cameraScreen
            }
        }
        .onAppear {
            camera.onPhoto = { image in
                camera.stop()
                current = Page(image)
            }
            camera.start()
        }
        .onDisappear { camera.stop() }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            Task { @MainActor in
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    camera.stop()
                    current = Page(image)
                }
                picked = nil
            }
        }
        .alert("Не получилось сохранить PDF", isPresented: $failed) {}
        .confirmationDialog("Выйти без сохранения?", isPresented: $confirmExit, titleVisibility: .visible) {
            Button("Выйти", role: .destructive) { dismiss() }
        }
    }

    var cameraScreen: some View {
        VStack {
            HStack {
                Button { if pages.isEmpty { dismiss() } else { confirmExit = true } } label: { Image(systemName: "xmark") }
                Spacer()
                Button(camera.auto ? "Авто" : "Вручную") { camera.auto.toggle() }
                Spacer()
                Button { camera.toggleTorch() } label: { Image(systemName: camera.torch ? "bolt.fill" : "bolt.slash") }
            }
            .font(.title3)
            .padding()
            Spacer()
            Preview(session: camera.session)
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .overlay {
                    if let q = camera.quad {
                        Quad(points: q).fill(Color.mint.opacity(0.2))
                        Quad(points: q).stroke(Color.mint, lineWidth: 3)
                    }
                }
            if camera.denied { Text("Разреши камеру в Настройках айфона") }
            Spacer()
            HStack {
                PhotosPicker(selection: $picked, matching: .images) { Image(systemName: "photo").font(.title) }
                Spacer()
                Button { camera.shoot() } label: {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 72, height: 72)
                }
                Spacer()
                if pages.isEmpty {
                    Color.clear.frame(width: 60, height: 44)
                } else {
                    Button("PDF (\(pages.count))") { savePDF() }.frame(width: 60)
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom)
        }
    }

    func keep() {
        if let page = current { pages.append(page.render()) }
        current = nil
    }

    func savePDF() {
        let pdf = PDFDocument()
        for image in pages {
            if let data = image.jpegData(compressionQuality: 0.85), let small = UIImage(data: data), let p = PDFPage(image: small) {
                pdf.insert(p, at: pdf.pageCount)
            }
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        if pdf.pageCount > 0 && pdf.write(to: docs.appendingPathComponent("Скан \(f.string(from: Date())).pdf")) {
            saved()
            dismiss()
        } else {
            failed = true
        }
    }
}

struct Editor: View {
    @Binding var page: Page
    let count: Int
    let retake: () -> Void
    let next: () -> Void
    let save: () -> Void
    let close: () -> Void
    @State private var cropping = true
    @State private var result: UIImage?

    var body: some View {
        VStack {
            HStack {
                Button(action: close) { Image(systemName: "house") }
                Spacer()
                Text("Страница \(count)")
                Spacer()
                Button(page.enhance ? "Документ" : "Оригинал") {
                    page.enhance.toggle()
                    refresh()
                }
            }
            .padding()
            Spacer()
            if cropping {
                Image(uiImage: page.image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay { handles }
                    .padding(20)
            } else if let result {
                Image(uiImage: result).resizable().aspectRatio(contentMode: .fit).padding(20)
            }
            Spacer()
            HStack {
                tool("Переснять", "camera", retake)
                tool(cropping ? "Готово" : "Обрезать", cropping ? "checkmark" : "crop") {
                    cropping.toggle()
                    refresh()
                }
                tool("Повернуть", "rotate.right") {
                    page.turns += 1
                    cropping = false
                    refresh()
                }
            }
            HStack {
                Button("Продолжить", action: next).buttonStyle(.bordered)
                Spacer()
                Button("Сохранить PDF", action: save).buttonStyle(.borderedProminent).foregroundStyle(.black)
            }
            .controlSize(.large)
            .padding()
        }
    }

    var handles: some View {
        GeometryReader { geo in
            ZStack {
                Quad(points: page.quad).stroke(Color.mint, lineWidth: 2)
                ForEach(0..<4, id: \.self) { i in
                    Circle()
                        .fill(Color.mint.opacity(0.6))
                        .frame(width: 34, height: 34)
                        .position(x: page.quad[i].x * geo.size.width, y: page.quad[i].y * geo.size.height)
                        .gesture(DragGesture(coordinateSpace: .named("crop")).onChanged { v in
                            page.quad[i] = CGPoint(x: min(1, max(0, v.location.x / geo.size.width)),
                                                   y: min(1, max(0, v.location.y / geo.size.height)))
                        })
                }
            }
            .coordinateSpace(name: "crop")
        }
    }

    func tool(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title2)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
        }
    }

    func refresh() {
        if !cropping { result = page.render() }
    }
}

struct HomeView: View {
    @State private var files: [URL] = []
    @State private var scanning = false
    @State private var preview: URL?
    @State private var renaming: URL?
    @State private var name = ""
    @State private var query = ""

    var shown: [URL] { files.filter { query.isEmpty || $0.lastPathComponent.localizedCaseInsensitiveContains(query) } }

    var body: some View {
        NavigationStack {
            List {
                ForEach(shown, id: \.self) { url in row(url) }
            }
            .navigationTitle("Мой сканер")
            .searchable(text: $query, prompt: "Поиск по названию")
            .safeAreaInset(edge: .bottom) {
                Button { scanning = true } label: {
                    Image(systemName: "camera.fill").font(.title).foregroundStyle(.black)
                        .frame(width: 72, height: 72).background(Circle().fill(.mint))
                }
                .padding(.bottom, 8)
            }
            .quickLookPreview($preview)
            .fullScreenCover(isPresented: $scanning) { ScanFlow(saved: reload) }
            .alert("Переименовать", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Название", text: $name)
                Button("Сохранить") { rename() }
                Button("Отмена", role: .cancel) {}
            }
            .onAppear(perform: reload)
        }
    }

    func row(_ url: URL) -> some View {
        HStack(spacing: 12) {
            if let thumb = PDFDocument(url: url)?.page(at: 0)?.thumbnail(of: CGSize(width: 120, height: 160), for: .mediaBox) {
                Image(uiImage: thumb).resizable().aspectRatio(contentMode: .fit).frame(width: 60, height: 80)
            }
            Button(url.deletingPathExtension().lastPathComponent) { preview = url }
                .buttonStyle(.borderless)
                .foregroundStyle(.white)
            Spacer()
            Menu {
                ShareLink(item: url) { Label("Поделиться", systemImage: "square.and.arrow.up") }
                Button {
                    name = url.deletingPathExtension().lastPathComponent
                    renaming = url
                } label: { Label("Переименовать", systemImage: "pencil") }
                Button(role: .destructive) {
                    try? FileManager.default.removeItem(at: url)
                    reload()
                } label: { Label("Удалить", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
        }
    }

    func rename() {
        let clean = name.replacingOccurrences(of: "/", with: "-")
        if let url = renaming, !clean.isEmpty {
            try? FileManager.default.moveItem(at: url, to: docs.appendingPathComponent(clean + ".pdf"))
        }
        reload()
    }

    func reload() {
        let all = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        files = all.filter { $0.pathExtension == "pdf" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}
