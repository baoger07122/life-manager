import Foundation

enum PetBackupTransferAcceptanceChecks {
    static func run() throws {
        try fullHomeOSBackupProjectsOnlyPetDataAndPreservesLedger()
        try petBackupRoundTripsAndRepeatedProjectionDoesNotAppend()
        try invalidOrTruncatedDocumentsAreRejected()
        try relativeImagesAreEmbeddedBeforeMigration()
    }

    private static func fullHomeOSBackupProjectsOnlyPetDataAndPreservesLedger() throws {
        let source = fixture()
        let sourceBalances = try PetInventoryBatchLedger.balances(
            productID: "pet-item",
            transactions: source.petInventoryTransactions,
            balanceAllocations: source.petInventoryBalanceAllocations
        )
        let sourceGroups = PetInventoryBatchLedger.groups(from: sourceBalances)
        let sourceCost = try PetInventoryCosting.replay(source.petInventoryTransactions.map(costEvent))
        guard let sourceAverage = PetInventoryCosting.weightedAverageInboundUnitPrice(sourceCost.events) else {
            fatalError("Pet backup migration check failed: source weighted average must be available")
        }

        let sourceBytes = try JSONEncoder().encode(source)
        let plan = try PetBackupTransfer.prepareImport(sourceBytes)
        let migrated = plan.backup
        expect(plan.origin == .homeOS, "a complete Home OS backup is classified correctly")
        expect(plan.summary.petProfiles == 1 && plan.summary.petItems == 1, "the import summary counts pet records")
        expect(plan.summary.eventCategories == 1 && plan.summary.petEvents == 1, "event categories and events are included")
        expect(plan.summary.inventoryTransactions == 4 && plan.summary.balanceAllocations == 1, "transaction and expiry balance history is counted")
        expect(plan.summary.petCategories == 1 && plan.summary.petBrands == 2, "pet configuration is counted without unrelated categories or brands")

        expect(migrated.foods.isEmpty && migrated.recipes.isEmpty && migrated.plans.isEmpty && migrated.prepChecks.isEmpty, "food, recipes, meal plans and prep checks are excluded")
        expect(migrated.petItems == source.petItems, "pet item fields, history, category, package, price and image are preserved")
        expect(migrated.pets == source.pets, "pet profiles and their IDs, order and timestamps are preserved")
        expect(migrated.petEventCategories == source.petEventCategories && migrated.petEvents == source.petEvents, "event relations and history are preserved")
        expect(migrated.litterBoxState == source.litterBoxState && migrated.litterOperations == source.litterOperations, "litter balance state and linked operation history are preserved")
        expect(migrated.petInventoryTransactions == source.petInventoryTransactions, "transaction order, IDs, exact amounts and batch references are preserved")
        expect(migrated.petInventoryBalanceAllocations == source.petInventoryBalanceAllocations, "expiry date balance assignments are preserved")
        expect(migrated.petProductReviews == source.petProductReviews && migrated.petPalatabilityReviews == source.petPalatabilityReviews, "product and per-pet reviews are preserved")
        expect(migrated.activities == source.activities.filter { $0.type == "pet" }, "only pet-linked activities are retained")

        let categories = migrated.settings.managedCategories ?? []
        expect(categories.count == 1 && categories.allSatisfy { $0.module == .pet }, "food and recipe categories cannot enter the pet store")
        let brands = migrated.settings.managedBrands ?? []
        expect(brands.count == 2 && brands.allSatisfy { $0.modules == [.pet] }, "shared brands remain pet-scoped and food-only brands are omitted")
        expect(migrated.settings.locations.isEmpty && migrated.settings.foodCategories == nil, "food locations and category settings are removed")
        expect(migrated.settings.recipeCollections == nil && migrated.settings.expiryThresholds == nil, "recipe and food expiry settings are removed")

        let migratedBalances = try PetInventoryBatchLedger.balances(
            productID: "pet-item",
            transactions: migrated.petInventoryTransactions,
            balanceAllocations: migrated.petInventoryBalanceAllocations
        )
        let migratedGroups = PetInventoryBatchLedger.groups(from: migratedBalances)
        let migratedCost = try PetInventoryCosting.replay(migrated.petInventoryTransactions.map(costEvent))
        let migratedAverage = PetInventoryCosting.weightedAverageInboundUnitPrice(migratedCost.events)
        expect(migratedGroups == sourceGroups, "dated batches and the remaining undated balance are identical after extraction")
        expectClose(migratedCost.currentQuantity, sourceCost.currentQuantity, "inventory count after migration")
        expectClose(migratedAverage, sourceAverage, "weighted average inbound price after migration")
        expectClose(migratedAverage, 4.879266666666667, "source precision is not rounded during extraction")
    }

    private static func petBackupRoundTripsAndRepeatedProjectionDoesNotAppend() throws {
        let source = PetBackupTransfer.project(fixture())
        let exported = try PetBackupTransfer.encode(source, exportedAt: 123)
        let first = try PetBackupTransfer.prepareImport(exported)
        let second = try PetBackupTransfer.prepareImport(exported)
        expect(first.origin == .petManager, "a native pet backup is recognized")
        expect(first.backup == source, "an independent pet backup round-trips every projected record")
        expect(second.backup == first.backup, "reimporting the same backup replaces with the same data and does not append transactions")
        expect(second.backup.petInventoryTransactions.count == source.petInventoryTransactions.count, "repeat import keeps one copy of each inventory transaction")
        expect(second.backup.petEvents.map(\.id) == source.petEvents.map(\.id), "repeat import keeps stable event IDs")
        expect(second.backup.petInventoryBalanceAllocations.map(\.id) == source.petInventoryBalanceAllocations.map(\.id), "repeat import keeps stable expiry-assignment IDs")
    }

    private static func invalidOrTruncatedDocumentsAreRejected() throws {
        do {
            _ = try PetBackupTransfer.prepareImport(Data(#"{"foods":[]}"#.utf8))
            fatalError("a partial Home OS JSON document must not be accepted for replacement")
        } catch is PetBackupTransferError {
            // Expected: a partial file cannot be mistaken for an empty pet backup.
        }

        let baseline = PetBackupTransfer.project(fixture())
        let malformed = Data(#"{"foods":[],"recipes":[],"plans":[],"prepChecks":[],"petItems":[{"name":"missing id"}],"pets":[],"petEventCategories":[],"petEvents":[],"litterOperations":[],"petInventoryTransactions":[],"petProductReviews":[],"petPalatabilityReviews":[],"activities":[],"settings":{}}"#.utf8)
        do {
            _ = try PetBackupTransfer.prepareImport(malformed)
            fatalError("a pet item with no source ID must be rejected instead of generating a new ID")
        } catch is PetBackupTransferError {
            // Expected: validation happens before a store can replace its data.
        }
        expect(baseline == PetBackupTransfer.project(fixture()), "failed import preparation cannot change existing data")

        let duplicate = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture())) as! [String: Any]
        var duplicateRoot = duplicate
        duplicateRoot["petItems"] = [["id": "same"], ["id": "same"]]
        let duplicateBytes = try JSONSerialization.data(withJSONObject: duplicateRoot)
        do {
            _ = try PetBackupTransfer.prepareImport(duplicateBytes)
            fatalError("duplicate IDs must be rejected before the replacement step")
        } catch PetBackupTransferError.duplicateIdentifier(_) {
            // Expected.
        }
    }

    private static func relativeImagesAreEmbeddedBeforeMigration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pet-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let itemBytes = Data([0x11, 0x22, 0x33])
        let profileBytes = Data([0x44, 0x55, 0x66])
        let eventBytes = Data([0x77, 0x88, 0x99])
        try itemBytes.write(to: root.appendingPathComponent("item.jpg"))
        try profileBytes.write(to: root.appendingPathComponent("profile.png"))
        try eventBytes.write(to: root.appendingPathComponent("event.heic"))

        var source = fixture()
        source.petItems[0].image = "item.jpg"
        source.pets[0].image = "profile.png"
        source.petEvents[0].imageReferences = ["event.heic"]
        let plan = try PetBackupTransfer.prepareImport(
            JSONEncoder().encode(source),
            resourceDirectory: root
        )
        expect(plan.backup.petItems[0].image == "data:image/jpeg;base64,\(itemBytes.base64EncodedString())", "a relative product photo is copied into the pet data")
        expect(plan.backup.pets[0].image == "data:image/png;base64,\(profileBytes.base64EncodedString())", "a relative pet portrait is copied into the pet data")
        expect(plan.backup.petEvents[0].imageReferences == ["data:image/heic;base64,\(eventBytes.base64EncodedString())"], "relative event photos are copied into the pet data")
    }

    private static func fixture() -> HomeBackup {
        var backup = HomeBackup.empty
        backup.foods = [FoodItem(
            id: "food-record", name: "家庭牛奶", quantity: 1, unit: "盒", expiry: "2026-12-10",
            productionDate: nil, location: "冷藏区", category: "乳制品", tags: nil,
            brand: "Shared", spec: "1L", price: 8, icon: "carton", thumb: nil,
            quick: false, quickAddedAt: nil, quickReducePresets: nil, purchases: nil, priceHistory: nil
        )]
        backup.recipes = [RecipeItem(
            id: "recipe-record", name: "早餐", main: [], ingredients: [], steps: "", stepImage: nil,
            favorite: false, collection: "家常菜", link: "", image: ""
        )]
        backup.plans = [MealPlan(id: "meal-plan", date: "2026-12-07", meal: "早", recipeId: "recipe-record", note: nil)]
        backup.prepChecks = [PrepCheck(id: "prep", planId: "meal-plan", items: [])]

        let item = PetItem(
            id: "pet-item", type: "主食罐", name: "火鸡主食罐", brand: "Shared", model: "幼猫配方",
            spec: "185g", specValue: 185, specUnit: "g", quantity: 6, unit: "罐", days: 7,
            weeklyUsage: 7, lastReplenishedAt: "2026-12-01",
            purchaseHistory: [PetPurchaseRecord(id: "purchase-history", date: "2026-12-01", quantity: 2, unit: "罐", price: 16.88, channel: "线上")],
            replenishmentHistory: nil,
            feedback: [PetFeedback(id: "feedback", date: "2026-12-02", cat: "团团", preference: "喜欢", note: "吃完了")],
            price: 8.44, cat: "团团", preference: "喜欢", image: "data:image/jpeg;base64,AQID",
            unitConversionToBase: 1, primaryCategory: "宠物食品", secondaryCategory: "主食罐",
            variant: "幼猫配方", lowStockThreshold: 1.5, notes: "留意库存", packageType: "罐",
            isArchived: false, foodRole: nil, expirationDate: nil, litterKind: nil,
            willRepurchase: true, createdAt: 1, updatedAt: 2
        )
        backup.petItems = [item]
        backup.pets = [PetProfile(
            id: "pet-profile", name: "团团", image: "data:image/png;base64,BAUG", breed: "狸花",
            birthDate: "2023-04-05", isDeleted: false, createdAt: 1, updatedAt: 2
        )]
        backup.petEventCategories = [PetEventCategory(id: "event-category", name: "健康", createdAt: 1, isDeleted: false)]
        backup.petEvents = [PetEvent(
            id: "pet-event", name: "疫苗接种", categoryID: "event-category", categoryNameSnapshot: "健康",
            petIDs: ["pet-profile"], petNameSnapshots: ["团团"], occurrenceDate: "2026-12-01",
            note: "已完成", imageReferences: ["data:image/jpeg;base64,BwgJ"], source: .litterRefill,
            litterOperationID: "litter-operation", createdAt: 4, updatedAt: 5
        )]
        backup.litterBoxState = LitterBoxState(
            id: "litter-state", initializedAt: "2026-11-01", baseAmount: 10.5,
            estimatedCurrentAmount: 7.75, baseUnit: "kg", lastOperationDate: "2026-12-01",
            averageDailyUsage: 0.25, thresholdRatio: 0.4, updatedAt: 6
        )
        backup.litterOperations = [LitterOperation(
            id: "litter-operation", type: .refill, occurrenceDate: "2026-12-01",
            allocations: [LitterAllocation(
                id: "litter-allocation", productID: "pet-item", productNameSnapshot: "猫砂",
                quantity: 1.25, unit: "袋", baseAmount: 5
            )], totalBaseAmount: 5, amountBeforeOperation: 2.75,
            amountAfterOperation: 7.75, linkedEventID: "pet-event", createdAt: 7, updatedAt: 7
        )]
        backup.petInventoryTransactions = [
            transaction("legacy-in", .inbound, 5, "2026-01-01", 1, total: 23.4567, after: 5),
            transaction("legacy-out", .outbound, -2, "2026-01-02", 2, before: 5, after: 3),
            transaction("tracked-in", .inbound, 4, "2026-01-03", 3, total: 20.4567, before: 3, after: 7, expiry: "2027-01-01", tracked: true),
            transaction("tracked-out", .outbound, -1, "2026-01-04", 4, before: 7, after: 6, allocations: [PetInventoryBatchAllocation(sourceBatchID: "tracked-in", quantity: 1)])
        ]
        backup.petInventoryBalanceAllocations = [PetInventoryBalanceAllocation(
            id: "expiry-balance", productID: "pet-item",
            sourceBatchID: PetInventoryBatchLedger.unassignedBatchID(for: "pet-item"),
            sourceAvailableBefore: 3, expirationDate: "2026-07-01", quantity: 1.125,
            effectiveDate: "2026-01-05", createdAt: 5
        )]
        backup.petProductReviews = [PetProductReview(
            id: "product-review", productID: "pet-item", reviewDate: "2026-12-02",
            repurchaseLevel: 5, reviewText: "会回购", createdAt: 8, updatedAt: 9,
            dimensionScores: ["适口性": 5, "性价比": 4]
        )]
        backup.petPalatabilityReviews = [PetPalatabilityReview(
            id: "cat-review", productID: "pet-item", petID: "pet-profile", petNameSnapshot: "团团",
            reviewDate: "2026-12-02", preference: "喜欢", score: 5, note: "吃得很快",
            createdAt: 10, updatedAt: 11
        )]
        backup.activities = [
            ActivityItem(id: "pet-activity", text: "入库 · 火鸡主食罐", time: "2026年1月1日", type: "pet", targetId: "pet-item", action: "入库", quantity: 5, unit: "罐", totalPrice: 23.4567, occurredAt: 1),
            ActivityItem(id: "food-activity", text: "入库 · 牛奶", time: "2026年1月1日", type: "food", targetId: "food-record", action: "入库", quantity: 1, unit: "盒", totalPrice: 8, occurredAt: 1)
        ]
        backup.settings.managedCategories = [
            ManagedCategory(id: "pet-category", module: .pet, parentID: nil, name: "宠物食品", icon: "pawprint", sortOrder: 0, isSystem: true, capabilityKey: "petFood", isArchived: false),
            ManagedCategory(id: "food-category", module: .food, parentID: nil, name: "乳制品", icon: "carton", sortOrder: 0, isSystem: false, capabilityKey: nil, isArchived: false),
            ManagedCategory(id: "recipe-category", module: .recipe, parentID: nil, name: "家常菜", icon: "fork.knife", sortOrder: 0, isSystem: false, capabilityKey: nil, isArchived: false)
        ]
        backup.settings.managedBrands = [
            ManagedBrand(id: "shared-brand", name: "Shared", modules: [.pet, .food], isArchived: false, createdAt: 1, updatedAt: 2),
            ManagedBrand(id: "pet-brand", name: "Pet Only", modules: [.pet], isArchived: false, createdAt: 1, updatedAt: 2),
            ManagedBrand(id: "food-brand", name: "Food Only", modules: [.food], isArchived: false, createdAt: 1, updatedAt: 2)
        ]
        backup.settings.petPackageTypes = ["罐", "盒"]
        backup.settings.locations = ["冷藏区"]
        backup.settings.foodCategories = [CategoryDefinition(name: "乳制品", icon: "carton")]
        backup.settings.recipeCollections = ["家常菜"]
        backup.settings.expiryThresholds = .standard
        return backup
    }

    private static func transaction(
        _ id: String,
        _ type: PetInventoryTransactionType,
        _ quantityChange: Double,
        _ date: String,
        _ createdAt: Double,
        total: Double? = nil,
        before: Double = 0,
        after: Double = 0,
        expiry: String? = nil,
        tracked: Bool? = nil,
        allocations: [PetInventoryBatchAllocation]? = nil
    ) -> PetInventoryTransaction {
        PetInventoryTransaction(
            id: id, productID: "pet-item", type: type, quantityChange: quantityChange,
            quantityBefore: before, quantityAfter: after, unit: "罐", occurrenceDate: date,
            reason: "测试 \(id)", source: .manual, linkedOperationID: nil,
            totalPrice: total, unitPrice: total.map { $0 / abs(quantityChange) },
            purchaseChannel: "测试渠道", expirationDate: expiry,
            tracksExpirationBatch: tracked, batchAllocations: allocations, note: "原始备注",
            createdAt: createdAt, updatedAt: createdAt + 0.25
        )
    }

    private static func costEvent(_ transaction: PetInventoryTransaction) -> PetInventoryCosting.Event {
        let kind: PetInventoryCosting.Kind
        switch transaction.type {
        case .inbound: kind = .inbound
        case .outbound: kind = .outbound
        case .adjustment: kind = .adjustment
        }
        return PetInventoryCosting.Event(
            id: transaction.id, kind: kind, occurrenceDate: transaction.occurrenceDate,
            createdAt: transaction.createdAt, quantityChange: transaction.quantityChange,
            quantityBefore: transaction.quantityBefore, quantityAfter: transaction.quantityAfter,
            totalPrice: transaction.totalPrice, unitPrice: transaction.unitPrice
        )
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError("Pet backup migration check failed: \(message)") }
    }

    private static func expectClose(_ actual: Double?, _ expected: Double, _ message: String) {
        guard let actual, abs(actual - expected) <= 0.000_001 else {
            fatalError("Pet backup migration check failed: \(message), got \(String(describing: actual))")
        }
    }
}
