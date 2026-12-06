import Combine
import Foundation

@MainActor
final class GestaltViewModel: ObservableObject {
    @Published var plist: GestaltPlist?
    @Published var isDirty = false
    @Published var isBusy = false
    @Published var notice: GestaltNotice?
    @Published private(set) var hasAttemptedLoad = false
    @Published private(set) var backups: [GestaltBackup] = []
    @Published var selectedTweaks: Set<GestaltTweakID> = []
    @Published var dynamicIslandSubtype: Int?
    @Published var changesModelName = false
    @Published var modelName = ""
    @Published var stagesAIRegion = false
    @Published var regionPresetID: String?
    @Published private(set) var isRespringing = false

    enum Device: Hashable { case iPhone, appleWatch }
    @Published private(set) var selectedDevice: Device = .iPhone
    @Published var isDeviceSelectorExpanded = true
    let watch = WatchConnection()
    private var watchDeviceID: String?
    private var watchSnapshot: Data?
    private var watchGeneration = 0
    private var watchSubscription: AnyCancellable?

    init() {
        watchSubscription = watch.$pairingGeneration.dropFirst().sink { [weak self] _ in
            guard let self, self.selectedDevice == .appleWatch else { return }
            self.watchGeneration += 1
            self.clearStagedChanges()
            self.isDirty = false
            self.plist = nil
            self.watchSnapshot = nil
            self.watchDeviceID = nil
            self.backups = []
        }
    }

    func selectDevice(_ device: Device) {
        guard !isBusy, device != selectedDevice else { return }
        selectedDevice = device
        plist = nil
        isDirty = false
        clearStagedChanges()
        watchSnapshot = nil
        watchDeviceID = nil
        backups = []
        load()
    }

    var deviceContextID: String {
        selectedDevice == .iPhone ? "iPhone" : "AppleWatch-\(watchGeneration)-\(watchDeviceID ?? "unavailable")"
    }

    private func clearStagedChanges() {
        selectedTweaks.removeAll()
        dynamicIslandSubtype = nil
        changesModelName = false
        modelName = ""
        stagesAIRegion = false
        regionPresetID = nil
        selectedWatchTweaks.removeAll()
        watchRegionCode = ""
        watchSalesRegion = ""
        watchResolution = -1
        watchUltraFaceClass = 29
    }

    @Published var selectedWatchTweaks: Set<String> = []
    @Published var watchRegionCode = ""
    @Published var watchSalesRegion = ""
    @Published var watchResolution = -1
    @Published var watchUltraFaceClass = 29

    var watchUltraFaceClassOptions: [Int] {
        guard selectedDevice == .appleWatch, let plist else { return [] }
        return WatchTweakCatalog.ultraFaceClasses(plist: plist, build: watch.build)
    }

    var currentWatchUltraFaceClass: Int? {
        guard selectedDevice == .appleWatch, let plist else { return nil }
        return WatchTweakCatalog.currentUltraFaceClass(plist: plist, build: watch.build)
    }

    private func syncWatchUltraFaceClass() {
        watchUltraFaceClass = currentWatchUltraFaceClass ?? watchUltraFaceClassOptions.first ?? 29
    }

    var supportsWatchFaces: Bool {
        guard selectedDevice == .appleWatch, let plist else { return false }
        return WatchTweakCatalog.faceLayout(plist: plist, build: watch.build) != nil
    }

    private let access = GestaltAccess.shared()

    var aiRegionProfile: AIRegionProfile? {
        plist.flatMap(AIRegionProfile.init(plist:))
    }

    // Devices outside the official Siri AI table only get the manual flags.
    var requiresForcedAIEnable: Bool {
        plist.map { AIRegionProfile(plist: $0) == nil } ?? false
    }

    // Switches show what is already present in MobileGestalt; only the entries
    // that still differ from the file are real pending changes.
    var appliedTweaksFromPlist: Set<GestaltTweakID> {
        guard selectedDevice == .iPhone, let plist else { return [] }
        var applied: Set<GestaltTweakID> = []
        for definition in GestaltTweakCatalog.definitions where definition.isAvailable() {
            let matches = definition.values.allSatisfy { pair in
                Self.valueMatches(plist.cacheExtra[pair.key], pair.value)
            }
            if matches { applied.insert(definition.id) }
        }
        return applied
    }

    var pendingTweaks: Set<GestaltTweakID> {
        guard selectedDevice == .iPhone, let plist else { return selectedTweaks }
        return selectedTweaks.filter { id in
            guard let definition = GestaltTweakCatalog.definition(for: id) else { return true }
            return !definition.values.allSatisfy { pair in
                Self.valueMatches(plist.cacheExtra[pair.key], pair.value)
            }
        }
    }

    // Toggled off: these are still in the file and have to be reverted.
    var pendingRemovals: Set<GestaltTweakID> {
        guard selectedDevice == .iPhone, plist != nil else { return [] }
        return appliedTweaksFromPlist.subtracting(selectedTweaks)
    }

    private var siriAIModeApplied: Bool {
        guard let plist else { return false }
        return Self.valueMatches(plist.cacheExtra["a3n5T9sFtlyQ74NEp9ESxg"], 2)
    }

    private var siriAIModePendingRemoval: Bool {
        stagesAIRegion == false && siriAIModeApplied
    }

    // The temporary identity spoof is what stops Face ID and dictation. It can
    // be removed on its own, keeping Siri AI and the AI settings enabled.
    var isDeviceSpoofed: Bool {
        guard selectedDevice == .iPhone, let plist else { return false }
        return Self.isIdentitySpoofed(plist)
    }

    private static func belongsToThisDevice(_ plist: GestaltPlist) -> Bool {
        plist.cacheExtra["h9jDsbgj7xIVeIQ8S3/X3Q"] as? String == AIRegionProfile.hardwareProductType
    }

    // Face ID stops working as soon as any identity field disagrees with the
    // hardware, with or without the spoof flag: compare all three with the
    // kernel value instead of trusting a flag that other writes can reset.
    private static func isIdentitySpoofed(_ plist: GestaltPlist) -> Bool {
        let hardware = AIRegionProfile.hardwareProductType
        guard !hardware.isEmpty else { return false }
        if let productType = plist.cacheExtra["h9jDsbgj7xIVeIQ8S3/X3Q"] as? String,
           productType != hardware {
            return true
        }
        if let known = SiriAIHardwareIdentity.table[hardware] {
            if let board = plist.cacheExtra["oYicEKzVTz4/CxxE05pEgQ"] as? String,
               board != known.board {
                return true
            }
            if let platform = plist.cacheExtra["5pYKlGnYYBzGvAlIU8RjEQ"] as? String,
               platform != known.platform {
                return true
            }
        }
        return false
    }

    // One line for the Region section: hardware, then what the file holds.
    var deviceIdentitySummary: String? {
        guard selectedDevice == .iPhone, let plist else { return nil }
        let hardware = AIRegionProfile.hardwareProductType
        let productType = plist.cacheExtra["h9jDsbgj7xIVeIQ8S3/X3Q"] as? String ?? "—"
        let board = plist.cacheExtra["oYicEKzVTz4/CxxE05pEgQ"] as? String ?? "—"
        let platform = plist.cacheExtra["5pYKlGnYYBzGvAlIU8RjEQ"] as? String ?? "—"
        return "Hardware: \(hardware) · File: \(productType) / \(board) / \(platform)"
    }

    var hasStagedTweaks: Bool {
        if selectedDevice == .appleWatch { return stagedChangeCount > 0 }
        return !pendingTweaks.isEmpty
            || !pendingRemovals.isEmpty
            || dynamicIslandSubtype != nil
            || (changesModelName && !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            || (stagesAIRegion && !siriAIModeApplied)
            || siriAIModePendingRemoval
            || regionPresetID != nil
    }

    var stagedChangeCount: Int {
        if selectedDevice == .appleWatch {
            return selectedWatchTweaks.count + (watchRegionCode.isEmpty ? 0 : 1)
                + (watchSalesRegion.isEmpty ? 0 : 1) + (watchResolution >= 0 ? 1 : 0)
        }
        return pendingTweaks.count
            + pendingRemovals.count
            + (dynamicIslandSubtype == nil || selectedTweaks.contains(.supportsDynamicIsland) ? 0 : 1)
            + (changesModelName ? 1 : 0)
            + (stagesAIRegion && !siriAIModeApplied ? 1 : 0)
            + (siriAIModePendingRemoval ? 1 : 0)
            + (regionPresetID == nil ? 0 : 1)
    }

    func load() {
        guard !isBusy else { return }
        hasAttemptedLoad = true
        if selectedDevice == .appleWatch { loadWatch(); return }
        isBusy = true
        notice = nil

        defer { isBusy = false }
        do {
            try access.connect()
            guard let dictionary = try access.readGestalt() as? [String: Any] else {
                throw GestaltEditError.invalidPlist
            }
            plist = GestaltPlist(dict: dictionary)
            isDirty = false
            syncStagedStateFromPlist()
            refreshBackups()
            // Face ID has to work without asking: a spoof left by an older
            // build is undone as soon as the file is read.
            if let loaded = plist, Self.isIdentitySpoofed(loaded) {
                restoreIdentityKeepingSiriAI()
            }
        } catch {
            plist = nil
            report(error)
        }
    }

    // The switches only ever reflected the staged selection, so every tweak
    // looked disabled again after applying. Rebuild the selection from the
    // values that are actually present in MobileGestalt.
    func syncStagedStateFromPlist() {
        guard selectedDevice == .iPhone, plist != nil else { return }
        selectedTweaks = appliedTweaksFromPlist
        stagesAIRegion = siriAIModeApplied
    }

    private static func valueMatches(_ stored: Any?, _ expected: Any) -> Bool {
        switch (stored, expected) {
        case let (lhs as NSNumber, rhs as NSNumber):
            return lhs == rhs
        case let (lhs as String, rhs as String):
            return lhs == rhs
        case let (lhs as [Int], rhs as [Int]):
            return lhs == rhs
        case let (lhs as NSArray, rhs as NSArray):
            return lhs.isEqual(rhs)
        default:
            return false
        }
    }

    var stagedAIRegionPresetID: String? {
        guard stagesAIRegion, let plist else { return regionPresetID }
        return AIRegionConfiguration.resolve(for: plist).changesRegion ? "LL" : regionPresetID
    }

    func setRegionPreset(_ id: String?) {
        guard !stagesAIRegion else { return }
        regionPresetID = id
    }

    func setTweak(_ id: GestaltTweakID, enabled: Bool) {
        selectedTweaks = GestaltTweakCatalog.selecting(id, enabled: enabled, in: selectedTweaks)
    }

    func setAIRegion(enabled: Bool) {
        stagesAIRegion = enabled
        if enabled {
            regionPresetID = nil
        }
        if enabled, requiresForcedAIEnable {
            notice = GestaltNotice(
                kind: .riskWarning,
                message: String(localized: "This device does not officially support Siri AI. Only the Siri AI flag and the device region are written: the device identity is left untouched, so Face ID keeps working. On unsupported hardware the model download may not start. A backup is created before writing.")
            )
        }
    }

    // Undo only the device-identity spoof, the part that stops Face ID and
    // dictation, and keep SiriMode and every other AI setting enabled.
    func removeDeviceSpoof() {
        guard !isBusy, let current = plist, Self.isIdentitySpoofed(current) else { return }
        restoreIdentityKeepingSiriAI()
    }
    // One button that takes the iPhone back to how it was before this app wrote
    // anything. Every field named by a backup record goes back to its value in
    // the oldest automatic backup, and the identity is always written from the
    // hardware, because that is the part Face ID needs and no recorded change is
    // required for it. Only what this app changed is touched.
    var canRestoreAppChanges: Bool {
        guard selectedDevice == .iPhone, plist != nil else { return false }
        return !((try? appChangeSnapshots()) ?? []).isEmpty
    }

    private func appChangeSnapshots() throws -> [(backup: GestaltBackup, dict: [String: Any])] {
        var result: [(backup: GestaltBackup, dict: [String: Any])] = []
        for backup in try GestaltBackupStore.list() where backup.purpose != .siriAIIdentityRestore {
            guard let data = try? GestaltBackupStore.data(for: backup),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
            result.append((backup, dict))
        }
        return result
    }

    func restoreAppChanges() {
        guard !isBusy, selectedDevice == .iPhone, let current = plist else { return }
        do {
            let snapshots = try appChangeSnapshots()
            let keys = Self.changedKeys(in: snapshots.map { $0.backup })
            var pending = current
            var outcome = GestaltRevertOutcome()
            // The oldest automatic backup is the state before the first write.
            let oldest = snapshots.last?.dict
            let oldestCache = oldest?["CacheExtra"] as? [String: Any] ?? [:]
            for key in keys.cacheKeys {
                if let value = oldestCache[key] {
                    outcome.setCacheValue(.value(value), forKey: key)
                } else {
                    outcome.setCacheValue(.absent, forKey: key)
                }
            }
            for key in keys.topLevelKeys {
                if let value = oldest?[key] {
                    outcome.setTopLevelValue(.value(value), forKey: key)
                } else {
                    outcome.setTopLevelValue(.absent, forKey: key)
                }
            }
            outcome.apply(to: &pending)
            // A stock iPhone has neither Siri AI field, so they are removed when
            // they still hold the values this app writes.
            var aiReset = GestaltRevertOutcome()
            if Self.valueMatches(current.cacheExtra["a3n5T9sFtlyQ74NEp9ESxg"], 2) {
                aiReset.setCacheValue(.absent, forKey: "a3n5T9sFtlyQ74NEp9ESxg")
            }
            if Self.valueMatches(current.cacheExtra["A62OafQ85EJAiiqKn4agtg"], 1) {
                aiReset.setCacheValue(.absent, forKey: "A62OafQ85EJAiiqKn4agtg")
            }
            aiReset.apply(to: &pending)
            // The identity is always written from the kernel and the board and
            // platform table, with or without a recorded change: this is the
            // part Face ID depends on, and old builds left no backup of it.
            let hardware = AIRegionProfile.hardwareProductType
            var identity = GestaltRevertOutcome()
            var written: [String] = []
            if !hardware.isEmpty {
                identity.setCacheValue(.value(hardware), forKey: "h9jDsbgj7xIVeIQ8S3/X3Q")
                written.append(hardware)
                if let known = SiriAIHardwareIdentity.table[hardware] {
                    identity.setCacheValue(.value(known.board), forKey: "oYicEKzVTz4/CxxE05pEgQ")
                    identity.setCacheValue(.value(known.platform), forKey: "5pYKlGnYYBzGvAlIU8RjEQ")
                    written.append(known.board)
                    written.append(known.platform)
                }
            }
            identity.apply(to: &pending)
            let note = String(
                format: String(localized: "Device identity written: %@. Siri AI flags removed. Restart the iPhone now, then open Settings › Face ID & Passcode: if Reset Face ID is available, reset it and set it up again."),
                written.isEmpty ? String(localized: "unknown") : written.joined(separator: " / ")
            )
            save(pending, expectedAIRegion: nil,
                 expectedIdentity: SiriAIIdentityRestore.values(in: pending),
                 source: .restore,
                 actions: [String(localized: "Restore")],
                 note: note) { [weak self] in
                self?.clearStagedChanges()
            }
        } catch {
            report(error)
        }
    }

    // Every field named by a backup record was written by this app at least once.
    private static func changedKeys(in backups: [GestaltBackup]) -> (cacheKeys: Set<String>, topLevelKeys: Set<String>) {
        var cacheKeys: Set<String> = []
        var topLevelKeys: Set<String> = []
        for backup in backups {
            guard let record = backup.record else { continue }
            for change in record.changes {
                if change.path.count == 2, change.path[0] == "CacheExtra" {
                    cacheKeys.insert(change.path[1])
                } else if change.path.count == 1 {
                    topLevelKeys.insert(change.path[0])
                }
            }
        }
        return (cacheKeys, topLevelKeys)
    }

    private func restoreIdentityKeepingSiriAI() {
        guard let current = plist else { return }
        do {
            let snapshots = try originalSnapshots()
            var pending = current
            let identity = try resolveIdentityRevert(current: current, snapshots: snapshots)
            identity.outcome.apply(to: &pending)
            let flag = resolveOriginalValues(
                cacheKeys: ["A62OafQ85EJAiiqKn4agtg"],
                topLevelKeys: [],
                current: current,
                snapshots: snapshots
            )
            if flag.unresolved.isEmpty { flag.apply(to: &pending) }
            let note = identity.complete
                ? String(localized: "Face ID is back: the temporary Siri AI device spoof was removed and the Siri AI settings were kept. Restart the iPhone if Face ID does not answer yet.")
                : String(
                    format: String(localized: "The product type is back to %@, but the board and CPU model could not be recovered and were left unchanged. If Face ID still does not work after restarting, restore a full backup from Restore."),
                    AIRegionProfile.hardwareProductType
                )
            save(pending, expectedAIRegion: nil,
                 expectedIdentity: SiriAIIdentityRestore.values(in: pending),
                 source: .restore,
                 actions: [String(localized: "Remove Device Spoof")],
                 note: note)
        } catch {
            report(error)
        }
    }

    // The snapshot written with two-stage setup is the only complete source of
    // the pre-spoof identity. Setups from earlier builds, or a spoof written by
    // another tool, leave the automatic backups already spoofed, so the kernel
    // product type and the board/platform table have to fill in.
    private func resolveIdentityRevert(
        current: GestaltPlist,
        snapshots: [[String: Any]]
    ) throws -> (outcome: GestaltRevertOutcome, complete: Bool) {
        if let identity = try siriAIIdentitySnapshot(), Self.belongsToThisDevice(identity) {
            var outcome = GestaltRevertOutcome()
            for key in SiriAIIdentityRestore.keys {
                if let value = identity.cacheExtra[key] {
                    outcome.setCacheValue(.value(value), forKey: key)
                } else {
                    outcome.setCacheValue(.absent, forKey: key)
                }
            }
            return (outcome, true)
        }

        var outcome = resolveOriginalValues(
            cacheKeys: SiriAIIdentityRestore.keys,
            topLevelKeys: [],
            current: current,
            snapshots: snapshots
        )
        let productKey = "h9jDsbgj7xIVeIQ8S3/X3Q"
        let productType = AIRegionProfile.hardwareProductType
        if !productType.isEmpty, outcome.unresolved.contains(productKey) {
            outcome.unresolved.remove(productKey)
            outcome.setCacheValue(.value(productType), forKey: productKey)
        }
        if let hardware = SiriAIHardwareIdentity.table[productType] {
            let boardKey = "oYicEKzVTz4/CxxE05pEgQ"
            let platformKey = "5pYKlGnYYBzGvAlIU8RjEQ"
            if outcome.unresolved.contains(boardKey) {
                outcome.unresolved.remove(boardKey)
                outcome.setCacheValue(.value(hardware.board), forKey: boardKey)
            }
            if outcome.unresolved.contains(platformKey) {
                outcome.unresolved.remove(platformKey)
                outcome.setCacheValue(.value(hardware.platform), forKey: platformKey)
            }
        }
        // Whatever is left has no known value; it is simply left untouched.
        let complete = outcome.unresolved.isEmpty
        return (outcome, complete)
    }

    private func siriAIIdentitySnapshot() throws -> GestaltPlist? {
        for backup in try GestaltBackupStore.list() where backup.purpose == .siriAIIdentityRestore {
            guard let data = try? GestaltBackupStore.data(for: backup),
                  let dictionary = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil
                  ) as? [String: Any],
                  dictionary["CacheExtra"] is [String: Any] else { continue }
            return GestaltPlist(dict: dictionary)
        }
        return nil
    }

    private var selectedBackupActions: [String] {
        var actions: [String]
        if selectedDevice == .appleWatch {
            actions = WatchTweakCatalog.definitions.filter { selectedWatchTweaks.contains($0.id) }.map(\.title)
            if !watchRegionCode.isEmpty { actions.append(String(localized: "Region") + ": " + watchRegionCode) }
            if !watchSalesRegion.isEmpty { actions.append(String(localized: "Sales Region") + ": " + watchSalesRegion) }
            if WatchTweakCatalog.resolutions.indices.contains(watchResolution) { actions.append(String(localized: "Resolution")) }
        } else {
            actions = GestaltTweakCatalog.definitions.filter { pendingTweaks.contains($0.id) }.map(\.title)
            actions += GestaltTweakCatalog.definitions.filter { pendingRemovals.contains($0.id) }
                .map { String(format: String(localized: "Disable %@"), $0.title) }
            if dynamicIslandSubtype != nil { actions.append(String(localized: "Dynamic Island")) }
            if changesModelName { actions.append(String(localized: "Model Name")) }
            if let regionPresetID { actions.append(String(localized: "Region") + ": " + regionPresetID) }
            if stagesAIRegion && !siriAIModeApplied { actions.append(String(localized: "Enable Siri AI")) }
            if siriAIModePendingRemoval { actions.append(String(localized: "Disable Siri AI")) }
        }
        return actions
    }

    func applySelectedTweaks() {
        if selectedDevice == .appleWatch { applyWatchTweaks(); return }
        guard !isBusy, let current = plist else { return }
        do {
            var pending = current
            let applied = appliedTweaksFromPlist
            let removals = applied.subtracting(selectedTweaks)
            let disablingSiriAI = siriAIModePendingRemoval
            var snapshots: [[String: Any]]?

            // Revert first: the keys these tweaks wrote go back to the values
            // stored in the automatic pre-write backups.
            if !removals.isEmpty || disablingSiriAI {
                snapshots = try originalSnapshots()
            }
            if !removals.isEmpty {
                var outcome = GestaltRevertOutcome()
                for id in removals {
                    guard let definition = GestaltTweakCatalog.definition(for: id) else { continue }
                    outcome.merge(resolveOriginalValues(
                        cacheKeys: Array(definition.values.keys),
                        topLevelKeys: id == .iPadOS ? ["CacheData"] : [],
                        current: current,
                        snapshots: snapshots ?? []
                    ))
                }
                if !outcome.unresolved.isEmpty {
                    throw GestaltEditError.missingOriginalValues(outcome.unresolved.sorted())
                }
                outcome.apply(to: &pending)
            }
            if disablingSiriAI {
                // Region and model fields are ordinary MobileGestalt values: with
                // no earlier backup they are left exactly as they are.
                var region = resolveOriginalValues(
                    cacheKeys: ["h63QSdBCiT/z0WU6rdQv6Q", "yK+xavymRGZ3xWc1tb8XDg",
                                "zHeENZu+wbg7PUprwNwBWg", "97JDvERpVwO+GHtthIh7hA"],
                    topLevelKeys: [], current: current, snapshots: snapshots ?? []
                )
                region.unresolved.removeAll()
                region.apply(to: &pending)
                // The two Siri AI fields only exist because this app wrote them,
                // so with no earlier value they are removed instead of blocking
                // the switch-off.
                var siriMode = resolveOriginalValues(
                    cacheKeys: ["a3n5T9sFtlyQ74NEp9ESxg"],
                    topLevelKeys: [], current: current, snapshots: snapshots ?? []
                )
                if !siriMode.unresolved.isEmpty {
                    siriMode.unresolved.removeAll()
                    siriMode.setCacheValue(.absent, forKey: "a3n5T9sFtlyQ74NEp9ESxg")
                }
                siriMode.apply(to: &pending)
                var flag = resolveOriginalValues(
                    cacheKeys: ["A62OafQ85EJAiiqKn4agtg"],
                    topLevelKeys: [], current: current, snapshots: snapshots ?? []
                )
                if !flag.unresolved.isEmpty {
                    flag.unresolved.removeAll()
                    flag.setCacheValue(.absent, forKey: "A62OafQ85EJAiiqKn4agtg")
                }
                flag.apply(to: &pending)
                // The identity is separate: its product type comes from the
                // kernel, so a missing pre-spoof backup must not block this.
                // It is only reverted while the spoof is still in place.
                if Self.isIdentitySpoofed(current) {
                    let identity = try resolveIdentityRevert(current: current, snapshots: snapshots ?? [])
                    identity.outcome.apply(to: &pending)
                }
            }

            for id in selectedTweaks {
                guard let definition = GestaltTweakCatalog.definition(for: id) else { continue }
                try pending.apply(definition: definition)
            }
            if let dynamicIslandSubtype {
                try pending.setDynamicIslandSubtype(dynamicIslandSubtype)
            }
            if changesModelName {
                let name = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw GestaltEditError.emptyModelName }
                try pending.setModelName(name)
            }
            if let regionPresetID,
               let region = GestaltRegionPreset.all.first(where: { $0.id == regionPresetID }) {
                pending.apply(region: region)
            }
            var expectedConfiguration: AIRegionConfiguration?
            if stagesAIRegion {
                let configuration = AIRegionConfiguration.resolve(for: pending)
                configuration.apply(to: &pending)
                expectedConfiguration = configuration
            }
            save(pending, expectedAIRegion: expectedConfiguration, actions: selectedBackupActions) { [weak self] in
                self?.dynamicIslandSubtype = nil
                self?.changesModelName = false
                self?.modelName = ""
                self?.regionPresetID = nil
            }
        } catch {
            report(error)
        }
    }

    // Automatic backups are written before every modification, so the newest
    // one that differs from the live value is the state from before the write
    // that produced that value.
    private func originalSnapshots() throws -> [[String: Any]] {
        var result: [[String: Any]] = []
        for backup in try GestaltBackupStore.list(deviceID: selectedDevice == .appleWatch ? watchDeviceID : nil) {
            guard backup.purpose != .siriAIIdentityRestore else { continue }
            guard let data = try? GestaltBackupStore.data(for: backup),
                  let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
            result.append(dictionary)
        }
        return result
    }

    private func resolveOriginalValues(
        cacheKeys: [String],
        topLevelKeys: [String],
        current: GestaltPlist,
        snapshots: [[String: Any]]
    ) -> GestaltRevertOutcome {
        var outcome = GestaltRevertOutcome()
        for key in cacheKeys {
            guard let found = Self.originalValue(
                live: current.cacheExtra[key],
                snapshots: snapshots,
                value: { ($0["CacheExtra"] as? [String: Any])?[key] }
            ) else {
                outcome.unresolved.insert(key)
                continue
            }
            outcome.setCacheValue(found, forKey: key)
        }
        for key in topLevelKeys {
            guard let found = Self.originalValue(
                live: current.dict[key],
                snapshots: snapshots,
                value: { $0[key] }
            ) else {
                outcome.unresolved.insert(key)
                continue
            }
            outcome.setTopLevelValue(found, forKey: key)
        }
        return outcome
    }

    private static func originalValue(
        live: Any?,
        snapshots: [[String: Any]],
        value: ([String: Any]) -> Any?
    ) -> GestaltRevertValue? {
        for snapshot in snapshots {
            let candidate = value(snapshot)
            guard !sameValue(candidate, live) else { continue }
            guard let candidate else { return .absent }
            return .value(candidate)
        }
        return nil
    }

    private static func sameValue(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (nil, _), (_, nil): return false
        default: return serialized(lhs) == serialized(rhs)
        }
    }

    private static func serialized(_ value: Any?) -> Data? {
        guard let value else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: [value], format: .xml, options: 0)
    }

    func applyChanges() {
        guard !isBusy, let plist else { return }
        save(plist, expectedAIRegion: nil)
    }

    func createBackup() {
        guard !isBusy else { return }
        if selectedDevice == .appleWatch { backupWatch(); return }
        isBusy = true
        defer { isBusy = false }
        do {
            try access.connect()
            let data = try access.readGestaltData()
            let backup = try GestaltBackupStore.create(from: data, record: .init(source: .manual, actions: [], changes: []))
            refreshBackups()
            notice = GestaltNotice(
                kind: .backupCreated,
                message: String(
                    format: String(localized: "Saved %@.plist. You can export it from the Backups tab."),
                    backup.name
                )
            )
        } catch {
            report(error)
        }
    }

    func importBackup(from url: URL) {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        guard selectedDevice != .appleWatch || watchDeviceID != nil else {
            report(WatchMGWire.failure(String(localized: "Reload Apple Watch before saving.")))
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        do {
            let data = try Data(contentsOf: url)
            var format = PropertyListSerialization.PropertyListFormat.binary
            guard let dictionary = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: &format
            ) as? [String: Any],
                  dictionary["CacheExtra"] is [String: Any] else {
                throw GestaltEditError.invalidBackup
            }
            let backup = try GestaltBackupStore.create(from: data, deviceID: selectedDevice == .appleWatch ? watchDeviceID : nil, record: .init(source: .imported, actions: [], changes: []))
            refreshBackups()
            notice = GestaltNotice(
                kind: .backupCreated,
                message: String(
                    format: String(localized: "Imported %@ and saved it as %@.plist."),
                    url.lastPathComponent,
                    backup.name
                )
            )
        } catch {
            report(error)
        }
    }

    func restore(_ backup: GestaltBackup) {
        guard !isBusy else { return }
        do {
            let data = try GestaltBackupStore.data(for: backup)
            var format = PropertyListSerialization.PropertyListFormat.binary
            guard let dictionary = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: &format
            ) as? [String: Any] else {
                throw GestaltEditError.invalidBackup
            }
            let snapshot = GestaltPlist(dict: dictionary)
            if backup.purpose == .siriAIIdentityRestore {
                guard selectedDevice == .iPhone,
                      snapshot.dict["CacheExtra"] is [String: Any],
                      let currentDictionary = try access.readGestalt() as? [String: Any] else {
                    throw GestaltEditError.invalidBackup
                }
                let current = GestaltPlist(dict: currentDictionary)
                guard Self.belongsToThisDevice(snapshot) else {
                    throw GestaltEditError.wrongDeviceBackup
                }
                var restored = SiriAIIdentityRestore.restoring(current, from: snapshot)
                let snapshots = (try? originalSnapshots()) ?? []
                let flag = resolveOriginalValues(
                    cacheKeys: ["A62OafQ85EJAiiqKn4agtg"],
                    topLevelKeys: [],
                    current: current,
                    snapshots: snapshots
                )
                if flag.unresolved.isEmpty { flag.apply(to: &restored) }
                save(restored, expectedAIRegion: nil,
                     expectedIdentity: SiriAIIdentityRestore.values(in: snapshot),
                     source: .restore, actions: [String(localized: "Remove Device Spoof")]) { [weak self] in
                    self?.clearStagedChanges()
                }
            } else {
                save(snapshot, expectedAIRegion: nil, source: .restore, actions: [String(localized: "Restore Backup"), backup.name]) { [weak self] in self?.clearStagedChanges() }
            }
        } catch {
            report(error)
        }
    }

    func delete(_ backup: GestaltBackup) {
        do {
            try GestaltBackupStore.delete(backup)
            refreshBackups()
        } catch {
            report(error)
        }
    }

    func refreshBackups() {
        do {
            if selectedDevice == .appleWatch && watchDeviceID == nil { backups = []; return }
            backups = try GestaltBackupStore.list(deviceID: selectedDevice == .appleWatch ? watchDeviceID : nil)
        } catch {
            report(error)
        }
    }

    private func siriAIOriginalIdentity(current: GestaltPlist, configuration: AIRegionConfiguration) throws -> GestaltPlist {
        // Reapplying setup must not replace the real identity baseline with an
        // already-spoofed identity. Prefer the dedicated recovery snapshot.
        guard current.cacheExtra["h9jDsbgj7xIVeIQ8S3/X3Q"] as? String == configuration.spoofedProductType else {
            return current
        }
        let saved = try GestaltBackupStore.list()
        let candidates = saved.filter { $0.purpose == .siriAIIdentityRestore }
            + saved.filter { $0.purpose != .siriAIIdentityRestore }.reversed()
        for backup in candidates {
            guard let data = try? GestaltBackupStore.data(for: backup),
                  let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  dictionary["CacheExtra"] is [String: Any] else { continue }
            let candidate = GestaltPlist(dict: dictionary)
            if SiriAIIdentityRestore.sameDevice(current, candidate),
               candidate.cacheExtra["h9jDsbgj7xIVeIQ8S3/X3Q"] as? String != configuration.spoofedProductType {
                return candidate
            }
        }
        throw GestaltEditError.missingOriginalIdentityBackup
    }

    private func save(
        _ pendingPlist: GestaltPlist,
        expectedAIRegion: AIRegionConfiguration?,
        expectedIdentity: NSDictionary? = nil,
        source: GestaltBackupRecord.Source = .modification,
        actions: [String] = [],
        note: String? = nil,
        completion: (() -> Void)? = nil
    ) {
        if selectedDevice == .appleWatch {
            saveWatch(pendingPlist, source: source, actions: actions, completion: completion)
            return
        }
        isBusy = true
        notice = nil

        do {
            let originalData = try access.readGestaltData()
            let record = try GestaltBackupRecord.modification(from: originalData, to: pendingPlist.dict, source: source, actions: actions)
            let automaticBackup = try GestaltBackupStore.create(from: originalData, record: record)
            if let configuration = expectedAIRegion, configuration.usesTwoStageSetup {
                guard let originalDictionary = try PropertyListSerialization.propertyList(from: originalData, format: nil) as? [String: Any],
                      originalDictionary["CacheExtra"] is [String: Any] else {
                    throw GestaltEditError.invalidPlist
                }
                let original = GestaltPlist(dict: originalDictionary)
                let baseline = try siriAIOriginalIdentity(current: original, configuration: configuration)
                let recovery = SiriAIIdentityRestore.restoring(pendingPlist, from: baseline)
                let recoveryData = try PropertyListSerialization.data(fromPropertyList: recovery.dict, format: .binary, options: 0)
                _ = try GestaltBackupStore.create(from: recoveryData, purpose: .siriAIIdentityRestore,
                    record: try .modification(from: PropertyListSerialization.data(fromPropertyList: pendingPlist.dict, format: .binary, options: 0),
                                              to: recovery.dict, source: .identityRecovery, actions: []))
            }
            try access.saveGestalt(pendingPlist.dict)
            guard let verification = try access.readGestalt() as? [String: Any] else {
                throw GestaltEditError.invalidPlist
            }
            let verifiedPlist = GestaltPlist(dict: verification)
            if let expectedIdentity,
               !expectedIdentity.isEqual(SiriAIIdentityRestore.values(in: verifiedPlist)) {
                throw GestaltEditError.verificationFailed
            }

            if let expectedAIRegion {
                let cacheExtra = verifiedPlist.cacheExtra
                guard AIRegionConfiguration.regionValues(in: verifiedPlist)
                    .isEqual(AIRegionConfiguration.regionValues(in: pendingPlist)) else {
                    throw GestaltEditError.verificationFailed
                }
                if expectedAIRegion.enablesSiriMode,
                   cacheExtra["a3n5T9sFtlyQ74NEp9ESxg"] as? Int != 2 {
                    throw GestaltEditError.verificationFailed
                }
                if expectedAIRegion.requiresDeviceSpoofing {
                    guard cacheExtra["A62OafQ85EJAiiqKn4agtg"] as? Int == 1,
                          cacheExtra["a3n5T9sFtlyQ74NEp9ESxg"] as? Int == 2,
                          cacheExtra["h9jDsbgj7xIVeIQ8S3/X3Q"] as? String == expectedAIRegion.spoofedProductType,
                          cacheExtra["oYicEKzVTz4/CxxE05pEgQ"] as? String == expectedAIRegion.spoofedHardwareModel,
                          cacheExtra["5pYKlGnYYBzGvAlIU8RjEQ"] as? String == expectedAIRegion.spoofedCPUModel else {
                        throw GestaltEditError.verificationFailed
                    }
                }
            }

            if NSDictionary(dictionary: verification).isEqual(to: pendingPlist.dict) {
                try? GestaltBackupStore.markVerified(automaticBackup)
            }
            plist = verifiedPlist
            isDirty = false
            completion?()
            syncStagedStateFromPlist()
            refreshBackups()
            if let note { notice = GestaltNotice(kind: .saved, message: note) }
            isBusy = false
            isRespringing = true
        } catch {
            isDirty = true
            refreshBackups()
            report(error)
            isBusy = false
        }
    }

    private func applyWatchTweaks() {
        guard !isBusy, let plist else { return }
        do {
            var pending = plist
            if !watchRegionCode.isEmpty {
                guard WatchTweakCatalog.regions.contains(where: { $0.1 == watchRegionCode }) else { return }
                pending.setCacheExtra(watchRegionCode, forKey: "h63QSdBCiT/z0WU6rdQv6Q")
            }
            if !watchSalesRegion.isEmpty {
                guard WatchTweakCatalog.regions.contains(where: { $0.2 == watchSalesRegion }) else { return }
                let current = "zHeENZu+wbg7PUprwNwBWg", legacy = "yK+xavymRGZ3xWc1tb8XDg"
                let hasCurrent = pending.cacheExtra[current] != nil, hasLegacy = pending.cacheExtra[legacy] != nil
                if hasCurrent || !hasLegacy { pending.setCacheExtra(watchSalesRegion, forKey: current) }
                if hasLegacy { pending.setCacheExtra(watchSalesRegion, forKey: legacy) }
            }
            // Apply the combined AI preset after manual region selections so
            // enabling it cannot leave a newly selected unsupported MG region.
            pending = try WatchTweakCatalog.apply(selectedWatchTweaks, to: pending, build: watch.build,
                                                  regionIdentifier: watch.regionIdentifier,
                                                  ultraFaceClass: watchUltraFaceClass,
                                                  original: selectedWatchTweaks.contains("ultra") ? try originalWatchCache() : nil,
                                                  hardwareIdentifier: watch.hardwareIdentifier)
            if WatchTweakCatalog.resolutions.indices.contains(watchResolution) {
                let resolution = WatchTweakCatalog.resolutions[watchResolution]
                pending.setCacheExtra(resolution.1, forKey: "g7YQ1Djxh4YiKlEeaoGhzg")
                pending.setCacheExtra(resolution.2, forKey: "OjzOua0LkOegX7pQdgMksw")
            }
            saveWatch(pending, actions: selectedBackupActions) { [weak self] in
                self?.clearStagedChanges()
                self?.syncWatchUltraFaceClass()
            }
        } catch { report(error) }
    }

    private func originalWatchCache() throws -> GestaltPlist {
        // Automatic pre-write backups preserve the state before the first Ultra
        // edit, including across reloads and switching back from class 38.
        if let id = watchDeviceID {
            for backup in try GestaltBackupStore.list(deviceID: id).reversed() {
                guard let data = try? GestaltBackupStore.data(for: backup),
                      let dict = try? WatchMGWire.decode(data) else { continue }
                let candidate = GestaltPlist(dict: dict)
                if WatchTweakCatalog.faceLayout(plist: candidate, build: watch.build) != nil {
                    return candidate
                }
            }
        }
        guard let watchSnapshot else { throw WatchMGWire.failure(String(localized: "Reload Apple Watch before saving.")) }
        return GestaltPlist(dict: try WatchMGWire.decode(watchSnapshot))
    }

    private func loadWatch() {
        isBusy = true
        notice = nil
        let generation = watchGeneration
        Task {
            defer { isBusy = false }
            do {
                let id = try await watch.identify()
                let data = try await watch.read(deviceID: id)
                guard generation == watchGeneration else { return }
                if watchDeviceID != id { clearStagedChanges() }
                watchDeviceID = id
                watchSnapshot = data
                plist = GestaltPlist(dict: try WatchMGWire.decode(data))
                if !selectedWatchTweaks.contains("ultra") { syncWatchUltraFaceClass() }
                isDirty = false
                refreshBackups()
            } catch {
                plist = nil
                watchSnapshot = nil
                report(error)
            }
        }
    }

    private func backupWatch() {
        guard let id = watchDeviceID else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let data = try await watch.read(deviceID: id)
                _ = try GestaltBackupStore.create(from: data, deviceID: id, record: .init(source: .manual, actions: [], changes: []))
                refreshBackups()
                notice = GestaltNotice(kind: .backupCreated, message: String(localized: "Apple Watch backup saved on this iPhone."))
            } catch { report(error) }
        }
    }

    private func saveWatch(_ pending: GestaltPlist, source: GestaltBackupRecord.Source = .modification, actions: [String] = [], completion: (() -> Void)?) {
        guard let id = watchDeviceID, let snapshot = watchSnapshot else {
            report(WatchMGWire.failure(String(localized: "Reload Apple Watch before saving.")))
            return
        }
        isBusy = true
        notice = nil
        let generation = watchGeneration
        Task {
            defer { isBusy = false }
            do {
                let data = try PropertyListSerialization.data(fromPropertyList: pending.dict, format: .binary, options: 0)
                let automaticBackup = try GestaltBackupStore.create(from: snapshot, deviceID: id,
                    record: try .modification(from: snapshot, to: pending.dict, source: source, actions: actions))
                try await watch.write(data, deviceID: id, expectedHash: WatchMGWire.digest(snapshot))
                guard generation == watchGeneration else { return }
                let verified = try await watch.read(deviceID: id)
                guard generation == watchGeneration else { return }
                let dictionary = try WatchMGWire.decode(verified)
                guard NSDictionary(dictionary: dictionary).isEqual(to: pending.dict) else {
                    throw GestaltEditError.verificationFailed
                }
                try? GestaltBackupStore.markVerified(automaticBackup)
                plist = GestaltPlist(dict: dictionary)
                watchSnapshot = verified
                isDirty = false
                completion?()
                refreshBackups()
                // Restart only after both helper-side and iPhone-side readback
                // verification succeeds. Keep restart errors separate: the MG
                // write is already committed and must not be marked dirty/retried.
                do {
                    try await watch.restartInterface(deviceID: id)
                    notice = GestaltNotice(kind: .saved, message: String(localized: "Saved to Apple Watch and verified. Automatic watch interface restart requested."))
                } catch {
                    notice = GestaltNotice(kind: .saved, message: String(
                        format: String(localized: "Saved to Apple Watch and verified, but the automatic interface restart could not be confirmed. Restart Apple Watch manually if needed.\n%@"),
                        error.localizedDescription
                    ))
                }
            } catch {
                // A timeout can occur after commit. Force a fresh read before any retry.
                watchSnapshot = nil
                isDirty = true
                refreshBackups()
                report(error)
            }
        }
    }

    private func report(_ error: Error) {
        notice = GestaltNotice(kind: .error, message: error.localizedDescription)
    }
}

// Values to write back when a tweak is switched off.
enum GestaltRevertValue {
    case value(Any)
    case absent
}

struct GestaltRevertOutcome {
    private var cacheValues: [String: Any] = [:]
    private var cacheRemovals: Set<String> = []
    private var topLevelValues: [String: Any] = [:]
    private var topLevelRemovals: Set<String> = []
    var unresolved: Set<String> = []

    mutating func merge(_ other: GestaltRevertOutcome) {
        for (key, value) in other.cacheValues { cacheValues[key] = value; cacheRemovals.remove(key) }
        for key in other.cacheRemovals { cacheRemovals.insert(key); cacheValues.removeValue(forKey: key) }
        for (key, value) in other.topLevelValues { topLevelValues[key] = value; topLevelRemovals.remove(key) }
        for key in other.topLevelRemovals { topLevelRemovals.insert(key); topLevelValues.removeValue(forKey: key) }
        unresolved.formUnion(other.unresolved)
    }

    mutating func setCacheValue(_ value: GestaltRevertValue, forKey key: String) {
        switch value {
        case .value(let stored):
            cacheValues[key] = stored
            cacheRemovals.remove(key)
        case .absent:
            cacheValues.removeValue(forKey: key)
            cacheRemovals.insert(key)
        }
    }

    mutating func setTopLevelValue(_ value: GestaltRevertValue, forKey key: String) {
        switch value {
        case .value(let stored):
            topLevelValues[key] = stored
            topLevelRemovals.remove(key)
        case .absent:
            topLevelValues.removeValue(forKey: key)
            topLevelRemovals.insert(key)
        }
    }

    func apply(to plist: inout GestaltPlist) {
        for (key, value) in cacheValues { plist.setCacheExtra(value, forKey: key) }
        for key in cacheRemovals { plist.removeCacheExtraValue(forKey: key) }
        for (key, value) in topLevelValues { plist.setValue(value, forKey: key) }
        for key in topLevelRemovals { plist.dict.removeValue(forKey: key) }
    }
}

private enum GestaltEditError: LocalizedError {
    case invalidPlist
    case invalidBackup
    case wrongDeviceBackup
    case missingOriginalIdentityBackup
    case missingOriginalValues([String])
    case verificationFailed
    case emptyModelName

    var errorDescription: String? {
        switch self {
        case .invalidPlist: String(localized: "The MobileGestalt plist is not a valid dictionary.")
        case .wrongDeviceBackup: String(localized: "This Siri AI identity backup belongs to a different device.")
        case .missingOriginalIdentityBackup: String(localized: "This device is already spoofed, but no original identity backup was found. Restore an original MobileGestalt backup before starting Siri AI setup again.")
        case .missingOriginalValues(let keys): String(
            format: String(localized: "No earlier backup still holds the original value of %@, so it cannot be switched off automatically. Restore a backup from the Backups tab instead of turning it off here."),
            keys.joined(separator: ", ")
        )
        case .invalidBackup: String(localized: "The backup is not a valid MobileGestalt plist.")
        case .verificationFailed: String(localized: "The MobileGestalt values after writing do not match the expected values.")
        case .emptyModelName: String(localized: "The device model name cannot be empty.")
        }
    }
}
