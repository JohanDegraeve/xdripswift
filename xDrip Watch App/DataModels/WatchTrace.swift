//
//  WatchTrace.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 13/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Provides the Watch implementation of the trace functions used by shared transmitter sources.

import Foundation
import os

// Shared transmitters call the stock trace interface. The Watch sends developer traces to OSLog.
func trace(
    _ message: StaticString,
    log: OSLog,
    category: String,
    type: OSLogType,
    troubleshooting _: TroubleshootingLogEntry? = nil,
    _ args: CVarArg...
) {
    let template = String(describing: message)
    let format = template.replacingOccurrences(of: "%{public}", with: "%")
    let detail = String(format: format, arguments: args)
    if category == ConstantsLog.categoryCGMG7 {
        os_log("G7 Watch auth: %{public}@", log: log, type: type, detail)
    } else {
        os_log("%{public}@: %{public}@", log: log, type: type, category, detail)
    }
    WatchTrace.notifyObserver(category: category, template: template)
}

enum WatchTrace {
    private static let observerKey = "xDrip.WatchTrace.observer"

    /// Delivers trace categories and raw format templates on this thread during the synchronous operation.
    static func withObserver(_ receive: @escaping (String, String) -> Void, during operation: () -> Void) {
        let dictionary = Thread.current.threadDictionary
        let previousObserver = dictionary[observerKey]
        dictionary[observerKey] = Observer(receive)
        defer { dictionary[observerKey] = previousObserver }
        operation()
    }

    fileprivate static func notifyObserver(category: String, template: String) {
        let observer = Thread.current.threadDictionary[observerKey] as? Observer
        observer?.receive(category, template)
    }

    private final class Observer: NSObject {
        let receive: (String, String) -> Void

        init(_ receive: @escaping (String, String) -> Void) {
            self.receive = receive
        }
    }
}
