//! Optional JNI entry point for Android TV (`--features jni`).
//!
//! Forwards `SutvCore.nativeCall(op, inputJson)` to the stable C ABI and wraps
//! the response as `{"code": <i32>, "data": <json>}`. The Kotlin side never
//! handles raw pointers, so buffer ownership stays entirely inside Rust.

use std::ffi::CString;

use jni::JNIEnv;
use jni::objects::{JClass, JString};
use jni::sys::jstring;

use crate::{SUTV_ERR_INPUT, SutvBuffer, sutv_call, sutv_string_free};

/// JNI symbol for `com.mystyle.sutv.tv.SutvCore.nativeCall`.
///
/// Returns `null` only when the JVM strings or UTF-8 conversion fail; normal
/// contract/input errors are encoded in the returned JSON `code` field.
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mystyle_sutv_tv_SutvCore_nativeCall(
    mut env: JNIEnv<'_>,
    _class: JClass<'_>,
    op: JString<'_>,
    input_json: JString<'_>,
) -> jstring {
    let op_str = match env.get_string(&op) {
        Ok(s) => String::from(s),
        Err(_) => return std::ptr::null_mut(),
    };
    let input_str = match env.get_string(&input_json) {
        Ok(s) => String::from(s),
        Err(_) => return std::ptr::null_mut(),
    };
    let (Ok(c_op), Ok(c_input)) = (CString::new(op_str), CString::new(input_str)) else {
        return encode_result(SUTV_ERR_INPUT, serde_json::Value::Null, &mut env);
    };

    let mut buf = SutvBuffer::empty();
    // SAFETY: NUL-terminated CStrings live through the call; `buf` is a valid slot.
    let code = unsafe { sutv_call(c_op.as_ptr(), c_input.as_ptr(), &mut buf) };
    let data = if buf.ptr.is_null() {
        serde_json::Value::Null
    } else {
        // SAFETY: `buf` came from `sutv_call` and is freed right after decoding.
        unsafe {
            let bytes = std::slice::from_raw_parts(buf.ptr, buf.len);
            let parsed = std::str::from_utf8(bytes)
                .ok()
                .and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
                .unwrap_or(serde_json::Value::Null);
            sutv_string_free(buf);
            parsed
        }
    };
    encode_result(code, data, &mut env)
}

fn encode_result(code: i32, data: serde_json::Value, env: &mut JNIEnv<'_>) -> jstring {
    let payload = serde_json::json!({ "code": code, "data": data }).to_string();
    match env.new_string(payload) {
        Ok(s) => s.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}
