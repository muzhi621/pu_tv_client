package com.mystyle.sutv.tv

import org.json.JSONObject

/**
 * JNI facade for the Rust core (`sutv_bridge --features jni`).
 *
 * Copy into `pure_live_tv_client/android/app/src/main/java/com/mystyle/sutv/tv/`
 * when enabling Rust core integration. `libsutv_bridge.so` is loaded by the
 * existing Flutter/Android initialization path; no UI or route changes needed.
 */
object SutvCore {
    init {
        System.loadLibrary("sutv_bridge")
    }

    private external fun nativeCall(op: String, inputJson: String): String?

    fun call(op: String, inputJson: String = "{}"): Result<JSONObject> =
        runCatching {
            val raw = nativeCall(op, inputJson)
                ?: error("SutvCore nativeCall returned null")
            val envelope = JSONObject(raw)
            val code = envelope.getInt("code")
            val data = envelope.getJSONObject("data")
            if (code != 0) error("SutvCore $op failed ($code): $data")
            data
        }
}
