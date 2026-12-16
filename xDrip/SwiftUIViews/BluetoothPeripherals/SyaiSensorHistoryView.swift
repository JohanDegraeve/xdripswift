import Foundation
import SwiftUI

enum SyaiSensorHistory {
    static let pageSize = 50
    enum Failure: Error { case account, request }

    struct Page: Decodable {
        let items: [Sensor]
        let totalPage: Int?
        let totalCount: Int?

        static func parse(_ data: Any) throws -> Page {
            guard JSONSerialization.isValidJSONObject(data) else { throw Failure.request }
            return try JSONDecoder().decode(Page.self, from: JSONSerialization.data(withJSONObject: data))
        }

        func hasMore(after page: Int, loaded: Int) -> Bool {
            guard !items.isEmpty else { return false }
            if let totalPage { return page < totalPage }
            if let totalCount { return loaded < totalCount }
            return items.count == pageSize
        }
    }

    struct Sensor: Decodable, Hashable {
        let deviceId: Int?
        let serialNo: String?
        let deviceType: String?
        let nbatchNo: String?
        let ncBatchNo: String?
        let sdBatchNo: String?
        let udi: String?
        let mac: String?
        let bindTime: Int64?
        let unbindTime: Int64?

        static func current(id: String, deviceId: Int, start: Int64) -> Sensor {
            Sensor(deviceId: deviceId > 0 ? deviceId : nil, serialNo: id, deviceType: nil,
                   nbatchNo: nil, ncBatchNo: nil, sdBatchNo: nil, udi: nil, mac: id,
                   bindTime: start > 0 ? start : nil, unbindTime: nil)
        }

        func represents(_ current: Sensor) -> Bool {
            if let deviceId, deviceId > 0, let currentID = current.deviceId, currentID > 0 {
                return deviceId == currentID
            }
            return [mac, serialNo].contains {
                OttaiConstants.matchesCanonicalOrKnownNativeAlias($0, current.cloudID)
            }
        }

        var cloudID: String {
            let id = OttaiConstants.canonicalSensorId(mac)
            return id.isEmpty ? OttaiConstants.canonicalSensorId(serialNo) : id
        }

        // Preserve the original precision and positions, even if a field is invalid.
        static func coefficients(_ raw: String) -> [String] {
            let values = raw.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard values.contains(where: { Double($0)?.isFinite == true }) else { return [] }
            return values.map { Double($0)?.isFinite == true ? $0 : "—" }
        }

        func matches(_ id: Int) -> Bool {
            guard let deviceId, deviceId > 0, id > 0 else { return true }
            return deviceId == id
        }

        private static func date(_ value: Int64?) -> Date? {
            guard let value, value > 0 else { return nil }
            return Date(timeIntervalSince1970: Double(value) / (value > 10_000_000_000 ? 1000 : 1))
        }

        var start: Date? { Self.date(bindTime) }
        var end: Date? { Self.date(unbindTime) }
        var duration: TimeInterval? {
            guard let start, let end, end >= start else { return nil }
            return end.timeIntervalSince(start)
        }

        var batches: String {
            var values: [String] = []
            for value in [nbatchNo, ncBatchNo, sdBatchNo].compactMap({ $0 }) where !value.isEmpty && !values.contains(value) {
                values.append(value)
            }
            return values.joined(separator: ", ")
        }
    }
}

struct SyaiSensorHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    let account: String
    let current: SyaiSensorHistory.Sensor?

    private var previous: [SyaiSensorHistory.Sensor] {
        guard let current else { return sensors }
        return sensors.filter { !$0.represents(current) }
    }

    @State private var sensors: [SyaiSensorHistory.Sensor] = []
    @State private var nextPage: Int?
    @State private var loading = true
    @State private var failure: LocalizedStringKey?
    @State private var request = Request(page: 1)

    private struct Request: Equatable {
        let page: Int
        let id = UUID()
    }

    var body: some View {
        NavigationStack {
            List {
                if let current {
                    Section("SyaiHistoryCurrent") {
                        Text(current.cloudID).font(.headline).textSelection(.enabled)
                        if let start = current.start {
                            LabeledContent("SyaiHistoryStart", value: start.formatted(date: .abbreviated, time: .shortened))
                        }
                        if let details = sensors.first(where: { $0.represents(current) }) {
                            field("SyaiHistoryModel", details.deviceType)
                            field("SyaiHistoryBatch", details.batches)
                            field("UDI", details.udi)
                        }
                        SyaiCoefficientsView(sensor: current, account: account)
                            .id(current.cloudID)
                    }.privacySensitive()
                }
                Section("SyaiHistoryPrevious") {
                    ForEach(previous, id: \.self) { sensor in
                        DisclosureGroup {
                            if let duration = sensor.duration {
                                LabeledContent("SyaiHistoryDuration", value: Duration.seconds(duration)
                                    .formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated)))
                            }
                            field("SyaiHistoryModel", sensor.deviceType)
                            field("SyaiHistoryBatch", sensor.batches)
                            field("UDI", sensor.udi)
                            field("MAC", sensor.mac)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text([sensor.serialNo, sensor.deviceType].compactMap { $0 }.first { !$0.isEmpty }
                                     ?? sensor.deviceId.map { "#\($0)" } ?? "Syai").font(.headline)
                                if let start = sensor.start {
                                    LabeledContent("SyaiHistoryStart", value: start.formatted(date: .abbreviated, time: .shortened))
                                }
                                LabeledContent("SyaiHistoryEnd", value: sensor.end?.formatted(date: .abbreviated, time: .shortened) ?? "—")
                            }.font(.subheadline)
                        }.privacySensitive()
                    }
                    if !loading && failure == nil && previous.isEmpty && nextPage == nil {
                        Text("SyaiHistoryEmpty").foregroundStyle(.secondary)
                    }
                }
                if loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    if let failure { Text(failure) }
                    if let nextPage {
                        Button("SyaiReportsMore") { request = Request(page: nextPage) }
                    }
                }
            }
            .navigationTitle("SyaiHistoryTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(Texts_Common.dismiss) { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { request = Request(page: 1) } label: {
                        Label("SyaiReportsRefresh", systemImage: "arrow.clockwise")
                    }.disabled(loading)
                }
            }
            .task(id: request) { await load(request.page) }
        }
    }

    @ViewBuilder private func field(_ title: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            LabeledContent(title, value: value).textSelection(.enabled)
        }
    }

    @MainActor private func load(_ page: Int) async {
        loading = true
        failure = nil
        let owner = account
        defer { if !Task.isCancelled { loading = false } }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try OttaiSyaiClient.sensorHistory(page: page, account: owner)
            }.value
            try Task.checkCancellation()
            guard OttaiSyaiClient.userId == owner else { throw SyaiSensorHistory.Failure.account }
            var combined = page == 1 ? [] : sensors
            var seen = Set(combined)
            let additions = result.items.filter { seen.insert($0).inserted }
            combined.append(contentsOf: additions)
            sensors = combined.sorted { ($0.start ?? .distantPast) > ($1.start ?? .distantPast) }
            nextPage = !additions.isEmpty && result.hasMore(after: page, loaded: sensors.count) ? page + 1 : nil
        } catch SyaiSensorHistory.Failure.account {
            sensors = []
            nextPage = nil
            failure = "SyaiReportsAccount"
        } catch {
            if !Task.isCancelled { failure = "SyaiHistoryError" }
        }
    }
}

private struct SyaiCoefficientsView: View {
    let sensor: SyaiSensorHistory.Sensor
    let account: String
    @State private var values: [String] = []
    @State private var loading = false
    @State private var unavailable = false

    var body: some View {
        DisclosureGroup("SyaiHistoryCoefficients") {
            if loading {
                ProgressView()
            } else if values.isEmpty {
                if unavailable || sensor.cloudID.isEmpty {
                    Text("SyaiHistoryNoCoefficients").foregroundStyle(.secondary)
                }
                if !sensor.cloudID.isEmpty {
                    Button("SyaiHistoryLoadCoefficients") {
                        loading = true
                        let item = sensor
                        let owner = account
                        Task { @MainActor in
                            let result = await Task.detached(priority: .userInitiated) {
                                OttaiSyaiClient.historyCoefficients(item, account: owner)
                            }.value
                            loading = false
                            guard owner == OttaiSyaiClient.userId else { return }
                            values = result
                            unavailable = values.isEmpty
                        }
                    }.buttonStyle(.borderless)
                }
            } else {
                ForEach(values.indices, id: \.self) { index in
                    LabeledContent("C\(index)", value: values[index]).monospacedDigit().textSelection(.enabled)
                }
            }
        }
        .onAppear {
            guard !sensor.cloudID.isEmpty, values.isEmpty, account == OttaiSyaiClient.userId else { return }
            let materials = OttaiRegistry.storedCoefficient(sensorId: sensor.cloudID)
            if sensor.matches(materials.deviceId) {
                values = SyaiSensorHistory.Sensor.coefficients(materials.raw)
            }
        }
    }
}
