//
//  DexcomG7WatchAuthSupport.swift
//  xDrip Watch App
//
//  Created by Paul Plant on 13/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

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
    let format = String(describing: message).replacingOccurrences(of: "%{public}", with: "%")
    let detail = String(format: format, arguments: args)
    if category == ConstantsLog.categoryCGMG7 {
        os_log("G7 Watch auth: %{public}@", log: log, type: type, detail)
    } else {
        os_log("%{public}@: %{public}@", log: log, type: type, category, detail)
    }
}
