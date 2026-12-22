import Foundation

extension BgReading {
    
    /// dictionary representation for upload to Nightscout
	func dictionaryRepresentationForNightscoutUpload(reuseDateFormatter: DateFormatter? = nil, direction: String? = nil, sensorType: CGMSensorType? = UserDefaults.standard.activeSensorType) -> [String: Any] {

        var dictionaryRepresentation: [String: Any] = [
            "_id": id,
            "device": deviceName ?? "",
            "date": timeStamp.toMillisecondsAsInt64(),
            "dateString": timeStamp.ISOStringFromDate(reuseDateFormatter: reuseDateFormatter),
            "type": "sgv",
            "sgv": Int(historicalValue.round(toDecimalPlaces: 0)),
            "direction": direction ?? slopeName,
            "filtered": (ageAdjustedRawValue > 0.0 ? round(ageAdjustedRawValue * 1000) : Int(historicalValue.round(toDecimalPlaces: 0))*1000),
            "unfiltered": (ageAdjustedRawValue > 0.0 ? round(ageAdjustedRawValue * 1000) : Int(historicalValue.round(toDecimalPlaces: 0))*1000),
            "noise": 1,
            "sysTime": timeStamp.ISOStringFromDate(reuseDateFormatter: reuseDateFormatter)
        ]
        
        // lets a follower know up to which value the sensor reports glucose values
        if let sensorType = sensorType {
            dictionaryRepresentation["sensorType"] = sensorType.rawValue
        }
        
        return dictionaryRepresentation
        
    }
    
}
