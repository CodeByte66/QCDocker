import Foundation
import Security
import Testing
import QCCore
@testable import FnOSKit

struct FnOSKitTests {
    @Test func signatureMatchesIndependentPythonHMACVector() {
        // Generated with Python hmac.new(key, message, hashlib.sha256), then base64.b64encode.
        let message = #"{"all":true,"req":"appcgi.dockermgr.containerList","reqid":"1770000000000abcdef123456"}"#
        let prefix = "El9v577Z3JGK67s+GdHE3PZyVmbTW7Flk/pa+WTh7Ro="
        #expect(FnOSClient.signedMessage(Data(message.utf8), secret: Data("known-secret".utf8)) == prefix + message)
    }

    @Test func requestIdentifierMatchesPublishedClientFormat() {
        let id = FnOSClient.requestID()
        #expect(id.count == 25)
        #expect(id.prefix(13).allSatisfy { $0.isNumber })
        #expect(id.suffix(12).allSatisfy { "0123456789abcdef".contains($0) })
        #expect(id != FnOSClient.requestID())
    }

    @Test func rejectsUnsafeEndpoints() throws {
        #expect(throws: FnOSError.insecureConnection) { try FnOSClient.websocketURL(URL(string: "http://nas:5666")!, allowInsecureHTTP: false) }
        #expect(throws: FnOSError.invalidEndpoint) { try FnOSClient.websocketURL(URL(string: "https://nas:70000")!, allowInsecureHTTP: false) }
        #expect(throws: FnOSError.invalidEndpoint) { try FnOSClient.websocketURL(URL(string: "https://user:pass@nas")!, allowInsecureHTTP: false) }
        #expect(throws: FnOSError.invalidEndpoint) { try FnOSClient.websocketURL(URL(string: "https://nas/path")!, allowInsecureHTTP: false) }
        #expect(try FnOSClient.websocketURL(URL(string: "https://nas:5667")!, allowInsecureHTTP: false).absoluteString == "wss://nas:5667/websocket?type=main")
    }

    @Test func validatesResponseCorrelationAndBusinessErrors() throws {
        #expect(throws: FnOSError.invalidResponse) { try FnOSClient.response(Data(#"{"reqid":"wrong","result":"succ"}"#.utf8), matching: "expected") }
        #expect(throws: FnOSError.rejected(4352)) { try FnOSClient.response(Data(#"{"reqid":"a","result":"fail","errno":4352}"#.utf8), matching: "a") }
        #expect(!FnOSClient.validOTP("１２３４５６"))
        #expect(FnOSClient.validOTP("123456"))
    }

    @Test func aesRoundTripAndMalformedCiphertext() throws {
        let key = Data(repeating: 42, count: 32), iv = Data(repeating: 7, count: 16)
        let plain = Data("中文 password payload".utf8)
        let encrypted = try FnOSCrypto.aes(plain, key: key, iv: iv, encrypt: true)
        #expect(try FnOSCrypto.aes(encrypted, key: key, iv: iv, encrypt: false) == plain)
        #expect(throws: FnOSError.cryptoFailure) { try FnOSCrypto.aes(Data([1]), key: key, iv: iv, encrypt: false) }
    }

    @Test func encryptedLoginAndSignedContainerQuery() async throws {
        let transport = try SimulatedNAS(requireOTP: false)
        let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport)
        try await client.login(username: "tester", password: "synthetic-only")
        let containers = try await client.containers()
        #expect(containers == [ManagedContainer(id: "test-id", name: "test-service", image: "test:1", state: "running")])
        for action in ContainerAction.allCases { try await client.perform(action, on: containers[0]) }
        try await client.logout()
        await #expect(throws: FnOSError.notAuthenticated) { try await client.containers() }
    }

    @Test func invalidReloginClearsPreviousAuthentication() async throws {
        let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: try SimulatedNAS(requireOTP: false))
        try await client.login(username: "tester", password: "synthetic-only")
        await #expect(throws: FnOSError.invalidOTP) { try await client.login(username: "tester", password: "synthetic-only", otp: "bad") }
        await #expect(throws: FnOSError.notAuthenticated) { try await client.containers() }
    }

    @Test func signedInspectUsesOnlyContainerIDAndReturnsPortAndBindMountProjection() async throws {
        let method = "appcgi.dockermgr.containerInspect"
        let transport = try SimulatedNAS(requireOTP: false, imageResponses: [method: [
            #"{"result":"succ","rsp":{"Id":"test-id","Config":{"Env":["SECRET=not-for-display"]},"HostConfig":{"PortBindings":{"53/udp":[{"HostIp":"","HostPort":"5353"}],"80/tcp":[{"HostIp":"0.0.0.0","HostPort":"8080"},{"HostIp":"::","HostPort":"8080"}]}},"Mounts":[{"Type":"bind","Source":"/share/www","Destination":"/var/www","RW":false},{"Type":"volume","Source":"/private/volume","Destination":"/volume","RW":true},{"Source":"/share/old","Destination":"/old"}]}}"#
        ]])
        let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport)
        await #expect(throws: FnOSError.notAuthenticated) { try await client.configuration(containerID: "test-id") }
        try await client.login(username: "tester", password: "synthetic-only")
        await #expect(throws: FnOSError.invalidResponse) { try await client.configuration(containerID: " ") }
        let configuration = try await client.configuration(containerID: "test-id")
        #expect(configuration == ManagedContainerConfiguration(ports: [
            ContainerPortMapping(containerPort: "53", hostPort: "5353", transport: "udp"),
            ContainerPortMapping(containerPort: "80", hostPort: "8080", hostAddress: "0.0.0.0", transport: "tcp"),
            ContainerPortMapping(containerPort: "80", hostPort: "8080", hostAddress: "::", transport: "tcp")
        ], mounts: [
            ContainerMount(source: "/share/www", destination: "/var/www", readOnly: true),
            ContainerMount(source: "/share/old", destination: "/old")
        ]))
        #expect(await transport.signedMethods == [method])
        let request = try #require(await transport.signedRequests.first)
        let fields = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(Set(fields.keys) == ["req", "reqid", "containerId"])
        #expect(fields["containerId"] as? String == "test-id")
        #expect(try await client.containers().count == 1)
    }

    @Test func inspectDistinguishesMissingSectionsFromEmptyAndRejectsMalformedRows() throws {
        #expect(try FnOSContainerConfiguration.decode(["rsp": ["Id": "test-id"]], matching: "test-id") ==
                ManagedContainerConfiguration(ports: nil, mounts: nil))
        #expect(try FnOSContainerConfiguration.decode(["rsp": ["Id": "test-id", "HostConfig": ["PortBindings": [:]], "Mounts": []]], matching: "test-id") ==
                ManagedContainerConfiguration(ports: [], mounts: []))
        let malformed: [[String: Any]] = [
            ["Id": "another-id"],
            ["Id": "test-id", "Mounts": [["Type": "bind", "Destination": "/config"]]],
            ["Id": "test-id", "Mounts": [["Type": "bind", "Source": "/share/config", "Destination": "/config", "RW": "false"]]],
            ["Id": "test-id", "HostConfig": ["PortBindings": ["8080/tcp": [["HostPort": 80]]]]],
            ["Id": "test-id", "HostConfig": ["PortBindings": ["bad/tcp": [["HostPort": "80"]]]]]
        ]
        for payload in malformed {
            #expect(throws: FnOSError.invalidResponse) { try FnOSContainerConfiguration.decode(["rsp": payload], matching: "test-id") }
        }
    }

    @Test func rejectedInspectClosesSessionWithoutRetry() async throws {
        let method = "appcgi.dockermgr.containerInspect"
        let transport = try SimulatedNAS(requireOTP: false, imageResponses: [method: [#"{"result":"fail","errno":4352}"#]])
        let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport)
        try await client.login(username: "tester", password: "synthetic-only")
        await #expect(throws: FnOSError.rejected(4352)) { try await client.configuration(containerID: "test-id") }
        #expect(await transport.closeCount == 1)
        await #expect(throws: FnOSError.notAuthenticated) { try await client.configuration(containerID: "test-id") }
        #expect(await transport.signedMethods == [method])
    }

    @Test func signedProjectsQueryContainsNoBusinessFields() async throws {
        let transport = try SimulatedNAS(requireOTP: false, composeResponse: #"{"result":"succ","rsp":[{"Name":"synthetic-project","Status":"future-status","Containers":{"total":3,"running":1,"exited":2},"Folder":"private/path","ConfigFiles":"private/compose.yaml","Created":1770000000000}]}"#)
        let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport)
        await #expect(throws: FnOSError.notAuthenticated) { try await client.projects() }
        try await client.login(username: "tester", password: "synthetic-only")
        let project = try #require(try await client.projects().first)
        #expect(project.name == "synthetic-project")
        #expect(project.status == "future-status")
        #expect(project.totalContainers == 3)
        #expect(project.runningContainers == 1)
        #expect(project.exitedContainers == 2)
        #expect(await transport.signedMethods == ["appcgi.dockermgr.composeList"])
        try await client.logout()
        await #expect(throws: FnOSError.notAuthenticated) { try await client.projects() }
    }

    @Test func projectsAllowEmptyListAndOmittedOptionalCounts() throws {
        #expect(try FnOSClient.decodeProjects(["rsp": []]).isEmpty)
        let projects = try FnOSClient.decodeProjects(["rsp": [["Name": "project", "Status": "ready", "Containers": ["total": 0]]]])
        #expect(projects.count == 1)
        #expect(projects[0].runningContainers == nil)
        #expect(projects[0].exitedContainers == nil)
    }

    @Test func successfulProjectsWithoutPayloadAreEmptyAndKeepSession() async throws {
        for body in [#"{"result":"succ"}"#, #"{"result":"succ","rsp":null}"#] {
            let transport = try SimulatedNAS(requireOTP: false, composeResponse: body)
            let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport)
            try await client.login(username: "tester", password: "synthetic-only")
            #expect(try await client.projects().isEmpty)
            #expect(try await client.projects().isEmpty)
            #expect(await transport.closeCount == 0)
            #expect(await transport.signedMethods == ["appcgi.dockermgr.composeList", "appcgi.dockermgr.composeList"])
            try await client.logout()
        }
    }

    @Test func malformedProjectsAreNotEmptySuccess() throws {
        let badEnvelopes: [[String: Any]] = [[:], ["rsp": NSNull()], ["result": "fail"], ["result": "doing", "rsp": NSNull()], ["rsp": [:]], ["rsp": "[]"], ["rsp": [1]], ["result": "succ", "rsp": false], ["result": "succ", "rsp": 0]]
        for response in badEnvelopes {
            #expect(throws: FnOSError.invalidResponse) { try FnOSClient.decodeProjects(response) }
        }
        let base: [String: Any] = ["Name": "project", "Status": "ready", "Containers": ["total": 1]]
        for field in ["Name", "Status", "Containers"] {
            var missing = base
            missing.removeValue(forKey: field)
            #expect(throws: FnOSError.invalidResponse) { try FnOSClient.decodeProjects(["rsp": [missing]]) }
            for value: Any in [NSNull(), true, 1, []] {
                var invalid = base
                invalid[field] = value
                #expect(throws: FnOSError.invalidResponse) { try FnOSClient.decodeProjects(["rsp": [invalid]]) }
            }
        }
        for counts: [String: Any] in [[:], ["total": true], ["total": "1"], ["total": 1.5], ["total": -1], ["total": NSNull()], ["total": 1, "running": true], ["total": 1, "running": -1], ["total": 1, "exited": "0"], ["total": 1, "exited": NSNull()]] {
            var invalid = base
            invalid["Containers"] = counts
            #expect(throws: FnOSError.invalidResponse) { try FnOSClient.decodeProjects(["rsp": [invalid]]) }
        }
    }

    @Test func failedProjectsQueryResetsAuthentication() async throws {
        for (body, expected) in [
            (#"{"result":"fail","errno":4352,"rsp":[]}"#, FnOSError.rejected(4352)),
            (#"{"result":"fail","errno":4352}"#, FnOSError.rejected(4352)),
            (#"{"result":"fail","errno":4352,"rsp":null}"#, FnOSError.rejected(4352)),
            (#"{"result":"succ","rsp":{}}"#, FnOSError.invalidResponse),
            (#"{"result":"succ","rsp":[] ,"reqid":"incorrect"}"#, FnOSError.invalidResponse)
        ] {
            let transport = try SimulatedNAS(requireOTP: false, composeResponse: body)
            let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport)
            try await client.login(username: "tester", password: "synthetic-only")
            await #expect(throws: expected) { try await client.projects() }
            #expect(await transport.closeCount == 1)
            await #expect(throws: FnOSError.notAuthenticated) { try await client.projects() }
            #expect(await transport.signedMethods == ["appcgi.dockermgr.composeList"])
        }
    }

    @Test func rsaAcceptsSubjectPublicKeyInfo() throws {
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        let key = try #require(SecKeyCreateRandomKey(attrs, nil))
        let pub = try #require(SecKeyCopyPublicKey(key))
        let raw = try #require(SecKeyCopyExternalRepresentation(pub, nil)) as Data
        func sequence(_ tag: UInt8, _ body: Data) -> Data {
            let length = body.count
            let prefix = length < 128 ? Data([tag, UInt8(length)]) : Data([tag, 0x82, UInt8(length >> 8), UInt8(length & 255)])
            return prefix + body
        }
        let rsaAlgorithm = Data([0x30,0x0d,0x06,0x09,0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x01,0x05,0x00])
        let spki = sequence(0x30, rsaAlgorithm + sequence(0x03, Data([0]) + raw))
        let pem = "-----BEGIN PUBLIC KEY-----\n" + spki.base64EncodedString() + "\n-----END PUBLIC KEY-----"
        let plain = Data(repeating: 31, count: 32)
        let encrypted = try FnOSCrypto.rsa(plain, pem: pem)
        let decoded = try #require(SecKeyCreateDecryptedData(key, .rsaEncryptionPKCS1, encrypted as CFData, nil)) as Data
        #expect(decoded == plain)
        #expect(throws: FnOSError.cryptoFailure) { try FnOSCrypto.rsa(plain, pem: "-----BEGIN PUBLIC KEY-----\nAA==\n-----END PUBLIC KEY-----") }
    }

    @Test func otpChallengeAndCompletion() async throws {
        let missing = FnOSClient(endpoint: URL(string: "https://nas")!, transport: try SimulatedNAS(requireOTP: true))
        await #expect(throws: FnOSError.otpRequired) { try await missing.login(username: "tester", password: "synthetic-only") }
        let completed = FnOSClient(endpoint: URL(string: "https://nas")!, transport: try SimulatedNAS(requireOTP: true))
        try await completed.login(username: "tester", password: "synthetic-only", otp: "123456")
        #expect(try await completed.containers().count == 1)
    }
}

actor SimulatedNAS: FnOSTransport {
    let privateKey: SecKey
    let publicPEM: String
    let secret = Data(repeating: 91, count: 32)
    let requireOTP: Bool
    let composeResponse: String?
    private(set) var signedMethods: [String] = []
    private(set) var closeCount = 0
    private(set) var signedRequests: [Data] = []
    private var imageResponses: [String: [String]]
    init(requireOTP: Bool, composeResponse: String? = nil, imageResponses: [String: [String]] = [:]) throws {
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        guard let key = SecKeyCreateRandomKey(attrs, nil), let pub = SecKeyCopyPublicKey(key), let data = SecKeyCopyExternalRepresentation(pub, nil) else { throw FnOSError.cryptoFailure }
        privateKey = key
        publicPEM = "-----BEGIN RSA PUBLIC KEY-----\n" + (data as Data).base64EncodedString() + "\n-----END RSA PUBLIC KEY-----"
        self.requireOTP = requireOTP
        self.composeResponse = composeResponse
        self.imageResponses = imageResponses
    }
    func exchange(_ message: String, matching requestID: String, collecting: FnOSListStream?) async throws -> Data {
        if message.hasPrefix("{") {
            #expect(collecting == nil)
            let body = try #require(JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: String])
            if body["req"] == "util.crypto.getRSAPub" {
                return try JSONSerialization.data(withJSONObject: ["reqid": requestID, "pub": publicPEM, "si": "synthetic-session"])
            }
            let wrappedKeyText = try #require(body["rsa"])
            let wrappedKey = try #require(Data(base64Encoded: wrappedKeyText))
            let key = try #require(SecKeyCreateDecryptedData(privateKey, .rsaEncryptionPKCS1, wrappedKey as CFData, nil)) as Data
            let ivText = try #require(body["iv"])
            let iv = try #require(Data(base64Encoded: ivText))
            let ciphertextText = try #require(body["aes"])
            let ciphertext = try #require(Data(base64Encoded: ciphertextText))
            let plain = try FnOSCrypto.aes(ciphertext, key: key, iv: iv, encrypt: false)
            let fields = try #require(JSONSerialization.jsonObject(with: plain) as? [String: Any])
            #expect(fields["reqid"] as? String == requestID)
            if fields["req"] as? String == "user.login" {
                #expect(fields["password"] as? String == "synthetic-only")
                if requireOTP { return try JSONSerialization.data(withJSONObject: ["reqid": requestID, "result": "succ", "isBindTwofaSecret": true, "isTrustedDevice": false, "accessToken": "synthetic-access"] as [String: Any]) }
            } else {
                #expect(fields["req"] as? String == "user.2fa.loginVerify")
                #expect(fields["code"] as? String == "123456")
            }
            return try JSONSerialization.data(withJSONObject: ["reqid": requestID, "result": "succ", "token": "synthetic-token", "secret": try FnOSCrypto.aes(secret, key: key, iv: iv, encrypt: true).base64EncodedString()])
        }
        let unsigned = Data(message.dropFirst(44).utf8)
        #expect(message == FnOSClient.signedMessage(unsigned, secret: secret))
        let fields = try #require(JSONSerialization.jsonObject(with: unsigned) as? [String: Any])
        let method = fields["req"] as? String ?? ""
        let expectedStream: FnOSListStream?
        switch method {
        case "appcgi.dockermgr.containerList": expectedStream = .containers
        case "appcgi.dockermgr.imageList": expectedStream = .images
        case "appcgi.dockermgr.composeBuild", "appcgi.dockermgr.composeStart", "appcgi.dockermgr.composeStop", "file.download":
            expectedStream = .composeAction
        case "file.ls": expectedStream = .files
        default: expectedStream = nil
        }
        #expect(collecting == expectedStream)
        signedMethods.append(method)
        signedRequests.append(unsigned)
        if var responses = imageResponses[method] {
            guard !responses.isEmpty else { throw FnOSError.timeout }
            let body = responses.removeFirst()
            imageResponses[method] = responses
            var response = try #require(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            if response["reqid"] == nil { response["reqid"] = requestID }
            return try JSONSerialization.data(withJSONObject: response)
        }
        if fields["req"] as? String == "appcgi.dockermgr.composeList" {
            #expect(Set(fields.keys) == ["req", "reqid"])
            #expect(fields["reqid"] as? String == requestID)
            var response = try #require(JSONSerialization.jsonObject(with: Data((composeResponse ?? #"{"result":"succ","rsp":[]}"#).utf8)) as? [String: Any])
            if response["reqid"] == nil { response["reqid"] = requestID }
            return try JSONSerialization.data(withJSONObject: response)
        }
        if ["appcgi.dockermgr.containerStart", "appcgi.dockermgr.containerStop", "appcgi.dockermgr.containerRestart"].contains(fields["req"] as? String ?? "") {
            #expect(fields["containerId"] as? String == "test-id")
            return try JSONSerialization.data(withJSONObject: ["reqid": requestID, "result": "succ"])
        }
        #expect(fields["req"] as? String == "appcgi.dockermgr.containerList")
        return try JSONSerialization.data(withJSONObject: ["reqid": requestID, "result": "succ", "rsp": [["Id": "test-id", "Names": ["/test-service"], "Image": "test:1", "State": "running"]]] as [String: Any])
    }
    func close() async { closeCount += 1 }
}

@Test func containerDiagnosticsNeverIncludeValuesOrArbitraryKeys() {
    let response: [String: Any] = ["reqid": "private-request", "result": "succ", "token": "private-token",
        "rsp": [["Id": "private-id", "Names": ["private-name"], "Image": "private-image", "State": ["private-state": true], "private-key": "private-value"]]]
    let summary = FnOSClient.containerResponseShape(response)
    #expect(summary.contains("rsp=array(1)"))
    #expect(summary.contains("State=object"))
    #expect(!summary.contains("private"))
    #expect(FnOSClient.containerResponseShape(["rsp": NSNull()]).contains("rsp=null"))
}
