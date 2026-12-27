//
//  AboutView.swift
//  Inlet
//
//  Created by SlippinDylan on 2026/03/09.
//

import SwiftUI

/// Matches Alcove's About pane inside the standalone Settings window.
struct AboutView: View {
    private let updater = ApplicationUpdateController.shared

    private var appVersion: String {
        guard let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String else {
            preconditionFailure("The app bundle must contain version metadata")
        }
        return "\(version) (\(build))"
    }

    private var copyrightText: String {
        let currentYear = max(2024, Calendar(identifier: .gregorian).component(.year, from: Date()))
        return currentYear > 2024
            ? "Copyright © 2024-\(currentYear) SlippinDylan Studio"
            : "Copyright © 2024 SlippinDylan Studio"
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 10) {
                if let appIcon = NSApplication.shared.applicationIconImage {
                    Image(nsImage: appIcon)
                        .resizable()
                        .frame(width: 112, height: 112)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 24)
                            .fill(LinearGradient(colors: [.blue, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 112, height: 112)
                        Image(systemName: "wifi.router.fill")
                            .font(.system(size: 56))
                            .foregroundStyle(.white)
                    }
                }

                Text("Inlet")
                    .font(.system(size: 30, weight: .bold))

                Text(appVersion)
                    .font(.system(size: 13))
                    .padding(.horizontal, 12)
                    .frame(height: 22)
                    .background(
                        Color(nsColor: .quaternarySystemFill),
                        in: RoundedRectangle(cornerRadius: 10)
                    )
                    .padding(.bottom, 6)

                Button("检查更新…") {
                    updater.checkForUpdates()
                }
                .controlSize(.regular)
                .disabled(!updater.canCheckForUpdates)
            }

            Spacer()

            Text(copyrightText)
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
    }
}

#Preview {
    AboutView()
        .frame(width: 420, height: 450)
}
