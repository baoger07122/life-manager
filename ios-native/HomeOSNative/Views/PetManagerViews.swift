import SwiftUI
import UniformTypeIdentifiers

enum PetManagerTab: Hashable {
    case pet
    case settings
}

struct PetManagerRootView: View {
    @EnvironmentObject private var store: HomeStore
    @State private var selection = PetManagerTab.pet
    @State private var didRunUITestReset = false

    var body: some View {
        TabView(selection: $selection) {
            PetView()
                .tabItem {
                    Label("宠物", systemImage: "pawprint.fill")
                        .accessibilityIdentifier("pet-manager-tab-pet")
                }
                .tag(PetManagerTab.pet)

            PetManagerSettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                        .accessibilityIdentifier("pet-manager-tab-settings")
                }
                .tag(PetManagerTab.settings)
        }
        .tint(HomeTheme.blue)
        #if DEBUG
        .task {
            if !didRunUITestReset,
               ProcessInfo.processInfo.arguments.contains("-codex-reset-pet-manager-data") {
                didRunUITestReset = true
                store.clearAll()
            }
        }
        #endif
    }
}

struct PetManagerSettingsView: View {
    @EnvironmentObject private var store: HomeStore
    @State private var exporting = false
    @State private var importing = false
    @State private var pendingImport: PetBackupImportPlan?
    @State private var importError: String?

    private var hasPetData: Bool {
        PetBackupImportSummary(backup: store.data).hasPetData
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PageTitle(title: "设置")
                    .padding(.horizontal, HomeMetrics.pageInset)
                    .padding(.top, 18)
                    .padding(.bottom, 8)

                List {
                    if !hasPetData {
                        Section("开始使用") {
                            Text("宠物数据与 Home OS 分开保存。可以从旧 App 导入宠物备份，也可以直接新建宠物档案和物品。")
                                .font(HomeTypography.body)
                                .foregroundStyle(HomeTheme.muted)
                            importButton(title: "从原 App 备份导入", prominent: true)
                        }
                    }

                    Section("宠物管理") {
                        NavigationLink {
                            PetManagementView()
                        } label: {
                            Label("宠物档案", systemImage: "cat.fill")
                        }
                        NavigationLink {
                            PetEventCategorySettingsView()
                        } label: {
                            Label("事项类型", systemImage: "tag.fill")
                        }
                        NavigationLink {
                            PetPreferenceSummaryView()
                        } label: {
                            Label("猫咪偏好", systemImage: "heart.fill")
                        }
                    }

                    Section("宠物物品配置") {
                        NavigationLink {
                            CategoryManagementView(allowedModules: [.pet])
                        } label: {
                            Label("宠物分类", systemImage: "folder.fill")
                        }
                        NavigationLink {
                            BrandManagementView(allowedModules: [.pet])
                        } label: {
                            Label("宠物品牌", systemImage: "tag")
                        }
                        NavigationLink {
                            PetPackageTypeManagementView()
                        } label: {
                            Label("包装形式", systemImage: "shippingbox")
                        }
                    }

                    Section("宠物数据") {
                        Button {
                            exporting = true
                            NativeHaptics.tap()
                        } label: {
                            Label("导出宠物备份", systemImage: "square.and.arrow.up")
                        }
                        Button {
                            importing = true
                            NativeHaptics.tap()
                        } label: {
                            Label("导入宠物备份", systemImage: "square.and.arrow.down")
                        }
                        LabeledContent("宠物", value: "\(store.data.pets.count) 只")
                        LabeledContent("物品", value: "\(store.data.petItems.count) 件")
                        LabeledContent("事项", value: "\(store.data.petEvents.count) 项")
                    }

                    Section("版本") {
                        LabeledContent {
                            Text(appVersion)
                                .accessibilityIdentifier("pet-manager-app-version")
                        } label: {
                            Text("宠物管家")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .listSectionSpacing(14)
                .environment(\.defaultMinListRowHeight, 48)
                .tint(HomeTheme.blue)
                .scrollContentBackground(.hidden)
            }
            .background(HomeTheme.background)
            .fileExporter(
                isPresented: $exporting,
                document: BackupDocument(data: store.encodedBackup()),
                contentType: .json,
                defaultFilename: "pet-manager-backup"
            ) { result in
                if case .failure(let error) = result { store.lastError = error.localizedDescription }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url): prepareImport(from: url)
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled { importError = error.localizedDescription }
                }
            }
            .sheet(item: $pendingImport) { plan in
                PetBackupImportReviewView(
                    plan: plan,
                    onCancel: { pendingImport = nil },
                    onImport: { replaceWith(plan) }
                )
            }
            .alert("导入失败", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("知道了") { importError = nil }
            } message: {
                Text(importError ?? "")
            }
            .alert("提示", isPresented: Binding(
                get: { store.lastError != nil },
                set: { if !$0 { store.lastError = nil } }
            )) {
                Button("知道了") { store.lastError = nil }
            } message: {
                Text(store.lastError ?? "")
            }
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "未知"
        let build = info["CFBundleVersion"] as? String ?? "未知"
        return "\(version) (\(build))"
    }

    @ViewBuilder
    private func importButton(title: String, prominent: Bool) -> some View {
        if prominent {
            Button {
                importing = true
                NativeHaptics.tap()
            } label: {
                Label(title, systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("pet-manager-import-button")
            .buttonStyle(HomePrimaryButtonStyle())
        } else {
            Button {
                importing = true
                NativeHaptics.tap()
            } label: {
                Label(title, systemImage: "square.and.arrow.down")
            }
            .accessibilityIdentifier("pet-manager-import-button")
        }
    }

    private func prepareImport(from url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let bytes = try Data(contentsOf: url)
            pendingImport = try PetBackupTransfer.prepareImport(
                bytes,
                resourceDirectory: url.deletingLastPathComponent()
            )
        } catch {
            importError = error.localizedDescription
        }
    }

    private func replaceWith(_ plan: PetBackupImportPlan) {
        guard store.replacePetData(with: plan) else {
            importError = store.lastError ?? "宠物数据未能写入本机。"
            store.lastError = nil
            pendingImport = nil
            return
        }
        pendingImport = nil
        NativeHaptics.success()
    }
}

private struct PetBackupImportReviewView: View {
    let plan: PetBackupImportPlan
    let onCancel: () -> Void
    let onImport: () -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Label(plan.origin.title, systemImage: "doc.text.magnifyingglass")
                    .font(HomeTypography.sectionTitle)
                    .foregroundStyle(HomeTheme.blue)

                Text("将提取其中的宠物数据。食品、菜谱和其他非宠物内容不会导入。")
                    .font(HomeTypography.body)
                    .foregroundStyle(HomeTheme.muted)

                VStack(alignment: .leading, spacing: 10) {
                    summaryRow("宠物档案", plan.summary.petProfiles)
                    summaryRow("宠物物品", plan.summary.petItems)
                    summaryRow("事项类型", plan.summary.eventCategories)
                    summaryRow("事项", plan.summary.petEvents)
                    summaryRow("库存流水", plan.summary.inventoryTransactions)
                    summaryRow("日期批次分配", plan.summary.balanceAllocations)
                    summaryRow("商品评价", plan.summary.productReviews)
                    summaryRow("猫咪评价", plan.summary.palatabilityReviews)
                    summaryRow("猫砂操作", plan.summary.litterOperations)
                    summaryRow("宠物分类", plan.summary.petCategories)
                    summaryRow("宠物品牌", plan.summary.petBrands)
                    summaryRow("图片", plan.summary.images)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HomeTheme.background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Text("继续后会替换宠物管家当前的宠物数据。旧 App 数据不会被修改。")
                    .font(HomeTypography.supporting)
                    .foregroundStyle(HomeTheme.muted)

                Spacer(minLength: 0)

                Button("确认导入并替换", role: .destructive, action: onImport)
                    .buttonStyle(HomePrimaryButtonStyle())
                    .accessibilityIdentifier("pet-manager-confirm-import")
                Button("取消", action: onCancel)
                    .buttonStyle(HomeSecondaryButtonStyle())
            }
            .padding(20)
            .background(HomeTheme.card)
            .navigationTitle("核对宠物备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onCancel)
                }
            }
        }
        .presentationDetents([.large])
    }

    private func summaryRow(_ title: String, _ count: Int) -> some View {
        HStack {
            Text(title).font(HomeTypography.body)
            Spacer()
            Text("\(count)").font(HomeTypography.body.weight(.semibold)).monospacedDigit()
        }
    }
}

private struct PetPackageTypeManagementView: View {
    @EnvironmentObject private var store: HomeStore
    @State private var draftName = ""
    @State private var showingAdd = false

    var body: some View {
        List {
            if store.petPackageTypes.isEmpty {
                EmptyState(icon: "shippingbox", title: "暂无包装形式", message: "可以添加宠物食品使用的包装单位。")
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(store.petPackageTypes, id: \.self) { name in
                    Text(name)
                        .font(HomeTypography.body)
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                _ = store.removePetPackageType(name)
                            }
                        }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(HomeTheme.background)
        .navigationTitle("包装形式")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button {
                draftName = ""
                showingAdd = true
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("添加包装形式")
        }
        .alert("添加包装形式", isPresented: $showingAdd) {
            TextField("例如：袋、罐、盒", text: $draftName)
            Button("取消", role: .cancel) {}
            Button("保存") { _ = store.addPetPackageType(draftName) }
        }
        .alert("提示", isPresented: Binding(
            get: { store.lastError != nil },
            set: { if !$0 { store.lastError = nil } }
        )) {
            Button("知道了") { store.lastError = nil }
        } message: {
            Text(store.lastError ?? "")
        }
    }
}
