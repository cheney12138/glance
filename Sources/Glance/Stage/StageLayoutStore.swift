import AppKit
import CoreGraphics
import Foundation
import GlanceCore

@MainActor
final class StageLayoutStore {
    static let shared = StageLayoutStore()

    private let defaults: UserDefaults
    private var payload: StageTemplateStorePayload
    private var pendingPersistWork: DispatchWorkItem?
    private static var profileKeyCache: [String: StageDisplayProfileKey] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: StagePolicy.savedTemplatesKey) {
            self.payload = StageLayoutStoreCodec.decode(data)
        } else {
            self.payload = StageTemplateStorePayload()
        }
    }

    static func profileKey(for screen: NSScreen) -> StageDisplayProfileKey {
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
            ?? (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
            ?? CGMainDisplayID()
        let width = Int(screen.frame.width.rounded())
        let height = Int(screen.frame.height.rounded())
        let cacheKey = "\(displayID)-\(width)x\(height)"
        if let cached = profileKeyCache[cacheKey] {
            return cached
        }

        let uuidString: String?
        if let unmanaged = CGDisplayCreateUUIDFromDisplayID(displayID) {
            let uuid = unmanaged.takeRetainedValue()
            uuidString = CFUUIDCreateString(nil, uuid) as String?
        } else {
            uuidString = nil
        }

        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)

        let key = StageDisplayProfileKey.make(
            uuid: uuidString,
            vendor: vendor,
            model: model,
            logicalWidth: width,
            logicalHeight: height
        )
        if profileKeyCache.count >= 32 {
            profileKeyCache.removeAll(keepingCapacity: true)
        }
        profileKeyCache[cacheKey] = key
        return key
    }

    func customTemplates(for key: StageDisplayProfileKey) -> [StageLayoutTemplate] {
        payload.customByDisplay[key.id] ?? []
    }

    func lastSelectedID(for key: StageDisplayProfileKey) -> UUID? {
        payload.lastSelectedByDisplay[key.id]
    }

    func setLastSelected(_ id: UUID?, for key: StageDisplayProfileKey) {
        guard payload.lastSelectedByDisplay[key.id] != id else { return }
        if let id {
            payload.lastSelectedByDisplay[key.id] = id
        } else {
            payload.lastSelectedByDisplay.removeValue(forKey: key.id)
        }
        scheduleDeferredPersist()
    }

    @discardableResult
    func saveCustomTemplate(
        name: String,
        tree: StageSplitTree,
        gapOverride: StageGapPreset? = nil,
        for key: StageDisplayProfileKey
    ) -> StageLayoutTemplate {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? "自定义版式" : trimmed
        let template = StageLayoutTemplate(
            id: UUID(),
            name: resolvedName,
            tree: tree,
            isBuiltIn: false,
            gapOverride: gapOverride
        )
        var list = payload.customByDisplay[key.id] ?? []
        list.append(template)
        payload.customByDisplay[key.id] = list
        payload.lastSelectedByDisplay[key.id] = template.id
        persist()
        return template
    }

    func renameCustomTemplate(id: UUID, newName: String, for key: StageDisplayProfileKey) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard var list = payload.customByDisplay[key.id],
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].name = trimmed
        payload.customByDisplay[key.id] = list
        persist()
    }

    func deleteCustomTemplate(id: UUID, for key: StageDisplayProfileKey) {
        guard var list = payload.customByDisplay[key.id] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty {
            payload.customByDisplay.removeValue(forKey: key.id)
        } else {
            payload.customByDisplay[key.id] = list
        }
        if payload.lastSelectedByDisplay[key.id] == id {
            payload.lastSelectedByDisplay.removeValue(forKey: key.id)
        }
        persist()
    }

    func allTemplates(for key: StageDisplayProfileKey, aspectRatio: Double) -> [StageLayoutTemplate] {
        StageBuiltInPresets.presets(forAspectRatio: aspectRatio) + customTemplates(for: key)
    }

    private func scheduleDeferredPersist() {
        pendingPersistWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingPersistWork = nil
                self?.persist()
            }
        }
        pendingPersistWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func persist() {
        pendingPersistWork?.cancel()
        pendingPersistWork = nil
        guard let data = StageLayoutStoreCodec.encode(payload) else { return }
        defaults.set(data, forKey: StagePolicy.savedTemplatesKey)
    }
}
