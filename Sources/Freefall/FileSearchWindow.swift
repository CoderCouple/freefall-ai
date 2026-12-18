import AppKit
import FreefallCore
import PDFKit
import SwiftUI

/// Search your files by what's in them, with a preview that opens at the matching page.
enum FileSearchWindow {
    @MainActor private static var window: NSWindow?
    @MainActor private static let model = FileSearchModel()

    @MainActor static func show(query: String? = nil) {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "Search Files"
            w.titlebarAppearsTransparent = true
            w.backgroundColor = Brand.obsidian
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: FileSearchView(model: model))
            window = w
        }
        if let query { model.query = query }
        window?.showInFront()
    }

    /// Opens a hit at its spot: code at the line in VS Code when it's installed, anything else in its app.
    @MainActor static func open(_ h: FileIndex.Hit) {
        if let line = h.line, let code = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode"),
           let u = URL(string: "vscode://file\(h.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? h.path):\(line)") {
            _ = code
            NSWorkspace.shared.open(u)
            return
        }
        NSWorkspace.shared.open(h.url)
    }
}

@MainActor
final class FileSearchModel: ObservableObject {
    @Published var query = "" { didSet { schedule() } }
    @Published var hits: [FileIndex.Hit] = []
    @Published var selected: FileIndex.Hit.ID?
    @Published var status = FileIndex.shared.status
    @Published var searching = false
    private var pending: Task<Void, Never>?

    init() {
        FileIndex.shared.onStatus = { [weak self] s in self?.status = s }
    }

    var current: FileIndex.Hit? { hits.first { $0.id == selected } ?? hits.first }

    /// Searches a moment after typing stops; the search itself runs off the main thread.
    private func schedule() {
        pending?.cancel()
        let q = query
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self?.searching = true
            let hits = await Task.detached(priority: .userInitiated) { FileIndex.shared.search(q, limit: 30) }.value
            guard !Task.isCancelled, let self else { return }
            self.hits = hits
            self.selected = hits.first?.id
            self.searching = false
        }
    }
}

struct FileSearchView: View {
    @ObservedObject var model: FileSearchModel
    private let muted = Color(NSColor(hex: 0x9CA3AF))
    private let card = Color(NSColor(hex: 0x13151A))

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundColor(muted)
                TextField("Describe the file: “lease renewal PDF”, “screenshot with the 404 error”, “INV-20931”", text: $model.query)
                    .textFieldStyle(.plain).font(.system(size: 14)).foregroundColor(Color(Brand.frost))
                if model.searching { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12).frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 10).fill(card).overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(NSColor(hex: 0x30343E)))))
            .padding(.top, 30)

            HStack(spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.hits) { h in
                            Button { model.selected = h.id } label: { row(h) }.buttonStyle(.plain)
                                .simultaneousGesture(TapGesture(count: 2).onEnded { FileSearchWindow.open(h) })
                        }
                        if model.hits.isEmpty {
                            Text(model.query.isEmpty ? "Search by what's inside: words on a PDF page, text in a screenshot, a line of code."
                                 : model.searching ? "" : "Nothing matches.")
                                .font(.system(size: 12)).foregroundColor(Color(Brand.slate)).padding(8)
                        }
                    }
                }
                .frame(width: 340)
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: 10).fill(card))
            }

            HStack(spacing: 10) {
                Text(statusLine).font(.system(size: 11)).foregroundColor(Color(Brand.slate))
                Spacer()
                Button("Rebuild index") { FileIndex.shared.rebuild() }.font(.system(size: 11))
            }
            .padding(.bottom, 12)
        }
        .padding(.horizontal, 18)
        .frame(minWidth: 760, minHeight: 460)
        .background(Color(Brand.obsidian))
        .preferredColorScheme(.dark)
    }

    private var statusLine: String {
        let s = model.status
        let where_ = FileIndex.roots.map(\.lastPathComponent).joined(separator: ", ")
        let base = "\(s.files) files in \(where_) · \(s.embedder.isEmpty ? "starting" : s.embedder) · on this Mac only"
        return s.indexing ? "Indexing \(s.current)… · " + base : base
    }

    private func row(_ h: FileIndex.Hit) -> some View {
        let on = model.current?.id == h.id
        return HStack(alignment: .top, spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: h.path)).resizable().frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(h.name).font(.system(size: 13, weight: .medium)).foregroundColor(Color(Brand.frost)).lineLimit(1)
                    if !h.loc.isEmpty { Text(h.loc).font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(muted) }
                }
                Text(h.snippet).font(.system(size: 11)).foregroundColor(muted).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.white.opacity(0.08) : .clear))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var preview: some View {
        if let h = model.current {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(h.name).font(.system(size: 13, weight: .semibold)).foregroundColor(Color(Brand.frost)).lineLimit(1)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([h.url]) }
                    Button("Open") { FileSearchWindow.open(h) }.keyboardShortcut(.defaultAction)
                }
                .font(.system(size: 12))
                Group {
                    if h.url.pathExtension.lowercased() == "pdf" {
                        PDFPreview(url: h.url, page: h.page ?? 1, highlight: model.query)
                    } else if let img = NSImage(contentsOf: h.url), FileIndex.isImage(h.url) {
                        Image(nsImage: img).resizable().scaledToFit()
                    } else {
                        ScrollView { Text(h.snippet).font(.system(size: 12, design: .monospaced)).foregroundColor(Color(Brand.frost)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text(h.path).font(.system(size: 10)).foregroundColor(Color(Brand.slate)).lineLimit(1).truncationMode(.middle)
            }
            .padding(12)
        } else {
            Text("No file selected").font(.system(size: 12)).foregroundColor(Color(Brand.slate))
        }
    }
}

/// A PDF opened at the matching page, with the words highlighted.
struct PDFPreview: NSViewRepresentable {
    let url: URL
    let page: Int
    let highlight: String

    func makeNSView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.backgroundColor = .clear
        return v
    }

    func updateNSView(_ v: PDFView, context: Context) {
        if v.document?.documentURL != url { v.document = PDFDocument(url: url) }
        guard let doc = v.document, let p = doc.page(at: max(0, min(page - 1, doc.pageCount - 1))) else { return }
        v.go(to: p)
        let words = TranscriptStore.terms(highlight)
        v.highlightedSelections = words.flatMap { w in doc.findString(w, withOptions: .caseInsensitive).filter { $0.pages.contains(p) } }
            .prefix(40).map { $0.color = NSColor.systemYellow.withAlphaComponent(0.5); return $0 }
    }
}
