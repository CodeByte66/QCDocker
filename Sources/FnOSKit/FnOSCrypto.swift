import Foundation
import Security
import CommonCrypto

enum FnOSCrypto {
    static func random(count: Int) throws -> Data {
        var data = Data(count: count)
        guard data.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }) == errSecSuccess else { throw FnOSError.cryptoFailure }
        return data
    }
    static func aes(_ input: Data, key: Data, iv: Data, encrypt: Bool) throws -> Data {
        guard key.count == 32, iv.count == 16, encrypt || (!input.isEmpty && input.count % 16 == 0) else { throw FnOSError.cryptoFailure }
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let capacity = output.count
        var count = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { src in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), keyBytes.baseAddress, key.count, ivBytes.baseAddress, src.baseAddress, input.count, out.baseAddress, capacity, &count)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw FnOSError.cryptoFailure }
        output.count = count
        return output
    }
    static func rsa(_ input: Data, pem: String) throws -> Data {
        let encoded = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard var der = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else { throw FnOSError.cryptoFailure }
        if pem.contains("BEGIN PUBLIC KEY") {
            // Security imports PKCS#1, while fnOS supplies the SubjectPublicKeyInfo wrapper.
            var offset = 0
            let outer = try element(der, offset: &offset, tag: 0x30)
            var innerOffset = 0
            _ = try element(outer, offset: &innerOffset, tag: 0x30)
            let bits = try element(outer, offset: &innerOffset, tag: 0x03)
            guard bits.first == 0 else { throw FnOSError.cryptoFailure }
            der = Data(bits.dropFirst())
        }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let key = SecKeyCreateWithData(der as CFData, attributes, nil),
              SecKeyIsAlgorithmSupported(key, .encrypt, .rsaEncryptionPKCS1),
              let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, input as CFData, nil) else { throw FnOSError.cryptoFailure }
        return encrypted as Data
    }
    private static func element(_ data: Data, offset: inout Int, tag: UInt8) throws -> Data {
        let bytes = Array(data)
        guard offset + 2 <= bytes.count, bytes[offset] == tag else { throw FnOSError.cryptoFailure }
        offset += 1
        var length = Int(bytes[offset]); offset += 1
        if length & 0x80 != 0 {
            let size = length & 0x7f
            guard (1...4).contains(size), offset + size <= bytes.count else { throw FnOSError.cryptoFailure }
            length = 0
            for _ in 0..<size { length = length * 256 + Int(bytes[offset]); offset += 1 }
        }
        guard length <= bytes.count - offset else { throw FnOSError.cryptoFailure }
        let result = Data(bytes[offset..<(offset + length)])
        offset += length
        return result
    }
}
