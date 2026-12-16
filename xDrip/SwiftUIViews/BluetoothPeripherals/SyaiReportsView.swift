import Foundation
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

enum SyaiReports {
    enum Failure: Error {
        case account, request, unavailable

        var message: LocalizedStringKey {
            switch self {
            case .account: return "SyaiReportsAccount"
            case .request: return "SyaiReportsError"
            case .unavailable: return "SyaiReportsUnavailable"
            }
        }
    }

    enum Request {
        case list(Int)
        case token(Int)

        func call(account: String) -> (path: String, body: [String: Any]) {
            switch self {
            case .list(let page):
                return ("glucose/token/report/queryReportList",
                        ["pageNumber": page, "pageSize": 10, "userId": account])
            case .token(let device):
                return ("glucose/report/getUrlTokenObj", ["deviceId": device])
            }
        }
    }

    struct Item: Decodable {
        let deviceId: Int
        let serialNo: String?
        let reportTime: Int64?
        let bindTime: Int64?
        let realUnbindTime: Int64?
        let unBindTime: Int64?
        let url: String?

        static func date(_ timestamp: Int64?) -> Date? {
            guard let timestamp, timestamp > 0 else { return nil }
            return Date(timeIntervalSince1970: Double(timestamp) / (timestamp > 10_000_000_000 ? 1000 : 1))
        }

        var period: String? {
            let style = Date.FormatStyle(date: .abbreviated, time: .omitted)
            if let start = Self.date(bindTime), let end = Self.date(realUnbindTime) ?? Self.date(unBindTime), end >= start {
                return start.formatted(style) + " – " + end.formatted(style)
            }
            return Self.date(reportTime)?.formatted(style)
        }
    }

    struct Page: Decodable {
        let totalPage: Int
        let items: [Item]

        static func parse(_ data: Any) throws -> Page {
            guard JSONSerialization.isValidJSONObject(data) else { throw Failure.request }
            return try JSONDecoder().decode(Page.self, from: JSONSerialization.data(withJSONObject: data))
        }
    }

    static func pdfURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), url.scheme?.lowercased() == "https",
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    // Signed URLs expire. Never send Syai API headers to the file host.
    static func download(_ item: Item, account: String) async throws -> Data {
        guard OttaiSyaiClient.userId == account else { throw Failure.account }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        func fetch(_ url: URL) async throws -> Data? {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url?.scheme == "https", data.starts(with: "%PDF-".utf8) else { return nil }
            return data
        }
        if let direct = pdfURL(item.url), let data = try await fetch(direct) { return data }
        try Task.checkCancellation()
        guard item.deviceId > 0 else { throw Failure.unavailable }
        let result = try OttaiSyaiClient.reportRequest(.token(item.deviceId), account: account)
        guard let fields = result as? [String: Any], let url = pdfURL(fields["url"] as? String),
              let data = try await fetch(url) else { throw Failure.unavailable }
        return data
    }
}

struct SyaiReportsView: View {
    let account: String
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SyaiReports.Item] = []
    @State private var nextPage: Int? = 1
    @State private var busy = false
    @State private var failure: SyaiReports.Failure?
    @State private var preview: ReportPDF?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            List {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    Button { open(item) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.richtext").font(.title2)
                            VStack(alignment: .leading) {
                                Text(item.period ?? "PDF").foregroundStyle(.primary)
                                if let serial = item.serialNo, !serial.isEmpty {
                                    Text(serial).font(.caption).foregroundStyle(.secondary)
                                }
                            }.privacySensitive()
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                    }
                }
                if let failure {
                    Text(failure.message)
                } else if items.isEmpty && !busy {
                    Text("SyaiReportsEmpty").foregroundStyle(.secondary)
                }
                if let nextPage, !items.isEmpty {
                    Button("SyaiReportsMore") { load(nextPage) }
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView().padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
            .navigationTitle("SyaiReportsTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(Texts_Common.dismiss) { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { load(1) } label: { Label("SyaiReportsRefresh", systemImage: "arrow.clockwise") }
                        .disabled(busy)
                }
            }
            .sheet(item: $preview) { report in
                NavigationStack {
                    SyaiPDFView(document: report.document)
                        .privacySensitive()
                        .navigationTitle("SyaiReportsTitle")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button(Texts_Common.dismiss) { preview = nil } }
                            ToolbarItem(placement: .primaryAction) {
                                ShareLink(item: report, preview: SharePreview(Text("SyaiReportsTitle"))) {
                                    Image(systemName: "square.and.arrow.up").accessibilityLabel(Texts_Common.reportShareAccessibility)
                                }
                            }
                        }
                }
            }
        }
        .onAppear { if operation == nil { load(1) } }
        .onDisappear { operation?.cancel() }
    }

    private func load(_ page: Int) {
        let owner = account
        perform {
            let result = try await Task.detached(priority: .userInitiated) {
                try SyaiReports.Page.parse(OttaiSyaiClient.reportRequest(.list(page), account: owner))
            }.value
            try Task.checkCancellation()
            guard owner == OttaiSyaiClient.userId else { throw SyaiReports.Failure.account }
            if page == 1 { items = [] }
            items.append(contentsOf: result.items)
            nextPage = page < result.totalPage && !result.items.isEmpty ? page + 1 : nil
        }
    }

    private func open(_ item: SyaiReports.Item) {
        perform {
            let data = try await SyaiReports.download(item, account: account)
            try Task.checkCancellation()
            guard account == OttaiSyaiClient.userId else { throw SyaiReports.Failure.account }
            guard let document = PDFDocument(data: data), document.pageCount > 0 else {
                throw SyaiReports.Failure.unavailable
            }
            preview = ReportPDF(data: data, document: document)
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        failure = nil
        operation = Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch { if !Task.isCancelled { failure = error as? SyaiReports.Failure ?? .request } }
        }
    }
}

private struct ReportPDF: Identifiable, Transferable {
    let id = UUID()
    let data: Data
    let document: PDFDocument

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { $0.data }
            .suggestedFileName("Syai.pdf")
    }
}

private struct SyaiPDFView: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}
