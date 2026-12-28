import Foundation
import os
import CoreData

class SensorsAccessor {
    
    // MARK: - Properties
    
    /// for logging
    private var log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryApplicationDataSensors)
    
    /// CoreDataManager to use
    private let coreDataManager:CoreDataManager
    
    // MARK: - initializer
    
    init(coreDataManager:CoreDataManager) {
        self.coreDataManager = coreDataManager
    }
    
    // MARK: - functions
    
    /// will get sensor with enddate nil (ie not stopped) and highest startDate,
    /// otherwise returns nil
    ///
    ///
    func fetchActiveSensor() -> Sensor? {
        do { return try activeSensor() } catch {
            let fetchError = error as NSError
            trace("Unable to Execute Sensor Fetch Request : %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataSensors, type: .error, fetchError.localizedDescription)
            return nil
        }
    }

    /// The same, for a decision that must not take an error for "no sensor".
    func activeSensor() throws -> Sensor? {
        // create fetchRequest
        let fetchRequest: NSFetchRequest<Sensor> = Sensor.fetchRequest()
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(Sensor.startDate), ascending: false)]
        fetchRequest.fetchLimit = 1
        fetchRequest.returnsObjectsAsFaults = false
        fetchRequest.includesPropertyValues = true
        
        // only sensors with endDate nil, ie not started, should be only one in the end
        fetchRequest.predicate = NSPredicate(format: "endDate == nil")

        return try coreDataManager.mainManagedObjectContext.performAndWait { try fetchRequest.execute().first }
    }
    
    /// Nil when there is no sensor with this id
    static func sensor(id: String, in context: NSManagedObjectContext) throws -> Sensor? {
        let fetchRequest: NSFetchRequest<Sensor> = Sensor.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", id)
        fetchRequest.fetchLimit = 1
        return try context.fetch(fetchRequest).first
    }
}

