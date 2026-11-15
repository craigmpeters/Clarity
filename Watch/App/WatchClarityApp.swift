//
//  WatchClarityApp.swift
//  WatchClarity Watch App
//
//  Created by Craig Peters on 23/09/2025.
//

import SwiftUI

@main
struct WatchClarity_Watch_AppApp: App {
    init() {
        WatchSnapshotStore.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
