import CChamoisABI
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation

/// Implements `node:fs` and `node:fs/promises`.
enum NodeFS {
    static func buildModule(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 32))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let o = { vm.tempRoot(at: mark) }
        // Sync APIs
        try NodeHelper.defineMethod(on: o(), name: "readFileSync", length: 2, snapshotKey: "chamois.node.fs.readFileSync", vm: vm, readFileSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "writeFileSync", length: 3, snapshotKey: "chamois.node.fs.writeFileSync", vm: vm, writeFileSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "appendFileSync", length: 3, snapshotKey: "chamois.node.fs.appendFileSync", vm: vm, appendFileSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "existsSync", length: 1, snapshotKey: "chamois.node.fs.existsSync", vm: vm, existsSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "statSync", length: 2, snapshotKey: "chamois.node.fs.statSync", vm: vm, statSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "lstatSync", length: 2, snapshotKey: "chamois.node.fs.lstatSync", vm: vm, lstatSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "readdirSync", length: 2, snapshotKey: "chamois.node.fs.readdirSync", vm: vm, readdirSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "mkdirSync", length: 2, snapshotKey: "chamois.node.fs.mkdirSync", vm: vm, mkdirSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "rmSync", length: 2, snapshotKey: "chamois.node.fs.rmSync", vm: vm, rmSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "unlinkSync", length: 1, snapshotKey: "chamois.node.fs.unlinkSync", vm: vm, unlinkSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "rmdirSync", length: 2, snapshotKey: "chamois.node.fs.rmdirSync", vm: vm, rmdirSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "renameSync", length: 2, snapshotKey: "chamois.node.fs.renameSync", vm: vm, renameSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "copyFileSync", length: 3, snapshotKey: "chamois.node.fs.copyFileSync", vm: vm, copyFileSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "realpathSync", length: 2, snapshotKey: "chamois.node.fs.realpathSync", vm: vm, realpathSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "chmodSync", length: 2, snapshotKey: "chamois.node.fs.chmodSync", vm: vm, chmodSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "mkdtempSync", length: 2, snapshotKey: "chamois.node.fs.mkdtempSync", vm: vm, mkdtempSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "accessSync", length: 2, snapshotKey: "chamois.node.fs.accessSync", vm: vm, accessSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "symlinkSync", length: 3, snapshotKey: "chamois.node.fs.symlinkSync", vm: vm, symlinkSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "readlinkSync", length: 2, snapshotKey: "chamois.node.fs.readlinkSync", vm: vm, readlinkSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "cpSync", length: 3, snapshotKey: "chamois.node.fs.cpSync", vm: vm, cpSyncFn)
        try NodeHelper.defineMethod(on: o(), name: "truncateSync", length: 2, snapshotKey: "chamois.node.fs.truncateSync", vm: vm, truncateSyncFn)

        // Callback APIs
        try NodeHelper.defineMethod(on: o(), name: "readFile", length: 3, snapshotKey: "chamois.node.fs.readFile", vm: vm, callbackWrap(readFileSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "writeFile", length: 4, snapshotKey: "chamois.node.fs.writeFile", vm: vm, callbackWrap(writeFileSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "appendFile", length: 4, snapshotKey: "chamois.node.fs.appendFile", vm: vm, callbackWrap(appendFileSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "stat", length: 3, snapshotKey: "chamois.node.fs.stat", vm: vm, callbackWrap(statSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "lstat", length: 3, snapshotKey: "chamois.node.fs.lstat", vm: vm, callbackWrap(lstatSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "readdir", length: 3, snapshotKey: "chamois.node.fs.readdir", vm: vm, callbackWrap(readdirSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "mkdir", length: 3, snapshotKey: "chamois.node.fs.mkdir", vm: vm, callbackWrap(mkdirSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "rm", length: 3, snapshotKey: "chamois.node.fs.rm", vm: vm, callbackWrap(rmSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "unlink", length: 2, snapshotKey: "chamois.node.fs.unlink", vm: vm, callbackWrap(unlinkSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "rmdir", length: 3, snapshotKey: "chamois.node.fs.rmdir", vm: vm, callbackWrap(rmdirSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "rename", length: 3, snapshotKey: "chamois.node.fs.rename", vm: vm, callbackWrap(renameSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "copyFile", length: 4, snapshotKey: "chamois.node.fs.copyFile", vm: vm, callbackWrap(copyFileSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "realpath", length: 3, snapshotKey: "chamois.node.fs.realpath", vm: vm, callbackWrap(realpathSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "chmod", length: 3, snapshotKey: "chamois.node.fs.chmod", vm: vm, callbackWrap(chmodSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "mkdtemp", length: 3, snapshotKey: "chamois.node.fs.mkdtemp", vm: vm, callbackWrap(mkdtempSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "access", length: 3, snapshotKey: "chamois.node.fs.access", vm: vm, callbackWrap(accessSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "symlink", length: 4, snapshotKey: "chamois.node.fs.symlink", vm: vm, callbackWrap(symlinkSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "readlink", length: 3, snapshotKey: "chamois.node.fs.readlink", vm: vm, callbackWrap(readlinkSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "cp", length: 4, snapshotKey: "chamois.node.fs.cp", vm: vm, callbackWrap(cpSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "truncate", length: 3, snapshotKey: "chamois.node.fs.truncate", vm: vm, callbackWrap(truncateSyncFn))

        // Streaming APIs (backed by node:stream)
        try NodeHelper.defineMethod(on: o(), name: "createReadStream", length: 2, snapshotKey: "chamois.node.fs.createReadStream", vm: vm, createReadStreamFn)
        try NodeHelper.defineMethod(on: o(), name: "createWriteStream", length: 2, snapshotKey: "chamois.node.fs.createWriteStream", vm: vm, createWriteStreamFn)

        let constants = try buildConstants(on: vm)
        let cIdx = vm.pushTempRoot(constants)
        try NodeHelper.setProp(on: o(), name: "constants", value: vm.tempRoot(at: cIdx), vm: vm)

        let promises = try buildPromisesObject(on: vm)
        let pIdx = vm.pushTempRoot(promises)
        try NodeHelper.setProp(on: o(), name: "promises", value: vm.tempRoot(at: pIdx), vm: vm)
        return vm.tempRoot(at: mark)
    }

    static func buildPromisesObject(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 24))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.defineMethod(on: o(), name: "readFile", length: 2, snapshotKey: "chamois.node.fs.promises.readFile", vm: vm, promiseWrap(readFileSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "writeFile", length: 3, snapshotKey: "chamois.node.fs.promises.writeFile", vm: vm, promiseWrap(writeFileSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "appendFile", length: 3, snapshotKey: "chamois.node.fs.promises.appendFile", vm: vm, promiseWrap(appendFileSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "stat", length: 2, snapshotKey: "chamois.node.fs.promises.stat", vm: vm, promiseWrap(statSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "lstat", length: 2, snapshotKey: "chamois.node.fs.promises.lstat", vm: vm, promiseWrap(lstatSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "readdir", length: 2, snapshotKey: "chamois.node.fs.promises.readdir", vm: vm, promiseWrap(readdirSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "mkdir", length: 2, snapshotKey: "chamois.node.fs.promises.mkdir", vm: vm, promiseWrap(mkdirSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "rm", length: 2, snapshotKey: "chamois.node.fs.promises.rm", vm: vm, promiseWrap(rmSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "unlink", length: 1, snapshotKey: "chamois.node.fs.promises.unlink", vm: vm, promiseWrap(unlinkSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "rmdir", length: 2, snapshotKey: "chamois.node.fs.promises.rmdir", vm: vm, promiseWrap(rmdirSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "rename", length: 2, snapshotKey: "chamois.node.fs.promises.rename", vm: vm, promiseWrap(renameSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "copyFile", length: 3, snapshotKey: "chamois.node.fs.promises.copyFile", vm: vm, promiseWrap(copyFileSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "realpath", length: 2, snapshotKey: "chamois.node.fs.promises.realpath", vm: vm, promiseWrap(realpathSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "chmod", length: 2, snapshotKey: "chamois.node.fs.promises.chmod", vm: vm, promiseWrap(chmodSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "mkdtemp", length: 2, snapshotKey: "chamois.node.fs.promises.mkdtemp", vm: vm, promiseWrap(mkdtempSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "access", length: 2, snapshotKey: "chamois.node.fs.promises.access", vm: vm, promiseWrap(accessSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "symlink", length: 3, snapshotKey: "chamois.node.fs.promises.symlink", vm: vm, promiseWrap(symlinkSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "readlink", length: 2, snapshotKey: "chamois.node.fs.promises.readlink", vm: vm, promiseWrap(readlinkSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "cp", length: 3, snapshotKey: "chamois.node.fs.promises.cp", vm: vm, promiseWrap(cpSyncFn))
        try NodeHelper.defineMethod(on: o(), name: "truncate", length: 2, snapshotKey: "chamois.node.fs.promises.truncate", vm: vm, promiseWrap(truncateSyncFn))

        let constants = try buildConstants(on: vm)
        let cIdx = vm.pushTempRoot(constants)
        try NodeHelper.setProp(on: o(), name: "constants", value: vm.tempRoot(at: cIdx), vm: vm)
        return vm.tempRoot(at: mark)
    }

    private static func buildConstants(on vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }
        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.setProp(on: o(), name: "F_OK", value: .number(0), vm: vm)
        try NodeHelper.setProp(on: o(), name: "R_OK", value: .number(4), vm: vm)
        try NodeHelper.setProp(on: o(), name: "W_OK", value: .number(2), vm: vm)
        try NodeHelper.setProp(on: o(), name: "X_OK", value: .number(1), vm: vm)
        try NodeHelper.setProp(on: o(), name: "COPYFILE_EXCL", value: .number(1), vm: vm)
        try NodeHelper.setProp(on: o(), name: "COPYFILE_FICLONE", value: .number(2), vm: vm)
        try NodeHelper.setProp(on: o(), name: "COPYFILE_FICLONE_FORCE", value: .number(4), vm: vm)
        return vm.tempRoot(at: mark)
    }

    private static func promiseWrap(_ syncFn: @escaping NativeFunction) -> NativeFunction {
        return { vm, thisVal, args in
            do {
                let res = try syncFn(vm, thisVal, args)
                return try NodeHelper.resolvedPromise(vm: vm, value: res)
            } catch {
                return try NodeHelper.rejectedPromise(vm: vm, error: error)
            }
        }
    }

    private static func callbackWrap(_ syncFn: @escaping NativeFunction) -> NativeFunction {
        return { vm, thisVal, args in
            guard args.count >= 1, vm.isCallable(args[args.count - 1]) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"cb\" argument must be of type function", ctorName: "TypeError")
            }
            let cbMark = vm.pushTempRoot(args[args.count - 1])
            let thisMark = vm.pushTempRoot(thisVal)
            var leadIndices: [Int] = []
            leadIndices.reserveCapacity(args.count - 1)
            for i in 0..<(args.count - 1) {
                leadIndices.append(vm.pushTempRoot(args[i]))
            }
            defer { vm.popTempRoots(to: cbMark) }

            let leadVals = leadIndices.map { vm.tempRoot(at: $0) }
            do {
                let res = try leadVals.withUnsafeBufferPointer { buf in
                    try syncFn(vm, vm.tempRoot(at: thisMark), buf)
                }
                let resIdx = vm.pushTempRoot(res)
                if vm.tempRoot(at: resIdx).isUndefined {
                    try NodeHelper.queueBoundMicrotask(vm: vm, callback: vm.tempRoot(at: cbMark), args: [.null])
                } else {
                    try NodeHelper.queueBoundMicrotask(vm: vm, callback: vm.tempRoot(at: cbMark), args: [.null, vm.tempRoot(at: resIdx)])
                }
            } catch {
                let errVal = try NodeHelper.extractErrorValue(vm: vm, error: error)
                let errIdx = vm.pushTempRoot(errVal)
                try NodeHelper.queueBoundMicrotask(vm: vm, callback: vm.tempRoot(at: cbMark), args: [vm.tempRoot(at: errIdx)])
            }
            return .undefined
        }
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.fs.readFileSync"] = readFileSyncFn
        map["chamois.node.fs.writeFileSync"] = writeFileSyncFn
        map["chamois.node.fs.appendFileSync"] = appendFileSyncFn
        map["chamois.node.fs.existsSync"] = existsSyncFn
        map["chamois.node.fs.statSync"] = statSyncFn
        map["chamois.node.fs.lstatSync"] = lstatSyncFn
        map["chamois.node.fs.readdirSync"] = readdirSyncFn
        map["chamois.node.fs.mkdirSync"] = mkdirSyncFn
        map["chamois.node.fs.rmSync"] = rmSyncFn
        map["chamois.node.fs.unlinkSync"] = unlinkSyncFn
        map["chamois.node.fs.rmdirSync"] = rmdirSyncFn
        map["chamois.node.fs.renameSync"] = renameSyncFn
        map["chamois.node.fs.copyFileSync"] = copyFileSyncFn
        map["chamois.node.fs.realpathSync"] = realpathSyncFn
        map["chamois.node.fs.chmodSync"] = chmodSyncFn
        map["chamois.node.fs.mkdtempSync"] = mkdtempSyncFn
        map["chamois.node.fs.accessSync"] = accessSyncFn
        map["chamois.node.fs.symlinkSync"] = symlinkSyncFn
        map["chamois.node.fs.readlinkSync"] = readlinkSyncFn
        map["chamois.node.fs.cpSync"] = cpSyncFn
        map["chamois.node.fs.truncateSync"] = truncateSyncFn

        map["chamois.node.fs.readFile"] = callbackWrap(readFileSyncFn)
        map["chamois.node.fs.writeFile"] = callbackWrap(writeFileSyncFn)
        map["chamois.node.fs.appendFile"] = callbackWrap(appendFileSyncFn)
        map["chamois.node.fs.stat"] = callbackWrap(statSyncFn)
        map["chamois.node.fs.lstat"] = callbackWrap(lstatSyncFn)
        map["chamois.node.fs.readdir"] = callbackWrap(readdirSyncFn)
        map["chamois.node.fs.mkdir"] = callbackWrap(mkdirSyncFn)
        map["chamois.node.fs.rm"] = callbackWrap(rmSyncFn)
        map["chamois.node.fs.unlink"] = callbackWrap(unlinkSyncFn)
        map["chamois.node.fs.rmdir"] = callbackWrap(rmdirSyncFn)
        map["chamois.node.fs.rename"] = callbackWrap(renameSyncFn)
        map["chamois.node.fs.copyFile"] = callbackWrap(copyFileSyncFn)
        map["chamois.node.fs.realpath"] = callbackWrap(realpathSyncFn)
        map["chamois.node.fs.chmod"] = callbackWrap(chmodSyncFn)
        map["chamois.node.fs.mkdtemp"] = callbackWrap(mkdtempSyncFn)
        map["chamois.node.fs.access"] = callbackWrap(accessSyncFn)
        map["chamois.node.fs.symlink"] = callbackWrap(symlinkSyncFn)
        map["chamois.node.fs.readlink"] = callbackWrap(readlinkSyncFn)
        map["chamois.node.fs.cp"] = callbackWrap(cpSyncFn)
        map["chamois.node.fs.truncate"] = callbackWrap(truncateSyncFn)
        map["chamois.node.fs.createReadStream"] = createReadStreamFn
        map["chamois.node.fs.createWriteStream"] = createWriteStreamFn

        map["chamois.node.fs.promises.readFile"] = promiseWrap(readFileSyncFn)
        map["chamois.node.fs.promises.writeFile"] = promiseWrap(writeFileSyncFn)
        map["chamois.node.fs.promises.appendFile"] = promiseWrap(appendFileSyncFn)
        map["chamois.node.fs.promises.stat"] = promiseWrap(statSyncFn)
        map["chamois.node.fs.promises.lstat"] = promiseWrap(lstatSyncFn)
        map["chamois.node.fs.promises.readdir"] = promiseWrap(readdirSyncFn)
        map["chamois.node.fs.promises.mkdir"] = promiseWrap(mkdirSyncFn)
        map["chamois.node.fs.promises.rm"] = promiseWrap(rmSyncFn)
        map["chamois.node.fs.promises.unlink"] = promiseWrap(unlinkSyncFn)
        map["chamois.node.fs.promises.rmdir"] = promiseWrap(rmdirSyncFn)
        map["chamois.node.fs.promises.rename"] = promiseWrap(renameSyncFn)
        map["chamois.node.fs.promises.copyFile"] = promiseWrap(copyFileSyncFn)
        map["chamois.node.fs.promises.realpath"] = promiseWrap(realpathSyncFn)
        map["chamois.node.fs.promises.chmod"] = promiseWrap(chmodSyncFn)
        map["chamois.node.fs.promises.mkdtemp"] = promiseWrap(mkdtempSyncFn)
        map["chamois.node.fs.promises.access"] = promiseWrap(accessSyncFn)
        map["chamois.node.fs.promises.symlink"] = promiseWrap(symlinkSyncFn)
        map["chamois.node.fs.promises.readlink"] = promiseWrap(readlinkSyncFn)
        map["chamois.node.fs.promises.cp"] = promiseWrap(cpSyncFn)
        map["chamois.node.fs.promises.truncate"] = promiseWrap(truncateSyncFn)

        map["chamois.node.fs.stat.isFile"] = statIsFileFn
        map["chamois.node.fs.stat.isDirectory"] = statIsDirectoryFn
        map["chamois.node.fs.stat.isSymbolicLink"] = statIsSymlinkFn
        map["chamois.node.fs.stat.isFIFO"] = statIsFifoFn
        map["chamois.node.fs.stat.isSocket"] = statIsSocketFn
        map["chamois.node.fs.stat.isBlockDevice"] = statIsBlockFn
        map["chamois.node.fs.stat.isCharacterDevice"] = statIsCharFn
    }

    // MARK: - Path & Error Helpers

    private static func resolveFSPath(_ val: JSValue?, vm: JSVM) throws -> String {
        guard let val else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"path\" argument must be of type string, Buffer, or URL", ctorName: "TypeError")
        }
        if val.isString, let s = vm.readString(val) {
            return s
        }
        if let bytes = try NodeHelper.extractBytes(from: val, vm: vm) {
            return String(decoding: bytes, as: UTF8.self)
        }
        if val.isObject {
            let mark = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: mark) }
            let hrefVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("href"))
            if hrefVal.isString, let href = vm.readString(hrefVal), href.hasPrefix("file://"),
               let url = URL(string: href) {
                return url.path
            }
        }
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"path\" argument must be of type string, Buffer, or URL", ctorName: "TypeError")
    }

    private static func extractNumericFD(_ val: JSValue?) -> Int32? {
        guard let val, let n = val.asNumber, n.isFinite, n >= 0, n <= Double(Int32.max), n.rounded() == n else {
            return nil
        }
        return Int32(n)
    }

    private static func posixCode(from errNo: Int32) -> (code: String, desc: String) {
        switch errNo {
        case 1: return ("EPERM", "operation not permitted")
        case 2: return ("ENOENT", "no such file or directory")
        case 3: return ("ESRCH", "no such process")
        case 9: return ("EBADF", "bad file descriptor")
        case 13: return ("EACCES", "permission denied")
        case 17: return ("EEXIST", "file already exists")
        case 20: return ("ENOTDIR", "not a directory")
        case 21: return ("EISDIR", "illegal operation on a directory")
        case 22: return ("EINVAL", "invalid argument")
        case 39, 66: return ("ENOTEMPTY", "directory not empty") // 39 Linux/Win, 66 macOS
        case 36, 63: return ("ENAMETOOLONG", "file name too long")
        case 40, 62: return ("ELOOP", "too many levels of symbolic links")
        default: return ("EIO", "i/o error (\(errNo))")
        }
    }

    private static func throwFSError(vm: JSVM, errnoVal: Int32, syscall: String, path: String) throws -> Never {
        let (code, desc) = posixCode(from: errnoVal)
        try NodeHelper.throwNodeError(
            vm: vm,
            code: code,
            message: "\(code): \(desc), \(syscall) '\(path)'",
            syscall: syscall,
            path: path,
            errnoVal: errnoVal
        )
    }

    private static func throwFoundationFSError(vm: JSVM, error: Error, syscall: String, path: String) throws -> Never {
        let nsErr = error as NSError
        if nsErr.domain == NSPOSIXErrorDomain {
            try throwFSError(vm: vm, errnoVal: Int32(nsErr.code), syscall: syscall, path: path)
        }
        let code: String
        switch nsErr.code {
        case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
            code = "ENOENT"
        case NSFileWriteFileExistsError:
            code = "EEXIST"
        case NSFileReadNoPermissionError, NSFileWriteNoPermissionError:
            code = "EACCES"
        default:
            code = "EIO"
        }
        try NodeHelper.throwNodeError(
            vm: vm,
            code: code,
            message: "\(code): \(nsErr.localizedDescription), \(syscall) '\(path)'",
            syscall: syscall,
            path: path
        )
    }

    private static func readEncodingOption(_ optVal: JSValue?, vm: JSVM) throws -> NodeEncoding? {
        guard let optVal, !optVal.isUndefined && !optVal.isNull else { return nil }
        if optVal.isString, let s = vm.readString(optVal) {
            guard let enc = NodeEncoding.parse(s) else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(s)", ctorName: "TypeError")
            }
            return enc
        }
        if optVal.isObject {
            let mark = vm.pushTempRoot(optVal)
            defer { vm.popTempRoots(to: mark) }
            let encVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("encoding"))
            if !encVal.isUndefined && !encVal.isNull {
                let s = try vm.toJSString(encVal)
                guard let enc = NodeEncoding.parse(s) else {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(s)", ctorName: "TypeError")
                }
                return enc
            }
        }
        return nil
    }

    private static func readBoolOption(_ optVal: JSValue?, key: String, defaultVal: Bool = false, vm: JSVM) throws -> Bool {
        guard let optVal, optVal.isObject else { return defaultVal }
        let mark = vm.pushTempRoot(optVal)
        defer { vm.popTempRoots(to: mark) }
        let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(key))
        return v.isUndefined ? defaultVal : vm.isTruthy(v)
    }

    // MARK: - Stat & Dirent Builders

    private nonisolated(unsafe) static let statIsFileFn: NativeFunction = { vm, thisVal, _ in
        let k = (try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("_kind")))?.asNumber ?? 0
        return .bool(Int(k) == 1)
    }
    private nonisolated(unsafe) static let statIsDirectoryFn: NativeFunction = { vm, thisVal, _ in
        let k = (try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("_kind")))?.asNumber ?? 0
        return .bool(Int(k) == 2)
    }
    private nonisolated(unsafe) static let statIsSymlinkFn: NativeFunction = { vm, thisVal, _ in
        let k = (try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("_kind")))?.asNumber ?? 0
        return .bool(Int(k) == 3)
    }
    private nonisolated(unsafe) static let statIsFifoFn: NativeFunction = { vm, thisVal, _ in
        let k = (try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("_kind")))?.asNumber ?? 0
        return .bool(Int(k) == 4)
    }
    private nonisolated(unsafe) static let statIsSocketFn: NativeFunction = { vm, thisVal, _ in
        let k = (try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("_kind")))?.asNumber ?? 0
        return .bool(Int(k) == 5)
    }
    private nonisolated(unsafe) static let statIsBlockFn: NativeFunction = { vm, thisVal, _ in
        let k = (try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("_kind")))?.asNumber ?? 0
        return .bool(Int(k) == 6)
    }
    private nonisolated(unsafe) static let statIsCharFn: NativeFunction = { vm, thisVal, _ in
        let k = (try? vm.getPropertyThrowing(thisVal, atomId: vm.internAtom("_kind")))?.asNumber ?? 0
        return .bool(Int(k) == 7)
    }

    private static func attachKindMethods(on target: JSValue, kind: UInt32, vm: JSVM) throws {
        let mark = vm.pushTempRoot(target)
        defer { vm.popTempRoots(to: mark) }
        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.setProp(on: o(), name: "_kind", value: .number(Double(kind)), vm: vm)
        try NodeHelper.defineMethod(on: o(), name: "isFile", length: 0, snapshotKey: "chamois.node.fs.stat.isFile", vm: vm, statIsFileFn)
        try NodeHelper.defineMethod(on: o(), name: "isDirectory", length: 0, snapshotKey: "chamois.node.fs.stat.isDirectory", vm: vm, statIsDirectoryFn)
        try NodeHelper.defineMethod(on: o(), name: "isSymbolicLink", length: 0, snapshotKey: "chamois.node.fs.stat.isSymbolicLink", vm: vm, statIsSymlinkFn)
        try NodeHelper.defineMethod(on: o(), name: "isFIFO", length: 0, snapshotKey: "chamois.node.fs.stat.isFIFO", vm: vm, statIsFifoFn)
        try NodeHelper.defineMethod(on: o(), name: "isSocket", length: 0, snapshotKey: "chamois.node.fs.stat.isSocket", vm: vm, statIsSocketFn)
        try NodeHelper.defineMethod(on: o(), name: "isBlockDevice", length: 0, snapshotKey: "chamois.node.fs.stat.isBlockDevice", vm: vm, statIsBlockFn)
        try NodeHelper.defineMethod(on: o(), name: "isCharacterDevice", length: 0, snapshotKey: "chamois.node.fs.stat.isCharacterDevice", vm: vm, statIsCharFn)
    }

    private static func makeDate(ms: Double, vm: JSVM) throws -> JSValue {
        let dateCtor = vm.getGlobal("Date")
        let mark = vm.pushTempRoot(dateCtor)
        defer { vm.popTempRoots(to: mark) }
        return try [JSValue.number(ms)].withUnsafeBufferPointer { buf in
            try vm.constructValue(vm.tempRoot(at: mark), args: buf)
        }
    }

    private static func buildStatsObject(_ st: ChFsStat, vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 20))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let o = { vm.tempRoot(at: mark) }
        try NodeHelper.setProp(on: o(), name: "size", value: .number(Double(st.size)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "mode", value: .number(Double(st.mode)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "dev", value: .number(Double(st.dev)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "ino", value: .number(Double(st.ino)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "nlink", value: .number(Double(st.nlink)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "uid", value: .number(Double(st.uid)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "gid", value: .number(Double(st.gid)), vm: vm)
        try NodeHelper.setProp(on: o(), name: "atimeMs", value: .number(st.atimeMs), vm: vm)
        try NodeHelper.setProp(on: o(), name: "mtimeMs", value: .number(st.mtimeMs), vm: vm)
        try NodeHelper.setProp(on: o(), name: "ctimeMs", value: .number(st.ctimeMs), vm: vm)
        try NodeHelper.setProp(on: o(), name: "birthtimeMs", value: .number(st.birthtimeMs), vm: vm)

        let atime = try makeDate(ms: st.atimeMs, vm: vm)
        try NodeHelper.setProp(on: o(), name: "atime", value: atime, vm: vm)
        let mtime = try makeDate(ms: st.mtimeMs, vm: vm)
        try NodeHelper.setProp(on: o(), name: "mtime", value: mtime, vm: vm)
        let ctime = try makeDate(ms: st.ctimeMs, vm: vm)
        try NodeHelper.setProp(on: o(), name: "ctime", value: ctime, vm: vm)
        let btime = try makeDate(ms: st.birthtimeMs, vm: vm)
        try NodeHelper.setProp(on: o(), name: "birthtime", value: btime, vm: vm)

        try attachKindMethods(on: o(), kind: st.kind, vm: vm)
        return vm.tempRoot(at: mark)
    }

    // MARK: - Sync FS Implementations

    private static func readAllFromFD(_ fd: Int32, vm: JSVM) throws -> [UInt8] {
        var out: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            var errNo: Int32 = 0
            let n = chunk.withUnsafeMutableBytes { raw in
                ch_fd_read(fd, raw.baseAddress, raw.count, &errNo)
            }
            if n < 0 {
                try throwFSError(vm: vm, errnoVal: errNo, syscall: "read", path: "fd:\(fd)")
            }
            if n == 0 { break }
            out.append(contentsOf: chunk[0..<Int(n)])
        }
        return out
    }

    private static func writeAllToFD(_ fd: Int32, bytes: [UInt8], vm: JSVM) throws {
        var offset = 0
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < bytes.count {
                var errNo: Int32 = 0
                let n = ch_fd_write(fd, base.advanced(by: offset), bytes.count - offset, &errNo)
                if n < 0 {
                    try throwFSError(vm: vm, errnoVal: errNo, syscall: "write", path: "fd:\(fd)")
                }
                if n == 0 { break }
                offset += Int(n)
            }
        }
        if fd == 1 { ChamoisPlatform.flushStdout() }
        else if fd == 2 { ChamoisPlatform.flushStderr() }
    }

    private nonisolated(unsafe) static let readFileSyncFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let enc = try readEncodingOption(vm.tempRoot(at: optIdx), vm: vm)
        let firstVal = vm.tempRoot(at: mark)
        if let fd = extractNumericFD(firstVal) {
            let bytes = try readAllFromFD(fd, vm: vm)
            if let enc {
                let decoded = bytes.withUnsafeBufferPointer { NodeHelper.decodeBytes($0, encoding: enc) }
                return try vm.allocString(decoded)
            }
            return try NodeBuffer.makeBuffer(copying: bytes, vm: vm)
        }
        let path = try resolveFSPath(firstVal, vm: vm)

        var st = ChFsStat()
        var errNo: Int32 = 0
        if ch_fs_stat(path, 1, &st, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "open", path: path)
        }
        if st.kind == 2 {
            try throwFSError(vm: vm, errnoVal: 21, syscall: "read", path: path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "open", path: path)
        }
        if let enc {
            let decoded: String = data.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self)
                return NodeHelper.decodeBytes(ptr, encoding: enc)
            }
            return try vm.allocString(decoded)
        }
        return try NodeBuffer.makeBuffer(copying: Array(data), vm: vm)
    }

    private static func extractWriteBytes(dataVal: JSValue, optVal: JSValue?, vm: JSVM) throws -> [UInt8] {
        if let bytes = try NodeHelper.extractBytes(from: dataVal, vm: vm) {
            return bytes
        }
        if dataVal.isString, let s = vm.readString(dataVal) {
            let enc = (try readEncodingOption(optVal, vm: vm)) ?? .utf8
            return NodeHelper.encodeString(s, encoding: enc)
        }
        try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"data\" argument must be of type string or an instance of Buffer, TypedArray, or DataView", ctorName: "TypeError")
    }

    private nonisolated(unsafe) static let writeFileSyncFn: NativeFunction = { vm, _, args in
        guard args.count >= 2 else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"data\" argument is required", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(args[0])
        let dataIdx = vm.pushTempRoot(args[1])
        let optIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let bytes = try extractWriteBytes(dataVal: vm.tempRoot(at: dataIdx), optVal: vm.tempRoot(at: optIdx), vm: vm)
        let firstVal = vm.tempRoot(at: mark)
        if let fd = extractNumericFD(firstVal) {
            try writeAllToFD(fd, bytes: bytes, vm: vm)
            return .undefined
        }
        let path = try resolveFSPath(firstVal, vm: vm)
        do {
            try Data(bytes).write(to: URL(fileURLWithPath: path))
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "open", path: path)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let appendFileSyncFn: NativeFunction = { vm, _, args in
        guard args.count >= 2 else {
            try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"data\" argument is required", ctorName: "TypeError")
        }
        let mark = vm.pushTempRoot(args[0])
        let dataIdx = vm.pushTempRoot(args[1])
        let optIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let bytes = try extractWriteBytes(dataVal: vm.tempRoot(at: dataIdx), optVal: vm.tempRoot(at: optIdx), vm: vm)
        let firstVal = vm.tempRoot(at: mark)
        if let fd = extractNumericFD(firstVal) {
            try writeAllToFD(fd, bytes: bytes, vm: vm)
            return .undefined
        }
        let path = try resolveFSPath(firstVal, vm: vm)
        let url = URL(fileURLWithPath: path)
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            do {
                try Data(bytes).write(to: url)
            } catch {
                try throwFoundationFSError(vm: vm, error: error, syscall: "open", path: path)
            }
            return .undefined
        }
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(bytes))
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "open", path: path)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let existsSyncFn: NativeFunction = { vm, _, args in
        guard let first = args.first else { return .bool(false) }
        guard let path = try? resolveFSPath(first, vm: vm) else { return .bool(false) }
        var st = ChFsStat()
        var errNo: Int32 = 0
        return .bool(ch_fs_stat(path, 1, &st, &errNo) != 0)
    }

    private static func doStat(args: UnsafeBufferPointer<JSValue>, followSymlinks: Bool, vm: JSVM) throws -> JSValue {
        let path = try resolveFSPath(args.first, vm: vm)
        let throwIfNoEntry = try readBoolOption(args.count >= 2 ? args[1] : nil, key: "throwIfNoEntry", defaultVal: true, vm: vm)
        var st = ChFsStat()
        var errNo: Int32 = 0
        if ch_fs_stat(path, followSymlinks ? 1 : 0, &st, &errNo) == 0 {
            if !throwIfNoEntry && errNo == 2 { return .undefined }
            try throwFSError(vm: vm, errnoVal: errNo, syscall: followSymlinks ? "stat" : "lstat", path: path)
        }
        return try buildStatsObject(st, vm: vm)
    }

    private nonisolated(unsafe) static let statSyncFn: NativeFunction = { vm, _, args in
        try doStat(args: args, followSymlinks: true, vm: vm)
    }
    private nonisolated(unsafe) static let lstatSyncFn: NativeFunction = { vm, _, args in
        try doStat(args: args, followSymlinks: false, vm: vm)
    }

    private nonisolated(unsafe) static let readdirSyncFn: NativeFunction = { vm, _, args in
        let path = try resolveFSPath(args.first, vm: vm)
        let withFileTypes = try readBoolOption(args.count >= 2 ? args[1] : nil, key: "withFileTypes", defaultVal: false, vm: vm)
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: path).sorted()
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "scandir", path: path)
        }
        let arr = try vm.allocSVArray(capacity: entries.count)
        let arrMark = vm.pushTempRoot(arr)
        defer { vm.popTempRoots(to: arrMark) }
        for name in entries {
            if withFileTypes {
                let fullPath = URL(fileURLWithPath: path).appendingPathComponent(name).path
                var st = ChFsStat()
                var errNo: Int32 = 0
                _ = ch_fs_stat(fullPath, 0, &st, &errNo)
                let dirent = JSValue.object(try vm.allocObjectCell(inlineCap: 12))
                let dIdx = vm.pushTempRoot(dirent)
                try NodeHelper.setStringProp(on: vm.tempRoot(at: dIdx), name: "name", value: name, vm: vm)
                try NodeHelper.setStringProp(on: vm.tempRoot(at: dIdx), name: "parentPath", value: path, vm: vm)
                try attachKindMethods(on: vm.tempRoot(at: dIdx), kind: st.kind, vm: vm)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrMark), element: vm.tempRoot(at: dIdx))
                vm.popTempRoots(to: dIdx)
            } else {
                let s = try vm.allocString(name)
                let sIdx = vm.pushTempRoot(s)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrMark), element: vm.tempRoot(at: sIdx))
                vm.popTempRoots(to: sIdx)
            }
        }
        return vm.tempRoot(at: arrMark)
    }

    private nonisolated(unsafe) static let mkdirSyncFn: NativeFunction = { vm, _, args in
        let path = try resolveFSPath(args.first, vm: vm)
        let recursive = try readBoolOption(args.count >= 2 ? args[1] : nil, key: "recursive", defaultVal: false, vm: vm)
        let fm = FileManager.default
        if !recursive {
            var st = ChFsStat()
            var errNo: Int32 = 0
            if ch_fs_stat(path, 0, &st, &errNo) != 0 {
                try throwFSError(vm: vm, errnoVal: 17, syscall: "mkdir", path: path)
            }
        }
        do {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: recursive, attributes: nil)
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "mkdir", path: path)
        }
        return recursive ? (try vm.allocString(path)) : .undefined
    }

    private nonisolated(unsafe) static let rmSyncFn: NativeFunction = { vm, _, args in
        let path = try resolveFSPath(args.first, vm: vm)
        let recursive = try readBoolOption(args.count >= 2 ? args[1] : nil, key: "recursive", defaultVal: false, vm: vm)
        let force = try readBoolOption(args.count >= 2 ? args[1] : nil, key: "force", defaultVal: false, vm: vm)
        var st = ChFsStat()
        var errNo: Int32 = 0
        if ch_fs_stat(path, 0, &st, &errNo) == 0 {
            if force && errNo == 2 { return .undefined }
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "rm", path: path)
        }
        if st.kind == 2 && !recursive {
            try throwFSError(vm: vm, errnoVal: 21, syscall: "rm", path: path)
        }
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            if !force {
                try throwFoundationFSError(vm: vm, error: error, syscall: "rm", path: path)
            }
        }
        return .undefined
    }

    private nonisolated(unsafe) static let unlinkSyncFn: NativeFunction = { vm, _, args in
        let path = try resolveFSPath(args.first, vm: vm)
        var st = ChFsStat()
        var errNo: Int32 = 0
        if ch_fs_stat(path, 0, &st, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "unlink", path: path)
        }
        if st.kind == 2 {
            try throwFSError(vm: vm, errnoVal: 21, syscall: "unlink", path: path)
        }
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "unlink", path: path)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let rmdirSyncFn: NativeFunction = { vm, _, args in
        let path = try resolveFSPath(args.first, vm: vm)
        let recursive = try readBoolOption(args.count >= 2 ? args[1] : nil, key: "recursive", defaultVal: false, vm: vm)
        var st = ChFsStat()
        var errNo: Int32 = 0
        if ch_fs_stat(path, 0, &st, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "rmdir", path: path)
        }
        if st.kind != 2 {
            try throwFSError(vm: vm, errnoVal: 20, syscall: "rmdir", path: path)
        }
        if !recursive {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            if !contents.isEmpty {
                try throwFSError(vm: vm, errnoVal: 39, syscall: "rmdir", path: path)
            }
        }
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "rmdir", path: path)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let renameSyncFn: NativeFunction = { vm, _, args in
        let oldPath = try resolveFSPath(args.first, vm: vm)
        let newPath = try resolveFSPath(args.count >= 2 ? args[1] : nil, vm: vm)
        let fm = FileManager.default
        var st = ChFsStat()
        var errNo: Int32 = 0
        if ch_fs_stat(oldPath, 0, &st, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "rename", path: oldPath)
        }
        do {
            if fm.fileExists(atPath: newPath) {
                try fm.removeItem(atPath: newPath)
            }
            try fm.moveItem(atPath: oldPath, toPath: newPath)
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "rename", path: oldPath)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let copyFileSyncFn: NativeFunction = { vm, _, args in
        let src = try resolveFSPath(args.first, vm: vm)
        let dst = try resolveFSPath(args.count >= 2 ? args[1] : nil, vm: vm)
        let mode = (args.count >= 3 && !args[2].isUndefined) ? Int(try vm.toNumberThrowing(args[2])) : 0
        let fm = FileManager.default
        if (mode & 1) != 0 && fm.fileExists(atPath: dst) {
            try throwFSError(vm: vm, errnoVal: 17, syscall: "copyfile", path: dst)
        }
        do {
            if fm.fileExists(atPath: dst) {
                try fm.removeItem(atPath: dst)
            }
            try fm.copyItem(atPath: src, toPath: dst)
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "copyfile", path: src)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let realpathSyncFn: NativeFunction = { vm, _, args in
        let path = try resolveFSPath(args.first, vm: vm)
        var buf = [CChar](repeating: 0, count: 4096)
        var errNo: Int32 = 0
        let len = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            Int(ch_fs_realpath(path, ptr.baseAddress!, ptr.count, &errNo))
        }
        if len == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "realpath", path: path)
        }
        let resolved = buf.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
        return try vm.allocString(resolved)
    }

    private nonisolated(unsafe) static let chmodSyncFn: NativeFunction = { vm, _, args in
        let path = try resolveFSPath(args.first, vm: vm)
        let modeVal = args.count >= 2 ? args[1] : .number(0)
        let modeNum: UInt32
        if modeVal.isString, let s = vm.readString(modeVal), let parsed = UInt32(s, radix: 8) {
            modeNum = parsed
        } else {
            modeNum = UInt32(truncatingIfNeeded: Int(try vm.toNumberThrowing(modeVal)))
        }
        var errNo: Int32 = 0
        if ch_fs_chmod(path, modeNum, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "chmod", path: path)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let mkdtempSyncFn: NativeFunction = { vm, _, args in
        let prefix = try resolveFSPath(args.first, vm: vm)
        var rand = [UInt8](repeating: 0, count: 6)
        _ = rand.withUnsafeMutableBytes { ch_random_bytes($0.baseAddress, $0.count) }
        let alphabet: [Character] = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let suffix = String(rand.map { alphabet[Int($0) % alphabet.count] })
        let full = prefix + suffix
        do {
            try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: false, attributes: nil)
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "mkdtemp", path: full)
        }
        return try vm.allocString(full)
    }

    private nonisolated(unsafe) static let accessSyncFn: NativeFunction = { vm, _, args in
        let path = try resolveFSPath(args.first, vm: vm)
        let mode = (args.count >= 2 && !args[1].isUndefined) ? Int(try vm.toNumberThrowing(args[1])) : 0
        var st = ChFsStat()
        var errNo: Int32 = 0
        if ch_fs_stat(path, 1, &st, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "access", path: path)
        }
        let fm = FileManager.default
        if (mode & 4) != 0 && !fm.isReadableFile(atPath: path) {
            try throwFSError(vm: vm, errnoVal: 13, syscall: "access", path: path)
        }
        if (mode & 2) != 0 && !fm.isWritableFile(atPath: path) {
            try throwFSError(vm: vm, errnoVal: 13, syscall: "access", path: path)
        }
        if (mode & 1) != 0 && !fm.isExecutableFile(atPath: path) {
            try throwFSError(vm: vm, errnoVal: 13, syscall: "access", path: path)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let symlinkSyncFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let pIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        let tIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let target = try resolveFSPath(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let linkPath = try resolveFSPath(args.count >= 2 ? vm.tempRoot(at: pIdx) : nil, vm: vm)
        var isDir: Int32 = 0
        let typeArg = vm.tempRoot(at: tIdx)
        if !typeArg.isUndefined && !typeArg.isNull {
            let typeStr = try vm.toJSString(typeArg)
            if typeStr == "dir" || typeStr == "junction" {
                isDir = 1
            } else if typeStr == "file" {
                isDir = 0
            } else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_VALUE", message: "The argument 'type' must be one of 'dir', 'file', or 'junction'. Received '\(typeStr)'", ctorName: "TypeError")
            }
        } else {
            let checkPath: String
            if target.hasPrefix("/") || target.hasPrefix("\\") || (target.count >= 2 && target[target.index(after: target.startIndex)] == ":") {
                checkPath = target
            } else {
                checkPath = URL(fileURLWithPath: linkPath).deletingLastPathComponent().appendingPathComponent(target).path
            }
            var st = ChFsStat()
            var errNo: Int32 = 0
            if ch_fs_stat(checkPath, 1, &st, &errNo) != 0 && st.kind == 2 {
                isDir = 1
            }
        }
        var errNo: Int32 = 0
        if ch_fs_symlink(target, linkPath, isDir, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "symlink", path: linkPath)
        }
        return .undefined
    }

    private nonisolated(unsafe) static let readlinkSyncFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let path = try resolveFSPath(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let optVal = vm.tempRoot(at: optIdx)
        var wantsBuffer = false
        var enc: NodeEncoding = .utf8
        if !optVal.isUndefined && !optVal.isNull {
            var rawEnc: String? = nil
            if optVal.isString, let s = vm.readString(optVal) {
                rawEnc = s
            } else if optVal.isObject {
                let eVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("encoding"))
                if !eVal.isUndefined && !eVal.isNull {
                    rawEnc = try vm.toJSString(eVal)
                }
            }
            if let rawEnc {
                if rawEnc.lowercased() == "buffer" {
                    wantsBuffer = true
                } else if let parsed = NodeEncoding.parse(rawEnc) {
                    enc = parsed
                } else {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_UNKNOWN_ENCODING", message: "Unknown encoding: \(rawEnc)", ctorName: "TypeError")
                }
            }
        }
        var buf = [UInt8](repeating: 0, count: 4096)
        var errNo: Int32 = 0
        let len = buf.withUnsafeMutableBytes { raw -> Int in
            Int(ch_fs_readlink(path, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count, &errNo))
        }
        if len == 0 && errNo != 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "readlink", path: path)
        }
        let slice = Array(buf[0..<len])
        if wantsBuffer {
            return try NodeBuffer.makeBuffer(copying: slice, vm: vm)
        }
        let decoded = slice.withUnsafeBufferPointer { NodeHelper.decodeBytes($0, encoding: enc) }
        return try vm.allocString(decoded)
    }

    private nonisolated(unsafe) static let truncateSyncFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let lenIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let path = try resolveFSPath(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        var len: Int64 = 0
        let lenArg = vm.tempRoot(at: lenIdx)
        if !lenArg.isUndefined && !lenArg.isNull {
            let n = try vm.toNumberThrowing(lenArg)
            if !n.isFinite {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_OUT_OF_RANGE", message: "The value of \"len\" is out of range", ctorName: "RangeError")
            }
            len = max(0, Int64(n))
        }
        var errNo: Int32 = 0
        if ch_fs_truncate(path, len, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "truncate", path: path)
        }
        return .undefined
    }

    private static func cpRecursive(
        src: String,
        dest: String,
        recursive: Bool,
        force: Bool,
        errorOnExist: Bool,
        dereference: Bool,
        filterRootIdx: Int?,
        vm: JSVM
    ) throws {
        if let fIdx = filterRootIdx {
            let sVal = try vm.allocString(src)
            let sIdx = vm.pushTempRoot(sVal)
            let dVal = try vm.allocString(dest)
            let dIdx = vm.pushTempRoot(dVal)
            let keep = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [vm.tempRoot(at: sIdx), vm.tempRoot(at: dIdx)])
            vm.popTempRoots(to: sIdx)
            if !vm.isTruthy(keep) { return }
        }

        var st = ChFsStat()
        var errNo: Int32 = 0
        if ch_fs_stat(src, dereference ? 1 : 0, &st, &errNo) == 0 {
            try throwFSError(vm: vm, errnoVal: errNo, syscall: "lstat", path: src)
        }

        let fm = FileManager.default
        var dstSt = ChFsStat()
        var dstErr: Int32 = 0
        let dstExists = ch_fs_stat(dest, 0, &dstSt, &dstErr) != 0

        if st.kind == 2 {
            guard recursive else {
                try NodeHelper.throwNodeError(vm: vm, code: "ERR_FS_EISDIR", message: "Path is a directory: cp returned EISDIR (is a directory) \(src)", syscall: "cp", path: src, errnoVal: 21)
            }
            if dstExists && dstSt.kind != 2 {
                if !force {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_FS_CP_NON_DIR_TO_DIR", message: "Cannot overwrite non-directory \(dest) with directory \(src)", syscall: "cp", path: dest)
                }
                do {
                    try fm.removeItem(atPath: dest)
                } catch {
                    try throwFoundationFSError(vm: vm, error: error, syscall: "cp", path: dest)
                }
            }
            do {
                try fm.createDirectory(atPath: dest, withIntermediateDirectories: true, attributes: nil)
            } catch {
                try throwFoundationFSError(vm: vm, error: error, syscall: "mkdir", path: dest)
            }
            let children: [String]
            do {
                children = try fm.contentsOfDirectory(atPath: src)
            } catch {
                try throwFoundationFSError(vm: vm, error: error, syscall: "scandir", path: src)
            }
            for child in children {
                let childSrc = URL(fileURLWithPath: src).appendingPathComponent(child).path
                let childDest = URL(fileURLWithPath: dest).appendingPathComponent(child).path
                try cpRecursive(
                    src: childSrc,
                    dest: childDest,
                    recursive: recursive,
                    force: force,
                    errorOnExist: errorOnExist,
                    dereference: dereference,
                    filterRootIdx: filterRootIdx,
                    vm: vm
                )
            }
            return
        }

        if dstExists {
            if !force {
                if errorOnExist {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_FS_CP_EEXIST", message: "\(dest) already exists", syscall: "cp", path: dest, errnoVal: 17)
                }
                return
            }
            do {
                try fm.removeItem(atPath: dest)
            } catch {
                try throwFoundationFSError(vm: vm, error: error, syscall: "cp", path: dest)
            }
        }

        if st.kind == 3 && !dereference {
            var buf = [UInt8](repeating: 0, count: 4096)
            var rlErr: Int32 = 0
            let len = buf.withUnsafeMutableBytes { raw -> Int in
                Int(ch_fs_readlink(src, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count, &rlErr))
            }
            if len == 0 && rlErr != 0 {
                try throwFSError(vm: vm, errnoVal: rlErr, syscall: "readlink", path: src)
            }
            let target = String(decoding: buf[0..<len], as: UTF8.self)
            var targetSt = ChFsStat()
            var tErr: Int32 = 0
            let isDir: Int32 = (ch_fs_stat(src, 1, &targetSt, &tErr) != 0 && targetSt.kind == 2) ? 1 : 0
            var slErr: Int32 = 0
            if ch_fs_symlink(target, dest, isDir, &slErr) == 0 {
                try throwFSError(vm: vm, errnoVal: slErr, syscall: "symlink", path: dest)
            }
            return
        }

        let parentDir = URL(fileURLWithPath: dest).deletingLastPathComponent().path
        if !fm.fileExists(atPath: parentDir) {
            do {
                try fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true, attributes: nil)
            } catch {
                try throwFoundationFSError(vm: vm, error: error, syscall: "mkdir", path: parentDir)
            }
        }
        do {
            if dereference {
                let data = try Data(contentsOf: URL(fileURLWithPath: src))
                try data.write(to: URL(fileURLWithPath: dest))
            } else {
                try fm.copyItem(atPath: src, toPath: dest)
            }
        } catch {
            try throwFoundationFSError(vm: vm, error: error, syscall: "cp", path: src)
        }
    }

    private nonisolated(unsafe) static let cpSyncFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let dstIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 3 ? args[2] : .undefined)
        defer { vm.popTempRoots(to: mark) }

        let src = try resolveFSPath(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let dest = try resolveFSPath(args.count >= 2 ? vm.tempRoot(at: dstIdx) : nil, vm: vm)
        let recursive = try readBoolOption(vm.tempRoot(at: optIdx), key: "recursive", defaultVal: false, vm: vm)
        let force = try readBoolOption(vm.tempRoot(at: optIdx), key: "force", defaultVal: true, vm: vm)
        let errorOnExist = try readBoolOption(vm.tempRoot(at: optIdx), key: "errorOnExist", defaultVal: false, vm: vm)
        let dereference = try readBoolOption(vm.tempRoot(at: optIdx), key: "dereference", defaultVal: false, vm: vm)

        var filterIdx: Int? = nil
        if vm.tempRoot(at: optIdx).isObject {
            let fVal = try vm.getPropertyThrowing(vm.tempRoot(at: optIdx), atomId: vm.internAtom("filter"))
            if !fVal.isUndefined && !fVal.isNull {
                guard vm.isCallable(fVal) else {
                    try NodeHelper.throwNodeError(vm: vm, code: "ERR_INVALID_ARG_TYPE", message: "The \"options.filter\" property must be of type function", ctorName: "TypeError")
                }
                filterIdx = vm.pushTempRoot(fVal)
            }
        }

        try cpRecursive(
            src: src,
            dest: dest,
            recursive: recursive,
            force: force,
            errorOnExist: errorOnExist,
            dereference: dereference,
            filterRootIdx: filterIdx,
            vm: vm
        )
        return .undefined
    }

    // MARK: - createReadStream / createWriteStream

    private static let readStreamFactoryKey = "__ch_node_fs_readStreamFactory"
    private static let writeStreamFactoryKey = "__ch_node_fs_writeStreamFactory"

    private static func ensureReadStreamFactory(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(readStreamFactoryKey)
        if vm.isCallable(existing) { return existing }
        let fn = try vm.evaluate("""
        (function makeFSReadStream(Readable, readFileSync, filePath, opts) {
            var o = typeof opts === "string" ? { encoding: opts } : (opts || {});
            var hwm = typeof o.highWaterMark === "number" && o.highWaterMark > 0 ? o.highWaterMark : 65536;
            var start = typeof o.start === "number" && o.start >= 0 ? Math.floor(o.start) : 0;
            var end = typeof o.end === "number" && o.end >= 0 ? Math.floor(o.end) : Infinity;
            var rs = new Readable({ highWaterMark: hwm, encoding: o.encoding || null });
            rs.path = filePath;
            rs.bytesRead = 0;
            var loaded = false;
            var dataBuf = null;
            var offset = 0;
            rs._read = function(size) {
                if (!loaded) {
                    loaded = true;
                    try {
                        var raw = readFileSync(filePath);
                        var sliceStart = Math.min(start, raw.length);
                        var sliceEnd = end === Infinity ? raw.length : Math.min(end + 1, raw.length);
                        dataBuf = sliceEnd > sliceStart ? raw.subarray(sliceStart, sliceEnd) : raw.subarray(0, 0);
                        rs.emit("open", 0);
                        rs.emit("ready");
                    } catch (err) {
                        rs.destroy(err);
                        return;
                    }
                }
                if (!dataBuf || offset >= dataBuf.length) {
                    rs.push(null);
                    return;
                }
                var take = Math.min(size || hwm, dataBuf.length - offset);
                var chunk = dataBuf.subarray(offset, offset + take);
                offset += take;
                rs.bytesRead += take;
                rs.push(chunk);
                if (offset >= dataBuf.length) {
                    rs.push(null);
                }
            };
            return rs;
        })
        """, moduleName: "<node:fs:readStream>")
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: readStreamFactoryKey, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
        return vm.tempRoot(at: mark)
    }

    private static func ensureWriteStreamFactory(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(writeStreamFactoryKey)
        if vm.isCallable(existing) { return existing }
        let fn = try vm.evaluate("""
        (function makeFSWriteStream(Writable, BufferCtor, writeFileSync, appendFileSync, filePath, opts) {
            var o = typeof opts === "string" ? { encoding: opts } : (opts || {});
            var flags = o.flags || "w";
            var isAppend = flags.indexOf("a") >= 0;
            var ws = new Writable({
                highWaterMark: typeof o.highWaterMark === "number" ? o.highWaterMark : 16384,
                defaultEncoding: o.encoding || "utf8"
            });
            ws.path = filePath;
            ws.bytesWritten = 0;
            var opened = false;
            ws._write = function(chunk, encoding, cb) {
                try {
                    var buf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk, encoding || "utf8");
                    if (!opened) {
                        opened = true;
                        if (isAppend) {
                            appendFileSync(filePath, buf);
                        } else {
                            writeFileSync(filePath, buf);
                        }
                        ws.emit("open", 0);
                        ws.emit("ready");
                    } else {
                        appendFileSync(filePath, buf);
                    }
                    ws.bytesWritten += buf.length;
                    cb(null);
                } catch (err) {
                    cb(err);
                }
            };
            ws._final = function(cb) {
                try {
                    if (!opened) {
                        opened = true;
                        if (isAppend) {
                            appendFileSync(filePath, BufferCtor.alloc(0));
                        } else {
                            writeFileSync(filePath, BufferCtor.alloc(0));
                        }
                        ws.emit("open", 0);
                        ws.emit("ready");
                    }
                    cb(null);
                } catch (err) {
                    cb(err);
                }
            };
            return ws;
        })
        """, moduleName: "<node:fs:writeStream>")
        let mark = vm.pushTempRoot(fn)
        defer { vm.popTempRoots(to: mark) }
        try vm.defineBuiltin(.object(vm.globalObject), name: writeStreamFactoryKey, value: vm.tempRoot(at: mark), attrs: .builtinMethod)
        return vm.tempRoot(at: mark)
    }

    private nonisolated(unsafe) static let createReadStreamFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }
        let pathStr = try resolveFSPath(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let streamMod = try NodeStream.ensureStreamModule(on: vm)
        let smIdx = vm.pushTempRoot(streamMod)
        let readableCtor = try vm.getPropertyThrowing(vm.tempRoot(at: smIdx), atomId: vm.internAtom("Readable"))
        let rIdx = vm.pushTempRoot(readableCtor)
        let readFn = try vm.registerNativeFunction(readFileSyncFn, name: "readFileSync", length: 2, snapshotKey: "chamois.node.fs.readFileSync")
        let rfIdx = vm.pushTempRoot(readFn)
        let factory = try ensureReadStreamFactory(on: vm)
        let fIdx = vm.pushTempRoot(factory)
        let pVal = try vm.allocString(pathStr)
        let pIdx = vm.pushTempRoot(pVal)
        return try vm.call(
            vm.tempRoot(at: fIdx),
            thisVal: .undefined,
            args: [vm.tempRoot(at: rIdx), vm.tempRoot(at: rfIdx), vm.tempRoot(at: pIdx), vm.tempRoot(at: optIdx)]
        )
    }

    private nonisolated(unsafe) static let createWriteStreamFn: NativeFunction = { vm, _, args in
        let mark = vm.pushTempRoot(args.count >= 1 ? args[0] : .undefined)
        let optIdx = vm.pushTempRoot(args.count >= 2 ? args[1] : .undefined)
        defer { vm.popTempRoots(to: mark) }
        let pathStr = try resolveFSPath(args.count >= 1 ? vm.tempRoot(at: mark) : nil, vm: vm)
        let streamMod = try NodeStream.ensureStreamModule(on: vm)
        let smIdx = vm.pushTempRoot(streamMod)
        let writableCtor = try vm.getPropertyThrowing(vm.tempRoot(at: smIdx), atomId: vm.internAtom("Writable"))
        let wIdx = vm.pushTempRoot(writableCtor)
        let bufCtor = try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
        let bIdx = vm.pushTempRoot(bufCtor)
        let writeFn = try vm.registerNativeFunction(writeFileSyncFn, name: "writeFileSync", length: 3, snapshotKey: "chamois.node.fs.writeFileSync")
        let wfIdx = vm.pushTempRoot(writeFn)
        let appendFn = try vm.registerNativeFunction(appendFileSyncFn, name: "appendFileSync", length: 3, snapshotKey: "chamois.node.fs.appendFileSync")
        let afIdx = vm.pushTempRoot(appendFn)
        let factory = try ensureWriteStreamFactory(on: vm)
        let fIdx = vm.pushTempRoot(factory)
        let pVal = try vm.allocString(pathStr)
        let pIdx = vm.pushTempRoot(pVal)
        return try vm.call(
            vm.tempRoot(at: fIdx),
            thisVal: .undefined,
            args: [vm.tempRoot(at: wIdx), vm.tempRoot(at: bIdx), vm.tempRoot(at: wfIdx), vm.tempRoot(at: afIdx), vm.tempRoot(at: pIdx), vm.tempRoot(at: optIdx)]
        )
    }
}
