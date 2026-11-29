use std::{
    ffi::{CStr, c_char, c_void},
    ptr,
    sync::{Arc, Mutex},
};

use easytier_ffi::{
    clear_instance_event_callback, free_string, get_version, set_instance_event_callback,
};
use jni::JNIEnv;
use jni::objects::{JClass, JObject};
use jni::sys::{jint, jstring};
use once_cell::sync::Lazy;

use crate::{callback, error};

static INSTANCE_EVENT_CALLBACK: Lazy<Mutex<Option<Arc<callback::JniConfigServerCallback>>>> =
    Lazy::new(|| Mutex::new(None));

pub(crate) fn get_version_jni(env: JNIEnv, _class: JClass) -> jstring {
    unsafe {
        let mut version_ptr: *const c_char = ptr::null();
        get_version(&mut version_ptr);
        if version_ptr.is_null() {
            return ptr::null_mut();
        }
        let version = CStr::from_ptr(version_ptr).to_string_lossy().into_owned();
        free_string(version_ptr);
        match env.new_string(&version) {
            Ok(jstr) => jstr.into_raw(),
            Err(_) => ptr::null_mut(),
        }
    }
}

pub(crate) fn set_instance_event_callback_jni(
    mut env: JNIEnv,
    _class: JClass,
    callback_obj: JObject,
) -> jint {
    if callback_obj.is_null() {
        return clear_instance_event_callback_jni(env, _class);
    }

    let next = match callback::new_callback(&mut env, &callback_obj) {
        Ok(cb) => cb,
        Err(err) => {
            error::throw_exception(&mut env, &err);
            return -1;
        }
    };

    match INSTANCE_EVENT_CALLBACK.lock() {
        Ok(mut guard) => {
            *guard = Some(next);
        }
        Err(err) => {
            error::throw_exception(&mut env, &format!("Failed to lock event callback: {err}"));
            return -1;
        }
    }

    let rc = unsafe { set_instance_event_callback(Some(instance_event_trampoline), ptr::null_mut()) };
    if rc != 0
        && let Some(err) = error::get_last_error()
    {
        error::throw_exception(&mut env, &err);
    }
    rc
}

pub(crate) fn clear_instance_event_callback_jni(mut env: JNIEnv, _class: JClass) -> jint {
    let rc = clear_instance_event_callback();
    if let Ok(mut guard) = INSTANCE_EVENT_CALLBACK.lock() {
        *guard = None;
    }
    if rc != 0
        && let Some(err) = error::get_last_error()
    {
        error::throw_exception(&mut env, &err);
    }
    rc
}

unsafe extern "C" fn instance_event_trampoline(event_json: *const c_char, _user_data: *mut c_void) {
    if event_json.is_null() {
        return;
    }
    // `set_instance_event_callback` transfers ownership of `event_json` to the
    // callback; copy and free immediately regardless of listener state.
    let copied = unsafe { CStr::from_ptr(event_json) }
        .to_string_lossy()
        .into_owned();
    free_string(event_json);

    let target = INSTANCE_EVENT_CALLBACK
        .lock()
        .ok()
        .and_then(|guard| guard.clone());
    if let Some(cb) = target
        && let Err(err) = cb.on_event_str(&copied)
    {
        error::set_callback_error(err);
    }
}
