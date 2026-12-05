//
//  TreatmentNSResponse.swift
//  xdrip
//
//  Created by Eduardo Pietre on 11/01/22.
//  Copyright © 2022 Johan Degraeve. All rights reserved.
//

import Foundation
import CoreData

/// Class that represents the Nightscout response for adding a single new treatment.
///
/// NS API docs states:
/// "The client should not create the identifier, the server automatically assigns it when the document is inserted."
public struct TreatmentNSResponse {
    
    /// id received from Nightscout , incusive the extension "-insulin", "-carbs" or "-exercise"
	public let id: String
    
	public let createdAt: Date
    
    /// - eventType either insulin, carbs or exercise
    /// - only used internally in the app
	public let eventType: TreatmentType
    
    /// - eventType received from Nightscout (for downloaded treatments) or uploaded to Nightscout (for treatments created in xdrip4ios)
    public let nightscoutEventType: String?
	
    public let value: Double
    
    public let valueSecondary: Double?
    
    public let enteredBy: String?

    public let notes: String?
    
	/// Takes a NSDictionary from nightscout response and returns an array TreatmentNSResponse. Can be more than one, eg Nightscout treatment of type 'Snack Bolus' could contain an insulin value and a carbs value
    ///
    /// id will be the id retrieved from nightscout + "-insulin", "-carbs", "-exercise", according to treatment type
    public static func fromNightscout(dictionary: NSDictionary) -> [TreatmentNSResponse] {
        
        var treatmentNSResponses: [TreatmentNSResponse] = []
        
        // we need this to be optional in case the created_at string cannot be transformed successfully into a valid date
        var nightscoutDate: Date?
        
        if let createdAt = dictionary["created_at"] as? String {
            // let's check which date format is return by Nightscout and deal with it accordingly
            // if the date string contains a decimal point, then it must contain milliseconds
            // if we don't take this into account, .date(from: string) will be returned as nil if the milliseconds (.SSS) are missing
            if createdAt.contains(".") {
                // this is the way Loop, FreeAPS (Loop), OpenAPS and FreeAPS X store the created_at date/time
                nightscoutDate = ISO8601DateFormatter.withFractionalSeconds.date(from: createdAt)
            } else {
                // and AndroidAPS stores it without milliseconds
                nightscoutDate = ISO8601DateFormatter.withoutFractionalSeconds.date(from: createdAt)
            }
        }
        
        // first check that _id exists and that created_at was successfully converted into a Date
		if let id = dictionary["_id"] as? String, let date = nightscoutDate {
			
            // retrieve nightscoutEventType from the nightscout response
            // if not present then it's set to nil (it should be present)
            let nightscoutEventType: String? = dictionary["eventType"] as? String
            
            let enteredBy: String? = dictionary["enteredBy"] as? String
            
            // Recognise our envelope before expanding numeric Nightscout fields. One basal Note
            // must become exactly one injection, with no duplicate Note or active-insulin record.
            if nightscoutEventType?.caseInsensitiveCompare(ConstantsNightscout.noteEventType) == .orderedSame,
               let payload = BasalInjectionPayload.decode(from: dictionary["notes"] as? String) {
                return [TreatmentNSResponse(id: id + TreatmentType.BasalInjection.idExtension(), createdAt: date, eventType: .BasalInjection, nightscoutEventType: ConstantsNightscout.noteEventType, value: payload.units, valueSecondary: nil, enteredBy: enteredBy, notes: payload.insulinDescription.toNilIfLength0())]
            }

            if let carbs = dictionary["carbs"] as? Double {
                
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.Carbs.idExtension(), createdAt: date, eventType: .Carbs, nightscoutEventType: nightscoutEventType, value: carbs, valueSecondary: nil, enteredBy: enteredBy, notes: nil))
                
            }
            
            if let insulin = dictionary["insulin"] as? Double {
                let notes = bolusNotes(dictionary["notes"] as? String, eventType: nightscoutEventType)
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.Insulin.idExtension(), createdAt: date, eventType: .Insulin, nightscoutEventType: nightscoutEventType, value: insulin, valueSecondary: nil, enteredBy: enteredBy, notes: notes))
            }
            
            if nightscoutEventType == "Exercise", let duration = dictionary["duration"] as? Double {
                    
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.Carbs.idExtension(), createdAt: date, eventType: .Exercise, nightscoutEventType: nightscoutEventType, value: duration, valueSecondary: nil, enteredBy: enteredBy, notes: nil))
                
            }
            
            if let glucose = dictionary["glucose"] as? Double, let units = dictionary["units"] as? String {
                
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.BgCheck.idExtension(), createdAt: date, eventType: .BgCheck, nightscoutEventType: nightscoutEventType, value: units == "mg/dl" ? glucose : glucose.mmolToMgdl(), valueSecondary: nil, enteredBy: enteredBy, notes: nil))
                
            }
            
            if let rate = dictionary["rate"] as? Double, let duration = dictionary["duration"] as? Double {
                
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.Basal.idExtension(), createdAt: date, eventType: .Basal, nightscoutEventType: nightscoutEventType, value: rate, valueSecondary: duration, enteredBy: enteredBy, notes: nil))
                
            }
            
            if nightscoutEventType == "Site Change" {
                    
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.SiteChange.idExtension(), createdAt: date, eventType: .SiteChange, nightscoutEventType: nightscoutEventType, value: 0, valueSecondary: nil, enteredBy: enteredBy, notes: nil))
                
            }
            
            if nightscoutEventType == "Sensor Start" {
                    
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.SensorStart.idExtension(), createdAt: date, eventType: .SensorStart, nightscoutEventType: nightscoutEventType, value: 0, valueSecondary: nil, enteredBy: enteredBy, notes: nil))
                
            }
            
            if nightscoutEventType == "Pump Battery Change" {
                    
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.PumpBatteryChange.idExtension(), createdAt: date, eventType: .PumpBatteryChange, nightscoutEventType: nightscoutEventType, value: 0, valueSecondary: nil, enteredBy: enteredBy, notes: nil))
                
            }

            if nightscoutEventType == ConstantsNightscout.noteEventType, let notes = dictionary["notes"] as? String, !notes.isEmpty {
                treatmentNSResponses.append(TreatmentNSResponse(id: id + TreatmentType.Note.idExtension(), createdAt: date, eventType: .Note, nightscoutEventType: nightscoutEventType, value: 0, valueSecondary: nil, enteredBy: enteredBy, notes: notes))
            }
            
		}
        
		return treatmentNSResponses
        
	}
	
	/// Instantiates multiples TreatmentNSResponse from a NSArray of NSDictionary.
	public static func arrayFromNSArray(_ array: NSArray) -> [TreatmentNSResponse] {
        
		var responses: [TreatmentNSResponse] = []

		for element in array {
			if let dictionary = element as? NSDictionary {
                
                responses.append(contentsOf: TreatmentNSResponse.fromNightscout(dictionary: dictionary))
                
			}
		}
		
		return responses
        
	}
	
	/// Instantiates multiples TreatmentNSResponse from Data response.
    ///
	/// JSONSerialization may throw an exception.
	public static func arrayFromData(_ data: Data?) throws -> [TreatmentNSResponse]? {
        
		if let data = data, let array = try JSONSerialization.jsonObject(with: data, options: []) as? NSArray {
			
			return TreatmentNSResponse.arrayFromNSArray(array)
            
		}
		
		return nil
        
	}
	
    static func bolusNotes(_ notes: String?, eventType: String?) -> String? {
        guard eventType?.caseInsensitiveCompare(ConstantsNightscout.noteEventType) != .orderedSame else { return nil }
        return notes?.toNilIfLength0()
    }

	/// Compares this TreatmentNSResponse to a given TreatmentEntry
	public func matchesTreatmentEntry(_ entry: TreatmentEntry) -> Bool {
        
        return entry.date.toMillisecondsAsInt64() == self.createdAt.toMillisecondsAsInt64()
            && entry.treatmentType == self.eventType
            && entry.value == self.value
            && entry.valueSecondary == (self.valueSecondary ?? 0)
            && entry.notesForNightscoutSync == self.notes
        
	}
	
	/// Converts self (TreatmentNSResponse) to TreatmentEntry and creates a TreatmentEntry
    ///
	/// Be extra carefull when creating new TreatmentEntry, will create the new entry in CoreData but does not save in CoreData
	public func asNewTreatmentEntry(nsManagedObjectContext: NSManagedObjectContext) -> TreatmentEntry? {
        
        return TreatmentEntry(id: id, date: createdAt, value: value, valueSecondary: valueSecondary ?? 0, treatmentType: eventType, nightscoutEventType: nightscoutEventType, enteredBy: enteredBy, notes: notes, nsManagedObjectContext: nsManagedObjectContext)
        
	}
	
}
