import Combine
import CoreData
import os

/// development as explained in cocoacasts.com https://cocoacasts.com/bring-your-own
public final class CoreDataManager {
    
    // MARK: - Type Aliases
    
    public typealias CoreDataManagerCompletion = (CoreDataManager) -> Void
    
    // MARK: - Properties
    
    private let modelName: String
    
    private var log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryCoreDataManager)
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillTerminate
    private let applicationManagerKeySaveChangesWhenAppTerminates = "applicationManagerKeySaveChangesWhenAppTerminates"

    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillTerminate
    private let applicationManagerKeySaveChangesWhenAppGoesToBackground = "applicationManagerKeySaveChangesWhenAppGoesToBackground"
    

    // MARK: -
    
    private let completion: CoreDataManagerCompletion
    
    // MARK: -
    
    private(set) lazy var mainManagedObjectContext: NSManagedObjectContext = {
        // Initialize Managed Object Context
        let managedObjectContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        
        // Configure Managed Object Context
        managedObjectContext.parent = self.privateManagedObjectContext
        
        return managedObjectContext
    }()
    
    private(set) lazy var privateManagedObjectContext: NSManagedObjectContext = {
        let managedObjectContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        
        managedObjectContext.persistentStoreCoordinator = self.persistentStoreCoordinator
        
        return managedObjectContext
    }()
    
    private lazy var managedObjectModel: NSManagedObjectModel = {
        // Fetch Model URL
        guard let modelURL = Bundle.main.url(forResource: self.modelName, withExtension: "momd") else {
            fatalError("Unable to Find Data Model")
        }
        
        // Initialize Managed Object Model
        guard let managedObjectModel = NSManagedObjectModel(contentsOf: modelURL) else {
            fatalError("Unable to Load Data Model")
        }
        
        return managedObjectModel
    }()
    
    private lazy var persistentStoreCoordinator: NSPersistentStoreCoordinator = {
        return NSPersistentStoreCoordinator(managedObjectModel: self.managedObjectModel)
    }()
    
    private func addPersistentStore(to persistentStoreCoordinator: NSPersistentStoreCoordinator) {
        // Helpers
        let fileManager = FileManager.default
        let storeName = "\(self.modelName).sqlite"
        
        // URL Documents Directory
        let documentsDirectoryURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        
        // URL Persistent Store
        let persistentStoreURL = documentsDirectoryURL.appendingPathComponent(storeName)
        
        do {
            let options = [
                NSMigratePersistentStoresAutomaticallyOption : true,
                NSInferMappingModelAutomaticallyOption : true
            ]
            
            // Add Persistent Store
            try persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
                                                              configurationName: nil,
                                                              at: persistentStoreURL,
                                                              options: options)
            
        } catch {
            let nsError = error as NSError
            trace("addPersistentStore failed domain=%{public}@ code=%{public}d desc=%{public}@ info=%{public}@", log: self.log, category: ConstantsLog.categoryCoreDataManager, type: .error, nsError.domain, nsError.code, nsError.localizedDescription, nsError.userInfo)
            fatalError("Unable to Add Persistent Store: \(nsError.domain) \(nsError.code) \(nsError.localizedDescription)")
        }
    }
    
    // MARK: - Initialization
    
    init(modelName: String, completion: @escaping CoreDataManagerCompletion) {
        // Set Properties
        self.modelName = modelName
        self.completion = completion
        
        // Setup Core Data Stack
        setupCoreDataStack()
    }

    /// Creates a synchronous in-memory Core Data stack for deterministic manager integration tests.
    ///
    /// Production callers continue to use `init(modelName:completion:)`, which opens the normal
    /// SQLite store and installs application lifecycle saves. This initializer deliberately does
    /// neither: its only purpose is to let tests instantiate real managers without touching the
    /// user's application database or waiting for asynchronous persistent-store setup.
    ///
    /// - Parameter inMemoryModelName: The bundled managed-object model to load into memory.
    init(inMemoryModelName: String) {
        self.modelName = inMemoryModelName
        self.completion = { _ in }

        do {
            try persistentStoreCoordinator.addPersistentStore(
                ofType: NSInMemoryStoreType,
                configurationName: nil,
                at: nil,
                options: nil
            )
        } catch {
            fatalError("Unable to Add In-Memory Persistent Store: \(error.localizedDescription)")
        }
    }

    /// Creates a synchronous SQLite Core Data stack for persistence integration tests.
    ///
    /// Production callers continue to use `init(modelName:completion:)`, while most manager tests
    /// should use the faster in-memory initializer. This initializer is reserved for tests that
    /// must release one complete stack and prove that a second stack can read the same disk data.
    /// It deliberately avoids application lifecycle callbacks and never touches the app database.
    ///
    /// - Parameters:
    ///   - testModelName: The bundled managed-object model to load.
    ///   - persistentStoreURL: A test-owned temporary location for the SQLite store.
    init(testModelName: String, persistentStoreURL: URL) throws {
        self.modelName = testModelName
        self.completion = { _ in }

        let options = [
            NSMigratePersistentStoresAutomaticallyOption: true,
            NSInferMappingModelAutomaticallyOption: true,
        ]

        try persistentStoreCoordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: persistentStoreURL,
            options: options
        )
    }

    /// Disconnects a test-owned SQLite store so a replacement stack opens it from disk afresh.
    ///
    /// Releasing a manager is not enough because its parent and child contexts can keep the Core
    /// Data graph alive until a later autorelease-pool drain. Tests that simulate an app restart
    /// use this explicit boundary to avoid reading through an earlier coordinator or deleting an
    /// SQLite file that is still open. Production code must never detach its live application store.
    func disconnectPersistentStoresForTesting() throws {
        mainManagedObjectContext.performAndWait {
            self.mainManagedObjectContext.reset()
        }
        privateManagedObjectContext.performAndWait {
            self.privateManagedObjectContext.reset()
        }

        for persistentStore in persistentStoreCoordinator.persistentStores {
            try persistentStoreCoordinator.remove(persistentStore)
        }
    }
    
    // MARK: - Helper Methods
    
    private func setupCoreDataStack() {
        // Fetch Persistent Store Coordinator directly to avoid nil when using parent/child contexts
        let persistentStoreCoordinator = self.persistentStoreCoordinator
        
        DispatchQueue.global().async {
            // Add Persistent Store
            self.addPersistentStore(to: persistentStoreCoordinator)
            
            // Invoke Completion On Main Queue
            DispatchQueue.main.async { self.completion(self) }
        }
        
        // when app terminates, call saveChangesAtTermination, just in case that somewhere in the code saveChanges is not called when needed
        ApplicationManager.shared.addClosureToRunWhenAppWillTerminate(key: applicationManagerKeySaveChangesWhenAppTerminates, closure: {self.saveChangesAtTermination()})
        
        // when app goes to background, call saveChanges, just in case that somewhere in the code saveChanges is not called when needed
        ApplicationManager.shared.addClosureToRunWhenAppDidEnterBackground(key: applicationManagerKeySaveChangesWhenAppGoesToBackground, closure: { _ = self.saveChanges() })
        
    }

    // MARK: -
    
    /// Saves pending main-context changes and schedules the existing private-context save.
    ///
    /// Most callers intentionally ignore the result. User-facing audit paths can use it to avoid
    /// claiming that a treatment or reading change completed when the synchronous main save failed.
    /// Private-context work remains asynchronous and independent, matching the existing behavior.
    @discardableResult
    public func saveChanges() -> Bool {

        var mainContextSaveSucceeded = true

        mainManagedObjectContext.performAndWait {
            do {
                if self.mainManagedObjectContext.hasChanges {
                    // A child-context save can leave new peripherals with temporary IDs even after
                    // the parent commits. History callbacks retain these objects and require stable IDs.
                    let peripherals = self.mainManagedObjectContext.insertedObjects.filter { $0 is BLEPeripheral && $0.objectID.isTemporaryID }
                    if !peripherals.isEmpty {
                        try self.mainManagedObjectContext.obtainPermanentIDs(for: Array(peripherals))
                    }
                    try self.mainManagedObjectContext.save()
                }
            } catch {
                mainContextSaveSucceeded = false
                trace("in savechanges,  Unable to Save Changes of Main Managed Object Context, error.localizedDescription  = %{public}@", log: log, category: ConstantsLog.categoryCoreDataManager, type: .info, error.localizedDescription)
                
                let error = error as NSError
                for (key,errors) in error.userInfo {
                    if key == "NSDetailedErrors" {
                        if let errors = (errors as? NSArray) {
                            for error in errors {
                                if let error = (error as? NSError) {
                                    
                                    trace("   error.localizedDescription = %{public}@", log: log, category: ConstantsLog.categoryCoreDataManager, type: .info, error.localizedDescription)
                                    
                                }
                            }
                            
                        }
                    }
                }
            }
        }
        
        privateManagedObjectContext.perform {
            
            do {
                if self.privateManagedObjectContext.hasChanges {
                    try self.privateManagedObjectContext.save()
                }
            } catch {
                trace("in savechanges,  Unable to Save Changes of Private Managed Object Context, error.localizedDescription  = %{public}@", log: self.log, category: ConstantsLog.categoryCoreDataManager, type: .info, error.localizedDescription)
            }
            
        }

        return mainContextSaveSucceeded
    }

    /// Saves both managed-object contexts before returning so durability-sensitive writes have
    /// reached the persistent store rather than only the in-memory parent context.
    ///
    /// The normal save path intentionally leaves the private-context save asynchronous. Callers
    /// should use this bounded synchronous path only when losing the process immediately after the
    /// write would lose user-visible state, such as a sparse battery observation received shortly
    /// before a development build replaces the running app.
    @discardableResult
    func saveChangesSynchronously() -> Bool {
        var saveSucceeded = true

        mainManagedObjectContext.performAndWait {
            do {
                if self.mainManagedObjectContext.hasChanges {
                    // A child-context save can leave new peripherals with temporary IDs even after
                    // the parent commits. History callbacks retain these objects and require stable IDs.
                    let peripherals = self.mainManagedObjectContext.insertedObjects.filter { $0 is BLEPeripheral && $0.objectID.isTemporaryID }
                    if !peripherals.isEmpty {
                        try self.mainManagedObjectContext.obtainPermanentIDs(for: Array(peripherals))
                    }
                    try self.mainManagedObjectContext.save()
                }
            } catch {
                saveSucceeded = false
                trace("in saveChangesSynchronously, failed to save main context: %{public}@", log: self.log, category: ConstantsLog.categoryCoreDataManager, type: .error, error.localizedDescription)
            }
        }

        guard saveSucceeded else { return false }

        privateManagedObjectContext.performAndWait {
            do {
                if self.privateManagedObjectContext.hasChanges {
                    try self.privateManagedObjectContext.save()
                }
            } catch {
                saveSucceeded = false
                trace("in saveChangesSynchronously, failed to save private context: %{public}@", log: self.log, category: ConstantsLog.categoryCoreDataManager, type: .error, error.localizedDescription)
            }
        }

        return saveSucceeded
    }
    
    /// Saves an import directly to the store before updating the app contexts.
    @MainActor
    func saveTreatmentImport<Result>(_ changes: (NSManagedObjectContext) throws -> Result) throws -> Result {
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = persistentStoreCoordinator

        let (result, save): (Result, Notification?) = try context.performAndWait {
            let result = try changes(context)
            guard context.hasChanges else { return (result, nil) }

            var save: Notification?
            let observation = NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave, object: context)
                .sink { save = $0 }
            try withExtendedLifetime(observation) { try context.save() }
            return (result, save)
        }

        if let save {
            // Merge into the parent first so the main context refreshes from the saved values.
            // Core Data accepts this notification across queues. Only the merge API reads it.
            nonisolated(unsafe) let notification = save
            let writer = privateManagedObjectContext
            writer.performAndWait { writer.mergeChanges(fromContextDidSave: notification) }
            mainManagedObjectContext.mergeChanges(fromContextDidSave: save)
        }
        return result
    }

    /// creates an NSManagedObjectContext with concurrencyType = privateQueueConcurrencyType and parent = mainManagedObjectContext
    public func privateChildManagedObjectContext() -> NSManagedObjectContext {
        // Initialize Managed Object Context
        let managedObjectContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)

        // Configure Managed Object Context
        managedObjectContext.parent = mainManagedObjectContext

        return managedObjectContext
    }

    /// to be used when app terminates, difference with savechanges is that it calls privateManagedObjectContext.save synchronously
    private func saveChangesAtTermination() {
        
        mainManagedObjectContext.performAndWait {
            do {
                if self.mainManagedObjectContext.hasChanges {
                    try self.mainManagedObjectContext.save()
                }
            } catch {
                trace("in saveChangesAtTermination,  Unable to Save Changes of Main Managed Object Context, error.localizedDescription  = %{public}@", log: log, category: ConstantsLog.categoryCoreDataManager, type: .info, error.localizedDescription)
            }
        }
        
        privateManagedObjectContext.performAndWait {
            if self.privateManagedObjectContext.hasChanges {
                do {
                    try self.privateManagedObjectContext.save()
                } catch {
                    trace("in saveChangesAtTermination, failed to save private context: %{public}@", log: self.log, category: ConstantsLog.categoryCoreDataManager, type: .error, error.localizedDescription)
                }
            }
        }
    }

}
