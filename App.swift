import SwiftUI
import VisionKit
import PDFKit
import QuickLook

@main
struct ScannerApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

struct ContentView: View {
    @State private var files: [URL] = []
    @State private var scanning = false
    @State private var preview: URL?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(files, id: \.self) { url in
                    HStack {
                        Button(url.deletingPathExtension().lastPathComponent) { preview = url }
                            .buttonStyle(.borderless)
                        Spacer()
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                            .buttonStyle(.borderless)
                    }
                }
                .onDelete { set in
                    set.forEach { try? FileManager.default.removeItem(at: files[$0]) }
                    reload()
                }
            }
            .navigationTitle("Мой сканер")
            .toolbar {
                Button { scanning = true } label: { Label("Скан", systemImage: "doc.viewfinder") }
                    .disabled(!VNDocumentCameraViewController.isSupported)
            }
            .quickLookPreview($preview)
            .fullScreenCover(isPresented: $scanning) {
                Camera { result in
                    scanning = false
                    switch result {
                    case .success(let scan): if let scan { save(scan) }
                    case .failure(let e): error = e.localizedDescription
                    }
                }
                .ignoresSafeArea()
            }
            .alert("Ошибка", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            } message: { Text(error ?? "") }
            .onAppear(perform: reload)
        }
    }

    func reload() {
        let all = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        files = all.filter { $0.pathExtension == "pdf" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func save(_ scan: VNDocumentCameraScan) {
        let pdf = PDFDocument()
        for i in 0..<scan.pageCount {
            if let page = PDFPage(image: scan.imageOfPage(at: i)) { pdf.insert(page, at: pdf.pageCount) }
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        if !pdf.write(to: docs.appendingPathComponent("Скан \(f.string(from: Date())).pdf")) {
            error = "Не получилось сохранить PDF"
        }
        reload()
    }
}

struct Camera: UIViewControllerRepresentable {
    let done: (Result<VNDocumentCameraScan?, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }
    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let c = VNDocumentCameraViewController()
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let done: (Result<VNDocumentCameraScan?, Error>) -> Void
        init(done: @escaping (Result<VNDocumentCameraScan?, Error>) -> Void) { self.done = done }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) { done(.success(scan)) }
        func documentCameraViewControllerDidCancel(_ c: VNDocumentCameraViewController) { done(.success(nil)) }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFailWithError error: Error) { done(.failure(error)) }
    }
}
