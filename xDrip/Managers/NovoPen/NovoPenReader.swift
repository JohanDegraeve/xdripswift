import Foundation

struct NovoPenReadResult {
    let model: String?
    let serial: String
    let doses: [NovoPenDose]
}

final class NovoPenReader {
    private enum State: Int, CaseIterable {
        case awaitAssociationRequest, awaitConfiguration, askInformation, awaitInformation
        case awaitStorageInfo, awaitTransferConfirmation, awaitLogData, awaitCloseDown, finished

        var next: State { State(rawValue: (rawValue + 1) % State.allCases.count)! }
    }

    private enum Action {
        case writeAndRead([UInt8])
        case writeAndFinish([UInt8])
        case done
    }

    private static let maxErrors = 3
    private static let maxTransactions = 200
    private static let maxSegmentRequests = 100

    private let link: NovoPenLinkLayer
    private let now: Date
    private let knownLatestDose: Date?

    private var state = State.awaitAssociationRequest
    private var context = NovoPenOperationContext()
    private var segmentRequests = 0
    private var currentSegmentCount = -1
    private var doses: [NovoPenDose] = []

    init(transport: NovoPenTransport, now: Date = Date(), knownLatestDose: Date? = nil) {
        link = NovoPenLinkLayer(transport: transport)
        self.now = now
        self.knownLatestDose = knownLatestDose
    }

    func read() async throws -> NovoPenReadResult {
        try await link.selectNdefApplication()

        var errors = 0
        var transactions = 0
        var finishedCleanly = false

        while errors < Self.maxErrors, transactions < Self.maxTransactions {
            transactions += 1
            guard let payload = try await link.readInnerPacket() else {
                errors += 1
                continue
            }
            switch try process(payload) {
            case .writeAndRead(let reply):
                try await link.writeInnerPacket(reply)
            case .writeAndFinish(let reply):
                try? await link.writeInnerPacket(reply)
                finishedCleanly = true
            case .done:
                finishedCleanly = true
            }
            if finishedCleanly { break }
        }

        guard let serial = context.specification?.serial, !doses.isEmpty || finishedCleanly else {
            throw NovoPenError.protocolFailure("Pen did not deliver its data")
        }
        return NovoPenReadResult(model: context.model, serial: serial, doses: doses.filter { $0.isValid(now: now) })
    }

    private func process(_ payload: [UInt8]) throws -> Action {
        let message = try NovoPenMessage.parse(payload, into: &context, now: now)
        guard message.isUsable, !context.isError else { return .done }

        if context.wantsRelease {
            return .writeAndFinish(NovoPenMessage.releaseResponse)
        }

        switch state {
        case .awaitAssociationRequest:
            if context.associationRequest?.isValid == true, let reply = NovoPenMessage.associationResponse(context) {
                state = state.next
                return .writeAndRead(reply)
            }
        case .awaitConfiguration:
            if context.configuration?.isAsExpected == true, let reply = NovoPenMessage.acceptConfiguration(context) {
                state = state.next
                return .writeAndRead(reply)
            }
        case .askInformation:
            if let reply = NovoPenMessage.askInformation(context) {
                state = state.next
                return .writeAndRead(reply)
            }
        case .awaitInformation:
            if context.specification == nil, let reply = NovoPenMessage.askInformation(context) {
                return .writeAndRead(reply)
            }
            if let reply = NovoPenMessage.requestSegmentInfo(context) {
                state = state.next
                return .writeAndRead(reply)
            }
        case .awaitStorageInfo:
            return nextSegment()
        case .awaitTransferConfirmation:
            guard message.length != 0 else { return .writeAndRead([]) }
            if let trigger = context.transferTrigger, trigger.segmentId != 0, trigger.responseCode == 0 {
                context.transferTrigger = nil
                state = state.next
                return .writeAndRead([])
            }
            return nextSegment()
        case .awaitLogData:
            return processLogData(message)
        case .awaitCloseDown, .finished:
            break
        }
        return .done
    }

    private func processLogData(_ message: NovoPenMessage.ParsedMessage) -> Action {
        guard message.length != 0 else { return .writeAndRead([]) }
        guard let report = context.eventReport else { return .done }

        doses += report.doses
        if let knownLatestDose, report.doses.contains(where: { $0.date <= knownLatestDose }) {
            return closeDown()
        }

        if currentSegmentCount == report.index + report.count {
            context.segmentInfoList?.markProcessed(report.instance)
            if context.segmentInfoList?.nextUnprocessed != nil {
                return nextSegment()
            }
        }

        guard let reply = NovoPenMessage.confirmTransfer(context, instance: report.instance, index: report.index, count: report.count) else {
            return .done
        }
        return .writeAndRead(reply)
    }

    private func nextSegment() -> Action {
        segmentRequests += 1
        guard segmentRequests <= Self.maxSegmentRequests,
              let list = context.segmentInfoList, list.isTypical else { return .done }

        state = .awaitTransferConfirmation
        guard let segment = list.nextUnprocessed else { return closeDown() }
        currentSegmentCount = segment.usage
        guard let reply = NovoPenMessage.requestTransfer(context, segment: segment.instanceNumber) else { return .done }
        return .writeAndRead(reply)
    }

    private func closeDown() -> Action {
        state = .awaitCloseDown
        return .writeAndRead(NovoPenMessage.releaseRequest)
    }
}
