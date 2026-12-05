import SwiftUI

/// The first screen of Escape Hatch: what the app can do, said plainly
/// before anything is touched. The next screen (`ModeChooserView`) picks one.
///
/// It applies no hardware gate. The Mac install's gate lives on the install
/// choice, because writing a USB installer works on every Mac, including the
/// Intel and M3+ Macs the install refuses.
struct WelcomeView: View {
    @EnvironmentObject var app: AppModeModel

    /// What the user can do, said plainly and up front.
    ///
    /// A destructive, hour-long, reboot-into-recovery operation should not open
    /// on a bare "Get Started". macOS setup assistants state the shape of the
    /// job before the first irreversible step.
    private struct Point: Identifiable {
        let id = UUID()
        let symbol: String
        let title: String
        let detail: String
    }

    private let points: [Point] = [
        .init(symbol: "laptopcomputer",
              title: "Install TunaOS on this Mac",
              detail: "On a supported M1 or M2 Mac, TunaOS shares this disk with macOS. "
                    + "You choose how much space to hand over, and you can pick either "
                    + "system at start-up. The last step happens in Apple's recoveryOS; "
                    + "we'll walk you through it."),
        .init(symbol: "externaldrive",
              title: "Write a USB installer",
              detail: "Erases a USB stick, writes the TunaOS installer to it and reads it "
                    + "back to check it. Start a PC from the stick to install TunaOS there."),
        .init(symbol: "hand.raised",
              title: "Nothing happens yet",
              detail: "No disk is changed until you confirm it on a later screen."),
    ]

    var body: some View {
        WizardPage(
            symbol: "sparkles",
            title: "Escape Hatch",
            subtitle: "Install TunaOS, Dakota, or Bluefin alongside macOS on this Apple "
                    + "Silicon Mac, or make a USB installer for another computer."
        ) {
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                ForEach(points) { point in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: point.symbol)
                            .font(.title3)
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.tint)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(point.title).font(.headline)
                            Text(point.detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
        } actions: {
            Button("Continue") { app.continueFromWelcome() }
                .primaryAction()
        }
    }
}
