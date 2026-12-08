//
//  NovoPenRegistration.swift
//  xdrip
//
//  Created by Paul Plant on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation

struct NovoPenRegistration: Equatable {
    let kind: NovoPenPenKind
    let model: NovoPenModel?
    let colour: NovoPenBodyColour?
    let insulinName: String?
    let importMode: NovoPenImportMode
    let purgeLimit: NovoPenPurgeLimit

    init(kind: NovoPenPenKind, model: NovoPenModel? = nil, colour: NovoPenBodyColour? = nil, insulinName: String? = nil,
         importMode: NovoPenImportMode = .automatic, purgeLimit: NovoPenPurgeLimit = .two) {
        self.kind = kind
        self.model = model
        self.colour = colour.flatMap { model?.bodyColours.contains($0) == true ? $0 : nil }
        self.insulinName = Self.normalizedInsulinName(insulinName)
        self.importMode = importMode
        self.purgeLimit = purgeLimit
    }

    init?(storedValues: [String: String]) {
        guard let kind = storedValues["kind"].flatMap(NovoPenPenKind.init(rawValue:)) else { return nil }
        let model = storedValues["model"].flatMap(NovoPenModel.init(rawValue:))
        let colour = model.flatMap { model in
            storedValues["colour"].flatMap { NovoPenBodyColour(storedValue: $0, model: model) }
        }
        self.init(kind: kind, model: model, colour: colour, insulinName: storedValues["insulinName"],
                  importMode: storedValues["importMode"].flatMap(NovoPenImportMode.init(rawValue:)) ?? .automatic,
                  purgeLimit: storedValues["purgeLimit"].flatMap(Int.init).flatMap(NovoPenPurgeLimit.init(rawValue:)) ?? .two)
    }

    var storedValues: [String: String] {
        ["kind": kind.rawValue, "model": model?.rawValue, "colour": colour?.rawValue, "insulinName": insulinName,
         "importMode": importMode == .automatic ? nil : importMode.rawValue,
         "purgeLimit": purgeLimit == .two ? nil : String(purgeLimit.rawValue)]
            .compactMapValues { $0 }
    }

    static func normalizedInsulinName(_ name: String?) -> String? {
        name?.trimmingCharacters(in: .whitespacesAndNewlines).toNilIfLength0()
    }
}

enum NovoPenImportMode: String, CaseIterable {
    case automatic, review

    var title: String {
        switch self {
        case .automatic: Texts_NovoPen.automaticImport
        case .review: Texts_NovoPen.reviewImport
        }
    }
}

enum NovoPenPurgeLimit: Int, CaseIterable {
    case two = 2
    case three = 3
    case four = 4

    var title: String {
        "\(rawValue.formatted()) \(Texts_TreatmentsView.insulinUnit)"
    }
}

enum NovoPenModel: String, CaseIterable, Codable {
    case novoPen6
    case echoPlus

    var title: String {
        switch self {
        case .novoPen6: "NovoPen 6"
        case .echoPlus: "NovoPen Echo Plus"
        }
    }

    // The NFC model field can be generic. These specs describe the model selected by the user.
    var doseIncrement: Double {
        switch self {
        case .novoPen6: 1
        case .echoPlus: 0.5
        }
    }

    var maximumDose: Int {
        switch self {
        case .novoPen6: 60
        case .echoPlus: 30
        }
    }

    var doseSpecification: String {
        String(format: Texts_NovoPen.doseSpecification, doseIncrement.formatted(), maximumDose.formatted())
    }

    var bodyColours: [NovoPenBodyColour] {
        switch self {
        case .novoPen6: [.silver, .darkBlue]
        case .echoPlus: [.red, .lightBlue]
        }
    }

    var colourNames: String {
        bodyColours.map(\.title).formatted(.list(type: .and))
    }
}

enum NovoPenBodyColour: String, Codable {
    case silver, darkBlue, red, lightBlue

    init?(storedValue: String, model: NovoPenModel) {
        let colour: Self?
        // Earlier registrations stored the same blue value for both models.
        switch storedValue {
        case "blue": colour = model == .novoPen6 ? .darkBlue : .lightBlue
        case "grey": colour = .silver
        default: colour = Self(rawValue: storedValue)
        }

        guard let colour, model.bodyColours.contains(colour) else { return nil }
        self = colour
    }

    var title: String {
        switch self {
        case .silver: Texts_NovoPen.silver
        case .darkBlue: Texts_NovoPen.darkBlue
        case .red: Texts_NovoPen.red
        case .lightBlue: Texts_NovoPen.lightBlue
        }
    }
}

enum NovoPenPenKind: String, CaseIterable, Codable {
    case bolus, basal
}

extension NovoPenPenKind {
    var treatmentType: TreatmentType {
        self == .bolus ? .Insulin : .BasalInjection
    }

    var title: String {
        switch self {
        case .bolus: Texts_NovoPen.penKindBolus
        case .basal: Texts_NovoPen.penKindBasal
        }
    }
}
