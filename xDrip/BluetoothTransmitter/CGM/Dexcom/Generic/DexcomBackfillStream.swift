//
//  DexcomBackfillStream.swift
//  xDrip
//
//  Created by Ivan Skoryk on 02.11.2020.
//  Copyright © 2020 Faifly. All rights reserved.
//

import Foundation

final class DexcomBackfillStream {
    struct BackFill {
        let glucose: Int
        let trend: Int
        let dexTime: Int
        let state: UInt8
    }
    
    private var data = Data()
    private var lastSequence = 0
    // The four-byte stream header occurs only once, even if a decode ends mid-record.
    private var nextRecordOffset = 4
    
    func push(_ packet: Data) {
        guard packet.count >= 2, Int(packet[packet.startIndex]) == lastSequence + 1 else { return }
        lastSequence += 1
        data.append(contentsOf: packet.dropFirst(2).prefix(1000 - data.count))
    }
    
    func decode() -> [BackFill] {
        var backfills: [BackFill] = []
        let recordSize = 8
        
        while nextRecordOffset + recordSize <= data.count {
            let offset = nextRecordOffset
            nextRecordOffset += recordSize
            let type = data[offset + 6]
            guard let state = DexcomAlgorithmState(rawValue: type), state == .okay || state == .needsCalibration else { continue }
            
            let dexTime = Data(data[offset ..< offset + 4]).to(UInt32.self)
            guard dexTime != 0 else { continue }
            let glucose = Data(data[offset + 4 ..< offset + 6]).to(UInt16.self)
            backfills.append(BackFill(glucose: Int(glucose), trend: Int(data[offset + 7]), dexTime: Int(dexTime), state: type))
        }
        
        return backfills
    }
}
