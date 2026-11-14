import Testing
@testable import NASProbe

@Test func inspectionIsExplicitReadOnlyAndWritesRemainSynologyOnly() {
    let endpoint = "https://nas.example.com:5001"
    #expect(NASProbe.validArguments(["synology", endpoint]))
    #expect(NASProbe.validArguments(["fnos", endpoint, "--otp"]))
    #expect(NASProbe.validArguments(["synology", endpoint, "--inspect-readonly"]))
    #expect(NASProbe.validArguments(["synology", endpoint, "--test-container"]))
    #expect(!NASProbe.validArguments(["synology", endpoint, "--inspect-readonly", "--test-container"]))
    #expect(NASProbe.validArguments(["fnos", endpoint, "--inspect-readonly"]))
    #expect(!NASProbe.validArguments(["fnos", endpoint, "--inspect-readonly", "--test-container"]))
    #expect(!NASProbe.validArguments(["fnos", endpoint, "--test-container"]))
    #expect(!NASProbe.validArguments(["synology", endpoint, "--unknown"]))
    #expect(!NASProbe.validArguments([]))
}
