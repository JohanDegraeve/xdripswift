//
//  BluetoothPeripheralsView.swift
//  xdrip
//
//  Created by Paul Plant on 19/6/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

// MARK: - Navigation

/// Native SwiftUI navigation owner for the Bluetooth tab.
struct BluetoothPeripheralsNavigationView: View {
    @StateObject private var router: BluetoothPeripheralsRouter
    @StateObject private var viewModel: BluetoothPeripheralsViewModel
    @ObservedObject private var novoPenDevices: NovoPenDevicesModel
    @ObservedObject private var careSens: CareSensDual
    @State private var lastSensorHealthDetailRequest = 0

    private let coreDataManager: CoreDataManager
    private let bluetoothPeripheralManager: BluetoothPeripheralManaging
    private let watchManager: WatchManager?
    private let sensorProvider: ActiveSensorProviding?
    private let sensorHealthDetailRequest: Int

    init(
        coreDataManager: CoreDataManager,
        bluetoothPeripheralManager: BluetoothPeripheralManaging,
        watchManager: WatchManager?,
        sensorProvider: ActiveSensorProviding?,
        novoPenDevices: NovoPenDevicesModel,
        careSens: CareSensDual,
        sensorHealthDetailRequest: Int = 0
    ) {
        self.coreDataManager = coreDataManager
        self.bluetoothPeripheralManager = bluetoothPeripheralManager
        self.watchManager = watchManager
        self.sensorProvider = sensorProvider
        self.sensorHealthDetailRequest = sensorHealthDetailRequest
        self.novoPenDevices = novoPenDevices
        self.careSens = careSens
        _router = StateObject(wrappedValue: BluetoothPeripheralsRouter())
        _viewModel = StateObject(wrappedValue: BluetoothPeripheralsViewModel(
            bluetoothPeripheralManager: bluetoothPeripheralManager, watchManager: watchManager
        ))
    }

    var body: some View {
        navigationContent
        .tint(ConstantsAppColors.navigationTint)
        .colorScheme(.dark)
        .onAppear(perform: handleSensorHealthDetailRequest)
        .onChange(of: sensorHealthDetailRequest) { _ in handleSensorHealthDetailRequest() }
    }

    @ViewBuilder private var navigationContent: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            NavigationSplitView {
                BluetoothPeripheralsView(viewModel: viewModel, router: router, novoPenDevices: novoPenDevices, careSens: careSens)
                    .navigationSplitViewColumnWidth(min: 300, ideal: 350, max: 430)
            } detail: {
                NavigationStack(path: $router.path) {
                    BluetoothIPadPlaceholderView()
                        .navigationDestination(for: BluetoothPeripheralsRoute.self, destination: destination)
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            NavigationStack(path: $router.path) {
                BluetoothPeripheralsView(viewModel: viewModel, router: router, novoPenDevices: novoPenDevices, careSens: careSens)
                    .navigationDestination(for: BluetoothPeripheralsRoute.self, destination: destination)
            }
        }
    }

    @ViewBuilder private func destination(for route: BluetoothPeripheralsRoute) -> some View {
        switch route.destination {
        case .categories:
            BluetoothPeripheralCategorySelectionView(viewModel: viewModel, router: router)

        case .glucoseMeterTypes:
            List {
                Section {
                    Button {
                        router.path.append(BluetoothPeripheralsRoute(careSens.isRegistered ? .careSens : .addCareSens))
                    } label: {
                        BluetoothPeripheralSelectionRow(title: CareSensDual.name, subtitle: nil, icon: Image(decorative: "glucose-meter"))
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(ConstantsUI.listBackGroundColor)
            .navigationTitle(Texts_CareSens.glucoseMeters)
            .navigationBarTitleDisplayMode(.large)
            .onlineHelp(.devices)

        case .addCareSens:
            CareSensAddView(meter: careSens) {
                router.path = [BluetoothPeripheralsRoute(.careSens)]
            }

        case .careSens:
            CareSensDetailView(meter: careSens, onRemove: router.closeCurrentView)

        case .novoPenTypes:
            NovoPenTypeSelectionView(router: router)

        case let .addNovoPen(model):
            NovoPenAddView(model: model, devices: novoPenDevices) { serial in
                router.path = [BluetoothPeripheralsRoute(.novoPen(serial))]
            }

        case let .novoPen(serial):
            if let pen = novoPenDevices.pens[serial] {
                NovoPenDetailView(
                    serial: serial,
                    pen: pen,
                    devices: novoPenDevices,
                    coreDataManager: coreDataManager,
                    close: router.closeCurrentView
                )
            }

        case let .types(category):
            BluetoothPeripheralTypeSelectionView(category: category, viewModel: viewModel, router: router)

        case let .dexcomConnectionMode(type):
            DexcomConnectionModeSelectionView(type: type, router: router)

        case let .sensorCodeCapture(capture):
            SensorStartCodeView(
                configuration: capture.configuration,
                initialCode: capture.initialCode,
                initialLabel: capture.initialLabel,
                onCancel: router.closeCurrentView,
                onManualEntry: { selectCode in
                    router.showManualSensorCodeEntry(DexcomManualSensorCodeEntry(
                        title: capture.configuration.title,
                        message: capture.configuration.manualEntryMessage,
                        placeholder: capture.configuration.placeholder,
                        onSelect: { code in
                            selectCode(code)
                            router.closeCurrentView()
                        }
                    ))
                },
                onSubmit: { code, label in
                    capture.onSubmit(code, label)
                    if capture.dismissAfterSubmit {
                        router.closeCurrentView()
                    }
                }
            )

        case let .manualSensorCodeEntry(entry):
            SensorManualCodeEntryView(
                title: entry.title,
                message: entry.message,
                placeholder: entry.placeholder,
                onSelect: entry.onSelect
            )

        case let .libreSetup(type, serial):
            LibreSetupView(router: router, type: type, recoverySerial: serial, peripheralManager: bluetoothPeripheralManager)

        case let .peripheral(bluetoothPeripheral, bluetoothPeripheralType, dexcomConfiguration, librePairing):
            BluetoothPeripheralDetailContainerView(
                bluetoothPeripheral: bluetoothPeripheral,
                bluetoothPeripheralType: bluetoothPeripheralType,
                dexcomConfiguration: dexcomConfiguration,
                librePairing: librePairing,
                coreDataManager: coreDataManager,
                bluetoothPeripheralManager: bluetoothPeripheralManager,
                watchManager: watchManager,
                sensorProvider: sensorProvider,
                router: router,
                viewModel: viewModel
            )

        case let .textEntry(textEntry):
            BluetoothPeripheralTextEntryView(textEntry: textEntry, close: router.closeCurrentView)

        case let .selectionList(selectionList):
            BluetoothPeripheralSelectionListView(selectionList: selectionList, close: router.closeCurrentView)

        case let .readSuccess(display, transmitterTitle):
            TransmitterReadSuccessView(display: display, transmitterTitle: transmitterTitle)

        case let .signalStrength(peripheral):
            BluetoothSignalStrengthView(peripheral: peripheral, manager: bluetoothPeripheralManager)

        case let .batteryHistory(peripheralObjectID):
            BatteryHistoryView(
                peripheralObjectID: peripheralObjectID,
                manager: BatteryHistoryManager(coreDataManager: coreDataManager)
            )
        }
    }

    /// Opens the current transmitter detail only after the user taps its in-app banner.
    private func handleSensorHealthDetailRequest() {
        guard sensorHealthDetailRequest > 0,
              sensorHealthDetailRequest != lastSensorHealthDetailRequest,
              let transmitter = bluetoothPeripheralManager.getCGMTransmitter() as? BluetoothTransmitter,
              let peripheral = bluetoothPeripheralManager.getBluetoothPeripheral(for: transmitter) else { return }

        lastSensorHealthDetailRequest = sensorHealthDetailRequest
        router.path.removeAll()
        router.openPeripheral(peripheral, type: peripheral.bluetoothPeripheralType())
    }
}

private struct BluetoothIPadPlaceholderView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Color(.colorTertiary))

            Text(Texts_BluetoothPeripheralsView.screenTitle)
                .font(.title2.weight(.semibold))
                .foregroundStyle(Color(.colorPrimary))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ConstantsUI.listBackGroundColor.ignoresSafeArea())
        .accessibilityElement(children: .combine)
    }
}

/// Owns one peripheral detail state for as long as its NavigationStack destination is visible.
private struct BluetoothPeripheralDetailContainerView: View {
    @StateObject private var state: BluetoothPeripheralDetailState
    private let watchManager: WatchManager?
    private let isOnboarding: Bool
    private let closeOnboarding: () -> Void

    init(
        bluetoothPeripheral: BluetoothPeripheral?,
        bluetoothPeripheralType: BluetoothPeripheralType,
        dexcomConfiguration: DexcomAddConfiguration?,
        librePairing: LibreSetupPairing?,
        coreDataManager: CoreDataManager,
        bluetoothPeripheralManager: BluetoothPeripheralManaging,
        watchManager: WatchManager?,
        sensorProvider: ActiveSensorProviding?,
        router: BluetoothPeripheralsRouter,
        viewModel: BluetoothPeripheralsViewModel
    ) {
        self.watchManager = watchManager
        isOnboarding = dexcomConfiguration != nil
        closeOnboarding = {
            router.path.removeAll()
            viewModel.reload()
        }
        _state = StateObject(wrappedValue: BluetoothPeripheralDetailState(
            bluetoothPeripheral: bluetoothPeripheral,
            expectedBluetoothPeripheralType: bluetoothPeripheralType,
            dexcomConfiguration: dexcomConfiguration,
            librePairing: librePairing,
            coreDataManager: coreDataManager,
            bluetoothPeripheralManager: bluetoothPeripheralManager,
            sensorProvider: sensorProvider,
            closeDetailView: {
                if dexcomConfiguration != nil {
                    router.path.removeAll()
                } else {
                    router.closeCurrentView()
                }
                viewModel.reload()
            },
            presentTextEntryView: router.showTextEntry,
            presentSelectionListView: router.showSelectionList,
            presentReadSuccessView: router.showReadSuccess,
            presentBatteryHistoryView: router.showBatteryHistory,
            presentSignalStrengthView: router.showSignalStrength,
            presentLibre3Setup: {
                if let bluetoothPeripheral {
                    bluetoothPeripheralManager.setConnectionEnabled(false, for: bluetoothPeripheral)
                    bluetoothPeripheralManager.setBluetoothTransmitterToNil(forBluetoothPeripheral: bluetoothPeripheral)
                }
                router.path.append(BluetoothPeripheralsRoute(.libreSetup(.Libre3Type, bluetoothPeripheral?.blePeripheral.sensorSerialNumber)))
            }
        ))
    }

    var body: some View {
        BluetoothPeripheralDetailView(state: state, watchManager: watchManager)
            .navigationBarBackButtonHidden(isOnboarding)
            .toolbar {
                if isOnboarding {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(action: closeOnboarding) {
                            Image(systemName: "chevron.left")
                        }
                        .foregroundStyle(ConstantsAppColors.toolbarNeutralAction)
                    }
                }
            }
            .onDisappear(perform: state.stop)
    }
}

// MARK: - Peripheral List

/// Lists configured peripherals and keeps their connection status current while visible.
struct BluetoothPeripheralsView: View {
    @ObservedObject var viewModel: BluetoothPeripheralsViewModel
    @ObservedObject var router: BluetoothPeripheralsRouter
    @ObservedObject var novoPenDevices: NovoPenDevicesModel
    @ObservedObject var careSens: CareSensDual
    @AppStorage(UserDefaults.Key.hideInactiveBluetoothDevices.rawValue) private var hideInactiveDevices = false

    var body: some View {
        let showsNovoPens = NovoPenDevicesModel.canScan && !novoPenDevices.pens.isEmpty

        let hasInactiveDevices = viewModel.sections.contains(where: \.hasInactiveRows)
        let hasVisibleDevices = viewModel.sections.contains { !$0.visibleRows(hidingInactive: hideInactiveDevices).isEmpty }

        List {
            if hasInactiveDevices {
                Toggle(Texts_CareSens.hideInactive, isOn: $hideInactiveDevices)
                .toggleStyle(.switch)
            }

            if !hasVisibleDevices && !showsNovoPens && !careSens.isRegistered {
                Text(hasInactiveDevices ? Texts_CareSens.noActiveDevices : Texts_BluetoothPeripheralsView.noBluetoothPeripheralsConfigured)
                    .foregroundStyle(Color(.colorSecondary))
            }

            ForEach(viewModel.sections) { section in
                let rows = section.visibleRows(hidingInactive: hideInactiveDevices)
                if !rows.isEmpty {
                    Section {
                        deviceRows(rows)
                    } header: {
                        BluetoothPeripheralSectionHeaderView(
                            title: section.category.rawValue,
                            systemImage: section.systemImage,
                            hiddenCount: section.rows.count - rows.count
                        )
                    }
                }
            }

            if showsNovoPens {
                Section {
                    ForEach(novoPenDevices.pens.keys.sorted(), id: \.self) { serial in
                        if let pen = novoPenDevices.pens[serial] {
                            Button {
                                router.path.append(BluetoothPeripheralsRoute(.novoPen(serial)))
                            } label: {
                                NovoPenDeviceListRow(pen: pen)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(pen.colour?.title ?? "")
                            .contentShape(Rectangle())
                        }
                    }
                } header: {
                    BluetoothPeripheralSectionHeaderView(title: Texts_NovoPen.scanResultTitle, systemImage: "syringe")
                }
            }

            if careSens.isRegistered {
                Section {
                    Button {
                        router.path.append(BluetoothPeripheralsRoute(.careSens))
                    } label: {
                        CareSensDeviceListRow(status: careSens.status, lastSync: careSens.lastSync, requiresReview: careSens.review != nil)
                    }
                    .buttonStyle(.plain)
                } header: {
                    BluetoothPeripheralSectionHeaderView(title: Texts_CareSens.glucoseMeters, icon: Image(decorative: "glucose-meter"))
                        .imageScale(.large)
                }
            }

        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(Texts_BluetoothPeripheralsView.screenTitle)
        .navigationBarTitleDisplayMode(.large)
        .colorScheme(.dark)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                OnlineHelpButton(topic: .devices)

                Button(action: showAddFlow) {
                    Image(systemName: "plus")
                }
                .tint(ConstantsAppColors.toolbarAction)
            }
        }
        .alert(item: $viewModel.pendingAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text(Texts_Common.Ok))
            )
        }
        .onAppear(perform: startStatusUpdates)
        .onDisappear(perform: stopStatusUpdates)
    }

    private func deviceRows(_ rows: [BluetoothPeripheralListRow]) -> some View {
        ForEach(rows) { row in
            Button {
                open(row: row)
            } label: {
                BluetoothPeripheralListRowView(row: row)
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .listRowBackground(row.connectionStatus.rowBackgroundColor)
        }
    }

    private func showAddFlow() {
        router.showAddPeripheralCategories()
    }

    private func open(row: BluetoothPeripheralListRow) {
        router.openPeripheral(row.bluetoothPeripheral, type: row.bluetoothPeripheral.bluetoothPeripheralType())
    }

    private func startStatusUpdates() {
        viewModel.startStatusUpdates()
    }

    private func stopStatusUpdates() {
        viewModel.stopStatusUpdates()
    }
}

// MARK: - Add Peripheral

/// First add-peripheral step, selecting the required device category.
struct BluetoothPeripheralCategorySelectionView: View {
    @ObservedObject var viewModel: BluetoothPeripheralsViewModel
    @ObservedObject var router: BluetoothPeripheralsRouter

    var body: some View {
        List {
            Section {
                ForEach(BluetoothPeripheralCategory.allCases, id: \.rawValue) { category in
                    Button {
                        select(category: category)
                    } label: {
                        BluetoothPeripheralSelectionRow(
                            title: category.rawValue,
                            subtitle: typeCountSubtitle(viewModel.bluetoothPeripheralTypes(for: category).count),
                            systemImage: category.systemImage()
                        )
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                }

                if NovoPenDevicesModel.canScan {
                    Button {
                        router.path.append(BluetoothPeripheralsRoute(.novoPenTypes))
                    } label: {
                        BluetoothPeripheralSelectionRow(
                            title: Texts_NovoPen.scanResultTitle,
                            subtitle: typeCountSubtitle(NovoPenModel.allCases.count),
                            systemImage: "syringe"
                        )
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                }

                Button {
                    router.path.append(BluetoothPeripheralsRoute(.glucoseMeterTypes))
                } label: {
                    BluetoothPeripheralSelectionRow(
                        title: Texts_CareSens.glucoseMeters,
                        subtitle: typeCountSubtitle(1),
                        icon: Image(decorative: "glucose-meter")
                    )
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(Texts_BluetoothPeripheralsView.selectCategory)
        .navigationBarTitleDisplayMode(.large)
        .onlineHelp(.devices)
        .colorScheme(.dark)
        .alert(item: $viewModel.pendingAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text(Texts_Common.Ok))
            )
        }
    }

    private func select(category: BluetoothPeripheralCategory) {
        guard viewModel.validateCanAdd(category: category) else { return }

        router.showPeripheralTypes(category: category)
    }

}

private func typeCountSubtitle(_ count: Int) -> String {
    String.localizedStringWithFormat(Texts_NovoPen.deviceTypeCount, count)
}

/// The two NFC pen models use their own setup route and share the same reader.
private struct NovoPenTypeSelectionView: View {
    @ObservedObject var router: BluetoothPeripheralsRouter

    var body: some View {
        List {
            Section {
                ForEach(NovoPenModel.allCases, id: \.self) { model in
                    Button {
                        router.path.append(BluetoothPeripheralsRoute(.addNovoPen(model)))
                    } label: {
                        BluetoothPeripheralSelectionRow(
                            title: model.title,
                            subtitle: model.doseSpecification,
                            systemImage: "syringe",
                            colourSwatches: model.bodyColours
                        )
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .accessibilityHint(model.colourNames)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(Texts_NovoPen.scanResultTitle)
        .navigationBarTitleDisplayMode(.large)
        .onlineHelp(.devices)
        .colorScheme(.dark)
    }
}

/// Second add-peripheral step, selecting a supported peripheral type.
struct BluetoothPeripheralTypeSelectionView: View {
    let category: BluetoothPeripheralCategory

    @Environment(\.openURL) private var openURL
    @ObservedObject var viewModel: BluetoothPeripheralsViewModel
    @ObservedObject var router: BluetoothPeripheralsRouter

    var body: some View {
        List {
            ForEach(viewModel.bluetoothPeripheralTypeSections(for: category), id: \.self) { types in
                Section {
                    ForEach(types, id: \.rawValue) { type in
                        Button {
                            open(type: type)
                        } label: {
                            BluetoothPeripheralSelectionRow(
                                title: type.selectionTitle,
                                subtitle: type.selectionSubtitle,
                                systemImage: category.systemImage()
                            )
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())
                    }
                } footer: {
                    footerView
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .navigationTitle(category.rawValue)
        .navigationBarTitleDisplayMode(.large)
        .onlineHelp(category.onlineHelpTopic)
        .colorScheme(.dark)
    }

    private func open(type bluetoothPeripheralType: BluetoothPeripheralType) {
        switch bluetoothPeripheralType {
        case .Libre2Type, .Libre2Gen2Type, .Libre3Type:
            router.path.append(BluetoothPeripheralsRoute(.libreSetup(bluetoothPeripheralType, nil)))
        case .DexcomType, .DexcomG7Type:
            router.showDexcomConnectionMode(type: bluetoothPeripheralType)
        default:
            router.openPeripheral(nil, type: bluetoothPeripheralType)
        }
    }

    @ViewBuilder private var footerView: some View {
        switch category {
        case .HeartBeat:
            footerText(Texts_BluetoothPeripheralsView.heartbeatDeviceFooter)
        case .M5Stack:
            VStack(alignment: .leading, spacing: 6) {
                footerText(Texts_BluetoothPeripheralsView.m5StackDeviceFooter)

                Button {
                    if let url = URL(string: "https://m5stack.com") {
                        openURL(url)
                    }
                } label: {
                    Text("m5stack.com")
                }
            }
        case .CGM:
            EmptyView()
        }
    }

    private func footerText(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(ConstantsUI.listSectionFooterTextColor)
            .padding(.bottom, ConstantsUI.listSectionFooterBottomPadding)
    }
}

/// Choose the connection mode before adding a G6 or G7.
private struct DexcomConnectionModeSelectionView: View {
    let type: BluetoothPeripheralType
    @ObservedObject var router: BluetoothPeripheralsRouter

    @State private var selectedMode: DexcomConnectionMode?

    var body: some View {
        List {
            Section {
                modeButton(mode: .primary, title: Texts_BluetoothPeripheralView.primaryModePickerOption)
                modeButton(mode: .coexistence, title: Texts_BluetoothPeripheralView.coexistenceModePickerOption)
            }

            if let selectedMode {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        DexcomConnectionModeDiagram(mode: selectedMode)
                            .padding(.horizontal, 12)
                            .accessibilityHidden(true)

                        Text(selectedMode == .primary
                            ? Texts_BluetoothPeripheralView.primaryModeAddFlowMessage
                            : Texts_BluetoothPeripheralView.coexistenceModeAddFlowMessage)
                            .font(.subheadline)
                            .foregroundStyle(ConstantsAppColors.rowDetailText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } footer: {
                    if type == .DexcomType {
                        Text(Texts_BluetoothPeripheralView.dexcomG6ModeSelectionFooter)
                            .foregroundStyle(ConstantsUI.listSectionFooterTextColor)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor.ignoresSafeArea())
        .navigationTitle(Texts_BluetoothPeripheralView.connectionMode)
        .navigationBarTitleDisplayMode(.large)
        .colorScheme(.dark)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(Texts_Common.Ok) {
                    guard let selectedMode else { return }
                    // Selecting a row only changes the explanation. OK starts the selected flow.
                    let configuration = DexcomAddConfiguration(useOtherApp: selectedMode == .coexistence)
                    if type == .DexcomG7Type, selectedMode == .primary {
                        captureDexcomG7SensorCode(configuration)
                    } else {
                        router.showDexcomTransmitterID(type: type, configuration: configuration)
                    }
                }
                .tint(ConstantsAppColors.toolbarAction)
                .disabled(selectedMode == nil)
            }
        }
    }

    private func modeButton(mode: DexcomConnectionMode, title: String) -> some View {
        Button {
            selectedMode = mode
        } label: {
            HStack(spacing: 12) {
                Image(systemName: mode.systemImage)
                    .foregroundStyle(mode.color)
                    .font(.title3)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(title)
                    .foregroundStyle(ConstantsAppColors.rowTitleText)
                Spacer(minLength: 8)
                Image(systemName: selectedMode == mode ? "checkmark.circle.fill" : "checkmark.circle")
                    .foregroundStyle(selectedMode == mode ? Color.green : Color(.colorQuaternary).opacity(0.5))
                    .font(.title3)
                    .frame(width: 24)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedMode == mode ? .isSelected : [])
    }

    private func captureDexcomG7SensorCode(_ configuration: DexcomAddConfiguration) {
        router.showSensorCodeCapture(DexcomSensorCodeCapture(
            configuration: .g7,
            initialCode: "",
            initialLabel: nil,
            dismissAfterSubmit: false,
            onSubmit: { code, label in
                guard code.count == 4 else { return }
                // Keep the pairing code with the selected mode before asking for the Bluetooth name.
                var updatedConfiguration = configuration
                updatedConfiguration.sensorLabel = label ?? DexcomG6SensorLabel(
                    sensorCode: code,
                    lotNumber: "",
                    serialNumber: ""
                )
                router.showDexcomTransmitterID(type: .DexcomG7Type, configuration: updatedConfiguration)
            }
        ))
    }
}

/// Show which app controls the connection and where xDrip receives readings.
private struct DexcomConnectionModeDiagram: View {
    let mode: DexcomConnectionMode

    var body: some View {
        GeometryReader { geometry in
            let appWidth = min(136.0, geometry.size.width * 0.48)
            let sensorX = geometry.size.width - 30
            let connectionEnd = sensorX - 32
            let connectionStart = appWidth + 5

            // The primary connection stays on the top row.
            let primaryY = 32.0

            ZStack(alignment: .topLeading) {
                // The primary connection has an arrow at both ends.
                Path { path in
                    path.move(to: CGPoint(x: connectionStart, y: primaryY))
                    path.addLine(to: CGPoint(x: connectionEnd - 3, y: primaryY))

                    path.move(to: CGPoint(x: connectionStart + 6, y: primaryY - 5))
                    path.addLine(to: CGPoint(x: connectionStart, y: primaryY))
                    path.addLine(to: CGPoint(x: connectionStart + 6, y: primaryY + 5))

                    path.move(to: CGPoint(x: connectionEnd - 9, y: primaryY - 5))
                    path.addLine(to: CGPoint(x: connectionEnd - 3, y: primaryY))
                    path.addLine(to: CGPoint(x: connectionEnd - 9, y: primaryY + 5))
                }
                .stroke(mode == .primary ? ConstantsAppColors.dexcomPrimaryMode : Color(white: 0.55), style: StrokeStyle(lineWidth: mode == .primary ? 3.5 : 1.5, lineCap: .round, lineJoin: .round))

                connectionLabel(Texts_BluetoothPeripheralView.primaryMode, width: connectionEnd - connectionStart - 10)
                    .offset(x: connectionStart + 8, y: primaryY - 19)

                if mode == .coexistence {
                    connectionLabel(Texts_BluetoothPeripheralView.coexistenceMode, width: connectionEnd - connectionStart - 10)
                        .offset(x: connectionStart + 8, y: 77)

                    // Draw the dotted line separately so the arrow into xDrip stays solid.
                    Path { path in
                        path.move(to: CGPoint(x: connectionStart, y: 96))
                        path.addLine(to: CGPoint(x: connectionEnd - 3, y: 96))
                    }
                    .stroke(ConstantsAppColors.dexcomCoexistenceMode, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, dash: [1, 6]))

                    Path { path in
                        path.move(to: CGPoint(x: connectionStart + 6, y: 91))
                        path.addLine(to: CGPoint(x: connectionStart, y: 96))
                        path.addLine(to: CGPoint(x: connectionStart + 6, y: 101))
                    }
                    .stroke(ConstantsAppColors.dexcomCoexistenceMode, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                }

                appTile(ConstantsHomeView.applicationName, width: appWidth, showsAppIcon: true)
                    .position(x: appWidth / 2, y: mode == .primary ? 32 : 96)

                if mode == .coexistence {
                    appTile(Texts_BluetoothPeripheralView.connectionDiagramOtherApp, width: appWidth)
                        .position(x: appWidth / 2, y: 32)
                }

                // In Coexistence mode the sensor spans both app rows so both connections stay straight.
                VStack(spacing: 5) {
                    // Share the category's iOS version fallback so the diagram also works before iOS 26.
                    Image(systemName: BluetoothPeripheralCategory.CGM.systemImage())
                        .font(.system(size: 18))
                        .foregroundStyle(Color.green)
                    Text(verbatim: "Dexcom")
                        .font(.system(size: 12.8))
                        .foregroundStyle(Color(white: 0.775))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(width: 60, height: mode == .primary ? 64 : 108)
                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.green.opacity(0.3), lineWidth: 2)
                }
                .position(x: sensorX, y: mode == .primary ? 32 : 64)
            }
        }
        .frame(height: mode == .primary ? 64 : 128)
    }

    // Allow translated labels to fit the space left between the frames.
    private func connectionLabel(_ title: String, width: CGFloat) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .regular))
            .foregroundStyle(Color(white: 0.775))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: max(0, width), alignment: .leading)
    }

    // Use the app icon and mode colour for xDrip, with a neutral frame for Other App.
    private func appTile(_ title: String, width: CGFloat, showsAppIcon: Bool = false) -> some View {
        HStack(spacing: 6) {
            if showsAppIcon {
                Image("AppIconPreview")
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                Image(systemName: "apps.iphone")
                    .font(.system(size: 17))
                    .foregroundStyle(Color(white: 0.65))
            }
            Text(verbatim: title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(white: 0.775))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 8)
        .frame(width: width, height: 44)
        .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(showsAppIcon ? mode.color : Color(white: 0.55), lineWidth: showsAppIcon ? 2 : 1)
        }
    }
}

extension SensorStartCodeView.Configuration {
    static let g7 = SensorStartCodeView.Configuration(
        title: Texts_BluetoothPeripheralView.sensorCode,
        message: Texts_HomeView.dexcomG7SelectSensorCodeMessage,
        codeSectionTitle: Texts_BluetoothPeripheralView.sensorCode,
        placeholder: "----",
        manualEntryMessage: Texts_BluetoothPeripheralView.dexcomG7PairingCodeMessage,
        allowsNoCode: false,
        scanner: .g7,
        showsCancelButton: false,
        noLabelFoundMessage: Texts_BluetoothPeripheralView.dexcomG7NoSensorLabelFound,
        invalidLabelMessage: Texts_BluetoothPeripheralView.dexcomG7InvalidSensorLabelFound
    )
}

// MARK: - Rows

private enum DeviceListRowLayout {
    static let spacing: CGFloat = 12
    static let symbolSize: CGFloat = 20
    static let symbolColumnWidth: CGFloat = 24
}

/// Configured peripheral title, connection state and disclosure presentation.
private struct BluetoothPeripheralListRowView: View {
    let row: BluetoothPeripheralListRow

    var body: some View {
        HStack(spacing: DeviceListRowLayout.spacing) {
            Image(systemName: row.connectionStatus.antennaSystemImage)
                .font(.system(size: DeviceListRowLayout.symbolSize, weight: .regular))
                .foregroundStyle(row.connectionStatus.tintColor)
                .frame(width: DeviceListRowLayout.symbolColumnWidth)

            DeviceListRowText(title: row.title, isActive: row.connectionStatus.isActive) {
                if let mode = row.dexcomConnectionMode {
                    Image(systemName: mode.systemImage)
                        .foregroundStyle(mode.color)
                        .accessibilityLabel(dexcomModeAccessibilityLabel(mode))
                }

                if let watchStatus = row.directWatchStatus {
                    Image(systemName: ConstantsDirectWatch.watchSymbol)
                        .foregroundStyle(ConstantsDirectWatch.statusColor(for: watchStatus))
                        .accessibilityLabel(watchStatus.title)
                }

                Text(row.typeTitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }

            Text(row.connectionStatus.statusText)
                .font(.subheadline)
                .foregroundStyle(ConstantsAppColors.rowDetailText)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color(.colorTertiary))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func dexcomModeAccessibilityLabel(_ mode: DexcomConnectionMode) -> String {
        mode == .coexistence
            ? Texts_BluetoothPeripheralView.runningInCoexistenceMode
            : Texts_BluetoothPeripheralView.runningInPrimaryMode
    }
}

/// The title and subtitle typography shared by rows in the Devices list.
private struct DeviceListRowText<Subtitle: View>: View {
    let title: String
    var isActive = false
    @ViewBuilder let subtitle: () -> Subtitle

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .fontWeight(isActive ? .bold : .regular)
                .foregroundStyle(ConstantsAppColors.rowTitleText)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            HStack(spacing: 6, content: subtitle)
                .font(.footnote)
                .foregroundStyle(ConstantsAppColors.rowDetailText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NovoPenDeviceListRow: View {
    let pen: NovoPenRegistration

    var body: some View {
        HStack(spacing: DeviceListRowLayout.spacing) {
            Image(systemName: "wave.3.forward")
                .font(.system(size: DeviceListRowLayout.symbolSize, weight: .regular))
                .foregroundStyle(BluetoothPeripheralDisplayStatus.notScanning.tintColor)
                .frame(width: DeviceListRowLayout.symbolColumnWidth)
                .accessibilityHidden(true)

            DeviceListRowText(title: pen.model?.title ?? Texts_NovoPen.scanResultTitle) {
                if let colour = pen.colour {
                    PenColourSwatch(colour: colour)
                }

                Image(systemName: pen.kind.treatmentType.iconSystemName)
                    .foregroundStyle(pen.kind.treatmentType.iconColor)
                    .accessibilityLabel(pen.kind.title)
                    .accessibilityHidden(pen.insulinName == nil)

                Text(pen.insulinName ?? pen.kind.title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color(.colorTertiary))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct CareSensDeviceListRow: View {
    let status: CareSensDual.Status
    let lastSync: Date?
    let requiresReview: Bool

    private var subtitle: String {
        guard let lastSync else { return Texts_CareSens.noLastSync }
        return String.localizedStringWithFormat(Texts_CareSens.lastSyncSubtitle, lastSync.formatted(date: .abbreviated, time: .shortened))
    }

    var body: some View {
        HStack(spacing: DeviceListRowLayout.spacing) {
            Image(systemName: "wave.3.forward")
                .font(.system(size: DeviceListRowLayout.symbolSize, weight: .regular))
                .foregroundStyle(status == .syncing ? BluetoothPeripheralDisplayStatus.connected.tintColor : BluetoothPeripheralDisplayStatus.notScanning.tintColor)
                .frame(width: DeviceListRowLayout.symbolColumnWidth)
                .accessibilityHidden(true)

            DeviceListRowText(title: CareSensDual.name) {
                Text(subtitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }

            if requiresReview {
                Text(Texts_CareSens.reviewRequired)
                    .font(.subheadline)
                    .foregroundStyle(ConstantsAppColors.rowDetailText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .layoutPriority(1)
            }

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color(.colorTertiary))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Shared category heading for device sections.
private struct BluetoothPeripheralSectionHeaderView: View {
    let title: String
    let icon: Image
    let hiddenCount: Int

    init(title: String, systemImage: String, hiddenCount: Int = 0) {
        self.init(title: title, icon: Image(systemName: systemImage), hiddenCount: hiddenCount)
    }

    init(title: String, icon: Image, hiddenCount: Int = 0) {
        self.title = title
        self.icon = icon
        self.hiddenCount = hiddenCount
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(spacing: 8) {
                icon
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ConstantsUI.settingsSectionHeaderIconColor)
                    .frame(width: 16)

                Text(title)
                    .foregroundStyle(ConstantsUI.tableViewHeaderTextColor)
                    .alignmentGuide(.firstTextBaseline) { $0[.firstTextBaseline] }
            }

            if hiddenCount > 0 {
                Spacer()
                Text(Texts_BluetoothPeripheralsView.hiddenDeviceCount(hiddenCount))
                    .fontWeight(.regular)
                    .foregroundStyle(Color(.colorQuaternary))
                    .multilineTextAlignment(.trailing)
                    .textCase(nil)
            }
        }
    }
}

private extension BluetoothPeripheralDisplayStatus {
    var isActive: Bool {
        switch self {
        case .notScanning:
            return false
        case .discovering, .connecting, .reconnecting, .waitingForNextReading, .connected:
            return true
        }
    }

    var statusText: String {
        compactStatusText
    }
}

/// One selectable value used by peripheral detail configuration lists.
private struct BluetoothPeripheralSelectionRow: View {
    let title: String
    let subtitle: String?
    let icon: Image
    let colourSwatches: [NovoPenBodyColour]

    init(title: String, subtitle: String?, systemImage: String, colourSwatches: [NovoPenBodyColour] = []) {
        self.init(title: title, subtitle: subtitle, icon: Image(systemName: systemImage), colourSwatches: colourSwatches)
    }

    init(title: String, subtitle: String?, icon: Image, colourSwatches: [NovoPenBodyColour] = []) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.colourSwatches = colourSwatches
    }

    var body: some View {
        HStack(spacing: 12) {
            icon
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(Color(.colorSecondary))
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .foregroundStyle(ConstantsAppColors.rowTitleText)
                    .lineLimit(1)

                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(ConstantsAppColors.rowDetailText)
                }
            }

            Spacer()

            ForEach(colourSwatches.indices, id: \.self) { index in
                PenColourSwatch(colour: colourSwatches[index])
            }

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color(.colorTertiary))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
