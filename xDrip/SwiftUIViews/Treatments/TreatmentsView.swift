//
//  TreatmentsView.swift
//  xdrip
//
//  Created by Paul Plant on 18/6/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
import SwiftUI
import Combine

/// Owns the treatment list model and presents the add/edit sheet.
struct TreatmentsView: View {
    // MARK: - private properties

    @StateObject private var viewModel: TreatmentsViewModel
    @State private var treatmentEditorState: TreatmentEditorState?
    @State private var novoPenScanner: NovoPenNFCScanner?
    @State private var novoPenMessage: String?

    // MARK: - initialization

    init(coreDataManager: CoreDataManager) {
        _viewModel = StateObject(wrappedValue: TreatmentsViewModel(coreDataManager: coreDataManager))
    }

    // MARK: - SwiftUI views

    var body: some View {
        TreatmentsListView(
            viewModel: viewModel,
            onAddTreatment: {
                treatmentEditorState = .add
            },
            onScanPen: {
                scanNovoPen()
            },
            onSelectTreatment: { treatment in
                treatmentEditorState = .edit(treatment)
            }
        )
        .alert(
            Texts_TreatmentsView.novoPenScanTitle,
            isPresented: Binding(get: { novoPenMessage != nil }, set: { if !$0 { novoPenMessage = nil } })
        ) {
            Button(Texts_Common.Ok, role: .cancel) {}
        } message: {
            Text(novoPenMessage ?? "")
        }
        .sheet(item: $treatmentEditorState) { editorState in
            TreatmentEditorContainerView(
                coreDataManager: viewModel.coreDataManager,
                editorState: editorState,
                onSave: {
                    viewModel.reloadTreatments()
                    treatmentEditorState = nil
                },
                onCancel: {
                    treatmentEditorState = nil
                }
            )
        }
    }
}

extension TreatmentsView {
    private func scanNovoPen() {
        #if canImport(CoreNFC)
        guard NovoPenNFCScanner.isAvailable else {
            novoPenMessage = Texts_TreatmentsView.novoPenNfcUnavailable
            return
        }

        let importer = NovoPenDoseImporter(coreDataManager: viewModel.coreDataManager)
        let scanner = NovoPenNFCScanner()
        novoPenScanner = scanner

        Task { @MainActor in
            defer { novoPenScanner = nil }
            do {
                let result = try await scanner.scan(knownLatestDose: importer.latestImportedDoseDate())
                guard let summary = importer.save(result) else {
                    novoPenMessage = Texts_TreatmentsView.novoPenSaveFailed
                    return
                }
                viewModel.reloadTreatments()
                novoPenMessage = summary.addedCount > 0
                    ? String(format: Texts_TreatmentsView.novoPenImportedFormat, summary.addedCount, summary.serial)
                    : String(format: Texts_TreatmentsView.novoPenNothingNew, summary.serial)
            } catch NovoPenError.cancelled {
            } catch {
                novoPenMessage = Texts_TreatmentsView.novoPenReadFailed
            }
        }
        #else
        novoPenMessage = Texts_TreatmentsView.novoPenNfcUnavailable
        #endif
    }
}

/// Displays treatments for one day with the persisted treatment filters.
struct TreatmentsListView: View {
    // MARK: - private properties

    @ObservedObject var viewModel: TreatmentsViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var showScrollToTopButton = false
    private let topScrollAnchorID = "treatmentsTop"
    private let scrollToTopButtonThresholdIndex = 4

    let onAddTreatment: () -> Void
    let onScanPen: () -> Void
    let onSelectTreatment: (TreatmentSnapshot) -> Void

    // MARK: - SwiftUI views

    var body: some View {
        ScrollViewReader { scrollProxy in
            ZStack(alignment: .bottomTrailing) {
                GeometryReader { geometry in
                    if IPadLayoutClass.resolve(
                        isPad: UIDevice.current.userInterfaceIdiom == .pad,
                        width: geometry.size.width,
                        usesAccessibilityText: dynamicTypeSize.isAccessibilitySize
                    ) != .compact {
                        ipadContent
                    } else {
                        phoneContent
                    }
                }
                .background(Color(.systemGroupedBackground).ignoresSafeArea())

                if showScrollToTopButton {
                    Button {
                        withAnimation {
                            if let firstTreatment = viewModel.filteredTreatments.first {
                                scrollProxy.scrollTo(firstTreatment.objectID, anchor: .top)
                            } else {
                                scrollProxy.scrollTo(topScrollAnchorID, anchor: .top)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.yellow)
                            .frame(width: 48, height: 48)
                            .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .shadow(color: .black.opacity(0.25), radius: 10, x: 0, y: 4)
                    .padding(.trailing, 20)
                    .padding(.bottom, 20)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: showScrollToTopButton)
            .navigationTitle(Texts_TreatmentsView.treatmentsTitle)
            .navigationBarTitleDisplayMode(.large)
            .colorScheme(.dark)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    OnlineHelpButton(topic: .treatments)

                    Button(action: onScanPen) {
                        Image(systemName: "wave.3.right")
                    }
                    .tint(ConstantsAppColors.toolbarAction)
                    .accessibilityLabel(Texts_TreatmentsView.novoPenScanButton)

                    Button(action: onAddTreatment) {
                        Image(systemName: "plus")
                    }
                    .tint(ConstantsAppColors.toolbarAction)
                }
            }
            .onAppear {
                viewModel.initializeViewIfNeeded()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    viewModel.initializeViewIfNeeded()
                }
            }
            // Also advance the date if the Treatments tab stays open across midnight.
            .onReceive(
                NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)
            ) { _ in
                viewModel.initializeViewIfNeeded()
            }
            .onReceive(
                NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)
            ) { _ in
                viewModel.handleUserDefaultsDidChange()
            }
        }
    }

    private var phoneContent: some View {
        VStack(spacing: 8) {
            controlsCard
                .padding(.horizontal, 16)
                .padding(.top, 8)

            treatmentList(horizontalPadding: 16)
        }
    }

    private var ipadContent: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(spacing: 16) {
                controlsCard

                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        viewModel.selectedDateDayName,
                        systemImage: "calendar"
                    )
                    .font(.headline)

                    Text("\(viewModel.filteredTreatments.count) \(Texts_TreatmentsView.treatmentsTitle.lowercased())")
                        .font(.subheadline)
                        .foregroundStyle(Color(.colorSecondary))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                Spacer()
            }
            .frame(width: 310)

            treatmentList(horizontalPadding: 0)
                .frame(maxWidth: 920)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    private var controlsCard: some View {
        TreatmentsControlsCard(viewModel: viewModel)
            .id(topScrollAnchorID)
            .onAppear { showScrollToTopButton = false }
    }

    private func treatmentList(horizontalPadding: CGFloat) -> some View {
        List {
            if !viewModel.filteredTreatments.isEmpty {
                ForEach(Array(viewModel.filteredTreatments.enumerated()), id: \.element.objectID) { index, treatment in
                    treatmentRow(for: treatment)
                        .id(treatment.objectID)
                        .onAppear {
                            if index == 0 {
                                showScrollToTopButton = false
                            } else if index >= scrollToTopButtonThresholdIndex {
                                showScrollToTopButton = true
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                viewModel.deleteTreatment(treatment)
                            } label: {
                                Label(Texts_Common.delete, systemImage: "trash")
                            }
                            .tint(.red)
                        }
                }
                .listRowBackground(Color(.secondarySystemGroupedBackground))
            } else {
                Text(Texts_TreatmentsView.noTreatmentsToShow)
                    .foregroundStyle(Color(.colorSecondary))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(.systemGroupedBackground))
        .padding(.horizontal, horizontalPadding)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder private func treatmentRow(for treatment: TreatmentSnapshot) -> some View {
        if treatment.isEditable {
            Button {
                onSelectTreatment(treatment)
            } label: {
                TreatmentRowView(treatment: treatment)
            }
            .buttonStyle(.plain)
        } else {
            TreatmentRowView(treatment: treatment)
        }
    }
}

/// Persistent top controls for date selection and treatment filters.
private struct TreatmentsControlsCard: View {
    @AppStorage(UserDefaults.Key.smallBolusTreatmentThreshold.rawValue)
    private var smallBolusTreatmentThreshold = ConstantsGlucoseChart.defaultSmallBolusTreatmentThreshold

    @ObservedObject var viewModel: TreatmentsViewModel

    var body: some View {
        VStack(spacing: 0) {
            DatePicker(selection: Binding(get: {
                viewModel.selectedDate
            }, set: { newDate in
                viewModel.selectedDateChanged(newDate)
            }), in: ...latestSelectableDate, displayedComponents: .date) {
                HStack {
                    Text(Texts_BgReadings.date)
                    Spacer()
                    Text(viewModel.selectedDateDayName)
                        .foregroundStyle(Color(.colorSecondary))
                }
            }
            .id(viewModel.datePickerReset)
            .tint(ConstantsAppColors.navigationTint)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            Divider()
                .overlay(Color(.separator))
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: TreatmentFilterLayout.spacing) {
                    TreatmentFilterChip(
                        systemImage: GlucoseChartTreatmentStyle.bolusSymbol,
                        tintColor: ConstantsGlucoseChart.bolusTreatmentColor,
                        isSelected: viewModel.showBolusTreatments
                    ) {
                        viewModel.toggleBolusFilter()
                    }

                    // With no threshold there are no small boluses to filter.
                    if smallBolusTreatmentThreshold > 0 {
                        TreatmentFilterChip(
                            systemImage: GlucoseChartTreatmentStyle.bolusSymbol,
                            tintColor: ConstantsGlucoseChart.bolusTreatmentColor,
                            isSelected: viewModel.showSmallBolusTreatments,
                            isEnabled: viewModel.showBolusTreatments,
                            symbolScale: .medium,
                            symbolFont: .system(size: TreatmentFilterLayout.symbolSize * GlucoseChartTreatmentStyle.smallBolusScale, weight: .regular)
                        ) {
                            viewModel.toggleSmallBolusFilter()
                        }
                    }

                    TreatmentFilterChip(
                        systemImage: GlucoseChartTreatmentStyle.carbsSymbol,
                        tintColor: ConstantsGlucoseChart.carbsTreatmentColor,
                        isSelected: viewModel.showCarbsTreatments
                    ) {
                        viewModel.toggleCarbsFilter()
                    }

                    TreatmentFilterChip(
                        systemImage: GlucoseChartTreatmentStyle.bgCheckSymbol,
                        tintColor: ConstantsGlucoseChart.bgCheckTreatmentColorInner,
                        isSelected: viewModel.showBgCheckTreatments
                    ) {
                        viewModel.toggleBgCheckFilter()
                    }

                    TreatmentFilterChip(
                        systemImage: GlucoseChartTreatmentStyle.noteSymbol,
                        tintColor: ConstantsGlucoseChart.noteTreatmentColor,
                        isSelected: viewModel.showNoteTreatments
                    ) {
                        viewModel.toggleNoteFilter()
                    }

                    TreatmentFilterChip(
                        systemImage: TreatmentType.BasalInjection.iconSystemName,
                        tintColor: ConstantsGlucoseChart.basalInjectionTreatmentColor,
                        isSelected: viewModel.showBasalInjectionTreatments
                    ) {
                        viewModel.toggleBasalInjectionFilter()
                    }
                    .accessibilityLabel(Texts_TreatmentsView.basalInjection)

                    if viewModel.showBasalFilter {
                        TreatmentFilterChip(
                            systemImage: "chart.bar.fill",
                            tintColor: ConstantsGlucoseChart.basalTreatmentColor,
                            isSelected: viewModel.showBasalTreatments
                        ) {
                            viewModel.toggleBasalFilter()
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 12)
        }
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    /// Last selectable timestamp for the date-only picker.
    /// This keeps tomorrow disabled without making today's selected value invalid by a few milliseconds.
    private var latestSelectableDate: Date {
        Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: Date().toMidnight()) ?? Date()
    }
}

/// One treatment row using the same symbols and units as the glucose chart.
private struct TreatmentRowView: View {
    let treatment: TreatmentSnapshot

    var body: some View {
        HStack(spacing: 12) {
            // Keep equal gaps around the symbol without hidden padding from a fixed time width.
            HStack(spacing: 8) {
                Text(treatment.timeString)
                    .font(.body)
                    .foregroundStyle(treatment.primaryTextColor)
                    .fixedSize(horizontal: true, vertical: false)

                treatment.treatmentType.iconView(size: treatment.iconSize)
                    .opacity(treatment.date > Date() ? 0.5 : 1)
                    .frame(width: 16)

                treatmentTitleView
                    .lineLimit(treatment.treatmentType == .Note ? 2 : 1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .layoutPriority(1)

            if let valueText = treatment.valueText, let unitText = treatment.unitText {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(valueText)
                        .foregroundStyle(Color(.colorSecondary))

                    Text(unitText)
                        .foregroundStyle(Color(.colorTertiary))
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            if treatment.isEditable {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(.colorTertiary))
            }
        }
    }

    private var treatmentTitleView: Text {
        var title = Text(treatment.typeText)
            .foregroundColor(Color(.colorPrimary))

        if let secondaryText = treatment.secondaryText {
            let separator = treatment.treatmentType == .Note ? ": " : " "
            title = title + Text(separator + secondaryText) // swiftlint:disable:this shorthand_operator
                .font(.subheadline)
                .foregroundColor(Color(.colorTertiary))
        }

        return title
    }
}

/// Filter sizing for the horizontally scrolling treatment controls.
private enum TreatmentFilterLayout {
    static let diameter: CGFloat = 36
    static let symbolSize: CGFloat = 16
    static let spacing: CGFloat = 6
    static let tapWidth: CGFloat = 40
}

/// Compact circular button used to enable or disable one treatment category.
private struct TreatmentFilterChip: View {
    let systemImage: String
    let tintColor: Color
    let isSelected: Bool
    let isEnabled: Bool
    let symbolScale: Image.Scale
    let symbolFont: Font?
    let action: () -> Void

    init(
        systemImage: String,
        tintColor: Color,
        isSelected: Bool,
        isEnabled: Bool = true,
        symbolScale: Image.Scale = .medium,
        symbolFont: Font? = nil,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.tintColor = tintColor
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.symbolScale = symbolScale
        self.symbolFont = symbolFont
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: displayAsSelected ? systemImage : systemImage.replacingOccurrences(of: ".fill", with: ""))
                    .font(symbolFont ?? .system(size: TreatmentFilterLayout.symbolSize))
                    .imageScale(symbolScale)
                    .frame(width: TreatmentFilterLayout.diameter, height: TreatmentFilterLayout.diameter)
                    .background(chipBackgroundColor)
                    .foregroundStyle(chipForegroundColor)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .stroke(chipBorderColor.opacity(isEnabled || isSelected ? 1.0 : 0.6), lineWidth: 1)
                    )

                if displayAsSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .green)
                        .offset(x: 2, y: 2)
                }
            }
            // Keep extra tappable space around each circle.
            .frame(width: TreatmentFilterLayout.tapWidth, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    private var displayAsSelected: Bool {
        isEnabled && isSelected
    }

    private var chipBackgroundColor: Color {
        if displayAsSelected {
            return tintColor.opacity(0.22)
        }

        return Color(white: 0.14)
    }

    private var chipForegroundColor: Color {
        if displayAsSelected {
            return tintColor
        }

        return Color(.colorSecondary)
    }

    private var chipBorderColor: Color {
        if displayAsSelected {
            return tintColor
        }

        return Color(.colorSecondary)
    }
}
