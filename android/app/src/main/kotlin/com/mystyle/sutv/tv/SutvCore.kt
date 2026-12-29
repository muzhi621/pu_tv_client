package com.mystyle.sutv.tv

import org.json.JSONObject

/**
 * JNI facade for the Rust core (`sutv_bridge --features jni`).
 *
 * `libsutv_bridge.so` is built by `sutv-rust/scripts/build_android.sh` and
 * packaged under `android/app/src/main/jniLibs/<abi>/`. Buffer ownership stays
 * entirely in Rust: Kotlin only passes UTF-8 strings and receives a JSON string.
 */
object SutvCore {
    private val loaded: Boolean = runCatching {
        System.loadLibrary("sutv_bridge")
        true
    }.getOrDefault(false)

    /** Exposed to the diagnostic bundle so a missing/ABI-mismatched so is visible. */
    val isLoaded: Boolean get() = loaded

    private external fun nativeCall(op: String, inputJson: String): String?

    fun call(op: String, inputJson: String = "{}"): Result<JSONObject> =
        runCatching {
            check(loaded) { "libsutv_bridge.so is not available" }
            val raw = nativeCall(op, inputJson)
                ?: error("SutvCore nativeCall returned null")
            val envelope = JSONObject(raw)
            val code = envelope.getInt("code")
            val data = envelope.getJSONObject("data")
            if (code != 0) error("SutvCore $op failed ($code): $data")
            data
        }
}
