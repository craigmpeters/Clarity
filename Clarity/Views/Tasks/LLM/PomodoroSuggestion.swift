//
//  PomodoroSuggestion.swift
//  Clarity
//
//  Created by Craig Peters on 04/01/2026.
//

import OSLog
import SwiftUI

@available(iOS 26.0, *)
struct PomodoroSuggestion: View {
    @StateObject private var suggestion = PomodoroSuggestionService()
    @Binding var taskSuggestion: String
    @Binding var suggestedTime: TimeInterval

    var body: some View {
        Button(action: {
            Task { await createSuggestion() }
        }) {
            Image(systemName: "apple.intelligence")
                .rotationEffect(.degrees(suggestion.isProcessing ? 360 : 0))
                .animation(
                    suggestion.isProcessing
                        ? .linear(duration: 1).repeatForever(autoreverses: false) : .default,
                    value: suggestion.isProcessing
                )
                .accessibilityLabel("Suggest")
        }
        .buttonStyle(.bordered)
    }

    private func createSuggestion() async {
        await suggestion.suggestTime(for: taskSuggestion)
        let fiveminuteclamp = suggestion.suggestedInterval.truncatingRemainder(dividingBy: 5 * 60)

        suggestedTime = min(suggestion.suggestedInterval, 25 * 60)  // Business rule: pomodoros are capped at 25 minutes
        suggestedTime = suggestedTime - fiveminuteclamp  // Ensure divisible by 5 minutes

        LogManager.shared.log.verbose("Returned time interval: \(suggestedTime / 60) minutes")
    }
}
