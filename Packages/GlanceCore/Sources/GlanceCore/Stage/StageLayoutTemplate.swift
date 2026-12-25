import Foundation

/// 可持久化的排窗模板（内置预设与用户自定义模板共用同一模型）。
public struct StageLayoutTemplate: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var tree: StageSplitTree
    public var isBuiltIn: Bool
    public var gapOverride: StageGapPreset?

    public init(
        id: UUID,
        name: String,
        tree: StageSplitTree,
        isBuiltIn: Bool,
        gapOverride: StageGapPreset? = nil
    ) {
        self.id = id
        self.name = name
        self.tree = tree
        self.isBuiltIn = isBuiltIn
        self.gapOverride = gapOverride
    }
}

/// 按屏幕宽高比分桶的内置起手预设，所有模板与节点均使用固定 UUID，确保跨重启稳定命中。
public enum StageBuiltInPresets {
    // MARK: - 常规屏（aspect < 2.0）

    public static let regular5050 = makeTwoPane(
        templateID: "A1000000-0000-0000-0000-000000000001",
        name: "50 / 50",
        ratio: 0.5,
        prefix: "A101"
    )

    public static let regularMain6535 = makeTwoPane(
        templateID: "A1000000-0000-0000-0000-000000000002",
        name: "主 65/35",
        ratio: 0.65,
        prefix: "A102"
    )

    public static let regularOneMainTwoSide = makeMainPlusRightStack(
        templateID: "A1000000-0000-0000-0000-000000000003",
        name: "1 主 2 辅",
        mainRatio: 0.5,
        prefix: "A103"
    )

    public static let regularThreeEqual = makeThreeColumns(
        templateID: "A1000000-0000-0000-0000-000000000004",
        name: "三列等分",
        firstRatio: 1.0 / 3.0,
        innerRightRatio: 0.5,
        prefix: "A104"
    )

    public static let regularQuadGrid = makeQuadGrid(
        templateID: "A1000000-0000-0000-0000-000000000005",
        name: "四宫格",
        prefix: "A105"
    )

    // MARK: - 21:9 超宽屏（2.0 <= aspect < 2.9）

    public static let ultrawideCenterThree = makeThreeColumns(
        templateID: "A2000000-0000-0000-0000-000000000001",
        name: "居中三栏",
        firstRatio: 0.25,
        innerRightRatio: 2.0 / 3.0,
        prefix: "A201"
    )

    public static let ultrawideThreeEqual = makeThreeColumns(
        templateID: "A2000000-0000-0000-0000-000000000002",
        name: "三列等分",
        firstRatio: 1.0 / 3.0,
        innerRightRatio: 0.5,
        prefix: "A202"
    )

    public static let ultrawideMain6040 = makeMainPlusRightStack(
        templateID: "A2000000-0000-0000-0000-000000000003",
        name: "主辅 60/40",
        mainRatio: 0.6,
        prefix: "A203"
    )

    public static let ultrawideMain7030 = makeTwoPane(
        templateID: "A2000000-0000-0000-0000-000000000004",
        name: "主 70/30",
        ratio: 0.7,
        prefix: "A204"
    )

    public static let ultrawide5050 = makeTwoPane(
        templateID: "A2000000-0000-0000-0000-000000000005",
        name: "50 / 50",
        ratio: 0.5,
        prefix: "A205"
    )

    // MARK: - 32:9 超超宽屏（aspect >= 2.9）

    public static let superwideCenterThree = makeThreeColumns(
        templateID: "A3000000-0000-0000-0000-000000000001",
        name: "居中三栏",
        firstRatio: 0.25,
        innerRightRatio: 2.0 / 3.0,
        prefix: "A301"
    )

    public static let superwideFourColumns = makeFourColumns(
        templateID: "A3000000-0000-0000-0000-000000000002",
        name: "四竖栏",
        prefix: "A302"
    )

    public static let superwideThreeWide = makeThreeColumns(
        templateID: "A3000000-0000-0000-0000-000000000003",
        name: "三宽窗",
        firstRatio: 0.34,
        innerRightRatio: 0.5,
        prefix: "A303"
    )

    public static let superwideLeftMainRightPair = makeMainPlusRightStack(
        templateID: "A3000000-0000-0000-0000-000000000004",
        name: "左主右双",
        mainRatio: 0.5,
        prefix: "A304"
    )

    public static let superwide5050 = makeTwoPane(
        templateID: "A3000000-0000-0000-0000-000000000005",
        name: "50 / 50",
        ratio: 0.5,
        prefix: "A305"
    )

    // MARK: - 按屏幕比例筛选

    public static func presets(forAspectRatio aspect: Double) -> [StageLayoutTemplate] {
        if aspect >= 2.9 {
            return [
                superwideCenterThree,
                superwideFourColumns,
                superwideThreeWide,
                superwideLeftMainRightPair,
                superwide5050,
            ]
        } else if aspect >= 2.0 {
            return [
                ultrawideCenterThree,
                ultrawideThreeEqual,
                ultrawideMain6040,
                ultrawideMain7030,
                ultrawide5050,
            ]
        } else {
            return [
                regular5050,
                regularMain6535,
                regularOneMainTwoSide,
                regularThreeEqual,
                regularQuadGrid,
            ]
        }
    }

    public static func defaultPreset(forAspectRatio aspect: Double) -> StageLayoutTemplate {
        if aspect >= 2.9 {
            return superwideCenterThree
        } else if aspect >= 2.0 {
            return ultrawideCenterThree
        } else {
            return regularMain6535
        }
    }

    // MARK: - 构造器

    private static func fixedID(_ prefix: String, _ slot: Int) -> UUID {
        UUID(uuidString: String(format: "%@0000-0000-0000-0000-%012d", prefix, slot))!
    }

    private static func makeTwoPane(
        templateID: String,
        name: String,
        ratio: Double,
        prefix: String
    ) -> StageLayoutTemplate {
        StageLayoutTemplate(
            id: UUID(uuidString: templateID)!,
            name: name,
            tree: StageSplitTree(
                root: .split(
                    id: fixedID(prefix, 1),
                    axis: .vertical,
                    ratio: ratio,
                    first: .leaf(id: fixedID(prefix, 2)),
                    second: .leaf(id: fixedID(prefix, 3))
                )
            ),
            isBuiltIn: true
        )
    }

    private static func makeMainPlusRightStack(
        templateID: String,
        name: String,
        mainRatio: Double,
        prefix: String
    ) -> StageLayoutTemplate {
        StageLayoutTemplate(
            id: UUID(uuidString: templateID)!,
            name: name,
            tree: StageSplitTree(
                root: .split(
                    id: fixedID(prefix, 1),
                    axis: .vertical,
                    ratio: mainRatio,
                    first: .leaf(id: fixedID(prefix, 2)),
                    second: .split(
                        id: fixedID(prefix, 3),
                        axis: .horizontal,
                        ratio: 0.5,
                        first: .leaf(id: fixedID(prefix, 4)),
                        second: .leaf(id: fixedID(prefix, 5))
                    )
                )
            ),
            isBuiltIn: true
        )
    }

    private static func makeThreeColumns(
        templateID: String,
        name: String,
        firstRatio: Double,
        innerRightRatio: Double,
        prefix: String
    ) -> StageLayoutTemplate {
        StageLayoutTemplate(
            id: UUID(uuidString: templateID)!,
            name: name,
            tree: StageSplitTree(
                root: .split(
                    id: fixedID(prefix, 1),
                    axis: .vertical,
                    ratio: firstRatio,
                    first: .leaf(id: fixedID(prefix, 2)),
                    second: .split(
                        id: fixedID(prefix, 3),
                        axis: .vertical,
                        ratio: innerRightRatio,
                        first: .leaf(id: fixedID(prefix, 4)),
                        second: .leaf(id: fixedID(prefix, 5))
                    )
                )
            ),
            isBuiltIn: true
        )
    }

    private static func makeFourColumns(
        templateID: String,
        name: String,
        prefix: String
    ) -> StageLayoutTemplate {
        StageLayoutTemplate(
            id: UUID(uuidString: templateID)!,
            name: name,
            tree: StageSplitTree(
                root: .split(
                    id: fixedID(prefix, 1),
                    axis: .vertical,
                    ratio: 0.5,
                    first: .split(
                        id: fixedID(prefix, 2),
                        axis: .vertical,
                        ratio: 0.5,
                        first: .leaf(id: fixedID(prefix, 3)),
                        second: .leaf(id: fixedID(prefix, 4))
                    ),
                    second: .split(
                        id: fixedID(prefix, 5),
                        axis: .vertical,
                        ratio: 0.5,
                        first: .leaf(id: fixedID(prefix, 6)),
                        second: .leaf(id: fixedID(prefix, 7))
                    )
                )
            ),
            isBuiltIn: true
        )
    }

    private static func makeQuadGrid(
        templateID: String,
        name: String,
        prefix: String
    ) -> StageLayoutTemplate {
        StageLayoutTemplate(
            id: UUID(uuidString: templateID)!,
            name: name,
            tree: StageSplitTree(
                root: .split(
                    id: fixedID(prefix, 1),
                    axis: .vertical,
                    ratio: 0.5,
                    first: .split(
                        id: fixedID(prefix, 2),
                        axis: .horizontal,
                        ratio: 0.5,
                        first: .leaf(id: fixedID(prefix, 3)),
                        second: .leaf(id: fixedID(prefix, 4))
                    ),
                    second: .split(
                        id: fixedID(prefix, 5),
                        axis: .horizontal,
                        ratio: 0.5,
                        first: .leaf(id: fixedID(prefix, 6)),
                        second: .leaf(id: fixedID(prefix, 7))
                    )
                )
            ),
            isBuiltIn: true
        )
    }
}

/// 自定义模板与各显示器上次选中模板的持久化载体。
public struct StageTemplateStorePayload: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var customByDisplay: [String: [StageLayoutTemplate]]
    public var lastSelectedByDisplay: [String: UUID]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        customByDisplay: [String: [StageLayoutTemplate]] = [:],
        lastSelectedByDisplay: [String: UUID] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.customByDisplay = customByDisplay
        self.lastSelectedByDisplay = lastSelectedByDisplay
    }
}

/// 模板存储编解码器：防损坏 JSON、防未知版本、校验并清理畸形切分树。
public enum StageLayoutStoreCodec {
    public static let maxAllowedDepth = 8
    public static let maxAllowedLeaves = 12
    public static let minAllowedRatio = 0.05
    public static let maxAllowedRatio = 0.95

    public static func encode(_ payload: StageTemplateStorePayload) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(payload)
    }

    public static func decode(_ data: Data) -> StageTemplateStorePayload {
        guard let raw = try? JSONDecoder().decode(StageTemplateStorePayload.self, from: data),
              raw.schemaVersion == StageTemplateStorePayload.currentSchemaVersion else {
            return StageTemplateStorePayload()
        }

        var sanitizedByDisplay: [String: [StageLayoutTemplate]] = [:]
        for (displayKey, templates) in raw.customByDisplay {
            var seenTemplateIDs = Set<UUID>()
            var cleaned: [StageLayoutTemplate] = []
            for template in templates {
                guard !seenTemplateIDs.contains(template.id) else { continue }
                guard let sanitizedTree = sanitizeTree(template.tree) else { continue }
                seenTemplateIDs.insert(template.id)
                let trimmedName = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
                cleaned.append(
                    StageLayoutTemplate(
                        id: template.id,
                        name: trimmedName.isEmpty ? "自定义布局" : trimmedName,
                        tree: sanitizedTree,
                        isBuiltIn: template.isBuiltIn,
                        gapOverride: template.gapOverride
                    )
                )
            }
            if !cleaned.isEmpty {
                sanitizedByDisplay[displayKey] = cleaned
            }
        }

        return StageTemplateStorePayload(
            schemaVersion: StageTemplateStorePayload.currentSchemaVersion,
            customByDisplay: sanitizedByDisplay,
            lastSelectedByDisplay: raw.lastSelectedByDisplay
        )
    }

    private static func sanitizeTree(_ tree: StageSplitTree) -> StageSplitTree? {
        var leafCount = 0
        var seenIDs = Set<UUID>()
        guard let cleanedRoot = sanitizeNode(
            tree.root,
            depth: 0,
            leafCount: &leafCount,
            seenIDs: &seenIDs
        ) else {
            return nil
        }
        guard (1...maxAllowedLeaves).contains(leafCount) else { return nil }
        return StageSplitTree(root: cleanedRoot)
    }

    private static func sanitizeNode(
        _ node: StageSplitNode,
        depth: Int,
        leafCount: inout Int,
        seenIDs: inout Set<UUID>
    ) -> StageSplitNode? {
        guard depth <= maxAllowedDepth else { return nil }

        switch node {
        case let .leaf(id):
            leafCount += 1
            guard leafCount <= maxAllowedLeaves else { return nil }
            let uniqueID = seenIDs.insert(id).inserted ? id : UUID()
            return .leaf(id: uniqueID)

        case let .split(id, axis, ratio, first, second):
            guard depth < maxAllowedDepth else { return nil }
            let uniqueID = seenIDs.insert(id).inserted ? id : UUID()
            let finiteRatio = ratio.isFinite ? ratio : 0.5
            let clampedRatio = min(maxAllowedRatio, max(minAllowedRatio, finiteRatio))
            guard let cleanFirst = sanitizeNode(
                first,
                depth: depth + 1,
                leafCount: &leafCount,
                seenIDs: &seenIDs
            ),
                  let cleanSecond = sanitizeNode(
                second,
                depth: depth + 1,
                leafCount: &leafCount,
                seenIDs: &seenIDs
            ) else {
                return nil
            }
            return .split(
                id: uniqueID,
                axis: axis,
                ratio: clampedRatio,
                first: cleanFirst,
                second: cleanSecond
            )
        }
    }
}
