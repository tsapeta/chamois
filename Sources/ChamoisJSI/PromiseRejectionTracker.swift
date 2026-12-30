import CChamoisABI
import ChamoisCompile
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// The function `enablePromiseRejectionTracker(options)`, which React Native calls in development builds.
/// It has the options of the same function in Hermes:
///
/// - `onReject(promise, reason)` and `onHandle(promise)`: the function calls them at once.
/// - `onUnhandled(id, reason, promise)` and `onHandled(id, reason, promise)`: a rejection is reported when it
///   has no handler after 2 seconds (100 ms for the errors that are usually mistakes of the program). Without
///   `allRejections`, only the error classes in `whitelist` are reported. Without `onUnhandled`, the console
///   shows the reports.
// @ref LLP 0008#promises-in-react-native -- the options come from Hermes and from the npm package `promise`
private let trackerSource = #"""
    (function (setHooks) {
      "use strict";
      // Script code can change these functions later.
      var apply = Reflect.apply, get = WeakMap.prototype.get, set = WeakMap.prototype.set, remove = WeakMap.prototype.delete;
      var mistakes = [ReferenceError, TypeError, RangeError];
      // The rejections without a handler, by promise. All trackers share the table, so that a handler also
      // stops the timer of an earlier tracker.
      var rejections = new WeakMap();

      function isInstance(reason, types) {
        return types.some(function (type) { return reason instanceof type; });
      }

      return function enablePromiseRejectionTracker(options) {
        options = options || {};
        var onReject = options.onReject, onHandle = options.onHandle;
        var isSynchronous = typeof onReject === "function" && typeof onHandle === "function";
        var tracker = {}, nextId = 0;

        function report(promise, reason, rejection) {
          rejection.timer = null;
          if (!options.allRejections && !isInstance(reason, options.whitelist || mistakes)) return;
          rejection.id = nextId++;
          if (options.onUnhandled) {
            options.onUnhandled(rejection.id, reason, promise);
          } else {
            console.warn("Possible unhandled promise rejection (id: " + rejection.id + "):\n" + String((reason && reason.stack) || reason));
          }
        }

        setHooks(
          function (promise, reason) {
            // `timer` is undefined until setTimeout returns, and null after the report.
            var rejection = { tracker: tracker, id: null, timer: undefined, reason: reason };
            apply(set, rejections, [promise, rejection]);
            if (isSynchronous) {
              onReject(promise, reason);
              return;
            }
            var timer = setTimeout(function () { report(promise, reason, rejection); }, isInstance(reason, mistakes) ? 100 : 2000);
            if (rejection.timer === undefined) rejection.timer = timer;
          },
          function (promise) {
            var rejection = apply(get, rejections, [promise]);
            if (!rejection) return;
            apply(remove, rejections, [promise]);
            if (rejection.timer != null) clearTimeout(rejection.timer);
            // Each tracker has its own ids.
            if (rejection.tracker !== tracker) return;
            if (isSynchronous) {
              onHandle(promise);
            } else if (rejection.id !== null) {
              if (options.onHandled) {
                options.onHandled(rejection.id, rejection.reason, promise);
              } else if (!options.onUnhandled) {
                console.warn("Promise rejection handled (id: " + rejection.id + ")");
              }
            }
          }
        );
      };
    })
    """#

/// JS thread. Makes a new `enablePromiseRejectionTracker` function. The first call of the function compiles
/// the tracker, so an app that never calls it does not pay for it.
@_cdecl("chamois_jsi_make_promise_rejection_tracker")
public func chamoisJsiMakePromiseRejectionTracker(_ swiftVm: UnsafeMutableRawPointer?, _ outFn: UnsafeMutablePointer<UInt64>?) -> Int32 {
    guard let swiftVm else { return CH_DISPATCH_THROW }
    let vm = Unmanaged<JSVM>.fromOpaque(swiftVm).takeUnretainedValue()
    let tracker = PromiseRejectionTracker()
    do {
        outFn?.pointee = try vm.registerNativeFunction({ vm, _, args in
            let options = vm.pinRoot(args.first ?? .undefined)
            defer { vm.unpinRoot(options) }
            let enable = try tracker.enableFunction(vm)
            return try vm.call(enable, args: [vm.getRoot(options)])
        }, name: "enablePromiseRejectionTracker", length: 1).raw
        return CH_DISPATCH_OK
    } catch {
        return CH_DISPATCH_THROW
    }
}

/// The compiled tracker of one `enablePromiseRejectionTracker` function.
private final class PromiseRejectionTracker {
    private var enable: HostRoot?

    func enableFunction(_ vm: JSVM) throws -> JSValue {
        if let enable { return vm.getRoot(enable) }
        let setHooks = vm.pinRoot(try vm.registerNativeFunction({ vm, _, args in
            guard args.count == 2 else { return .undefined }
            try vm.setPromiseRejectionHooks(onReject: args[0], onHandle: args[1])
            return .undefined
        }, name: "", length: 2))
        defer { vm.unpinRoot(setHooks) }
        // Without debugger markers, so that the steps of a debugger do not stop here.
        let module = try JSCompiler.compile(trackerSource, moduleName: "chamois:promise-rejections")
        let make = try vm.run(try vm.loadModule(module))
        let root = vm.pinRoot(try vm.call(make, args: [vm.getRoot(setHooks)]))
        enable = root
        return vm.getRoot(root)
    }
}
