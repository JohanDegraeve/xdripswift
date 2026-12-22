import Foundation

enum ConstantsBloodGlucose {
    static let mmollToMgdl = 18.01801801801802
    static let mgDlToMmoll = 0.0555
    static let libreMultiplier = 117.64705

    /// glucose value in mg/dl from which "HIGH" is shown instead of the value. Dexcom doesn't report higher values, and it's used when the sensor type isn't known
    static let highTextFromInMgDl = 400.0

    /// glucose value in mg/dl from which "HIGH" is shown instead of the value for a Libre, which reports up to 500 mg/dl
    static let highTextFromInMgDlForLibre = 501.0

    /// Minimum delay between a reading timestamp and when it is received/stored before it is treated as backfilled.
    static let minimumSecondsToConsiderAsBackfillDelay = TimeInterval(30)
}
