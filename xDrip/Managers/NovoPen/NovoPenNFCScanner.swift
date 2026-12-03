import Foundation

#if canImport(CoreNFC)
@preconcurrency import CoreNFC

private final class NovoPenNFCTransport: NovoPenTransport {
    private let tag: NFCISO7816Tag

    init(tag: NFCISO7816Tag) {
        self.tag = tag
    }

    func transceive(_ command: [UInt8]) async throws -> [UInt8] {
        guard let apdu = NFCISO7816APDU(data: Data(command)) else { throw NovoPenError.malformedData }
        do {
            let (data, sw1, sw2) = try await tag.sendCommand(apdu: apdu)
            return [UInt8](data) + [sw1, sw2]
        } catch {
            throw NovoPenError.tagLost
        }
    }
}

/// Reads the dose log of a NovoPen 6 or NovoPen Echo Plus over NFC.
final class NovoPenNFCScanner: NSObject, NFCTagReaderSessionDelegate {
    private var session: NFCTagReaderSession?
    private var knownLatestDose: Date?
    private var continuation: CheckedContinuation<NovoPenReadResult, Error>?

    static var isAvailable: Bool {
        NFCTagReaderSession.readingAvailable
    }

    @MainActor
    func scan(knownLatestDose: Date?) async throws -> NovoPenReadResult {
        guard Self.isAvailable else { throw NovoPenError.nfcUnavailable }
        self.knownLatestDose = knownLatestDose

        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            guard let session = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: .main) else {
                finish(.failure(NovoPenError.nfcUnavailable))
                return
            }
            session.alertMessage = Texts_TreatmentsView.novoPenHoldNearPen
            self.session = session
            session.begin()
        }
    }

    private func finish(_ result: Result<NovoPenReadResult, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        let code = (error as? NFCReaderError)?.code
        let userCancelled = code == .readerSessionInvalidationErrorUserCanceled
        finish(.failure(userCancelled ? NovoPenError.cancelled : error))
        self.session = nil
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let first = tags.first, case .iso7816(let isoTag) = first else {
            session.invalidate(errorMessage: Texts_TreatmentsView.novoPenUnsupportedTag)
            return
        }

        let knownLatestDose = knownLatestDose
        session.connect(to: first) { [weak self] error in
            guard error == nil else {
                session.invalidate(errorMessage: Texts_TreatmentsView.novoPenReadFailed)
                return
            }
            Task { @MainActor in
                do {
                    let reader = NovoPenReader(transport: NovoPenNFCTransport(tag: isoTag), knownLatestDose: knownLatestDose)
                    let result = try await reader.read()
                    session.alertMessage = Texts_TreatmentsView.novoPenReadSuccess
                    session.invalidate()
                    self?.finish(.success(result))
                } catch {
                    session.invalidate(errorMessage: Texts_TreatmentsView.novoPenReadFailed)
                    self?.finish(.failure(error))
                }
            }
        }
    }
}
#endif
