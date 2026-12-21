import CalorieCore
import SaaSMakerUI
import SwiftUI

struct QuickLogView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selectedFood: Food?
    @State private var servings = 1.0
    @State private var meal: Meal = .snack

    private var visibleFoods: [Food] {
        model.document.foods
            .filter { !$0.isArchived && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
            .sorted { lhs, rhs in
                if lhs.lastUsedAt != rhs.lastUsedAt {
                    return (lhs.lastUsedAt ?? .distantPast) > (rhs.lastUsedAt ?? .distantPast)
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let selectedFood {
                    selection(selectedFood)
                } else if visibleFoods.isEmpty {
                    ContentUnavailableView(
                        search.isEmpty ? "No foods available" : "No matching foods",
                        systemImage: search.isEmpty ? "fork.knife" : "magnifyingglass",
                        description: Text(search.isEmpty ? "Add a food from the Foods tab before logging." : "Try another search or clear the current one.")
                    )
                } else {
                    List(visibleFoods) { food in
                        Button {
                            selectedFood = food
                            servings = max(0.25, food.defaultAmount ?? 1)
                            meal = suggestedMeal
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: food.isFavorite ? "heart.fill" : "leaf.fill")
                                    .foregroundStyle(food.isFavorite ? CaloriePalette.cherry : CaloriePalette.moss)
                                    .frame(width: 34, height: 34)
                                    .background(CaloriePalette.surface)
                                    .clipShape(Circle())
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(food.name).font(CalorieType.headline)
                                    Text("\(food.servingName) · \(food.nutrients.calories.formatted(.number.precision(.fractionLength(0)))) kcal")
                                        .font(CalorieType.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                            .foregroundStyle(.primary)
                            .frame(minHeight: 54)
                        }
                    }
                    .listStyle(.plain)
                    .searchable(text: $search, prompt: "Search foods")
                }
            }
            .botanicalNavigationTitle(selectedFood == nil ? "Log food" : "Add entry")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(selectedFood == nil ? "close" : "back") {
                        if selectedFood == nil { dismiss() } else { self.selectedFood = nil }
                    }
                    .accessibilityLabel(selectedFood == nil ? "Close" : "Back")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func selection(_ food: Food) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    BotanicalSectionLabel(text: "Selected food")
                    Text(food.name).font(CalorieType.title.bold())
                    Text(food.servingName).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    BotanicalSectionLabel(text: "Amount")
                    HStack {
                        Button { servings = max(0.25, servings - 0.25) } label: {
                            Image(systemName: "minus").frame(width: 48, height: 48)
                        }
                        .accessibilityLabel("Decrease amount")
                        Spacer()
                        Text("\(servings.formatted()) ×")
                            .font(CalorieType.largeTitle.bold().monospacedDigit())
                            .accessibilityLabel("\(servings.formatted()) \(servings == 1 ? "serving" : "servings")")
                        Spacer()
                        Button { servings += 0.25 } label: {
                            Image(systemName: "plus").frame(width: 48, height: 48)
                        }
                        .accessibilityLabel("Increase amount")
                    }
                    .background(CaloriePalette.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                }
                Picker("Meal", selection: $meal) {
                    ForEach(Meal.allCases, id: \.self) { Text($0.rawValue.lowercased()).accessibilityLabel($0.rawValue).tag($0) }
                }
                .modifier(AdaptiveMealPickerStyle())
                let scaled = food.nutrients.scaled(by: servings)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: dynamicTypeSize.isAccessibilitySize ? 1 : 4), spacing: 12) {
                    quickMetric("KCAL", scaled.calories)
                    quickMetric("PROTEIN", scaled.protein)
                    quickMetric("CARBS", scaled.carbohydrates)
                    quickMetric("FAT", scaled.fat)
                }
                TrackedQualityScoreView(
                    quality: TrackedQualityEvaluator.evaluate(scaled),
                    contextLabel: "This amount",
                    showsExplanation: true
                )
                LocalSaveErrorView()
                if model.mcpCommandInProgress || model.isSubmittingQuickLog {
                    ProgressView(model.mcpCommandInProgress ? "ChatGPT is updating your journal…" : "Saving entry…")
                        .font(CalorieType.caption)
                }
                Button("Add to \(meal.rawValue.lowercased())") {
                    let time = Calendar.current.date(
                        bySettingHour: Calendar.current.component(.hour, from: .now),
                        minute: Calendar.current.component(.minute, from: .now),
                        second: 0,
                        of: model.selectedDate
                    ) ?? model.selectedDate
                    Task { await model.submitQuickLog(food, servings: servings, meal: meal, at: time) }
                }
                .buttonStyle(BotanicalButtonStyle())
                .disabled(model.mcpCommandInProgress || model.isSubmittingQuickLog)
            }
            .padding(20)
        }
    }

    private func quickMetric(_ label: String, _ value: Double) -> some View {
        VStack(spacing: 4) {
            Text(value.formatted(.number.precision(.fractionLength(0))))
                .font(CalorieType.headline.monospacedDigit().weight(.bold))
            Text(label.lowercased()).accessibilityLabel(label).font(CalorieType.caption2.weight(.bold)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var suggestedMeal: Meal {
        switch Calendar.current.component(.hour, from: .now) {
        case 5..<11: .breakfast
        case 11..<16: .lunch
        case 17..<23: .dinner
        default: .snack
        }
    }
}

private struct AdaptiveMealPickerStyle: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ViewBuilder
    func body(content: Content) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            content.pickerStyle(.menu)
        } else {
            content.pickerStyle(.segmented)
        }
    }
}
