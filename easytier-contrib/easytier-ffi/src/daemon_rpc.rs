use std::{
    ffi::{CString, c_char, c_int},
    sync::Mutex,
};

use easytier::proto::{
    api::{
        config::{ConfigRpc, ConfigRpcClientFactory},
        instance::{
            ConnectorManageRpc, ConnectorManageRpcClientFactory, PeerManageRpc,
            PeerManageRpcClientFactory, StatsRpc, StatsRpcClientFactory,
        },
        logger::{LoggerRpc, LoggerRpcClientFactory},
        manage::{WebClientService, WebClientServiceClientFactory},
    },
    rpc::standalone::{RuntimeRpcClient, runtime_rpc_client},
    rpc_types::controller::BaseController,
};

use crate::{
    config_server::in_config_server_callback,
    error::set_error_msg,
    state::ffi_context,
    strings::c_str_to_string,
};

static DAEMON_CLIENT: once_cell::sync::Lazy<Mutex<Option<(String, RuntimeRpcClient)>>> =
    once_cell::sync::Lazy::new(|| Mutex::new(None));

fn normalize_rpc_url(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("daemon RPC address is empty".to_owned());
    }
    if trimmed.contains("://") {
        Ok(trimmed.to_owned())
    } else {
        Ok(format!("tcp://{trimmed}"))
    }
}

/// Call a management/instance RPC on an external `easytier-core --rpc-portal`
/// daemon (`tcp://127.0.0.1:15888`).
pub(crate) unsafe fn daemon_call_rpc(
    addr_url: *const c_char,
    service_name: *const c_char,
    method_name: *const c_char,
    payload_json: *const c_char,
    out_response_json: *mut *const c_char,
) -> c_int {
    if out_response_json.is_null() {
        set_error_msg("out_response_json is null");
        return -1;
    }
    unsafe {
        *out_response_json = std::ptr::null();
    }
    if in_config_server_callback() {
        set_error_msg("cannot call daemon RPC from config server callback");
        return -1;
    }

    let addr_raw = match unsafe { c_str_to_string(addr_url, "addr_url") } {
        Ok(v) => v,
        Err(e) => {
            set_error_msg(&e);
            return -1;
        }
    };
    let addr = match normalize_rpc_url(&addr_raw) {
        Ok(v) => v,
        Err(e) => {
            set_error_msg(&e);
            return -1;
        }
    };
    let parsed_url = match addr.parse() {
        Ok(u) => u,
        Err(e) => {
            set_error_msg(&format!("invalid daemon RPC URL '{addr}': {e}"));
            return -1;
        }
    };
    let service = match unsafe { c_str_to_string(service_name, "service_name") } {
        Ok(v) => v,
        Err(e) => {
            set_error_msg(&e);
            return -1;
        }
    };
    let method = match unsafe { c_str_to_string(method_name, "method_name") } {
        Ok(v) => v,
        Err(e) => {
            set_error_msg(&e);
            return -1;
        }
    };
    let payload_raw = match unsafe { c_str_to_string(payload_json, "payload_json") } {
        Ok(v) => v,
        Err(e) => {
            set_error_msg(&e);
            return -1;
        }
    };
    let payload = match serde_json::from_str::<serde_json::Value>(&payload_raw) {
        Ok(v) => v,
        Err(e) => {
            set_error_msg(&format!("invalid payload_json: {e}"));
            return -1;
        }
    };

    let result = ffi_context().runtime.block_on(async move {
        let mut guard = DAEMON_CLIENT.lock().map_err(|e| format!("lock poisoned: {e}"))?;
        let need_new = match guard.as_ref() {
            Some((cached_addr, _)) => cached_addr != &addr,
            None => true,
        };
        if need_new {
            *guard = Some((addr.clone(), runtime_rpc_client(parsed_url)));
        }
        let client = &mut guard.as_mut().unwrap().1;
        let ctrl = BaseController::default();

        let resp = match service.as_str() {
            "api.manage.WebClientService" => {
                let svc = client
                    .scoped_client::<WebClientServiceClientFactory<BaseController>>(String::new())
                    .await
                    .map_err(|e| format!("connect daemon failed: {e}"))?;
                svc.json_call_method(ctrl, &method, payload)
                    .await
                    .map_err(|e| format!("daemon RPC error: {e}"))
            }
            "api.instance.PeerManageRpcService" => {
                let svc = client
                    .scoped_client::<PeerManageRpcClientFactory<BaseController>>(String::new())
                    .await
                    .map_err(|e| format!("connect daemon failed: {e}"))?;
                svc.json_call_method(ctrl, &method, payload)
                    .await
                    .map_err(|e| format!("daemon RPC error: {e}"))
            }
            "api.instance.StatsRpcService" => {
                let svc = client
                    .scoped_client::<StatsRpcClientFactory<BaseController>>(String::new())
                    .await
                    .map_err(|e| format!("connect daemon failed: {e}"))?;
                svc.json_call_method(ctrl, &method, payload)
                    .await
                    .map_err(|e| format!("daemon RPC error: {e}"))
            }
            "api.instance.ConnectorManageRpcService" => {
                let svc = client
                    .scoped_client::<ConnectorManageRpcClientFactory<BaseController>>(String::new())
                    .await
                    .map_err(|e| format!("connect daemon failed: {e}"))?;
                svc.json_call_method(ctrl, &method, payload)
                    .await
                    .map_err(|e| format!("daemon RPC error: {e}"))
            }
            "api.config.ConfigRpcService" => {
                let svc = client
                    .scoped_client::<ConfigRpcClientFactory<BaseController>>(String::new())
                    .await
                    .map_err(|e| format!("connect daemon failed: {e}"))?;
                svc.json_call_method(ctrl, &method, payload)
                    .await
                    .map_err(|e| format!("daemon RPC error: {e}"))
            }
            "api.logger.LoggerRpcService" => {
                let svc = client
                    .scoped_client::<LoggerRpcClientFactory<BaseController>>(String::new())
                    .await
                    .map_err(|e| format!("connect daemon failed: {e}"))?;
                svc.json_call_method(ctrl, &method, payload)
                    .await
                    .map_err(|e| format!("daemon RPC error: {e}"))
            }
            _ => Err(format!("unsupported daemon RPC service: {service}")),
        };
        if resp.is_err() {
            // Drop cached client so the next poll establishes a fresh socket.
            *guard = None;
        }
        resp
    });

    let value = match result {
        Ok(v) => v,
        Err(err) => {
            set_error_msg(&err);
            return -1;
        }
    };
    let text = match serde_json::to_string(&value) {
        Ok(s) => s,
        Err(e) => {
            set_error_msg(&format!("serialize daemon response failed: {e}"));
            return -1;
        }
    };
    let c_text = match CString::new(text) {
        Ok(c) => c,
        Err(e) => {
            set_error_msg(&format!("encode daemon response failed: {e}"));
            return -1;
        }
    };
    unsafe {
        *out_response_json = c_text.into_raw();
    }
    0
}
