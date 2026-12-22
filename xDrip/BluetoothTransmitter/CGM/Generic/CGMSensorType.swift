import Foundation

/// the rawValue is added to the readings that are uploaded to Nightscout, where a follower reads it. It should not be changed
enum CGMSensorType:String, CaseIterable {
    
    case Libre = "Libre"
    
    case Dexcom = "Dexcom"

    case Medtrum = "Medtrum"

    /// glucose value in mg/dl from which "HIGH" is shown instead of the value, because the sensor doesn't report higher values
    var highTextFromInMgDl: Double {

        switch self {

        case .Libre:
            return ConstantsBloodGlucose.highTextFromInMgDlForLibre

        case .Dexcom, .Medtrum:
            return ConstantsBloodGlucose.highTextFromInMgDl

        }

    }

}
