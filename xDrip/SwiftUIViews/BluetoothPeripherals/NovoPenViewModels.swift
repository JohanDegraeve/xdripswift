//
//  NovoPenViewModels.swift
//  xdrip
//
//  Created by Paul Plant on 5/12/26.
//
//  The scan model is adapted from Bozhidar Ch’s original NovoPen integration.
//

import Combine
import Foundation
import OSLog

@MainActor
final class NovoPenScanModel: ObservableObject {
    enum State: Equatable {
        case idle
        case done(message: String)
    }

    struct Review: Identifiable {
        let read: NovoPenReadResult
        let pen: NovoPenRegistration
        let scannedAt: Date
        let entries: [NovoPenDoseImporter.ReviewEntry]

        var id: String { read.serial }
    }

    @Published var review: Review?
    @Published private(set) var proposal: Review?
    @Published var state: State = .idle
    private(set) var resultTitle = Texts_NovoPen.scanResultTitle

    var resultMessage: String? {
        guard case let .done(message) = state else { return nil }
        return message
    }

    /// Dismissal discards the proposal. Only the explicit confirmation action can save it.
    var isShowingResult: Bool {
        get { if case .done = state { return true } else { return false } }
        set {
            if !newValue {
                proposal = nil
                state = .idle
            }
        }
    }

    private let importer: NovoPenDoseImporter
    private let defaults: UserDefaults
    private let read: (_ isKnown: @escaping (String) -> Bool) async throws -> NovoPenReadResult
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryNovoPen)

    /// A double tap must not start a second read: keep the first scan active.
    @Published private(set) var isScanning = false

    /// `read` gets whether a serial is an added pen, so it can stop before the doses of one that is not.
    /// It throws `CancellationError` for a scan the user backed out of, which ends quietly. Other errors are recorded without a result alert.
    init(importer: NovoPenDoseImporter, defaults: UserDefaults = .standard,
         read: @escaping (_ isKnown: @escaping (String) -> Bool) async throws -> NovoPenReadResult) {
        self.importer = importer
        self.defaults = defaults
        self.read = read
    }

    func scan(serial: String? = nil) async {
        let registeredPens = defaults.registeredNovoPens
        guard !isScanning, !isShowingResult, review == nil, serial.map({ registeredPens[$0] != nil }) ?? !registeredPens.isEmpty else {
            trace("NovoPen: scan skipped (busy or no matching registration)", log: log, category: ConstantsLog.categoryNovoPen, type: .debug)
            return
        }
        trace("NovoPen: treatment scan started (%{public}@)", log: log, category: ConstantsLog.categoryNovoPen, type: .info, serial ?? "Treatments")
        let acceptsPen: (String) -> Bool = { scannedSerial in
            registeredPens[scannedSerial] != nil && (serial == nil || serial == scannedSerial)
        }
        isScanning = true
        defer { isScanning = false }
        resultTitle = Texts_NovoPen.scanResultTitle
        proposal = nil
        state = .idle

        let scannedAt = Date()
        let history = NovoPenScanHistory(defaults: defaults)
        do {
            let result = try await read(acceptsPen)
            guard acceptsPen(result.serial) else {
                if let serial {
                    history.append(.init(serial: serial, scannedAt: scannedAt, status: .failed, diagnostic: .wrongPen))
                }
                let activity: TroubleshootingNovoPenActivity = serial == nil ? .penNotRegistered : .scanFailed(.wrongPen)
                trace("NovoPen: rejected pen %{public}@ (requested %{public}@)", log: log, category: ConstantsLog.categoryNovoPen,
                      type: .info, troubleshooting: .standard(.novoPen(activity)), result.serial, serial ?? "registered pen")
                return
            }
            guard let pen = defaults.registeredNovoPens[result.serial] else {
                trace("NovoPen: pen %{public}@ forgotten during scan", log: log, category: ConstantsLog.categoryNovoPen, type: .info, result.serial)
                return
            }
            prepareImport(for: result, pen: pen, scannedAt: scannedAt)
        } catch is CancellationError {
            trace("NovoPen: treatment scan cancelled", log: log, category: ConstantsLog.categoryNovoPen, type: .info)
            if let serial {
                history.append(.init(serial: serial, scannedAt: scannedAt, status: .cancelled))
            }
        } catch {
            let diagnostic: NovoPenScanDiagnostic
            var apduStatus: UInt16?
            switch error as? NovoPenError {
            case .notAPen: diagnostic = .notAPen
            case .timedOut: diagnostic = .timedOut
            case .nonTypicalSegments: diagnostic = .unsupportedFormat
            case .status(let status):
                diagnostic = .readFailed
                apduStatus = status
            default: diagnostic = .readFailed
            }
            // A scan started in Treatments has no per-pen identity until a serial has been read.
            if let serial {
                history.append(.init(serial: serial, scannedAt: scannedAt, status: .failed,
                                     diagnostic: diagnostic, apduStatus: apduStatus))
            }
            trace("NovoPen: scan failed (%{public}@): %{public}@", log: log, category: ConstantsLog.categoryNovoPen, type: .error,
                  troubleshooting: .standard(.novoPen(.scanFailed(diagnostic))), diagnostic.rawValue, String(describing: error))
        }
    }

    private func prepareImport(for result: NovoPenReadResult, pen: NovoPenRegistration, scannedAt: Date) {
        do {
            // A partial read must be retried before making import decisions.
            let entries = result.completed ? try importer.reviewEntries(for: result, pen: pen) : []
            guard !entries.isEmpty else {
                let oldest = scannedAt.addingTimeInterval(-NovoPenSession.importWindow)
                let outsideWindow = result.doses.filter { $0.date < oldest }.count
                let outcome = NovoPenDoseImporter.Outcome(created: 0, purgeShotsIgnored: 0, outsideImportWindow: outsideWindow)
                recordScan(result, pen: pen, scannedAt: scannedAt, outcome: outcome)
                if result.completed {
                    importer.recordCompletedScan(result)
                    resultTitle = pen.model?.title ?? Texts_NovoPen.scanResultTitle
                    let format = pen.kind == .bolus ? Texts_NovoPen.importedBoluses : Texts_NovoPen.importedBasal
                    var message = String.localizedStringWithFormat(format, 0)
                    if result.skipped > 0 { message += String.localizedStringWithFormat(Texts_NovoPen.skippedEntries, result.skipped) }
                    state = .done(message: message)
                }
                return
            }
            let pending = Review(read: result, pen: pen, scannedAt: scannedAt, entries: entries)
            if pen.importMode == .review || entries.contains(where: \.possibleDuplicate) {
                review = pending
            } else {
                proposal = pending
                resultTitle = pen.model?.title ?? Texts_NovoPen.scanResultTitle
                let doses = entries.filter(\.suggestedImport).count
                let purges = entries.count - doses
                let format = pen.kind == .bolus ? Texts_NovoPen.proposedBoluses : Texts_NovoPen.proposedBasal
                var message = String.localizedStringWithFormat(format, doses)
                if result.skipped > 0 { message += String.localizedStringWithFormat(Texts_NovoPen.skippedEntries, result.skipped) }
                if purges > 0 {
                    message += "\n\n" + String.localizedStringWithFormat(Texts_NovoPen.proposedPurgeShots, purges)
                }
                state = .done(message: message)
            }
        } catch {
            recordImportFailure(result, scannedAt: scannedAt, error: error)
        }
    }

    func reviewProposal() {
        guard let proposal else { return }
        self.proposal = nil
        state = .idle
        review = proposal
    }

    func confirmProposal() {
        guard let proposal else { return }
        self.proposal = nil
        let suggested = Set(proposal.entries.filter(\.suggestedImport).map(\.id))
        state = confirm(proposal, importing: suggested) ? .idle : .done(message: Texts_NovoPen.importFailed)
    }

    func confirmReview(importing selectedIDs: Set<String>) -> Bool {
        guard let review, confirm(review, importing: selectedIDs) else { return false }
        self.review = nil
        return true
    }

    @discardableResult
    private func confirm(_ pending: Review, importing selectedIDs: Set<String>) -> Bool {
        guard defaults.registeredNovoPens[pending.id] == pending.pen else { return false }
        do {
            // Recheck the whole scan before saving. Another scan or Nightscout sync may have added entries
            // while the proposal was open. Match all eligible doses so a known row can't claim a different dose.
            let displayed = Set(pending.entries.map(\.id))
            let remaining = try importer.reviewEntries(for: pending.read, pen: pending.pen)
            let uncertain = Set(pending.entries.filter(\.possibleDuplicate).map(\.id))
            // A new ambiguous match must be reviewed before the scan boundary can advance.
            guard !remaining.contains(where: { $0.possibleDuplicate && !uncertain.contains($0.id) }) else { return false }
            let reviewed = Dictionary(uniqueKeysWithValues: remaining.filter {
                // Skipping a possible duplicate isn't a purge decision.
                displayed.contains($0.id) && (!uncertain.contains($0.id) || selectedIDs.contains($0.id))
            }.map {
                ($0.id, selectedIDs.contains($0.id))
            })
            let outcome = try importer.importDoses(pending.read, kind: pending.pen.kind, insulinName: pending.pen.insulinName,
                                                   purgeLimit: pending.pen.purgeLimit, reviewed: reviewed)
            importer.recordCompletedScan(pending.read)
            recordScan(pending.read, pen: pending.pen, scannedAt: pending.scannedAt, outcome: outcome)
            return true
        } catch {
            recordImportFailure(pending.read, scannedAt: pending.scannedAt, error: error)
            return false
        }
    }

    private func recordScan(_ result: NovoPenReadResult, pen: NovoPenRegistration, scannedAt: Date, outcome: NovoPenDoseImporter.Outcome) {
        let status: NovoPenScanRecord.Status = result.completed ? .completed : .partial
        NovoPenScanHistory(defaults: defaults).append(.init(serial: result.serial, scannedAt: scannedAt, status: status,
                                                           diagnostic: result.diagnostic, transferResponse: result.transferResponse,
                                                           validEntries: result.doses.count, invalidEntries: result.skipped, outcome: outcome))
        trace("NovoPen: %{public}@ %{public}@ (%{public}@) scan %{public}@, valid %{public}d, invalid %{public}d, imported %{public}d, purge shots ignored %{public}d", log: log,
              category: ConstantsLog.categoryNovoPen, type: .info,
              troubleshooting: .standard(.novoPen(.scan(model: pen.model, kind: pen.kind, completed: result.completed,
                                                        imported: outcome.created, purgeShots: outcome.purgeShotsIgnored))),
              pen.model?.title ?? "NovoPen", result.serial, pen.kind.rawValue, result.completed ? "complete" : "partial",
              result.doses.count, result.skipped, outcome.created, outcome.purgeShotsIgnored)
        trace("NovoPen: %{public}@ diagnostic %{public}@, transfer %{public}@, already recorded %{public}d, outside import window %{public}d",
              log: log, category: ConstantsLog.categoryNovoPen, type: .debug,
              result.serial, result.diagnostic?.rawValue ?? "none", result.transferResponse.map { String($0) } ?? "none",
              outcome.alreadyRecorded, outcome.outsideImportWindow)
    }

    private func recordImportFailure(_ result: NovoPenReadResult, scannedAt: Date, error: Error) {
        NovoPenScanHistory(defaults: defaults).append(.init(serial: result.serial, scannedAt: scannedAt, status: .failed,
                                                           diagnostic: .importFailed, transferResponse: result.transferResponse,
                                                           validEntries: result.doses.count, invalidEntries: result.skipped))
        trace("NovoPen: %{public}@ import failed: %{public}@", log: log, category: ConstantsLog.categoryNovoPen, type: .error,
              troubleshooting: .standard(.novoPen(.scanFailed(.importFailed))), result.serial, String(describing: error))
    }
}

extension NovoPenScanModel {
    /// Reads a pen through the NFC sheet. With `isKnown` nil (adding a pen) only the serial is read.
    /// Dose scans read the log only after the caller accepts the detected pen.
    /// Where CoreNFC is missing there is no pen to read.
    nonisolated static func nfcRead(isKnown: ((String) -> Bool)?,
                                    rejectedPenMessage: String = Texts_NovoPen.wrongPen) async throws -> NovoPenReadResult {
        #if os(iOS) && canImport(CoreNFC)
        return try await NovoPenNFCReader.shared.scan(failureMessage: { result in
            if let isKnown, !isKnown(result.serial) { return rejectedPenMessage }
            if !result.completed { return result.diagnostic?.title ?? Texts_NovoPen.readIncomplete }
            return nil
        }) { transport, setMessage in
            let transceiver = NovoPenTransceiver(transport: transport)
            try await transceiver.select()
            return try await NovoPenSession(channel: transceiver, wantsDoses: isKnown ?? { _ in false }, progress: {
                setMessage(String.localizedStringWithFormat(Texts_NovoPen.readingDoses, $0))
            }).run()
        }
        #else
        throw NovoPenError.notAPen
        #endif
    }
}

@MainActor
final class NovoPenDevicesModel: ObservableObject {
    @Published private(set) var pens: [String: NovoPenRegistration]

    enum RegistrationError: Error {
        case unsupportedColour
        case missingInsulinName
    }

    private let defaults: UserDefaults
    private let readSerial: () async throws -> NovoPenReadResult
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryNovoPen)
    private var penRegistrationChanges: AnyCancellable?

    nonisolated static var canScan: Bool {
        #if os(iOS) && canImport(CoreNFC) && !targetEnvironment(simulator)
        NovoPenNFCReader.isAvailable
        #else
        false
        #endif
    }

    init(defaults: UserDefaults = .standard, readSerial: @escaping () async throws -> NovoPenReadResult = {
        try await NovoPenScanModel.nfcRead(isKnown: nil)
    }) {
        self.defaults = defaults
        self.readSerial = readSerial
        defaults.migrateLegacyNovoPenRegistrations()
        pens = defaults.registeredNovoPens
        // A settings restore can change registrations while the tabs are still open.
        penRegistrationChanges = defaults.publisher(for: \.novoPenRegistrations, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reloadPens() }
    }

    /// A duplicate scan leaves the existing registration intact.
    func addPen(as kind: NovoPenPenKind, model: NovoPenModel, colour: NovoPenBodyColour, insulinName: String) async throws -> String? {
        let pen = NovoPenRegistration(kind: kind, model: model, colour: colour, insulinName: insulinName)
        guard pen.colour != nil else { throw RegistrationError.unsupportedColour }
        guard pen.insulinName != nil else { throw RegistrationError.missingInsulinName }

        trace("NovoPen: registration scan started (%{public}@, %{public}@, %{public}@)", log: log, category: ConstantsLog.categoryNovoPen,
              type: .info, model.title, colour.rawValue, kind.rawValue)
        do {
            let result = try await readSerial()
            guard result.completed, !result.serial.isEmpty else { throw NovoPenError.notAPen }
            guard defaults.registeredNovoPens[result.serial] == nil else {
                trace("NovoPen: %{public}@ already registered", log: log, category: ConstantsLog.categoryNovoPen, type: .info, result.serial)
                return nil
            }
            save(pen, for: result.serial)
            return result.serial
        } catch is CancellationError {
            trace("NovoPen: registration cancelled", log: log, category: ConstantsLog.categoryNovoPen, type: .info)
            throw CancellationError()
        } catch {
            trace("NovoPen: registration failed: %{public}@", log: log, category: ConstantsLog.categoryNovoPen, type: .error, String(describing: error))
            throw error
        }
    }

    func save(_ pen: NovoPenRegistration?, for serial: String) {
        let previous = defaults.registeredNovoPens[serial]
        guard pen != previous else { return }
        defaults.registeredNovoPens[serial] = pen
        reloadPens()

        switch (previous, pen) {
        case (nil, let pen?):
            let identity = TroubleshootingNovoPenIdentity(serial: serial, pen: pen)
            trace("NovoPen: %{public}@ added for %{public}@", log: log, category: ConstantsLog.categoryNovoPen, type: .info,
                  troubleshooting: .standard(.novoPen(.added(identity, kind: pen.kind))), identity.description, pen.kind.rawValue)
        case (let previous?, nil):
            let identity = TroubleshootingNovoPenIdentity(serial: serial, pen: previous)
            trace("NovoPen: %{public}@ forgotten", log: log, category: ConstantsLog.categoryNovoPen, type: .info,
                  troubleshooting: .standard(.novoPen(.forgotten(identity))), identity.description)
        case (let previous?, let pen?):
            let identity = TroubleshootingNovoPenIdentity(serial: serial, pen: pen)
            if pen.kind != previous.kind {
                trace("NovoPen: %{public}@ type changed from %{public}@ to %{public}@", log: log, category: ConstantsLog.categoryNovoPen, type: .info,
                      troubleshooting: .standard(.novoPen(.typeChanged(identity, kind: pen.kind))),
                      identity.description, previous.kind.rawValue, pen.kind.rawValue)
            }
            if pen.insulinName != previous.insulinName {
                let oldName = TroubleshootingNovoPenInsulinName(previous.insulinName)
                let newName = TroubleshootingNovoPenInsulinName(pen.insulinName)
                trace("NovoPen: %{public}@ insulin name changed", log: log, category: ConstantsLog.categoryNovoPen, type: .info,
                      troubleshooting: .standard(.novoPen(.insulinChanged(identity, previous: oldName, current: newName))), identity.description)
            }
        case (nil, nil):
            break
        }
    }

    private func reloadPens() {
        let newPens = defaults.registeredNovoPens
        if pens != newPens { pens = newPens }
    }
}
