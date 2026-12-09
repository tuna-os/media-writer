import XCTest
@testable import MacMoveCoreTests

fileprivate extension ContainerShrinkerTests {
    @available(*, deprecated, message: "Not actually deprecated. Marked as deprecated to allow inclusion of deprecated tests (which test deprecated functionality) without warnings")
    static let __allTests__ContainerShrinkerTests = [
        ("testFailedResizeAndMissingPartitions", testFailedResizeAndMissingPartitions),
        ("testPartitionNames", testPartitionNames),
        ("testRefusesAContainerOnAnotherDisk", testRefusesAContainerOnAnotherDisk),
        ("testRefusesWithNoCommand", testRefusesWithNoCommand),
        ("testRunsTheResizeAndChecksThePartitions", testRunsTheResizeAndChecksThePartitions),
        ("testThinsSnapshotsFirstWhenThePlanSaysSo", testThinsSnapshotsFirstWhenThePlanSaysSo)
    ]
}

fileprivate extension MacClassifierTests {
    @available(*, deprecated, message: "Not actually deprecated. Marked as deprecated to allow inclusion of deprecated tests (which test deprecated functionality) without warnings")
    static let __allTests__MacClassifierTests = [
        ("testChipFromBrand", testChipFromBrand),
        ("testDiskRefusals", testDiskRefusals),
        ("testEachGeneration", testEachGeneration),
        ("testEveryFixtureHasAnExpectation", testEveryFixtureHasAnExpectation),
        ("testModelNameAloneNeverMakesAT2", testModelNameAloneNeverMakesAT2),
        ("testProfileRoundTrips", testProfileRoundTrips),
        ("testUnreadableVirtualProbeFailsClosed", testUnreadableVirtualProbeFailsClosed),
        ("testVersionCompare", testVersionCompare),
        ("testVirtualMacNeedsDriveMode", testVirtualMacNeedsDriveMode)
    ]
}

fileprivate extension MacProfileCollectorTests {
    @available(*, deprecated, message: "Not actually deprecated. Marked as deprecated to allow inclusion of deprecated tests (which test deprecated functionality) without warnings")
    static let __allTests__MacProfileCollectorTests = [
        ("testBridgeNameWithAnUnknownChip", testBridgeNameWithAnUnknownChip),
        ("testBridgeParser", testBridgeParser),
        ("testCollectorOnAT2Mac", testCollectorOnAT2Mac),
        ("testCollectorWithFailedProbes", testCollectorWithFailedProbes),
        ("testDiskInfoParser", testDiskInfoParser),
        ("testLiveProfileOnAHostedRunner", testLiveProfileOnAHostedRunner),
        ("testRecordedRunnerOutputReplays", testRecordedRunnerOutputReplays),
        ("testResizeLimitsParser", testResizeLimitsParser),
        ("testTextParsers", testTextParsers),
        ("testWifiParser", testWifiParser)
    ]
}

fileprivate extension SpacePlannerTests {
    @available(*, deprecated, message: "Not actually deprecated. Marked as deprecated to allow inclusion of deprecated tests (which test deprecated functionality) without warnings")
    static let __allTests__SpacePlannerTests = [
        ("testAppleSiliconLeavesThePartitionsToTheBackend", testAppleSiliconLeavesThePartitionsToTheBackend),
        ("testBridgeOnlyWhenCopyInDoesNotFit", testBridgeOnlyWhenCopyInDoesNotFit),
        ("testCopyInIsTheDefault", testCopyInIsTheDefault),
        ("testEveryFixtureAndExportSize", testEveryFixtureAndExportSize),
        ("testIntelResizeCommandShape", testIntelResizeCommandShape),
        ("testNoLimitsNoPlan", testNoLimitsNoPlan),
        ("testRefusedMacsGetNoPlan", testRefusedMacsGetNoPlan),
        ("testSliderInsideAndOutsideTheRange", testSliderInsideAndOutsideTheRange),
        ("testSnapshotsAskForTheThinStep", testSnapshotsAskForTheThinStep),
        ("testTooSmallGivesTheShortfall", testTooSmallGivesTheShortfall)
    ]
}
@available(*, deprecated, message: "Not actually deprecated. Marked as deprecated to allow inclusion of deprecated tests (which test deprecated functionality) without warnings")
func __MacMoveCoreTests__allTests() -> [XCTestCaseEntry] {
    return [
        testCase(ContainerShrinkerTests.__allTests__ContainerShrinkerTests),
        testCase(MacClassifierTests.__allTests__MacClassifierTests),
        testCase(MacProfileCollectorTests.__allTests__MacProfileCollectorTests),
        testCase(SpacePlannerTests.__allTests__SpacePlannerTests)
    ]
}