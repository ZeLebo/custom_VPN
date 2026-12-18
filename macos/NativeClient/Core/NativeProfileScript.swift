import Foundation
import JavaScriptCore

public enum NativeProfileScript {
    public static let maximumSourceBytes = 256 * 1024
    public static let maximumConfigurationBytes = 8 * 1024 * 1024

    public enum Failure: String, LocalizedError, Sendable {
        case requiresBackgroundThread
        case sourceTooLarge
        case configurationTooLarge
        case invalidConfiguration
        case contextUnavailable
        case scriptFailed
        case missingMain
        case invalidResult
        case resultTooLarge

        public var errorDescription: String? {
            switch self {
            case .requiresBackgroundThread: return "Profile scripts require a background worker."
            case .sourceTooLarge: return "Profile script exceeds the source size limit."
            case .configurationTooLarge: return "Profile configuration exceeds the input size limit."
            case .invalidConfiguration: return "Profile configuration must be a UTF-8 JSON object."
            case .contextUnavailable: return "Could not initialize the profile script context."
            case .scriptFailed: return "Profile script evaluation failed."
            case .missingMain: return "Profile script must define main(config)."
            case .invalidResult: return "Profile script must return a JSON object or no value."
            case .resultTooLarge: return "Profile script result exceeds the output size limit."
            }
        }
    }

    /// Worker entry point for one request in a disposable, unprivileged process.
    /// The launcher must enforce a killable wall-clock deadline and resource limits
    /// for the entire worker lifetime, including result serialization.
    /// An absent return value preserves the normalized input.
    public static func evaluateInIsolatedWorker(source: String, configuration: Data) throws -> Data {
        guard !Thread.isMainThread else { throw Failure.requiresBackgroundThread }
        guard source.utf8.count <= maximumSourceBytes else { throw Failure.sourceTooLarge }
        guard configuration.count <= maximumConfigurationBytes else { throw Failure.configurationTooLarge }
        guard !configuration.contains(0), String(data: configuration, encoding: .utf8) != nil,
              var profile = try? JSONSerialization.jsonObject(with: configuration) as? [String: Any] else {
            throw Failure.invalidConfiguration
        }
        // The legacy script sees `rules` and an initialized provider map.
        if let coreRules = profile.removeValue(forKey: "rule"), profile["rules"] == nil {
            profile["rules"] = coreRules
        }
        if profile["proxy-providers"] == nil || profile["proxy-providers"] is NSNull {
            profile["proxy-providers"] = [String: Any]()
        }
        let input = try JSONSerialization.data(withJSONObject: profile)
        guard input.count <= maximumConfigurationBytes else { throw Failure.configurationTooLarge }

        guard let context = JSGlobalContextCreate(nil) else { throw Failure.contextUnavailable }
        defer { JSGlobalContextRelease(context) }

        // Capture intrinsics before user code so ordinary arrays and promises
        // cannot be mistaken for config objects after globals are reassigned.
        let isRecord = try evaluate("""
        ((getPrototypeOf, isArray, objectPrototype) => value => {
            if (value === null || typeof value !== "object" || isArray(value)) return false;
            const prototype = getPrototypeOf(value);
            return prototype === objectPrototype || prototype === null;
        })(Object.getPrototypeOf, Array.isArray, Object.prototype)
        """, in: context)
        JSValueProtect(context, isRecord)
        defer { JSValueUnprotect(context, isRecord) }

        _ = try evaluate(source, in: context)
        let main = try evaluate("typeof main === 'function' ? main : undefined", in: context)
        guard JSValueIsObject(context, main), JSObjectIsFunction(context, main) else {
            throw Failure.missingMain
        }
        JSValueProtect(context, main)
        defer { JSValueUnprotect(context, main) }

        // A direct C API call would supply the global object as `this` even in strict mode.
        let invoke = try evaluate("(entry, config) => entry(config)", in: context)
        JSValueProtect(context, invoke)
        defer { JSValueUnprotect(context, invoke) }

        // Parse data as JSON instead of evaluating it as a JavaScript expression.
        let inputString = makeJSString(String(decoding: input, as: UTF8.self))
        defer { JSStringRelease(inputString) }
        guard let argument = JSValueMakeFromJSONString(context, inputString) else {
            throw Failure.invalidConfiguration
        }
        let result = try call(invoke, with: [main, argument], in: context)
        if JSValueIsNull(context, result) || JSValueIsUndefined(context, result) {
            return input
        }
        JSValueProtect(context, result)
        defer { JSValueUnprotect(context, result) }

        let valid = try call(isRecord, with: [result], in: context)
        guard JSValueToBoolean(context, valid) else { throw Failure.invalidResult }
        return try serialize(result, in: context)
    }

    private static func makeJSString(_ source: String) -> JSStringRef {
        Array(source.utf16).withUnsafeBufferPointer {
            JSStringCreateWithCharacters($0.baseAddress, $0.count)
        }
    }

    private static func evaluate(_ source: String, in context: JSContextRef) throws -> JSValueRef {
        let script = makeJSString(source)
        defer { JSStringRelease(script) }
        var exception: JSValueRef?
        guard let value = JSEvaluateScript(context, script, nil, nil, 1, &exception), exception == nil else {
            throw Failure.scriptFailed
        }
        return value
    }

    private static func call(
        _ function: JSObjectRef, with arguments: [JSValueRef?], in context: JSContextRef
    ) throws -> JSValueRef {
        var exception: JSValueRef?
        guard let result = JSObjectCallAsFunction(context, function, nil, arguments.count, arguments, &exception),
              exception == nil else {
            throw Failure.scriptFailed
        }
        return result
    }

    private static func serialize(_ value: JSValueRef, in context: JSContextRef) throws -> Data {
        var exception: JSValueRef?
        guard let json = JSValueCreateJSONString(context, value, 0, &exception) else {
            throw Failure.invalidResult
        }
        defer { JSStringRelease(json) }
        guard exception == nil else { throw Failure.invalidResult }
        let utf16Count = JSStringGetLength(json)
        guard utf16Count <= maximumConfigurationBytes else { throw Failure.resultTooLarge }
        let units = UnsafeBufferPointer(start: JSStringGetCharactersPtr(json), count: utf16Count)
        let string = String(decoding: units, as: UTF16.self)
        guard string.utf8.count <= maximumConfigurationBytes else { throw Failure.resultTooLarge }
        let data = Data(string.utf8)
        // A custom toJSON can replace an object with a different value.
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw Failure.invalidResult
        }
        return data
    }
}
