import Foundation

/// Plain-language name for what the backend is doing now.
///
/// asahi-installer reports progress as free text written for developers
/// ("Installing stub macOS into …", "Transferring m1n1 variables:"). The
/// progress screen shows the stage this maps to; the backend's own text stays
/// in the log under Show details, word for word, for bug reports.
enum InstallStage {
    /// Shown before the backend reports a step this table knows.
    static let starting = "Getting ready…"

    /// Checked in order; the first rule whose key occurs in the lowercased text
    /// wins. Keys follow asahi-installer's p_progress/p_info texts
    /// (src/main.py, osinstall.py, stub.py, m1n1.py) and Bootsahi's payload
    /// steps. Specific steps come before the generic "partition" and
    /// "payload" keys: "Installing m1n1 + U-Boot to the EFI system partition"
    /// is the boot loader step, and "Downloading the payload" is a download.
    private static let rules: [(keys: [String], stage: String)] = [
        (["collecting system information", "collecting partition information",
          "collecting os information", "machine authentication", "checking volumes"],
         "Checking this Mac…"),
        (["resiz"], "Making space for Linux…"),
        (["download"], "Downloading files…"),
        (["m1n1", "u-boot", "bootloader", "boot loader"], "Installing the start-up software…"),
        (["firmware", "installer data"], "Copying the Mac's firmware…"),
        (["reduced security", "boot policy", "bless", "default boot volume"],
         "Setting this Mac to start Linux…"),
        (["stub macos", "stub os", "system volume", "data volume", "preboot volume",
          "recovery volume"],
         "Setting up the start-up volume…"),
        (["partition", "preparing target volumes"], "Preparing the disk…"),
        (["installing os", "payload", "extract", "copying", "writing"], "Copying the new system to the disk…"),
        (["wrapping up", "finish"], "Finishing…"),
    ]

    /// The stage for one backend message, or nil when the text names no
    /// known step.
    static func stage(for text: String) -> String? {
        let lowered = text.lowercased()
        return rules.first { rule in rule.keys.contains { lowered.contains($0) } }?.stage
    }

    /// The stage of the latest progress message that names a known step.
    /// Warnings and errors never change the stage: the log shows them, and a
    /// failure has its own screen.
    static func current(in log: [BackendMessage]) -> String {
        for message in log.reversed()
        where [.progress, .info, .message].contains(message.level) {
            if let stage = stage(for: message.text) { return stage }
        }
        return starting
    }
}
