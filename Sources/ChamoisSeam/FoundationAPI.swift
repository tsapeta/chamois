// The public API of this module that has types of Foundation. The CLI builds leave it out, because no code of a program can
// refer to Foundation if the program must start without it (LLP 0006#program-start). Nothing in the runtime can use it.
#if !CHAMOIS_NO_FOUNDATION_API
import CChamoisABI
import ChamoisCore
import ChamoisVM
import Foundation

public extension DetachedBufferScope {
    mutating func allocUint8Array(copying data: borrowing Data) throws -> JSValue {
        try data.withUnsafeBytes { try allocUint8Array(copying: $0.bindMemory(to: UInt8.self)) }
    }
}

extension Data: JSConvertible {
    public func toJSValue(in vm: JSVM) throws -> JSValue {
        try self.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            return try vm.allocTypedArray(copying: buf).typedArray
        }
    }

    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> Data {
        guard let bytes = vm.withReadView({ $0.uint8Bytes(of: val) }) else {
            throw SeamError.typeMismatch(expected: "Uint8Array", got: vm.toDisplayString(val))
        }
        return Data(buffer: bytes)
    }
}
#endif
