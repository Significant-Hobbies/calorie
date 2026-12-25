import CalorieCore
import SaaSMakerUI
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(CalorieOnboardingPreferences.completedKey) private var onboardingCompleted = false
    @State private var isOnboardingSessionActive = false

    var body: some View {
        @Bindable var model = model
        Group {
            if model.isLoading {
                ProgressView("Opening your food journal…")
            } else if model.isRestoringCloud {
                VStack(spacing: 18) {
                    ProgressView("Checking iCloud for your journal…")
                    Button("Open on this iPhone") { model.continueWhileRestoring() }
                        .frame(minHeight: 44)
                }
            } else if !model.hasLoadedDocument {
                NavigationStack { YouView(recoveryOnly: true) }
            } else if isOnboardingSessionActive || model.shouldPresentCalorieOnboarding(completed: onboardingCompleted) {
                CalorieOnboardingView {
                    onboardingCompleted = true
                    isOnboardingSessionActive = false
                    model.dismissOnboarding()
                }
                .onAppear { isOnboardingSessionActive = true }
            } else {
                mainTabs(selection: $model.selectedTab)
            }
        }
        .botanicalBackground()
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.mcpCommandInProgress {
                ProgressView("ChatGPT is updating your journal…")
                    .font(CalorieType.caption)
                    .frame(maxWidth: .infinity)
                    .padding(8)
                    .background(.regularMaterial)
            }
        }
        .sheet(isPresented: $model.isQuickLogPresented) {
            QuickLogView()
        }
        .overlay(alignment: .bottom) {
            if model.lastDeletedEntry != nil {
                HStack {
                    Text("Entry removed")
                    Spacer()
                    Button("Undo") { Task { await model.undoDelete() } }
                        .textCase(.lowercase).accessibilityLabel("Undo").fontWeight(.bold)
                }
                .padding(14)
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 13))
                .padding(.horizontal, 18)
                .padding(.bottom, 54)
            }
        }
        .alert("Calorie", isPresented: Binding(
            get: { model.message != nil && (model.lastDeletedEntry == nil || model.saveError != nil) },
            set: { if !$0 { model.message = nil } }
        )) {
            Button("OK", role: .cancel) { model.message = nil }
                .textCase(.lowercase).accessibilityLabel("OK")
        } message: {
            Text(model.message ?? "")
        }
    }

    private func mainTabs(selection: Binding<Int>) -> some View {
        TabView(selection: selection) {
            NavigationStack { TodayView() }
                .tabItem { Label("today", systemImage: "sun.max.fill").accessibilityLabel("Today") }
                .tag(0)
            NavigationStack { FoodsView() }
                .tabItem { Label("foods", systemImage: "leaf.fill").accessibilityLabel("Foods") }
                .tag(2)
            NavigationStack { WorkoutView() }
                .tabItem { Label(model.document.currentWorkout == nil ? "workout" : "resume", systemImage: "dumbbell.fill") }
                .tag(4)
            NavigationStack { ProgressViewScreen() }
                .tabItem { Label("progress", systemImage: "chart.line.uptrend.xyaxis").accessibilityLabel("Progress") }
                .tag(1)
            NavigationStack { YouView() }
                .tabItem { Label("you", systemImage: "person.crop.circle.fill").accessibilityLabel("You") }
                .tag(3)
        }
    }
}

struct LocalSaveErrorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.mcpCommandInProgress {
            ProgressView("ChatGPT is updating your journal…")
                .font(CalorieType.caption)
        }
        if let error = model.saveError {
            Text("Could not save. Your input is still here. \(error)")
                .font(CalorieType.callout)
                .foregroundStyle(.red)
                .accessibilityIdentifier("local-save-error")
        }
    }
}
