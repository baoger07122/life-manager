import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum HomeStoreStorageScope: Equatable {
    case homeOS
    case petManager
}

@MainActor
final class HomeStore: ObservableObject {
    @Published private(set) var data: HomeBackup = .empty
    @Published var lastError: String?

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder()
    private let fileURL: URL
    private let storageScope: HomeStoreStorageScope

    init(storageScope: HomeStoreStorageScope = .homeOS, storageFileURL: URL? = nil) {
        self.storageScope = storageScope
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let scopeDirectory: URL
        let defaultFilename: String
        switch storageScope {
        case .homeOS:
            scopeDirectory = support.appendingPathComponent("HomeOSNative", isDirectory: true)
            defaultFilename = "home-os-v1.json"
        case .petManager:
            scopeDirectory = support.appendingPathComponent("PetManagerNative", isDirectory: true)
            defaultFilename = "pet-manager-v1.json"
        }
        fileURL = storageFileURL ?? scopeDirectory.appendingPathComponent(defaultFilename)
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        data = storageScope == .petManager ? PetBackupTransfer.emptyBackup : .empty
        load()
    }

    func load() {
        guard let stored = try? Data(contentsOf: fileURL) else {
            data = storageScope == .petManager ? PetBackupTransfer.emptyBackup : .empty
            return
        }

        if storageScope == .petManager {
            do {
                let plan = try PetBackupTransfer.prepareImport(
                    stored,
                    resourceDirectory: fileURL.deletingLastPathComponent()
                )
                let migrated = PetBackupTransfer.project(
                    normalizedCategories(in: migratedActivities(migratedPetInventory(plan.backup)))
                )
                data = migrated
                if migrated != plan.backup { _ = commit(migrated) }
            } catch {
                lastError = "宠物管家数据读取失败：\(error.localizedDescription)"
                data = PetBackupTransfer.emptyBackup
            }
            return
        }

        do {
            let decoded = try decoder.decode(HomeBackup.self, from: stored)
            let migrated = normalizedCategories(in: migratedActivities(migratedPetInventory(decoded)))
            data = migrated
            if migrated != decoded { _ = commit(migrated) }
        } catch {
            lastError = "本机数据读取失败：\(error.localizedDescription)"
            data = .empty
        }
    }

    @discardableResult
    func replace(with backup: HomeBackup) -> Bool {
        let scoped = storageScope == .petManager ? PetBackupTransfer.project(backup) : backup
        return commit(normalizedCategories(in: migratedActivities(migratedPetInventory(scoped))))
    }

    @discardableResult
    func replacePetData(with plan: PetBackupImportPlan) -> Bool {
        guard storageScope == .petManager else {
            lastError = "宠物备份只能导入宠物管家。"
            return false
        }
        return replace(with: plan.backup)
    }

    func clearAll() {
        let empty = storageScope == .petManager ? PetBackupTransfer.emptyBackup : .empty
        if commit(empty) { NativeHaptics.success() }
    }

    func importBackup(from url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            if storageScope == .petManager {
                let plan = try PetBackupTransfer.prepareImport(
                    Data(contentsOf: url),
                    resourceDirectory: url.deletingLastPathComponent()
                )
                replacePetData(with: plan)
            } else {
                let imported = try decoder.decode(HomeBackup.self, from: Data(contentsOf: url))
                replace(with: normalizedCategories(in: migratedPetInventory(imported)))
            }
            NativeHaptics.success()
        } catch {
            lastError = "备份导入失败：\(error.localizedDescription)"
            NativeHaptics.error()
        }
    }

    func encodedBackup() -> Data {
        if storageScope == .petManager {
            return (try? PetBackupTransfer.encode(data)) ?? Data("{}".utf8)
        }
        return (try? encoder.encode(data)) ?? Data("{}".utf8)
    }

    var dueFoods: [FoodItem] {
        guard data.settings.expiryReminderEnabled != false else { return [] }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return data.foods.filter { item in
            guard let date = formatter.date(from: item.expiry),
                  let days = calendar.dateComponents([.day], from: start, to: date).day else { return false }
            return days <= data.settings.threshold
        }.sorted { $0.expiry < $1.expiry }
    }

    func upsertFood(_ item: FoodItem) {
        var next = data
        let isNew = !next.foods.contains { $0.id == item.id }
        if let index = next.foods.firstIndex(where: { $0.id == item.id }) {
            next.foods[index] = item
        } else {
            next.foods.append(item)
        }
        appendActivity(
            to: &next,
            type: "food",
            action: isNew && item.quantity > 0 ? "入库" : (isNew ? "新增" : "编辑"),
            text: "\(isNew && item.quantity > 0 ? "入库" : (isNew ? "新增" : "编辑")) · \(item.name)",
            targetID: item.id,
            quantity: isNew && item.quantity > 0 ? item.quantity : nil,
            unit: isNew && item.quantity > 0 ? item.unit : nil,
            totalPrice: isNew && item.quantity > 0 && item.price > 0 ? item.price : nil
        )
        if commit(next) { NativeHaptics.success() }
    }

    func deleteFood(id: String) {
        var next = data
        next.foods.removeAll { $0.id == id }
        if commit(next) { NativeHaptics.success() }
    }

    func adjustFoodInventory(id: String, quantityChange: Double, totalPrice: Double? = nil) -> Bool {
        guard quantityChange != 0 else { return fail("数量不能为 0") }
        var next = data
        guard let index = next.foods.firstIndex(where: { $0.id == id }) else { return fail("找不到食品") }
        let current = next.foods[index].quantity
        guard current + quantityChange >= 0 else { return fail("出库数量不能超过当前库存") }
        next.foods[index].quantity = current + quantityChange
        if quantityChange > 0 {
            let record = PurchaseRecord(
                id: UUID().uuidString,
                date: Self.storageDate(Date()),
                quantity: quantityChange,
                unit: next.foods[index].unit,
                price: max(0, totalPrice ?? 0),
                expiry: next.foods[index].expiry
            )
            var purchases = next.foods[index].purchases ?? []
            purchases.insert(record, at: 0)
            next.foods[index].purchases = purchases
            if let totalPrice, totalPrice > 0 {
                next.foods[index].price = totalPrice
                var history = next.foods[index].priceHistory ?? []
                history.insert(record, at: 0)
                next.foods[index].priceHistory = history
            }
        }
        let action = quantityChange > 0 ? "入库" : "出库"
        appendActivity(
            to: &next,
            type: "food",
            action: action,
            text: "\(action) · \(next.foods[index].name)",
            targetID: id,
            quantity: abs(quantityChange),
            unit: next.foods[index].unit,
            totalPrice: quantityChange > 0 ? totalPrice : nil
        )
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    var foodLocations: [String] {
        var values: [String] = []
        for value in data.settings.locations + data.foods.map(\.location) {
            let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !values.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
                values.append(clean)
            }
        }
        return values
    }

    func addFoodLocation(_ name: String) -> Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return fail("位置名称不能为空") }
        guard !foodLocations.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else {
            return fail("位置名称不能重复")
        }
        var next = data
        next.settings.locations.append(clean)
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func renameFoodLocation(_ oldName: String, to newName: String) -> Bool {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return fail("位置名称不能为空") }
        guard !foodLocations.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame && $0.caseInsensitiveCompare(oldName) != .orderedSame }) else {
            return fail("位置名称不能重复")
        }
        var next = data
        next.settings.locations = next.settings.locations.map { $0.caseInsensitiveCompare(oldName) == .orderedSame ? clean : $0 }
        for index in next.foods.indices where next.foods[index].location.caseInsensitiveCompare(oldName) == .orderedSame {
            next.foods[index].location = clean
        }
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func deleteFoodLocation(_ name: String) -> Bool {
        guard !data.foods.contains(where: { $0.location.caseInsensitiveCompare(name) == .orderedSame }) else {
            return fail("该位置仍有食品，请先移动食品后再删除")
        }
        var next = data
        next.settings.locations.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func reorderFoodLocations(_ orderedNames: [String]) {
        var next = data
        next.settings.locations = orderedNames
        if commit(next) { NativeHaptics.selection() }
    }

    private static func storageDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    var activePets: [PetProfile] {
        data.pets.filter { !$0.isDeleted }.sorted { $0.createdAt < $1.createdAt }
    }

    var activePetEventCategories: [PetEventCategory] {
        data.petEventCategories.filter { !$0.isDeleted }.sorted { $0.createdAt < $1.createdAt }
    }

    var litterProducts: [PetItem] {
        data.petItems.filter { item in
            let secondary = item.resolvedSecondaryCategory.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = (item.litterKind ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let knownLitterCategories = ["猫砂", "矿砂", "木薯", "木薯砂", "豆腐砂", "膨润土砂", "混合砂"]
            return !item.isArchived
                && item.resolvedPrimaryCategory == (petRootCategory(capabilityKey: "petSupply")?.name ?? "宠物用品")
                && (!kind.isEmpty || knownLitterCategories.contains(secondary))
                && petInventory(for: item.id) > 0
        }
    }

    var activePetItems: [PetItem] {
        data.petItems.filter { !$0.isArchived }
    }

    var petPackageTypes: [String] {
        let configured = data.settings.petPackageTypes ?? ["袋", "罐"]
        let used = data.petItems.compactMap { $0.packageType?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return (configured + used).reduce(into: [String]()) { result, value in
            if !result.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
                result.append(value)
            }
        }
    }

    func addPetPackageType(_ name: String) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return fail("包装形式不能为空") }
        guard !petPackageTypes.contains(where: { $0.caseInsensitiveCompare(cleanName) == .orderedSame }) else {
            return fail("包装形式已经存在")
        }
        var next = data
        var values = next.settings.petPackageTypes ?? ["袋", "罐"]
        values.append(cleanName)
        next.settings.petPackageTypes = values
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func removePetPackageType(_ name: String) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !data.petItems.contains(where: {
            ($0.packageType ?? "").caseInsensitiveCompare(cleanName) == .orderedSame
        }) else {
            return fail("仍有宠物物品使用此包装形式")
        }
        var next = data
        var values = next.settings.petPackageTypes ?? ["袋", "罐"]
        values.removeAll { $0.caseInsensitiveCompare(cleanName) == .orderedSame }
        next.settings.petPackageTypes = values
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func brands(for module: ManagedCategoryModule) -> [ManagedBrand] {
        let source = data.settings.managedBrands ?? defaultManagedBrands(for: data)
        return source
            .filter { !$0.isArchived && $0.modules.contains(module) }
            .sorted {
                let leftCount = brandUsageCount(named: $0.name, module: module)
                let rightCount = brandUsageCount(named: $1.name, module: module)
                return leftCount == rightCount
                    ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                    : leftCount > rightCount
            }
    }

    func addManagedBrand(name: String, modules: [ManagedCategoryModule]) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return fail("品牌名称不能为空") }
        guard !modules.isEmpty else { return fail("请至少选择一个适用范围") }
        var next = data
        var brands = next.settings.managedBrands ?? defaultManagedBrands(for: next)
        guard !brands.contains(where: { !$0.isArchived && $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) else {
            return fail("品牌名称不能重复")
        }
        let now = Date().timeIntervalSince1970
        brands.append(ManagedBrand(id: UUID().uuidString, name: cleanName, modules: modules, isArchived: false, createdAt: now, updatedAt: now))
        next.settings.managedBrands = brands
        return commit(next)
    }

    func renameManagedBrand(id: String, name: String) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return fail("品牌名称不能为空") }
        var next = data
        var brands = next.settings.managedBrands ?? defaultManagedBrands(for: next)
        guard let index = brands.firstIndex(where: { $0.id == id }) else { return fail("找不到品牌") }
        guard !brands.contains(where: { $0.id != id && !$0.isArchived && $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) else {
            return fail("品牌名称不能重复")
        }
        let oldName = brands[index].name
        brands[index].name = cleanName
        brands[index].updatedAt = Date().timeIntervalSince1970
        next.petItems.indices.filter { next.petItems[$0].brand.caseInsensitiveCompare(oldName) == .orderedSame }.forEach { next.petItems[$0].brand = cleanName }
        next.foods.indices.filter { next.foods[$0].brand.caseInsensitiveCompare(oldName) == .orderedSame }.forEach { next.foods[$0].brand = cleanName }
        next.settings.managedBrands = brands
        return commit(next)
    }

    func setManagedBrandModules(id: String, modules: [ManagedCategoryModule]) -> Bool {
        guard !modules.isEmpty else { return fail("请至少选择一个适用范围") }
        var next = data
        var brands = next.settings.managedBrands ?? defaultManagedBrands(for: next)
        guard let index = brands.firstIndex(where: { $0.id == id }) else { return fail("找不到品牌") }
        brands[index].modules = modules
        brands[index].updatedAt = Date().timeIntervalSince1970
        next.settings.managedBrands = brands
        return commit(next)
    }

    func archiveManagedBrand(id: String) -> Bool {
        var next = data
        var brands = next.settings.managedBrands ?? defaultManagedBrands(for: next)
        guard let index = brands.firstIndex(where: { $0.id == id }) else { return fail("找不到品牌") }
        brands[index].isArchived = true
        brands[index].updatedAt = Date().timeIntervalSince1970
        next.settings.managedBrands = brands
        return commit(next)
    }

    func mergeManagedBrand(sourceID: String, destinationID: String) -> Bool {
        guard sourceID != destinationID else { return fail("请选择不同的目标品牌") }
        var next = data
        var brands = next.settings.managedBrands ?? defaultManagedBrands(for: next)
        guard let sourceIndex = brands.firstIndex(where: { $0.id == sourceID }),
              let destination = brands.first(where: { $0.id == destinationID && !$0.isArchived }) else { return fail("找不到品牌") }
        let sourceName = brands[sourceIndex].name
        next.petItems.indices.filter { next.petItems[$0].brand.caseInsensitiveCompare(sourceName) == .orderedSame }.forEach { next.petItems[$0].brand = destination.name }
        next.foods.indices.filter { next.foods[$0].brand.caseInsensitiveCompare(sourceName) == .orderedSame }.forEach { next.foods[$0].brand = destination.name }
        brands[sourceIndex].isArchived = true
        brands[sourceIndex].updatedAt = Date().timeIntervalSince1970
        next.settings.managedBrands = brands
        return commit(next)
    }

    func brandUsageCount(named name: String, module: ManagedCategoryModule) -> Int {
        switch module {
        case .pet:
            activePetItems.filter { $0.brand.caseInsensitiveCompare(name) == .orderedSame }.count
        case .food:
            data.foods.filter { $0.brand.caseInsensitiveCompare(name) == .orderedSame }.count
        case .recipe:
            0
        }
    }

    func categories(for module: ManagedCategoryModule, parentID: String? = nil) -> [ManagedCategory] {
        let source = data.settings.managedCategories ?? defaultManagedCategories(for: data)
        return source
            .filter { $0.module == module && $0.parentID == parentID && !$0.isArchived }
            .sorted { $0.sortOrder == $1.sortOrder ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.sortOrder < $1.sortOrder }
    }

    func petRootCategory(capabilityKey: String) -> ManagedCategory? {
        categories(for: .pet).first { $0.capabilityKey == capabilityKey }
    }

    func addManagedCategory(module: ManagedCategoryModule, parentID: String?, name: String, icon: String? = nil) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return fail("分类名称不能为空") }
        var next = normalizedCategories(in: data)
        let siblings = (next.settings.managedCategories ?? []).filter {
            $0.module == module && $0.parentID == parentID && !$0.isArchived
        }
        guard !siblings.contains(where: { $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) else {
            return fail("同一级分类名称不能重复")
        }
        if let parentID {
            guard (next.settings.managedCategories ?? []).contains(where: { $0.id == parentID && $0.module == module && !$0.isArchived }) else {
                return fail("找不到一级分类")
            }
        }
        next.settings.managedCategories?.append(ManagedCategory(
            id: UUID().uuidString, module: module, parentID: parentID, name: cleanName,
            icon: icon ?? defaultCategoryIcon(module), sortOrder: siblings.count, isSystem: false,
            capabilityKey: nil, isArchived: false
        ))
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func renameManagedCategory(id: String, name: String) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return fail("分类名称不能为空") }
        var next = normalizedCategories(in: data)
        guard let index = next.settings.managedCategories?.firstIndex(where: { $0.id == id }) else { return fail("找不到分类") }
        let category = next.settings.managedCategories![index]
        guard !(next.settings.managedCategories ?? []).contains(where: {
            $0.id != id && $0.module == category.module && $0.parentID == category.parentID && !$0.isArchived
                && $0.name.caseInsensitiveCompare(cleanName) == .orderedSame
        }) else { return fail("同一级分类名称不能重复") }
        let oldName = category.name
        next.settings.managedCategories![index].name = cleanName

        switch category.module {
        case .pet:
            if category.parentID == nil {
                for itemIndex in next.petItems.indices where next.petItems[itemIndex].resolvedPrimaryCategory == oldName {
                    next.petItems[itemIndex].primaryCategory = cleanName
                }
            } else {
                for itemIndex in next.petItems.indices where next.petItems[itemIndex].resolvedSecondaryCategory == oldName {
                    next.petItems[itemIndex].secondaryCategory = cleanName
                    next.petItems[itemIndex].type = cleanName
                }
            }
        case .food:
            for itemIndex in next.foods.indices where next.foods[itemIndex].category == oldName { next.foods[itemIndex].category = cleanName }
            next.settings.foodCategoryOrder = next.settings.foodCategoryOrder?.map { $0 == oldName ? cleanName : $0 }
            next.settings.foodCategories = next.settings.foodCategories?.map { definition in
                definition.name == oldName ? CategoryDefinition(name: cleanName, icon: definition.icon) : definition
            }
        case .recipe:
            for itemIndex in next.recipes.indices where next.recipes[itemIndex].collection == oldName { next.recipes[itemIndex].collection = cleanName }
            next.settings.recipeCollections = next.settings.recipeCollections?.map { $0 == oldName ? cleanName : $0 }
        }
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func setManagedCategoryIcon(id: String, icon: String) -> Bool {
        var next = normalizedCategories(in: data)
        guard let index = next.settings.managedCategories?.firstIndex(where: { $0.id == id }) else { return fail("找不到分类") }
        next.settings.managedCategories![index].icon = icon
        return commit(next)
    }

    func deleteManagedCategory(id: String) -> Bool {
        var next = normalizedCategories(in: data)
        guard let index = next.settings.managedCategories?.firstIndex(where: { $0.id == id }) else { return fail("找不到分类") }
        let category = next.settings.managedCategories![index]
        guard !category.isSystem else { return fail("系统一级分类可改名和排序，但不能删除") }
        guard !(next.settings.managedCategories ?? []).contains(where: { $0.parentID == id && !$0.isArchived }) else {
            return fail("请先处理该分类下的二级分类")
        }
        guard managedCategoryUsageCount(category) == 0 else {
            return fail("该分类仍有关联内容，请先修改关联内容的分类")
        }
        next.settings.managedCategories![index].isArchived = true
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func reorderManagedCategories(module: ManagedCategoryModule, parentID: String?, orderedIDs: [String]) {
        var next = normalizedCategories(in: data)
        for (order, id) in orderedIDs.enumerated() {
            guard let index = next.settings.managedCategories?.firstIndex(where: {
                $0.id == id && $0.module == module && $0.parentID == parentID
            }) else { continue }
            next.settings.managedCategories![index].sortOrder = order
        }
        if commit(next) { NativeHaptics.selection() }
    }

    func petInventory(for productID: String, in backup: HomeBackup? = nil) -> Double {
        let source = backup ?? data
        return max(0, source.petInventoryTransactions
            .filter { $0.productID == productID }
            .reduce(0) { $0 + $1.quantityChange })
    }

    func petInventoryBatchGroups(
        for productID: String,
        in backup: HomeBackup? = nil,
        excludingTransactionID: String? = nil
    ) -> [PetInventoryExpiryGroup] {
        let source = backup ?? data
        guard let balances = try? PetInventoryBatchLedger.balances(
            productID: productID,
            transactions: source.petInventoryTransactions,
            balanceAllocations: source.petInventoryBalanceAllocations,
            excludingTransactionID: excludingTransactionID
        ) else { return [] }
        return PetInventoryBatchLedger.groups(from: balances)
    }

    func petInventoryEarliestExpirationDate(for productID: String) -> String? {
        petInventoryBatchGroups(for: productID).compactMap(\.expirationDate).first
    }

    func petInventoryBatchBreakdown(for productID: String) -> [PetInventoryExpiryGroup] {
        petInventoryBatchGroups(for: productID)
    }

    @discardableResult
    func updatePetInventoryBalanceDates(
        productID: String,
        edits: [PetInventoryBalanceEdit]
    ) -> Bool {
        guard data.petItems.contains(where: { $0.id == productID && !$0.isArchived }) else {
            return fail("找不到该宠物物品。")
        }
        var next = data
        let previousCount = next.petInventoryBalanceAllocations.count
        do {
            try appendPetInventoryBalanceEdits(productID: productID, edits: edits, in: &next)
        } catch let error as PetInventoryBatchLedger.InvalidLedger {
            return fail(error.message)
        } catch {
            return fail("保质期没有保存，请重试。")
        }
        guard next.petInventoryBalanceAllocations.count > previousCount else {
            NativeHaptics.success()
            return true
        }
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    private func appendPetInventoryBalanceEdits(
        productID: String,
        edits: [PetInventoryBalanceEdit],
        in backup: inout HomeBackup
    ) throws {
        let balances = try PetInventoryBatchLedger.balances(
            productID: productID,
            transactions: backup.petInventoryTransactions,
            balanceAllocations: backup.petInventoryBalanceAllocations
        )
        let groups = PetInventoryBatchLedger.groups(from: balances)
        let currentQuantity = petInventory(for: productID, in: backup)
        let groupedQuantity = groups.reduce(0) { $0 + $1.remainingQuantity }
        guard abs(groupedQuantity - currentQuantity) <= 0.000_001 else {
            throw PetInventoryBatchLedger.InvalidLedger(message: "库存日期数量与当前库存不一致，请先检查库存流水。")
        }
        let today = LitterPredictionService.format(Date())
        let transactionDates = backup.petInventoryTransactions
            .filter { $0.productID == productID }
            .map(\.occurrenceDate)
        let allocationDates = backup.petInventoryBalanceAllocations
            .filter { $0.productID == productID }
            .map(\.effectiveDate)
        let effectiveDate = (transactionDates + allocationDates + [today]).max() ?? today
        let latestCreatedAt = backup.petInventoryTransactions
            .filter { $0.productID == productID && $0.occurrenceDate == effectiveDate }
            .map(\.createdAt)
            .max()
        let latestAllocationCreatedAt = backup.petInventoryBalanceAllocations
            .filter { $0.productID == productID && $0.effectiveDate == effectiveDate }
            .map(\.createdAt)
            .max()
        let now = Date().timeIntervalSince1970
        let latestEvent = [latestCreatedAt, latestAllocationCreatedAt].compactMap { $0 }.max()
        let createdAt = max(now, latestEvent.map { $0.nextUp } ?? now)
        let additions = try PetInventoryBatchLedger.editedBalanceAllocations(
            productID: productID,
            currentGroups: groups,
            edits: edits,
            effectiveDate: effectiveDate,
            createdAt: createdAt
        )
        backup.petInventoryBalanceAllocations.append(contentsOf: additions)
        _ = try PetInventoryBatchLedger.balances(
            productID: productID,
            transactions: backup.petInventoryTransactions,
            balanceAllocations: backup.petInventoryBalanceAllocations
        )
    }

    func petTransactions(for productID: String) -> [PetInventoryTransaction] {
        data.petInventoryTransactions.enumerated()
            .filter { $0.element.productID == productID }
            .sorted { left, right in
                if left.element.occurrenceDate != right.element.occurrenceDate {
                    return left.element.occurrenceDate > right.element.occurrenceDate
                }
                if left.element.createdAt != right.element.createdAt {
                    return left.element.createdAt > right.element.createdAt
                }
                return left.offset > right.offset
            }
            .map(\.element)
    }

    func petMonthlyOutboundTransactions(referenceDate: Date = Date()) -> [PetInventoryTransaction] {
        let calendar = Calendar.current
        return data.petInventoryTransactions.enumerated().filter { pair in
            let transaction = pair.element
            guard transaction.type == .outbound,
                  let date = LitterPredictionService.parse(transaction.occurrenceDate) else { return false }
            return calendar.isDate(date, equalTo: referenceDate, toGranularity: .month)
        }
        .sorted { left, right in
            if left.element.occurrenceDate != right.element.occurrenceDate {
                return left.element.occurrenceDate > right.element.occurrenceDate
            }
            if left.element.createdAt != right.element.createdAt {
                return left.element.createdAt > right.element.createdAt
            }
            return left.offset > right.offset
        }
        .map(\.element)
    }

    func petMonthlyExpense(referenceDate: Date = Date()) -> Double {
        petMonthlyOutboundTransactions(referenceDate: referenceDate).reduce(0) { result, transaction in
            result + (transaction.recordedOutboundTotalPrice ?? 0)
        }
    }

    func petMonthlyUnpricedOutboundCount(referenceDate: Date = Date()) -> Int {
        petMonthlyOutboundTransactions(referenceDate: referenceDate)
            .filter { $0.recordedOutboundTotalPrice == nil }
            .count
    }

    func petWeightedAverageInboundUnitPrice(for productID: String) -> Double? {
        let events = data.petInventoryTransactions
            .filter { $0.productID == productID }
            .map(Self.petInventoryCostEvent)
        return PetInventoryCosting.weightedAverageInboundUnitPrice(events)
    }

    func latestPetUnitPrice(for productID: String, in backup: HomeBackup? = nil) -> Double? {
        let source = backup ?? data
        if let recordedPrice = latestPetUnitPriceFromRecordedHistory(for: productID, in: source) {
            return recordedPrice
        }
        if source.petInventoryTransactions.contains(where: { $0.productID == productID }) {
            return nil
        }
        if let cachedPrice = source.petItems.first(where: { $0.id == productID })?.price, cachedPrice > 0 {
            return cachedPrice
        }
        return nil
    }

    private func latestPetUnitPriceFromRecordedHistory(for productID: String, in source: HomeBackup) -> Double? {
        if let unitPrice = PetInventoryHistoryMutation.latestRecordedInboundUnitPrice(for: productID, in: source) {
            return unitPrice
        }
        // Once a product has transaction history, a cleared or unpriced receipt must not
        // be resurrected from the legacy purchase arrays or cached item price.
        guard !source.petInventoryTransactions.contains(where: { $0.productID == productID }) else { return nil }
        if let item = source.petItems.first(where: { $0.id == productID }) {
            let history = (item.purchaseHistory ?? []) + (item.replenishmentHistory ?? [])
            if let record = history
                .filter({ $0.price > 0 && $0.quantity > 0 })
                .sorted(by: { $0.date > $1.date })
                .first {
                return record.price / record.quantity
            }
            if let cachedPrice = item.price, cachedPrice.isFinite, cachedPrice > 0 { return cachedPrice }
        }
        return nil
    }

    func latestProductReview(for productID: String) -> PetProductReview? {
        data.petProductReviews.filter { $0.productID == productID }
            .max { $0.reviewDate == $1.reviewDate ? $0.createdAt < $1.createdAt : $0.reviewDate < $1.reviewDate }
    }

    func latestPalatabilityReviews(for productID: String) -> [PetPalatabilityReview] {
        Dictionary(grouping: data.petPalatabilityReviews.filter { $0.productID == productID }, by: \.petID)
            .values.compactMap { reviews in
                reviews.max { $0.reviewDate == $1.reviewDate ? $0.createdAt < $1.createdAt : $0.reviewDate < $1.reviewDate }
            }
            .sorted { $0.petNameSnapshot < $1.petNameSnapshot }
    }

    func petPalatabilityRating(productID: String, petID: String) -> (overall: Double, count: Int)? {
        let reviews = data.petPalatabilityReviews.filter { $0.productID == productID && $0.petID == petID }
        guard !reviews.isEmpty else { return nil }
        let total = reviews.reduce(0) { $0 + $1.resolvedScore }
        return (Double(total) / Double(reviews.count), reviews.count)
    }

    var litterPrediction: LitterPrediction? {
        guard let state = data.litterBoxState else { return nil }
        return LitterPredictionService.evaluate(state: state, operations: data.litterOperations)
    }

    func upsertPet(_ pet: PetProfile) {
        var next = data
        if let index = next.pets.firstIndex(where: { $0.id == pet.id }) {
            next.pets[index] = pet
        } else {
            next.pets.append(pet)
        }
        commit(next)
    }

    func deletePet(id: String) {
        var next = data
        guard let index = next.pets.firstIndex(where: { $0.id == id }) else { return }
        next.pets[index].isDeleted = true
        next.pets[index].updatedAt = Date().timeIntervalSince1970
        commit(next)
    }

    func addPetEventCategory(name: String) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return fail("事项类型名称不能为空") }
        guard !activePetEventCategories.contains(where: { $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) else {
            return fail("事项类型名称不能重复")
        }
        var next = data
        next.petEventCategories.append(PetEventCategory(
            id: UUID().uuidString,
            name: cleanName,
            createdAt: Date().timeIntervalSince1970,
            isDeleted: false
        ))
        return commit(next)
    }

    func renamePetEventCategory(id: String, name: String) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return fail("事项类型名称不能为空") }
        guard !activePetEventCategories.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) else {
            return fail("事项类型名称不能重复")
        }
        var next = data
        guard let index = next.petEventCategories.firstIndex(where: { $0.id == id }) else { return false }
        next.petEventCategories[index].name = cleanName
        return commit(next)
    }

    func deletePetEventCategory(id: String) {
        var next = data
        guard let index = next.petEventCategories.firstIndex(where: { $0.id == id }) else { return }
        next.petEventCategories[index].isDeleted = true
        commit(next)
    }

    func saveManualPetEvent(
        id: String? = nil,
        name: String,
        categoryID: String,
        petIDs: [String],
        occurrenceDate: String,
        note: String?,
        imageReferences: [String] = []
    ) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LitterPredictionService.parse(occurrenceDate) != nil else { return fail("发生日期无效") }
        guard let category = activePetEventCategories.first(where: { $0.id == categoryID }) else {
            return fail("请选择有效的事项类型")
        }
        let displayName = cleanName.isEmpty ? category.name : cleanName
        let selectedPets = activePets.filter { petIDs.contains($0.id) }
        let now = Date().timeIntervalSince1970
        var next = data

        if let id, let index = next.petEvents.firstIndex(where: { $0.id == id }) {
            guard next.petEvents[index].litterOperationID == nil else {
                return fail("猫砂操作事项必须通过关联操作统一修改")
            }
            next.petEvents[index].name = displayName
            next.petEvents[index].categoryID = category.id
            next.petEvents[index].categoryNameSnapshot = category.name
            next.petEvents[index].petIDs = selectedPets.map(\.id)
            next.petEvents[index].petNameSnapshots = selectedPets.map(\.name)
            next.petEvents[index].occurrenceDate = occurrenceDate
            next.petEvents[index].note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            next.petEvents[index].imageReferences = imageReferences
            next.petEvents[index].updatedAt = now
        } else {
            next.petEvents.append(PetEvent(
                id: UUID().uuidString,
                name: displayName,
                categoryID: category.id,
                categoryNameSnapshot: category.name,
                petIDs: selectedPets.map(\.id),
                petNameSnapshots: selectedPets.map(\.name),
                occurrenceDate: occurrenceDate,
                note: note?.trimmingCharacters(in: .whitespacesAndNewlines),
                imageReferences: imageReferences,
                source: .manual,
                litterOperationID: nil,
                createdAt: now,
                updatedAt: now
            ))
        }
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func deletePetEvent(id: String) -> Bool {
        guard let event = data.petEvents.first(where: { $0.id == id }) else { return false }
        guard event.litterOperationID == nil else {
            return fail("该事项关联猫砂库存操作，不能单独删除")
        }
        var next = data
        next.petEvents.removeAll { $0.id == id }
        return commit(next)
    }

    func setPetDateGroup(_ date: String, collapsed: Bool) {
        var next = data
        var groups = next.settings.petEventCollapsedDateGroups ?? [:]
        groups[date] = collapsed
        next.settings.petEventCollapsedDateGroups = groups
        commit(next)
    }

    func upsertPetItem(_ item: PetItem, openingTotalPrice: Double? = nil) {
        _ = persistPetItem(item, openingTotalPrice: openingTotalPrice, balanceDateEdits: nil)
    }

    @discardableResult
    func savePetItem(
        _ item: PetItem,
        openingTotalPrice: Double? = nil,
        balanceDateEdits: [PetInventoryBalanceEdit]
    ) -> Bool {
        persistPetItem(item, openingTotalPrice: openingTotalPrice, balanceDateEdits: balanceDateEdits)
    }

    private func persistPetItem(
        _ item: PetItem,
        openingTotalPrice: Double?,
        balanceDateEdits: [PetInventoryBalanceEdit]?
    ) -> Bool {
        var next = data
        let isNew = !next.petItems.contains { $0.id == item.id }
        if !isNew, let balanceDateEdits {
            do {
                try appendPetInventoryBalanceEdits(productID: item.id, edits: balanceDateEdits, in: &next)
            } catch let error as PetInventoryBatchLedger.InvalidLedger {
                return fail(error.message)
            } catch {
                return fail("商品资料没有保存，请重试。")
            }
        }
        var openingTransactionID: String?
        var openingTransactionCreatedAt: Double?
        if let index = next.petItems.firstIndex(where: { $0.id == item.id }) {
            var saved = item
            saved.quantity = petInventory(for: item.id, in: next)
            saved.updatedAt = Date().timeIntervalSince1970
            next.petItems[index] = saved
        } else {
            var saved = item
            let openingQuantity = max(item.quantity, 0)
            let now = Date().timeIntervalSince1970
            saved.quantity = openingQuantity
            saved.createdAt = saved.createdAt ?? now
            saved.updatedAt = now
            next.petItems.append(saved)
            if openingQuantity > 0 {
                let transactionID = UUID().uuidString
                openingTransactionID = transactionID
                openingTransactionCreatedAt = now
                next.petInventoryTransactions.append(PetInventoryTransaction(
                    id: transactionID, productID: item.id, type: .inbound,
                    quantityChange: openingQuantity, quantityBefore: 0, quantityAfter: openingQuantity,
                    unit: item.unit, occurrenceDate: LitterPredictionService.format(Date()), reason: "初始库存",
                    source: .manual, linkedOperationID: nil, totalPrice: openingTotalPrice,
                    unitPrice: openingTotalPrice.map { $0 / openingQuantity },
                    purchaseChannel: nil, expirationDate: item.expirationDate,
                    tracksExpirationBatch: true, note: nil,
                    createdAt: now, updatedAt: now
                ))
            }
        }
        let activityAction = isNew && item.quantity > 0 ? "入库" : (isNew ? "新增" : "编辑")
        appendActivity(
            to: &next,
            activityID: openingTransactionID.map { "pet-inventory-\($0)" },
            type: "pet",
            action: activityAction,
            text: "\(activityAction) · \(item.displayTitle)",
            targetID: item.id,
            quantity: isNew && item.quantity > 0 ? item.quantity : nil,
            unit: isNew && item.quantity > 0 ? item.unit : nil,
            totalPrice: isNew && item.quantity > 0 ? openingTotalPrice : nil,
            occurredAt: openingTransactionCreatedAt ?? Date().timeIntervalSince1970
        )
        guard commit(next) else { return false }
        return true
    }

    func deletePetItem(id: String) {
        var next = data
        guard let index = next.petItems.firstIndex(where: { $0.id == id }) else { return }
        next.petItems[index].isArchived = true
        next.petItems[index].updatedAt = Date().timeIntervalSince1970
        commit(next)
    }

    func setPetItemRepurchase(id: String, willRepurchase: Bool) {
        var next = data
        guard let index = next.petItems.firstIndex(where: { $0.id == id }) else { return }
        next.petItems[index].willRepurchase = willRepurchase
        next.petItems[index].isArchived = false
        next.petItems[index].updatedAt = Date().timeIntervalSince1970
        if commit(next) { NativeHaptics.success() }
    }

    func permanentlyDeletePetItem(id: String) {
        var next = data
        next.petItems.removeAll { $0.id == id }
        next.petInventoryTransactions.removeAll { $0.productID == id }
        next.petInventoryBalanceAllocations.removeAll { $0.productID == id }
        next.petProductReviews.removeAll { $0.productID == id }
        next.petPalatabilityReviews.removeAll { $0.productID == id }
        next.activities.removeAll { $0.type == "pet" && $0.targetId == id }
        if commit(next) { NativeHaptics.success() }
    }

    func recordPetInventory(
        productID: String,
        type: PetInventoryTransactionType,
        quantity: Double,
        occurrenceDate: String,
        reason: String,
        totalPrice: Double? = nil,
        purchaseChannel: String? = nil,
        expirationDate: String? = nil,
        note: String? = nil,
        batchGroupQuantities: [String: Double]? = nil
    ) -> Bool {
        guard quantity.isFinite, quantity > 0 else { return fail("数量必须大于 0") }
        guard type == .inbound || type == .outbound else { return fail("库存流水类型无效") }
        if let totalPrice, (!totalPrice.isFinite || totalPrice < 0) { return fail("金额无效") }
        guard LitterPredictionService.parse(occurrenceDate) != nil else { return fail("日期无效") }
        if let expirationDate, PetInventoryBatchLedger.validExpirationDate(expirationDate) == nil {
            return fail("到期日期无效")
        }
        var next = data
        guard let index = next.petItems.firstIndex(where: { $0.id == productID && !$0.isArchived }) else { return fail("找不到该宠物物品") }
        let before = petInventory(for: productID, in: next)
        let change = type == .outbound ? -quantity : quantity
        let after = before + change
        guard after >= 0 else { return fail("出库数量不能超过当前库存") }
        let allocations: [PetInventoryBatchAllocation]?
        if type == .outbound {
            do {
                allocations = try resolveBatchAllocations(
                    productID: productID,
                    quantity: quantity,
                    groupQuantities: batchGroupQuantities,
                    in: next
                )
            } catch let error as PetInventoryBatchLedger.InvalidLedger {
                return fail(error.message)
            } catch {
                return fail("无法分配本次出库批次。")
            }
        } else {
            allocations = nil
        }
        let now = Date().timeIntervalSince1970
        let transactionID = UUID().uuidString
        let resolvedUnitPrice = type == .inbound ? totalPrice.flatMap { $0 > 0 ? $0 / quantity : nil } : nil
        let resolvedTotalPrice = type == .inbound ? totalPrice : nil
        next.petInventoryTransactions.append(PetInventoryTransaction(
            id: transactionID, productID: productID, type: type, quantityChange: change,
            quantityBefore: before, quantityAfter: after, unit: next.petItems[index].unit,
            occurrenceDate: occurrenceDate, reason: reason.trimmingCharacters(in: .whitespacesAndNewlines),
            source: .manual, linkedOperationID: nil, totalPrice: resolvedTotalPrice,
            unitPrice: resolvedUnitPrice, purchaseChannel: purchaseChannel?.nilIfBlank,
            expirationDate: type == .inbound ? expirationDate : nil,
            tracksExpirationBatch: type == .inbound ? true : nil,
            batchAllocations: allocations,
            note: note?.nilIfBlank, createdAt: now, updatedAt: now
        ))
        if let error = recalculatePetInventoryHistory(productID: productID, in: &next, now: now) {
            return fail(error)
        }
        if type == .inbound, resolvedUnitPrice != nil {
            next.petItems[index].price = latestPetUnitPriceFromRecordedHistory(for: productID, in: next)
        }
        next.petItems[index].updatedAt = now
        let action = type == .inbound ? "入库" : "出库"
        appendActivity(
            to: &next,
            activityID: "pet-inventory-\(transactionID)",
            type: "pet",
            action: action,
            text: "\(action) · \(next.petItems[index].displayTitle)",
            targetID: productID,
            quantity: quantity,
            unit: next.petItems[index].unit,
            totalPrice: next.petInventoryTransactions.first(where: { $0.id == transactionID })?.totalPrice,
            storedDate: occurrenceDate,
            occurredAt: now
        )
        synchronizePetInventoryActivities(for: productID, in: &next)
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func updatePetInventoryTransaction(
        id: String,
        quantity: Double,
        occurrenceDate: String,
        totalPrice: Double?,
        note: String?,
        expirationDate: String? = nil,
        updateExpirationDate: Bool = false,
        batchGroupQuantities: [String: Double]? = nil
    ) -> Bool {
        guard quantity.isFinite, quantity > 0 else { return fail("数量必须大于 0") }
        if let totalPrice, (!totalPrice.isFinite || totalPrice < 0) { return fail("金额无效") }
        guard LitterPredictionService.parse(occurrenceDate) != nil else { return fail("日期无效") }
        if updateExpirationDate, let expirationDate,
           PetInventoryBatchLedger.validExpirationDate(expirationDate) == nil {
            return fail("到期日期无效")
        }
        let now = Date().timeIntervalSince1970
        do {
            guard let original = data.petInventoryTransactions.first(where: { $0.id == id }) else {
                return fail("找不到这条进出库记录")
            }
            let allocations: [PetInventoryBatchAllocation]?
            if original.type == .outbound {
                allocations = try resolveBatchAllocations(
                    productID: original.productID,
                    quantity: quantity,
                    groupQuantities: batchGroupQuantities,
                    in: data,
                    excludingTransactionID: id
                )
            } else {
                allocations = nil
            }
            let next = try PetInventoryHistoryMutation.update(
                transactionID: id,
                quantity: quantity,
                occurrenceDate: occurrenceDate,
                totalPrice: totalPrice,
                note: note,
                expirationDate: expirationDate,
                updateExpirationDate: updateExpirationDate,
                batchAllocations: allocations,
                now: now,
                in: data
            )
            guard commit(next) else { return false }
        } catch let error as PetInventoryCosting.InvalidHistory {
            return fail(invalidPetInventoryHistoryMessage(error, productID: data.petInventoryTransactions.first(where: { $0.id == id })?.productID))
        } catch let error as PetInventoryHistoryMutation.Failure {
            return fail(petInventoryMutationErrorMessage(error))
        } catch let error as PetInventoryBatchLedger.InvalidLedger {
            return fail(error.message)
        } catch {
            return fail("无法保存这条库存记录，请重试。")
        }
        NativeHaptics.success()
        return true
    }

    func deletePetInventoryTransaction(id: String) -> Bool {
        let now = Date().timeIntervalSince1970
        do {
            let result = try PetInventoryHistoryMutation.delete(transactionID: id, from: data, now: now)
            guard commit(result.backup) else { return false }
        } catch let error as PetInventoryCosting.InvalidHistory {
            let productID = data.petInventoryTransactions.first(where: { $0.id == id })?.productID
            return fail(invalidPetInventoryHistoryMessage(error, productID: productID, deleting: true))
        } catch let error as PetInventoryHistoryMutation.Failure {
            return fail(petInventoryMutationErrorMessage(error, deleting: true))
        } catch let error as PetInventoryBatchLedger.InvalidLedger {
            return fail(error.message)
        } catch {
            return fail("无法删除这条库存记录，原数据已保留。")
        }
        NativeHaptics.success()
        return true
    }

    func clearPetInventoryTransactionPrice(id: String) -> Bool {
        var next = data
        guard let transactionIndex = next.petInventoryTransactions.firstIndex(where: { $0.id == id }) else {
            return fail("找不到这条进出库记录")
        }
        let original = next.petInventoryTransactions[transactionIndex]
        guard original.source == .manual, original.type == .inbound, original.linkedOperationID == nil else {
            return fail("只有手动入库记录的金额可以单独删除")
        }
        guard original.totalPrice != nil || original.unitPrice != nil else {
            return fail("这条记录没有已记录的金额")
        }
        guard let itemIndex = next.petItems.firstIndex(where: { $0.id == original.productID }) else {
            return fail("找不到关联物品")
        }

        let now = Date().timeIntervalSince1970
        next.petInventoryTransactions[transactionIndex].totalPrice = nil
        next.petInventoryTransactions[transactionIndex].unitPrice = nil
        next.petInventoryTransactions[transactionIndex].updatedAt = now
        if let error = recalculatePetInventoryHistory(
            productID: original.productID,
            in: &next,
            now: now,
            allowInvalidHistory: true
        ) {
            return fail(error)
        }
        next.petItems[itemIndex].price = latestPetUnitPriceFromRecordedHistory(for: original.productID, in: next)
        next.petItems[itemIndex].updatedAt = now
        synchronizePetInventoryActivities(for: original.productID, in: &next)
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func adjustPetInventory(
        productID: String,
        target: Double,
        occurrenceDate: String,
        reason: String?,
        batchGroupQuantities: [String: Double]? = nil
    ) -> Bool {
        guard target >= 0 else { return fail("库存不能小于 0") }
        guard LitterPredictionService.parse(occurrenceDate) != nil else { return fail("日期无效") }
        var next = data
        guard let index = next.petItems.firstIndex(where: { $0.id == productID && !$0.isArchived }) else { return fail("找不到该宠物物品") }
        let before = petInventory(for: productID, in: next)
        let change = target - before
        guard change != 0 else { return fail("调整后的库存没有变化") }
        let allocations: [PetInventoryBatchAllocation]?
        if change < 0 {
            do {
                allocations = try resolveBatchAllocations(
                    productID: productID,
                    quantity: abs(change),
                    groupQuantities: batchGroupQuantities,
                    in: next
                )
            } catch let error as PetInventoryBatchLedger.InvalidLedger {
                return fail(error.message)
            } catch {
                return fail("无法分配本次库存修正。")
            }
        } else {
            allocations = nil
        }
        let now = Date().timeIntervalSince1970
        next.petInventoryTransactions.append(PetInventoryTransaction(
            id: UUID().uuidString, productID: productID, type: .adjustment, quantityChange: change,
            quantityBefore: before, quantityAfter: target, unit: next.petItems[index].unit,
            occurrenceDate: occurrenceDate, reason: reason?.nilIfBlank ?? "手动修正",
            source: .manual, linkedOperationID: nil, totalPrice: nil, unitPrice: nil,
            purchaseChannel: nil, expirationDate: nil, batchAllocations: allocations,
            note: nil, createdAt: now, updatedAt: now
        ))
        guard let transaction = next.petInventoryTransactions.last else { return fail("库存修正记录创建失败") }
        if let error = recalculatePetInventoryHistory(productID: productID, in: &next, now: now) {
            return fail(error)
        }
        next.petItems[index].updatedAt = now
        appendActivity(
            to: &next,
            activityID: "pet-inventory-\(transaction.id)",
            type: "pet",
            action: "修正",
            text: "库存修正 · \(next.petItems[index].displayTitle)",
            targetID: productID,
            quantity: abs(next.petInventoryTransactions.first(where: { $0.id == transaction.id })?.quantityChange ?? change),
            unit: next.petItems[index].unit,
            storedDate: occurrenceDate,
            occurredAt: now
        )
        synchronizePetInventoryActivities(for: productID, in: &next)
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func savePetProductReview(id: String? = nil, productID: String, date: String, scores: [String: Int], text: String) -> Bool {
        guard !scores.isEmpty, scores.values.allSatisfy({ (1...5).contains($0) }) else { return fail("评分必须为 1 到 5 的整数") }
        guard LitterPredictionService.parse(date) != nil else { return fail("评价日期无效") }
        guard data.petItems.contains(where: { $0.id == productID && !$0.isArchived }) else { return fail("找不到该宠物物品") }
        let now = Date().timeIntervalSince1970
        var next = data
        let repurchase = scores["回购意愿"] ?? Int((Double(scores.values.reduce(0, +)) / Double(scores.count)).rounded())
        if let id {
            guard let index = next.petProductReviews.firstIndex(where: { $0.id == id && $0.productID == productID }) else {
                return fail("找不到要编辑的评价")
            }
            next.petProductReviews[index].reviewDate = date
            next.petProductReviews[index].repurchaseLevel = repurchase
            next.petProductReviews[index].reviewText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            next.petProductReviews[index].dimensionScores = scores
            next.petProductReviews[index].updatedAt = now
        } else {
            next.petProductReviews.append(PetProductReview(id: UUID().uuidString, productID: productID, reviewDate: date, repurchaseLevel: repurchase, reviewText: text.trimmingCharacters(in: .whitespacesAndNewlines), createdAt: now, updatedAt: now, dimensionScores: scores))
        }
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func petProductRating(productID: String) -> PetRatingSummary? {
        let reviews = data.petProductReviews.filter { $0.productID == productID }
        guard !reviews.isEmpty else { return nil }
        var valuesByDimension: [String: [Int]] = [:]
        reviews.forEach { review in
            review.resolvedDimensionScores.forEach { key, value in valuesByDimension[key, default: []].append(value) }
        }
        let averages = valuesByDimension.mapValues { values in
            Double(values.reduce(0, +)) / Double(values.count)
        }
        return PetRatingSummary(
            overall: reviews.map(\.overallScore).reduce(0, +) / Double(reviews.count),
            count: reviews.count,
            dimensionAverages: averages
        )
    }

    func savePetPalatabilityReview(id: String? = nil, productID: String, petID: String, date: String, score: Int, note: String?) -> Bool {
        guard let pet = data.pets.first(where: { $0.id == petID }) else { return fail("请选择宠物") }
        guard (1...5).contains(score) else { return fail("评分必须为 1 到 5 的整数") }
        let now = Date().timeIntervalSince1970
        var next = data
        let legacyPreference = score >= 4 ? "喜欢" : score == 3 ? "一般" : "不喜欢"
        if let id, let index = next.petPalatabilityReviews.firstIndex(where: { $0.id == id && $0.productID == productID }) {
            next.petPalatabilityReviews[index].petID = pet.id
            next.petPalatabilityReviews[index].petNameSnapshot = pet.name
            next.petPalatabilityReviews[index].reviewDate = date
            next.petPalatabilityReviews[index].preference = legacyPreference
            next.petPalatabilityReviews[index].score = score
            next.petPalatabilityReviews[index].note = note?.nilIfBlank
            next.petPalatabilityReviews[index].updatedAt = now
        } else {
            next.petPalatabilityReviews.append(PetPalatabilityReview(id: UUID().uuidString, productID: productID, petID: pet.id, petNameSnapshot: pet.name, reviewDate: date, preference: legacyPreference, score: score, note: note?.nilIfBlank, createdAt: now, updatedAt: now))
        }
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func initializeLitter(amount: Double, occurrenceDate: String) -> Bool {
        guard data.litterBoxState == nil else { return fail("猫砂余量已经初始化") }
        guard amount > 0 else { return fail("请输入大于 0 的猫砂余量") }
        guard LitterPredictionService.parse(occurrenceDate) != nil else { return fail("发生日期无效") }
        let now = Date().timeIntervalSince1970
        let operation = LitterOperation(
            id: UUID().uuidString,
            type: .initialize,
            occurrenceDate: occurrenceDate,
            allocations: [],
            totalBaseAmount: amount,
            amountBeforeOperation: 0,
            amountAfterOperation: amount,
            linkedEventID: nil,
            createdAt: now,
            updatedAt: now
        )
        var next = data
        next.litterBoxState = LitterBoxState(
            id: UUID().uuidString,
            initializedAt: occurrenceDate,
            baseAmount: amount,
            estimatedCurrentAmount: amount,
            baseUnit: "kg",
            lastOperationDate: occurrenceDate,
            averageDailyUsage: nil,
            thresholdRatio: 0.4,
            updatedAt: now
        )
        next.litterOperations.append(operation)
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    func performLitterOperation(
        type: LitterOperationType,
        quantities: [String: Double],
        occurrenceDate: String,
        batchGroupQuantities: [String: [String: Double]]? = nil
    ) -> Bool {
        guard type == .refill || type == .replace else { return fail("猫砂操作类型无效") }
        guard let currentState = data.litterBoxState else { return fail("请先初始化猫砂余量") }
        guard LitterPredictionService.parse(occurrenceDate) != nil else { return fail("发生日期无效") }

        var next = data
        var allocations: [LitterAllocation] = []
        var batchAllocationsByProduct: [String: [PetInventoryBatchAllocation]] = [:]
        for (productID, requestedQuantity) in quantities where requestedQuantity > 0 {
            guard let index = next.petItems.firstIndex(where: { $0.id == productID }) else {
                return fail("找不到选择的猫砂产品")
            }
            let item = next.petItems[index]
            let available = petInventory(for: item.id, in: next)
            guard requestedQuantity <= available else {
                return fail("\(item.name) 的加入量超过当前库存")
            }
            do {
                batchAllocationsByProduct[productID] = try resolveBatchAllocations(
                    productID: productID,
                    quantity: requestedQuantity,
                    groupQuantities: batchGroupQuantities?[productID],
                    in: next
                )
            } catch let error as PetInventoryBatchLedger.InvalidLedger {
                return fail("\(item.name)：\(error.message)")
            } catch {
                return fail("\(item.name)：无法分配本次猫砂出库批次。")
            }
            guard let conversion = baseConversion(for: item) else {
                return fail("\(item.name) 的单位无法换算为 kg，请先完善换算信息")
            }
            let baseAmount = requestedQuantity * conversion
            guard baseAmount.isFinite, baseAmount > 0 else { return fail("猫砂加入数量无效") }
            allocations.append(LitterAllocation(
                id: UUID().uuidString,
                productID: item.id,
                productNameSnapshot: item.name,
                quantity: requestedQuantity,
                unit: item.unit,
                baseAmount: baseAmount
            ))
            next.petItems[index].quantity = available - requestedQuantity
        }
        guard !allocations.isEmpty else { return fail("请至少选择一种猫砂并填写数量") }

        let total = allocations.reduce(0) { $0 + $1.baseAmount }
        let currentPrediction = LitterPredictionService.evaluate(
            state: currentState,
            operations: data.litterOperations,
            on: LitterPredictionService.parse(occurrenceDate) ?? Date()
        )
        let amountBefore = max(currentPrediction.currentAmount, 0)
        let amountAfter = type == .replace ? total : amountBefore + total
        let now = Date().timeIntervalSince1970
        let operationID = UUID().uuidString
        let eventID = UUID().uuidString
        let operation = LitterOperation(
            id: operationID,
            type: type,
            occurrenceDate: occurrenceDate,
            allocations: allocations,
            totalBaseAmount: total,
            amountBeforeOperation: amountBefore,
            amountAfterOperation: amountAfter,
            linkedEventID: eventID,
            createdAt: now,
            updatedAt: now
        )
        let event = PetEvent(
            id: eventID,
            name: type == .replace ? "换猫砂" : "补猫砂",
            categoryID: activePetEventCategories.first(where: { $0.name == "猫砂护理" })?.id ?? "",
            categoryNameSnapshot: "猫砂护理",
            petIDs: activePets.map(\.id),
            petNameSnapshots: activePets.map(\.name),
            occurrenceDate: occurrenceDate,
            note: allocations.map { "\($0.productNameSnapshot) \($0.quantity.formatted())\($0.unit)" }.joined(separator: "、"),
            imageReferences: [],
            source: type == .replace ? .litterReplace : .litterRefill,
            litterOperationID: operationID,
            createdAt: now,
            updatedAt: now
        )
        next.litterOperations.append(operation)
        next.petEvents.append(event)
        for allocation in allocations {
            let before = petInventory(for: allocation.productID, in: next)
            let after = before - allocation.quantity
            next.petInventoryTransactions.append(PetInventoryTransaction(
                id: UUID().uuidString,
                productID: allocation.productID,
                type: .outbound,
                quantityChange: -allocation.quantity,
                quantityBefore: before,
                quantityAfter: after,
                unit: allocation.unit,
                occurrenceDate: occurrenceDate,
                reason: type == .replace ? "换猫砂" : "补猫砂",
                source: type == .replace ? .litterReplace : .litterRefill,
                linkedOperationID: operationID,
                totalPrice: nil,
                unitPrice: nil,
                purchaseChannel: nil,
                expirationDate: nil,
                batchAllocations: batchAllocationsByProduct[allocation.productID],
                note: nil,
                createdAt: now,
                updatedAt: now
            ))
        }
        for productID in Set(allocations.map(\.productID)) {
            if let error = recalculatePetInventoryHistory(productID: productID, in: &next, now: now) {
                return fail(error)
            }
        }
        if occurrenceDate >= currentState.lastOperationDate {
            next.litterBoxState = LitterBoxState(
                id: currentState.id,
                initializedAt: currentState.initializedAt,
                baseAmount: amountAfter,
                estimatedCurrentAmount: amountAfter,
                baseUnit: "kg",
                lastOperationDate: occurrenceDate,
                averageDailyUsage: nil,
                thresholdRatio: 0.4,
                updatedAt: now
            )
        } else {
            next.litterBoxState = currentState
        }

        if var state = next.litterBoxState {
            let refreshed = LitterPredictionService.evaluate(state: state, operations: next.litterOperations)
            state.estimatedCurrentAmount = refreshed.currentAmount
            state.averageDailyUsage = refreshed.averageDailyUsage
            next.litterBoxState = state
        }
        guard commit(next) else { return false }
        NativeHaptics.success()
        return true
    }

    private func baseConversion(for item: PetItem) -> Double? {
        if let conversion = item.unitConversionToBase, conversion > 0 { return conversion }
        switch item.unit.lowercased() {
        case "kg", "公斤", "千克": return 1
        case "g", "克": return 0.001
        default: return nil
        }
    }

    private func resolveBatchAllocations(
        productID: String,
        quantity: Double,
        groupQuantities: [String: Double]?,
        in backup: HomeBackup,
        excludingTransactionID: String? = nil
    ) throws -> [PetInventoryBatchAllocation] {
        let balances = try PetInventoryBatchLedger.balances(
            productID: productID,
            transactions: backup.petInventoryTransactions,
            balanceAllocations: backup.petInventoryBalanceAllocations,
            excludingTransactionID: excludingTransactionID
        )
        let groups = PetInventoryBatchLedger.groups(from: balances)
        if let groupQuantities {
            return try PetInventoryBatchLedger.allocations(
                groupQuantities: groupQuantities,
                groups: groups,
                requiredTotal: quantity
            )
        }
        return try PetInventoryBatchLedger.automaticAllocations(quantity: quantity, groups: groups)
    }

    private static func petInventoryCostEvent(_ transaction: PetInventoryTransaction) -> PetInventoryCosting.Event {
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

    /// Rebuilds one product's stock snapshots and calculated outbound costs from its dated history.
    /// Existing invalid timelines keep their quantity snapshots, but their unverifiable outbound costs are cleared.
    private func recalculatePetInventoryHistory(
        productID: String,
        in backup: inout HomeBackup,
        now: Double,
        allowInvalidHistory: Bool = false
    ) -> String? {
        do {
            try PetInventoryHistoryMutation.replayProduct(
                productID: productID,
                in: &backup,
                now: now,
                allowInvalidHistory: allowInvalidHistory
            )
            return nil
        } catch let error as PetInventoryCosting.InvalidHistory {
            return invalidPetInventoryHistoryMessage(error, productID: productID)
        } catch let error as PetInventoryBatchLedger.InvalidLedger {
            return error.message
        } catch {
            return "无法重算这件物品的库存价格，请检查流水后重试。"
        }
    }

    private func synchronizePetInventoryActivities(for productID: String, in backup: inout HomeBackup) {
        PetInventoryHistoryMutation.synchronizeActivities(for: productID, in: &backup)
    }

    private func invalidPetInventoryHistoryMessage(
        _ error: PetInventoryCosting.InvalidHistory,
        productID: String?,
        deleting: Bool = false
    ) -> String {
        let unit = productID.flatMap { id in data.petItems.first(where: { $0.id == id })?.unit } ?? "件"
        let shortfall = max(0, error.requestedQuantity - error.availableQuantity)
        let detail = "\(HomeDateText.display(error.occurrenceDate)) 的库存不足：当时有 \(error.availableQuantity.formatted())\(unit)，需要 \(error.requestedQuantity.formatted())\(unit)，短少 \(shortfall.formatted())\(unit)。"
        return deleting
            ? "无法删除这条记录。\(detail)原记录与所有数据均已保留。"
            : "按发生日期重算时，\(detail)请先调整相关流水的日期或数量。"
    }

    private func petInventoryMutationErrorMessage(
        _ error: PetInventoryHistoryMutation.Failure,
        deleting: Bool = false
    ) -> String {
        switch error {
        case .transactionNotFound:
            return "找不到这条库存记录。"
        case .litterOperationMustBeChangedAsAGroup:
            return "猫砂关联流水不能单独\(deleting ? "删除" : "修改")，请通过猫砂补充/换洗的成组操作处理。"
        case .adjustmentIsReadOnly:
            return "库存修正记录为只读，请通过新的修正操作调整库存。"
        case .ambiguousActivityMatch:
            return "无法唯一识别这条记录对应的旧版动态。为避免误删其他动态，记录未删除。"
        case .batchAllocationSourceInUse:
            return "这批入库已被出库记录引用。请先调整或删除相关出库，再删除这条入库。"
        case .batchExpirationNotTrackable:
            return "这条旧入库包含未分配批次的历史出库，剩余库存仍按“未设日期”保留，无法单独修改到期日期。"
        case .invalidQuantity:
            return "数量必须大于 0。"
        case .invalidPrice:
            return "金额无效。"
        }
    }

    private func migratedPetInventory(_ backup: HomeBackup) -> HomeBackup {
        var next = backup
        let now = Date().timeIntervalSince1970
        for index in next.petItems.indices {
            let item = next.petItems[index]
            if next.petInventoryTransactions.contains(where: { $0.productID == item.id }) {
                next.petItems[index].quantity = petInventory(for: item.id, in: next)
                if (next.petItems[index].price ?? 0) <= 0,
                   let recoveredPrice = latestPetUnitPrice(for: item.id, in: next) {
                    next.petItems[index].price = recoveredPrice
                }
                continue
            }

            var running = 0.0
            for purchase in item.purchaseHistory ?? [] where purchase.quantity > 0 {
                let unitPrice = purchase.quantity > 0 ? purchase.price / purchase.quantity : nil
                next.petInventoryTransactions.append(PetInventoryTransaction(
                    id: "legacy-purchase-\(item.id)-\(purchase.id)", productID: item.id, type: .inbound,
                    quantityChange: purchase.quantity, quantityBefore: running, quantityAfter: running + purchase.quantity,
                    unit: item.unit, occurrenceDate: purchase.date, reason: "旧版购买记录迁移", source: .migration,
                    linkedOperationID: nil, totalPrice: purchase.price, unitPrice: unitPrice,
                    purchaseChannel: purchase.channel, expirationDate: nil, note: nil,
                    createdAt: now, updatedAt: now
                ))
                running += purchase.quantity
            }
            let difference = max(item.quantity, 0) - running
            if difference > 0, (item.purchaseHistory ?? []).isEmpty {
                next.petInventoryTransactions.append(PetInventoryTransaction(
                    id: "legacy-balance-\(item.id)", productID: item.id, type: .inbound,
                    quantityChange: difference, quantityBefore: 0, quantityAfter: difference,
                    unit: item.unit, occurrenceDate: LitterPredictionService.format(Date()), reason: "旧版期初库存迁移",
                    source: .migration, linkedOperationID: nil, totalPrice: nil, unitPrice: nil,
                    purchaseChannel: nil, expirationDate: item.expirationDate,
                    note: "用于保持迁移前库存不变", createdAt: now, updatedAt: now
                ))
            } else if difference != 0 {
                next.petInventoryTransactions.append(PetInventoryTransaction(
                    id: "legacy-balance-\(item.id)", productID: item.id, type: .adjustment,
                    quantityChange: difference, quantityBefore: running, quantityAfter: max(item.quantity, 0),
                    unit: item.unit, occurrenceDate: LitterPredictionService.format(Date()), reason: "旧版期初库存迁移",
                    source: .migration, linkedOperationID: nil, totalPrice: nil, unitPrice: nil,
                    purchaseChannel: nil, expirationDate: nil, note: "用于保持迁移前库存不变",
                    createdAt: now, updatedAt: now
                ))
            }
            next.petItems[index].primaryCategory = item.primaryCategory ?? (item.type.contains("食品") ? "宠物食品" : "宠物用品")
            next.petItems[index].secondaryCategory = item.secondaryCategory ?? inferredSecondaryCategory(for: item)
            next.petItems[index].createdAt = item.createdAt ?? now
            next.petItems[index].updatedAt = item.updatedAt ?? now
            if (next.petItems[index].price ?? 0) <= 0,
               let recoveredPrice = latestPetUnitPrice(for: item.id, in: next) {
                next.petItems[index].price = recoveredPrice
            }
        }

        for productID in Set(next.petInventoryTransactions.map(\.productID)) {
            _ = recalculatePetInventoryHistory(
                productID: productID,
                in: &next,
                now: now,
                allowInvalidHistory: true
            )
        }

        for productID in Set(next.petInventoryTransactions.map(\.productID)) {
            let indices = next.petInventoryTransactions.indices.filter {
                next.petInventoryTransactions[$0].productID == productID
            }
            let ordered = indices.sorted { left, right in
                let lhs = next.petInventoryTransactions[left]
                let rhs = next.petInventoryTransactions[right]
                if lhs.occurrenceDate != rhs.occurrenceDate { return lhs.occurrenceDate < rhs.occurrenceDate }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return left < right
            }
            for (offset, index) in ordered.enumerated() {
                guard next.petInventoryTransactions[index].type == .inbound,
                      next.petInventoryTransactions[index].tracksExpirationBatch == nil else { continue }
                let hasLaterUnattributedReduction = ordered.dropFirst(offset + 1).contains { laterIndex in
                    let later = next.petInventoryTransactions[laterIndex]
                    guard later.batchAllocations == nil else { return false }
                    return later.type == .outbound
                        || (later.type == .adjustment && later.quantityChange < 0)
                }
                next.petInventoryTransactions[index].tracksExpirationBatch = !hasLaterUnattributedReduction
            }
        }

        if next.petPalatabilityReviews.isEmpty {
            for item in next.petItems {
                for feedback in item.feedback ?? [] {
                    let pet = next.pets.first { $0.name == feedback.cat }
                    next.petPalatabilityReviews.append(PetPalatabilityReview(
                        id: "legacy-feedback-\(item.id)-\(feedback.id)", productID: item.id,
                        petID: pet?.id ?? "legacy-\(feedback.cat)", petNameSnapshot: feedback.cat,
                        reviewDate: feedback.date, preference: feedback.preference, note: feedback.note,
                        createdAt: now, updatedAt: now
                    ))
                }
            }
        }
        return next
    }

    private func migratedActivities(_ backup: HomeBackup) -> HomeBackup {
        var next = backup
        var knownIDs = Set(next.activities.map(\.id))

        for transaction in next.petInventoryTransactions {
            let activityID = "pet-inventory-\(transaction.id)"
            let action: String
            switch transaction.type {
            case .inbound: action = "入库"
            case .outbound: action = "出库"
            case .adjustment: action = "修正"
            }
            let alreadyRecorded = next.activities.contains { activity in
                activity.type == "pet"
                    && activity.targetId == transaction.productID
                    && activity.action == action
                    && abs((activity.occurredAt ?? 0) - transaction.createdAt) < 1
            }
            guard !alreadyRecorded else { continue }
            guard knownIDs.insert(activityID).inserted else { continue }
            let item = next.petItems.first { $0.id == transaction.productID }
            next.activities.append(ActivityItem(
                id: activityID,
                text: "\(action) · \(item?.displayTitle ?? "已删除物品")",
                time: Self.activityDateText(transaction.occurrenceDate),
                type: "pet",
                targetId: transaction.productID,
                action: action,
                quantity: abs(transaction.quantityChange),
                unit: transaction.unit,
                totalPrice: transaction.totalPrice,
                occurredAt: transaction.createdAt
            ))
        }

        for food in next.foods {
            for purchase in food.purchases ?? [] {
                let activityID = "food-inventory-\(purchase.id)"
                let purchaseDateText = Self.activityDateText(purchase.date)
                let alreadyRecorded = next.activities.contains { activity in
                    activity.type == "food"
                        && activity.targetId == food.id
                        && activity.action == "入库"
                        && activity.time == purchaseDateText
                        && activity.quantity == purchase.quantity
                        && activity.unit == purchase.unit
                }
                guard !alreadyRecorded else { continue }
                guard knownIDs.insert(activityID).inserted else { continue }
                next.activities.append(ActivityItem(
                    id: activityID,
                    text: "入库 · \(food.name)",
                    time: purchaseDateText,
                    type: "food",
                    targetId: food.id,
                    action: "入库",
                    quantity: purchase.quantity,
                    unit: purchase.unit,
                    totalPrice: purchase.price,
                    occurredAt: LitterPredictionService.parse(purchase.date)?.timeIntervalSince1970
                ))
            }
        }

        next.activities.sort { ($0.occurredAt ?? 0) > ($1.occurredAt ?? 0) }
        if next.activities.count > 200 { next.activities = Array(next.activities.prefix(200)) }
        return next
    }

    private func inferredSecondaryCategory(for item: PetItem) -> String {
        let value = "\(item.type) \(item.name)".lowercased()
        if value.contains("猫砂") { return "猫砂" }
        if value.contains("猫粮") { return "猫粮" }
        if value.contains("主食罐") { return "主食罐" }
        if value.contains("零食罐") { return "零食罐" }
        if value.contains("冻干") { return "冻干" }
        if value.contains("汤罐") { return "汤罐" }
        return item.type.contains("食品") ? "其他食品" : "其他用品"
    }

    private func normalizedCategories(in backup: HomeBackup) -> HomeBackup {
        var next = backup
        var categories = next.settings.managedCategories ?? defaultManagedCategories(for: next)

        let petRoots = categories.filter { $0.module == .pet && $0.parentID == nil }
        let foodRoot = petRoots.first { $0.capabilityKey == "petFood" }
        let supplyRoot = petRoots.first { $0.capabilityKey == "petSupply" }
        for item in next.petItems where !item.isArchived {
            let primaryName = item.resolvedPrimaryCategory
            let capability = primaryName.contains("食品") ? "petFood" : "petSupply"
            guard let root = capability == "petFood" ? foodRoot : supplyRoot else { continue }
            let secondaryName = item.resolvedSecondaryCategory
            if !categories.contains(where: {
                $0.module == .pet && $0.parentID == root.id && !$0.isArchived
                    && $0.name.caseInsensitiveCompare(secondaryName) == .orderedSame
            }) {
                let order = categories.filter { $0.module == .pet && $0.parentID == root.id }.count
                categories.append(ManagedCategory(
                    id: "pet-imported-\(UUID().uuidString)", module: .pet, parentID: root.id,
                    name: secondaryName, icon: "tag.fill", sortOrder: order,
                    isSystem: false, capabilityKey: nil, isArchived: false
                ))
            }
        }
        next.settings.managedCategories = categories
        return next
    }

    private func defaultManagedCategories(for backup: HomeBackup) -> [ManagedCategory] {
        func unique(_ names: [String]) -> [String] {
            var seen = Set<String>()
            return names.filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        let petFoodID = "pet-root-food"
        let petSupplyID = "pet-root-supply"
        var values: [ManagedCategory] = [
            ManagedCategory(id: petFoodID, module: .pet, parentID: nil, name: "宠物食品", icon: "takeoutbag.and.cup.and.straw.fill", sortOrder: 0, isSystem: true, capabilityKey: "petFood", isArchived: false),
            ManagedCategory(id: petSupplyID, module: .pet, parentID: nil, name: "宠物用品", icon: "shippingbox.fill", sortOrder: 1, isSystem: true, capabilityKey: "petSupply", isArchived: false)
        ]
        for (index, name) in ["猫粮", "主食罐", "冻干", "零食罐", "汤罐", "其他食品"].enumerated() {
            values.append(ManagedCategory(id: "pet-food-\(index)", module: .pet, parentID: petFoodID, name: name, icon: "takeoutbag.and.cup.and.straw.fill", sortOrder: index, isSystem: false, capabilityKey: nil, isArchived: false))
        }
        for (index, name) in ["猫砂", "除臭用品", "清洁用品", "其他用品"].enumerated() {
            values.append(ManagedCategory(id: "pet-supply-\(index)", module: .pet, parentID: petSupplyID, name: name, icon: "shippingbox.fill", sortOrder: index, isSystem: false, capabilityKey: nil, isArchived: false))
        }

        let foodNames = unique((backup.settings.foodCategoryOrder ?? []) + (backup.settings.foodCategories ?? []).map(\.name) + backup.foods.map(\.category))
        for (index, name) in (foodNames.isEmpty ? ["蔬菜", "水果", "肉类", "乳制品", "包装食品", "其他"] : foodNames).enumerated() {
            values.append(ManagedCategory(id: "food-\(index)", module: .food, parentID: nil, name: name, icon: "refrigerator.fill", sortOrder: index, isSystem: false, capabilityKey: nil, isArchived: false))
        }
        let recipeNames = unique((backup.settings.recipeCollections ?? []) + backup.recipes.compactMap(\.collection))
        for (index, name) in (recipeNames.isEmpty ? ["收藏", "家常菜", "减脂餐", "想尝试"] : recipeNames).enumerated() {
            values.append(ManagedCategory(id: "recipe-\(index)", module: .recipe, parentID: nil, name: name, icon: "list.bullet.clipboard.fill", sortOrder: index, isSystem: false, capabilityKey: nil, isArchived: false))
        }
        return values
    }

    private func defaultManagedBrands(for backup: HomeBackup) -> [ManagedBrand] {
        let now = Date().timeIntervalSince1970
        let defaults = ["Orijen", "皇家", "渴望", "爱肯拿", "巅峰", "K9 Natural", "Instinct", "Nulo", "Wellness"]
        let existingPet = backup.petItems.map(\.brand)
        let existingFood = backup.foods.map(\.brand)
        var names: [String] = []
        for name in defaults + existingPet + existingFood {
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanName.isEmpty, !names.contains(where: { $0.caseInsensitiveCompare(cleanName) == .orderedSame }) else { continue }
            names.append(cleanName)
        }
        return names.enumerated().map { index, name in
            var modules: [ManagedCategoryModule] = []
            if defaults.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
                || existingPet.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { modules.append(.pet) }
            if existingFood.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { modules.append(.food) }
            return ManagedBrand(id: "brand-default-\(index)", name: name, modules: modules.isEmpty ? [.pet] : modules, isArchived: false, createdAt: now, updatedAt: now)
        }
    }

    private func defaultCategoryIcon(_ module: ManagedCategoryModule) -> String {
        switch module {
        case .pet: "tag.fill"
        case .food: "refrigerator.fill"
        case .recipe: "list.bullet.clipboard.fill"
        }
    }

    private func managedCategoryUsageCount(_ category: ManagedCategory) -> Int {
        switch category.module {
        case .pet:
            if category.parentID == nil {
                return activePetItems.filter { $0.resolvedPrimaryCategory == category.name }.count
            }
            return activePetItems.filter { $0.resolvedSecondaryCategory == category.name }.count
        case .food:
            return data.foods.filter { $0.category == category.name }.count
        case .recipe:
            return data.recipes.filter { $0.collection == category.name }.count
        }
    }

    private func appendActivity(
        to backup: inout HomeBackup,
        activityID: String? = nil,
        type: String,
        action: String,
        text: String,
        targetID: String?,
        quantity: Double? = nil,
        unit: String? = nil,
        totalPrice: Double? = nil,
        storedDate: String? = nil,
        occurredAt: Double = Date().timeIntervalSince1970
    ) {
        let dateText = Self.activityDateText(storedDate)
        backup.activities.insert(
            ActivityItem(
                id: activityID ?? UUID().uuidString,
                text: text,
                time: dateText,
                type: type,
                targetId: targetID,
                action: action,
                quantity: quantity,
                unit: unit,
                totalPrice: totalPrice,
                occurredAt: occurredAt
            ),
            at: 0
        )
        if backup.activities.count > 200 {
            backup.activities.removeLast(backup.activities.count - 200)
        }
    }

    private static func activityDateText(_ storedDate: String?) -> String {
        let storage = DateFormatter()
        storage.locale = Locale(identifier: "zh_CN")
        storage.calendar = Calendar(identifier: .gregorian)
        storage.dateFormat = "yyyy-MM-dd"
        let date = storedDate.flatMap { storage.date(from: $0) } ?? Date()
        let display = DateFormatter()
        display.locale = Locale(identifier: "zh_CN")
        display.calendar = Calendar(identifier: .gregorian)
        display.dateFormat = "yyyy年M月d日"
        return display.string(from: date)
    }

    @discardableResult
    private func fail(_ message: String) -> Bool {
        lastError = message
        NativeHaptics.error()
        return false
    }

    @discardableResult
    private func commit(_ next: HomeBackup) -> Bool {
        do {
            let scoped = storageScope == .petManager ? PetBackupTransfer.project(next) : next
            let encoded: Data
            if storageScope == .petManager {
                encoded = try PetBackupTransfer.encode(scoped)
            } else {
                encoded = try encoder.encode(scoped)
            }
            try encoded.write(to: fileURL, options: .atomic)
            data = scoped
            return true
        } catch {
            lastError = "本机数据保存失败：\(error.localizedDescription)"
            NativeHaptics.error()
            return false
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
