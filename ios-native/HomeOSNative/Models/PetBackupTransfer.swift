import Foundation

enum PetBackupOrigin: String, Equatable {
    case homeOS
    case petManager

    var title: String {
        switch self {
        case .homeOS: "Home OS 完整备份"
        case .petManager: "宠物管家备份"
        }
    }
}

struct PetBackupImportSummary: Equatable {
    let petProfiles: Int
    let petItems: Int
    let eventCategories: Int
    let petEvents: Int
    let inventoryTransactions: Int
    let balanceAllocations: Int
    let productReviews: Int
    let palatabilityReviews: Int
    let litterOperations: Int
    let images: Int
    let petCategories: Int
    let petBrands: Int

    init(backup: HomeBackup) {
        petProfiles = backup.pets.count
        petItems = backup.petItems.count
        eventCategories = backup.petEventCategories.count
        petEvents = backup.petEvents.count
        inventoryTransactions = backup.petInventoryTransactions.count
        balanceAllocations = backup.petInventoryBalanceAllocations.count
        productReviews = backup.petProductReviews.count
        palatabilityReviews = backup.petPalatabilityReviews.count
        litterOperations = backup.litterOperations.count
        petCategories = backup.settings.managedCategories?.filter { $0.module == .pet }.count ?? 0
        petBrands = backup.settings.managedBrands?.filter { $0.modules.contains(.pet) }.count ?? 0
        images = backup.petItems.compactMap(\.image).filter { !$0.isEmpty }.count
            + backup.pets.compactMap(\.image).filter { !$0.isEmpty }.count
            + backup.petEvents.reduce(0) { $0 + $1.imageReferences.filter { !$0.isEmpty }.count }
    }

    var hasPetData: Bool {
        petProfiles + petItems + petEvents + inventoryTransactions + productReviews
            + palatabilityReviews + litterOperations > 0
    }

    var confirmationText: String {
        "宠物档案 \(petProfiles) 只、物品 \(petItems) 件、事项 \(petEvents) 项、库存流水 \(inventoryTransactions) 条、日期批次分配 \(balanceAllocations) 条、商品评价 \(productReviews) 条、猫咪评价 \(palatabilityReviews) 条、猫砂操作 \(litterOperations) 条、宠物分类 \(petCategories) 个、宠物品牌 \(petBrands) 个、图片 \(images) 张。"
    }
}

struct PetBackupImportPlan: Identifiable {
    let id = UUID()
    let origin: PetBackupOrigin
    let backup: HomeBackup
    let summary: PetBackupImportSummary

    init(origin: PetBackupOrigin, backup: HomeBackup) {
        self.origin = origin
        self.backup = backup
        summary = PetBackupImportSummary(backup: backup)
    }
}

struct PetBackupPayload: Codable, Hashable {
    var petItems: [PetItem]
    var pets: [PetProfile]
    var petEventCategories: [PetEventCategory]
    var petEvents: [PetEvent]
    var litterBoxState: LitterBoxState?
    var litterOperations: [LitterOperation]
    var petInventoryTransactions: [PetInventoryTransaction]
    var petInventoryBalanceAllocations: [PetInventoryBalanceAllocation]
    var petProductReviews: [PetProductReview]
    var petPalatabilityReviews: [PetPalatabilityReview]
    var activities: [ActivityItem]
    var settings: HomeSettings

    init(backup: HomeBackup) {
        petItems = backup.petItems
        pets = backup.pets
        petEventCategories = backup.petEventCategories
        petEvents = backup.petEvents
        litterBoxState = backup.litterBoxState
        litterOperations = backup.litterOperations
        petInventoryTransactions = backup.petInventoryTransactions
        petInventoryBalanceAllocations = backup.petInventoryBalanceAllocations
        petProductReviews = backup.petProductReviews
        petPalatabilityReviews = backup.petPalatabilityReviews
        activities = backup.activities.filter { $0.type == "pet" }
        settings = Self.petOnlySettings(from: backup.settings)
    }

    func homeBackup() -> HomeBackup {
        HomeBackup(
            foods: [], recipes: [], plans: [], prepChecks: [],
            petItems: petItems, pets: pets, petEventCategories: petEventCategories,
            petEvents: petEvents, litterBoxState: litterBoxState,
            litterOperations: litterOperations,
            petInventoryTransactions: petInventoryTransactions,
            petInventoryBalanceAllocations: petInventoryBalanceAllocations,
            petProductReviews: petProductReviews,
            petPalatabilityReviews: petPalatabilityReviews,
            activities: activities,
            settings: Self.petOnlySettings(from: settings)
        )
    }

    private static func petOnlySettings(from source: HomeSettings) -> HomeSettings {
        var settings = HomeSettings.standard
        settings.locations = []
        settings.quickFoodOrder = nil
        settings.quickAmountPresets = nil
        settings.homePlanLimit = nil
        settings.topCategories = nil
        settings.topCategoryOrder = nil
        settings.foodCategories = nil
        settings.foodCategoryOrder = nil
        settings.foodTags = nil
        settings.foodTagOrder = nil
        settings.recipeCollections = nil
        settings.expiryReminderEnabled = nil
        settings.expiryThresholds = nil
        settings.petEventCollapsedDateGroups = source.petEventCollapsedDateGroups ?? [:]
        settings.managedCategories = source.managedCategories?.filter { $0.module == .pet }
        settings.managedBrands = source.managedBrands?.compactMap { brand in
            guard brand.modules.contains(.pet) else { return nil }
            var petBrand = brand
            petBrand.modules = [.pet]
            return petBrand
        }
        settings.petPackageTypes = source.petPackageTypes
        return settings
    }
}

private struct PetManagerBackupEnvelope: Codable {
    let format: String
    let version: Int
    let exportedAt: Double
    let payload: PetBackupPayload
}

enum PetBackupTransferError: LocalizedError {
    case invalidDocument
    case unsupportedFormat
    case unsupportedVersion(Int)
    case duplicateIdentifier(String)
    case invalidInventoryValue(String)
    case missingImageResource(String)

    var errorDescription: String? {
        switch self {
        case .invalidDocument:
            "所选文件不是完整有效的宠物或 Home OS JSON 备份。"
        case .unsupportedFormat:
            "此文件使用了无法识别的备份格式。"
        case .unsupportedVersion(let version):
            "宠物备份版本 \(version) 暂不支持。"
        case .duplicateIdentifier(let type):
            "备份中的\(type)标识重复，未导入任何数据。"
        case .invalidInventoryValue(let type):
            "备份中的\(type)数量或金额不是有效数字，未导入任何数据。"
        case .missingImageResource(let path):
            "找不到备份引用的图片文件：\(path)。请把图片文件和 JSON 放在同一目录后重试。"
        }
    }
}

enum PetBackupTransfer {
    static let formatIdentifier = "com.bao.petmanager.backup"
    static let currentVersion = 1

    static var emptyBackup: HomeBackup {
        PetBackupPayload(backup: .empty).homeBackup()
    }

    static func project(_ backup: HomeBackup) -> HomeBackup {
        PetBackupPayload(backup: backup).homeBackup()
    }

    static func encode(_ backup: HomeBackup, exportedAt: Double = Date().timeIntervalSince1970) throws -> Data {
        let envelope = PetManagerBackupEnvelope(
            format: formatIdentifier,
            version: currentVersion,
            exportedAt: exportedAt,
            payload: PetBackupPayload(backup: backup)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(envelope)
    }

    static func prepareImport(_ data: Data, resourceDirectory: URL? = nil) throws -> PetBackupImportPlan {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PetBackupTransferError.invalidDocument
        }

        let decoder = JSONDecoder()
        let origin: PetBackupOrigin
        var backup: HomeBackup
        if root["format"] != nil {
            let envelope: PetManagerBackupEnvelope
            do {
                envelope = try decoder.decode(PetManagerBackupEnvelope.self, from: data)
            } catch {
                throw PetBackupTransferError.invalidDocument
            }
            guard envelope.format == formatIdentifier else { throw PetBackupTransferError.unsupportedFormat }
            guard envelope.version == currentVersion else {
                throw PetBackupTransferError.unsupportedVersion(envelope.version)
            }
            guard let payloadObject = root["payload"] as? [String: Any] else {
                throw PetBackupTransferError.invalidDocument
            }
            try validateRawIdentifiers(in: payloadObject)
            origin = .petManager
            backup = envelope.payload.homeBackup()
        } else {
            let requiredKeys: Set<String> = [
                "foods", "recipes", "plans", "prepChecks", "petItems", "pets",
                "petEventCategories", "petEvents", "litterOperations",
                "petInventoryTransactions", "petProductReviews", "petPalatabilityReviews",
                "activities", "settings"
            ]
            guard requiredKeys.isSubset(of: Set(root.keys)) else {
                throw PetBackupTransferError.invalidDocument
            }
            try validateRawIdentifiers(in: root)
            do {
                backup = project(try decoder.decode(HomeBackup.self, from: data))
            } catch {
                throw PetBackupTransferError.invalidDocument
            }
            origin = .homeOS
        }

        backup = project(backup)
        try migrateImageReferences(in: &backup, relativeTo: resourceDirectory)
        try validate(backup)
        return PetBackupImportPlan(origin: origin, backup: backup)
    }

    private static func validate(_ backup: HomeBackup) throws {
        try requireUnique(backup.petItems.map(\.id), type: "宠物物品")
        try requireUnique(backup.pets.map(\.id), type: "宠物档案")
        try requireUnique(backup.petEventCategories.map(\.id), type: "宠物事项类型")
        try requireUnique(backup.petEvents.map(\.id), type: "宠物事项")
        try requireUnique(backup.litterOperations.map(\.id), type: "猫砂操作")
        try requireUnique(backup.petInventoryTransactions.map(\.id), type: "库存流水")
        try requireUnique(backup.petInventoryBalanceAllocations.map(\.id), type: "库存日期分配")
        try requireUnique(backup.petProductReviews.map(\.id), type: "商品评价")
        try requireUnique(backup.petPalatabilityReviews.map(\.id), type: "猫咪评价")

        for transaction in backup.petInventoryTransactions {
            guard transaction.quantityChange.isFinite,
                  transaction.quantityBefore.isFinite,
                  transaction.quantityAfter.isFinite,
                  transaction.totalPrice?.isFinite ?? true,
                  transaction.unitPrice?.isFinite ?? true else {
                throw PetBackupTransferError.invalidInventoryValue("库存流水")
            }
        }
        for allocation in backup.petInventoryBalanceAllocations {
            guard allocation.quantity.isFinite,
                  allocation.sourceAvailableBefore.isFinite,
                  allocation.createdAt.isFinite else {
                throw PetBackupTransferError.invalidInventoryValue("库存日期分配")
            }
        }
        for operation in backup.litterOperations {
            guard operation.totalBaseAmount.isFinite,
                  operation.amountBeforeOperation.isFinite,
                  operation.amountAfterOperation.isFinite,
                  operation.allocations.allSatisfy({
                      $0.quantity.isFinite && $0.baseAmount.isFinite
                  }) else {
                throw PetBackupTransferError.invalidInventoryValue("猫砂操作")
            }
        }
        if let state = backup.litterBoxState,
           !state.baseAmount.isFinite || !state.estimatedCurrentAmount.isFinite
                || !(state.averageDailyUsage?.isFinite ?? true) || !state.thresholdRatio.isFinite {
            throw PetBackupTransferError.invalidInventoryValue("猫砂余量")
        }

        for reference in imageReferences(in: backup) where reference.lowercased().hasPrefix("data:image/") {
            guard let marker = reference.range(of: ";base64,"),
                  let bytes = Data(base64Encoded: String(reference[marker.upperBound...])),
                  !bytes.isEmpty else {
                throw PetBackupTransferError.invalidDocument
            }
        }

        let productIDs = Set(backup.petInventoryTransactions.map(\.productID)
            + backup.petInventoryBalanceAllocations.map(\.productID))
        for productID in productIDs {
            let transactions = backup.petInventoryTransactions.filter { $0.productID == productID }
            do {
                _ = try PetInventoryBatchLedger.balances(
                    productID: productID,
                    transactions: transactions,
                    balanceAllocations: backup.petInventoryBalanceAllocations
                )
                _ = try PetInventoryCosting.replay(transactions.map(costEvent)).currentQuantity
            } catch {
                throw PetBackupTransferError.invalidInventoryValue("商品 \(productID) 的库存历史或保质期批次")
            }
        }
    }

    private static func imageReferences(in backup: HomeBackup) -> [String] {
        backup.petItems.compactMap(\.image)
            + backup.pets.compactMap(\.image)
            + backup.petEvents.flatMap(\.imageReferences)
    }

    private static func costEvent(_ transaction: PetInventoryTransaction) -> PetInventoryCosting.Event {
        let kind: PetInventoryCosting.Kind
        switch transaction.type {
        case .inbound: kind = .inbound
        case .outbound: kind = .outbound
        case .adjustment: kind = .adjustment
        }
        return PetInventoryCosting.Event(
            id: transaction.id,
            kind: kind,
            occurrenceDate: transaction.occurrenceDate,
            createdAt: transaction.createdAt,
            quantityChange: transaction.quantityChange,
            quantityBefore: transaction.quantityBefore,
            quantityAfter: transaction.quantityAfter,
            totalPrice: transaction.totalPrice,
            unitPrice: transaction.unitPrice
        )
    }

    private static func validateRawIdentifiers(in root: [String: Any]) throws {
        let identifierArrays = [
            ("petItems", "宠物物品"),
            ("pets", "宠物档案"),
            ("petEventCategories", "宠物事项类型"),
            ("petEvents", "宠物事项"),
            ("litterOperations", "猫砂操作"),
            ("petInventoryTransactions", "库存流水"),
            ("petInventoryBalanceAllocations", "库存日期分配"),
            ("petProductReviews", "商品评价"),
            ("petPalatabilityReviews", "猫咪评价")
        ]
        for (key, type) in identifierArrays {
            guard let rawRecords = root[key] else { continue }
            guard let records = rawRecords as? [[String: Any]] else {
                throw PetBackupTransferError.invalidDocument
            }
            guard records.allSatisfy({
                guard let id = $0["id"] as? String else { return false }
                return !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) else {
                throw PetBackupTransferError.invalidDocument
            }
            try requireUnique(records.compactMap { $0["id"] as? String }, type: type)
        }
    }

    private static func requireUnique(_ values: [String], type: String) throws {
        guard Set(values).count == values.count else {
            throw PetBackupTransferError.duplicateIdentifier(type)
        }
    }

    private static func migrateImageReferences(in backup: inout HomeBackup, relativeTo directory: URL?) throws {
        for index in backup.petItems.indices {
            if let image = backup.petItems[index].image {
                backup.petItems[index].image = try migrateImageReference(image, relativeTo: directory)
            }
        }
        for index in backup.pets.indices {
            if let image = backup.pets[index].image {
                backup.pets[index].image = try migrateImageReference(image, relativeTo: directory)
            }
        }
        for eventIndex in backup.petEvents.indices {
            backup.petEvents[eventIndex].imageReferences = try backup.petEvents[eventIndex].imageReferences.map {
                try migrateImageReference($0, relativeTo: directory)
            }
        }
    }

    private static func migrateImageReference(_ reference: String, relativeTo directory: URL?) throws -> String {
        let value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              !value.lowercased().hasPrefix("data:") else { return reference }
        if value.lowercased().hasPrefix("http://") || value.lowercased().hasPrefix("https://") {
            return reference
        }

        let candidate: URL
        if value.lowercased().hasPrefix("file://"), let fileURL = URL(string: value), fileURL.isFileURL {
            candidate = fileURL
        } else if value.hasPrefix("/") {
            candidate = URL(fileURLWithPath: value)
        } else if value.contains("/") || value.contains("\\") || !URL(fileURLWithPath: value).pathExtension.isEmpty
            || directory.map({ FileManager.default.fileExists(atPath: $0.appendingPathComponent(value).path) }) == true {
            guard let directory else { throw PetBackupTransferError.missingImageResource(value) }
            let relativePath = value.replacingOccurrences(of: "\\", with: "/")
            let base = directory.standardizedFileURL
            let resolved = base.appendingPathComponent(relativePath).standardizedFileURL
            guard resolved.path.hasPrefix(base.path + "/") else {
                throw PetBackupTransferError.missingImageResource(value)
            }
            candidate = resolved
        } else {
            return reference
        }

        guard FileManager.default.fileExists(atPath: candidate.path),
              let data = try? Data(contentsOf: candidate), !data.isEmpty else {
            throw PetBackupTransferError.missingImageResource(value)
        }
        let mimeType: String
        switch candidate.pathExtension.lowercased() {
        case "png": mimeType = "image/png"
        case "heic", "heif": mimeType = "image/heic"
        case "gif": mimeType = "image/gif"
        case "webp": mimeType = "image/webp"
        default: mimeType = "image/jpeg"
        }
        return "data:\(mimeType);base64,\(data.base64EncodedString())"
    }
}
