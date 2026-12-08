import Foundation
import os
import Contacts

class ContactImageManager: NSObject {
    // Store the identifier key for UserDefaults
    private let contactIdentifierKey = "ContactImageManager.contactIdentifier"
    
    // Store the identifier key of the time in range contact for UserDefaults
    private let timeInRangeContactIdentifierKey = "ContactImageManager.timeInRangeContactIdentifier"
    
    // MARK: - private properties
    
    /// CoreDataManager to use
    private let coreDataManager:CoreDataManager
    
    /// BgReadingsAccessor instance
    private let bgReadingsAccessor:BgReadingsAccessor
    
    /// StatisticsManager instance, used to calculate the time in range shown in the second contact
    private let statisticsManager: StatisticsManager
    
    /// timestamp of the last time in range contact update, used for throttling
    private var lastTimeInRangeUpdate: Date?
    
    /// for logging
    private var log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryContactImageManager)
    
    private var queue = DispatchQueue(label: "PhoneContactUpdater")
    
    /// minimum delay between two updates triggered by settings changes or the fallback timer
    private let minimumUpdateDelay: TimeInterval = 3.0
    
    private lazy var debouncer = Debouncer(delay: minimumUpdateDelay)
    
    private var workItem: DispatchWorkItem?
    
    /// to work with contacts
    let contactStore = CNContactStore()
    
    // MARK: - initializer
    
    init(coreDataManager: CoreDataManager, statisticsManager: StatisticsManager) {
        self.coreDataManager = coreDataManager
        self.statisticsManager = statisticsManager
        self.bgReadingsAccessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        
        super.init()
        
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.enableContactImage.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.displayTrendInContactImage.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.useHighContrastContactImage.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.contactImageUpdateIntervalInMinutes.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.enableContactImageTimeInRange.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.bloodGlucoseUnitIsMgDl.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.isMaster.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.followerBackgroundKeepAliveType.rawValue, options: .new, context: nil)
    }
    
    deinit {
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.enableContactImage.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.displayTrendInContactImage.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.useHighContrastContactImage.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.contactImageUpdateIntervalInMinutes.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.enableContactImageTimeInRange.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.bloodGlucoseUnitIsMgDl.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.isMaster.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.followerBackgroundKeepAliveType.rawValue)
        workItem?.cancel()
    }
    
    // MARK: - public functions
    
    /// process new readings
    /// - new readings are throttled to the user's contact image update interval (1...5 minutes)
    /// - the time in range contact is throttled to ConstantsContactImage.timeInRangeUpdateInterval
    public func processNewReading() {
        updateContact(minimumInterval: TimeInterval(UserDefaults.standard.contactImageUpdateIntervalInMinutes * 60))
        updateTimeInRangeContact()
    }
    
    // MARK: - overriden functions
    
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        guard let keyPath = keyPath else { return }
        if let keyPathEnum = UserDefaults.Key(rawValue: keyPath) {
            evaluateUserDefaultsChange(keyPathEnum: keyPathEnum)
        }
    }
    
    // MARK: - private functions
    
    /// used by observevalue for UserDefaults.Key
    private func evaluateUserDefaultsChange(keyPathEnum: UserDefaults.Key) {
        updateContact()
        updateTimeInRangeContact(force: true)
    }
    
    /// this function will perform the following actions:
    /// - first check that it should do something and the user has given access/authorization to the app to work with the device contacts
    /// - create an image view based upon the recent glucose value(s)
    /// - check if a valid contact (with the same name as the app) exists. If so, update it with a png image of the image view
    /// - if a valid contact doesn't yet exist, create one with the app name and add a png image of the image view
    /// - schedule a 5-6 minute timer to repeat the above (just in case the function isn't updated again by the root view controller)
    /// - parameter minimumInterval: minimum time since the previous update before the contact is updated again. Readings received in between are coalesced and the latest one is rendered when the interval has elapsed
    private func updateContact(minimumInterval: TimeInterval? = nil) {
        guard UserDefaults.standard.enableContactImage else { return }
        // make sure we're in master mode OR in (follower mode WITHOUT keep-alive disabled)
        guard UserDefaults.standard.isMaster || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType != .disabled) else { return }
        
        debouncer.debounce(delay: minimumInterval ?? minimumUpdateDelay) {
            self.workItem?.cancel()
            self.workItem = nil
            
            let status = CNContactStore.authorizationStatus(for: .contacts)
            if status == .notDetermined {
                self.contactStore.requestAccess(for: .contacts) { granted, error in
                    DispatchQueue.main.async {
                        if granted {
                            self.updateContact() // try again now that we have permission
                        } else {
                            trace("in updateContact, user denied contacts access (requestAccess)", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, troubleshooting: .detailed(.integration(name: .contactImage, activity: .permissionDenied)))
                            if UserDefaults.standard.enableContactImage {
                                UserDefaults.standard.enableContactImage = false
                            }
                        }
                    }
                }
                return
            }
            
            guard status == .authorized else {
                // if it isn't, and the user has enabled the feature, then disable it
                if UserDefaults.standard.enableContactImage {
                    trace("in updateContact, access to contacts is not authorized so setting enableContactImage to false", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .info, troubleshooting: .detailed(.integration(name: .contactImage, activity: .permissionDenied)))
                    UserDefaults.standard.enableContactImage = false
                }
                return
            }
            
            // create a contact image view
            // get 2 last Readings, with a calculatedValue
            let lastReading = self.bgReadingsAccessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4.0)
            var contactImageView: ContactImageRenderer
            
            // disable the image (show "OFF") if the function is disabled or if the user is in follower mode with background keep-alive disabled
            // as otherwise it would always be out of date
            let disableContactImage: Bool = !UserDefaults.standard.enableContactImage || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType == .disabled)
            
            if lastReading.count > 0  {
                let valueIsUpToDate = abs(lastReading[0].timeStamp.timeIntervalSinceNow) < 7 * 60
                
                contactImageView = ContactImageRenderer(bgValue: lastReading[0].finalValue, isMgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl, slopeArrow: UserDefaults.standard.displayTrendInContactImage ? lastReading[0].slopeArrow() : "", bgRangeDescription: lastReading[0].bgRangeDescription(), valueIsUpToDate: valueIsUpToDate, useHighContrastContactImage: UserDefaults.standard.useHighContrastContactImage, disableContactImage:  disableContactImage)
                
                // schedule an update in 5 min 15 seconds - if no new data is received until then, the empty value will get rendered into the contact (this update will be canceled if new data is received)
                self.workItem = DispatchWorkItem { [weak manager = self] in
                    guard let manager = manager else { return }
                    trace("in updateContact, no updates received for more than 5 minutes", log: manager.log, category: ConstantsLog.categoryContactImageManager, type: .error)
                    manager.updateContact()
                }
                
                DispatchQueue.main.asyncAfter(deadline: .now() + (5 * 60) + 15, execute: self.workItem!)
            } else {
                // create an 'empty' image view if there is no BG data to show
                contactImageView = ContactImageRenderer(bgValue: 0, isMgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl, slopeArrow: "", bgRangeDescription: .inRange, valueIsUpToDate: false, useHighContrastContactImage: false, disableContactImage:  disableContactImage)
            }

            guard let contactImageData = MainActor.assumeIsolated({ contactImageView.contactImagePNGData() }) else {
                trace("in updateContact, failed to render contact image data", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, troubleshooting: .detailed(.integration(name: .contactImage, activity: .failed)))
                return
            }
            
            var sensorDescription = UserDefaults.standard.activeSensorDescription ?? "Updated"
            if UserDefaults.standard.isMaster {
                // Only the Organization field uses the sensor name. The contact keeps the app name.
                self.coreDataManager.mainManagedObjectContext.performAndWait {
                    let peripheral = BLEPeripheralAccessor(coreDataManager: self.coreDataManager)
                        .getBLEPeripherals()
                        .first(where: { $0.shouldconnect && $0.dexcomG5 != nil })
                    if peripheral?.dexcomG5?.isAnubis == true {
                        sensorDescription = DexcomProductNameResolver.anubisTitle
                    }
                }
            }
            let updatedString = (UserDefaults.standard.isMaster ? sensorDescription : UserDefaults.standard.followerDataSourceType.description) + ": \(Date().formatted(date: .omitted, time: .shortened))"

            if lastReading.count > 0 {
                trace("in updateContact, updating the contact image to %{public}@%{public}@", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .info, lastReading[0].finalValue.mgDlToMmolAndToString(mgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl), UserDefaults.standard.bloodGlucoseUnitIsMgDl ? Texts_Common.mgdl : Texts_Common.mmol)
            } else {
                trace("in updateContact, updating the contact image (no BG data)", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .info)
            }

            // we're going to use the app name as the given name of the contact we want to use/create/update
            self.saveContactImage(givenName: ConstantsHomeView.applicationName, identifierKey: self.contactIdentifierKey, imageData: contactImageData, organizationName: updatedString)
        }
    }
    
    /// updates the second contact with the time in range of the last 24 hours
    /// - throttled to ConstantsContactImage.timeInRangeUpdateInterval as the 24h TIR changes slowly
    /// - parameter force: if true, ignore the throttling (used when a setting changes)
    private func updateTimeInRangeContact(force: Bool = false) {
        guard UserDefaults.standard.enableContactImage, UserDefaults.standard.enableContactImageTimeInRange else { return }
        // make sure we're in master mode OR in (follower mode WITHOUT keep-alive disabled)
        guard UserDefaults.standard.isMaster || UserDefaults.standard.followerBackgroundKeepAliveType != .disabled else { return }
        // authorization is requested by updateContact, so just check it here
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return }
        
        if !force, let lastTimeInRangeUpdate, Date().timeIntervalSince(lastTimeInRangeUpdate) < ConstantsContactImage.timeInRangeUpdateInterval { return }
        lastTimeInRangeUpdate = Date()
        
        // callback is called on the main thread
        statisticsManager.calculateStatistics(fromDate: Date(timeIntervalSinceNow: -24 * 3600)) { [weak self] statistics in
            guard let self else { return }
            
            // the statistics are all zero if there are no readings in the period
            let hasData = statistics.averageStatisticValue > 0
            let contactImageView = ContactImageTimeInRangeRenderer(timeInRangePercentage: hasData ? statistics.inRangeStatisticValue : nil, useHighContrastContactImage: UserDefaults.standard.useHighContrastContactImage, disableContactImage: false)
            
            guard let contactImageData = MainActor.assumeIsolated({ contactImageView.contactImagePNGData() }) else {
                trace("in updateTimeInRangeContact, failed to render contact image data", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, troubleshooting: .detailed(.integration(name: .contactImage, activity: .failed)))
                return
            }
            
            trace("in updateTimeInRangeContact, updating the time in range contact image to %{public}@%%", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .info, hasData ? Int(statistics.inRangeStatisticValue.rounded()).description : "--")
            
            let updatedString = "TIR 24h: \(Date().formatted(date: .omitted, time: .shortened))"
            
            self.saveContactImage(givenName: ConstantsContactImage.timeInRangeContactName, identifierKey: self.timeInRangeContactIdentifierKey, imageData: contactImageData, organizationName: updatedString)
        }
    }
    
    /// finds the contact and updates its image and organization name, or creates the contact if it doesn't exist yet
    /// - first tries the identifier stored in UserDefaults, then the exact given name, otherwise creates a new contact
    /// - parameters:
    ///     - givenName: given name of the contact
    ///     - identifierKey: UserDefaults key used to store the contact identifier
    ///     - imageData: png data of the contact image
    ///     - organizationName: text shown in the organization field of the contact
    private func saveContactImage(givenName: String, identifierKey: String, imageData: Data, organizationName: String) {
        let keyToFetch = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey, CNContactImageDataKey] as [CNKeyDescriptor]
        
        // 1) Try identifier match first
        let storedIdentifier = UserDefaults.standard.string(forKey: identifierKey)
        
        if let storedIdentifier = storedIdentifier, !storedIdentifier.isEmpty {
            let identifierPredicate = CNContact.predicateForContacts(withIdentifiers: [storedIdentifier])
            let identifierMatches = (try? self.contactStore.unifiedContacts(matching: identifierPredicate, keysToFetch: keyToFetch)) ?? []
            
            if let identifierMatchedContact = identifierMatches.first {
                if identifierMatchedContact.givenName != givenName {
                    trace("in saveContactImage, stored identifier matched a contact but givenName '%{public}@' did not match '%{public}@'. Updating anyway to preserve contact complication sync.", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, identifierMatchedContact.givenName, givenName)
                }
                
                trace("in saveContactImage, '%{public}@' contact found using stored identifier. Updating.", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .info, givenName)
                
                let saveRequest = CNSaveRequest()
                guard let mutableContact = identifierMatchedContact.mutableCopy() as? CNMutableContact else { return }
                mutableContact.imageData = imageData
                mutableContact.organizationName = organizationName
                saveRequest.update(mutableContact)
                self.executeSaveRequest(saveRequest: saveRequest)
                
                // Re-store identifier to keep the fast path stable
                UserDefaults.standard.set(identifierMatchedContact.identifier, forKey: identifierKey)
                
                return
            } else {
                trace("in saveContactImage, no contact found for stored identifier '%{public}@'. Falling back to name search.", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, storedIdentifier)
            }
        } else {
            trace("in saveContactImage, no stored contact identifier (or empty) for '%{public}@'. Falling back to name search.", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .info, givenName)
        }
        
        // 2) Fallback: match by given name
        // predicateForContacts(matchingName:) is not an exact match (the app name also matches the time in range contact), so filter on the exact given name
        let namePredicate = CNContact.predicateForContacts(matchingName: givenName)
        let nameMatches = ((try? self.contactStore.unifiedContacts(matching: namePredicate, keysToFetch: keyToFetch)) ?? []).filter { $0.givenName == givenName }
        
        if let nameMatchedContact = nameMatches.first {
            if nameMatches.count > 1 {
                trace("in saveContactImage, found %{public}d contacts matching '%{public}@'. Updating the first and leaving duplicates untouched.", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, nameMatches.count, givenName)
            } else {
                trace("in saveContactImage, '%{public}@' contact found using name. Updating.", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .info, givenName)
            }
            
            let saveRequest = CNSaveRequest()
            
            guard let mutableContact = nameMatchedContact.mutableCopy() as? CNMutableContact else { return }
            mutableContact.imageData = imageData
            mutableContact.organizationName = organizationName
            saveRequest.update(mutableContact)
            
            self.executeSaveRequest(saveRequest: saveRequest)
            
            // Store identifier for future updates (this is a real identifier from an existing unified contact)
            UserDefaults.standard.set(nameMatchedContact.identifier, forKey: identifierKey)
            
            return
        }
        
        // 3) No match by identifier or name: create a new contact
        trace("in saveContactImage, no existing contact found. Creating a new contact called '%{public}@'", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .info, givenName)
        
        let contactToCreate = CNMutableContact()
        contactToCreate.givenName = givenName
        contactToCreate.imageData = imageData
        contactToCreate.organizationName = organizationName
        
        let saveRequest = CNSaveRequest()
        saveRequest.add(contactToCreate, toContainerWithIdentifier: nil)
        self.executeSaveRequest(saveRequest: saveRequest)
        
        // After creating, fetch by name once and store the resulting identifier (avoid storing empty identifier before save)
        let postCreateMatches = ((try? self.contactStore.unifiedContacts(matching: namePredicate, keysToFetch: keyToFetch)) ?? []).filter { $0.givenName == givenName }
        if let postCreateContact = postCreateMatches.first {
            UserDefaults.standard.set(postCreateContact.identifier, forKey: identifierKey)
            
            if postCreateMatches.count > 1 {
                // If duplicates exist even after create, clean them up on the next cycle
                trace("in saveContactImage, after creating contact found %{public}d matches for '%{public}@'. Duplicates may exist.", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, postCreateMatches.count, givenName)
            }
        } else {
            trace("in saveContactImage, after creating contact could not re-fetch '%{public}@' by name to store identifier.", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, givenName)
        }
    }
    
    
    private func executeSaveRequest(saveRequest: CNSaveRequest) {
        // now execute the saveRequest - to delete the existing contact
        do {
            try self.contactStore.execute(saveRequest)
            trace("in executeSaveRequest, contact image updated", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .debug, troubleshooting: .detailed(.integration(name: .contactImage, activity: .succeeded(itemCount: nil))))
        } catch let error as NSError {
            var details: String?
            
            if error.domain == CNErrorDomain {
                switch error.code {
                case CNError.authorizationDenied.rawValue:
                    details = "Authorization denied"
                case CNError.communicationError.rawValue:
                    details = "Communication error"
                case CNError.insertedRecordAlreadyExists.rawValue:
                    details = "Record already exists"
                case CNError.dataAccessError.rawValue:
                    details = "Data access error"
                default:
                    details = "Code \(error.code)"
                }
            }
            trace("in executeSaveRequest, failed to update/add/delete the contact - %{public}@: %{public}@", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, troubleshooting: .detailed(.integration(name: .contactImage, activity: .failed)), details ?? "no details", error.localizedDescription)
        } catch {
            trace("in executeSaveRequest, failed to update/add/delete the contact: %{public}@", log: self.log, category: ConstantsLog.categoryContactImageManager, type: .error, troubleshooting: .detailed(.integration(name: .contactImage, activity: .failed)), error.localizedDescription)
        }
    }
}

extension ContactImageManager {
    class Debouncer {
        private var workItem: DispatchWorkItem?
        private let queue: DispatchQueue
        private let delay: TimeInterval
        private var lastExecutedAt: Date?
        
        init(delay: TimeInterval, queue: DispatchQueue = DispatchQueue.main) {
            self.delay = delay
            self.queue = queue
        }
        
        /// - parameter delay: overrides the default delay for this call
        func debounce(delay: TimeInterval? = nil, _ block: @escaping () -> Void) {
            let delay = delay ?? self.delay
            
            workItem?.cancel()
            
            let workItem = DispatchWorkItem(block: {
                block()
                
                self.lastExecutedAt = .now
            })
            
            self.workItem = workItem
            
            let thisDelay: TimeInterval
            
            if lastExecutedAt == nil {
                thisDelay = 0
            } else {
                let sinceLast = Date.now.timeIntervalSince(lastExecutedAt!)
                
                if sinceLast > delay {
                    thisDelay = 0
                } else {
                    thisDelay = delay - sinceLast
                }
            }
            
            queue.asyncAfter(deadline: .now() + thisDelay, execute: workItem)
        }
    }
}
