package com.kkrainbow.easytier_flutter;

import com.kkrainbow.easytier_flutter.IEasyTierVpnCallback;

interface IEasyTierVpnService {
    void registerCallback(IEasyTierVpnCallback cb);
    void unregisterCallback(IEasyTierVpnCallback cb);

    String getCoreVersion();
    String getConfigStoreInfoJson();
    String listInstancesJson();
    String saveConfigJson(String instanceId, String configJson, String toml);
    void deleteInstance(String id);
    String validateToml(String toml);
    String parseConfigToJson(String toml);

    void connectInstance(String instanceId, String vpnOptionsJson);
    void cancelConnect();
    void disconnect();

    String collectStatusJson(String instanceId);
    void updateVpnOptionsJson(String vpnOptionsJson);

    void startConfigServer(String url, String hostname, String machineId, boolean secureMode);
    void stopConfigServer();
    boolean isConfigServerConnected();

    String dumpRoute(String instanceId);
    void setCoreLogLevel(String level);
    void setAutoStartOnBoot(boolean enabled);
    boolean isAutoStartOnBoot();
    void setAutoTunnelRule(String rule);
    String getVpnStatusJson();
}
