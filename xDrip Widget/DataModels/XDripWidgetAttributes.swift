//
//  XDripWidgetAttributes.swift
//  xDripWidgetExtension
//
//  Created by Paul Plant on 30/12/23.
//  Copyright © 2023 Johan Degraeve. All rights reserved.
//

import Foundation
import ActivityKit
import WidgetKit
import SwiftUI

struct XDripWidgetAttributes: ActivityAttributes {
    
    public struct ContentState: Codable, Hashable {

        // Store values with a 16 bit precision to save payload bytes
        private var bgReadingFloats: [Float16]
        // Expose those conveniently as Doubles
        var bgReadingValues: [Double] {
            bgReadingFloats.map(Double.init)
        }

        // To save those precious payload bytes, store only the earliest date as Date
        private var firstDate: Date
        // ...and all other as seconds from that moment.
        // No need for floating points, a second is precise enough for the graph
        // UInt16 maximum value is 65535 so that means 18.2 hours.
        // This would need to be changed if wishing to present a 24 hour chart.
        private var secondsSinceFirstDate: [UInt16]
        // Expose the dates conveniently
        var bgReadingDates: [Date] {
            secondsSinceFirstDate.map { Date(timeInterval: Double($0), since: firstDate) }
        }
        
        // For some reason, ActivityAttributes can't see the main target Assets folder
        // so we'll just duplicate the colors here for now
        // We have to store just the float value instead of the whole Color object to
        // keep the struct conforming to Codable
        private var colorPrimaryWhiteValue: Double = 0.9
        private var colorSecondaryWhiteValue: Double = 0.65
        private var colorTertiaryWhiteValue: Double = 0.45

        var isMgDl: Bool
        var slopeOrdinal: Int
        var deltaValueInUserUnit: Double?
        var urgentLowLimitInMgDl: Double
        var lowLimitInMgDl: Double
        var highLimitInMgDl: Double
        var urgentHighLimitInMgDl: Double
        var eventStartDate: Date = Date()
        var warnUserToOpenApp: Bool = true
        var liveActivityType: LiveActivityType
        // Keep this optional so an activity started before the preference existed still decodes.
        var carPlayLiveActivityType: CarPlayLiveActivityType?
        var dataSourceDescription: String
        var followerPatientName: String?
        var sensorNoiseStateRawValue: Int?
        // optional so existing activities without warm-up information still decode
        var sensorWarmupEndDate: Date?
        var sensorWarmupConfirmationUntil: Date?

        var isWaitingForSensorReading: Bool {
            guard let endDate = sensorWarmupEndDate, let validUntil = sensorWarmupConfirmationUntil else { return false }
            let now = Date()
            return endDate <= now && now < validUntil
        }

        var showsSensorWarmupStatus: Bool {
            isSensorWarmingUp || isWaitingForSensorReading
        }

        var isSensorWarmingUp: Bool {
            sensorWarmupEndDate.map { $0 > Date() } ?? false
        }
        
        var aidStatus: AIDStatus?
        var therapyMetrics: TherapyMetricsSnapshot? = nil
        // Optional so activities created before this preference still decode with metrics enabled.
        var showIOBCOB: Bool? = nil
        // Optional so activities created before this value existed still show "HIGH" from 400 mg/dl.
        var highTextFromInMgDl: Double? = nil
        var resolvedTherapyMetrics: TherapyMetricsSnapshot { therapyMetrics ?? .external(aidStatus) }
        var showsTherapyMetrics: Bool { showIOBCOB != false && resolvedTherapyMetrics.hasVisibleMetrics }

        var bgUnitString: String {
            isMgDl ? Texts_Common.mgdl : Texts_Common.mmol
        }
        /// the latest bg reading
        var bgValueInMgDl: Double? {
            bgReadingValues.first
        }
        /// the latest bg reading date
        var bgReadingDate: Date? {
            bgReadingDates.first
        }

        // Compare content independently of the activity identity, which the manager tracks separately.
        // This copy is never sent to ActivityKit; the published state keeps its real timestamps.
        var publicationValue: Self {
            var value = self
            value.eventStartDate = .distantPast
            value.therapyMetrics = therapyMetrics?.publicationValue
            return value
        }

        var publicationRefreshDates: [Date] {
            companionPublicationRefreshDates(readingDate: bgReadingDate, aidStatus: aidStatus, therapyMetrics: therapyMetrics)
                + [sensorWarmupEndDate, sensorWarmupConfirmationUntil].compactMap { $0 }
        }

        init(bgReadingValues: [Double], bgReadingDates: [Date], isMgDl: Bool, slopeOrdinal: Int, deltaValueInUserUnit: Double?, urgentLowLimitInMgDl: Double, lowLimitInMgDl: Double, highLimitInMgDl: Double, urgentHighLimitInMgDl: Double, liveActivityType: LiveActivityType, carPlayLiveActivityType: CarPlayLiveActivityType? = nil, dataSourceDescription: String? = "", followerPatientName: String? = nil, sensorNoiseStateRawValue: Int? = nil, aidStatus: AIDStatus?, therapyMetrics: TherapyMetricsSnapshot? = nil) {
            let readings = Array(zip(bgReadingValues, bgReadingDates))
            self.bgReadingFloats = readings.map { Float16($0.0) }

            let firstDate = readings.last?.1 ?? .now
            self.firstDate = firstDate
            self.secondsSinceFirstDate = readings.map { UInt16(truncatingIfNeeded: Int($0.1.timeIntervalSince(firstDate))) }
            
            self.isMgDl = isMgDl
            self.slopeOrdinal = slopeOrdinal
            self.deltaValueInUserUnit = deltaValueInUserUnit
            self.urgentLowLimitInMgDl = urgentLowLimitInMgDl
            self.lowLimitInMgDl = lowLimitInMgDl
            self.highLimitInMgDl = highLimitInMgDl
            self.urgentHighLimitInMgDl = urgentHighLimitInMgDl            
            self.liveActivityType = liveActivityType
            self.carPlayLiveActivityType = carPlayLiveActivityType
            self.dataSourceDescription = dataSourceDescription ?? ""
            self.followerPatientName = followerPatientName
            self.sensorNoiseStateRawValue = sensorNoiseStateRawValue
            
            self.aidStatus = aidStatus
            self.therapyMetrics = therapyMetrics
        }

        /// Reduces chart history until the encoded state fits safely below ActivityKit's payload limit.
        func limitedForActivityPayload(maximumEncodedBytes: Int) -> ContentState {
            var limitedState = self
            let maximumDescriptionCharacters = 80

            limitedState.dataSourceDescription = String(limitedState.dataSourceDescription.prefix(maximumDescriptionCharacters))
            if let followerPatientName = limitedState.followerPatientName {
                limitedState.followerPatientName = String(followerPatientName.prefix(maximumDescriptionCharacters))
            }

            while limitedState.bgReadingFloats.count > 2 {
                let encodedByteCount = (try? JSONEncoder().encode(limitedState).count) ?? Int.max
                guard encodedByteCount > maximumEncodedBytes else { break }

                // remove only the oldest chart point so payload limiting cannot alter the cadence
                // of the remaining history or remove the current reading.
                limitedState.bgReadingFloats.removeLast()
                limitedState.secondsSinceFirstDate.removeLast()
            }

            return limitedState
        }
        
        /// returns blood glucose value as a string in the user-defined measurement unit. Will check and display also high, low and error texts as required.
        /// - Returns: a String with the formatted value/unit or error text
        func bgValueStringInUserChosenUnit() -> String {
            if let bgReadingDate = bgReadingDate, bgReadingDate > Date().addingTimeInterval(-ConstantsWidgetExtension.bgReadingDateVeryStaleInMinutes), let bgValueInMgDl = bgValueInMgDl {
                var returnValue: String
                
                if bgValueInMgDl >= (highTextFromInMgDl ?? ConstantsBloodGlucose.highTextFromInMgDl) {
                    returnValue = Texts_Common.HIGH
                } else if bgValueInMgDl >= 40 {
                    returnValue = bgValueInMgDl.mgDlToMmolAndToString(mgDl: isMgDl)
                } else if bgValueInMgDl > 12 {
                    returnValue = Texts_Common.LOW
                } else {
                    switch bgValueInMgDl {
                    case 0:
                        returnValue = "??0"
                    case 1:
                        returnValue = "?SN"
                    case 2:
                        returnValue = "??2"
                    case 3:
                        returnValue = "?NA"
                    case 5:
                        returnValue = "?NC"
                    case 6:
                        returnValue = "?CD"
                    case 9:
                        returnValue = "?AD"
                    case 12:
                        returnValue = "?RF"
                    default:
                        returnValue = "???"
                    }
                }
                return returnValue
            } else {
                return isMgDl ? "---" : "-.-"
            }
        }
        
        /// Blood glucose color dependant on the user defined limit values and based upon the time since the last reading
        /// - Returns: a Color object either red, yellow or green
        func bgTextColor() -> Color {
            if let bgReadingDate = bgReadingDate, let bgValueInMgDl = bgValueInMgDl {
                if bgReadingDate > Date().addingTimeInterval(-ConstantsWidgetExtension.bgReadingDateStaleInMinutes) {
                    if bgValueInMgDl >= urgentHighLimitInMgDl || bgValueInMgDl <= urgentLowLimitInMgDl {
                        return .red
                    } else if bgValueInMgDl >= highLimitInMgDl || bgValueInMgDl <= lowLimitInMgDl {
                        return .yellow
                    } else {
                        return .green
                    }
                } else {
                    return Color(white: colorTertiaryWhiteValue)
                }
            } else {
                return Color(white: colorTertiaryWhiteValue)
            }
        }
        
        /// Delta text color dependant on the time since the last reading
        /// - Returns: a Color either white(ish) or gray
        func deltaChangeTextColor() -> Color {
            if let bgReadingDate = bgReadingDate, bgReadingDate > Date().addingTimeInterval(-ConstantsWidgetExtension.bgReadingDateStaleInMinutes) {
                return Color(white: colorPrimaryWhiteValue)
            } else {
                return Color(white: colorTertiaryWhiteValue)
            }
        }
        
        /// convert the optional delta change int (in mg/dL) to a formatted change value in the user chosen unit making sure all zero values are shown as a positive change to follow Nightscout convention
        /// - Returns: a string holding the formatted delta change value (i.e. +0.4 or -6)
        func deltaChangeStringInUserChosenUnit() -> String {
            if let deltaValueInUserUnit = deltaValueInUserUnit, let bgReadingDate = bgReadingDate, bgReadingDate > Date().addingTimeInterval(-ConstantsWidgetExtension.bgReadingDateVeryStaleInMinutes) {
                let deltaSign: String = deltaValueInUserUnit > 0 ? "+" : ""
                let deltaValueAsString = isMgDl ? deltaValueInUserUnit.mgDlToMmolAndToString(mgDl: isMgDl) : deltaValueInUserUnit.mmolToString()
                
                // quickly check "value" and prevent "-0mg/dl" or "-0.0mmol/l" being displayed
                // show unitized zero deltas as +0 or +0.0 as per Nightscout format
                return deltaValueInUserUnit == 0.0 ? (isMgDl ? "+0" : "+0.0") : (deltaSign + deltaValueAsString)
            } else {
                return isMgDl ? "-" : "-.-"
            }
        }
        
        ///  returns a string holding the trend arrow
        /// - Returns: trend arrow string (i.e.  "↑")
        func trendArrow() -> String {
            if let bgReadingDate = bgReadingDate, bgReadingDate > Date().addingTimeInterval(-ConstantsWidgetExtension.bgReadingDateVeryStaleInMinutes) {
                switch slopeOrdinal {
                case 7:
                    return "\u{2193}\u{2193}" // ↓↓
                case 6:
                    return "\u{2193}" // ↓
                case 5:
                    return "\u{2198}" // ↘
                case 4:
                    return "\u{2192}" // →
                case 3:
                    return "\u{2197}" // ↗
                case 2:
                    return "\u{2191}" // ↑
                case 1:
                    return "\u{2191}\u{2191}" // ↑↑
                default:
                    return ""
                }
            } else {
                return ""
            }
        }

        func sensorNoiseIndicatorColor() -> Color? {
            switch sensorNoiseStateRawValue {
            case 0:
                return Color(.systemGray)
            case 1:
                return .green
            case 2:
                return .yellow
            case 3:
                return .orange
            case 4, 5:
                return .red
            default:
                return nil
            }
        }
                
        func deviceStatusColor() -> Color? {
            aidStatus?.presentation().color
        }
        
        /// Use the common AID renderer so this surface inherits the same symbol weight as the app.
        /// Keep a missing symbol absent so checking states do not imply an active loop.
        func deviceStatusIconImage() -> AIDStatusSymbolImage? {
            guard let symbol = aidStatus?.presentation().symbol else { return nil }
            return AIDStatusSymbolImage(symbol: symbol)
        }
    }
}
