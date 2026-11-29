import XCTest
@testable import Bootsahi

/// The progress screen shows a plain stage; the backend's own text stays in the log.
final class InstallStageTests: XCTestCase {

    private func msg(_ level: MessageLevel, _ text: String) -> BackendMessage {
        BackendMessage(level: level, text: text)
    }

    func testBackendStepsMapToPlainStages() {
        let cases: [(String, String)] = [
            ("Collecting system information...", "Checking this Mac…"),
            ("Resizing the macOS container...", "Making space for Linux…"),
            ("Downloading bootsahi-boot payload...", "Downloading files…"),
            ("Installing m1n1 + U-Boot to the EFI system partition", "Installing the start-up software…"),
            ("Transferring m1n1 variables:", "Installing the start-up software…"),
            ("Collecting firmware...", "Copying the Mac's firmware…"),
            ("Creating new stub macOS named TunaOS", "Setting up the start-up volume…"),
            ("Adding partition EFI (500.00 MB)...", "Preparing the disk…"),
            ("Installing OS...", "Copying the new system to the disk…"),
            ("Setting the new OS as the default boot volume...", "Setting this Mac to start Linux…"),
            ("Preparing to finish installation...", "Finishing…"),
        ]
        for (text, stage) in cases {
            XCTAssertEqual(InstallStage.stage(for: text), stage, text)
        }
        XCTAssertNil(InstallStage.stage(for: "Install information:"))
    }

    func testCurrentStageIsTheLatestKnownProgressStep() {
        let log = [
            msg(.progress, "Resizing the macOS container..."),
            msg(.progress, "Installing m1n1 + U-Boot to the EFI system partition"),
            // Neither a warning nor an unknown step replaces the stage.
            msg(.warning, "Mirror slow, retrying download with fallback"),
            msg(.info, "Install information:"),
        ]
        XCTAssertEqual(InstallStage.current(in: log), "Installing the start-up software…")
    }

    func testStageBeforeAnyKnownStepIsStarting() {
        XCTAssertEqual(InstallStage.current(in: []), InstallStage.starting)
        XCTAssertEqual(InstallStage.current(in: [msg(.success, "Apple Silicon (t8103), macOS 15.5")]),
                       InstallStage.starting)
    }
}
