package com.mystyle.sutv.tv

import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * MethodChannel facade for the Rust core.
 *
 * The Rust workspace currently provides pure contract/IPTV/VOD/settings
 * functions; no existing UI, route or remote-control flow depends on this
 * channel. If the native library is unavailable the channel returns an error
 * instead of affecting the Flutter app.
 */
internal class SutvCoreChannel(binaryMessenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    companion object {
        private const val CHANNEL = "pure_live/rust_core"
        private const val MAX_OP_LENGTH = 64
        private const val MAX_INPUT_BYTES = 1024 * 1024
    }

    private val channel = MethodChannel(binaryMessenger, CHANNEL)

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "status") {
            result.success(
                mapOf(
                    "loaded" to SutvCore.isLoaded,
                    "flavor" to BuildConfig.FLAVOR,
                    "applicationId" to BuildConfig.APPLICATION_ID,
                    "supportedAbis" to Build.SUPPORTED_ABIS.toList(),
                )
            )
            return
        }
        if (call.method != "call") {
            result.notImplemented()
            return
        }
        val op = call.argument<String>("op")
        val inputJson = call.argument<String>("inputJson") ?: "{}"
        if (op.isNullOrEmpty() || op.length > MAX_OP_LENGTH ||
            inputJson.toByteArray(Charsets.UTF_8).size > MAX_INPUT_BYTES
        ) {
            result.error("rust_core_bad_input", "invalid op or input size", null)
            return
        }
        try {
            result.success(SutvCore.call(op, inputJson).getOrThrow().toString())
        } catch (error: Throwable) {
            result.error("rust_core_failed", error.message ?: error.javaClass.simpleName, null)
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }
}
