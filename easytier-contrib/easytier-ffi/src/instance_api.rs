use std::ffi::{CString, c_char, c_int};

use easytier::{
    common::config::{ConfigFileControl, ConfigLoader as _, TomlConfigLoader},
    proto::acl::{Action as AclAction, ChainType as AclChainType, Protocol as AclProtocol},
};

use crate::{
    config_server::{in_config_server_callback, wait_for_config_server_delivery},
    error::set_error_msg,
    state::{ffi_context, resolve_instance_id_by_name},
    types::KeyValuePair,
};

/// # Safety
/// Set the tun fd
pub(crate) unsafe fn set_tun_fd(inst_name: *const c_char, fd: c_int) -> c_int {
    let inst_name = unsafe {
        assert!(!inst_name.is_null());
        std::ffi::CStr::from_ptr(inst_name)
            .to_string_lossy()
            .into_owned()
    };
    let inst_id = match resolve_instance_id_by_name(&inst_name) {
        Ok(Some(instance_id)) => instance_id,
        Ok(None) => {
            set_error_msg("instance not found");
            return -1;
        }
        Err(error) => {
            set_error_msg(&error.to_string());
            return -1;
        }
    };

    match ffi_context().manager.attach_tun_fd(inst_id, fd) {
        Ok(_) => 0,
        Err(_) => -1,
    }
}

/// # Safety
/// Parse the config
pub(crate) unsafe fn parse_config(cfg_str: *const std::ffi::c_char) -> std::ffi::c_int {
    let cfg_str = unsafe {
        assert!(!cfg_str.is_null());
        std::ffi::CStr::from_ptr(cfg_str)
            .to_string_lossy()
            .into_owned()
    };

    if let Err(e) = TomlConfigLoader::new_from_str(&cfg_str) {
        set_error_msg(&format!("failed to parse config: {:?}", e));
        return -1;
    }

    0
}

/// # Safety
/// Parse a TOML config via the authoritative core `TomlConfigLoader` and
/// write `{ "instanceId": ..., "config": ... }` JSON into `out_json`.
pub(crate) unsafe fn parse_config_to_json(
    cfg_str: *const c_char,
    out_json: *mut *const c_char,
) -> c_int {
    if out_json.is_null() {
        set_error_msg("out_json is null");
        return -1;
    }
    unsafe {
        *out_json = std::ptr::null();
    }
    if cfg_str.is_null() {
        set_error_msg("cfg_str is null");
        return -1;
    }

    let raw = unsafe { std::ffi::CStr::from_ptr(cfg_str) }
        .to_string_lossy()
        .into_owned();
    let cfg = match TomlConfigLoader::new_from_str(&raw) {
        Ok(cfg) => cfg,
        Err(e) => {
            set_error_msg(&format!("failed to parse config: {}", e));
            return -1;
        }
    };

    let flags = cfg.get_flags();
    let identity = cfg.get_network_identity();
    let ipv4 = cfg.get_ipv4();
    let (virtual_ipv4, network_length) = match ipv4 {
        Some(inet) => (inet.address().to_string(), inet.network_length() as u32),
        None => (String::new(), 24),
    };

    let peer_urls: Vec<String> = cfg.get_peers().into_iter().map(|p| p.uri.to_string()).collect();
    let listener_urls: Vec<String> = cfg
        .get_listeners()
        .unwrap_or_default()
        .into_iter()
        .map(|u| u.to_string())
        .collect();
    let exit_nodes: Vec<String> = cfg.get_exit_nodes().into_iter().map(|ip| ip.to_string()).collect();
    let manual_routes: Vec<String> = cfg
        .get_routes()
        .unwrap_or_default()
        .into_iter()
        .map(|r| r.to_string())
        .collect();
    let socks5_proxy = cfg
        .get_socks5_portal()
        .map(|u| u.to_string())
        .unwrap_or_default();
    let mapped_listeners: Vec<String> = cfg
        .get_mapped_listeners()
        .into_iter()
        .map(|u| u.to_string())
        .collect();
    let stun_servers = cfg.get_stun_servers().unwrap_or_default();
    let proxy_cidrs: Vec<String> = cfg
        .get_proxy_cidrs()
        .into_iter()
        .map(|c| match c.mapped_cidr {
            Some(mapped) => format!("{}->{}", c.cidr, mapped),
            None => c.cidr.to_string(),
        })
        .collect();
    let port_forwards: Vec<serde_json::Value> = cfg
        .get_port_forwards()
        .into_iter()
        .map(|f| {
            serde_json::json!({
                "proto": f.proto,
                "local": f.bind_addr.to_string(),
                "remote": f.dst_addr.to_string(),
            })
        })
        .collect();

    let mut acl_rules = Vec::<serde_json::Value>::new();
    if let Some(acl) = cfg.get_acl()
        && let Some(acl_v1) = acl.acl_v1
    {
        for chain in acl_v1.chains {
            let chain_name = match AclChainType::try_from(chain.chain_type) {
                Ok(AclChainType::Outbound) => "outbound",
                Ok(AclChainType::Forward) => "forward",
                _ => "inbound",
            };
            for rule in chain.rules {
                let action = match AclAction::try_from(rule.action) {
                    Ok(AclAction::Drop) => "deny",
                    _ => "allow",
                };
                let protocol = match AclProtocol::try_from(rule.protocol) {
                    Ok(AclProtocol::Tcp) => "tcp",
                    Ok(AclProtocol::Udp) => "udp",
                    Ok(AclProtocol::Icmp) => "icmp",
                    Ok(AclProtocol::IcmPv6) => "icmpv6",
                    _ => "any",
                };
                let src = rule
                    .source_ips
                    .first()
                    .cloned()
                    .unwrap_or_else(|| "0.0.0.0/0".to_owned());
                let dst = rule
                    .destination_ips
                    .first()
                    .cloned()
                    .unwrap_or_else(|| "0.0.0.0/0".to_owned());
                acl_rules.push(serde_json::json!({
                    "action": action,
                    "protocol": protocol,
                    "chain": chain_name,
                    "source": src,
                    "destination": dst,
                    "ports": rule.ports.join(","),
                    "comment": if rule.description.is_empty() { rule.name } else { rule.description },
                }));
            }
        }
    }

    let instance_id = cfg.get_id().to_string();
    let json = serde_json::json!({
        "instanceId": instance_id,
        "config": {
            "instanceName": cfg.get_inst_name(),
            "hostname": cfg.get_hostname(),
            "networkName": identity.network_name,
            "networkSecret": identity.network_secret.unwrap_or_default(),
            "dhcp": cfg.get_dhcp(),
            "virtualIpv4": virtual_ipv4,
            "networkLength": network_length,
            "peerUrls": peer_urls,
            "listenerUrls": listener_urls,
            "disableEncryption": !flags.enable_encryption,
            "disableIpv6": !flags.enable_ipv6,
            "mtu": flags.mtu,
            "latencyFirst": flags.latency_first,
            "multiThread": flags.multi_thread,
            "devName": flags.dev_name,
            "useSmoltcp": flags.use_smoltcp,
            "bindDevice": flags.bind_device,
            "noTun": flags.no_tun,
            "enablePrivateMode": flags.private_mode,
            "enableMagicDns": flags.accept_dns,
            "disableP2p": flags.disable_p2p,
            "p2pOnly": flags.p2p_only,
            "relayAllPeerRpc": flags.relay_all_peer_rpc,
            "enableExitNode": flags.enable_exit_node,
            "exitNodes": exit_nodes,
            "manualRoutes": manual_routes,
            "socks5Proxy": socks5_proxy,
            "mappedListeners": mapped_listeners,
            "stunServers": stun_servers,
            "encryptionAlgorithm": flags.encryption_algorithm,
            "enableKcpProxy": flags.enable_kcp_proxy,
            "enableQuicProxy": flags.enable_quic_proxy,
            "proxyCidrs": proxy_cidrs,
            "portForwards": port_forwards,
            "aclRules": acl_rules,
        }
    })
    .to_string();

    let c_json = match CString::new(json) {
        Ok(value) => value,
        Err(err) => {
            set_error_msg(&format!("failed to encode config JSON: {}", err));
            return -1;
        }
    };
    unsafe {
        *out_json = c_json.into_raw();
    }
    0
}

/// # Safety
/// Run the network instance
pub(crate) unsafe fn run_network_instance(cfg_str: *const std::ffi::c_char) -> std::ffi::c_int {
    if in_config_server_callback() {
        set_error_msg("cannot run network instance from config server callback");
        return -1;
    }

    let cfg_str = unsafe {
        assert!(!cfg_str.is_null());
        std::ffi::CStr::from_ptr(cfg_str)
            .to_string_lossy()
            .into_owned()
    };
    let cfg = match TomlConfigLoader::new_from_str(&cfg_str) {
        Ok(cfg) => cfg,
        Err(e) => {
            set_error_msg(&format!("failed to parse config: {}", e));
            return -1;
        }
    };

    wait_for_config_server_delivery();
    let instance_id = match ffi_context().runtime.block_on(
        ffi_context()
            .process_management
            .run_owned_network_instance(cfg, ConfigFileControl::STATIC_CONFIG),
    ) {
        Ok(instance_id) => instance_id,
        Err(e) => {
            set_error_msg(&format!("failed to start instance: {}", e));
            return -1;
        }
    };

    // Start pushing runtime events for the new instance if a callback is set.
    crate::event_callback::subscribe_instance_events(instance_id);

    0
}

unsafe fn parse_instance_names(
    inst_names: *const *const c_char,
    length: usize,
) -> Option<Vec<String>> {
    if length == 0 {
        return Some(Vec::new());
    }
    if inst_names.is_null() {
        set_error_msg("inst_names is null");
        return None;
    }

    let names = unsafe { std::slice::from_raw_parts(inst_names, length) };
    let mut parsed = Vec::with_capacity(length);
    for (index, &name) in names.iter().enumerate() {
        if name.is_null() {
            set_error_msg(&format!("inst_names[{}] is null", index));
            return None;
        }
        parsed.push(
            unsafe { std::ffi::CStr::from_ptr(name) }
                .to_string_lossy()
                .into_owned(),
        );
    }
    Some(parsed)
}

/// # Safety
/// Retain the network instance
pub(crate) unsafe fn retain_network_instance(
    inst_names: *const *const std::ffi::c_char,
    length: usize,
) -> std::ffi::c_int {
    if in_config_server_callback() {
        set_error_msg("cannot retain network instances from config server callback");
        return -1;
    }

    wait_for_config_server_delivery();
    let retained_names = if length == 0 {
        Vec::new()
    } else {
        let Some(inst_names) = (unsafe { parse_instance_names(inst_names, length) }) else {
            return -1;
        };
        inst_names
    };

    if let Err(error) = ffi_context().runtime.block_on(
        ffi_context()
            .process_management
            .retain_owned_network_instances_by_name(retained_names),
    ) {
        set_error_msg(&format!("failed to retain instances: {error}"));
        return -1;
    }

    0
}

/// # Safety
/// Delete named network instances.
pub(crate) unsafe fn delete_network_instance(
    inst_names: *const *const std::ffi::c_char,
    length: usize,
) -> std::ffi::c_int {
    if in_config_server_callback() {
        set_error_msg("cannot delete network instances from config server callback");
        return -1;
    }

    wait_for_config_server_delivery();
    if length == 0 {
        return 0;
    }

    let Some(inst_names) = (unsafe { parse_instance_names(inst_names, length) }) else {
        return -1;
    };

    if let Err(error) = ffi_context().runtime.block_on(
        ffi_context()
            .process_management
            .delete_owned_network_instances_by_name(inst_names),
    ) {
        set_error_msg(&format!("failed to delete instances: {error}"));
        return -1;
    }

    0
}

/// # Safety
/// Collect the network infos
pub(crate) unsafe fn collect_network_infos(
    infos: *mut KeyValuePair,
    max_length: usize,
) -> std::ffi::c_int {
    if in_config_server_callback() {
        set_error_msg("cannot collect network infos from config server callback");
        return -1;
    }

    if max_length == 0 {
        return 0;
    }

    let infos = unsafe {
        assert!(!infos.is_null());
        std::slice::from_raw_parts_mut(infos, max_length)
    };

    let collected_infos = match ffi_context().manager.collect_network_infos_sync() {
        Ok(infos) => infos,
        Err(e) => {
            set_error_msg(&format!("failed to collect network infos: {}", e));
            return -1;
        }
    };

    let mut index = 0;
    for (instance_id, value) in collected_infos.iter() {
        if index >= max_length {
            break;
        }
        let Some(key) = ffi_context()
            .manager
            .instance(*instance_id)
            .map(|instance| instance.instance_name().to_owned())
        else {
            continue;
        };
        // convert value to json string
        let value = match serde_json::to_string(&value) {
            Ok(value) => value,
            Err(e) => {
                set_error_msg(&format!("failed to serialize instance info: {}", e));
                return -1;
            }
        };

        infos[index] = KeyValuePair {
            key: std::ffi::CString::new(key).unwrap().into_raw(),
            value: std::ffi::CString::new(value).unwrap().into_raw(),
        };
        index += 1;
    }

    index as std::ffi::c_int
}

/// # Safety
/// List the instance names and IDs known by the FFI instance manager.
pub(crate) unsafe fn list_instance(infos: *mut KeyValuePair, max_length: usize) -> std::ffi::c_int {
    if in_config_server_callback() {
        set_error_msg("cannot list instances from config server callback");
        return -1;
    }

    if max_length == 0 {
        return 0;
    }

    if infos.is_null() {
        set_error_msg("infos is null");
        return -1;
    }

    let infos = unsafe { std::slice::from_raw_parts_mut(infos, max_length) };
    let mut instances = ffi_context()
        .manager
        .instance_ids()
        .into_iter()
        .filter_map(|id| {
            ffi_context()
                .manager
                .instance(id)
                .map(|instance| (instance.instance_name().to_owned(), id))
        })
        .collect::<Vec<_>>();
    instances.sort_by(|(left_name, left_id), (right_name, right_id)| {
        left_name
            .cmp(right_name)
            .then_with(|| left_id.to_string().cmp(&right_id.to_string()))
    });

    let encoded_instances = match instances
        .into_iter()
        .take(max_length)
        .map(|(name, id)| {
            let key = CString::new(name)
                .map_err(|err| format!("failed to encode instance name: {}", err))?;
            let value = CString::new(id.to_string())
                .map_err(|err| format!("failed to encode instance id: {}", err))?;
            Ok((key, value))
        })
        .collect::<Result<Vec<_>, String>>()
    {
        Ok(value) => value,
        Err(err) => {
            set_error_msg(&err);
            return -1;
        }
    };

    let count = encoded_instances.len();
    for (index, (key, value)) in encoded_instances.into_iter().enumerate() {
        infos[index] = KeyValuePair {
            key: key.into_raw(),
            value: value.into_raw(),
        };
    }

    count as std::ffi::c_int
}
